# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Controller::API::V1::CustomTest;
use Mojo::Base 'Mojolicious::Controller', -signatures;

=head1 NAME

OpenQA::WebAPI::Controller::API::V1::CustomTest - API to create custom test jobs

=cut

use OpenQA::App;
use OpenQA::CustomTest
  qw(TEST_MODULE test_module_name store_test_module custom_test_settings config_settings supported_languages);
use OpenQA::JobSettings;
use OpenQA::Jobs::Constants qw(valid_job_id);
use OpenQA::Log qw(redact_settings);
use OpenQA::Scheduler::Client;
use OpenQA::Utils qw(create_downloads_list create_git_clone_list parse_assets_from_settings);
use Feature::Compat::Try;
use HTTP::Status qw(:constants);
use Mojo::File qw(path);

use constant DRY_RUN => "dry run\n";

my @OPTIONS = qw(code language schedule dry_run job);
my @GENERIC_MODULE_SETTINGS = qw(CUSTOM_TEST_URL CUSTOM_TEST_PRE_COMMANDS CUSTOM_TEST_POST_COMMANDS);

sub _missing_assets ($job, $module, $downloads) {
    my %ignored = map { $_ => 1 } $module, map { path($_->[0])->basename } values %$downloads;
    return [grep { !$ignored{path($_)->basename} } @{$job->missing_assets}];
}

=over 4

=item create()

Creates a job based on a configurable test distribution (C<[custom_test]> config
section) or, if C<job> is specified, based on the settings of the specified job.
The job runs the test modules specified via C<schedule> (defaults to the config)
and then either the module configured via the C<[custom_test]> config section or
a generic test module controlled by the settings C<CUSTOM_TEST_URL>,
C<CUSTOM_TEST_PRE_COMMANDS>, C<CUSTOM_TEST_POST_COMMANDS>,
C<CUSTOM_TEST_CONSOLE> and C<CUSTOM_TEST_TIMEOUT>. The parameter C<code> replaces
the test module with custom test module code in the language specified via
C<language> (Perl, Python or Lua). All other parameters override settings, an
empty value deletes the setting. Pass C<dry_run=1> to only return the test module
code and settings.

=back

=cut

sub create ($self) {
    my $params = $self->req->params->to_hash;
    my %options = map { $_ => delete $params->{$_} } @OPTIONS;
    my $config = OpenQA::App->singleton->config->{custom_test};
    my $base_job;
    my $base_job_id = $options{job} // '';
    if (length $base_job_id) {
        return $self->render(status => HTTP_BAD_REQUEST, json => {error => 'Invalid job ID'})
          unless valid_job_id $base_job_id;
        $base_job = $self->schema->resultset('Jobs')->find($base_job_id);
        return $self->render(status => HTTP_BAD_REQUEST, json => {error => 'Job does not exist'}) unless $base_job;
    }
    my $base_settings = $base_job ? $base_job->settings_hash : config_settings($config);
    my $language = $options{language} // 'perl';
    my $custom_code = $options{code};
    my ($module, $generic);
    if (length($custom_code // '')) {
        return $self->render(status => HTTP_BAD_REQUEST, json => {error => "Unsupported language '$language'"})
          unless grep { $_ eq $language } supported_languages;
        $module = test_module_name($custom_code, $language);
    }
    elsif (length(my $configured_module = $config->{module} // '')) {
        $module = $configured_module;
    }
    else {
        $custom_code = TEST_MODULE;
        $module = test_module_name($custom_code, $language = 'python');
        $generic = 1;
    }
    my $schedule = $options{schedule} // ($base_job ? $base_settings->{SCHEDULE} : undef);
    $schedule //= $config->{schedule};
    my $settings = custom_test_settings($base_settings, $module, $schedule, $params);
    OpenQA::JobSettings::parse_url_settings($settings);
    if ($base_job) {
        $settings->{CLONED_FROM} = $self->url_for('test', testid => $base_job->id)->to_abs->to_string;
    }
    return $self->render(
        status => HTTP_BAD_REQUEST,
        json => {error => 'Specify custom test module code or at least one of ' . join ', ', @GENERIC_MODULE_SETTINGS}
    ) if $generic && !grep { length($settings->{$_} // '') } @GENERIC_MODULE_SETTINGS;
    my $has_boot_asset = grep { $_->{type} ne 'other' } values %{parse_assets_from_settings($settings)};
    return $self->render(
        status => HTTP_BAD_REQUEST,
        json => {error => 'Specify the image to boot, e.g. HDD_1 or ISO'}) unless $has_boot_asset;
    my %dry_run_result = (settings => redact_settings($settings), code => $custom_code, language => $language);
    my $schema = $self->schema;
    my $gru = $self->gru;
    my (@minion_ids, $job_id, $missing_assets);
    try {
        $schema->txn_do_retry_on_deadlock(
            sub {
                my $job = $schema->resultset('Jobs')->create_from_settings($settings);
                my $downloads = create_downloads_list($settings);
                $missing_assets = _missing_assets($job, $module, $downloads);
                die DRY_RUN if $options{dry_run};
                die 'Missing assets: ' . join(', ', @$missing_assets) . "\n" if @$missing_assets;
                store_test_module($custom_code, $language) if length($custom_code // '');
                $job_id = $job->id;
                push @{$downloads->{$_}}, [$job_id] for keys %$downloads;
                $gru->enqueue_download_jobs($downloads, \@minion_ids);
                $gru->enqueue_git_clones(create_git_clone_list($settings), [$job_id], \@minion_ids);
            },
            sub { $gru->obsolete_minion_jobs(\@minion_ids) });
    }
    catch ($e) {
        return $self->render(json => {%dry_run_result, missing_assets => $missing_assets}) if $e eq DRY_RUN;
        $gru->obsolete_minion_jobs(\@minion_ids);
        chomp $e;
        return $self->render(status => HTTP_BAD_REQUEST, json => {error => $e});
    }
    OpenQA::Scheduler::Client->singleton->wakeup;
    $self->emit_event(openqa_job_create => {id => $job_id, %{redact_settings($settings)}});
    $self->render(json => {id => $job_id, test_module => $module});
}

1;
