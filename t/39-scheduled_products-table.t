#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Test::Mojo;
use Test::Warnings ':report_warnings';
use Test::MockModule;
use Test::MockObject;
use Test::Output qw(combined_like);
use OpenQA::Jobs::Constants;
use OpenQA::Schema::Result::ScheduledProducts qw(ADDED SCHEDULED SCHEDULING CANCELLING CANCELLED FATAL_ERROR);
use OpenQA::Test::TimeLimit '6';
use OpenQA::Test::Case;
use OpenQA::Utils;
use DateTime;
use HTTP::Status qw(:constants);

OpenQA::Test::Case->new->init_data;
my $t = Test::Mojo->new('OpenQA::WebAPI');

my $schema = $t->app->schema;
my $scheduled_products = $schema->resultset('ScheduledProducts');
my $users = $schema->resultset('Users');
my $user = $users->create_user('foo');
my %settings = (
    distri => 'openSUSE',
    version => '15.1',
    flavor => 'DVD',
    arch => 'x86_64',
    build => 'foo',
    settings => {some => 'settings'},
    user_id => $user->id,
);

my $signal_guard = Test::MockObject->new->mock(retry => sub { undef });
my $scheduled_products_mock = Test::MockModule->new('OpenQA::Schema::Result::ScheduledProducts');
$scheduled_products_mock->redefine(_generate_jobs => undef);    # prevent job creation

my $scheduled_product;
my ($sp1, $sp2, $sp3);
subtest 'handling assets with invalid name' => sub {
    $sp1 = $scheduled_product = $scheduled_products->create(\%settings);
    $schema->txn_begin;
    is_deeply
      $scheduled_product->schedule_iso({REPO_0 => ''}, $signal_guard),
      {error => 'Asset type and name must not be empty.'},
      'schedule_iso prevents adding assets with empty name',
      ;
    $schema->txn_rollback;

    like $scheduled_product->schedule_iso({_DEPRIORITIZEBUILD => 1, TEST => 'foo'}, undef)->{error},
      qr/One must not specify TEST and _DEPRIORITIZEBUILD.*/,
      'schedule_iso prevents deprioritization/obsoletion when scheduling single scenario';

    $scheduled_product->discard_changes;
    is $scheduled_product->status, SCHEDULED, 'product marked as scheduled, though';

    $sp2 = $scheduled_product = $scheduled_products->create(\%settings);
    is_deeply
      $scheduled_product->schedule_iso({REPO_0 => 'invalid'}, $signal_guard),
      {
        successful_job_ids => [],
        failed_job_info => [],
      },
      'schedule_iso allows non-existent assets though',
      ;

    $scheduled_product->discard_changes;
    is $scheduled_product->status, SCHEDULED, 'product marked as scheduled, though';
};

subtest '_FAIL_IF_NO_JOBS fails on empty schedule but preserves product' => sub {
    my $fail_sp = $scheduled_products->create(\%settings);
    my $sp_id = $fail_sp->id;
    is_deeply
      $fail_sp->schedule_iso({REPO_0 => 'invalid', _FAIL_IF_NO_JOBS => 1}, $signal_guard),
      {error => 'No jobs scheduled.', error_code => HTTP_BAD_REQUEST},
      'schedule_iso fails on no jobs scheduled when _FAIL_IF_NO_JOBS is set';
    my $found = $scheduled_products->find($sp_id);
    ok $found, 'scheduled product is not deleted from DB';
    is $found->status, FATAL_ERROR, 'status is FATAL_ERROR';
    is_deeply $found->results, {error => 'No jobs scheduled.', error_code => HTTP_BAD_REQUEST}, 'results contain error';
};

is $scheduled_product->schedule_iso(\%settings, $signal_guard), undef, 'scheduling the same product again prevented';

subtest 'asset registration on scheduling' => sub {
    my $assets = $schema->resultset('Assets');
    my %asset_info = (type => 'iso', name => 'dvdsize42.iso');
    $schema->storage->dbh->prepare('delete from assets where name = ? ')->execute('dvdsize42.iso');
    is $assets->find(\%asset_info), undef, 'dvdsize42.iso is not known yet';
    $sp3 = $scheduled_product = $scheduled_products->create(\%settings);
    $scheduled_product->schedule_iso({ISO => 'dvdsize42.iso'}, $signal_guard);
    is $assets->find(\%asset_info)->size, 42, 'dvdsize42.iso has known size';
    $scheduled_product->discard_changes;
};

my $test_job = $scheduled_product->jobs->create({TEST => 'testjob'});
subtest 'cancellation after product has been scheduled' => sub {
    is $scheduled_product->cancel('test reason 1'), 1, 'cancel returns the number of affected jobs';
    $scheduled_product->discard_changes;
    $test_job->discard_changes;
    is $scheduled_product->status, CANCELLED, 'scheduled product has been cancelled';
    is $test_job->state, CANCELLED, 'test job has been cancelled';
    is $test_job->result, USER_CANCELLED, 'test job treated as cancelled by the user';
    is $test_job->reason, 'scheduled product cancelled: test reason 1', 'cancellation reason assigned to test job';
};

