#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings ':report_warnings';

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Mojo::Base -signatures;
use Mojo::File qw(tempdir);
use Mojo::Message::Response;
use Mojo::Transaction::HTTP;
use Mojo::URL;
use Test::MockModule;
use OpenQA::Client::Upload;
use OpenQA::Test::TimeLimit '8';

package Test::UploadClient {
    use Mojo::Base -base;

    has base_url => sub { Mojo::URL->new('http://remote.example') };
    has responses => sub { [] };
    has start_count => 0;
    has delay_count => 0;

    sub build_tx ($self, @args) { Mojo::Transaction::HTTP->new }
    sub delay ($self, @args) { $self->delay_count($self->delay_count + 1) }

    sub start ($self, $tx) {
        $self->start_count($self->start_count + 1);
        $tx->res(shift @{$self->responses});
        return $tx;
    }

    sub response ($self, $code, $body = '{}') {
        my $res = Mojo::Message::Response->new(code => $code);
        $res->headers->content_type('application/json');
        $res->body($body);
        if ($code >= 400) {
            $res->error({code => $code, message => 'fake error'});
            $res->headers->header('Retry-After' => 0);
        }
        return $res;
    }
}    # uncoverable statement

my $workdir = tempdir(CLEANUP => 1);
my $file = $workdir->child('asset.bin');
$file->spew('some asset content');

my $upload_mock = Test::MockModule->new('OpenQA::Client::Upload');
$upload_mock->redefine(_upload_asset_fail => sub { });

subtest 'local upload' => sub {
    my $client = Test::UploadClient->new(base_url => Mojo::URL->new('http://localhost'));
    my $upload = OpenQA::Client::Upload->new(client => $client);
    my (@responses, @errors, @remaining_attempts);
    $upload->on(
        'upload_local.response' => sub {
            push @responses, $_[1];
            push @remaining_attempts, $_[2];
        });
    $upload->on('upload_local.error' => sub { push @errors, $_[1] });
    $client->responses([$client->response(500), $client->response(200)]);

    $upload->asset(42 => {file => $file, name => 'asset.bin', local => 1, retries => 2, max_time => 1});
    is $client->start_count, 2, 'local upload retried';
    is scalar @responses, 2, 'response reported for each attempt';
    is_deeply \@remaining_attempts, [1, 0], 'remaining attempts reported for each attempt';
    is scalar @errors, 0, 'no error reported after successful retry';

    @responses = @errors = @remaining_attempts = ();
    $client->start_count(0);
    $client->responses([$client->response(500), $client->response(500)]);
    $upload->asset(42 => {file => $file, name => 'asset.bin', local => 1, retries => 2, max_time => 1});
    is $client->start_count, 2, 'local upload retried up to the attempt limit';
    is scalar @responses, 2, 'response reported for each failed attempt';
    is_deeply \@remaining_attempts, [1, 0], 'remaining attempts reported for each failed attempt';
    is scalar @errors, 1, 'final local upload error reported';
};

subtest 'chunk upload' => sub {
    my $client = Test::UploadClient->new;
    my $upload = OpenQA::Client::Upload->new(client => $client);
    my (@responses, @errors);
    $upload->on('upload_chunk.response' => sub { push @responses, $_[1] });
    $upload->on('upload_chunk.error' => sub { push @errors, $_[1] });
    $client->responses([$client->response(500), $client->response(200, '{"status":"ok"}')]);

    $upload->asset(42 => {file => $file, name => 'asset.bin', chunk_size => 100, retries => 2, max_time => 1});
    is $client->start_count, 2, 'chunk upload retried';
    is scalar @responses, 2, 'response reported for each attempt';
    is scalar @errors, 0, 'chunk upload succeeded after retry';

    @responses = @errors = ();
    $client->start_count(0);
    $client->responses([$client->response(500)]);
    $upload->asset(42 => {file => $file, name => 'asset.bin', chunk_size => 100, retries => 10, max_time => 0});
    is $client->start_count, 1, 'chunk upload given up after the retry time';
    is scalar @responses, 1, 'single failed attempt reported';
    is scalar @errors, 1, 'chunk upload error reported after the retry time';
};

