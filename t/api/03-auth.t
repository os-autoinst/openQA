#!/usr/bin/env perl
# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use Test::MockModule;
use Test::Mojo;
use Test::Warnings qw(:all :report_warnings);
use Mojo::URL;
use Mojo::Util qw(encode hmac_sha1_sum);
use OpenQA::Shared::Controller::Auth;
use OpenQA::Shared::ScopedUser;
use OpenQA::Test::TimeLimit '10';
use OpenQA::Test::Case;
use OpenQA::Test::Client 'client';
use OpenQA::UserAgent;

my $webapi_mock = Test::MockModule->new('OpenQA::WebAPI');
$webapi_mock->redefine(
    config => sub (@args) {
        my $config = $webapi_mock->original('config')->(@args);
        $config->{global}->{access_control_allow_origin_header} = '*';
        return $config;
    });

OpenQA::Test::Case->new->init_data((fixtures_glob => '01-jobs.pl 03-users.pl'));
my $t = Test::Mojo->new('OpenQA::WebAPI');
undef $webapi_mock;

# we don't want to *actually* delete any assets when we're testing
# whether we're allowed to or not, so let's mock that out
my $mock_asset_remove_callcount = 0;
my $mock_asset = Test::MockModule->new('OpenQA::Schema::Result::Assets');
$mock_asset->redefine(remove_from_disk => sub { $mock_asset_remove_callcount++; return 1; });

subtest 'authentication routes for plugins' => sub {
    ok my $public = $t->app->routes->find('api_public'), 'api_pubic route found';
    $public->put('/public_plugin' => sub { shift->render(text => 'API public plugin works!') });
    ok my $ensure_user = $t->app->routes->find('api_ensure_user'), 'api_ensure_user route found';
    $ensure_user->put('/user_plugin' => sub { shift->render(text => 'API user plugin works!') });
    ok my $ensure_admin = $t->app->routes->find('api_ensure_admin'), 'api_ensure_admin route found';
    $ensure_admin->put('/admin_plugin' => sub { shift->render(text => 'API admin plugin works!') });
    ok my $ensure_operator = $t->app->routes->find('api_ensure_operator'), 'api_ensure_operator route found';
    $ensure_operator->put('/operator_plugin' => sub { shift->render(text => 'API operator plugin works!') });
};

client($t, apikey => undef, apisecret => undef);

subtest 'key+secret from env variables' => sub {
    my $t_new = Test::Mojo->new($t->app);
    $t_new->delete_ok('/api/v1/assets/1')->status_is(403, 'clean user agent has no credentials');
    local $ENV{OPENQA_API_KEY} = 'LANCELOTKEY01';
    local $ENV{OPENQA_API_SECRET} = 'MANYPEOPLEKNOW';
    client($t_new, apikey => undef, apisecret => undef);
    $t_new->delete_ok('/api/v1/assets/1')->status_is(403)
      ->json_is('/error' => 'Administrator level required', 'key read from env (but missing administrator level)');
    $t_new->post_ok('/api/v1/isos')->status_is(403)
      ->json_is('/error' => 'Operator level required', 'key read from env (but missing operator level)');
};

subtest 'access limiting for non authenticated users' => sub {
    $t->get_ok('/api/v1/jobs')->status_is(200);
    is $t->tx->res->headers->access_control_allow_origin, '*', 'CORS header set for non authenticated routes';
    $t->get_ok('/api/v1/products')->status_is(200);
    $t->delete_ok('/api/v1/assets/1')->status_is(403, 'delete forbidden');
    is_deeply
      $t->tx->res->json,
      {
        error => 'no api key',
        error_status => 403,
      },
      'error returned as JSON';
    is $mock_asset_remove_callcount, 0, 'asset deletion function was not called';
    $t->put_ok('/api/v1/public_plugin')->status_is(200)->content_is('API public plugin works!');
    $t->put_ok('/api/v1/user_plugin')->status_is(403);
    $t->put_ok('/api/v1/admin_plugin')->status_is(403);
    $t->put_ok('/api/v1/operator_plugin')->status_is(403);
};

client($t);

