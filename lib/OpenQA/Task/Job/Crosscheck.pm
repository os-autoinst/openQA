# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Task::Job::Crosscheck;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use OpenQA::Jobs::Constants;
use OpenQA::Log qw(log_debug log_info log_warning);
use OpenQA::Utils qw(prjdir resultdir archive_marker_error);
use OpenQA::Task::SignalGuard;
use Fcntl qw(:flock);
use List::Util 'min';
use Time::Seconds;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::File;
use Feature::Compat::Try;

use constant DEFAULT_GROUPS_PER_BATCH => 20;
use constant DEFAULT_PREFIXES_PER_BATCH => 20;
use constant DEFAULT_INTERVAL_DAYS => 30;
use constant DEFAULT_JOBS_PAGE_SIZE => 1000;
use constant MAX_SAMPLES => 20;
use constant MIN_DIR_AGE => ONE_DAY;
use constant TASK_NAME => 'crosscheck_results_consistency';
use constant TASK_PRIORITY => -100;
use constant TASK_TTL => 7 * ONE_DAY;
use constant GUARD_NAME => 'crosscheck_results_task';
use constant CLEANUP_TASK => 'limit_results_and_logs';
use constant CLEANUP_GUARD => 'limit_results_and_logs_task';
# the space-aware cleanup removes the same result directories under its own task and guard, after the daily cleanup
use constant SPACE_CLEANUP_TASK => 'ensure_results_below_threshold';
use constant SPACE_CLEANUP_GUARD => 'limit_tasks';
use constant ARCHIVE_TASK => 'archive_job_results';
# jobs without a job group are checked through an in-memory group row that the parent passes as this id
use constant NO_GROUP_ID => 0;
# the daily cleanup and the crosscheck both tick daily without a delay, so a colliding run comes back later
use constant CLEANUP_RETRY_DELAY => 2 * ONE_HOUR;

sub register ($self, $app, @args) {
    $app->minion->add_task(TASK_NAME, \&_crosscheck);
}

# the timer ticks daily, so the interval comes from the config and a recorded run within it suppresses the enqueue
sub enqueue_if_due ($app) {
    return undef unless $app->config->{cleanup}->{crosscheck};
    my $interval_days = $app->config->{cleanup}->{crosscheck_interval_days} // DEFAULT_INTERVAL_DAYS;
    if ($interval_days > 0) {
        # Minion removes finished jobs after minion_job_max_age, so the run time is kept in the status file
        my $last_run = _read_cursor()->{last_run};
        return undef if $last_run && $last_run > time - $interval_days * ONE_DAY;
    }
    # an unfinished run of this task already covers the crosscheck, so a suppressed enqueue is not an error
    my $enqueued = $app->gru->enqueue(TASK_NAME, [], {priority => TASK_PRIORITY, ttl => TASK_TTL, limit => 1});
    return $enqueued && $enqueued->{minion_id};
}

my %PHASES = (parent => \&_parent, groups => \&_groups, prefixes => \&_prefixes, summary => \&_summary);

