#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Test::Mojo;
use Test::Warnings ':report_warnings';
use OpenQA::Test::Case;
use OpenQA::Test::TimeLimit '15';
use OpenQA::Task::Needle::Save;
use Mojo::File qw(tempdir);
use Test::MockObject;

my $test_case = OpenQA::Test::Case->new;
$test_case->init_data(fixtures_glob => '01-jobs.pl 03-users.pl 05-job_modules.pl');
my $t = Test::Mojo->new('OpenQA::WebAPI');

use Test::MockModule;
my $mock_gru = Test::MockModule->new('OpenQA::Shared::Plugin::Gru');
my $gru_result;
$mock_gru->redefine(
    'enqueue_and_keep_track',
    sub ($self, %args) {
        return Mojo::Promise->new->resolve($gru_result // {json_data => {tags => ['foo']}});
    });

sub save_needle_task ($needle_dir, $needlename, $needle_json, $instance_config = undef) {
    $t->app->config->{needles} = $instance_config if defined $instance_config;
    my (@finished, @failed);
    my $fake_job = Test::MockObject->new();
    $fake_job->mock(finish => sub { push @finished, $_[1] });
    $fake_job->mock(fail => sub { push @failed, $_[1] });
    OpenQA::Task::Needle::Save::_save_needle(
        $t->app,
        $fake_job,
        {
            job_id => 99946,
            user_id => 1,
            needledir => $needle_dir,
            needlename => $needlename,
            needle_json => $needle_json,
            imagedir => '/nonexistent',
            imagename => "$needlename.png",
        });
    return {finished => \@finished, failed => \@failed};
}

my $valid_json = '{"area": [{"xpos": 0, "ypos": 0, "width": 1, "height": 1, "type": "match"}], "tags": ["tag1"]}';

my $config_dir = tempdir()->make_path;
my $config_counter = 0;

sub instance_config ($yaml) {
    my $file = $config_dir->child('needle-validation-' . ++$config_counter . '.yaml');
    $file->spew($yaml);
    return {validation_config => $file->to_string};
}

subtest 'the save_needle task applies the configured validation rules' => sub {
    my $needle_dir = tempdir()->make_path;
    my $block = instance_config("validation: block\nvalidation_rules: [timestamp, workaround_bugref]\n");

    is scalar(@{save_needle_task($needle_dir, 'needle-20260813', $valid_json, $block)->{finished}}), 0,
      'Continue saving a needle that passes every rule';

    my $blocked = save_needle_task($needle_dir, 'needle-sle12', $valid_json, $block)->{finished};
    is scalar(@$blocked), 1, 'Refuse to save a needle failing a rule';
    like $blocked->[0]{validation_errors}[0], qr/missing or invalid timestamp suffix/,
      'Report the rule the needle fails';

    is scalar(
        @{
            save_needle_task($needle_dir, 'needle-sle12', $valid_json, instance_config("validation: disabled\n"))
              ->{finished}}
      ),
      0,
      'Save a needle failing a rule while validation is disabled';

    my @logged;
    my $log_mock = Test::MockModule->new('Mojo::Log');
    $log_mock->redefine(warn => sub { push @logged, $_[-1] });
    my $warn
      = save_needle_task($needle_dir, 'needle-sle12', $valid_json,
        instance_config("validation: warn\nvalidation_rules: [timestamp]\n"));
    is scalar(@{$warn->{finished}}), 0, 'Save a needle failing a rule in warn mode';
    like $warn->{failed}[0]{error}, qr/Image needle-sle12\.png could not be found/,
      'Reach the image lookup instead of failing validation';
    like "@logged", qr/needle-sle12.*failed validation/, 'Log the violation in warn mode';
    $log_mock->unmock('warn');
};

subtest 'the save_needle task applies the rules of the needle repository' => sub {
    my $needle_dir = tempdir()->make_path;
    my $config_file = $needle_dir->child('.openqa-needle-validation.yaml');
    my $instance_config = instance_config("validation: block\nvalidation_rules: [timestamp]\n");

    $config_file->spew("validation: disabled\n");
    is scalar(@{save_needle_task($needle_dir, 'needle-sle12', $valid_json, $instance_config)->{finished}}), 0,
      'Keep saving a needle the repository configuration exempts from validation';

    $config_file->spew("validation: block\nvalidation_rules:\n  - timestamp\n");
    my $blocked = save_needle_task($needle_dir, 'needle-sle12', $valid_json,
        instance_config("validation: disabled\nvalidation_rules: [timestamp]\n"))->{finished};
    is scalar(@$blocked), 1, 'Refuse to save a needle the repository configuration rejects';
    like $blocked->[0]{validation_errors}[0], qr/missing or invalid timestamp suffix/,
      'Report the rule of the repository configuration';
};

subtest 'needle validation in Step controller' => sub {
    $t->post_ok('/login', form => {user => 'Demo'})->status_is(302, 'Successful login establishes user session');

    $t->get_ok('/tests/99946/modules/installer_timezone/steps/1/edit')
      ->status_is(200, 'Successfully retrieve edit page');
    my $csrf = $t->tx->res->dom->at('meta[name="csrf-token"]')->attr('content');
    ok $csrf, 'Found CSRF token in meta tag';

    my $post_save = sub ($name) {
        return $t->post_ok(
            '/tests/99946/modules/installer_timezone/steps/1/',
            {'X-CSRF-TOKEN' => $csrf},
            form => {needlename => $name, imagename => "$name.png", json => '{}'});
    };

    $gru_result = {validation_errors => ["Needle 'needle-sle12' has missing or invalid timestamp suffix!"]};
    $post_save->('needle-sle12')->status_is(400, 'Answer HTTP 400 for a needle the save task refused')
      ->json_like('/error', qr/missing or invalid timestamp suffix/, 'Verify response contains the validation error')
      ->json_like(
        '/validation_errors/0',
        qr/missing or invalid timestamp suffix/,
        'Verify response carries the errors as a list'
      );

    $gru_result = {success => 'Needle created', json_data => {tags => ['foo']}, validation_warnings => ['warning']};
    $post_save->('needle-20260813')->status_is(200, 'Accept a needle saved with validation warnings')
      ->json_is('/validation_warnings/0', 'warning', 'Pass the validation warnings of the task result through');

    $gru_result = {json_data => {tags => ['foo']}};
    $post_save->('needle-20260813')->status_is(200, 'Accept a needle saved without validation findings');
};

done_testing;