subtest 'access limiting for authenticated users but not operators nor admins' => sub {
    $t->ua->apikey('LANCELOTKEY01');
    $t->ua->apisecret('MANYPEOPLEKNOW');
    $t->get_ok('/api/v1/jobs')->status_is(200, 'accessible (public)');
    $t->post_ok('/api/v1/assets')->status_is(403, 'restricted (operator and admin only)');
    $t->delete_ok('/api/v1/assets/1')->status_is(403, 'restricted (admin only)');
    is $mock_asset_remove_callcount, 0, 'asset deletion function was not called';
    $t->put_ok('/api/v1/public_plugin')->status_is(200)->content_is('API public plugin works!');
    $t->put_ok('/api/v1/user_plugin')->status_is(200)->content_is('API user plugin works!');
    $t->put_ok('/api/v1/admin_plugin')->status_is(403);
    $t->put_ok('/api/v1/operator_plugin')->status_is(403);
};

subtest 'access limiting for authenticated operators but not admins' => sub {
    $t->ua->apikey('PERCIVALKEY01');
    $t->ua->apisecret('PERCIVALSECRET01');
    $t->get_ok('/api/v1/jobs')->status_is(200, 'accessible (public)');
    $t->post_ok('/api/v1/jobs/99927/set_done')->status_is(200, 'accessible (operator and admin only)');
    $t->delete_ok('/api/v1/assets/1')->status_is(403, 'restricted (admin only)');
    is $mock_asset_remove_callcount, 0, 'asset deletion function was not called';
    $t->put_ok('/api/v1/public_plugin')->status_is(200)->content_is('API public plugin works!');
    $t->put_ok('/api/v1/user_plugin')->status_is(200)->content_is('API user plugin works!');
    $t->put_ok('/api/v1/admin_plugin')->status_is(403);
    $t->put_ok('/api/v1/operator_plugin')->status_is(200)->content_is('API operator plugin works!');
};

subtest 'access granted for admins' => sub {
    $t->ua->apikey('ARTHURKEY01');
    $t->ua->apisecret('EXCALIBUR');
    $t->get_ok('/api/v1/jobs')->status_is(200, 'accessible (public)');
    $t->post_ok('/api/v1/jobs/99927/set_done')->status_is(200, 'accessible (operator and admin only)');
    $t->delete_ok('/api/v1/assets/1')->status_is(200, 'accessible (admin only)');
    is $t->tx->res->headers->access_control_allow_origin, '*', 'CORS header set for authenticated routes';
    is $mock_asset_remove_callcount, 1, 'asset deletion function was called';
    # reset the call count
    $mock_asset_remove_callcount = 0;
    $t->put_ok('/api/v1/public_plugin')->status_is(200)->content_is('API public plugin works!');
    $t->put_ok('/api/v1/user_plugin')->status_is(200)->content_is('API user plugin works!');
    $t->put_ok('/api/v1/admin_plugin')->status_is(200)->content_is('API admin plugin works!');
    $t->put_ok('/api/v1/operator_plugin')->status_is(200)->content_is('API operator plugin works!');
};

subtest 'signed requests with format in query' => sub {
    $t->ua->apikey('ARTHURKEY01');
    $t->ua->apisecret('EXCALIBUR');
    $t->put_ok('/api/v1/operator_plugin?format=json')
      ->status_is(200, 'signature covers the query as sent by the client');

    $t->ua->once(
        start => sub ($ua, $tx) {
            my $url = $tx->req->url->clone;
            $url->query->remove('format')->append(_format => 'json');
            my $timestamp = $tx->req->headers->header('X-API-Microtime');
            $tx->req->headers->header(
                'X-API-Hash' => hmac_sha1_sum(OpenQA::UserAgent::_path_query($url) . $timestamp, $ua->apisecret));
        });
    $t->put_ok('/api/v1/operator_plugin?format=json')->status_is(403, 'signature over the rewritten query is rejected');
};

