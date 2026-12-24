# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Controller::API::V1::Iso;
use Mojo::Base 'Mojolicious::Controller', -signatures;

use File::Basename;
use OpenQA::Utils;
use DBIx::Class::Timestamps 'now';
use OpenQA::Schema::Result::JobDependencies;
use HTTP::Status qw(:constants);
use Mojo::JSON;

use constant MANDATORY_PARAMETERS => qw(DISTRI VERSION FLAVOR ARCH);
use constant RESERVED_API_KEYS_RE => qr/^(?:async|scheduled_product_clone_id)$/;

=pod

=head1 NAME

OpenQA::WebAPI::Controller::API::V1::Iso

=head1 SYNOPSIS

  use OpenQA::WebAPI::Controller::API::V1::Iso;

=head1 DESCRIPTION

Implements API methods to handle job creation, cancellation and removal based on ISOs, ie,
schedule jobs for a given ISO, or cancel jobs for a given ISO.

=head1 METHODS

=over 4

=item show_scheduled_product()

Returns (status) information and jobs for a previously scheduled product via create().

=back

=cut

sub show_scheduled_product ($self) {
    my $scheduled_product_id = $self->param('scheduled_product_id');
    my $scheduled_products = $self->app->schema->resultset('ScheduledProducts');
    return $self->render(json => {error => 'Scheduled product does not exist.'}, status => 404)
      unless my $scheduled_product = $scheduled_products->find($scheduled_product_id);
    my @args = (include_job_ids => $self->param('include_job_ids'));
    $self->render(json => $scheduled_product->to_hash(@args));
}

sub _get_iso_params_and_validate ($self) {
    my $validation = $self->validation;
    my @param_keys = (qw(distri version flavor arch build));
    $validation->required($_) for @param_keys;
    return [map { $validation->param($_) } @param_keys] unless $validation->has_error;
    $self->reply->validation_error({format => 'json'});
    return 0;
}

=over 4

=item job_statistics()

Returns job statistics about the most recent scheduled products matching the
specified DISTRI, VERSION, FLAVOR, ARCH and BUILD parameters. Scheduled products
that are cancelling/cancelled are not considered.

This allows determining whether all jobs that have been scheduled for a certain
purpose are done and whether the jobs have passed. If jobs have been
cloned/restarted then only the state/result of the latest job is taken into
account.

The statistics are returned as nested JSON object with one key per present state
on outer level and one key per present result on inner level:

{
  done => {
    failed =>     {job_ids => [5057], scheduled_product_ids => [330]},
    incomplete => {job_ids => [5056], scheduled_product_ids => [330]},
  }
}

One can check for the existence of keys in the returned JSON object to check
whether certain states/results are present. The concrete job IDs and scheduled
product IDs for each combination are mainly returned for easier retracing but
could also be used to generate a more detailed report.

If a scheduled product has a SUBMISSION_ID setting (or the setting specified via
`additional_jobs_by`), additional jobs that have been created with that setting
are returned as well.

Jobs are deduplicated by their main settings like with `/jobs?latest` (see
documentation of that route for details).

=back

=cut

sub job_statistics ($self) {
    return undef unless my $params = $self->_get_iso_params_and_validate;
    my $groups = $self->groups_for_globs;
    return $self->render(json => {}) if !defined $groups;
    my $group_ids = @$groups ? [map { $_->id } @$groups] : undef;
    my $include_null_groups
      = ($self->validation->param('not_group_glob') && !$self->validation->param('group_glob')) ? 1 : 0;
    my $scheduled_products = $self->app->schema->resultset('ScheduledProducts');
    unshift @$params, $self->param('additional_jobs_by') // 'SUBMISSION_ID';
    $self->render(json => $scheduled_products->job_statistics($params, $group_ids, $include_null_groups));
}

=over 4

=item update_note()

Adds/updates a note on the latest scheduled product matching the specified
DISTRI, VERSION, FLAVOR, ARCH and BUILD parameters. This note is shown on the
web UI. The ID of the scheduled product where the note was added/updated is
returned, e.g. `{updated_product_id: 42}`.

=back

=cut

