# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI;
use Mojo::Base 'Mojolicious', -signatures;

use OpenQA::Assets;
use OpenQA::Auth;
use OpenQA::Schema;
use OpenQA::Scheduler::DynamicLimit;
use OpenQA::WebAPI::Plugin::Helpers;
use OpenQA::Log qw(setup_log log_debug log_error);
use OpenQA::Utils qw(detect_current_version service_port);
use OpenQA::Setup;
use OpenQA::WebAPI::Description qw(get_pod_from_controllers set_api_desc);
use Mojo::File 'path';
use Mojo::IOLoop;
use Mojo::Util 'trim';
use Feature::Compat::Try;
use HTTP::Status qw(:constants);
use Time::Seconds;

has secrets => sub ($self) { $self->schema->read_application_secrets };
has dynamic_limit => sub { OpenQA::Scheduler::DynamicLimit->new };
has ignored_groups => sub ($self) {
    my $ignored_job_groups = $self->config->{global}->{ignored_job_groups} // '';
    return {map { $_ => 1 } grep { length } map { trim($_) } split /,/, $ignored_job_groups};
};

# This method will run once at server start
sub startup ($self) {
    $self->moniker('openqa_webapi');

    # Some plugins are shared between openQA micro services
    push @{$self->plugins->namespaces}, 'OpenQA::Shared::Plugin';
    $self->plugin('SharedHelpers');

    # Provide help to users early to prevent failing later on misconfigurations
    # note: Loading plugins for the current configuration so the help of commands provided by plugins is
    #       available as well.
    if ($ENV{MOJO_HELP}) {
        try {
            OpenQA::Setup::read_config($self);
            OpenQA::Setup::load_plugins($self);
        }
        catch ($e) {
            print "The help might be incomplete because an error occurred when loading plugins:\n$e\n";
        }
        return;
    }

    # "templates/webapi" prefix
    $self->renderer->paths->[0] = path($self->renderer->paths->[0])->child('webapi')->to_string;

    OpenQA::Setup::read_config($self);
    setup_log($self);
    OpenQA::Setup::setup_app_defaults($self);
    OpenQA::Setup::setup_mojo_tmpdir();
    OpenQA::Setup::add_build_tx_time_header($self);

    # take care of DB deployment or migration before starting the main app
    OpenQA::Schema->singleton;

    # Some controllers are shared between openQA micro services
    my $r = $self->routes->namespaces(
        [qw(OpenQA::Shared::Controller OpenQA::WebAPI::Controller OpenQA::WebAPI OpenQA::WebAPI::Controller::API::V1)]);

    # register basic routes
    my $logged_in = $r->under('/')->to('session#ensure_user');
    my $auth_any_user = $r->under('/')->to('Auth#auth');
    my $auth = $r->under('/')->to('session#ensure_operator');

    # Routes used by plugins (UI and API)
    my $admin = $r->any('/admin');
    my $admin_auth = $admin->under('/')->to('session#ensure_admin')->name('ensure_admin');
    my $op_auth = $admin->under('/')->to('session#ensure_operator')->name('ensure_operator');
    my $api_public = $r->any('/api/v1')->name('api_public');
    my $api_auth_operator
      = $api_public->under('/')->to('Auth#auth_operator')->name('api_ensure_operator');
    my $api_auth_admin
      = $api_public->under('/')->to('Auth#auth_admin')->name('api_ensure_admin');
    my $api_auth_any_user
      = $api_public->under('/')->to('Auth#auth')->name('api_ensure_user');
    my $api_maybe_auth = $api_public->under('/')->to('Auth#auth_maybe');


    OpenQA::Setup::setup_template_search_path($self);
    OpenQA::Setup::load_plugins($self, $auth);
    OpenQA::Setup::set_secure_flag_on_cookies_of_https_connection($self);
    OpenQA::Setup::prepare_settings_ui_keys($self);
    OpenQA::Assets::setup($self);


    # set cookie timeout to 48 hours (will be updated on each request)
    my $app = $self->app;
    $app->sessions->default_expiration(2 * ONE_DAY);
    $app->sessions->encrypted(1) if $app->sessions->can('encrypted');

    # commands
    push @{$self->commands->namespaces}, 'OpenQA::WebAPI::Command';

    # add actions before dispatching page
    $self->hook(
        before_dispatch => sub ($c) {
            OpenQA::Setup::set_secure_flag_on_cookies($c);
            my $job_groups_and_parents = [];
            unless ($c->req->url->path =~ m{^/(?:api/|asset/|tests/.*ajax)}) {
                # only retrieve job groups if we deliver HTML
                $job_groups_and_parents
                  = OpenQA::Schema->singleton->resultset('JobGroupParents')->job_groups_and_parents;
            }
            $c->stash('job_groups_and_parents', $job_groups_and_parents);
        });

    # placeholder types
    $r->add_type(step => qr/[1-9]\d*/);
    $r->add_type(barrier => qr/[0-9a-zA-Z_]+/);
    $r->add_type(str => qr/[A-Za-z]+/);

    # register routes
    $r->post('/session')->to('session#create');
    $r->delete('/session')->to('session#destroy');
    $r->get('/login')->name('login')->to('session#create');
    $r->post('/login')->to('session#create');
    $r->get('/register')->to('session#register_form');
    $r->post('/register')->name('register')->to('session#register');
    $r->get('/password_change')->to('session#password_change_form');
    $r->post('/password_change')->name('password_change')->to('session#password_change');
    $r->post('/delete_account')->name('delete_account')->to('session#delete_account');
    $r->delete('/logout')->name('logout')->to('session#destroy');
    $r->get('/logout')->to('session#destroy');
    $r->get('/response')->to('session#response');
    $r->post('/response')->to('session#response');
    $auth->get('/session/test')->to('session#test');

    my $apik_auth = $auth->any('/api_keys');
    $apik_auth->get('/')->name('api_keys')->to('api_key#index');
    $apik_auth->post('/')->to('api_key#create');
    $apik_auth->delete('/:apikeyid')->name('api_key')->to('api_key#destroy');

    $r->get('/appearance')->to('appearance#index')->name('appearance');
    $r->post('/appearance')->to('appearance#save');

    $r->get('/search')->name('search')->to(template => 'search/search');

    $r->get('/tests')->name('tests')->to('test#list');
    $r->get('/tests/create')->name('tests_create')->to('test#create');
    $r->get('/tests/create/custom_test')->name('tests_create_custom_test')->to('test#create_custom_test');
    $op_auth->post('/tests/clone')->name('tests_clone')->to('test#clone');
    $r->get('/tests/overview' => [format => ['json', 'html']])->name('tests_overview')
      ->to('test#overview', format => undef);
    $r->get('/tests/overview/badge' => [format => ['svg']])->name('tests_overview_badge')
      ->to('test#overview_badge', format => 'svg');
    $r->get('/tests/latest')->name('latest')->to('test#latest');
    $r->get('/tests/latest/badge')->name('latest_test_result_badge')->to('test#latest_badge');

    $r->get('/tests/list_ajax')->name('tests_ajax')->to('test#list_ajax');
    $r->get('/tests/list_running_ajax')->name('tests_ajax')->to('test#list_running_ajax');
    $r->get('/tests/list_scheduled_ajax')->name('tests_ajax')->to('test#list_scheduled_ajax');

    # only provide a URL helper - this is overtaken by apache
    my $config = $app->config;
    my $require_auth_for_assets = $config->{auth}->{require_for_assets};
    my $assets_r = $require_auth_for_assets ? $auth_any_user : $r;
    $assets_r->get('/assets/*assetpath')->name('download_asset')->to('file#download_asset');
    $assets_r->get('/archives/*archivepath')->name('download_archive')->to('file#download_archive');

    my $test_path = '/tests/<testid:num>';
    my $test_r = $r->any($test_path);
    $test_r = $test_r->under('/')->to('test#referer_check');
    my $test_auth = $auth->any($test_path => {format => 0});
    $test_r->get('/')->name('test')->to('test#show');
    $test_r->get('/ajax')->name('job_next_previous_ajax')->to('test#job_next_previous_ajax');
    $test_r->get('/modules/#moduleid/fails')->name('test_module_fails')->to('test#module_fails');
    $test_r->get('/details_ajax')->name('test_details')->to('test#details');
    $test_r->get('/external_ajax')->name('test_external')->to('test#external');
    $test_r->get('/live_ajax')->name('test_live')->to('test#live');
    $test_r->get('/downloads_ajax')->name('test_downloads')->to('test#downloads');
    $test_r->get('/settings_ajax')->name('test_settings')->to('test#settings');
    $test_r->get('/comments_ajax')->name('test_comments')->to('test#comments');
    $test_r->get('/dependencies_ajax')->name('test_dependencies')->to('test#dependencies');
    $test_r->get('/investigation_ajax')->name('test_investigation')->to('test#investigate');
    $test_r->get('/infopanel_ajax')->name('test_infopanel')->to('test#infopanel');
    $test_r->get('/status')->name('status')->to('running#status');
    $test_r->get('/livelog')->name('livelog')->to('running#livelog');
    $test_r->get('/liveterminal')->name('liveterminal')->to('running#liveterminal');
    $test_r->get('/edit')->name('edit_test')->to('running#edit');
    $test_r->get('/badge')->name('test_result_badge')->to('test#badge');

    $test_r->get('/images/#filename')->name('test_img')->to('file#test_file');
    $test_r->get('/images/thumb/#filename')->name('test_thumbnail')->to('file#test_thumbnail');
    $test_r->get('/file/#filename')->name('test_file')->to('file#test_file');
    $test_r->get('/settings/:dir/*link_path')->name('filesrc')->to('test#show_filesrc');
    $test_r->get('/video' => sub ($c) { $c->render_testfile('test/video') })->name('video');
    $test_r->under('/')->to('session#ensure_user')->get('/archive')->name('test_archive')->to('file#archive');
    $test_r->get('/logfile' => sub ($c) { $c->render_testfile('test/logfile') })->name('logfile');
    # adding assetid => qr/\d+/ doesn't work here. wtf?
    $test_r->get('/asset/<assetid:num>')->name('test_asset_id')->to('file#test_asset');
    $test_r->get('/asset/#assettype/#assetname')->name('test_asset_name')->to('file#test_asset');
    $test_r->get('/asset/#assettype/#assetname/*subpath')->name('test_asset_name_path')->to('file#test_asset');

    my $developer_auth = $test_r->under('/developer')->to('session#ensure_admin');
    $developer_auth->get('/ws-console')->name('developer_ws_console')->to('developer#ws_console');

    my $step_r = $test_r->any('/modules/#moduleid/steps/<stepid:step>')->to(controller => 'step');
    my $step_auth = $test_auth->any('/modules/#moduleid/steps/<stepid:step>');
    $step_r->get('/view')->to(action => 'view');
    $step_r->get('/edit')->name('edit_step')->to(action => 'edit');
    $step_r->get('/src', [format => ['txt']])->name('src_step')->to(action => 'src', format => undef);
    $step_auth->post('/')->name('save_needle_ajax')->to('step#save_needle_ajax');
    $step_r->get('/')->name('step')->to(action => 'view');

    $r->get('/needles/<needle_id:num>/image')->name('needle_image_by_id')->to('file#needle_image_by_id');
    $r->get('/needles/<needle_id:num>/json')->name('needle_json_by_id')->to('file#needle_json_by_id');
    $r->get('/needles/:distri/#name')->name('needle_file')->to('file#needle');
    # this route is used in the helper
    $r->get('/image/:md5_dirname/.thumbs/#md5_basename')->name('thumb_image')->to('file#thumb_image');
    # but this route is actually matched (in case apache is not catching this earlier)
    # due to the split md5_dirname having a /
    $r->get('/image/:md5_1/:md5_2/.thumbs/#md5_basename')->to('file#thumb_image');
    $r->get('/group_overview/<groupid:num>' => [format => ['json', 'html', 'rss']])->name('group_overview')
      ->to('main#job_group_overview', format => undef);
    $r->get('/group_overview/<groupid:num>/comments_ajax' => [format => ['html']])->name('job_group_comments_ajax')
      ->to('main#job_group_comments_ajax', format => undef);
    $r->get('/parent_group_overview/<groupid:num>' => [format => ['json', 'html', 'rss']])
      ->name('parent_group_overview')->to('main#parent_group_overview', format => undef);
    $r->get('/parent_group_overview/<groupid:num>/comments_ajax' => [format => ['html']])
      ->name('parent_group_comments_ajax')->to('main#parent_group_comments_ajax', format => undef);

    # Favicon
    $r->get('/favicon.ico' => sub ($c) { $c->render_static('favicon.ico') });
    $r->get('/index' => sub ($c) { $c->render('main/index') });
    $r->get('/dashboard_build_results' => [format => ['json', 'html']])->name('dashboard_build_results')
      ->to('main#dashboard_build_results', format => undef);
    $r->get(
        '/api_help' => sub ($c) {
            my $default_spec_url = '/openapi-generated.yaml';
            my $spec_url = $c->param('spec_url') // $default_spec_url;
            $spec_url = $default_spec_url unless $spec_url =~ m{^/[A-Za-z0-9.-]+$};
            $c->render('admin/api_help', spec_url => $spec_url);
        })->name('api_help');
    $r->get('/mcp_help' => sub ($c) { $c->render('admin/mcp_help') })->name('mcp_help');

    # Default route
    $r->get('/' => sub ($c) { $c->render('main/index') })->name('index');
    $r->get('/changelog')->name('changelog')->to('main#changelog');
    $r->get('/health')->name('health')->to('main#health');

    # shorter version of route to individual job results
    $r->get('/t<testid:num>' => sub ($c) { $c->redirect_to('test') });

    # Redirection for old links to openQAv1
    $r->get('/results' => sub ($c) { $c->redirect_to('tests') });

    #
    ## Admin area starts here
    ###
    my %api_description;
    my $admin_r = $admin_auth->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::Admin');
    my $op_r = $op_auth->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::Admin');
    my $pub_admin_r = $admin->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::Admin');

    # operators accessible tables
    $pub_admin_r->get('/activity_view')->name('activity_view')->to('activity_view#user');
    $pub_admin_r->get('/activity_view/ajax')->name('activity_view_ajax')->to('audit_log#ajax_current_user');
    $pub_admin_r->get('/products')->name('admin_products')->to('product#index');
    $pub_admin_r->get('/machines')->name('admin_machines')->to('machine#index');
    $pub_admin_r->get('/test_suites')->name('admin_test_suites')->to('test_suite#index');

    $pub_admin_r->get('/job_templates/<groupid:num>')->name('admin_job_templates')->to('job_template#index');

    $pub_admin_r->get('/groups')->name('admin_groups')->to('job_group#index');
    $pub_admin_r->get('/job_group/<groupid:num>')->name('admin_job_group_row')->to('job_group#job_group_row');
    $pub_admin_r->get('/parent_group/<groupid:num>')->name('admin_parent_group_row')->to('job_group#parent_group_row');
    $pub_admin_r->get('/edit_parent_group/<groupid:num>')->name('admin_edit_parent_group')
      ->to('job_group#edit_parent_group');

    $pub_admin_r->get('/assets')->name('admin_assets')->to('asset#index');
    $pub_admin_r->get('/assets/status')->name('admin_asset_status_json')->to('asset#status_json');
    $pub_admin_r->get('/workers' => [format => ['json', 'html']])->name('admin_workers')
      ->to('workers#index', format => undef);
    $pub_admin_r->get('/workers/<worker_id:num>')->name('admin_worker_show')->to('workers#show');
    $pub_admin_r->get('/workers/<worker_id:num>/ajax')->name('admin_worker_previous_jobs_ajax')
      ->to('workers#previous_jobs_ajax');
    $pub_admin_r->get('/worker_hosts/<#worker_host>')->name('admin_worker_host_show')->to('workers#show_host');
    $pub_admin_r->get('/worker_hosts/<#worker_host>/ajax')->name('admin_worker_host_previous_jobs_ajax')
      ->to('workers#host_previous_jobs_ajax');

    $pub_admin_r->get('/productlog')->name('admin_product_log')->to('audit_log#productlog');
    $pub_admin_r->get('/productlog/ajax')->name('admin_product_log_ajax')->to('audit_log#productlog_ajax');

    # admins accessible tables
    $admin_r->get('/users')->name('admin_users')->to('user#index');
    $admin_r->post('/users/:userid')->name('admin_user')->to('user#update');
    $admin_r->post('/users/:userid/delete')->name('admin_delete_user')->to('user#delete');
    $admin_r->get('/needles')->name('admin_needles')->to('needle#index');
    $admin_r->get('/needles/:module_id/:needle_id')->name('admin_needle_module')->to('needle#module');
    $admin_r->get('/needles/ajax')->name('admin_needle_ajax')->to('needle#ajax');
    $admin_r->delete('/needles/delete')->name('admin_needle_delete')->to('needle#delete');
    $admin_r->get('/auditlog')->name('audit_log')->to('audit_log#index');
    $admin_r->get('/auditlog/ajax')->name('audit_ajax')->to('audit_log#ajax');

    # Workers list as default option
    $op_r->get('/')->name('admin')->to('workers#index');

    $pub_admin_r->get('/influxdb/jobs')->to('influxdb#jobs');
    $pub_admin_r->get('/influxdb/minion')->to('influxdb#minion');

    ###
    ## Admin area ends here
    #

    #
    ## JSON API starts here
    ###
    # Array to store new API routes' references, so they can all be checked to get API description from POD
    my @api_routes = ();
    my $api_ru = $api_auth_any_user->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::API::V1');
    my $api_ro = $api_auth_operator->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::API::V1');
    my $api_ra = $api_auth_admin->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::API::V1');
    my $api_public_r = $api_public->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::API::V1');
    my $api_maybe_auth_r = $api_maybe_auth->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::API::V1');


    $api_public_r->get('/routes')->name('api_v1_list_routes')->to('routes#list');
    push @api_routes, $api_ru, $api_ro, $api_ra, $api_public_r, $api_maybe_auth_r;
    # this is fallback redirect if one does not use apache
    $api_public_r->websocket(
        '/ws/<workerid:num>' => sub ($c) {
            my $workerid = $c->param('workerid');
            my $port = service_port('websocket');
            $c->redirect_to("http://localhost:$port/ws/$workerid");
        });
    my $api_job_auth = $api_public->under('/')->to(controller => 'API::V1', action => 'auth_jobtoken');
    my $api_r_job = $api_job_auth->any('/')->to(namespace => 'OpenQA::WebAPI::Controller::API::V1');
    push @api_routes, $api_job_auth, $api_r_job;
    $api_r_job->get('/whoami')->name('apiv1_jobauth_whoami')->to('job#whoami');    # primarily for tests
    $api_ru->get('/auth' => sub ($c) { $c->render(text => 'ok') })->name('apiv1_jobauth_whoami');

    # api/v1/job_groups
    $api_public_r->get('/job_groups')->name('apiv1_list_job_groups')->to('job_group#list');
    $api_public_r->get('/job_groups/<group_id:num>')->name('apiv1_get_job_group')->to('job_group#list');
    $api_public_r->get('/job_groups/<group_id:num>/jobs')->name('apiv1_get_job_group_jobs')->to('job_group#list_jobs');
    $api_public_r->get('/job_groups/<group_id:num>/build_results')->name('apiv1_get_job_group_jobs')
      ->to('job_group#build_results');
    $api_ra->post('/job_groups')->name('apiv1_post_job_group')->to('job_group#create');
    $api_ra->put('/job_groups/<group_id:num>')->name('apiv1_put_job_group')->to('job_group#update');
    $api_ra->delete('/job_groups/<group_id:num>')->name('apiv1_delete_job_group')->to('job_group#delete');

    # api/v1/parent_groups
    $api_public_r->get('/parent_groups')->name('apiv1_list_parent_groups')->to('job_group#list');
    $api_public_r->get('/parent_groups/<group_id:num>')->name('apiv1_get_parent_group')->to('job_group#list');
    $api_ra->post('/parent_groups')->name('apiv1_post_parent_group')->to('job_group#create');
    $api_ra->put('/parent_groups/<group_id:num>')->name('apiv1_put_parent_group')->to('job_group#update');
    $api_ra->delete('/parent_groups/<group_id:num>')->name('apiv1_delete_parent_group')->to('job_group#delete');

    # api/v1/jobs
    $api_maybe_auth_r->get('/jobs')->name('apiv1_jobs')->to('job#list');
    $api_maybe_auth_r->get('/jobs/overview')->name('apiv1_jobs_overview')->to('job#overview');
    $api_ro->post('/jobs')->name('apiv1_create_job')->to('job#create');
    $api_ro->post('/jobs/cancel')->name('apiv1_cancel_jobs')->to('job#cancel');
    $api_ro->post('/jobs/restart')->name('apiv1_restart_jobs')->to('job#restart');
    $api_ro->post('/custom_tests')->name('apiv1_create_custom_test')->to('custom_test#create');

    # api/v1/job_settings/jobs
    $api_public_r->get('/job_settings/jobs')->name('apiv1_get_jobs_for_job_settings')->to('job_settings#jobs');

    my $job_r = $api_ro->any('/jobs/<jobid:num>');
    push @api_routes, $job_r;
    # $api_maybe_auth_r->any('/jobs/<jobid:num>')->name('apiv1_job')->to('job#show');
    $api_maybe_auth_r->get('/jobs/<jobid:num>/history')->name('apiv1_job_history')->to('job#history');
    $api_public_r->get('/experimental/jobs/<jobid:num>/status')->name('apiv1_get_status')->to('job#get_status');
    # $api_maybe_auth_r->any('/jobs/<jobid:num>/details')->name('apiv1_job')->to('job#show', details => 1);

    $job_r->put('/')->name('apiv1_put_job')->to('job#update');
    $job_r->delete('/')->name('apiv1_delete_job')->to('job#destroy');
    # $job_r->post('/prio')->name('apiv1_job_prio')->to('job#prio');
    $job_r->post('/set_done')->name('apiv1_set_done')->to('job#done');
    $job_r->post('/status')->name('apiv1_update_status')->to('job#update_status');
    $job_r->post('/artefact')->name('apiv1_create_artefact')->to('job#create_artefact');
    $job_r->post('/upload_state')->to('job#upload_state');

    $job_r->post('/restart')->name('apiv1_restart')->to('job#restart');
    $job_r->post('/cancel')->name('apiv1_cancel')->to('job#cancel');
    $job_r->post('/duplicate')->name('apiv1_duplicate')->to('job#duplicate');

    # api/v1/bugs
    $api_public_r->get('/bugs')->name('apiv1_bugs')->to('bug#list');
    $api_ro->post('/bugs')->name('apiv1_create_bug')->to('bug#create');
    my $bug_public_r = $api_public_r->any('/bugs/<id:num>');
    push @api_routes, $bug_public_r;
    $bug_public_r->get('/')->name('apiv1_show_bug')->to('bug#show');
    my $bug_ro = $api_ro->any('/bugs/<id:num>');
    push @api_routes, $bug_ro;
    $bug_ro->put('/')->name('apiv1_put_bug')->to('bug#update');
    $bug_ro->delete('/')->name('apiv1_delete_bug')->to('bug#destroy');

    # api/v1/workers
    # $api_maybe_auth_r->get('/workers')->name('apiv1_workers')->to('worker#list');
    $api_ru->get('/worker_hosts')->name('apiv1_worker_hosts')->to('worker#list_hosts');
    $api_description{apiv1_worker}
      = 'Each entry contains the "hostname", the boolean flag "connected" which can be 0 or 1 depending on the connection to the websockets server and the field "status" which can be "dead", "idle", "running". A worker can be considered "up" when "connected=1" and "status!=dead"';
    $api_ro->post('/workers')->name('apiv1_create_worker')->to('worker#create');
    $api_public_r->any('/workers/<workerid:num>')->get('/')->name('apiv1_worker')->to('worker#show');
    $api_ro->delete('/workers/<worker_id:num>')->name('apiv1_worker_delete')->to('worker#delete');
    $api_ro->post('/workers/<workerid>/reservation')->name('apiv1_worker_reserve')->to('worker#reserve');
    $api_ro->delete('/workers/<workerid>/reservation')->name('apiv1_worker_release')->to('worker#release');
    $api_ro->post('/worker_hosts/<#host>/reservation')->name('apiv1_worker_host_reserve')->to('worker#reserve_host');
    $api_ro->delete('/worker_hosts/<#host>/reservation')->name('apiv1_worker_host_release')->to('worker#release_host');
    $api_description{apiv1_worker_host_reserve} = 'Reserves all worker instances on a host.';
    $api_description{apiv1_worker_host_release} = 'Releases reservations across all worker instances on a host.';

    # api/v1/mutex
    $api_r_job->post('/mutex')->name('apiv1_mutex_create')->to('locks#mutex_create');
    $api_r_job->post('/mutex/:name')->name('apiv1_mutex_action')->to('locks#mutex_action');
    # api/v1/barriers/
    $api_r_job->post('/barrier')->name('apiv1_barrier_create')->to('locks#barrier_create');
    $api_r_job->post('/barrier/<name:barrier>')->name('apiv1_barrier_wait')->to('locks#barrier_wait');
    $api_r_job->delete('/barrier/<name:barrier>')->name('apiv1_barrier_destroy')->to('locks#barrier_destroy');

    # api/v1/mm
    my $mm_api = $api_r_job->any('/mm');
    push @api_routes, $mm_api;
    $mm_api->get('/children/:state' => [state => [qw(running scheduled done)]])->name('apiv1_mm_running_children')
      ->to('mm#get_children_status');
    $mm_api->get('/children')->name('apiv1_mm_children')->to('mm#get_children');
    $mm_api->get('/parents')->name('apiv1_mm_parents')->to('mm#get_parents');

    # api/v1/isos
    $api_ro->get('/isos/<scheduled_product_id:num>')->name('apiv1_show_scheduled_product')
      ->to('iso#show_scheduled_product');
    $api_ro->post('/isos')->name('apiv1_create_iso')->to('iso#create');
    $api_ra->delete('/isos/#name')->name('apiv1_destroy_iso')->to('iso#destroy');
    $api_ro->post('/isos/#name/cancel')->name('apiv1_cancel_iso')->to('iso#cancel');
    $api_ro->get('/isos/job_stats')->name('apiv1_scheduled_product_job_stats')->to('iso#job_statistics');
    $api_ro->put('/experimental/isos/note')->name('apiv1_scheduled_product_note')->to('iso#update_note');

    # api/v1/webhooks
    $api_ro->post('/webhooks/product')->name('apiv1_evaluate_webhook_product')->to('webhook#product');

    # api/v1/assets

    my $api_assets_readonly = $require_auth_for_assets ? $api_ru : $api_public_r;
    $api_ro->post('/assets')->name('apiv1_post_asset')->to('asset#register');
    $api_assets_readonly->get('/assets')->name('apiv1_get_asset')->to('asset#list');
    $api_ra->post('/assets/cleanup')->name('apiv1_trigger_asset_cleanup')->to('asset#trigger_cleanup');
    $api_assets_readonly->get('/assets/<id:num>')->name('apiv1_get_asset_id')->to('asset#get');
    $api_assets_readonly->get('/assets/#type/#name')->name('apiv1_get_asset_name')->to('asset#get');
    $api_ra->delete('/assets/<id:num>')->name('apiv1_delete_asset')->to('asset#delete');
    $api_ra->delete('/assets/#type/#name')->name('apiv1_delete_asset_name')->to('asset#delete');

    # api/v1/test_suites
    $api_public_r->get('test_suites')->name('apiv1_test_suites')->to('table#list', table => 'TestSuites');
    $api_ra->post('test_suites')->to('table#create', table => 'TestSuites');
    $api_public_r->get('test_suites/:id')->name('apiv1_test_suite')->to('table#list', table => 'TestSuites');
    $api_ra->put('test_suites/:id')->name('apiv1_put_test_suite')->to('table#update', table => 'TestSuites');
    # in case PUT is not supported
    $api_ra->post('test_suites/:id')->name('apiv1_post_test_suite')->to('table#update', table => 'TestSuites');
    $api_ra->delete('test_suites/:id')->name('apiv1_delete_test_suite')->to('table#destroy', table => 'TestSuites');

    # api/v1/machines
    $api_public_r->get('machines')->name('apiv1_machines')->to('table#list', table => 'Machines');
    $api_ra->post('machines')->to('table#create', table => 'Machines');
    $api_public_r->get('machines/:id')->name('apiv1_machine')->to('table#list', table => 'Machines');
    $api_ra->put('machines/:id')->name('apiv1_put_machine')->to('table#update', table => 'Machines');
    # in case PUT is not supported
    $api_ra->post('machines/:id')->name('apiv1_post_machine')->to('table#update', table => 'Machines');
    $api_ra->delete('machines/:id')->name('apiv1_delete_machine')->to('table#destroy', table => 'Machines');

    # api/v1/products
    $api_public_r->get('products')->name('apiv1_products')->to('table#list', table => 'Products');
    $api_ra->post('products')->to('table#create', table => 'Products');
    $api_public_r->get('products/:id')->name('apiv1_product')->to('table#list', table => 'Products');
    $api_ra->put('products/:id')->name('apiv1_put_product')->to('table#update', table => 'Products');
    # in case PUT is not supported
    $api_ra->post('products/:id')->name('apiv1_post_product')->to('table#update', table => 'Products');
    $api_ra->delete('products/:id')->name('apiv1_delete_product')->to('table#destroy', table => 'Products');

    # api/v1/job_templates
    $api_public_r->get('job_templates')->name('apiv1_job_templates')->to('job_template#list');
    $api_ra->post('job_templates')->to('job_template#create');
    $api_public_r->get('job_templates/<:job_template_id:num>')->name('apiv1_job_template')->to('job_template#list');
    $api_ra->delete('job_templates/<:job_template_id:num>')->to('job_template#destroy');

    # api/v1/job_templates_scheduling
    $api_public_r->get('job_templates_scheduling/<id:num>')->name('apiv1_job_templates_schedules')
      ->to('job_template#schedules', id => undef);
    $api_public_r->get('job_templates_scheduling/<name:str>')->to('job_template#schedules', name => undef);
    $api_ra->post('job_templates_scheduling/<id:num>')->to('job_template#update', id => undef);
    # Deprecated experimental aliases for the above routes
    $api_public_r->get('experimental/job_templates_scheduling/<id:num>')->name('apiv1_job_templates_schedules')
      ->to('job_template#schedules', id => undef);
    $api_public_r->get('experimental/job_templates_scheduling/<name:str>')->to('job_template#schedules', name => undef);
    $api_ra->post('experimental/job_templates_scheduling/<id:num>')->to('job_template#update', id => undef);

    # api/v1/comments
    $api_public_r->get('/jobs/<job_id:num>/comments')->name('apiv1_list_comments')->to('comment#list');
    $api_public_r->get('/jobs/<job_id:num>/comments/<comment_id:num>')->name('apiv1_get_comment')->to('comment#text');
    $api_ru->post('/jobs/<job_id:num>/comments')->name('apiv1_post_comment')->to('comment#create');
    $api_ru->put('/jobs/<job_id:num>/comments/<comment_id:num>')->name('apiv1_put_comment')->to('comment#update');
    $api_ru->delete('/jobs/<job_id:num>/comments/<comment_id:num>')->name('apiv1_delete_comment')->to('comment#delete');
    $api_public_r->get('/groups/<group_id:num>/comments')->name('apiv1_list_group_comment')->to('comment#list');
    $api_public_r->get('/groups/<group_id:num>/comments/<comment_id:num>')->name('apiv1_get_group_comment')
      ->to('comment#text');
    $api_ru->post('/groups/<group_id:num>/comments')->name('apiv1_post_group_comment')->to('comment#create');
    $api_ru->put('/groups/<group_id:num>/comments/<comment_id:num>')->name('apiv1_put_group_comment')
      ->to('comment#update');
    $api_ru->delete('/groups/<group_id:num>/comments/<comment_id:num>')->name('apiv1_delete_group_comment')
      ->to('comment#delete');
    $api_public_r->get('/parent_groups/<parent_group_id:num>/comments')->name('apiv1_list_parent_group_comment')
      ->to('comment#list');
    $api_public_r->get('/parent_groups/<parent_group_id:num>/comments/<comment_id:num>')
      ->name('apiv1_get_parent_group_comment')->to('comment#text');
    $api_ru->post('/parent_groups/<parent_group_id:num>/comments')->name('apiv1_post_parent_group_comment')
      ->to('comment#create');
    $api_ru->put('/parent_groups/<parent_group_id:num>/comments/<comment_id:num>')
      ->name('apiv1_put_parent_group_comment')->to('comment#update');
    $api_ru->delete('/parent_groups/<parent_group_id:num>/comments/<comment_id:num>')
      ->name('apiv1_delete_parent_group_comment')->to('comment#delete');
    $api_ru->post('/comments')->name('apiv1_post_comments')->to('comment#create_many');
    $api_ra->delete('/comments')->name('apiv1_delete_comments')->to('comment#delete_many');

    #    $api_ra->get('/users')->name('apiv1_list_users')->to('user#list');
    $api_ra->delete('/user/<id:num>')->name('apiv1_delete_user')->to('user#delete');

    $api_ru->get('/users/me/api_keys')->name('apiv1_list_user_api_keys')->to('user#list_api_keys');
    $api_ru->post('/users/me/api_keys')->name('apiv1_create_user_api_key')->to('user#create_api_key');
    $api_ru->delete('/users/me/api_keys/<key>')->name('apiv1_delete_user_api_key')->to('user#delete_api_key');
    $api_ru->delete('/users/me')->name('apiv1_delete_current_user')->to('user#delete_self');

    # api/v1/search
    $api_public_r->get('/experimental/search')->name('apiv1_search_query')->to('search#query');

    # json-rpc methods not migrated to this api: echo, list_commands
    ###
    ## JSON API ends here
    #

    # api/v1/feature
    $api_ru->post('/feature')->name('apiv1_post_informed_about')->to('feature#informed');

    # Parse API controller modules for POD
    get_pod_from_controllers($self, @api_routes);
    # Set API descriptions
    $api_description{apiv1} = 'Root API V1 path';
    foreach my $api_rt (@api_routes) {
        set_api_desc(\%api_description, $api_rt);
    }

    OpenQA::Setup::setup_validator_checks($self);
    my %security = (
        apiKey => sub ($c, $definition, $scopes, $cb) {
            return OpenQA::Auth->new->openapi_auth($c, $definition, $scopes, $cb);
        },
        BearerAuth => sub ($c, $definition, $scopes, $cb) {
            return OpenQA::Auth->new->openapi_auth($c, $definition, $scopes, $cb);
        },
        BasicAuth => sub ($c, $definition, $scopes, $cb) {
            return OpenQA::Auth->new->openapi_auth($c, $definition, $scopes, $cb);
        },
        CsrfAuth => sub ($c, $definition, $scopes, $cb) {
            return OpenQA::Auth->new->openapi_auth($c, $definition, $scopes, $cb);
        },
    );

    $self->plugin(
        OpenAPI => {
            url => $self->home->rel_file('public/openapi.yaml'),
            security => \%security,
        },
    );

    $self->plugin('OpenQA::WebAPI::Plugin::MemoryLimit');

    # treat certain exceptions as non-errors
    my $reactor = Mojo::IOLoop->singleton->reactor;
    $reactor->unsubscribe('error');    # avoid default handling of always logging an error
    $reactor->on(error => \&_handle_exception);

    $app->helper(
        'reply.exception' => sub ($c, $error) {
            return log_debug 'Connection lost (e.g. closed by client), abort processing request'
              if ($error // '') =~ m/Transaction already destroyed/;
            return $c->helpers->reply->http_exception($error);
        });

    {
        # Monkey patch so that the plugin's before_render does not die if tx
        # is already destroyed
        # https://github.com/jhthorsen/mojolicious-plugin-openapi/pull/268
        no warnings 'redefine';
        my $orig = \&Mojolicious::Plugin::OpenAPI::_self;    ## no critic (Variables::ProtectPrivateVars)
        *{Mojolicious::Plugin::OpenAPI::_self} = sub ($c, @args) {
            return undef unless $c->tx;
            $orig->($c, @args);
        };
    }
    # add method to be called before rendering
    $app->hook(
        before_render => sub ($c, $args) {
            return unless $c->tx;
            # return errors as JSON if accepted but HTML not
            my $status = $args->{status} // HTTP_OK;
            #warn __PACKAGE__.':'.__LINE__.": ============================= before_render $status\n";
            if ($status != HTTP_OK && !$c->accepts('html') && $c->accepts('json')) {
                # the JSON API might already provide JSON in some error cases which must be preserved
                (($args->{json} //= {})->{error_status}) = $status;
            }
            $c->stash('api_description', \%api_description);

            if ($status == 401 && $c->accepts('json') and my $openapi = $args->{openapi}) {
                $status = 403;
                my $errors = $openapi->{errors};
                my $failures = $c->stash('auth.failures') || [];
                #warn __PACKAGE__.':'.__LINE__.$".Data::Dumper->Dump([\$errors], ['errors']);
                #warn __PACKAGE__.':'.__LINE__.$".Data::Dumper->Dump([\$failures], ['failures']);
                my $error = (join ', ', map { $_->{message} =~ s/^\[[\w ]+\] //r } @$failures) || 'no authentication';

                # Override the status code and JSON payload that Mojolicious is about to render
                $args->{status} = $status;
                $args->{json} = {
                    error_status => $status,
                    error => $error,
                    errors => $errors,
                };
                delete $args->{openapi};    # Remove the default openapi key if the security plugin set it
            }

        });

    # allow configuring Cross-Origin Resource Sharing (CORS)
    if (my $access_control_allow_origin = $config->{global}->{access_control_allow_origin_header}) {
        my %allowed_origins = map { trim($_) => 1 } split /,/, $access_control_allow_origin;
        my $fallback_origin = delete $allowed_origins{'*'} ? '*' : undef;
        $app->hook(
            after_render => sub ($c, $output, $format) {
                return unless (ref $c) =~ m/^OpenQA::WebAPI::Controller::API::V1\b/;
                return unless my $req_origin = $c->req->url->base;
                return unless my $res_origin = exists $allowed_origins{$req_origin} ? $req_origin : $fallback_origin;
                my $headers = $c->res->headers;
                $headers->append(Vary => 'Origin');
                $headers->access_control_allow_origin($res_origin);
            });
    }
}

sub _handle_exception ($reactor, $err) {
    return log_debug 'Connection lost (e.g. closed by client), abort processing request'
      if $err =~ m/Transaction already destroyed/;
    return log_error $err;
}

sub schema ($self) { OpenQA::Schema->singleton }

sub run ($class = undef) { (__PACKAGE__ // $class)->new->start }

1;