subtest 'wrong api key - expired' => sub {

    my $key = 'EXPIREDKEY01';
    my $secret = 'WHOCARESAFTERALL';
    my $token = "perci:$key:$secret";
    subtest 'X-API-Key' => sub {
        $t->ua->apikey($key);
        $t->ua->apisecret($secret);
        $t->get_ok('/api/v1/jobs')->status_is(200);
        $t->post_ok('/api/v1/products/1')->status_is(403);
        is $t->tx->res->json->{error}, 'api key expired', 'key expired error';
        $t->delete_ok('/api/v1/assets/1')->status_is(403);
        is $t->tx->res->json->{error}, 'api key expired', 'key expired error';
        is $mock_asset_remove_callcount, 0, 'asset deletion function was not called';
    };

    subtest 'Bearer token' => sub {
        my $t = Test::Mojo->new($t->app);
        my $bearer = {Authorization => "Bearer $token"};
        $t->post_ok('/api/v1/jobs/99927/prio' => $bearer => form => {prio => 99})->status_is(403)
          ->json_is('/error', 'api key expired');
    };

    subtest 'Basic auth' => sub {
        my $userinfo = sub ($t, $userinfo) {
            $t->ua->once(start => sub ($ua, $tx) { $tx->req->url->userinfo($userinfo) });
            return $t;
        };
        my $t = Test::Mojo->new($t->app);
        $t->$userinfo($token)->post_ok('/api/v1/jobs/99927/prio' => form => {prio => 99})->status_is(403)
          ->json_is('/error', 'api key expired');
    };
};

subtest 'wrong api key - not maching key + secret' => sub {
    $t->ua->apikey('EXPIREDKEY01');
    $t->ua->apisecret('INVALIDSECRET');
    $t->get_ok('/api/v1/jobs')->status_is(200);
    $t->post_ok('/api/v1/products/1')->status_is(403);
    $t->delete_ok('/api/v1/assets/1')->status_is(403);
    is $mock_asset_remove_callcount, 0, 'asset deletion function was not called';
};

subtest 'correct key but wrong secret' => sub {
    $t->ua->apikey('ARTHURKEY01');
    $t->ua->apisecret('INVALIDSECRET');
    $t->post_ok('/api/v1/products/1')->status_is(403);
    is $t->tx->res->json->{error}, 'unknown error (wrong secret?)', 'wrong secret error';
};

subtest 'no key, no secret' => sub {
    $t->ua->apikey('NOTEXISTINGKEY');
    $t->delete_ok('/api/v1/assets/1')->status_is(403);
    is $mock_asset_remove_callcount, 0, 'asset deletion function was not called';
};

subtest 'wrong api key - replay attack' => sub {
    $t->ua->apikey('ARTHURKEY01');
    $t->ua->apisecret('EXCALIBUR');
    $t->ua->unsubscribe('start');
    $t->ua->on(
        start => sub ($ua, $tx) {
            my $timestamp = 0;
            my $headers = $tx->req->headers;
            my $hash = hmac_sha1_sum(OpenQA::UserAgent::_path_query($tx->req->url) . $timestamp, $ua->apisecret);
            $headers->header('X-API-Microtime', $timestamp);
            $headers->header('X-API-Key', $ua->apikey);
            $headers->header('X-API-Hash', $hash);
        });
    $t->get_ok('/api/v1/jobs')->status_is(200);
    $t->post_ok('/api/v1/products/1')->status_is(403)->json_like(
        '/error' => qr/^timestamp mismatch - check whether clocks on the local host and the web UI host are in sync/,
        'timestamp mismatch error'
    );
    $t->delete_ok('/api/v1/assets/1')->status_is(403)->json_like(
        '/error' => qr/^timestamp mismatch - check whether clocks on the local host and the web UI host are in sync/,
        'timestamp mismatch error'
    );
    is $mock_asset_remove_callcount, 0, 'asset deletion function was not called';
};

