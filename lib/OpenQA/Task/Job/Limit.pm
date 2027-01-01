# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Task::Job::Limit;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use OpenQA::Jobs::Constants;
use OpenQA::Archive;
use OpenQA::Log qw(log_debug log_info log_warning);
use OpenQA::ScreenshotDeletion;
use OpenQA::Utils qw(:DEFAULT prjdir resultdir archivedir check_df archive_marker_error);
use OpenQA::Task::Utils qw(acquire_limit_lock_or_retry is_storage_usage_below_percentage);
use OpenQA::Task::SignalGuard;
use Scalar::Util 'looks_like_number';
use List::Util 'min';
use Time::Seconds;
use Time::HiRes ();
use Mojo::JSON qw(decode_json encode_json);
use Mojo::File;
use Feature::Compat::Try;

# define default parameters for batch processing
use constant DEFAULT_SCREENSHOTS_PER_BATCH => 200000;
use constant DEFAULT_BATCHES_PER_MINION_JOB => 450;
use constant PROCESS_LOCK_WAIT_ATTEMPTS => 60;
use constant PROCESS_LOCK_WAIT_INTERVAL_SECONDS => 5;
use constant CANDIDATE_BATCH_SIZE => 200;

sub register ($self, $app, @args) {
    my $minion = $app->minion;
    $minion->add_task(limit_results_and_logs => \&_limit);
    $minion->add_task(limit_screenshots => \&_limit_screenshots);
    $minion->add_task(ensure_results_below_threshold => \&_ensure_results_below_threshold);
}

# note: Bounded because a holder that died leaves its row until the ONE_DAY expiry and Minion only purges expired
#       rows, so waiting without a cap would stall this cleanup and every archiving job retrying on the cleanup lock.
sub _acquire_process_guard ($app) {
    my $waited = 0;
    for my $attempt (1 .. PROCESS_LOCK_WAIT_ATTEMPTS) {
        my $guard = $app->minion->guard('process_job_results_task', ONE_DAY);
        return ($guard, $waited) if $guard;
        last if $attempt == PROCESS_LOCK_WAIT_ATTEMPTS;
        log_info "Waiting for archiving jobs to release the process lock (attempt $attempt of "
          . PROCESS_LOCK_WAIT_ATTEMPTS . ')';
        Time::HiRes::sleep(PROCESS_LOCK_WAIT_INTERVAL_SECONDS);
        $waited += PROCESS_LOCK_WAIT_INTERVAL_SECONDS;
    }
    return (undef, $waited);
}

sub _storage_usage_below_threshold ($job, $dry_run) {
    return undef
      unless my $msg = is_storage_usage_below_percentage(
        job => $job,
        setting => 'result_cleanup_max_free_percentage',
        dir => resultdir,
      );
    if ($dry_run) {
        log_debug "Ignoring storage usage threshold during dry run: $msg";
        return undef;
    }
    return $msg;
}