sub update_note ($self) {
    my $validation = $self->validation;
    $validation->required('note');
    return undef unless my $params = $self->_get_iso_params_and_validate;
    my $scheduled_products = $self->app->schema->resultset('ScheduledProducts');
    $self->render(json => $scheduled_products->update_note($params, $validation->param('note')));
}

sub validate_create_parameters ($self) {
    my $validation = $self->validation;
    $validation->required($_) for (MANDATORY_PARAMETERS);
    return 1 unless $validation->has_error;

    my $error = 'Error: missing parameters:';
    my $log = $self->log;
    for my $k (MANDATORY_PARAMETERS) {
        $log->debug(@{$validation->error($k)}) if $validation->has_error($k);
        $error .= ' ' . $k if $validation->has_error($k);
    }
    $self->render(text => $error, status => 400);
    return 0;
}

sub validate_download_parameters ($self, $params) {
    my @check = check_download_passlist($params, $self->app->config->{global}->{download_domains});
    return 1 unless @check;

    my ($status, $param, $url, $host) = @check;
    $self->log->debug("$param - $url");
    my $error
      = $status == 2
      ? 'Asset download requested but no domains passlisted! Set download_domains.'
      : "Asset download requested from non-passlisted host $host.";
    $self->render(text => $error, status => 403);
    return 0;
}

=over 4

=item create()

Schedule jobs for assets matching the required settings DISTRI, VERSION, FLAVOR and ARCH
passed to the method as arguments. Returns a JSON block containing the number of jobs
created, their job ids and the information for jobs that could not be scheduled.

Supports an optional C<_FAIL_IF_NO_JOBS> parameter. When set to C<1>, the request fails with
a C<400 Bad Request> if no jobs are scheduled (unless C<async=1> is used). In either case, the
scheduled product status is set to C<fatal_error>.

Supports an optional C<_RETURN_OR_SCHEDULE> parameter. When set to C<1>, an existing scheduled
product with the same C<DISTRI>, C<VERSION>, C<FLAVOR>, C<ARCH>, C<BUILD> and equivalent settings is
returned instead of creating a new product or scheduling jobs. Settings with a C<__> prefix and the
control arguments consumed by C<_schedule_iso> (including C<_FAIL_IF_NO_JOBS> and this flag) are
ignored for this comparison; job-affecting settings such as C<_PRIORITY> and C<TEST> must match.
The newest matching product is returned regardless of status with C<scheduled_product_id>, C<reused>
set to C<true>, its stored C<status>, C<count>, C<ids> and C<failed>; a stored C<error> is returned
with C<400 Bad Request>. Matching requests with C<async=1> are answered synchronously without
enqueueing a Minion job. On PostgreSQL the lookup and creation are serialized with an advisory transaction lock;
on other databases the transaction is best-effort. Older servers store C<_RETURN_OR_SCHEDULE> as an
ordinary job setting, so clients should only send it when the server supports it.

=back

=cut