subtest 'personal access token' => sub {
    my $userinfo = sub ($t, $userinfo) {
        $t->ua->once(start => sub ($ua, $tx) { $tx->req->url->userinfo($userinfo) });
        return $t;
    };
    my $t = Test::Mojo->new($t->app);
    $t->delete_ok('/api/v1/assets/1')->status_is(403)
      ->json_is({error => 'no api key'}, undef, 'access token is required');
    $t->$userinfo('artie:ARTHURKEY01:EXCALIBUR')->delete_ok('/api/v1/assets/1')->status_is(404, 'valid access token');
    $t->$userinfo('lance:LANCELOTKEY01:MANYPEOPLEKNOW')->post_ok('/api/v1/feature' => form => {version => 100})
      ->status_is(200, 'valid access token (OpenID user)');
    $t->$userinfo('invalid:invalid')->delete_ok('/api/v1/assets/1')->status_is(403)
      ->json_is({error => 'invalid personal access token'}, undef, 'invalid access token denied');
    $t->$userinfo('invalid:ARTHURKEY01:EXCALIBUR')->delete_ok('/api/v1/assets/1')->status_is(403)
      ->json_is({error => 'invalid personal access token'}, undef, 'invalid username denied');
    $t->$userinfo('artie:INVALID:EXCALIBUR')->delete_ok('/api/v1/assets/1')->status_is(403)
      ->json_is({error => 'invalid personal access token'}, undef, 'invalid key denied');
    $t->$userinfo('artie:ARTHURKEY01:INVALID')->delete_ok('/api/v1/assets/1')->status_is(403)
      ->json_is({error => 'invalid personal access token'}, undef, 'invalid secret denied');
    $t->$userinfo('lance:LANCELOTKEY01:INVALIDTOO')->post_ok('/api/v1/feature' => form => {version => 100})
      ->status_is(403)->json_is({error => 'invalid personal access token'}, undef, 'invalid secret (OpenID) denied');
    $t->$userinfo('artie:ARTHURKEY01:EXCALIBUR')->delete_ok('/api/v1/assets/1')
      ->status_is(404, 'valid access token (again)');

    subtest 'Bearer token' => sub {
        subtest 'Valid token' => sub {
            $t->post_ok('/api/v1/feature' => {Authorization => 'Bearer lance:LANCELOTKEY01:MANYPEOPLEKNOW'} => form =>
                  {version => 100})->status_is(200);
        };
        subtest 'Invalid username' => sub {
            $t->post_ok('/api/v1/feature' => {Authorization => 'Bearer invalid:LANCELOTKEY01:MANYPEOPLEKNOW'} => form =>
                  {version => 100})->status_is(403)->json_is({error => 'invalid personal access token'});
        };
        subtest 'Invalid key' => sub {
            $t->post_ok('/api/v1/feature' => {Authorization => 'Bearer lance:LANCELOTKEY02:MANYPEOPLEKNOW'} => form =>
                  {version => 100})->status_is(403)->json_is({error => 'invalid personal access token'});
        };
        subtest 'Invalid secret' => sub {
            $t->post_ok('/api/v1/feature' => {Authorization => 'Bearer lance:LANCELOTKEY01:MANYPEOPLEKNOWS'} => form =>
                  {version => 100})->status_is(403)->json_is({error => 'invalid personal access token'});
        };
        subtest 'Scoped bearer token restricts roles' => sub {
            my $arthur = $t->app->schema->resultset('Users')->find({username => 'arthur'});
            my $op_token_key = $arthur->api_keys->create(
                {
                    key => 'ARTHUROPTOKEN1',
                    secret => 'TOKENSECRET1',
                    is_admin => 0,
                    is_operator => 1,
                });
            $t->put_ok('/api/v1/operator_plugin' => {Authorization => 'Bearer artie:ARTHUROPTOKEN1:TOKENSECRET1'})
              ->status_is(200, 'operator-scoped bearer token can access operator route');
            $t->put_ok('/api/v1/admin_plugin' => {Authorization => 'Bearer artie:ARTHUROPTOKEN1:TOKENSECRET1'})
              ->status_is(403, 'operator-scoped bearer token cannot access admin route');
        };
    };
};

subtest 'personal access token (with reverse proxy)' => sub {
    my $forwarded = sub ($t, $userinfo, $for, $proto) {
        $t->ua->once(
            start => sub ($ua, $tx) {
                $tx->req->url->userinfo($userinfo);
                $tx->req->headers->header('X-Forwarded-For' => $for);
                $tx->req->headers->header('X-Forwarded-Proto' => $proto);
            });
        return $t;
    };
    local $ENV{MOJO_REVERSE_PROXY} = 1;
    my $t = Test::Mojo->new($t->app);
    $t->$forwarded('artie:ARTHURKEY01:EXCALIBUR', '192.168.2.1', 'http')->delete_ok('/api/v1/assets/1')->status_is(403)
      ->json_is({error => 'personal access token can only be used via HTTPS or from localhost'},
        undef, 'not https or localhost denied');
    $t->$forwarded('artie:ARTHURKEY01:EXCALIBUR', '192.168.2.1', 'https')->delete_ok('/api/v1/assets/1')
      ->status_is(404, 'https not found');
    $t->$forwarded('artie:ARTHURKEY01:EXCALIBUR', '127.0.0.1', 'http')->delete_ok('/api/v1/assets/1')
      ->status_is(404, 'localhost not found');
    $t->$forwarded('artie:ARTHURKEY01:EXCALIBUR', '::1', 'http')->delete_ok('/api/v1/assets/1')
      ->status_is(404, 'localhost ipv6 not found');
    $t->$forwarded('artie:ARTHURKEY01:EXCALIBUR', '127.0.0.1', 'https')->delete_ok('/api/v1/assets/1')
      ->status_is(404, 'https and localhost not found');
    $t->$forwarded('artie:INVALID:EXCALIBUR', '192.168.2.1', 'https')->delete_ok('/api/v1/assets/1')->status_is(403)
      ->json_is({error => 'invalid personal access token'}, undef, 'HTTPS but invalid key');
};

