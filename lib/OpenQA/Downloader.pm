# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Downloader;
use Mojo::Base -base, -signatures;

use Mojo::Loader 'load_class';
use Mojo::File 'path';
use Mojo::URL;
use OpenQA::Constants 'DOWNLOAD_PERMISSION';
use OpenQA::UserAgent;
use OpenQA::Utils qw(human_readable_size check_df);
use Time::HiRes 'sleep';
use Feature::Compat::Try;
use HTTP::Status qw(:constants);

has attempts => 5;
has [qw(log tmpdir)];
has sleep_time => 5;
has ua => sub { OpenQA::UserAgent->new(max_redirects => 5, max_response_size => 0) };
has res => undef;

sub download ($self, $url, $target, $options = {}) {
    my $tmpdir = path($self->tmpdir);
    try { $tmpdir->make_path }
    catch ($e) { return "Unable to create temporary directory: $e" }
    local $ENV{MOJO_TMPDIR} = $tmpdir;

    my $remaining_attempts = $self->attempts;
    my $log = $self->log;
    my ($code, $err, $local_shortage);
    while (1) {
        $options->{on_attempt}->() if $options->{on_attempt};
        ($code, $err, $local_shortage) = $self->_get($url, $target, $options);
        return undef unless defined $err;

        --$remaining_attempts;
        # a full disk cannot recover by retrying, unlike a server answering 507
        my $retriable = !defined $code || ($code =~ /^5[0-9]{2}$/ && !$local_shortage);
        if ($remaining_attempts && $retriable) {
            my $time = $self->sleep_time;
            my $short_error_message = $code ? "Download error $code" : 'Download error';
            $log->info("$short_error_message, waiting $time seconds for next try ($remaining_attempts remaining)");
            sleep $time;
            next;
        }
        # a client error leaves an already cached asset valid, so only a shortage or exhausted retries
        # give the cache a reason to purge it
        $options->{on_failed}->() if $options->{on_failed} && (!$remaining_attempts || $local_shortage);
        last;
    }
    return $err;
}

sub _extract_asset ($self, $to_extract, $target) {
    my $cmd;
    if ($to_extract =~ qr/\.tar(\..*)?/) {
        # invoke bsdtar to extract (compressed) tar archives
        try { $target->make_path }
        catch ($e) { return $e }    # uncoverable statement
        $cmd = "bsdtar -x --directory '$target' -f '$to_extract' 2>&1";
    }
    else {
        # invoke bsdcat to extract compressed raw files
        $cmd = "bsdcat '$to_extract' 2>&1 1>'$target'";
    }

    my $stderr = `$cmd`;
    my ($res, $err) = ($?, $!);
    my ($signal, $return_code) = ($res & 127, $res >> 8);
    chomp $stderr and $stderr = ": $stderr" if $stderr;
    return qq{Failed to invoke "$cmd": $err} if $res == -1;    # uncoverable statement
    return qq{Command "$cmd" died with signal $signal$stderr} if $signal;    # uncoverable statement
    return qq{Command "$cmd" exited with non-zero return code $return_code$stderr} if $return_code != 0;
    return undef;
}

sub _available_space ($self, $dir, $url) {
    my $log = $self->log;
    my $available;
    try { $available = (check_df($dir))[0] }
    catch ($e) { chomp $e; $log->info(qq{Skipping space check for "$url": $e}) }
    return $available;
}