sub _limit ($job, $args = undef) {
    my $ensure_task_retry_on_termination_signal_guard = OpenQA::Task::SignalGuard->new($job);
    my $dry_run = $args->{dry_run};

    # prevent multiple limit_results_and_logs tasks and limit_screenshots_task/archive_job_results to run in parallel;
    # the cleanup lock comes first because a running cleanup holds 'process_job_results_task' for its whole run, so the
    # reverse order made the skip below unreachable and a new cleanup retried every minute instead
    my $app = $job->app;
    my $archiving_cfg = $app->config->{archiving};
    my $min_free = $archiving_cfg->{archive_important_jobs_min_free_percentage};
    my $keep_free = $archiving_cfg->{archive_keep_free_percentage};
    my $max_dur = $archiving_cfg->{archive_max_duration};

    return $job->fail(_format_percentage_error(archive_important_jobs_min_free_percentage => $min_free))
      unless _is_valid_percentage($min_free);
    return $job->fail(_format_percentage_error(archive_keep_free_percentage => $keep_free))
      unless _is_valid_percentage($keep_free);
    return $job->fail("Configured archive_max_duration ($max_dur) is not a non-negative number")
      if !looks_like_number($max_dur) || $max_dur < 0;

    return $job->finish('Previous limit_results_and_logs job is still active')
      unless my $limit_results_and_logs_guard = $app->minion->guard('limit_results_and_logs_task', ONE_DAY);
    return $job->finish('Previous limit_screenshots_task job is still active')
      unless my $limit_screenshots_guard = $app->minion->guard('limit_screenshots_task', ONE_DAY);

    return undef unless my $limit_guard = acquire_limit_lock_or_retry($job);

    # note: Leftovers of interrupted download preparations grow while the cleanup below is skipped, and a dry run
    #       must not remove anything from the cache
    OpenQA::Archive::cleanup_cache() unless $dry_run;

    # note: Results left behind by interrupted archiving are independent of the skip threshold below, and a dry run
    #       must not schedule a task that deletes results
    _enqueue_leftover_cleanup($app) unless $dry_run;

    # note: A dry run has to process all job groups to report what would be cleaned up, hence the skip threshold is
    #       only logged and not acted upon
    if (my $msg = _storage_usage_below_threshold($job, $dry_run)) {
        log_info $msg;
        return $job->finish($msg);
    }

    # note: Waiting in this run keeps the cleanup lock held, so an archiving job that starts in between takes a slot,
    #       sees the cleanup lock and releases the slot again. A retry released the cleanup lock for the whole delay, so
    #       those jobs kept archiving and every freed slot was taken before the retry saw the process lock free.
    my ($process_job_results_guard, $archiving_wait) = _acquire_process_guard($app);
    $job->note(archiving_wait_seconds => $archiving_wait) if $archiving_wait;
    unless ($process_job_results_guard) {
        log_warning "Gave up after $archiving_wait seconds waiting for running archiving jobs";
        return $job->retry({delay => ONE_MINUTE});
    }

    # note: Upfront archiving moves results into the archive dir and removes them from the results dir, so a dry run
    #       must not run it
    if ($dry_run) {
        $job->note(archiving_stopped => 'skipped, dry run');
    }
    else {
        try {
            _archive_important_jobs_upfront(
                job => $job,
                archiving_cfg => $archiving_cfg,
                min_free => $min_free,
                keep_free => $keep_free,
                max_dur => $max_dur,
            );
        }
        catch ($e) {
            log_warning "Unable to archive important jobs upfront: $e";
            $job->note(archiving_stopped => "error: $e");
        }
    }

    my $archiving_configured
      = $archiving_cfg->{archive_preserved_important_jobs}
      || $min_free > 0
      || defined $app->config->{misc_limits}->{archive_cleanup_min_free_percentage};
    if ($archiving_configured && (my $marker_err = archive_marker_error($app))) {
        log_info "Archive retention cleanup skipped: $marker_err";
        $job->note(archive_cleanup_skipped => $marker_err);
    }

    # create temporary job group outside of DB to collect
    # jobs without job_group_id
    my $schema = $app->schema;
    my $ungrouped_stats = $schema->resultset('JobGroups')->new({})->limit_results_and_logs(undef, $dry_run);
    my %cleanup_stats = (groups => 0, %$ungrouped_stats);

    my $cache_file_path = prjdir() . '/webui/cache/cleanup-status.json';
    my $last_id;
    if (-f $cache_file_path) {
        try {
            my $content = Mojo::File->new($cache_file_path)->slurp;
            my $data = decode_json($content);
            $last_id = $data->{last_processed_job_group_id};
            log_debug "Resuming job group cleanup after group ID $last_id" if $last_id;
        }
        catch ($e) {
            log_warning("Unable to read cleanup status from $cache_file_path: $e");
        }
    }
    my sub write_state ($group_id) {
        try {
            my $tmp_file = Mojo::File->new("$cache_file_path.new");
            $tmp_file->dirname->make_path();
            $tmp_file->spew(encode_json({last_processed_job_group_id => $group_id}))->move_to($cache_file_path);
            log_debug "Saved cleanup status: last processed group ID is $group_id";
        }
        catch ($e) {
            log_warning("Unable to write cleanup status to $cache_file_path: $e");
        }
    }

    my $groups_rs = $schema->resultset('JobGroups')->search(undef, {order_by => 'id ASC'});
    my @all_groups = $groups_rs->all;

    if (defined $last_id) {
        my @greater_than = grep { $_->id > $last_id } @all_groups;
        my @less_or_equal = grep { $_->id <= $last_id } @all_groups;
        @all_groups = (@greater_than, @less_or_equal);
    }

    my $groups_count = scalar @all_groups;
    log_info "Starting cleanup for $groups_count job groups";

    my $gru = $app->gru;
    my %options = (priority => -20, ttl => 2 * ONE_DAY);
    for my $group (@all_groups) {
        if (my $msg = _storage_usage_below_threshold($job, $dry_run)) {
            log_info "Early abort during job groups loop (halted before processing group '@{[$group->name]}'): $msg";
            $job->note(early_abort_results => $msg);
            last;
        }
        my @preserved_important_jobs;
        my $stats = $group->limit_results_and_logs(\@preserved_important_jobs, $dry_run);
        $cleanup_stats{groups}++;
        $cleanup_stats{$_} += $stats->{$_} for keys %$stats;

        # archive openQA jobs that were preserved because they are important
        if (!$dry_run && !archive_marker_error($app)) {
            $gru->enqueue(archive_job_results => [$_->id], \%options) for @preserved_important_jobs;
        }

        write_state($group->id) unless $dry_run;
    }

    $ensure_task_retry_on_termination_signal_guard->retry(0);

    # note: A dry run must not enqueue further jobs which then delete screenshots or results for real
    if ($dry_run) {
        $job->note(dry_run_stats => \%cleanup_stats);
        $job->note(screenshot_cleanup => 'skipped, dry run');
        return undef;
    }

    # prevent enqueuing new limit_screenshot if there are still inactive/delayed ones
    my $limit_screenshots_jobs
      = $app->minion->jobs({tasks => ['limit_screenshots'], states => ['inactive', 'active']})->total;
    if ($limit_screenshots_jobs > 0) {
        return $job->note(screenshot_cleanup =>
              "skipping, there are still $limit_screenshots_jobs inactive/active limit_screenshots jobs");
    }

    # enqueue further Minion jobs to delete unused screenshots in batches
    my ($min_id, $max_id) = $schema->storage->dbh->selectrow_array('select min(id), max(id) from screenshots');
    return undef unless $min_id && $max_id;
    my $config = $app->config->{misc_limits};
    my $screenshots_per_batch = $args->{screenshots_per_batch} // $config->{screenshot_cleanup_batch_size};
    my $batches_per_minion_job = $args->{batches_per_minion_job}
      // $config->{screenshot_cleanup_batches_per_minion_job};
    my $screenshots_per_minion_job = $batches_per_minion_job * $screenshots_per_batch;
    my @screenshot_cleanup_info;
    my @parent_minion_job_ids = ($job->id);
    for (my $i = $min_id; $i < $max_id; $i += $screenshots_per_minion_job) {
        my %args = (
            min_screenshot_id => $i,
            max_screenshot_id => min($max_id, $i + $screenshots_per_minion_job - 1),
            screenshots_per_batch => $screenshots_per_batch,
        );
        my $ids = $gru->enqueue(limit_screenshots => \%args, \%options);
        push @screenshot_cleanup_info, \%args;
        push @parent_minion_job_ids, $ids->{minion_id};
    }
    $job->note(screenshot_cleanup => \@screenshot_cleanup_info);
    $gru->enqueue(ensure_results_below_threshold => {}, {parents => \@parent_minion_job_ids})
      if $config->{result_cleanup_min_free_percentage} or $config->{archive_cleanup_min_free_percentage};
}