sub create ($self) {
    my $raw_params = $self->req->params->to_hash;
    my $params = {map { ($_ !~ RESERVED_API_KEYS_RE ? uc : $_) => $raw_params->{$_} } keys %$raw_params};
    my $validation = $self->validation;
    $validation->input({%$params});
    my $async = delete $params->{async};    # whether to run the operation as a Minion job
    my $scheduled_product_clone_id
      = delete $params->{scheduled_product_clone_id};    # ID of a previous product to clone settings from
    $validation->optional('_RETURN_OR_SCHEDULE')->in(0, 1);
    if ($validation->has_error('_RETURN_OR_SCHEDULE')) {
        $self->reply->validation_error({format => 'json'});
        return undef;
    }
    my $return_or_schedule = $validation->param('_RETURN_OR_SCHEDULE') // 0;
    my $log = $self->app->log;
    my $scheduled_products = $self->schema->resultset('ScheduledProducts');

    # validate parameter
    if (defined $scheduled_product_clone_id) {
        $validation->required('scheduled_product_clone_id')->num();
        if ($validation->has_error) {
            return $self->render(text => 'Specified scheduled_product_id is invalid.', status => 400);
        }
    }
    else {
        return undef unless $self->validate_create_parameters;
    }

    # add parameters from the product to be cloned to the %params for the new scheduled product
    my %params;
    if (defined $scheduled_product_clone_id) {
        # add clone params from previous scheduled product
        my $previously_scheduled_product = $scheduled_products->find($scheduled_product_clone_id);
        if (!$previously_scheduled_product) {
            return $self->render(text => 'Scheduled product to clone settings from not found.', status => 404);
        }
        my $settings_to_clone = $previously_scheduled_product->settings // {};
        for my $required_param (MANDATORY_PARAMETERS) {
            if (!defined $settings_to_clone->{$required_param}) {
                return $self->render(
                    text => "Scheduled product to clone settings from misses $required_param.",
                    status => 404
                );
            }
        }
        %params = %$settings_to_clone;

        # remove parameters from product to be cloned that would conflict with the new arguments
        if ($params->{TEST}) {    # TEST conflicts with _DEPRIORITIZEBUILD and _OBSOLETE
            delete $params{$_} for qw(_DEPRIORITIZEBUILD _OBSOLETE);
        }
    }

    # add user-specified $params to %params for the new scheduled product and validate download parameters
    # note: URL-encoded slashes are restored
    $params{$_} = ($params->{$_} =~ s@%2F@/@gr) for keys %$params;
    return undef unless $self->validate_download_parameters(\%params);

    # add entry to ScheduledProducts table and log event, reusing an equivalent product if requested
    my $scheduled_product;
    if ($return_or_schedule) {
        my $reused;
        ($scheduled_product, $reused) = $scheduled_products->find_or_create_with_event(\%params, $self->current_user);
        if ($reused) {
            my ($response, $status)
              = $scheduled_product->scheduling_result_response($scheduled_product->results // {}, HTTP_BAD_REQUEST);
            $response->{reused} = Mojo::JSON->true;
            $response->{status} = $scheduled_product->status;
            return $self->render(json => $response, status => $status);
        }
    }
    else {
        $scheduled_product = $scheduled_products->create_with_event(\%params, $self->current_user);
    }
    my $scheduled_product_id = $scheduled_product->id;

    # only spawn Minion job and return IDs if async flag has been passed
    return $self->render(json => $scheduled_product->enqueue_minion_job(\%params)) if $async;

    # schedule jobs synchronously (hopefully within the timeout)
    my $scheduled_jobs = $scheduled_product->schedule_iso(\%params, undef);
    my ($response, $status) = $scheduled_product->scheduling_result_response($scheduled_jobs);
    return $self->render(json => $response, status => $status) if $scheduled_jobs->{error};

    my $created_job_count = $response->{count};
    my $debug_message = "Created $created_job_count jobs";
    if (my $failed_job_count = scalar @{$response->{failed}}) {
        $debug_message .= " but failed to create $failed_job_count jobs";
    }
    $log->debug($debug_message);

    $self->render(json => $response);
}

=over 4

=item destroy()

Delete jobs whose ISO setting match a particular ISO argument passed to the method. Return a
JSON block containing the number of jobs deleted.

=back

=cut

sub destroy ($self) {
    my $iso = $self->stash('name');
    $self->emit_event('openqa_iso_delete', {iso => $iso});

    my $schema = $self->schema;
    my $settings_conds = $schema->resultset('JobSettings')->conds_for_settings({ISO => $iso});
    my @jobs = $schema->resultset('Jobs')->search($settings_conds)->all;
    if (my $error = archive_marker_error($self->app)) {
        return $self->render(json => {error => $error}, status => 424) if grep { $_->archived } @jobs;
    }

    for my $job (@jobs) {
        $self->emit_event('openqa_job_delete', {id => $job->id});
        $job->delete;
    }
    $self->render(json => {count => scalar @jobs});
}

=over 4

=item cancel()

Cancel jobs whose ISO setting match a particular ISO argument passed to the method.
Return number of cancelled jobs within a JSON block.

=back

=cut

sub cancel ($self) {
    my $iso = $self->stash('name');
    $self->emit_event('openqa_iso_cancel', {iso => $iso});

    my $res = $self->schema->resultset('Jobs')->cancel_by_settings({ISO => $iso}, 0);
    $self->render(json => {result => $res});
}

1;