# a batch size below one would leave the batch loops below without progress, so only a positive value is used
sub _batch_size ($value, $default) { ($value // 0) > 0 ? $value : $default }

sub _crosscheck ($job, $args = undef) {
    return $job->fail({error => 'The specified crosscheck phase is invalid.'})
      unless my $phase = $PHASES{$args->{phase} // 'parent'};
    return $phase->($job, $args);
}

sub _cursor_path () { prjdir() . '/webui/cache/crosscheck-status.json' }

sub _read_cursor () {
    my $path = _cursor_path();
    return {} unless -f $path;
    try {
        return decode_json(Mojo::File->new($path)->slurp);
    }
    catch ($e) {
        log_warning("Unable to read crosscheck status from $path: $e");
        return {};
    }
}

sub _write_cursor ($key, $value) {
    my $path = _cursor_path();
    try {
        # the parent and every batch of a run write this file while openqa-gru handles several jobs at once, so the
        # lock serializes read, merge and rename, and each writer renames its own temporary file
        Mojo::File->new($path)->dirname->make_path();
        open my $lock, '>', "$path.lock" or die "Unable to open lock file $path.lock: $!";
        flock $lock, LOCK_EX or die "Unable to lock $path.lock: $!";
        my $cache_file = Mojo::File->new("$path.new.$$");
        $cache_file->spew(encode_json({%{_read_cursor()}, $key => $value}))->move_to($path);
        close $lock;
        log_debug("Saved crosscheck status: $key is $value");
    }
    catch ($e) {
        log_warning("Unable to write crosscheck status to $path: $e");
    }
}

# both cleanups remove a results directory before they record the job as cleaned, so either one makes the counts
# unreliable
sub _results_cleanup_locked ($minion) {
    return $minion->is_locked(CLEANUP_GUARD) || $minion->is_locked(SPACE_CLEANUP_GUARD);
}

# a directory that is gone between the check and the stat is not stale, it is missing
sub _is_stale ($dir) {
    return undef unless my $stat = Mojo::File->new($dir)->stat;
    return $stat->mtime < time - MIN_DIR_AGE;
}

sub _add_sample ($samples, $path) { push @$samples, $path if @$samples < MAX_SAMPLES }

# a group can hold more jobs with expired results than fit into memory, so the rows are read page by page, and a
# cleanup that starts after the batch checked the guard removes directories and records the rows as cleaned after the
# page was read, so the page boundary is where the batch gives up. A batch that gives up is retried from scratch, so
# the counts of the pages it already read are recomputed rather than doubled.
sub _each_result_job ($jobs, $page_size, $cleanup_running, $check) {
    my $last_id = 0;
    while (1) {
        return 0 if $cleanup_running->();
        my @page = $jobs->search({id => {'>' => $last_id}}, {order_by => 'id', rows => $page_size})->all;
        last unless @page;
        $check->($_) for @page;
        $last_id = $page[-1]->id;
    }
    return 1;
}

# jobs whose results are recorded as cleaned must not have a directory anymore
sub _count_cleaned_with_dir ($group, $counts, $samples, $page_size, $cleanup_running) {
    return 1 unless my $jobs = $group->find_jobs_with_cleaned_results;
    return _each_result_job(
        $jobs,
        $page_size,
        $cleanup_running,
        sub ($openqa_job) {
            $counts->{checked_jobs} += 1;
            return unless my $dir = $openqa_job->result_dir;
            return unless -d $dir && _is_stale($dir);
            $counts->{cleaned_with_dir} += 1;
            log_debug('job ' . $openqa_job->id . ' is recorded as cleaned, but ' . $dir . ' still exists');
            _add_sample($samples, $dir);
        });
}

# jobs whose results are recorded as present must have a directory
sub _count_results_without_dir ($group, $counts, $samples, $page_size, $cleanup_running) {
    return 1 unless my $jobs = $group->find_jobs_with_present_results;
    return _each_result_job(
        $jobs,
        $page_size,
        $cleanup_running,
        sub ($openqa_job) {
            $counts->{checked_jobs} += 1;
            my $dir = $openqa_job->result_dir;
            return if $dir && -d $dir;
            $counts->{results_without_dir} += 1;
            log_debug(
                'job ' . $openqa_job->id . ' has results recorded, but ' . ($dir // 'no result_dir') . ' is gone');
            _add_sample($samples, $dir // ('job ' . $openqa_job->id));
        });
}

sub _groups ($job, $args) {
    my $ensure_task_retry_on_termination_signal_guard = OpenQA::Task::SignalGuard->new($job);
    return $job->retry({delay => ONE_MINUTE})
      unless my $crosscheck_guard = $job->app->minion->guard(GUARD_NAME, ONE_DAY);
    # a results cleanup can be enqueued between the parent's check and this batch, and it removes the directory
    # before it records the job as cleaned, so a running cleanup makes the mismatch counts unreliable. The directory
    # of an archived job lives on the archive volume, so it cannot be checked without its marker either.
    return $job->retry({delay => ONE_MINUTE})
      if _results_cleanup_locked($job->app->minion) || archive_marker_error($job->app);

    my $group_ids = $args->{group_ids};
    my $groups = $job->app->schema->resultset('JobGroups');
    my $page_size = $args->{jobs_page_size} // $job->app->config->{misc_limits}->{crosscheck_jobs_page_size}
      // DEFAULT_JOBS_PAGE_SIZE;
    my %counts = (checked_jobs => 0, cleaned_with_dir => 0, results_without_dir => 0, groups_checked => 0);
    my @samples;
    my $cleanup_running = sub { _results_cleanup_locked($job->app->minion) };
    for my $group_id (@$group_ids) {
        # a group can be deleted between the parent job and the batch, and NO_GROUP_ID stands for the homeless jobs
        my $group = $group_id ? $groups->find($group_id) : $groups->new({});
        next unless $group;
        $counts{groups_checked} += 1;
        my $pages_read = _count_cleaned_with_dir($group, \%counts, \@samples, $page_size, $cleanup_running)
          && _count_results_without_dir($group, \%counts, \@samples, $page_size, $cleanup_running);
        return $job->retry({delay => ONE_MINUTE}) unless $pages_read;
    }

    $counts{samples} = \@samples;
    $job->note(crosscheck => \%counts);
    _write_cursor(last_group_id => $group_ids->[-1]);
    $ensure_task_retry_on_termination_signal_guard->retry(0);
    return $job->finish(\%counts);
}

# archiving records a job as archived before it removes the source tree and creates the copy before it records the
# job, so a job with an archive job in flight is in transition and not a mismatch. The daily cleanup enqueues one
# archive job per preserved job without a bound, so the listing is read page by page like the job rows.
sub _archiving_jobs ($minion, $page_size) {
    my %archiving;
    my $before;
    while (1) {
        my $jobs = $minion->backend->list_jobs(0, $page_size,
            {tasks => [ARCHIVE_TASK], states => [qw(inactive active)], before => $before})->{jobs};
        last unless @$jobs;
        $archiving{$_->{args}[0] // ''} = 1 for @$jobs;
        $before = $jobs->[-1]{id};
        last if @$jobs < $page_size;
    }
    return \%archiving;
}

sub _prefixes ($job, $args) {
    my $ensure_task_retry_on_termination_signal_guard = OpenQA::Task::SignalGuard->new($job);
    return $job->retry({delay => ONE_MINUTE})
      unless my $crosscheck_guard = $job->app->minion->guard(GUARD_NAME, ONE_DAY);
    # a running cleanup deletes a row before its directory and records a job as archived before it removes the source
    # tree, so a sample of the trees lists leftovers that are just on their way out. Without the archive marker the
    # archive tree is not mounted and its directories cannot be read.
    return $job->retry({delay => ONE_MINUTE})
      if _results_cleanup_locked($job->app->minion) || archive_marker_error($job->app);

    my $page_size = $args->{jobs_page_size} // $job->app->config->{misc_limits}->{crosscheck_jobs_page_size}
      // DEFAULT_JOBS_PAGE_SIZE;
    my $archiving = _archiving_jobs($job->app->minion, $page_size);
    my %counts = (
        entries_scanned => 0,
        prefixes_checked => 0,
        orphan_dirs => 0,
        prefix_cleaned_with_dir => 0,
        archived_with_dir => 0,
        archived_copy => 0
    );
    my @samples;
    for my $batch (@{$args->{prefixes}}) {
        my $prefix_dir = Mojo::File->new($batch->{base}, $batch->{prefix});
        next unless -d $prefix_dir;
        $counts{prefixes_checked} += 1;
        my $prefix = $batch->{prefix};
        my @entries = grep { -d && $_->basename =~ /^\d+/ } @{$prefix_dir->list({dir => 1})};
        $counts{entries_scanned} += @entries;
        my %rows = map { $_->id => $_ } $job->app->schema->resultset('Jobs')->search(
            {id => {-between => [$prefix * 1000, $prefix * 1000 + 999]}},
            {columns => [qw(id result_size archived state)], order_by => 'id'})->all;
        for my $entry (@entries) {
            # a directory that is gone or not a day old is an upload in progress, not a mismatch
            next unless my $stat = $entry->stat;
            next if $stat->mtime > time - MIN_DIR_AGE;
            my ($zero_padded_id) = $entry->basename =~ /^(\d+)/;
            my $id = 0 + $zero_padded_id;
            my $row = $rows{$id};
            next if $row && !grep { $row->state eq $_ } FINAL_STATES;
            my ($counter, $why);
            my $in_archive = $batch->{base} eq resultdir(1);
            if (!$row) {
                ($counter, $why) = (orphan_dirs => ' has no job row');
            }
            elsif (defined $row->result_size && !$row->result_size) {
                ($counter, $why)
                  = (prefix_cleaned_with_dir => ' is recorded as cleaned, but the directory still exists');
            }
            elsif ($row->archived && !$in_archive) {
                next if $archiving->{$id};
                ($counter, $why) = (archived_with_dir => ' is archived, but the directory is in the results tree');
            }
            elsif (!$row->archived && $in_archive) {
                next if $archiving->{$id};
                ($counter, $why) = (archived_copy => ' is not archived, but the directory is in the archive tree');
            }
            else {
                next;
            }
            $counts{$counter} += 1;
            log_debug('job ' . $id . $why);
            _add_sample(\@samples, "$entry");
        }
    }

    $counts{samples} = \@samples;
    $job->note(crosscheck => \%counts);
    my $last = $args->{prefixes}[-1];
    _write_cursor(last_prefix => "$last->{base}/$last->{prefix}");
    $ensure_task_retry_on_termination_signal_guard->retry(0);
    return $job->finish(\%counts);
}

sub _summary ($job, $args) {
    my $minion = $job->app->minion;
    my %summary;
    my @samples;
    for my $child_id (@{$args->{child_ids}}) {
        # a child can be removed by its ttl or fail before it notes its counts, so the run must not report clean
        my $child = $minion->job($child_id);
        my $counts = ($child ? $child->info->{notes}{crosscheck} : undef) // {};
        unless (keys %$counts) {
            $summary{batches_without_counts} += 1;
            next;
        }
        for my $key (keys %$counts) {
            next if $key eq 'samples';
            $summary{$key} += $counts->{$key} // 0;
        }
        for my $sample (@{$counts->{samples} // []}) {
            # the same directory is reported by the group batch of its job and by the batch of its prefix
            next if grep { $_ eq $sample } @samples;
            last if @samples >= MAX_SAMPLES;
            push @samples, $sample;
        }
    }
    $summary{samples} = \@samples;
    $job->note(crosscheck_summary => \%summary);
    if (my $parent_job_id = $args->{parent_job_id}) {
        # the parent can be removed by its ttl before the summary runs
        if (my $parent = $minion->job($parent_job_id)) { $parent->note(crosscheck_summary => \%summary) }
        else { log_warning("Unable to note the crosscheck summary, parent job $parent_job_id is gone") }
    }
    log_info('Crosscheck summary: ' . join ' ', map { "$_=$summary{$_}" } grep { $_ ne 'samples' } sort keys %summary);
    return $job->finish(\%summary);
}

sub _parent ($job, $args) {
    my $ensure_task_retry_on_termination_signal_guard = OpenQA::Task::SignalGuard->new($job);
    my $app = $job->app;
    return $job->retry({delay => ONE_MINUTE})
      unless my $crosscheck_guard = $app->minion->guard(GUARD_NAME, ONE_DAY);

    # the daily cleanup is the heavier job on the same disks, so it gets the slots, and its timer ticks in the same
    # second as this one, so the crosscheck comes back later instead of giving up the day
    my $cleanup_jobs
      = $app->minion->jobs({tasks => [CLEANUP_TASK, SPACE_CLEANUP_TASK], states => [qw(inactive active)]})->total;
    return $job->retry({delay => CLEANUP_RETRY_DELAY}) if $cleanup_jobs;

    # the archive is a volume of its own and an archived job's directory is on it, so a run without the marker would
    # report every archived job as missing its results
    if (my $archive_error = archive_marker_error($app)) {
        log_info("Deferring the results crosscheck: $archive_error");
        return $job->retry({delay => CLEANUP_RETRY_DELAY});
    }

    my $groups_rs = $app->schema->resultset('JobGroups')->search(undef, {order_by => 'id', columns => 'id'});
    # jobs without a job group are checked through an in-memory group row, like the daily cleanup does it
    my @groups = (NO_GROUP_ID, map { $_->id } $groups_rs->all);

    # the prefix directories of the results and archives are named after the thousand block of the job ID
    my %prefixes;
    for my $base (resultdir(), resultdir(1)) {
        $prefixes{"$base/" . $_->basename} = {base => $base, prefix => $_->basename}
          for grep { -d && $_->basename =~ /^\d{5}$/ } @{Mojo::File->new($base)->list({dir => 1})};
    }
    my @prefix_keys = sort keys %prefixes;

    # round-robin over the groups and prefixes like the daily cleanup does, so a monthly run resumes where the last
    # run stopped
    my $cursor = _read_cursor();
    my $last_group_id = $cursor->{last_group_id};
    if (defined $last_group_id) {
        my @greater_than = grep { $_ > $last_group_id } @groups;
        my @less_or_equal = grep { $_ <= $last_group_id } @groups;
        @groups = (@greater_than, @less_or_equal);
    }
    my $last_prefix = $cursor->{last_prefix};
    if (defined $last_prefix) {
        my @greater_than = grep { $_ gt $last_prefix } @prefix_keys;
        my @less_or_equal = grep { $_ le $last_prefix } @prefix_keys;
        @prefix_keys = (@greater_than, @less_or_equal);
    }

    my $misc_limits = $app->config->{misc_limits};
    my $groups_per_batch
      = _batch_size($args->{groups_per_batch} // $misc_limits->{crosscheck_groups_per_batch}, DEFAULT_GROUPS_PER_BATCH);
    my $prefixes_per_batch = _batch_size($args->{prefixes_per_batch} // $misc_limits->{crosscheck_prefixes_per_batch},
        DEFAULT_PREFIXES_PER_BATCH);
    my $gru = $app->gru;
    # lowest priority: the daily cleanup runs with 5, archive and screenshot children with -20, and the
    # Minion backend dequeues the highest priority first
    my %options = (priority => TASK_PRIORITY, ttl => TASK_TTL);
    my @child_ids;
    my @batches;
    my @prefix_batches;
    for (my $i = 0; $i < @groups; $i += $groups_per_batch) {
        my @batch = @groups[$i .. min($#groups, $i + $groups_per_batch - 1)];
        my $child = $gru->enqueue(TASK_NAME, {phase => 'groups', group_ids => \@batch}, \%options);
        push @child_ids, $child->{minion_id};
        push @batches, {min_group_id => $batch[0], max_group_id => $batch[-1]};
    }
    for (my $i = 0; $i < @prefix_keys; $i += $prefixes_per_batch) {
        my @batch = @prefix_keys[$i .. min($#prefix_keys, $i + $prefixes_per_batch - 1)];
        my $child
          = $gru->enqueue(TASK_NAME, {phase => 'prefixes', prefixes => [map { $prefixes{$_} } @batch]}, \%options);
        push @child_ids, $child->{minion_id};
        push @prefix_batches, {min_prefix => $batch[0], max_prefix => $batch[-1]};
    }

    # the summary can only aggregate once every batch noted its counts, and the parent it notes into must be kept
    # alive until then, so it is a parent of the summary as well. A batch that failed must not keep the summary
    # inactive: Minion runs a dependent only once every parent is finished, so without lax the failed batch would
    # hold the summary until its ttl, and the enqueue limit of this task counts that inactive summary as a run.
    my $summary = $gru->enqueue(
        TASK_NAME,
        {phase => 'summary', parent_job_id => $job->id, child_ids => \@child_ids},
        {priority => TASK_PRIORITY, ttl => TASK_TTL, parents => [@child_ids, $job->id], lax => 1});
    # only a run whose batches are all enqueued counts for the interval, and the status file outlives the job
    _write_cursor(last_run => time);

    $job->note(
        crosscheck => {
            groups_checked => scalar @groups,
            batches => scalar @batches,
            prefixes_checked => scalar @prefix_keys,
            prefix_batches => scalar @prefix_batches
        });
    $ensure_task_retry_on_termination_signal_guard->retry(0);
    return $job->finish(
        {
            groups_checked => scalar @groups,
            batches => scalar @batches,
            prefixes_checked => scalar @prefix_keys,
            prefix_batches => scalar @prefix_batches,
            summary_job_id => $summary->{minion_id}});
}

1;

=encoding utf8

=head1 NAME

OpenQA::Task::Job::Crosscheck - Crosscheck the results in the database against the filesystem

=head1 SYNOPSIS

    $app->plugin('OpenQA::Task::Job::Crosscheck');

=head1 DESCRIPTION

L<OpenQA::Task::Job::Crosscheck> registers the C<crosscheck_results_consistency> Minion task. Its parent job
chunks the job groups and the result prefix directories of the results and the archives into batches. A group
batch reports jobs whose results are recorded as cleaned but that still have a directory, and jobs whose results
are recorded as present but that have no directory, and it checks the jobs without a job group through an
in-memory group row like the daily cleanup does. The group batch compares the jobs past the results retention of
their group, so a job still inside its retention and a group that keeps results forever are not part of it. A prefix
batch reports directories without a job row and
directories that are not the place their job row records. Each phase counts the leftovers it sees under its own
name, C<prefix_cleaned_with_dir> for the prefix batch, so a directory that both phases see is not counted twice. A
summary job aggregates the counts of all batches into the note of the parent job and counts a batch that failed or
expired before noting its counts as C<batches_without_counts>. It is a read-only integrity check: nothing is
deleted or repaired.

The number of job groups and prefixes per batch is read from C<[misc_limits] crosscheck_groups_per_batch> and
C<crosscheck_prefixes_per_batch>, the number of job rows and of in-flight archive jobs read at once from
C<crosscheck_jobs_page_size>. A batch
size below one is ignored in favour of the default, so the parent always makes progress.

The function C<enqueue_if_due> is the entry point for the systemd timer: it enqueues a run unless the
C<[cleanup] crosscheck> switch is off or a run that crosschecked started within
C<[cleanup] crosscheck_interval_days> days. The start of the last run is kept as C<last_run> in the status file
C<crosscheck-status.json> next to the cursors, because Minion removes a finished job after
C<[misc_limits] minion_job_max_age> and a note on that job would shorten the interval to the retention. A run that
finds the daily cleanup or the space-aware cleanup still pending or running records no run time and retries the
parent later the same day, because a cleanup removes a directory before it records the job as cleaned. A parent
that finds the archive volume unmounted, meaning the marker file from
C<[archiving] archive_marker> is absent, retries later the same day as well, because the directory of an archived
job is on that volume and would be reported as missing. A parent that fails before it has enqueued all batches
records no run time either.

=cut