subtest 'auth forbidden via domain' => sub {
    my $rendered;
    my $req = Mojo::Message::Request->new;
    $req->url->parse('http://foobar-openqa.de/test/42');
    my $controller_mock = Test::MockModule->new('Mojolicious::Controller');
    $controller_mock->redefine(req => $req);
    $controller_mock->redefine(render => sub ($c, @args) { $rendered = [@args] });
    my $c = OpenQA::Shared::Controller::Auth->new(app => $t->app, req => $req);
    $c->config->{global}->{file_domain} = 'foobar-openqa.de';
    is $c->auth, 0, 'auth denied via domain';
    my %expected_json = (error => 'Forbidden via file domain');
    my @expected = (json => \%expected_json, status => 403);
    is_deeply $rendered, \@expected, 'expected error and status';
    $req->url->parse('http://openqa.de/test/42');
    is $c->auth, 0, 'auth denied via regular domain';
    $expected_json{error} = 'no api key';
    is_deeply $rendered, \@expected, 'normal auth error via regular domain';
};

subtest 'None authentication provider fallback and admin auto-login' => sub {
    my $t_none = Test::Mojo->new($t->app);
    $t_none->app->config->{auth}->{method} = 'None';
    require OpenQA::WebAPI::Auth::None;
    OpenQA::WebAPI::Auth::None::auth_setup($t_none->app);

    $t_none->get_ok('/')->status_is(200, 'fallback to unauthenticated_user for UI requests');
    $t_none->get_ok('/api/v1/jobs' => {'X-API-Microtime' => time})
      ->status_is(200, 'API request without key works if provider supports unauthenticated access');
    $t_none->json_is('/error' => undef, 'no error returned for valid unauthenticated API access');

    my $user = $t_none->app->schema->resultset('Users')->find({username => 'admin'});
    die 'admin user not found' unless $user;
    $user->update({is_admin => 0, is_operator => 0});
    $t_none->get_ok('/')->status_is(200, 'UI request triggers admin/operator flag update if missing');
    $user->discard_changes;
    ok $user->is_admin && $user->is_operator, 'admin user has admin and operator flags restored';

    $t_none->post_ok('/login')->status_is(302, 'explicit login redirects');
    $user->update({is_admin => 0, is_operator => 0});
    $t_none->get_ok($t_none->tx->res->headers->location)->status_is(200, 'redirected page accessible after login');
    $user->discard_changes;
    ok $user->is_admin && $user->is_operator, 'session-based admin request restores admin and operator flags';

    $t_none->app->routes->find('api_ensure_admin')->put('/admin_plugin_none' => sub { shift->render(text => 'ok') });
    $t_none->put_ok('/api/v1/admin_plugin_none' => {'X-API-Microtime' => time})
      ->status_is(200, 'Auth::auth fallback works via route')->content_is('ok');

    $t_none->app->routes->under('/check_fallback')->to('Auth#check')->get('/' => sub { shift->render(text => 'ok') });
    $t_none->get_ok('/check_fallback' => {'X-API-Microtime' => time})
      ->status_is(200, 'Auth::check fallback works via route')->content_is('ok');

    my $api_key = $t_none->app->schema->resultset('ApiKeys')->create({user_id => $user->id});
    $t_none->get_ok('/check_fallback' => {'X-API-Key' => $api_key->key, 'X-API-Microtime' => 1})
      ->status_is(403, 'an existing key with an invalid timestamp is rejected instead of falling back to admin');

    $user->anonymize;
    my $t_anon = Test::Mojo->new($t_none->app);
    $t_anon->put_ok('/api/v1/admin_plugin_none' => {'X-API-Microtime' => time})->status_is(200)
      ->content_is('ok', 'Auth::auth fallback recreates missing admin user');
    my $recreated = $t_none->app->schema->resultset('Users')->find({username => 'admin'});
    ok $recreated && $recreated->is_admin && $recreated->is_operator,
      'recreated unauthenticated admin user has admin and operator roles';
    $recreated->anonymize;
    $t_anon->get_ok('/check_fallback' => {'X-API-Microtime' => time})
      ->status_is(200, 'Auth::check fallback recreates missing admin user');
    my $recheck = $t_none->app->schema->resultset('Users')->find({username => 'admin'});
    ok $recheck && $recheck->is_admin && $recheck->is_operator,
      'check-recreated unauthenticated admin user has admin and operator roles';
};

