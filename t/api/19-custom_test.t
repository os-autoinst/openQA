#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use Mojo::Base -signatures;
use Mojo::File qw(path tempdir);
use File::Copy::Recursive qw(dircopy);
use Test::Mojo;
use Test::MockModule;
use Test::Warnings ':report_warnings';
use OpenQA::Test::TimeLimit '10';
use OpenQA::Test::Case;
use OpenQA::Test::Client 'client';
use OpenQA::CustomTest qw(TEST_MODULE test_module_name);

my $tempdir = tempdir("$FindBin::Script-XXXX", TMPDIR => 1);
$ENV{OPENQA_BASEDIR} = $tempdir;
path($tempdir, 'openqa/db')->make_path;
my $factory = path($tempdir, 'openqa/share/factory');
dircopy("$FindBin::Bin/../data/openqa/share/factory", $factory);
OpenQA::Test::Case->new->init_data(fixtures_glob => '01-jobs.pl 03-users.pl');
my $t = Test::Mojo->new('OpenQA::WebAPI');
my $jobs = $t->app->schema->resultset('Jobs');
$jobs->find(99937)->settings->create($_)
  for (
    {key => 'PUBLISH_HDD_1', value => 'published.qcow2'},
    {key => 'START_AFTER_TEST', value => 'create_hdd'},
    {key => 'ASSET_1', value => 'misc.xml'},
    {key => 'RETRY', value => '3'},
    {key => 'SCHEDULE', value => 'boot'},
    {key => '_SECRET_TOKEN', value => 'secret'});
$jobs->find(99937)->register_assets_from_settings;
$jobs->find(99946)->settings->create({key => 'HDD_2', value => 'missing.qcow2'});
my (@downloads, @clones);
my $gru = Test::MockModule->new('OpenQA::Shared::Plugin::Gru');
$gru->redefine(enqueue_download_jobs => sub { push @downloads, $_[1] });
$gru->redefine(enqueue_git_clones => sub { push @clones, $_[1] });
my $generic_module = test_module_name(TEST_MODULE, 'python');
my $url = '/api/v1/custom_tests';

subtest 'permissions' => sub {
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(403, 'anonymous users cannot create custom test jobs');
    client($t, apikey => 'LANCELOTKEY01', apisecret => 'MANYPEOPLEKNOW');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(403, 'non-operator users cannot create custom test jobs');
    client($t);
};

subtest 'config module of the test distribution' => sub {
    local $t->app->config->{custom_test}->{module} = 'tests/console/custom_test';
    $t->post_ok($url, form => {dry_run => 1, HDD_1 => 'foo.qcow2', schedule => 'boot'})
      ->status_is(200, 'dry run with configured module')->json_is('/code' => undef, 'no generated code')
      ->json_is('/settings/SCHEDULE' => 'boot,tests/console/custom_test', 'configured module scheduled');
    ok !exists $t->tx->res->json('/settings')->{ASSET_1}, 'no module asset added';
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2'})
      ->status_is(200, 'configured module needs no CUSTOM_TEST settings');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => ''})->status_is(200, 'empty base job ID ignored');
};