sub _limit_screenshots ($job, $args) {
    my $ensure_task_retry_on_termination_signal_guard = OpenQA::Task::SignalGuard->new($job);

    # prevent multiple limit_screenshots tasks to run in parallel
    my $app = $job->app;
    return $job->retry({delay => ONE_MINUTE})
      unless my $limit_screenshots_guard = $app->minion->guard('limit_screenshots_task', ONE_DAY);

    # prevent multiple limit_* tasks to run in parallel
    return $job->retry({delay => ONE_MINUTE})
      unless my $overall_limit_guard = $app->minion->guard('limit_tasks', ONE_DAY);

    # validate ID range
    my ($min_id, $max_id, $screenshots_per_batch)
      = ($args->{min_screenshot_id}, $args->{max_screenshot_id}, $args->{screenshots_per_batch});
    return $job->fail({error => 'The specified ID range or screenshots per batch is invalid.'})
      unless looks_like_number($min_id)
      && looks_like_number($max_id)
      && looks_like_number($args->{screenshots_per_batch});

    # delete unused screenshots in batches
    my $dbh = $app->schema->storage->dbh;
    my $delete_screenshot_query = $dbh->prepare('DELETE FROM screenshots WHERE id = ?');
    my $unused_screenshots_query = $dbh->prepare(
        'SELECT me.id, me.filename
         FROM screenshots me
         LEFT OUTER JOIN screenshot_links links_outer
         ON links_outer.screenshot_id = me.id
         WHERE me.id BETWEEN ? AND ?
         AND links_outer.screenshot_id is NULL'
    );
    my $screenshot_deletion = OpenQA::ScreenshotDeletion->new(dbh => $dbh);
    for (my $i = $min_id; $i <= $max_id; $i += $screenshots_per_batch) {
        log_debug "Removing screenshot batch $i";
        $unused_screenshots_query->execute($i, min($max_id, $i + $screenshots_per_batch - 1));
        $screenshot_deletion->delete_screenshot(@$_) for @{$unused_screenshots_query->fetchall_arrayref};
    }
}