subtest 'Auth::check validation including localhost fallback and API key verification' => sub {
    my $c = OpenQA::Shared::Controller::Auth->new(app => $t->app);
    my $tx = Mojo::Transaction::HTTP->new;
    $c->tx($tx);

    $t->app->config->{no_localhost_auth} = 1;
    my $tx_mock = Test::MockModule->new('Mojo::Transaction::HTTP');
    $tx_mock->redefine(remote_address => sub { '127.0.0.1' });
    ok $c->check, 'authentication skipped for localhost when no_localhost_auth is enabled';

    $tx_mock->redefine(remote_address => sub { '1.2.3.4' });
    $c->req->url->base(Mojo::URL->new('http://localhost'));
    $c->req->headers->host('localhost');
    $c->req->headers->header('X-API-Key' => 'ARTHURKEY01');
    my $microtime = time;
    $c->req->headers->header('X-API-Microtime' => $microtime);
    my $hash = 'WRONG';
    $c->req->headers->header('X-API-Hash' => $hash);
    ok !$c->check, 'API key authentication fails with INVALID HMAC';
    $hash = hmac_sha1_sum($c->req->url->to_string . $microtime, 'EXCALIBUR');
    $c->req->headers->header('X-API-Hash' => $hash);
    ok $c->check, 'API key authentication succeeds with valid HMAC and timestamp';

    my $check = sub ($hash) {
        my $c = OpenQA::Shared::Controller::Auth->new(app => $t->app);
        my $tx = Mojo::Transaction::HTTP->new;
        $c->tx($tx);
        $c->req->url->base(Mojo::URL->new('http://localhost'));
        $c->req->url->parse('/api/v1/jobs?comment=via%20restart');
        $c->req->headers->host('localhost');
        $c->req->headers->header('X-API-Key' => 'ARTHURKEY01');
        $c->req->headers->header('X-API-Microtime' => $microtime);
        $c->req->headers->header('X-API-Hash' => $hash);
        return $c->check;
    };
    ok !$check->(hmac_sha1_sum('/api/v1/jobs?comment=via%20restart' . $microtime, 'EXCALIBUR')),
      'API key authentication fails for a query signed with its raw percentage encoding';
    ok $check->(hmac_sha1_sum('/api/v1/jobs?comment=via+restart' . $microtime, 'EXCALIBUR')),
      'API key authentication succeeds for a query signed as the client re-serializes it';
};

subtest 'missing X-API-Microtime header' => sub {
    my $c = OpenQA::Shared::Controller::Auth->new(app => $t->app);
    my $tx = Mojo::Transaction::HTTP->new;
    $c->tx($tx);

    my ($valid, $reason) = $c->_is_timestamp_valid(time, undef);
    is $valid, 0, 'timestamp validation fails for an uninitialized remote timestamp';
    is $reason, 'missing X-API-Microtime header', 'explicit reason given for the missing timestamp header';
    my ($valid_result) = $c->_is_timestamp_valid(time, time);
    is $valid_result, 1, 'current timestamp is still accepted';

    my $tx_mock = Test::MockModule->new('Mojo::Transaction::HTTP');
    $tx_mock->redefine(remote_address => sub { '1.2.3.4' });
    $c->req->url->base(Mojo::URL->new('http://localhost'));
    $c->req->headers->host('localhost');
    $c->req->headers->header('X-API-Key' => 'ARTHURKEY01');
    $t->app->config->{no_localhost_auth} = 1;
    ok !$c->check, 'API check fails for a request without X-API-Microtime header';
};

