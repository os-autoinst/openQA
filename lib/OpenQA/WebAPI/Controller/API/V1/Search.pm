# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Controller::API::V1::Search;
use Mojo::Base 'Mojolicious::Controller', -signatures;

use OpenQA::Utils;
use Mojo::File 'path';
use IPC::Run;
use HTTP::Status qw(:constants);
use List::Util qw(min);
use Time::Seconds;

use constant MIN_KEYWORDS_LENGTH => 3;

=pod

=head1 NAME

OpenQA::WebAPI::Controller::API::V1::Search

=head1 SYNOPSIS

  use OpenQA::WebAPI::Controller::API::V1::Search;

=head1 DESCRIPTION

Implements API methods to search (for) tests.

=head1 METHODS

=cut

# Helper methods

=over 4

=item query()

Renders an array of search results.

=over 8

=item q

One or multiple keywords, treated as literal strings. Leading and trailing
whitespace is removed and at least 3 characters are required. A descriptive
error is returned if the given keywords are too short.

The number of rows fetched from the database per query is limited by the
B<search_row_limit> config option.

=back

The response will have these fields:

=over

=item B<data>: the array of search results, with B<occurrence> and B<contents> in case of a fulltext match

=item B<error>: an array of errors if validation or retrieving results failed

=back

The B<data> and B<error> fields are mutually exclusive.

=back

=cut

sub _search_perl_modules ($self, $keywords, $cap) {
    my @results;
    my $distris = path(OpenQA::Utils::testcasedir);
    for my $distri ($distris->list({dir => 1})->map('realpath')->uniq()->each) {
        # Skip files residing in the test root
        next unless -d $distri;

        # Test module filenames
        for my $filename (
            $distri->list_tree()->head($cap)->map('to_rel', $distris)->grep(qr/.*\Q$keywords\E.*\.p[my]$/)->each)
        {
            push @results, {occurrence => $filename};
            $cap--;
        }
        last if $cap < 1;

        # Contents of test modules
        my @cmd = ('git', '-C', $distri, 'grep', '--line-number', '--no-index', '-F', '-e', $keywords, '--', '*.p[my]');
        my $stdout;
        my $stderr;
        IPC::Run::run(\@cmd, \undef, \$stdout, \$stderr);
        return $self->render(json => {error => "Grep failed: $stderr"}, status => HTTP_BAD_REQUEST) if $stderr;

        my $basename = $distri->basename;
        my $last_filename = '';
        my @lines = split /\n/, $stdout;
        foreach my $match (@lines) {
            next unless length $match;
            my ($filename, $linenr, $contents) = split /:/, $match, 3;
            # Prefix each line with a 5 digit-padded number
            $contents = sprintf('%5d ', $linenr) . $contents;
            # Merge lines occurring in the same file
            if ($filename eq $last_filename) {
                $results[-1]->{contents} .= "\n$contents";
                next;
            }
            $last_filename = $filename;
            push @results, {occurrence => "$basename/$filename", contents => $contents};
            # For the purposes of the limit, all lines in the same file count as one
            $cap--;
            last if $cap < 1;
        }
    }
    return \@results;
}

sub _like ($keywords) {
    $keywords =~ s/([\\%_])/\\$1/g;
    return {like => "%${keywords}%"};
}

sub _search_job_modules ($self, $keywords, $limit) {
    my @results;
    return \@results if $limit < 1;
    my $last_job = -1;
    my $like = _like($keywords);
    # Get job modules for distinct jobs (by the columns comprising the computed name)
    my $job_modules = $self->schema->resultset('JobModules')->search(
        {-or => {name => $like}},
        {
            join => 'job',
            group_by =>
              ['me.id', 'job.DISTRI', 'job.VERSION', 'job.FLAVOR', 'job.TEST', 'job.ARCH', 'job.MACHINE', 'job.id'],
            select => [qw(me.id me.script me.job_id job.DISTRI job.VERSION job.FLAVOR job.ARCH job.BUILD job.TEST)],
            order_by => {-desc => 'job_id'}})->slice(0, $limit - 1);
    while (my $job_module = $job_modules->next) {
        my $contents = $job_module->script;
        if ($job_module->job_id == $last_job) {
            $results[-1]->{contents} .= "\n$contents";
            next;
        }
        $last_job = $job_module->job_id;
        push @results, {occurrence => $job_module->job->name, contents => $contents, job_id => $job_module->job_id};
    }
    return \@results;
}

sub _search_job_templates ($self, $keywords, $limit) {
    my @results;
    return \@results if $limit < 1;
    my $last_group = -1;
    my $like = _like($keywords);

    # Take into account names of test suites in cases where the job template itself has no name or description,
    # but is based off of a test suite
    my $templates = $self->schema->resultset('JobTemplates')->search(
        {-or => ['me.name' => $like, 'me.description' => $like, 'test_suite.name' => $like]},
        {
            join => 'test_suite',
            order_by => [{-desc => 'group_id'}, {-asc => 'me.id'}]})->slice(0, $limit - 1);
    while (my $template = $templates->next) {
        my $template_name = $template->name ? $template->name : $template->test_suite->name;
        my $contents = $template_name . "\n" . $template->description;

        if ($template->group->id == $last_group) {
            $results[-1]->{contents} .= "\n$contents";
            next;
        }
        $last_group = $template->group->id;
        push @results, {occurrence => $template->group->name, contents => $contents};
    }
    return \@results;
}

sub query ($self) {
    my $validation = $self->validation;
    $validation->required('q', 'trim')->size(MIN_KEYWORDS_LENGTH, undef);
    if ($validation->has_error) {
        return $self->render(
            json => {error => 'Search query must be at least ' . MIN_KEYWORDS_LENGTH . ' characters long'},
            status => HTTP_BAD_REQUEST
        ) if exists $validation->input->{q};
        return $self->reply->validation_error({format => 'json'});
    }

    # Allow n queries per minute, per user (if logged in)
    my $lockname = 'webui_query_rate_limit';
    if (my $user = $self->current_user) { $lockname .= $user->username }
    return $self->render(json => {error => 'Rate limit exceeded'}, status => HTTP_BAD_REQUEST)
      unless $self->app->minion->lock($lockname, ONE_MINUTE, {limit => $self->app->config->{rate_limits}->{search}});

    my $cap = $self->app->config->{global}->{search_results_limit};
    my $row_limit = $self->app->config->{global}->{search_row_limit};
    my %results;
    my $keywords = $validation->param('q');

    my %json = (total_count => 0, results => \%results);
    my $perl_module_results = $self->_search_perl_modules($keywords, $cap);
    return undef unless ref $perl_module_results eq 'ARRAY';
    $json{total_count} += @{$perl_module_results};
    $cap -= @{$perl_module_results};
    $results{code} = $perl_module_results;
    return $self->render(json => {data => \%json}) if $cap <= 0;

    my $job_module_results = $self->_search_job_modules($keywords, min($cap, $row_limit));
    $json{total_count} += @{$job_module_results};
    $cap -= @{$job_module_results};
    $results{modules} = $job_module_results;
    return $self->render(json => {data => \%json}) if $cap <= 0;

    my $job_template_results = $self->_search_job_templates($keywords, min($cap, $row_limit));
    $json{total_count} += @{$job_template_results};
    $results{templates} = $job_template_results;

    $self->render(json => {data => \%json});
}

1;
