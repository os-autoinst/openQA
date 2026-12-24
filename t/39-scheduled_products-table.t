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

subtest 'settings equivalence and reused result mapping' => sub {
    my %params = (
        DISTRI => 'openSUSE',
        VERSION => '15.1',
        FLAVOR => 'DVD',
        ARCH => 'x86_64',
        BUILD => 'equivalent',
        TEST => 'foo',
        _PRIORITY => '50',
        __CI_JOB_URL => 'https://ci.example/1',
    );
    my %columns = (
        distri => $params{DISTRI},
        version => $params{VERSION},
        flavor => $params{FLAVOR},
        arch => $params{ARCH},
        build => $params{BUILD},
    );
    my $create = sub {
        my ($settings, %extra) = @_;
        return $scheduled_products->create({%columns, settings => $settings, user_id => $user->id, %extra});
    };

    my $row = $create->(\%params);
    ok $row->settings_equivalent_to(
        {
            %params,
            __CI_JOB_URL => 'https://ci.example/2',
            _OBSOLETE => 1,
            _ONLY_OBSOLETE_SAME_BUILD => 1,
            _FAIL_IF_NO_JOBS => 1,
            _DEPRIORITIZEBUILD => 1,
            _DEPRIORITIZE_LIMIT => '3',
            _SKIP_CHAINED_DEPS => 1,
            _INCLUDE_CHILDREN => 1,
            _FORCE_DEPRIORITIZEBUILD => 1,
            _FORCE_OBSOLETE => 1,
            _RETURN_OR_SCHEDULE => 1,
        }
      ),
      'volatile and control settings are ignored';
    ok !$row->settings_equivalent_to({%params, _PRIORITY => '51'}), 'changed job setting is not equivalent';
    ok !$row->settings_equivalent_to({%params, EXTRA => 'value'}), 'extra setting is not equivalent';
    my %missing = %params;
    delete $missing{TEST};
    ok !$row->settings_equivalent_to(\%missing), 'missing setting is not equivalent';

    my $newer = $create->({%params, _FAIL_IF_NO_JOBS => 1}, status => FATAL_ERROR);
    my $different = $create->({%params, _PRIORITY => '51'});
    is $scheduled_products->find_equivalent_scheduled_product({%params, _OBSOLETE => 1})->id, $newer->id,
      'newest equivalent product returned regardless of status';
    is $scheduled_products->find_equivalent_scheduled_product({%params, _PRIORITY => '51'})->id, $different->id,
      'newer product with different settings is not selected for the original settings';

    my $success = $create->(
        {%params, BUILD => 'mapping-success'},
        status => SCHEDULED,
        results => {successful_job_ids => [1, 2], failed_job_info => [{job_id => 3}]});
    my ($json, $status) = $success->scheduling_result_response($success->results, HTTP_BAD_REQUEST);
    is_deeply $json,
      {scheduled_product_id => $success->id, count => 2, ids => [1, 2], failed => [{job_id => 3}]},
      'successful stored results mapped to create response';
    is $status, HTTP_OK, 'successful result keeps HTTP 200';

    my $error = $create->(
        {%params, BUILD => 'mapping-error'},
        status => FATAL_ERROR,
        results => {error => 'no templates found', error_code => HTTP_NOT_FOUND});
    ($json, $status) = $error->scheduling_result_response($error->results, HTTP_BAD_REQUEST);
    is_deeply $json,
      {scheduled_product_id => $error->id, error => 'no templates found', count => 0, ids => [], failed => {}},
      'stored error mapped to create response';
    is $status, HTTP_BAD_REQUEST, 'reused error is returned with HTTP 400';
    ($json, $status) = $error->scheduling_result_response($error->results);
    is $status, HTTP_NOT_FOUND, 'normal create keeps the stored error code';
    ($json, $status) = $error->scheduling_result_response({error => 'without code'});
    is $status, undef, 'normal error without stored code keeps the existing status';

    my $pending = $create->({%params, BUILD => 'mapping-pending'}, status => ADDED);
    ($json, $status) = $pending->scheduling_result_response({}, HTTP_BAD_REQUEST);
    is_deeply $json, {scheduled_product_id => $pending->id, count => 0, ids => [], failed => []},
      'pending product without results mapped to empty response';
    is $status, HTTP_OK, 'pending product keeps HTTP 200';
};

subtest 'equivalence lock' => sub {
    my %params = (DISTRI => 'openSUSE', VERSION => '15.1', FLAVOR => 'DVD', ARCH => 'x86_64', BUILD => 'lock');
    my $key = $scheduled_products->_settings_equivalence_key(\%params);
    ok $key, 'lock key generated';
    unlike $key, qr/\0/, 'lock key contains no NUL byte';
    isnt $key, $scheduled_products->_settings_equivalence_key({%params, BUILD => 'lock-other'}),
      'different build uses a different lock key';
    isnt $key, $scheduled_products->_settings_equivalence_key({%params, _PRIORITY => '51'}),
      'different job setting uses a different lock key';
  SKIP: {
        skip 'PostgreSQL advisory lock requires PostgreSQL', 1
          unless (($schema->storage->dbh->{Driver}{Name} // '') eq 'Pg');
        my $locked;
        $schema->txn_do(sub { $locked = $scheduled_products->_acquire_equivalence_lock($key) });
        ok $locked, 'PostgreSQL advisory transaction lock acquired';
    }
    my $storage_class = ref $schema->storage;
    my $dbh_mock = Test::MockModule->new($storage_class);
    $dbh_mock->redefine(dbh => sub { {Driver => {Name => 'SQLite'}} });
    is $scheduled_products->_acquire_equivalence_lock($key), 0, 'lock skipped for non-PostgreSQL driver';
};

subtest 'find_or_create_with_event without advisory lock' => sub {
    my %params = (
        DISTRI => 'openSUSE',
        VERSION => '15.1',
        FLAVOR => 'DVD',
        ARCH => 'x86_64',
        BUILD => 'fallback',
        TEST => 'foo',
    );
    my $rs_mock = Test::MockModule->new('OpenQA::Schema::ResultSet::ScheduledProducts');
    $rs_mock->redefine(_acquire_equivalence_lock => 0);
    my ($created, $reused) = $scheduled_products->find_or_create_with_event(\%params, $user);
    ok $created->id, 'product created without advisory lock';
    is $reused, 0, 'creation reports not reused';
    my ($found, $reused_again) = $scheduled_products->find_or_create_with_event(\%params, $user);
    is $found->id, $created->id, 'equivalent request returns created product';
    is $reused_again, 1, 'second request reports reused';
};

done_testing();