subtest 'API key role scoping limits user roles' => sub {
    my $arthur = $t->app->schema->resultset('Users')->find({username => 'arthur'});
    my $admin_key = $arthur->api_keys->create(
        {
            key => 'ARTHURADMIN01',
            secret => 'ADMINSECRET01',
            is_admin => 1,
            is_operator => 0,
        });
    my $operator_only_key = $arthur->api_keys->create(
        {
            key => 'ARTHUROPERATOR01',
            secret => 'OPERATORSECRET1',
            is_admin => 0,
            is_operator => 1,
        });
    my $unprivileged_key = $arthur->api_keys->create(
        {
            key => 'ARTHURUNPRIV01',
            secret => 'UNPRIVSECRET01',
            is_admin => 0,
            is_operator => 0,
        });

    client($t);
    $t->ua->apikey($operator_only_key->key);
    $t->ua->apisecret($operator_only_key->secret);

    $t->get_ok('/api/v1/jobs')->status_is(200, 'operator-scoped key can access public route');
    $t->put_ok('/api/v1/operator_plugin')->status_is(200, 'operator-scoped key can access operator route');
    $t->put_ok('/api/v1/admin_plugin')->status_is(403, 'operator-scoped key cannot access admin route');

    $t->ua->apikey($unprivileged_key->key);
    $t->ua->apisecret($unprivileged_key->secret);

    $t->get_ok('/api/v1/jobs')->status_is(200, 'unprivileged-scoped key can access public route');
    $t->put_ok('/api/v1/user_plugin')->status_is(200, 'unprivileged-scoped key can access user route');
    $t->put_ok('/api/v1/operator_plugin')->status_is(403, 'unprivileged-scoped key cannot access operator route');
    $t->put_ok('/api/v1/admin_plugin')->status_is(403, 'unprivileged-scoped key cannot access admin route');

    $t->ua->apikey($admin_key->key);
    $t->ua->apisecret($admin_key->secret);
    $t->put_ok('/api/v1/operator_plugin')->status_is(200, 'admin-scoped key has operator access');
    $t->put_ok('/api/v1/admin_plugin')->status_is(200, 'admin-scoped key has admin access');

    my $c = OpenQA::Shared::Controller::Auth->new(app => $t->app);
    $c->stash(current_user => {user => $arthur});
    $c->stash(current_api_key => $unprivileged_key);
    ok !$c->is_operator, 'unprivileged key denies operator access via helper';
    ok !$c->is_admin, 'unprivileged key denies admin access via helper';

    my $admin_only = $t->app->schema->resultset('Users')
      ->create({username => 'admin_only', is_admin => 1, is_operator => 0, feature_version => 0});
    my $mixed_key = $admin_only->api_keys->create(
        {key => 'MIXEDOPKEY01', secret => 'MIXEDOPSECRET1', is_admin => 0, is_operator => 1});
    $t->ua->apikey($mixed_key->key);
    $t->ua->apisecret($mixed_key->secret);
    $t->put_ok('/api/v1/operator_plugin')
      ->status_is(200, 'operator-scoped key of an admin-only account can access operator route');
    $t->put_ok('/api/v1/admin_plugin')
      ->status_is(403, 'operator-scoped key of an admin-only account cannot access admin route');

    my $c_mixed = OpenQA::Shared::Controller::Auth->new(app => $t->app);
    $c_mixed->stash(current_user => {user => $admin_only});
    $c_mixed->stash(current_api_key => $mixed_key);
    ok $c_mixed->is_operator, 'admin-only account with an operator-scoped key is an operator';
    ok !$c_mixed->is_admin, 'admin-only account with an operator-scoped key is no admin';
    is $c_mixed->format_api_key_role($mixed_key), 'Operator', 'that key is listed as Operator';
    my $scoped_mixed = OpenQA::Shared::ScopedUser->new(user => $admin_only, api_key => $mixed_key);
    is $scoped_mixed->validate_grant(0, 1), undef, 'that key may grant operator keys';
    like $scoped_mixed->validate_grant(1, 0), qr/administrator role/, 'that key may not grant admin keys';
};

done_testing();