subtest 'cancellation while product is still scheduling' => sub {
    # trigger cancellation when the scheduled product is still scheduling jobs
    $scheduled_product->update({status => SCHEDULING});
    $test_job->update({state => SCHEDULED, result => NONE});
    $scheduled_product->cancel('test reason 2');
    $scheduled_product->discard_changes;
    $test_job->discard_changes;
    is $scheduled_product->status, CANCELLING, 'scheduled product is cancelling';
    is $test_job->state, SCHEDULED, 'test job still scheduled';

    # assume scheduling jobs has been concluded
    $scheduled_product->set_done({the => 'result'});
    $scheduled_product->discard_changes;
    $test_job->discard_changes;
    is $scheduled_product->status, CANCELLED, 'scheduled product has been cancelled';
    is $test_job->state, CANCELLED, 'test job has been cancelled';
    is $test_job->result, USER_CANCELLED, 'test job treated as cancelled by the user';
    is $test_job->reason, 'scheduled product cancelled: test reason 2', 'cancellation reason assigned to test job';
};

subtest 'cancellation also affects clones' => sub {
    my $cloned_job = $test_job->auto_duplicate;
    $test_job->update({state => UPLOADING, result => NONE});
    $cloned_job->update({state => ASSIGNED, result => NONE});
    $scheduled_product->update({status => SCHEDULED});
    $scheduled_product->cancel('test reason 3');
    $test_job->discard_changes;
    $cloned_job->discard_changes;
    is $test_job->state, CANCELLED, 'test job has been cancelled';
    is $test_job->result, USER_CANCELLED, 'test job treated as cancelled by the user';
    is $test_job->reason, 'scheduled product cancelled: test reason 3', 'cancellation reason assigned to test job';
    is $cloned_job->state, CANCELLED, 'cloned job has been cancelled';
    is $cloned_job->result, USER_CANCELLED, 'cloned job treated as cancelled by the user';
    is $cloned_job->reason, 'scheduled product cancelled: test reason 3', 'cancellation reason assigned to cloned job';
    is $test_job->cancel_whole_clone_chain(USER_CANCELLED), 0, 'invoking cancel again is possible but returns zero';
    is $cloned_job->cancel_whole_clone_chain(USER_CANCELLED), 0, 'invoking cancel is possible from either direction';
};

subtest 'settings not modified when creating jobs (so it can be retried)' => sub {
    my %settings1 = (TEST => 'job1', GROUP_ID => 1, FOO => 'bar');
    my %settings2 = (TEST => 'job2', GROUP_ID => 2, BAR => 'foo');
    my %settings1_copy = %settings1;
    my %settings2_copy = %settings2;
    my @settings = (\%settings1, \%settings2);
    my @settings_copy = (\%settings1_copy, \%settings2_copy);
    my @ids;
    combined_like {
        $schema->txn_do(sub { $scheduled_product->_create_jobs_in_database(\@settings_copy, [], [], 0, \@ids) });
    }
    qr/invalid group \{"id":1\}.*invalid group \{"id":2\}/s, 'group settings processed';
    is_deeply \@settings_copy, \@settings, 'settings have not been modified' or always_explain \@settings_copy;
    is @ids, 2, 'two jobs created';
};

subtest 'cleanup' => sub {
    $scheduled_products->search({id => $sp1->id})->update({t_created => DateTime->now->subtract(days => 35)});
    $scheduled_products->delete_expired_entries;
    ok !$scheduled_products->find($sp1->id), 'old scheduled product without jobs deleted';
    ok $scheduled_products->find($sp2->id), 'new scheduled product without jobs still present)';
    ok $scheduled_products->find($sp3->id), 'scheduled product with jobs still present';
};

subtest 'handling failed job cancellation' => sub {
    my $jobs_mock = Test::MockModule->new('OpenQA::Schema::ResultSet::Jobs');
    $jobs_mock->redefine(cancel_by_settings => sub { die 'fake error' });
    $schema->txn_begin;
    my $jobs = {settings_result => [{DISTRI => 'foo', VERSION => 'bar', BUILD => '42'}]};
    $scheduled_products_mock->redefine(_generate_jobs => $jobs);
    my $res = $scheduled_product->_schedule_iso({_OBSOLETE => 1}, $signal_guard);
    like "@{$res->{notes}}", qr/.*failed to cancel.*fake error.*/i, 'note added' or always_explain $res;
    $schema->txn_rollback;
};

subtest 'warnings are cleared when the scheduling transaction fails' => sub {
    my $config = $t->app->config;
    $config->{job_settings_lifecycle} = {warn_foo => 'FOO:=~^bar$:warning:FOO is deprecated'};
    delete $config->{misc_limits}->{job_settings_lifecycle_rules};
    my $jobs = {settings_result => [{DISTRI => 'foo', VERSION => 'bar', BUILD => '42', TEST => 'foo', FOO => 'bar'}],};
    $scheduled_products_mock->redefine(_generate_jobs => $jobs);
    my $deps_mock = Test::MockModule->new('OpenQA::Schema::Result::ScheduledProducts');
    $deps_mock->redefine(_create_dependencies_for_job => sub { die "fake failure\n" });
    $schema->txn_begin;
    my $res = $scheduled_product->_schedule_iso({}, $signal_guard);
    is $res->{warnings}, undef, 'no warnings returned when transaction fails';
    like "@{$res->{notes}}", qr/Transaction failed.*fake failure/, 'transaction failure noted' or always_explain $res;
    $schema->txn_rollback;
    $deps_mock->unmock_all;
    delete $config->{job_settings_lifecycle};
    delete $config->{misc_limits}->{job_settings_lifecycle_rules};
};

done_testing();
