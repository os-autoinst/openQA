# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::LiveHandler;
use Mojo::Base 'Mojolicious', -signatures;

use OpenQA::Schema;
use OpenQA::Log qw(setup_log redirect_warnings_to_log);
use OpenQA::Setup;
use OpenQA::Utils qw(service_port);

has secrets => sub { shift->schema->read_application_secrets };

# add attributes to store ws connections/transactions by job
# (see LiveViewHandler.pm for further descriptions of the particular attributes)
has [qw(cmd_srv_transactions_by_job devel_java_script_transactions_by_job status_java_script_transactions_by_job)] =>
  sub { {} };

# This method will run once at server start
sub startup ($self) {
    $self->moniker('openqa_webapi');
    $self->defaults(appname => 'openQA Live Handler');

    $self->ua->max_redirects(3);

    # Provide help to users early to prevent failing later on
    # misconfigurations
    return if $ENV{MOJO_HELP};

    OpenQA::Setup::read_config($self);
    setup_log($self);
    OpenQA::Setup::add_build_tx_time_header($self);
    $self->sessions->encrypted(1) if $self->sessions->can('encrypted');

    # Some plugins are shared between openQA micro services
    push @{$self->plugins->namespaces}, 'OpenQA::LiveHandler::Plugin', 'OpenQA::Shared::Plugin';
    $self->plugin('SharedHelpers');
    $self->plugin('CSRF');
    $self->plugin('Gru');    # to invoke $job->cancel() when stopping developer session

    OpenQA::Setup::set_secure_flag_on_cookies_of_https_connection($self);

    # Some controllers are shared between openQA micro services
    my $r = $self->routes->namespaces(['OpenQA::Shared::Controller', 'OpenQA::LiveHandler::Controller']);

    # register root routes: use same paths as the regular web UI but prefix everything with /liveviewhandler
    $r->get('/' => {json => {name => $self->defaults('appname')}});
    my $test_r = $r->any('/liveviewhandler/tests/<testid:num>');
    my $api_ro = $r->under('/liveviewhandler/api/v1')->to('Auth#auth_operator');

    # register websocket routes
    my $developer_auth = $test_r->under('/developer')->to('Session#ensure_operator');
    my $developer_r = $developer_auth->any('/');
    $developer_r->websocket('/ws-proxy')->name('developer_ws_proxy')->to('live_view_handler#ws_proxy');
    $test_r->websocket('/developer/ws-proxy/status')->name('status_ws_proxy')->to('live_view_handler#proxy_status');

    # register API routes
    my $job_r = $api_ro->any('/jobs/<testid:num>');
    $job_r->post('/upload_progress')->name('developer_post_upload_progress')
      ->to('live_view_handler#post_upload_progress');

    # register route for live streaming of image
    $test_r->get('/streaming')->name('streaming')->to('running#streaming');

    OpenQA::Setup::setup_plain_exception_handler($self);
}

sub run ($class = undef) {
    redirect_warnings_to_log;
    (__PACKAGE__ // $class)->new->start;
}

sub schema ($self) { OpenQA::Schema->singleton }

1;
