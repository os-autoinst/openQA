# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Shared::Controller::Auth;
use Mojo::Base 'Mojolicious::Controller', -signatures;

use OpenQA::Schema;
use OpenQA::Log qw(log_debug log_trace);
use OpenQA::Constants 'DEFAULT_ADMIN';
use OpenQA::Auth;
use Mojo::Util qw(hmac_sha1_sum secure_compare);
use Mojo::URL;
use Time::Seconds;

sub check ($self) {
    my $auth = OpenQA::Auth->new;
    my $config = $self->app->config;
    return 1 if $config->{no_localhost_auth} && $self->is_local_request;
    return 0 if $self->via_domain($config->{global}->{file_domain});

    my $req = $self->req;
    my $headers = $req->headers;
    my $key = $headers->header('X-API-Key');
    my $hash = $headers->header('X-API-Hash');
    my $remote_timestamp = $headers->header('X-API-Microtime');
    my $user;
    log_trace($key ? "API key from client: *$key*" : 'No API key from client');

    my $schema = OpenQA::Schema->singleton;
    my $api_key = $schema->resultset('ApiKeys')->find({key => $key});
    if ($api_key) {
        if (($auth->is_timestamp_valid($self, time, $remote_timestamp))[0]) {
            my $exp = $api_key->t_expiration;
            # It has no expiration date or it's in the future
            if ((!$exp || $exp->epoch > time) && (my $secret = $api_key->secret)) {
                my $sum = hmac_sha1_sum($auth->signing_url($self) . $remote_timestamp, $secret);
                if (secure_compare($hash, $sum)) {
                    $user = $api_key->user;
                    $self->stash(current_api_key => $api_key);
                }
                log_trace(sprintf 'API auth by user: %s, operator: %d', $user->username, $user->is_operator)
                  if $user;
            }
        }
    }
    elsif ($auth->auth_method_is_none($self)) {
        $user = $schema->resultset('Users')->find({username => DEFAULT_ADMIN});
    }
    $self->stash(current_user => {user => $user}) if $user;
    return 1 if $self->is_operator;

    log_debug "API check failed: user @{[$user->username]} does not have required operator/admin level" if $user;

    $self->render(json => {error => 'Not authorized'}, status => 403);
    return undef;
}

sub auth ($self) {
    return 1 if $self->_auth;
    $self->render(json => {error => $self->stash('auth_error') // 'Not authorized'}, status => 403);
    return 0;
}

sub auth_maybe ($self) {
    $self->_auth;
    return 1;
}

sub _auth ($self) {
    my $auth = OpenQA::Auth->new;
    my $log = $self->app->log;

    # Prevent authentication via file domain (where potentially untrusted HTML is served)
    if ($self->via_domain($self->config->{global}->{file_domain})) {
        $self->stash(auth_error => 'Forbidden via file domain');
        return 0;
    }

    # Browser with a logged in user
    my ($user, $reason) = (undef, 'Not authorized');
    if ($user = $self->current_user) {
        if ($self->req->method ne 'GET' && !$self->valid_csrf) {
            # Invalidate session-based auth if CSRF is missing; fallback to API headers if present
            $user = undef;
            $self->stash(auth_error => 'Bad CSRF token!');
            return 0 unless $self->is_api_request;
        }
    }

    # No session (probably not a browser)
    if (!$user) {
        # Personal access token
        if (($self->req->headers->authorization // '') =~ /^Bearer\s+(.+)$/) {
            ($user, $reason) = $auth->token_auth($self, $reason, $1);
        }
        elsif (my $userinfo = $self->req->url->to_abs->userinfo) {
            ($user, $reason) = $auth->token_auth($self, $reason, $userinfo);
        }

        # API key
        elsif (my $key = $self->req->headers->header('X-API-Key')) {
            ($user, $reason) = $auth->key_auth($self, $reason, $key);
        }
        elsif ($auth->auth_method_is_none($self)) {
            $user = $self->schema->resultset('Users')->find({username => DEFAULT_ADMIN});
            $reason = undef;
        }
        else {
            $log->trace('No API key from client');
            $reason = 'no api key';
        }
    }

    if ($user) {
        $log->trace(sprintf 'API auth by user: %s, operator: %d', $user->username, $user->is_operator);
        $self->stash(current_user => {user => $user});
        return 1;
    }

    $self->stash(auth_error => $reason);
    return 0;
}

sub auth_operator ($self) {
    return 0 if !$self->auth;
    return 1 if $self->is_operator || $self->is_admin;

    $self->render(json => {error => 'Operator level required'}, status => 403);
    return 0;
}

sub auth_admin ($self) {
    return 0 if !$self->auth;
    return 1 if $self->is_admin;

    $self->render(json => {error => 'Administrator level required'}, status => 403);
    return 0;
}

1;
