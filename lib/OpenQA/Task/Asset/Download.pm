# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Task::Asset::Download;
use Mojo::Base 'Mojolicious::Plugin', -signatures;
use OpenQA::Constants qw(DEFAULT_DOWNLOAD_REPO_TIMEOUT);
use OpenQA::Task::SignalGuard;
use OpenQA::Utils qw(check_download_url is_repo_download redact_url_credentials);
use OpenQA::Downloader;
use Mojo::File 'path';
use Time::Seconds;

sub register ($self, $app, @args) { $app->minion->add_task(download_asset => \&_download); }

sub _create_symlinks ($job, $ctx, $assetpath, $other_destinations) {
    my @error_message;
    for my $link_path (@$other_destinations) {
        $ctx->debug(qq{Creating symlink "$link_path" to "$assetpath"});
        symlink($assetpath, $link_path) || push @error_message,
          "Cannot create symlink from $assetpath to $link_path: $!";
    }
    if (scalar(@error_message) > 0) {
        $ctx->error(my $msg = join "\n", @error_message);
        return $job->fail($msg);
    }
    return undef;
}

sub _download ($job, $url, $assetpaths, $do_extract, $options = {}) {
    $options //= {};
    my $ensure_task_retry_on_termination_signal_guard = OpenQA::Task::SignalGuard->new($job);
    my $app = $job->app;
    my $job_id = $job->id;

    # deal with one download task has many destinations
    my $assetpath = $assetpaths;
    my @other_destinations;
    if (ref($assetpaths) eq 'ARRAY') {
        @other_destinations = @$assetpaths;
        $assetpath = shift @other_destinations;
    }
    else {
        $assetpaths = [$assetpaths];
    }

    # Prevent multiple asset download tasks for the same asset to run in parallel
    return $job->retry({delay => 30})
      unless my $guard = $app->minion->guard("limit_asset_download_${assetpath}_task", 2 * ONE_HOUR);

    my $log = $app->log;
    my $ctx = $log->context("[#$job_id]");
    my $log_url = redact_url_credentials($url);

    my $is_repo = is_repo_download($url, $assetpath);

    # skip download if the one dest file exists (in case multiple downloads of same ISO are scheduled);
    # repo assets must not be skipped because re-syncing an existing directory is the point
    my @existing_dest_files;
    my @missing_dest_files;
    -e ? push @existing_dest_files, $_ : push @missing_dest_files, $_ for @$assetpaths;
    if (@existing_dest_files && !$is_repo) {
        $ctx->info(my $msg = qq{Skipping download of "$log_url" because file "$existing_dest_files[0]" already exists});
        _create_symlinks($job, $ctx, $existing_dest_files[0], \@missing_dest_files) if @missing_dest_files;
        return undef;
    }

    unless (-w (my $assetdir = path($assetpath)->dirname)) {
        $ctx->error(my $msg = qq{Cannot write to asset directory "$assetdir"});
        return $job->fail($msg);
    }

    # check whether URL is passlisted for download. this should never fail;
    # if it does, it means this task has been created without going
    # through the ISO API controller, and that means either a code
    # change we didn't think through or someone being evil
    if (my ($status, $host) = check_download_url($url, $app->config->{global}->{download_domains})) {
        my $empty_passlist_note = ($status == 2 ? ' (which is empty)' : '');
        $ctx->error(my $msg = qq{Host "$host" of URL "$log_url" is not on the passlist$empty_passlist_note});
        return $job->user_fail($msg);
    }

    if ($do_extract) { $ctx->debug(qq{Downloading and uncompressing "$log_url" to "$assetpath"}) }
    else { $ctx->debug(qq{Downloading "$log_url" to "$assetpath"}) }

    my $downloader = OpenQA::Downloader->new(
        log => $ctx,
        tmpdir => $ENV{MOJO_TMPDIR},
        rsync_password_file => $app->config->{global}->{rsync_password_file},
        repo_timeout => $app->config->{global}->{download_repo_timeout} // DEFAULT_DOWNLOAD_REPO_TIMEOUT,
    );
    my $dl_options = {
        %$options,
        extract => $do_extract,
        is_repo => $is_repo,
        on_success => sub {
            # only repository directories need a fixed mode (traversable/readable by the test code);
            # file downloads keep the configurable DOWNLOAD_PERMISSION applied by OpenQA::Downloader
            chmod 0755, $assetpath if $is_repo;
            $ctx->debug(qq{Download of "$assetpath" successful});
        }
    };
    return _create_symlinks($job, $ctx, $assetpath, \@other_destinations)
      unless my $err = $downloader->download($url, $assetpath, $dl_options);
    my $res = $downloader->res;
    $ctx->error(my $msg = qq{Downloading "$log_url" failed with: $err});
    return !$err && $res && $res->is_success ? $job->finish($msg) : $job->user_fail($msg);
}

1;