sub _device ($self, $dir) { (stat $dir)[0] // $dir }

sub _conditional_request ($self, $method, $url, $if_none_match) {
    my $tx = $self->ua->build_tx($method => $url);
    $tx->req->headers->header('If-None-Match' => $if_none_match) if $if_none_match;
    return $tx;
}

sub _check_free_space ($self, $url, $target, $if_none_match, $options) {
    # the response body is spooled to the temporary directory before it is moved to the target; an
    # extracted asset needs more space than the Content-Length of the compressed download
    my $ua = $self->ua;
    my $log = $self->log;
    # an unchanged asset transfers no body, so its size does not have to fit
    my $tx = $self->_conditional_request(HEAD => $url, $if_none_match);
    my $res = $ua->start($tx)->res;
    if (defined $res->code && $res->code == HTTP_NOT_MODIFIED) {
        $log->info(qq{Skipping space check for "$url": asset unchanged});
        return undef;
    }
    unless ($res->is_success) {    # the actual download reports problems with the URL
        my $reason = $res->code ? 'status ' . $res->code : $res->error->{message};
        $log->info(qq{Skipping space check for "$url": HEAD request failed with $reason});
        return undef;
    }
    # free space is what check_df reports, so a copy the replacement frees is not part of the requirement
    my $length = $res->headers->content_length;
    unless ($length) {
        $log->info(qq{Skipping space check for "$url": no Content-Length announced});
        return undef;
    }
    my %checked_device;
    for my $dir ($ENV{MOJO_TMPDIR}, $target->dirname->to_string) {
        # the spool and the target usually share a filesystem, where one check and one reclaim suffice
        next if $checked_device{$self->_device($dir)}++;
        my $available = $self->_available_space($dir, $url);
        next unless defined $available;
        next if $available >= $length;
        # the caller may be able to free space for the announced size, e.g. the cache purging assets
        if ($options->{on_insufficient_space}) {
            $options->{on_insufficient_space}->($length);
            $available = $self->_available_space($dir, $url);
            next unless defined $available;
            next if $available >= $length;
        }
        return sprintf 'Not enough space in "%s" for "%s" (%s): %s available',
          $dir, $target->basename, human_readable_size($length), human_readable_size($available);
    }
    return undef;
}

sub _get ($self, $url, $target, $options) {
    my $ua = $self->ua;
    my $log = $self->log;
    # release the body a previous attempt spooled, so it is not missing from the next space check
    $self->res(undef);

    $target = path($target);
    my $file = $target->basename;
    $log->info(qq{Downloading "$file" from "$url"});
    my $if_none_match = $options->{etag} && -e $target ? $options->{etag} : undef;
    if (my $err = $self->_check_free_space($url, $target, $if_none_match, $options)) {
        $log->info($err);
        return (HTTP_INSUFFICIENT_STORAGE, $err, 1);
    }

    # Assets might be deleted by a sysadmin
    my $tx = $self->_conditional_request(GET => $url, $if_none_match);
    $tx = $ua->start($tx);
    my $res = $tx->res;
    $self->res($res);

    my $code = $res->code;
    my $error = $res->error // {message => 'Unknown error'};
    if (defined $code && $code == HTTP_NOT_MODIFIED) {
        $target->chmod(DOWNLOAD_PERMISSION) if my $exists = -e $target;
        $options->{on_unchanged}->() if $options->{on_unchanged};
        return (undef, $exists ? undef : $error->{message});
    }

    if (!$res->is_success) {
        my $error_message = defined $code ? "$code $error->{message}" : $error->{message};
        my $log_message = qq{Download of "$target" failed: $error_message};
        $log->info($log_message);
        return ($code, $log_message);
    }

    unlink $target;
    $options->{on_downloaded}->() if $options->{on_downloaded};

    my $asset = $res->content->asset;
    my $size = $asset->size;
    my $headers = $res->headers;
    my ($ret, $err);
    if ($size == $headers->content_length) {
        if ($options->{extract}) {
            my $tempfile = path($ENV{MOJO_TMPDIR}, Mojo::URL->new($url)->path->parts->[-1])->to_string;
            $log->info(qq{Extracting "$tempfile" to "$target"});
            $asset->move_to($tempfile);
            $err = $self->_extract_asset($tempfile, $target);
            unlink $tempfile;
            if ($err) {
                $ret = $code;
                $log->error(qq{Extracting "$tempfile" failed: $err});
                try { $target->remove_tree }
                catch ($e) {
                    $log->error("Unable to remove leftovers after failed extraction: $e")    # uncoverable statement
                }
            }
        }
        else {
            $asset->move_to($target);
            $target->chmod(DOWNLOAD_PERMISSION);
        }

        $options->{on_success}->($res) if $options->{on_success};
    }
    else {
        my $header_size = human_readable_size($headers->content_length);
        my $actual_size = human_readable_size($size);
        $err = qq{Size of "$target" differs, expected $header_size but downloaded $actual_size};
        $log->info($err);
    }

    return ($ret, $err);
}

1;
