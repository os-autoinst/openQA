# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings ':report_warnings';
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";
use Mojo::Base -signatures;
use OpenQA::Test::TimeLimit '10';
use OpenQA::Test::Case;
use OpenQA::BuildResults;
use OpenQA::Jobs::Constants qw(DONE PASSED FAILED);
use Date::Format 'time2str';
use Test::Mojo;

my $test_case = OpenQA::Test::Case->new;
my $schema = $test_case->init_data(fixtures_glob => '01-jobs.pl 03-users.pl');
my $t = Test::Mojo->new('OpenQA::WebAPI');

sub create_jobs ($group, $version, $build, $num_jobs, $id_offset, %overrides) {
    $schema->resultset('Jobs')->populate(
        [
            map {
                my $t_created = time2str '%Y-%m-%d %H:%M:%S', 1_700_000_000 + $_ * 60, 'UTC';
                {
                    group_id => $group->id,
                    priority => 50,
                    state => DONE,
                    result => PASSED,
                    ARCH => 'x86_64',
                    FLAVOR => 'flavor',
                    VERSION => $version,
                    BUILD => $build,
                    DISTRI => 'distri',
                    t_created => $t_created,
                    t_updated => $t_created,
                    TEST => "test_$_",
                    id => $id_offset + $_,
                    %overrides,
                }
            } (1 .. $num_jobs)]);
}

sub build_result ($build_results, $version, $build) {
    return (grep { $_->{key} eq "$version-$build" } @{$build_results->{build_results}})[0];
}

subtest 'builds below the limit are aggregated by result' => sub {
    my $group = $schema->resultset('JobGroups')->find(1001);
    create_jobs($group, 'small_version', 'small_build', 3, 300_000, result => FAILED);

    my $build_results = OpenQA::BuildResults::compute_build_results($group, 10, 0, undef, [], undef);
    my $build = build_result($build_results, 'small_version', 'small_build');

    ok $build, 'build is present';
    is $build->{total}, 3, 'all jobs are counted';
    is $build->{failed}, 3, 'jobs are aggregated by result';
    ok !$build->{oversized}, 'build is not marked as oversized';
};

subtest 'a build with exactly the limit is still aggregated' => sub {
    my $group = $schema->resultset('JobGroups')->find(1001);
    create_jobs($group, 'exact_version', 'exact_build', 2, 305_000);

    my $limits = {max_jobs_per_build => 2};
    my $build_results = OpenQA::BuildResults::compute_build_results($group, 10, 0, undef, [], undef, $limits);
    my $build = build_result($build_results, 'exact_version', 'exact_build');

    ok !$build->{oversized}, 'build at the limit is not marked as oversized';
    is $build->{total}, 2, 'jobs of a build at the limit are aggregated';
    is $build->{passed}, 2, 'result counts of a build at the limit are aggregated';
};

subtest 'builds above the limit are only counted' => sub {
    my $group = $schema->resultset('JobGroups')->find(1001);
    create_jobs($group, 'big_version', 'big_build', 4, 310_000);

    my $limits = {max_jobs_per_build => 2};
    my $build_results = OpenQA::BuildResults::compute_build_results($group, 10, 0, undef, [], undef, $limits);
    my $build = build_result($build_results, 'big_version', 'big_build');

    ok $build->{oversized}, 'build is marked as oversized';
    is $build->{total}, 4, 'total is still counted';
    is $build->{max_jobs_per_build}, 2, 'configured limit is exposed';
    is $build->{passed}, 0, 'no result counts are aggregated';
    is $build->{date}->strftime('%Y-%m-%d %H:%M:%S'), time2str('%Y-%m-%d %H:%M:%S', 1_700_000_060, 'UTC'),
      'build timestamp is the oldest latest job for build sorting by name';
    is $build->{reviewed}, 0, 'no review state is claimed';
};

subtest 'oversized builds leave child groups empty' => sub {
    my $parent = $schema->resultset('JobGroupParents')->create({name => 'oversized_parent', build_version_sort => 0});
    my $child = $schema->resultset('JobGroups')
      ->create({name => 'oversized_child', parent_id => $parent->id, build_version_sort => 0});
    create_jobs($child, 'parent_version', 'parent_build', 4, 320_000);

    my $limits = {max_jobs_per_build => 2};
    my $build_results = OpenQA::BuildResults::compute_build_results($parent, 10, 0, undef, [], undef, $limits);
    my $build = build_result($build_results, 'parent_version', 'parent_build');
    my $child_build = $build->{children}->{$child->id};

    ok $build->{oversized}, 'build of parent group is marked as oversized';
    is $build->{total}, 4, 'total of parent group is still counted';
    is $child_build->{total}, 0, 'child total stays empty';
    is $child_build->{passed}, 0, 'child result counts stay empty';
    is $child_build->{reviewed}, 0, 'child claims no review state';
    is $build->{date}->strftime('%Y-%m-%d %H:%M:%S'), time2str('%Y-%m-%d %H:%M:%S', 1_700_000_240, 'UTC'),
      'build timestamp is the newest latest job for build sorting by newest job';
};

subtest 'an oversized build counts against the job limit' => sub {
    my $group = $schema->resultset('JobGroups')->create({name => 'job_limit_group', build_version_sort => 0});
    $group->discard_changes;
    create_jobs($group, 'job_limit_version', 'job_limit_build', 4, 340_000);

    my $limits = {max_jobs => 2, max_jobs_per_build => 2};
    my $build_results = OpenQA::BuildResults::compute_build_results($group, 10, 0, undef, [], undef, $limits);

    ok $build_results->{build_results}->[0]->{oversized}, 'build is oversized';
    is $build_results->{total_jobs}, 4, 'all jobs of the oversized build are counted';
    is $build_results->{limit_exceeded}, 1, 'the job limit is reported as exceeded';
};

subtest 'configured limit is applied by the web UI and the API' => sub {
    my $group = $schema->resultset('JobGroups')->create({name => 'limited_group', build_version_sort => 0});
    my $group_id = $group->id;
    create_jobs($group, 'limited_version', 'limited_build', 4, 330_000);
    local $t->app->config->{misc_limits}->{build_results_max_jobs_per_build} = 2;
    my $build_id = "$group_id-limited_version-limited_build";

    $t->get_ok("/group_overview/$group_id")->status_is(200)
      ->element_exists("#oversized-$build_id", 'group overview marks the truncated build')
      ->element_count_is("#review-$build_id", 0, 'truncated build claims no review state')
      ->content_like(qr/Build has 4 jobs, exceeding the configured limit of 2/, 'group overview names total and limit')
      ->content_like(qr/4 jobs, results not aggregated/, 'group overview shows the total');
    $t->get_ok('/dashboard_build_results?time_limit_days=0')->status_is(200)
      ->element_exists("#oversized-$build_id", 'dashboard marks the truncated build');
    $t->get_ok("/api/v1/job_groups/$group_id/build_results" => form => {limit_builds => 1})->status_is(200)
      ->json_is('/build_results/0/oversized' => 1)->json_is('/build_results/0/total' => 4);
};

done_testing;