subtest 'invalid requests' => sub {
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => 12345})->status_is(400, 'non-existing base job rejected')
      ->json_is('/error' => 'Job does not exist');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => '6034298haha'})
      ->status_is(400, 'base job ID with trailing garbage rejected')->json_is('/error' => 'Invalid job ID');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => '0'})->status_is(400, 'zero base job ID rejected')
      ->json_is('/error' => 'Invalid job ID');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => ' 42'})
      ->status_is(400, 'base job ID with leading whitespace rejected')->json_is('/error' => 'Invalid job ID');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => '+42'})->status_is(400, 'signed base job ID rejected')
      ->json_is('/error' => 'Invalid job ID');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => '9223372036854775808'})
      ->status_is(400, 'base job ID above the bigint maximum rejected')->json_is('/error' => 'Invalid job ID');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => '9' x 30})
      ->status_is(400, 'base job ID with more digits than a bigint rejected')->json_is('/error' => 'Invalid job ID');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', job => '9223372036854775807'})
      ->status_is(400, 'base job ID at the bigint boundary reaches the database')
      ->json_is('/error' => 'Job does not exist');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2'})->status_is(400, 'request without anything to test rejected')
      ->json_like('/error' => qr/Specify custom test module code or at least one of CUSTOM_TEST_URL/);
    $t->post_ok($url, form => {CUSTOM_TEST_URL => 'https://example.org/r'})->status_is(400, 'missing image rejected')
      ->json_is('/error' => 'Specify the image to boot, e.g. HDD_1 or ISO');
    $t->post_ok($url, form => {ISO => 'dvdsize42.iso', code => 'print 1', language => 'ruby'})
      ->status_is(400, 'unsupported language rejected')->json_like('/error' => qr/Unsupported language .ruby./);
    $t->post_ok($url, form => {job => 99946, CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(400, 'base job with missing assets rejected')
      ->json_is('/error' => 'Missing assets: hdd/missing.qcow2');
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', CUSTOM_TEST_URL => 'https://example.org/r', TEST => 'in valid$'})
      ->status_is(400, 'invalid test name override rejected')->json_like('/error' => qr/settings are invalid: TEST/);
};

subtest 'dry run uses configured test distribution' => sub {
    my $job_count = $jobs->count;
    my @modules_before = $factory->child('other')->list;
    $t->post_ok($url, form => {dry_run => 1, HDD_1 => 'foo.qcow2', CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(200, 'dry run succeeded')->json_is('/code' => TEST_MODULE, 'generic Python test module returned')
      ->json_is('/language' => 'python', 'generic module language is Python')
      ->json_is('/missing_assets' => [], 'no missing assets');
    my $settings = $t->tx->res->json('/settings');
    is $settings->{SCHEDULE}, "tests/boot,$generic_module", 'config boot module plus generic test module scheduled';
    is $settings->{ASSET_1}, $generic_module, 'module added as asset';
    is $settings->{DISTRI}, 'example', 'DISTRI from config';
    like $settings->{CASEDIR}, qr/os-autoinst-distri-example/, 'CASEDIR from config';
    is $settings->{ARCH}, 'x86_64', 'ARCH from config';
    is $settings->{TEST}, 'custom_test', 'test name from config';
    is $settings->{CUSTOM_TEST_URL}, 'https://example.org/r', 'override applied';
    is $settings->{_TRIGGER_JOB_DONE_HOOK}, 0, 'job done hooks disabled for intentional failures';
    is_deeply [$factory->child('other')->list], \@modules_before, 'dry run does not store test module';
    is $jobs->count, $job_count, 'dry run does not create a job';
};

subtest 'instance defaults from config' => sub {
    local $t->app->config->{custom_test}->{console} = 'root-console';
    local $t->app->config->{custom_test}->{qemucpu} = 'host';
    local $t->app->config->{custom_test}->{DESKTOP} = 'textmode';
    local $t->app->config->{custom_test}->{desktop} = 'leaked';
    $t->post_ok($url, form => {dry_run => 1, HDD_1 => 'foo.qcow2', CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(200, 'dry run with instance defaults')->json_is('/settings/CUSTOM_TEST_CONSOLE' => 'root-console')
      ->json_is('/settings/QEMUCPU' => 'host')
      ->json_is('/settings/DESKTOP' => 'textmode', 'upper case key passed through')
      ->json_is('/settings/desktop' => undef, 'lower case key of the same name ignored');
};

subtest 'lifecycle rules reject custom test jobs' => sub {
    local $t->app->config->{job_settings_lifecycle}
      = {rule_error => 'BAD_SETTING:=~foo:error:BAD_SETTING is not allowed'};
    delete $t->app->config->{misc_limits}->{job_settings_lifecycle_rules};
    $t->post_ok(
        $url,
        form => {
            HDD_1 => 'foo.qcow2',
            CUSTOM_TEST_URL => 'https://example.org/r',
            BAD_SETTING => 'foo_val',
        }
    )->status_is(400, 'error-level setting rejected')
      ->json_like('/error' => qr/Setting 'BAD_SETTING' with value 'foo_val' is rejected by a lifecycle rule/);
    delete $t->app->config->{misc_limits}->{job_settings_lifecycle_rules};
};

subtest 'job with generic test module created' => sub {
    $t->post_ok($url, form => {HDD_1 => 'foo.qcow2', CUSTOM_TEST_URL => 'https://example.org/r', schedule => 'boot'})
      ->status_is(200, 'custom test job created')->json_is('/test_module' => $generic_module);
    my $job = $jobs->find($t->tx->res->json('/id'));
    my $settings = $job->settings_hash;
    is $job->TEST, 'custom_test', 'test name of created job';
    is $job->group_id, undef, 'created job is not part of a job group';
    is $settings->{CUSTOM_TEST_URL}, 'https://example.org/r', 'test URL stored';
    is $settings->{SCHEDULE}, "boot,$generic_module", 'boot module plus generic test module scheduled';
    is $factory->child("other/$generic_module")->slurp, TEST_MODULE, 'generic test module stored as asset';
    ok $job->jobs_assets->search({'asset.name' => $generic_module}, {join => 'asset'})->count,
      'test module registered as asset of the job';
};

subtest 'job with custom test module code created in all supported languages' => sub {
    my %codes = (
        perl => "use Mojo::Base 'basetest';\nsub run {}\n1;\n",
        python => "from testapi import *\n\n\ndef run(self):\n    pass\n",
        lua => qq{use("testapi")\n\nfunction run(self)\nend\n}
    );
    for my $language (sort keys %codes) {
        my $module = test_module_name($codes{$language}, $language);
        $t->post_ok($url,
            form => {ISO => 'dvdsize42.iso', code => $codes{$language}, language => $language, schedule => ''})
          ->status_is(200, "$language test module accepted")->json_is('/test_module' => $module);
        my $job = $jobs->find($t->tx->res->json('/id'));
        is $job->settings_hash->{SCHEDULE}, $module, "$language module scheduled with its file extension";
        like $t->tx->res->json('/test_module'), qr/^custom_test_[0-9a-f]{12}\.(?:pm|py|lua)$/,
          "$language module name is a content-addressed flat file name";
        is $factory->child("other/$module")->slurp('UTF-8'), $codes{$language}, "$language code stored";
    }
};

subtest 'generated test module fails with a clear message' => sub {
    my $dir = tempdir(CLEANUP => 1);
    path($dir, 'testapi.py')->spew(<<~'EOM');
        def get_var(name, default=None):
            return {'CUSTOM_TEST_URL': 'https://example.org/x'}.get(name, default)
        def select_console(*args, **kwargs):
            pass
        def assert_script_run(*args, **kwargs):
            pass
        def script_run(*args, **kwargs):
            return 1
        def upload_logs(*args, **kwargs):
            pass
        EOM
    path($dir, 'driver.py')->spew(<<~'EOM');
        import importlib.util
        import sys
        spec = importlib.util.spec_from_file_location('custom_test', sys.argv[1])
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        try:
            module.run(None)
        except Exception as error:
            print(error)
        EOM
    my $module = path($dir, 'custom_test.py')->spew(TEST_MODULE);
    my $output = qx{PYTHONPATH=$dir python3 $dir/driver.py $module 2>&1};
    like $output, qr/Custom test exited with code 1: the problem reproduces/,
      'generated module reports the reproduction';
};

subtest 'job based on a base job' => sub {
    $t->post_ok($url, form => {job => 99937, CUSTOM_TEST_URL => 'https://example.org/r', _GROUP_ID => 1001})
      ->status_is(200, 'job based on base job created');
    my $job = $jobs->find($t->tx->res->json('/id'));
    my $settings = $job->settings_hash;
    is $job->TEST, 'kde:custom_test', 'test name based on base job test';
    is $job->group_id, 1001, 'job group set via override';
    is $settings->{CLONED_FROM}, $t->ua->server->url->path('/tests/99937')->to_string, 'base job referenced';
    is $settings->{SCHEDULE}, "boot,$generic_module", 'boot module of base job kept';
    is $settings->{_SECRET_TOKEN}, 'secret', 'secret setting inherited';
    ok $settings->{ISO}, 'image inherited';
    ok !exists $settings->{$_}, "$_ not inherited from base job" for qw(PUBLISH_HDD_1 START_AFTER_TEST RETRY);
    $t->post_ok($url, form => {job => $job->id, dry_run => 1, CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(200, 'dry run based on custom test job')->json_is('/settings/TEST' => 'kde:custom_test')
      ->json_is('/settings/ASSET_1' => 'misc.xml', 'unrelated asset kept')
      ->json_is('/settings/ASSET_2' => $generic_module, 'previous custom test module replaced')
      ->json_is('/settings/_SECRET_TOKEN' => '[redacted]', 'inherited secret redacted in dry run');
    $t->post_ok($url, form => {job => '0099937', dry_run => 1, CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(200, 'base job ID with leading zeros accepted')
      ->json_is('/settings/SCHEDULE' => "boot,$generic_module", 'settings of the zero-padded job used');
};

subtest 'asset settings' => sub {
    $t->post_ok($url, form => {ISO_1 => 'dvdsize42.iso', CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(200, 'ISO_1 accepted as image');
    $t->post_ok(
        $url,
        form => {
            dry_run => 1,
            ISO_1_URL => 'http://localhost/dvdsize42.iso',
            CUSTOM_TEST_URL => 'https://example.org/r'
        }
    )->status_is(200, 'image URL without target accepted')
      ->json_is('/settings/ISO_1' => 'dvdsize42.iso', 'image name derived from URL');
    $t->post_ok($url,
        form => {ISO_1_URL => 'http://localhost/missing_iso.iso', CUSTOM_TEST_URL => 'https://example.org/r'})
      ->status_is(200, 'image from URL to be downloaded accepted');
    my $download = $downloads[-1];
    is_deeply [sort keys %$download], ['http://localhost/missing_iso.iso'], 'download of image from URL enqueued';
    like $download->{'http://localhost/missing_iso.iso'}->[0], qr{/iso/missing_iso\.iso$},
      'download target is the image';
};

subtest 'overrides, downloads and Git clones' => sub {
    $t->post_ok($url, form => {job => 99946, CUSTOM_TEST_URL => 'https://example.org/r', HDD_2 => ''})
      ->status_is(200, 'missing asset removed via override');
    $t->post_ok(
        $url,
        form => {
            job => 99946,
            CUSTOM_TEST_URL => 'https://example.org/r',
            HDD_2_URL => 'http://localhost/missing.qcow2',
            CASEDIR => 'https://github.com/os-autoinst/os-autoinst-distri-example.git'
        })->status_is(200, 'missing asset to be downloaded accepted');
    my $download = $downloads[-1];
    is_deeply [sort keys %$download], ['http://localhost/missing.qcow2'], 'download of missing asset enqueued';
    like $download->{'http://localhost/missing.qcow2'}->[0], qr{/hdd/missing\.qcow2$}, 'download target is the image';
    is_deeply [map { "$_" } values %{$clones[-1]}], ['https://github.com/os-autoinst/os-autoinst-distri-example.git'],
      'clone of custom CASEDIR enqueued';
};

done_testing;
