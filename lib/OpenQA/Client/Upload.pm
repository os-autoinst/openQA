# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Client::Upload;
use Mojo::Base 'OpenQA::Client::Handler', -signatures;

use OpenQA::Constants qw(DEFAULT_UPLOAD_CHUNK_SIZE);
use OpenQA::File;
use Carp qw(croak);
use HTTP::Status qw(:constants);
use Mojo::Asset::Memory;
use Mojo::File qw(path);
use Feature::Compat::Try;
use Time::HiRes qw(sleep);

# In HTTP-Message < 6.26 HTTP::Status did not have HTTP_TOO_EARLY yet, so we
# define it here for now until we can drop support for Leap 15.6
use constant _HTTP_TOO_EARLY => 425;

# Keep this in sync with WebUIConnection::evaluate_error, which uses the same set of retryable error codes.
sub _is_retryable_error ($self, $tx) {
    return 1 unless $tx;
    return 1 unless my $error = $tx->error;
    return 1 unless my $error_code = $error->{code};
    return
         $error_code >= HTTP_INTERNAL_SERVER_ERROR
      || $error_code == HTTP_REQUEST_TIMEOUT
      || $error_code == _HTTP_TOO_EARLY
      || $error_code == HTTP_TOO_MANY_REQUESTS
      || $error_code == 490;
}

# The worker runs asset() in its Mojo::IOLoop->subprocess child, so this sleep
# holds up only the upload child process; asset() must stay off any event loop
# that has to remain responsive
sub _pause_before_next_chunk ($self, $pause) {
    return undef if !$pause || $pause <= 0;
    # jitter only shortens the pause so the hinted value stays an upper bound
    my $delay = $pause * (1 - rand 0.25);
    $self->emit('upload_chunk.pause', $delay);
    sleep $delay;
    return undef;
}

sub _upload_asset_fail ($self, $uri, $form) {
    $form->{state} = 'fail';
    return $self->client->start($self->_build_post("$uri/upload_state" => $form));
}

# The time budget limits how long a request keeps failing, e.g. during a web UI outage, so it starts with the first
# failed attempt; otherwise an upload taking longer than the budget would give up on its first error without retrying
sub _out_of_time ($max_time, $deadline) {
    return 0 unless defined $max_time;
    my $now = Time::HiRes::time();
    $$deadline //= $now + $max_time;
    return $now >= $$deadline;
}

sub _upload_local ($self, $uri, $opts, $file_name) {
    $self->emit('upload_local.prepare');
    my $retries = $opts->{retries} // 10;
    my ($done, $tx, $deadline);
    while (1) {
        $retries-- if $retries > 0;
        $tx = $self->client->start(
            $self->_build_post(
                "$uri/artefact" => {
                    file => {filename => $file_name, content => ''},
                    asset => $opts->{asset},
                    local => "$opts->{file}"
                }));
        $self->emit('upload_local.response', $tx, $retries);
        $done = !$tx->error;
        my $non_retryable = !$self->_is_retryable_error($tx);
        last if $done || $non_retryable || $retries <= 0 || _out_of_time($opts->{max_time}, \$deadline);
        $self->client->delay($tx, 5);
    }
    $self->emit('upload_local.error', $tx) unless $done;
    return undef;
}

sub asset ($self, $job_id, $opts) {
    croak 'You need to specify a base_url' unless $self->client->base_url;
    croak 'Options must be a HASH ref' unless ref $opts eq 'HASH';
    croak 'Need a file to upload in the options!' unless $opts->{file};

    my $uri = "jobs/$job_id";
    $opts->{asset} //= 'public';
    my $file_name = $opts->{name} || path($opts->{file})->basename;
    my $max_time = $opts->{max_time};

    # Worker and WebUI are on the same host (much faster)
    return $self->_upload_local($uri, $opts, $file_name) if $opts->{local} && $self->is_local;

    my $chunk_size = $opts->{chunk_size} // DEFAULT_UPLOAD_CHUNK_SIZE;
    my $parts = OpenQA::File->new(file => Mojo::File->new($opts->{file}))->split($chunk_size);
    $self->emit('upload_chunk.prepare', $parts);

    $self->once('upload_chunk.error',
        sub { $self->_upload_asset_fail($uri => {filename => $file_name, scope => $opts->{asset}}) });

    # Each chunk of the file should get the full number of retry attempts and the full time budget
    my $max_retries = $opts->{retries} // 10;
    my ($failed, $final_error);
    for my $part ($parts->each) {
        last if $failed;
        $self->emit('upload_chunk.start', $part);
        $part->prepare();

        my $retries = $max_retries;
        my ($done, $pause, $out_of_time, $non_retryable, $deadline);
        do {
            $retries-- if $retries > 0;
            my $tx;
            try {
                my $form = {
                    file => {filename => $file_name, file => Mojo::Asset::Memory->new->add_chunk($part->serialize)},
                    asset => $opts->{asset},
                };
                $tx = $self->client->start($self->_build_post("$uri/artefact" => $form));
                $self->emit('upload_chunk.response', $tx, $retries);

                if ($tx) {
                    my $json = $tx->res->json;
                    $done = 1 if $json && $json->{status} && $json->{status} eq 'ok';
                    $pause = $json->{pause} // 0 if $done && !$part->is_last;
                }
            }
            catch ($e) {
                $self->emit('upload_chunk.request_err', $tx, $e);
                $final_error = $e;
            }

            if (!$done) {
                $out_of_time = _out_of_time($max_time, \$deadline);
                $non_retryable = !$self->_is_retryable_error($tx);
                $self->emit('upload_chunk.fail', $tx, $part, $max_retries - $retries, $max_retries);
                $retries <= 0 || $out_of_time || $non_retryable ? ($final_error ||= $tx) : $self->client->delay($tx);
            }
        } until ($retries == 0 || $out_of_time || $done || $non_retryable);

        $failed = 1 if !$done && ($retries == 0 || $out_of_time || $non_retryable);

        $part->content(\undef);
        $self->emit('upload_chunk.finish', $part);
        # the pause waits for the next chunk, so the transfer measurement of this one has to close first
        $self->_pause_before_next_chunk($pause) unless $failed;
    }

    $self->emit('upload_chunk.error', $final_error) if $failed;

    return undef;
}

1;