subtest 'permanent client errors are not retried' => sub {
    my $local_client = Test::UploadClient->new(base_url => Mojo::URL->new('http://localhost'));
    my $local_upload = OpenQA::Client::Upload->new(client => $local_client);
    my (@local_responses, @local_errors);
    $local_upload->on('upload_local.response' => sub { push @local_responses, $_[1] });
    $local_upload->on('upload_local.error' => sub { push @local_errors, $_[1] });
    $local_client->responses([$local_client->response(404)]);

    $local_upload->asset(42 => {file => $file, name => 'asset.bin', local => 1, retries => 360, max_time => 60});
    is $local_client->start_count, 1, 'local upload not retried after a 404 response';
    is $local_client->delay_count, 0, 'local upload did not wait before giving up';
    is scalar @local_responses, 1, 'single local response reported';
    is scalar @local_errors, 1, 'local upload error reported';

    my $client = Test::UploadClient->new;
    my $upload = OpenQA::Client::Upload->new(client => $client);
    my (@responses, @errors);
    $upload->on('upload_chunk.response' => sub { push @responses, $_[1] });
    $upload->on('upload_chunk.error' => sub { push @errors, $_[1] });
    $client->responses([$client->response(404)]);

    $upload->asset(42 => {file => $file, name => 'asset.bin', chunk_size => 100, retries => 360, max_time => 60});
    is $client->start_count, 1, 'chunk upload not retried after a 404 response';
    is $client->delay_count, 0, 'chunk upload did not wait before giving up';
    is scalar @responses, 1, 'single chunk response reported';
    is scalar @errors, 1, 'chunk upload error reported';
};

subtest 'retryable client errors are retried' => sub {
    my $client = Test::UploadClient->new;
    my $upload = OpenQA::Client::Upload->new(client => $client);
    my @responses;
    $upload->on('upload_chunk.response' => sub { push @responses, $_[1] });
    $client->responses([$client->response(429), $client->response(200, '{"status":"ok"}')]);

    $upload->asset(42 => {file => $file, name => 'asset.bin', chunk_size => 100, retries => 2, max_time => 60});
    is $client->start_count, 2, 'chunk upload retried after a 429 response';
    is $client->delay_count, 1, 'chunk upload waited before retrying';
    is scalar @responses, 2, 'both attempts reported';
};

subtest 'time budget starts with the first failed attempt' => sub {
    my $now = 1000;
    my $time_mock = Test::MockModule->new('Time::HiRes');
    $time_mock->redefine(time => sub { $now });
    my $ok = '{"status":"ok"}';
    # a request takes as long as the seconds by which the clock is advanced when its response arrives
    my @durations;
    my $advance_clock = sub { $now += (shift @durations) // 0 };

    subtest 'chunk upload' => sub {
        my $client = Test::UploadClient->new;
        my $upload = OpenQA::Client::Upload->new(client => $client);
        my @errors;
        $upload->on('upload_chunk.response' => $advance_clock);
        $upload->on('upload_chunk.error' => sub { push @errors, $_[1] });
        # both chunks fail once; the successful retry of the first one takes longer than the whole time budget
        @durations = (0, 2, 0, 0);
        $client->responses([map { $client->response(@$_) } [500], [200, $ok], [500], [200, $ok]]);
        $upload->asset(42 => {file => $file, name => 'asset.bin', chunk_size => 10, retries => 10, max_time => 1});
        is $client->start_count, 4, 'failure after the budget has elapsed since the upload started is retried';
        is scalar @errors, 0, 'upload succeeds as each chunk gets its own time budget';

        @errors = ();
        $client->start_count(0);
        @durations = (2, 2);
        $client->responses([map { $client->response(500) } 1 .. 10]);
        $upload->asset(42 => {file => $file, name => 'asset.bin', chunk_size => 10, retries => 10, max_time => 1});
        is $client->start_count, 2, 'slow first failure retried, retries end once the budget has elapsed';
        is scalar @errors, 1, 'chunk upload error reported after the time budget';
    };

    subtest 'local upload' => sub {
        my $client = Test::UploadClient->new(base_url => Mojo::URL->new('http://localhost'));
        my $upload = OpenQA::Client::Upload->new(client => $client);
        my @errors;
        $upload->on('upload_local.response' => $advance_clock);
        $upload->on('upload_local.error' => sub { push @errors, $_[1] });
        @durations = (2, 0);
        $client->responses([$client->response(500), $client->response(200)]);
        $upload->asset(42 => {file => $file, name => 'asset.bin', local => 1, retries => 10, max_time => 1});
        is $client->start_count, 2, 'failed attempt taking longer than the time budget is retried';
        is scalar @errors, 0, 'local upload succeeds after the retry';
    };
};

done_testing();
