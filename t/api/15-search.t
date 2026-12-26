#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Mojo;
use Mojo::Base -signatures;
use Test::MockModule;
use Mojo::File qw(tempdir path);
use File::Copy::Recursive qw(dircopy);

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use OpenQA::Test::TimeLimit '8';
use OpenQA::Test::Case;

OpenQA::Test::Case->new->init_data;

my $utils_mock = Test::MockModule->new('OpenQA::Utils');
my $tempdir = tempdir("$FindBin::Script-XXXX", TMPDIR => 1);
my $opensuse_src = path($FindBin::Bin, '..', 'data', 'openqa', 'share', 'tests', 'opensuse')->realpath;
my $opensuse_dest = $tempdir->child('opensuse');
dircopy($opensuse_src, $opensuse_dest) or die "copy failed: $!";

$utils_mock->redefine(
    testcasedir => sub ($distri = undef, $version = undef, $rootfortests = undef) {
        return $tempdir->child($distri) if defined $distri;
        return "$tempdir";
    });

my $t = Test::Mojo->new('OpenQA::WebAPI');
$t->app->config->{rate_limits}->{search} = 20;

subtest 'Perl modules' => sub {
    $t->get_ok('/api/v1/experimental/search?q=timezone', 'search successful');
    $t->json_is('/error' => undef, 'no errors');
    $t->json_is(
        '/data/results/code/0' => {occurrence => 'opensuse/tests/installation/installer_timezone.pm'},
        'module found'
    );
    $t->json_is(
        '/data/results/code/1' => {
            occurrence => 'opensuse/tests/installation/installer_timezone.pm',
            contents => qq{    3 # Summary: Verify timezone settings page\n}
              . qq{   10     assert_screen 'inst-timezone', 125 || die 'no timezone';}
        },
        'contents found'
    );
};

subtest 'Python modules' => sub {
    $t->get_ok('/api/v1/experimental/search?q=search', 'search successful');
    $t->json_is('/error' => undef, 'no errors');
    $t->json_is('/data/results/code/0' => {occurrence => 'opensuse/tests/openQA/search.py'}, 'module found');
    $t->json_is(
        '/data/results/code/1' => {
            occurrence => 'opensuse/tests/openQA/search.py',
            contents => qq{    6     assert_and_click('openqa-search')\n}
              . qq{    9     assert_screen('openqa-search-results')}
        },
        'contents found'
    );
};
subtest 'Job modules' => sub {
    my $schema = $t->app->schema;
    my $job = $schema->resultset('Jobs')->create(
        {
            TEST => 'lorem',
        });
    $schema->resultset('JobModules')->create(
        {
            job_id => $job->id,
            script => 'tests/lorem/ipsum.pm',
            category => 'lorem',
            name => 'ipsum',
        });
    $schema->resultset('JobModules')->create(
        {
            job_id => $job->id,
            script => 'tests/lorem/ipsum_dolor.py',
            category => 'lorem',
            name => 'ipsum_dolor',
        });
    $t->get_ok('/api/v1/experimental/search?q=ipsum', 'search successful');
    $t->json_is('/error' => undef, 'no errors');
    $t->json_is(
        '/data/results/modules/0' => {
            occurrence => 'lorem',
            contents => "tests/lorem/ipsum.pm\n" . 'tests/lorem/ipsum_dolor.py',
            job_id => $job->id
        },
        'job module found'
    );
    $t->json_is(
        '/data/total_count' => 1,
        'no additional job module found'
    );

    for my $q ('%25%25%25', '___', '%5C%5C%5C') {
        $t->get_ok("/api/v1/experimental/search?q=$q", 'search successful');
        $t->json_is('/data/results/modules' => [], "SQL wildcards in '$q' are interpreted literally");
    }
    $t->get_ok('/api/v1/experimental/search?q=m_d', 'search successful');
    $t->json_is('/data/results/modules/0/contents' => 'tests/lorem/ipsum_dolor.py', 'literal "_" matches');
};

subtest 'Job templates' => sub {
    my $schema = $t->app->schema;
    my $group = $schema->resultset('JobGroups')->create({name => 'Cool Group'});
    my $product = $schema->resultset('Products')
      ->create({name => 'Awesome Product', arch => 'arm64', distri => 'AwesomeOS', flavor => 'cherry'});
    my $test_suites = $schema->resultset('TestSuites');
    my $test_suite_banana = $test_suites->create({name => 'banana'});
    my $machine = $schema->resultset('Machines')->create({name => 'arm64', backend => 'qemu'});
    my $job_templates = $schema->resultset('JobTemplates');
    $job_templates->create(
        {
            name => 'fancy-example',
            description => 'Very posh',
            group_id => $group->id,
            product_id => $product->id,
            test_suite_id => $test_suite_banana->id,
            machine_id => $machine->id
        });
    $t->get_ok('/api/v1/experimental/search?q=fancy', 'search successful');
    $t->json_is('/error' => undef, 'no errors');
    $t->json_is(
        '/data/results/templates/0' => {occurrence => 'Cool Group', contents => "fancy-example\nVery posh"},
        'job template found'
    );
    $t->json_is(
        '/data/total_count' => 1,
        'no additional job template found'
    );

    my $test_suite_apple = $test_suites->create({name => 'apple'});
    my $job_template = $job_templates->create(
        {
            group_id => $group->id,
            product_id => $product->id,
            test_suite_id => $test_suite_apple->id,
            machine_id => $machine->id
        });
    $t->get_ok('/api/v1/experimental/search?q=apple', 'search successful');
    $t->json_is('/error' => undef, 'no errors');
    $t->json_is(
        '/data/results/templates/0' => {occurrence => 'Cool Group', contents => "apple\n"},
        'job template was found by using test suite name'
    );

    $job_template->update({name => 'fancy-example-2'});
    $t->get_ok('/api/v1/experimental/search?q=fancy-example', 'search successful');
    $t->json_is(
        '/data/results/templates/0' =>
          {occurrence => 'Cool Group', contents => "fancy-example\nVery posh\nfancy-example-2\n"},
        'two job templates were found by using the job template name'
    );
};

subtest 'Limits' => sub {
    $t->app->config->{global}->{search_results_limit} = 1;
    $t->get_ok('/api/v1/experimental/search?q=test', 'Extensive search with limit')->status_is(200);
    $t->json_is('/data/results/templates/1' => undef, 'capped at one match');

    $t->app->config->{global}->{search_results_limit} = 50000;
    $t->app->config->{global}->{search_row_limit} = 1;
    $t->get_ok('/api/v1/experimental/search?q=fancy-example', 'search with row limit')->status_is(200);
    $t->json_is(
        '/data/results/templates/0' => {occurrence => 'Cool Group', contents => "fancy-example\nVery posh"},
        'only one row fetched from the database'
    );

    $t->app->config->{global}->{search_row_limit} = 0;
    $t->get_ok('/api/v1/experimental/search?q=fancy-example', 'search with zero row limit')->status_is(200);
    $t->json_is('/data/results/modules' => [], 'no job module rows fetched');
    $t->json_is('/data/results/templates' => [], 'no job template rows fetched');
    $t->app->config->{global}->{search_row_limit} = 1000;
};

subtest 'Errors' => sub {
    $t->get_ok('/api/v1/experimental/search', 'Search succesful');
    $t->json_is('/error' => 'Erroneous parameters (q missing)', 'no search terms results in error');

    for my $q ('', '%20%20%20%20', 'ab', '%20ab%20') {
        $t->get_ok("/api/v1/experimental/search?q=$q")->status_is(400, "too short query '$q' rejected");
        $t->json_is('/error' => 'Search query must be at least 3 characters long', "error for too short query '$q'");
    }

    $t->get_ok('/api/v1/experimental/search?q=import%20*', 'wildcard is interpreted literally');
    $t->json_is(
        '/data/results/code/0' => {
            occurrence => 'opensuse/tests/openQA/search.py',
            contents => '    1 from testapi import *',
        },
        '* finds literal *'
    );

    $t->get_ok('/api/v1/experimental/search?q=--invert-match', 'search successful');
    $t->json_is('/data/results/code' => [], 'keywords are not interpreted as git grep options');

    $t->app->config->{rate_limits}->{search} = 3;
    $t->get_ok('/api/v1/experimental/search?q=timezone', 'Search succesful') for (1 .. 3);
    $t->json_is('/error' => 'Rate limit exceeded', 'rate limit triggered');
};

done_testing();