sub _check_remaining_storage_usage ($job, $resultdir, $min_free_percentage) {
    return 0 unless defined $min_free_percentage;
    my ($available_bytes, $total_bytes) = check_df($resultdir);
    my $free_percentage = $available_bytes / $total_bytes * 100;
    my $margin_percentage = $free_percentage - $min_free_percentage;
    my $margin_bytes = $margin_percentage / 100 * $total_bytes;
    $job->note(available_bytes => $available_bytes);
    $job->note(total_bytes => $total_bytes);
    $job->note(margin_percentage => $margin_percentage);
    $job->note(margin_bytes => $margin_bytes);
    return $margin_bytes;
}

sub _is_valid_percentage ($value) { looks_like_number($value) && $value >= 0 && $value <= 100 }

sub _enqueue_leftover_cleanup ($app) {
    my $pending
      = $app->minion->jobs({tasks => ['delete_leftover_results'], states => ['inactive', 'active']})->total;
    $app->gru->enqueue(delete_leftover_results => [], {delay => ONE_DAY}) unless $pending;
}

sub _format_percentage_error ($key, $value) {
    "Configured $key ($value) is not a number between 0 and 100";
}

sub _account_for_deletion ($margin_bytes, $margin_bytes_main_storage, $deleted_results, $deleted_screenshots = 0) {
    $$margin_bytes += $deleted_results;
    $$margin_bytes_main_storage += $deleted_screenshots;
    return $$margin_bytes >= 0;
}

my %PLURALS = (video => 'videos', results => 'results');
my %JOB_PREFIXES = ('non-important' => '', important => 'important ');

