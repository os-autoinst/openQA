# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Auth;

use Mojo::Base -base, -signatures;

use Mojo::Util qw(hmac_sha1_sum secure_compare);
use Time::Seconds;

# OpenAPI
use constant NO_AUTH => 0;
use constant AUTH_FAILURE => 1;
use constant AUTH_SUCCESS => 2;

my %openapi_auth = (
    Bearer => sub ($self, $c, $user) {
        my $header = $c->req->headers->authorization // '';
        return (NO_AUTH, 'no header') unless $header =~ m/^Bearer\s+(.+)$/;
        my ($_user, $reason) = $self->token_auth($c, '', $1);
        return (AUTH_FAILURE, $reason) unless $_user;
        $$user = $_user;
    },
    Basic => sub ($self, $c, $user) {
        return (NO_AUTH, 'no userinfo') unless my $userinfo = $c->req->url->to_abs->userinfo;
        my ($_user, $reason) = $self->token_auth($c, '', $userinfo);
        return (AUTH_FAILURE, $reason) unless $_user;
        $$user = $_user;
    },
    'X-API-Key' => sub ($self, $c, $user) {
        return (NO_AUTH, 'no api key') unless my $key = $c->req->headers->header('X-API-Key');
        my ($_user, $reason) = $self->key_auth($c, '', $key);
        return (AUTH_FAILURE, $reason) unless $_user;
        $$user = $_user;
    },
    'X-CSRF-Token' => sub ($self, $c, $user) {
        my $reason;
        return (NO_AUTH, 'not logged in') unless my $current_user = $c->current_user;
        return (NO_AUTH, 'no header or param')
          if (!$c->req->headers->header('X-CSRF-Token') && !$c->param('csrf_token'));
        if ($c->req->method ne 'GET' && !$c->valid_csrf) {
            $reason = 'Bad CSRF token';
            # Invalidate session-based auth if CSRF is missing; fallback to API headers if present
            $c->stash(auth_error => 'Bad CSRF token!');
            return (AUTH_FAILURE, $reason);
        }
        $$user = $current_user;
        return AUTH_SUCCESS;
    },
);

my %openapi_check_scope = (
    admin => sub ($c) { $c->current_user->is_admin ? 1 : 0 },
    operator => sub ($c) { $c->current_user->is_operator ? 1 : 0 },
    user => sub ($c) { 1 },
);

sub openapi_auth ($self, $c, $definition, $scopes, $cb) {
    #warn __PACKAGE__.':'.__LINE__.": ============================ openapi_auth $definition->{name} (@$scopes)\n";
    my sub _record_no_auth ($c, $cb, $message) {
        return $c->$cb("[$definition->{name}] $message");
    }
    my sub _record_auth_failure ($c, $cb, $message) {
        push @{$c->stash->{'auth.failures'}}, {message => $message};
        return $c->$cb("[$definition->{name}] $message");
    }

    my $code = $openapi_auth{$definition->{name}};
    my ($res, $reason) = $code->($self, $c, \my $user);
    if ($res == NO_AUTH) {
        return _record_no_auth($c, $cb, $reason);
    }
    elsif ($res == AUTH_FAILURE) {
        return _record_auth_failure($c, $cb, $reason);
    }

    $c->app->log->trace(sprintf 'API auth by user: %s, operator: %d', $user->username, $user->is_operator);
    $c->stash(current_user => {user => $user});

    for my $scope (@$scopes) {
        return $c->$cb() if $openapi_check_scope{$scope}->($c);
    }
    $reason = join(', ', map { ucfirst } @$scopes) . ' level required';
    return _record_auth_failure($c, $cb, $reason);
}

# /OpenAPI

sub signing_url ($self, $c) {
    # Clients sign the query re-serialized by Mojo::Parameters (see OpenQA::UserAgent::_path_query), so the
    # verification must not depend on whether the received URL's query has been parsed elsewhere already.
    my $url = $c->stash('_original_url') // $c->req->url->clone;
    $url->query->pairs;
    return $url;
}

