# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Controller::File;
use Mojo::Base 'Mojolicious::Controller', -signatures;

BEGIN { $ENV{MAGICK_THREAD_LIMIT} = 1; }

use OpenQA::Needles;
use OpenQA::Archive;
use OpenQA::Utils qw(:DEFAULT prjdir assetdir imagesdir archive_marker_error);
use File::Basename;
use Feature::Compat::Try;
use File::Spec;
use File::Spec::Functions 'catfile';
use Data::Dump 'pp';
use Mojo::File 'path';
use Scalar::Util qw(blessed);

has static => sub { Mojolicious::Static->new };

sub needle ($self) {
    # do the format splitting ourselves instead of using mojo to restrict the suffixes
    # 13.1.png would be format 1.png otherwise
    my ($name, $dummy, $format) = fileparse($self->param('name'), qw(.png .txt));
    my $distri = $self->param('distri');
    my $version = $self->param('version') || '';
    my $jsonfile = $self->param('jsonfile') || '';

    # locate the needle in the needle directory for the given distri and version
    my $needledir = needledir($distri, $version);

    # make sure the directory of the file parameter is a real subdir of testcasedir before
    # using it to find needle subdirectory, to prevent access outside of the zoo
    if ($jsonfile && !is_in_tests($jsonfile) && !OpenQA::Needles::is_in_temp_dir($jsonfile)) {
        my $prjdir = prjdir();
        warn "$jsonfile is not in a subdir of $prjdir/share/tests or $prjdir/tests";
        return $self->render(text => 'Forbidden', status => 403);
    }
    # If the json file is not in the tests we may be using a temporary
    # directory for needles from a different git SHA
    $needledir = dirname($jsonfile) if ($jsonfile && OpenQA::Needles::is_in_temp_dir($jsonfile));
    # Reject directory traversal breakouts here...
    if (index($jsonfile, '..') != -1) {
        warn "jsonfile value $jsonfile is invalid, cannot contain ..";
        return $self->render(text => 'Forbidden', status => 403);
    }
    # we need to handle the needle being in a subdirectory - we cannot assume it is always just
    # '$needledir/$name.$format'. figure out subdirectory elements from the JSON file path
    # Note this means you cannot just browse to /needles/distri/subdir/needle.png;
    # you can only find needles in subdirectories by passing the jsonfile parameter
    my ($dummy1, $path, $dummy2) = fileparse($jsonfile);
    # drop the trailing / from $path
    $path = substr $path, 0, -1;
    if (index($path, '/needles') != -1) {
        # we got something like /var/lib/openqa/share/tests/distri/needles/(subdir)/needle.json
        my @elems = split qr{/needles}, $path, 2;
        if (defined $elems[1]) {
            $needledir .= $elems[1];
        }
    }
    elsif ($path ne '.') {
        # we got something like subdir/needle.json, $path will be "subdir"
        $needledir .= "/$path";
    }
    push @{$self->static->paths}, $needledir;

    # name is an URL parameter and can't contain slashes, so it should be safe
    return $self->_serve_static($name . $format);
}

sub _needle_by_id_and_extension ($self, $extension) {
    return $self->reply->not_found unless my $needle_id = $self->param('needle_id');
    return $self->reply->not_found unless my $needle = $self->schema->resultset('Needles')->find($needle_id);

    my $needle_dir = $needle->directory->path;
    my $needle_filename = $needle->name . $extension;

    push @{$self->static->paths}, $needle_dir;
    return $self->_serve_static($needle_filename);
}

sub needle_image_by_id ($self) {
    return $self->_needle_by_id_and_extension('.png');
}

sub needle_json_by_id ($self) {
    return $self->_needle_by_id_and_extension('.json');
}

sub _set_test ($self) {
    $self->{job} = $self->schema->resultset('Jobs')->find({'me.id' => $self->param('testid')});
    return undef unless $self->{job};

    if ($self->{job}->archived && (my $error = archive_marker_error($self->app))) {
        $self->{archive_marker_error} = $error;
        return undef;
    }

    $self->{testdirname} = $self->{job}->result_dir;
    return undef unless $self->{testdirname};
    push @{$self->static->paths}, $self->{testdirname}, "$self->{testdirname}/ulogs";
    return 1;
}

sub test_file ($self) {
    if (!$self->_set_test) {
        return $self->render(text => $self->{archive_marker_error}, status => 424)
          if $self->{archive_marker_error};
        return $self->reply->not_found;
    }
    return $self->_serve_static($self->param('filename'));
}

sub download_asset ($self) {
    # we handle this in apache, but need it in tests for asset cache
    # so minimal security is good enough
    my $path = $self->param('assetpath');
    return $self->reply->not_found if $path =~ qr/\.\./;

    my $file = path(assetdir(), $path)->to_string;
    my $is_text = $self->_set_headers($file);
    return $self->reply->not_found unless -f $file && -r _;
    $self->reply->file($file);
}

sub download_archive ($self) {
    # so minimal security is good enough
    my $path = $self->param('archivepath');
    return $self->reply->not_found if $path =~ qr/\.\./;
    my $file = path(OpenQA::Archive::archive_cache_dir(), $path)->to_string;
    return $self->reply->not_found unless -f $file && -r _;
    $self->res->headers->content_type('application/zip');
    $self->res->headers->content_disposition("attachment; filename=$path;");
    $self->reply->file($file);
}

