# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Mojo;
use Test::Warnings ':report_warnings';

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
require OpenQA::Test::Database;
use OpenQA::Test::TimeLimit '8';

OpenQA::Test::Database->new->create;
my $t = Test::Mojo->new('OpenQA::WebAPI');
$t->get_ok('/')->status_is(200)->content_like(qr/Welcome to openQA/i);

subtest 'API help page' => sub {
    $t->get_ok('/api_help')->status_is(200)
      ->content_like(qr{data-spec-url="/openapi-generated\.yaml"}, 'default spec path used');
    $t->get_ok('/api_help?spec_url=%2Fopenqa-cli.yaml')->status_is(200)
      ->content_like(qr{data-spec-url="/openqa-cli\.yaml"}, 'custom spec path used');
    $t->get_ok('/api_help?spec_url=http%3A%2F%2Fexample.com%2Fopenapi.yaml')->status_is(200)
      ->content_like(qr{data-spec-url="/openapi-generated\.yaml"}, 'complete URL falls back to default');
    $t->get_ok('/api_help?spec_url=%2F%2Fexample.com%2Fopenapi.yaml')->status_is(200)
      ->content_like(qr{data-spec-url="/openapi-generated\.yaml"}, 'protocol-relative URL falls back to default');
};

done_testing;