sub _delete_jobs ($what, $job_specifier, $search_conds, $jobs, $from, $margin_bytes, $margin_bytes_main_storage, $dry) {
    log_debug
      "Deleting $what from $job_specifier jobs starting from oldest job (from $from, balance is $$margin_bytes)";
    my $action = "delete_$PLURALS{$what}";
    my $log_message = "Deleting $what of $JOB_PREFIXES{$job_specifier}job ";
    for my $openqa_job ($jobs->search($search_conds, {order_by => {-asc => 'id'}})) {
        log_debug $log_message . $openqa_job->id;
        return (1, "Done with $from after deleting $PLURALS{$what} from $job_specifier jobs")
          if _account_for_deletion $margin_bytes, $margin_bytes_main_storage, $openqa_job->$action($dry);
    }
    return ();
}

sub _delete_results ($dry, $jobs, $max_job_id, $not_important_cond, $important_cond, $margin_bytes,
    $margin_bytes_main_storage, $archived)
{
    # caveat: The subsequent cleanup simply deletes stuff from old jobs first. It does not take the retention periods
    #         configured on job group level into account anymore.
    # caveat: We're considering possibly lots of jobs at once here. Maybe we need to select a range here when dealing
    #         with a huge number of jobs.

    my $from = $archived ? 'archive' : 'results dir';
    return (1, "Nothing to do for $from") if $$margin_bytes >= 0;

    my @search = (id => {'<=' => $max_job_id}, archived => $archived, result_size => [{'>' => 0}, undef]);
    my @common = ($jobs, $from, $margin_bytes, $margin_bytes_main_storage, $dry);
    my @res;
    for my $step_args (
        ['video', 'non-important', {@search, @$not_important_cond, logs_present => 1}, @common],
        ['results', 'non-important', {@search, @$not_important_cond}, @common],
        ['video', 'important', {@search, @$important_cond, logs_present => 1}, @common],
        ['results', 'important', {@search, @$important_cond}, @common],
      )
    {
        return @res if @res = _delete_jobs(@$step_args);
    }
    return (0, "Unable to cleanup enough results from $from");
}

sub _build_important_conditions ($schema, $job) {
    my $job_groups = $schema->resultset('JobGroups');
    my %important_builds_with_version;
    my %important_builds_without_version;
    for my $job_group ($job_groups->all) {
        my ($important_builds_with_version, $important_builds_without_version) = @{$job_group->important_builds};
        $important_builds_with_version{$_} = 1 for @$important_builds_with_version;
        $important_builds_without_version{$_} = 1 for @$important_builds_without_version;
    }
    my @important_builds_with_version = keys %important_builds_with_version;
    my @important_builds_without_version = keys %important_builds_without_version;
    my @important_cond = (
        -or => [
            TAG_ID_COLUMN, => {-in => \@important_builds_with_version},
            BUILD => {-in => \@important_builds_without_version}]);
    my @not_important_cond = (
        TAG_ID_COLUMN, => {-not_in => \@important_builds_with_version},
        BUILD => {-not_in => \@important_builds_without_version});
    $job->note(important_builds_with_version => \@important_builds_with_version);
    $job->note(important_builds_without_version => \@important_builds_without_version);
    return (\@not_important_cond, \@important_cond);
}

sub _free_percentage ($dir) {
    my ($available_bytes, $total_bytes);
    try { ($available_bytes, $total_bytes) = check_df($dir) }
    catch ($e) {
        log_warning "Upfront archiving skipped: $e";
        return undef;
    }
    return $available_bytes / $total_bytes * 100;
}

sub _dirs_on_same_device ($dir_a, $dir_b) {
    my $device_a = (stat $dir_a)[0];
    my $device_b = (stat $dir_b)[0];
    return defined $device_a && defined $device_b && $device_a == $device_b;
}