sub test_asset ($self) {
    my $jobid = $self->param('testid');
    my %cond = ('me.id' => $jobid);
    if ($self->param('assetid')) { $cond{'asset.id'} = $self->param('assetid') }
    elsif ($self->param('assettype') and $self->param('assetname')) {
        $cond{name} = $self->param('assetname');
        $cond{type} = $self->param('assettype');
    }
    else { return $self->render(text => 'Missing or wrong parameters provided', status => 400) }

    my %asset;
    my $attrs
      = {join => {jobs_assets => 'asset'}, +select => [qw(asset.name asset.type)], +as => [qw(name type)], rows => 1};
    my $res = $self->schema->resultset('Jobs')->search(\%cond, $attrs);
    if ($res and $res->first) { %asset = $res->first->get_columns }
    else { return $self->reply->not_found }

    # find the asset path
    my $path = locate_asset($asset{type}, $asset{name}, relative => 1);
    $path = catfile($path, $self->param('subpath')) if $self->param('subpath');
    return $self->render(text => 'invalid character in path', status => 400)
      if ($path =~ /\/\.\./ || $path =~ /\.\.\//);

    # map to URL - mojo will canonicalize
    my $url = $self->url_for('download_asset', assetpath => $path);

    $self->app->log->debug("redirect to $url");
    # pass the redirect to the reverse proxy - might come back to use
    # in case there is no proxy (e.g. in tests)
    return $self->redirect_to($url);
}

sub archive ($self) {
    return $self->reply->not_found unless my $job = $self->schema->resultset('Jobs')->find($self->param('testid'));
    my $category = $self->param('category') // 'all';
    my %valid = map { $_ => 1 } OpenQA::Archive::VALID_CATEGORIES;
    return $self->reply->not_found unless $valid{$category};
    if ($job->archived && (my $error = archive_marker_error($self->app))) {
        return $self->render(text => $error, status => 424);
    }
    my $job_id = $job->id;
    my $archive_name = OpenQA::Archive::job_archive_filename($job_id, $category);
    my $cache_dir = path(OpenQA::Archive::archive_cache_dir());
    my $archive_path = $cache_dir->child($archive_name);
    return $self->_redirect_to_archive($archive_path) if -e $archive_path;
    $self->app->log->info("Enqueuing create_zip_archive for job $job_id (category: $category)");
    my %options = (notes => {job_id => $job_id, category => $category}, priority => -10, expire => 3600);
    $self->app->minion->enqueue(create_zip_archive => [$job_id, $category], \%options);
    $self->render('test/archive_wait', job => $job);
}

sub _redirect_to_archive ($self, $archive_path) {
    my $url = $self->url_for('download_archive', archivepath => $archive_path->basename);
    $self->app->log->debug("redirect to $url");
    return $self->redirect_to($url);
}

sub _set_headers ($self, $path) {
    my $filename = basename($path);
    my $headers = $self->res->headers;
    my $is_text = 0;
    if ($filename =~ m/\.([^\.]+)$/) {
        # guess content type from extension
        my $ext = $1;
        my $as_attachment = 1;
        if (my $filetype = $self->app->types->type($ext)) {
            $headers->content_type($filetype);
            if ($filetype =~ qr|^text/plain;?|) {
                $headers->header('X-Content-Type-Options', 'nosniff');
                $is_text = 1;
            }
            my $file_security_policy = $self->app->config->{global}->{file_security_policy};
            my $allow_insecure = $file_security_policy eq 'insecure-browsing';
            if ($file_security_policy =~ m/^domain:/ and my $file_domain = $self->app->config->{global}->{file_domain})
            {
                $allow_insecure = 1 if $file_domain eq $self->req->url->to_abs->host_port;
            }
            $as_attachment = 0 if ($allow_insecure || $filetype !~ m/(?:html|svg)/) && $ext ne 'iso';
        }
        # force saveAs
        $headers->content_disposition("attachment; filename=$filename;") if $as_attachment;
    }
    else {
        $headers->content_type('application/octet-stream');
    }
    return $is_text;
}

sub _serve_static ($self, $asset) {
    my $static = $self->static;
    my $log = $self->log;

    $log->debug('looking for ' . pp($asset) . ' in ' . pp($static->paths));
    $asset = $static->file($asset) if $asset && !ref $asset;
    return $self->reply->not_found unless $asset;
    $log->debug('found ' . pp($asset));

    blessed $asset && $asset->isa('Mojo::Asset::File') && $self->_set_headers($asset->path);
    $static->serve_asset($self, $asset);
    return !!$self->rendered;
}

# images are served by test_file, only thumbnails are special
sub test_thumbnail ($self) {
    if (!$self->_set_test) {
        return $self->render(text => $self->{archive_marker_error}, status => 424)
          if $self->{archive_marker_error};
        return $self->reply->not_found;
    }

    my $asset = $self->static->file('.thumbs/' . $self->param('filename'));
    return $self->_serve_static($asset);
}

# this is the agnostic route to images - usually served by apache directly
sub thumb_image ($self) {
    push @{$self->static->paths}, imagesdir();

    # name is an URL parameter and can't contain slashes, so it should be safe
    my $dir = $self->param('md5_dirname') || ($self->param('md5_1') . '/' . $self->param('md5_2'));
    return $self->_serve_static("$dir/.thumbs/" . $self->param('md5_basename'));
}

1;