sub key_auth ($self, $c, $reason, $key) {
    my $log = $c->app->log;

    $log->trace("API key from client: *$key*");
    if (my $api_key = $c->schema->resultset('ApiKeys')->find({key => $key})) {
        $log->trace(sprintf 'Key is for user "%s"', $api_key->user->username);

        my $headers = $c->req->headers;
        my $url = $c->req->url;
        my $msg = $url->path eq '/api/v1/auth' ? ($headers->header('X-Original-URI') // $url) : $self->signing_url($c);
        my $hash = $headers->header('X-API-Hash');
        my $remote_timestamp = $headers->header('X-API-Microtime');
        my $our_timestamp = time;
        my $username = $api_key->user->username;

        if ($self->valid_hmac($c, $hash, $msg, $our_timestamp, $remote_timestamp, $api_key)) {
            $c->stash(current_api_key => $api_key);
            return ($api_key->user, $reason);
        }

        my $reject_msg
          = sprintf 'Rejecting authentication for user "%s" with ip "%s", valid key "%s", secret "%s"',
          $username, $c->tx->remote_address, $api_key->key, $api_key->secret;
        my ($timestamp_valid, $timestamp_reason) = $self->is_timestamp_valid($c, $our_timestamp, $remote_timestamp);
        if (!$timestamp_valid) {
            $reason = $timestamp_reason;
        }
        elsif ($self->is_expired($api_key)) {
            $reason = 'api key expired';
        }
        else {
            $reason = 'unknown error (wrong secret?)';
        }
        $log->debug("$reject_msg, $reason");
    }
    elsif ($key) { $log->debug(qq{API key "$key" not found}) }

    return (undef, $reason);
}

sub is_timestamp_valid ($self, $c, $our_timestamp, $remote_timestamp) {
    my $log = $c->app->log;
    my $tolerance = $c->config->{api_hmac_time_tolerance}
      // ONE_MINUTE * 5;    # make extra sure this value is never empty to avoid security issues

    return (1, undef) if (abs($our_timestamp - $remote_timestamp) <= $tolerance);
    $log->debug(
qq{Timestamp mismatch over ${tolerance}s; our_timestamp: $our_timestamp, X-API-Microtime (from worker): $remote_timestamp}
    );
    my $tolerance_str = defined $tolerance ? "${tolerance}s" : 'unknown';
    my $client_ip = $c->tx ? $c->tx->remote_address : 'unknown';
    my $reason = 'timestamp mismatch - check whether clocks on the local host and the web UI host are in sync'
      . " (local host IP: $client_ip, server time: $our_timestamp, client time: $remote_timestamp, tolerance: $tolerance_str)";
    return (0, $reason);
}

sub valid_hmac ($self, $c, $hash, $request, $our_timestamp, $remote_timestamp, $api_key) {
    return 0 unless defined $hash;
    return 0 unless ($self->is_timestamp_valid($c, $our_timestamp, $remote_timestamp))[0];
    return 0 if $self->is_expired($api_key);
    return 0 unless $api_key->secret;

    my $base_url = $c->app->config->{global}->{base_url};
    my $base_path = $base_url ? Mojo::URL->new($base_url)->path->leading_slash(0) : '';
    my $sum = hmac_sha1_sum($base_path . $request . $remote_timestamp, $api_key->secret);
    return secure_compare($hash, $sum);
}

sub is_expired ($self, $api_key) {
    my $exp = $api_key->t_expiration;

    # It has no expiration date or it's in the future
    return 0 if (!$exp || $exp->epoch > time);
    return 1;
}

sub token_auth ($self, $c, $reason, $userinfo) {
    my $log = $c->app->log;

    $reason = 'invalid personal access token';
    if ($userinfo =~ /^([^:]+):([^:]+):([^:]+)$/) {
        my ($username, $key, $secret) = ($1, $2, $3);
        $log->trace(qq{Personal access token for user "$username"});
        if ($c->is_local_request || $c->req->is_secure) {
            my $ip = $c->tx->remote_address;
            my $reject_msg = qq{Rejecting personal access token for user "$username" with ip "$ip"};
            if (my $api_key = $c->schema->resultset('ApiKeys')->find({key => $key})) {
                my $user = $api_key->user;
                my $name = $user->name;
                $c->stash(webhook_validation_secret => join ':', $name, $key, $secret);
                if (!$user || !secure_compare($username, $name)) {
                    $log->debug(qq{$reject_msg, wrong username, expected "$name"});
                }
                elsif (secure_compare($secret, $api_key->secret)) {
                    $c->stash(current_api_key => $api_key);
                    return ($user, undef);
                }
                else { $log->debug("$reject_msg, wrong secret") }
            }
            else { $log->debug("$reject_msg, wrong key") }
        }
        else {
            $log->debug('Personal access token can only be used via HTTPS or from localhost');
            $reason = 'personal access token can only be used via HTTPS or from localhost';
        }
    }
    else { $log->debug('Invalid personal access token from client') }

    return (undef, $reason);
}



sub auth_method_is_none ($self, $c) { ($c->app->config->{auth}->{method} // '') eq 'None' }

1;
