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

done_testing();
