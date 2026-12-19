#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use Mojo::File qw(path tempdir);
use File::Copy::Recursive qw(dircopy);
use Test::Mojo;
use Test::Warnings ':report_warnings';
use OpenQA::Test::TimeLimit '20';
use OpenQA::Test::Case;
use OpenQA::SeleniumTest;

my $tempdir = tempdir("$FindBin::Script-XXXX", TMPDIR => 1);
$ENV{OPENQA_BASEDIR} = $tempdir;
path($tempdir, 'openqa/db')->make_path;
dircopy("$FindBin::Bin/../data/openqa/share/factory", path($tempdir, 'openqa/share/factory'));
my $schema = OpenQA::Test::Case->new->init_data(fixtures_glob => '01-jobs.pl 03-users.pl');
$schema->resultset('Jobs')->find(99937)->settings->create({key => 'SCHEDULE', value => 'boot'});
driver_missing unless my $driver = call_driver;
my $url = OpenQA::SeleniumTest::get_mojo_url;

sub flash_text () { $driver->find_element('#flash-messages')->get_text }
sub editor_code () { $driver->execute_script('return window.customTestCodeEditor.getValue()') }

subtest 'navigation to form' => sub {
    $driver->get("$url/tests/create/custom_test");
    like flash_text, qr/request operator/, 'permission warning shown for non-operator users';
    $driver->get("$url/login");
    $driver->find_element_by_id('create-tests-action')->click;
    $driver->find_element_by_link_text('Custom test')->click;
    $driver->title_is('openQA: Create custom test job', 'on page to create custom test job via navbar');
    is element_prop('create-custom-test-job'), '', 'no base job pre-filled';
    $driver->get("$url/tests/99937");
    $driver->find_element_by_id('create-custom-test')->click;
    $driver->title_is('openQA: Create custom test job', 'on page to create custom test job via job details');
    is element_prop('create-custom-test-job'), '99937', 'base job pre-filled from job details';
    is element_prop('create-custom-test-schedule'), 'boot', 'schedule of the base job pre-filled';
    $driver->get("$url/tests/create/custom_test?job=99937haha");
    $driver->title_is('openQA: Create custom test job', 'page with malformed base job ID rendered');
    is element_prop('create-custom-test-schedule'), 'tests/boot',
      'malformed base job ID falls back to the configured schedule';
};

subtest 'invalid input shows errors' => sub {
    $driver->get("$url/tests/create/custom_test?job=99937");
    $driver->execute_script('document.getElementById("create-custom-test-job").value = "foo"');
    $driver->find_element_by_id('create-custom-test-preview-button')->click;
    like flash_text, qr/Specify the ID or URL of the base job/, 'error for invalid base job';
    $driver->execute_script(
        'document.getElementById("create-custom-test-job").value = "https://openqa.example/tests/12345#details"');
    $driver->find_element_by_id('create-custom-test-preview-button')->click;
    wait_for_ajax msg => 'preview of non-existing job';
    like flash_text, qr/Unable to create custom test job: Job does not exist/, 'error for non-existing base job';
    $driver->get("$url/tests/create/custom_test?job=99937");
    $driver->find_element_by_id('create-custom-test-preview-button')->click;
    wait_for_ajax msg => 'preview without test';
    like flash_text, qr/Specify custom test module code or at least one of CUSTOM_TEST_URL/,
      'error without custom test';
    $driver->get("$url/tests/create/custom_test");
    $driver->find_element_by_id('create-custom-test-url')->send_keys('https://example.org/test.sh');
    $driver->find_element_by_id('create-custom-test-preview-button')->click;
    wait_for_ajax msg => 'preview without image';
    like flash_text, qr/Specify the image to boot/, 'error without image';
    $driver->find_element_by_id('create-custom-test-settings')->send_keys('lower=case');
    $driver->find_element_by_id('create-custom-test-preview-button')->click;
    like flash_text, qr/Invalid setting "lower=case"/, 'error for invalid additional setting';
};

subtest 'preview shows settings and generic test module' => sub {
    $driver->execute_script('document.getElementById("create-custom-test-language").value = "lua"');
    $driver->execute_script('document.getElementById("create-custom-test-settings").value = "HDD_1=foo.qcow2"');
    $driver->find_element_by_id('create-custom-test-preview-button')->click;
    wait_for_ajax msg => 'preview';
    my $preview = $driver->find_element_by_id('create-custom-test-preview')->get_text;
    like $preview, qr{CUSTOM_TEST_URL=https://example.org/test.sh}, 'test URL in preview';
    like $preview, qr{HDD_1=foo.qcow2}, 'image in preview';
    like $preview, qr{SCHEDULE=tests/boot,custom_test_}, 'schedule in preview';
    is element_prop('create-custom-test-language'), 'python', 'language select matches the generic Python module';
    like editor_code, qr/get_var\('CUSTOM_TEST_URL'/, 'generic Python test module shown in editor';
};

subtest 'job with generic test module created' => sub {
    $driver->execute_script('document.getElementById("flash-messages").innerHTML = ""');
    $driver->execute_script('document.getElementById("create-custom-test-language").value = "python"');
    $driver->execute_script(
'document.getElementById("create-custom-test-settings").value = "HDD_1=foo.qcow2\\nBUILD=bsc1234\\nCASEDIR=/tmp/custom-test"'
    );
    $driver->find_element('#create-custom-test-form button[type="submit"]')->click;
    wait_for_ajax msg => 'job creation';
    like flash_text, qr/Custom test job \d+ has been created/, 'note about success';
    $driver->find_element('#flash-messages a')->click;
    like $driver->get_title, qr/custom_test/, 'on details page of created job';
    my $job = $schema->resultset('Jobs')->search({TEST => 'custom_test'})->first;
    is $job->settings_hash->{BUILD}, 'bsc1234', 'additional setting applied';
    like $job->settings_hash->{SCHEDULE}, qr/\.py$/,
      'previewed generic module stays Python after changing the language';
};

subtest 'job with uploaded Python test module created' => sub {
    my $module = path($tempdir, 'custom.py')->spew("from testapi import *\n\n\ndef run(self):\n    pass\n");
    $driver->get("$url/tests/create/custom_test?job=99937");
    $driver->find_element_by_id('create-custom-test-settings')->send_keys('CASEDIR=/tmp/custom-test');
    $driver->find_element_by_id('create-custom-test-code-file')->send_keys("$module");
    wait_until sub { element_prop('create-custom-test-language') eq 'python' }, 'Python language selected from file';
    wait_until sub { editor_code =~ /from testapi import/ }, 'uploaded test module loaded into editor';
    $driver->find_element('#create-custom-test-form button[type="submit"]')->click;
    wait_for_ajax msg => 'job creation with custom test module';
    like flash_text, qr/Custom test job \d+ has been created/, 'note about success';
    my $job = $schema->resultset('Jobs')->search({TEST => 'kde:custom_test'})->first;
    like $job->settings_hash->{SCHEDULE}, qr/\.py$/, 'Python test module scheduled with file extension';
};

subtest 'editor uses dark theme in dark mode' => sub {
    $driver->get("$url/tests/create/custom_test");
    $driver->execute_script("document.cookie = 'theme=dark; path=/'");
    $driver->refresh();
    my @editors = $driver->find_elements('#create-custom-test-form .ace_editor');
    is scalar @editors, 1, 'editor shown';
    like $editors[0]->get_attribute('class'), qr/\bace-tomorrow-night-bright\b/, 'editor uses dark theme';
    $driver->execute_script("document.cookie = 'theme=; Max-Age=0; path=/'");
};

kill_driver;
done_testing;