sub _archive_important_jobs_upfront (%args) {
    my ($job, $cfg, $min_free, $keep_free, $max_dur) = @args{qw(job archiving_cfg min_free keep_free max_dur)};
    return if !$cfg->{archive_preserved_important_jobs} || $min_free <= 0;
    my $note_no_candidates = sub ($reason) {
        $job->note(archived_jobs => 0);
        $job->note(archived_result_size => 0);
        $job->note(candidates_examined => 0);
        $job->note(candidates_without_results => 0);
        $job->note(archiving_stopped => $reason);
    };
    if (my $marker_error = archive_marker_error($job->app)) {
        $note_no_candidates->($marker_error);
        log_info "Upfront archiving skipped: $marker_error";
        return;
    }
    if (_dirs_on_same_device(resultdir(), archivedir())) {
        $note_no_candidates->('resultdir and archivedir are on the same device');
        return;
    }

    my $signal_guard = OpenQA::Task::SignalGuard->new($job);
    my $app = $job->app;
    my $schema = $app->schema;
    my $jobs_rs = $schema->resultset('Jobs');
    my (undef, $important_cond) = _build_important_conditions($schema, $job);
    my $start_time = time;
    my $archive_jobs_count = 0;
    my $archiving_stopped_reason = '';
    my @skipped_ids;
    my $candidates_examined = 0;
    my $candidates_without_results = 0;
    my $archived_result_size = 0;
    my @candidate_batch;
    my $next_candidate = sub {
        unless (@candidate_batch) {
            @candidate_batch = $jobs_rs->search(
                {
                    @$important_cond,
                    archived => 0,
                    state => {-in => [FINAL_STATES]},
                    (@skipped_ids ? (id => {-not_in => \@skipped_ids}) : ()),
                },
                {order_by => {-asc => 'id'}, rows => CANDIDATE_BATCH_SIZE})->all;
        }
        return shift @candidate_batch;
    };

    while (1) {
        if ($max_dur > 0 && (time - $start_time) >= $max_dur) {
            $archiving_stopped_reason = 'time budget exceeded';
            last;
        }
        if (my $marker_error = archive_marker_error($app)) {
            $archiving_stopped_reason = $marker_error;
            last;
        }
        my $results_free = _free_percentage(resultdir());
        if (!defined $results_free) {
            $archiving_stopped_reason = 'unable to determine results storage usage';
            last;
        }
        if ($results_free >= $min_free) {
            $archiving_stopped_reason = 'results threshold reached';
            last;
        }
        my $archive_free = _free_percentage(archivedir());
        if (!defined $archive_free) {
            $archiving_stopped_reason = 'unable to determine archive storage usage';
            last;
        }
        if ($archive_free <= $keep_free) {
            $archiving_stopped_reason = 'archive floor reached';
            last;
        }
        my $candidate = $next_candidate->();
        if (!$candidate) {
            $archiving_stopped_reason = 'no candidates left';
            last;
        }
        my $job_id = $candidate->id;
        $candidates_examined++;
        my $guard = $app->minion->guard("process_job_results_for_$job_id", ONE_DAY);
        if (!$guard) {
            push @skipped_ids, $job_id;
            next;
        }
        log_info "Archiving important job $job_id";
        my ($archived_path, $archive_error);
        try { $archived_path = $candidate->archive($signal_guard) }
        catch ($e) {
            $archive_error = $e;
            log_warning "Failed to archive job $job_id: $e";
        }
        if ($archive_error) { push @skipped_ids, $job_id }
        elsif ($archived_path) {
            $archive_jobs_count++;
            $archived_result_size += $candidate->result_size // 0;
        }
        else {
            $candidates_without_results++;
            push @skipped_ids, $job_id;
        }
    }
    $job->note(archived_jobs => $archive_jobs_count);
    $job->note(archived_result_size => $archived_result_size);
    $job->note(candidates_examined => $candidates_examined);
    $job->note(candidates_without_results => $candidates_without_results);
    $job->note(archiving_stopped => $archiving_stopped_reason);
}

