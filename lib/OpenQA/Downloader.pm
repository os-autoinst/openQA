# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Downloader;
use Mojo::Base -base, -signatures;

use Mojo::Loader 'load_class';
use Mojo::File 'path';
use Mojo::URL;
use OpenQA::Constants qw(DEFAULT_DOWNLOAD_REPO_TIMEOUT DOWNLOAD_PERMISSION);
use OpenQA::UserAgent;
use OpenQA::Utils qw(human_readable_size check_df is_repo_download redact_url_credentials);
use Time::HiRes 'sleep';
use Feature::Compat::Try;
use HTTP::Status qw(:constants);
use Cwd 'realpath';
use File::Which qw(which);

has attempts => 5;
has [qw(log tmpdir rsync_password_file)];
has repo_timeout => DEFAULT_DOWNLOAD_REPO_TIMEOUT;
has sleep_time => 5;
has ua => sub { OpenQA::UserAgent->new(max_redirects => 5, max_response_size => 0) };
has res => undef;

sub download ($self, $url, $target, $options = {}) {
    return "Path traversal attempt detected in target: $target" if $target =~ m{(?:^|/)\.\.(?:/|$)};

    my $tmpdir = path($self->tmpdir);
    try { $tmpdir->make_path }
    catch ($e) { return "Unable to create temporary directory: $e" }
    local $ENV{MOJO_TMPDIR} = $tmpdir;

    my $is_repo = $options->{is_repo} // is_repo_download($url, $target);

    my $remaining_attempts = $self->attempts;
    my $log = $self->log;
    my ($code, $err, $local_shortage);
    while (1) {
        $options->{on_attempt}->() if $options->{on_attempt};
        ($code, $err, $local_shortage)
          = $is_repo
          ? $self->_download_repo($url, $target, $options)
          : $self->_get($url, $target, $options);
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

sub _remove_tree ($self, $path) {
    my $log = $self->log;
    try { $path->remove_tree }
    catch ($e) { $log->warn("Unable to remove $path: $e") }    # uncoverable statement
}

# the process start time tells a live worker apart from an unrelated process that reused its PID
sub _process_start_time ($self, $pid) {
    my $content;
    try { $content = path("/proc/$pid/stat")->slurp }
    catch ($e) { return undef }
    return (split ' ', substr $content, (rindex $content, ')') + 1)[19];
}

sub _is_live_owner ($self, $pid, $start_time) {
    return ($self->_process_start_time($pid) // '') eq $start_time;
}

sub _sweep_dead_owner_dirs ($self, $dir, $pattern) {
    for my $stale ($dir->list({dir => 1, hidden => 1})->each) {
        next unless $stale->basename =~ $pattern;
        next if $self->_is_live_owner($1, $2);
        $self->_remove_tree($stale);
    }
}

sub _backup_parts ($self, $basename) {
    my ($name, $pid, $start_time) = $basename =~ m/^\.old_(.+)_(\d+)_(\d+)$/;
    return defined $pid ? ($name, $pid, $start_time) : ();
}

sub _restore_repo_backup ($self, $target_path, $target_dir, $name) {
    my $log = $self->log;
    my @backups;
    for my $entry ($target_dir->list({dir => 1, hidden => 1})->each) {
        my ($backup_name, $pid, $start_time) = $self->_backup_parts($entry->basename);
        next unless defined $pid && $backup_name eq $name;
        my $stat = $entry->stat or next;
        push @backups, [$entry, $pid, $start_time, $stat->mtime];
    }
    @backups = sort { $b->[3] <=> $a->[3] } @backups;
    # a live backup means a concurrent worker is between its two swap renames;
    # restoring an older copy would make that worker's rename fail
    return if grep { $_->[1] != $$ && $self->_is_live_owner($_->[1], $_->[2]) } @backups;
    for my $backup (@backups) {
        my $stale_backup = $backup->[0];
        try { $stale_backup->move_to($target_path) }
        catch ($e) { $log->warn("Unable to restore $target_path: $e") }    # uncoverable statement
        last if -e $target_path;
    }
}

sub _sweep_stale_repo_backups ($self, $target_dir) {
    for my $stale_old ($target_dir->list({dir => 1, hidden => 1})->each) {
        my ($stale_name, $pid, $start_time) = $self->_backup_parts($stale_old->basename);
        next unless defined $pid;
        next unless -e $target_dir->child($stale_name);
        next if $self->_is_live_owner($pid, $start_time);
        $self->_remove_tree($stale_old);
    }
}

sub _repo_excludes ($self, $options) {
    my $exclude = $options->{exclude};
    return () unless $exclude;
    my @excludes = ref $exclude eq 'ARRAY' ? @$exclude : split /[\s,]+/, $exclude;
    return grep { length } @excludes;
}

sub _link_dest_path ($self, $target_dir, $name, $link_dest) {
    my @candidates;
    if ($link_dest) {
        # REPO_n_LINK_DEST is a job setting, so a path escaping the asset directory would let any
        # user who can schedule jobs hardlink arbitrary local files into the shared factory tree
        if ($link_dest =~ m{\A/|(?:^|/)\.\.(?:/|\z)}) {
            $self->log->warn(qq{Ignoring repository link destination "$link_dest" absolute or containing ".."});
            return undef;
        }
        @candidates = (path($target_dir, 'fixed', $link_dest), path($target_dir, $link_dest));
    }
    else {
        my ($prefix) = $name =~ m/^(.*?)(?:-(?:Build|Snapshot)?\d.*)?$/;
        @candidates = (path($target_dir, 'fixed', "${name}-CURRENT"), path($target_dir, 'fixed', $name));
        push @candidates, path($target_dir, 'fixed', "${prefix}-CURRENT"), path($target_dir, "${prefix}-CURRENT")
          if $prefix ne $name;
    }
    my $resolved_target_dir = realpath($target_dir);
    for my $candidate (@candidates) {
        next unless -d $candidate;
        my $resolved = realpath($candidate->to_string);
        next
          unless defined $resolved_target_dir
          && defined $resolved
          && -d $resolved
          && index($resolved, "$resolved_target_dir/") == 0;
        return $candidate;
    }
    $self->log->warn(qq{Ignoring repository link destination "$link_dest" not a usable directory below "$target_dir"})
      if $link_dest;
    return undef;
}

sub _download_repo ($self, $url, $target, $options) {
    my $log = $self->log;
    my $name = path($target)->basename;
    $log->info(qq{Downloading repository "$name" from "} . redact_url_credentials($url) . '"');

    my $url_obj = Mojo::URL->new($url);
    my $scheme = $url_obj->scheme // '';

    # credentials directories left behind by runs killed before cleanup (SIGKILL, or the exit path
    # of SignalGuard) must not outlive the download; sweep those whose worker process is gone while
    # keeping the directories of concurrent downloads alive
    my $tmpdir = path($self->tmpdir);
    $self->_sweep_dead_owner_dirs($tmpdir, qr/^\.credentials_(\d+)_(\d+)_\d+$/);
    # report configuration errors with a non-retryable code so download() does not retry them
    if ($scheme !~ /^(?:rsync|https?|ftp)$/) {
        return (HTTP_BAD_REQUEST, qq{Unsupported URL scheme "$scheme" for repository download});
    }
    my $required_tool = $scheme eq 'rsync' ? 'rsync' : 'wget';
    if (!which($required_tool)) {
        return (HTTP_BAD_REQUEST,
            qq{External command "$required_tool" is not available. Repository download from $scheme is not supported.});
    }

    my $target_path = path($target);
    my $target_dir = $target_path->dirname;
    my $worker_start_time = $self->_process_start_time($$);
    my $tmp_target = path($target_dir, ".tmp_${name}_${$}_${worker_start_time}");
    my $backup = path($target_dir, ".old_${name}_${$}_${worker_start_time}");
    # a worker killed mid-download leaves staging and backup directories behind; a worker killed
    # between the two swap renames leaves the previous repository only in its backup, so restore
    # that first, then reclaim the rest once their owner is gone or its PID was reused
    $self->_restore_repo_backup($target_path, $target_dir, $name) if !-e $target_path;
    $self->_sweep_dead_owner_dirs($target_dir, qr/^\.tmp_.+_(\d+)_(\d+)$/);
    $self->_sweep_stale_repo_backups($target_dir);
    $self->_remove_tree($tmp_target) if -e $tmp_target;
    $self->_remove_tree($backup) if -e $backup && -e $target_path;
    try { $tmp_target->make_path }
    catch ($e) { return (undef, "Unable to create temporary directory $tmp_target: $e") }    # uncoverable statement

    my @excludes = $self->_repo_excludes($options);
    my $timeout = $options->{timeout} // $self->repo_timeout;

    # pass credentials in a file instead of the command line, which every local user can read via
    # /proc/<pid>/cmdline and which is logged by run_cmd_with_log_return_error; wget reads
    # $HOME/.netrc by default, so wget gets a temporary home directory to keep them per-host scoped
    my ($user, $password) = split /:/, ($url_obj->userinfo // ''), 2;
    my ($credentials_dir, $credentials_file, $res);
    try {
        if (defined $password && length $password) {
            $credentials_dir = path($self->tmpdir, join '_', ".credentials_$$", $worker_start_time, int rand 1_000_000);
            $credentials_dir->make_path({mode => 0700});
            $credentials_file = $credentials_dir->child($scheme eq 'rsync' ? 'password' : '.netrc');
            $credentials_file->spew(
                  $scheme eq 'rsync'
                ? $password
                : 'machine ' . $url_obj->host . ' login ' . ($user // '') . " password $password\n"
            );
            chmod 0600, $credentials_file;
        }
        if ($scheme eq 'rsync') {
            my $rsync_url = $url_obj->clone->userinfo($user)->to_unsafe_string;
            $rsync_url =~ s{([^/])$}{$1/};
            my @cmd = (qw(rsync -avH --delete), "--timeout=$timeout", (map { ('--exclude', $_) } @excludes));

            # hardlink the downloaded files into a baseline repository that already holds their
            # content, so a re-sync of a nearly unchanged repository costs no additional space;
            # an explicit REPO_n_LINK_DEST wins over the baseline guessed from the repository name
            my $link_dest_path = $self->_link_dest_path($target_dir, $name, $options->{link_dest});
            push @cmd, "--link-dest=$link_dest_path" if $link_dest_path;

            # a password configured for the worker wins via the URL credentials above; the site-wide
            # rsync_password_file covers the servers the job settings cannot carry a secret for
            my $password_file = $credentials_file // $self->rsync_password_file;
            push @cmd,
              '--chmod=D755,F' . sprintf('%o', DOWNLOAD_PERMISSION),
              ($password_file && -f $password_file ? "--password-file=$password_file" : ()),
              $rsync_url, $tmp_target->to_string . '/';
            $res = OpenQA::Utils::run_cmd_with_log_return_error(\@cmd);
        }
        else {
            my $http_url = $url_obj->clone->userinfo(undef)->to_string;
            $http_url =~ s{([^/])$}{$1/};
            my $cut_dirs = scalar @{$url_obj->path->parts};
            my @exclude_filters = map { m{/} ? ('--exclude-directories', s{/+$}{}r) : ('--reject', $_) } @excludes;
            my @cmd = (
                qw(wget --mirror --no-parent --no-host-directories),
                "--cut-dirs=$cut_dirs", "--timeout=$timeout", qw(--reject index.html*),
                @exclude_filters, '--directory-prefix', $tmp_target->to_string, $http_url
            );
            local $ENV{HOME} = $credentials_dir->to_string if $credentials_dir;
            $res = OpenQA::Utils::run_cmd_with_log_return_error(\@cmd);
        }
    }
    catch ($e) {
        # remove the credentials on every exit path so the password never outlives the download
        $self->_remove_tree($credentials_dir) if $credentials_dir;
        return (undef, "Repository download failed: $e");
    }
    $self->_remove_tree($credentials_dir) if $credentials_dir;

    if ($res->{status}) {
        # never replace an already-downloaded repo with an empty result (repo cleared on OBS);
        # keep the previous copy so tests can still run (cf. Syncthing's .stfolder guard)
        my @staged;
        if (opendir my $dh, $tmp_target->to_string) {
            @staged = grep { !/^\.\.?$/ } readdir $dh;
            closedir $dh;
        }
        if (!@staged) {
            $self->_remove_tree($tmp_target);
            if (-e $target_path) {
                $log->info(qq{Repository "$target" is empty remotely; keeping previously downloaded copy});
                $options->{on_success}->() if $options->{on_success};
                return (undef, undef);
            }
            return (undef, qq{Repository download of "$target" produced an empty result});
        }
        # swap the staging directory into place, keeping the previous copy until the new one is there, so
        # a failed swap leaves the previous copy in place; the two renames are not atomic, so a reader
        # can still find the repository missing in between
        try {
            $target_path->move_to($backup) if -e $target_path;
            $tmp_target->move_to($target_path);
        }
        catch ($e) {
            try { $backup->move_to($target_path) if -e $backup && !-e $target_path }
            catch ($e2) {
                $log->warn("Unable to restore $target from $backup: $e2")    # uncoverable statement
            }
            $self->_remove_tree($tmp_target);
            return (undef, "Failed to move repository to destination: $e");
        }
        $self->_remove_tree($backup);
        $options->{on_success}->() if $options->{on_success};
        return (undef, undef);
    }

    $self->_remove_tree($tmp_target);
    # wget prints the server's answer as "ERROR 404: Not Found"; rsync(1) exits 10, 11, 12, 30 or 35
    # only for stream, socket, timeout and connection problems, so every other rsync failure is a
    # configuration error a retry cannot fix
    my $code;
    if ($res->{stderr} =~ /\bERROR ([45]\d{2})\b/) { $code = $1 }
    elsif ($scheme eq 'rsync'
        && defined $res->{return_code}
        && $res->{return_code} !~ /^(?:10|11|12|30|35)$/)
    {
        $code = HTTP_BAD_REQUEST;
    }
    else { $code = HTTP_INTERNAL_SERVER_ERROR }
    my $error_detail = $res->{stderr} || ($res->{return_code} ? "exit code $res->{return_code}" : 'unknown error');
    # wget/rsync print one diagnostic per missing or forbidden file; bound what ends up in the job
    # result shown via the API and the UI (run_cmd_with_log_return_error already logged all of stderr)
    my $max_error_detail_length = 2000;
    if (length $error_detail > $max_error_detail_length) {
        $error_detail = qq{[error output truncated, showing only the last $max_error_detail_length characters]\n}
          . substr $error_detail, -$max_error_detail_length;
    }
    my $log_message = qq{Download of repository "$target" failed: $error_detail};
    $log->info($log_message);
    return ($code, $log_message);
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
    catch ($e) {
        chomp $e;
        $log->info('Skipping space check for "' . redact_url_credentials($url) . '": ' . $e);
    }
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
    my $log_url = redact_url_credentials($url);
    # an unchanged asset transfers no body, so its size does not have to fit
    my $tx = $self->_conditional_request(HEAD => $url, $if_none_match);
    my $res = $ua->start($tx)->res;
    if (defined $res->code && $res->code == HTTP_NOT_MODIFIED) {
        $log->info(qq{Skipping space check for "$log_url": asset unchanged});
        return undef;
    }
    unless ($res->is_success) {    # the actual download reports problems with the URL
        my $reason = $res->code ? 'status ' . $res->code : $res->error->{message};
        $log->info(qq{Skipping space check for "$log_url": HEAD request failed with $reason});
        return undef;
    }
    # free space is what check_df reports, so a copy the replacement frees is not part of the requirement
    my $length = $res->headers->content_length;
    unless ($length) {
        $log->info(qq{Skipping space check for "$log_url": no Content-Length announced});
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
    $log->info(qq{Downloading "$file" from "} . redact_url_credentials($url) . '"');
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
