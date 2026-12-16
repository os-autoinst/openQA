# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Task::Job::LeftoverResults;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use Mojo::File qw(path);
use OpenQA::Log qw(log_info log_warning);
use OpenQA::Task::SignalGuard;
use OpenQA::Utils qw(remove_tree_collecting_errors resultdir);
use Time::Seconds;

sub register ($self, $app, @args) {
    $app->minion->add_task(delete_leftover_results => \&_delete_leftover_results);
}

# Removes results of archived jobs which an interrupted archiving left in the results directory, and
# aborted copies (`.partial.<pid>`) in the archive directory.
sub _delete_leftover_results ($job, $args = undef) {
    my $signal_guard = OpenQA::Task::SignalGuard->new($job);
    my $jobs_rs = $job->app->schema->resultset('Jobs');
    my ($checked, $removed) = _remove_leftover_results($jobs_rs, path(resultdir), $signal_guard);
    my $removed_copies = _remove_aborted_copies(path(resultdir(1)), $signal_guard);
    log_info "Removed $removed of $checked leftover result directories and $removed_copies aborted archive copies";
    $job->note(checked_result_dirs => $checked);
    $job->note(removed_result_dirs => $removed);
    $job->note(removed_aborted_copies => $removed_copies);
    return undef;
}

sub _remove_leftover_results ($jobs_rs, $results_dir, $signal_guard) {
    return (0, 0) unless -d $results_dir;

    # a prefix directory contains at most 1000 job directories so one query per prefix directory is enough
    my ($checked, $removed) = (0, 0);
    for my $prefix_dir ($results_dir->list({dir => 1})->grep(qr{/\d{5}$})->each) {
        my @result_dirs = $prefix_dir->list({dir => 1})->grep(qr{/\d+-\S+$})->each;
        next unless @result_dirs;
        # result directories are named '%08d-<name>', so drop the zero padding before comparing with job IDs
        my %id_of_dir = map { ($_->basename =~ /^0*(\d+)-/) ? ($_->basename => $1) : () } @result_dirs;
        my %archived
          = map { $_->id => 1 } $jobs_rs->search({archived => 1, id => {-in => [values %id_of_dir]}})->all;
        $checked += @result_dirs;
        for my $dir (grep { $archived{$id_of_dir{$_->basename}} } @result_dirs) {
            $removed++ if _remove_counting_errors($dir, 'leftover results', $signal_guard);
        }
    }
    return ($checked, $removed);
}

sub _remove_aborted_copies ($archive_dir, $signal_guard) {
    return 0 unless -d $archive_dir;

    # aborted copies are only removed when they are old enough to not belong to an in-flight archiving job
    my $now = time;
    my $removed = 0;
    for my $prefix_dir ($archive_dir->list({dir => 1})->each) {
        for my $copy ($prefix_dir->list({dir => 1})->grep(qr{\.partial\.\d+$})->each) {
            # an archiving job may publish the copy right now, so it can be gone before its age is checked
            my $stat = $copy->stat or next;
            next if $now - $stat->mtime < ONE_DAY;
            $removed++ if _remove_counting_errors($copy, 'aborted archive copy', $signal_guard);
        }
    }
    return $removed;
}

sub _remove_counting_errors ($dir, $description, $signal_guard) {
    $signal_guard->retry(0);
    my $error = remove_tree_collecting_errors($dir);
    return 1 unless -e $dir;
    log_warning "Unable to remove $description '$dir': $error";
    return 0;
}

1;