sub _ensure_results_below_threshold ($job, @) {
    my $ensure_task_retry_on_termination_signal_guard = OpenQA::Task::SignalGuard->new($job);
    # prevent multiple limit_* tasks to run in parallel
    my $app = $job->app;
    return $job->retry({delay => ONE_MINUTE})
      unless my $overall_limit_guard = $app->minion->guard('limit_tasks', ONE_DAY);

    # load configured free percentage
    my $limits = $job->app->config->{misc_limits};
    my $min_free_percentage = $limits->{result_cleanup_min_free_percentage} // 'none';
    my $min_free_percentage_ar = $limits->{archive_cleanup_min_free_percentage};
    my $dry = $limits->{cleanup_min_free_dry_run};
    return $job->finish('No minimum free storage space percentage configured') if $min_free_percentage eq 'none';
    return $job->fail(_format_percentage_error(result_cleanup_min_free_percentage => $min_free_percentage))
      unless _is_valid_percentage($min_free_percentage);
    return $job->fail(_format_percentage_error(archive_cleanup_min_free_percentage => $min_free_percentage_ar))
      if defined $min_free_percentage_ar && !_is_valid_percentage($min_free_percentage_ar);

    # check free percentage
    # caveat: We're using `df` here which might not be appropriate for any filesystem, e.g. one might want
    #         to use `btrfs filesystem df …` instead. It is conceivable to allow running a custom script here
    #         instead.
    my $resultdir = resultdir;
    my $archivedir = archivedir;
    my $margin_bytes = _check_remaining_storage_usage($job, $resultdir, $min_free_percentage);
    my $archive_marker_err = archive_marker_error($app);
    my $margin_bytes_ar
      = $archive_marker_err ? 0 : _check_remaining_storage_usage($job, $archivedir, $min_free_percentage_ar);
    if ($archive_marker_err && defined $min_free_percentage_ar) {
        $job->note(archive_cleanup_skipped => $archive_marker_err);
    }
    $job->note(resultdir => $resultdir);
    $job->note(archivedir => $archivedir);
    return $job->finish('Done, nothing to do') if $margin_bytes >= 0 && $margin_bytes_ar >= 0;

    # determine the last job *before* determining important builds
    # note: If a new important build is scheduled while the cleanup is ongoing we must not accidentally clean these
    #       jobs up because our list of important builds is outdated. It would be possible to use a transaction
    #       to avoid this. However, this would make things more complicated because the actual screenshot deletion
    #       must *not* run within such a transaction. So we needed to determine non-important jobs upfront. This
    #       would eliminate the possibility to query jobs in ranges for better scalability. (The screenshot
    #       deletion must not run within a transaction because we rely on getting a foreign key violation to
    #       prevent deleting a screenshot which has in the meantime been linked to a new job.)
    my $schema = $app->schema;
    my ($max_job_id) = $schema->storage->dbh->selectrow_array('select max(id) from jobs');
    return $job->finish('Done, no jobs present') unless $max_job_id;

    # determine important builds (for each group)
    my ($not_important_cond, $important_cond) = _build_important_conditions($schema, $job);

    # delete results as far as necessary on the results dir and the archive dir
    my $jobs = $schema->resultset('Jobs');
    my ($ok_ar, @message_ar)
      = !defined $min_free_percentage_ar ? (1)
      : $archive_marker_err ? (1, "Archive cleanup skipped: $archive_marker_err")
      : _delete_results($dry, $jobs, $max_job_id, $not_important_cond, $important_cond, \$margin_bytes_ar,
        \$margin_bytes, 1);
    my ($ok, @message)
      = _delete_results($dry, $jobs, $max_job_id, $not_important_cond, $important_cond, \$margin_bytes, \$margin_bytes,
        0);
    my $method = $ok && $ok_ar ? 'finish' : 'fail';
    $job->$method(join "\n", @message, @message_ar);
}

1;
