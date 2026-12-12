# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Archive;
use Mojo::Base -strict, -signatures;

use Archive::Zip qw(:ERROR_CODES :CONSTANTS);
use Mojo::File 'path';
use Mojo::Util qw(scope_guard);
use OpenQA::Utils qw(resultdir assetdir check_df locate_asset human_readable_size random_hex archive_marker_error);
use OpenQA::Log qw(log_info log_error log_debug);
use OpenQA::App;
use File::Basename;
use Feature::Compat::Try;
use Fcntl qw(:flock);

use constant VALID_CATEGORIES => qw(all resultfiles ulogs assets);

sub archive_cache_dir () {
    return $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR} if $ENV{OPENQA_JOB_DETAILS_ARCHIVE_CACHE_DIR};
    my $config = OpenQA::App->singleton->config->{job_details_archive};
    return $config->{job_details_archive_cache_dir} if $config->{job_details_archive_cache_dir};
    return path(OpenQA::Utils::prjdir(), 'webui', 'cache', 'archives')->to_string;
}

sub get_cache_limit () {
    my $limit_gb = OpenQA::App->singleton->config->{job_details_archive}->{job_details_archive_cache_limit_gb} // 5;
    return $limit_gb * 1024 * 1024 * 1024;
}

sub get_min_free_percentage () {
    return OpenQA::App->singleton->config->{job_details_archive}->{job_details_archive_cache_min_free_percentage} // 10;
}

sub get_watermark_percentage () {
    return OpenQA::App->singleton->config->{job_details_archive}->{job_details_archive_cache_watermark_percentage}
      // 80;
}

sub job_archive_filename ($job_id, $category) {
    return $category eq 'all' ? "job_$job_id.zip" : "job_${job_id}_$category.zip";
}

sub create_job_archive ($job, $category = 'all') {
    if ($job->can('archived') && $job->archived && (my $error = archive_marker_error())) {
        die "Failed to create archive: $error";
    }

    my $job_id = $job->id;
    my $cache_dir = path(archive_cache_dir())->make_path;
    my $archive_name = job_archive_filename($job_id, $category);
    my $archive_path = $cache_dir->child($archive_name);
    my $lock_path = $cache_dir->child("$archive_name.lock");
    open my $lock_fh, '>', $lock_path->to_string
      or die "Could not open lock file $lock_path: $!";
    my $lock_guard = scope_guard sub () { close $lock_fh };
    flock $lock_fh, LOCK_EX or die "Could not lock $lock_path: $!";
    return $archive_path if -e $archive_path;
    log_info "Creating archive for job $job_id (category: $category) at $archive_path";
    # Archive::Zip does not keep all member data in memory. When using addFile or
    # addTree, it only remembers the filenames. writeToFileNamed then streams
    # the content from the original files to the output zip.
    my $zip = Archive::Zip->new();
    my $res_dir = $job->result_dir;

    if ($res_dir && -d $res_dir) {
        if ($category eq 'all') {
            log_debug "Adding results from $res_dir to archive";
            $zip->addTree($res_dir, 'testresults/');
        }
        elsif ($category eq 'resultfiles') {
            for my $file (@{$job->test_resultfile_list}) {
                my $full_path = path($res_dir)->child($file);
                $zip->addFile($full_path->to_string, "testresults/$file") if -e $full_path;
            }
        }
        elsif ($category eq 'ulogs') {
            my $ulogs_dir = path($res_dir)->child('ulogs');
            for my $file (@{$job->test_uploadlog_list}) {
                my $full_path = $ulogs_dir->child($file);
                $zip->addFile($full_path->to_string, "testresults/ulogs/$file") if -e $full_path;
            }
        }
    }

    if ($category eq 'all' || $category eq 'assets') {
        my $assets = $job->jobs_assets;
        while (my $ja = $assets->next) {
            my $asset = $ja->asset;
            my $disk_file = $asset->disk_file;
            next unless $disk_file && -e $disk_file;
            log_debug 'Adding asset ' . $asset->name . ' to archive';
            my $zip_path = $asset->type . '/' . $asset->name;
            if (-d $disk_file) {
                $zip->addTree($disk_file, $zip_path . '/');
            }
            else {
                $zip->addFile($disk_file, $zip_path);
            }
        }
    }

    cleanup_cache();
    my $temp_path = $cache_dir->child($archive_name . '.tmp.' . random_hex(8));
    my $status = $zip->writeToFileNamed($temp_path->to_string);
    unless ($status == AZ_OK) {
        $temp_path->remove if -e $temp_path;
        log_error "Failed to write archive for job $job_id to $temp_path: $status";
        die "Failed to create archive: $status";
    }
    rename $temp_path->to_string, $archive_path->to_string
      or die "Could not rename $temp_path to $archive_path: $!";
    return $archive_path;
}

sub is_cache_limit_exceeded ($current_size, $available, $total) {
    return $current_size > get_cache_limit() || ($available / $total * 100) < get_min_free_percentage();
}

sub cleanup_cache () {
    my $cache_dir = path(archive_cache_dir());
    return unless -d $cache_dir;
    try { _perform_cache_cleanup($cache_dir) }
    catch ($e) { log_error "Failed to cleanup archive cache: $e" }    # uncoverable statement
}

sub _perform_cache_cleanup ($cache_dir) {
    my ($available, $total) = check_df($cache_dir->to_string);
    my $category_regex = join '|', VALID_CATEGORIES;
    my $archives = $cache_dir->list->grep(sub { $_->basename =~ /^job_\d+(?:_(?:$category_regex))?\.zip$/ })->map(
        sub {
            my $stat = $_->stat;
            {path => $_, mtime => $stat->mtime, size => $stat->size};
        })->sort(sub { $a->{mtime} <=> $b->{mtime} });
    my $current_cache_size = 0;
    $archives->each(sub ($item, @) { $current_cache_size += $item->{size} });

    return unless is_cache_limit_exceeded($current_cache_size, $available, $total);
    log_info 'Archive cache exceeds limits (size: '
      . human_readable_size($current_cache_size)
      . '), cleaning up oldest archives';
    my $target_size = get_cache_limit() * (get_watermark_percentage() / 100);
    while ($current_cache_size > $target_size && (my $oldest = shift @$archives)) {
        log_info 'Removing old archive ' . $oldest->{path};
        $oldest->{path}->remove;
        $current_cache_size -= $oldest->{size};
    }
}

1;
