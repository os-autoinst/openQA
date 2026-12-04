# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Auth;

use Mojo::Base -base, -signatures;

use Mojo::Util qw(hmac_sha1_sum secure_compare);
use Time::Seconds;

# OpenAPI
sub api_auth ($self, $c, $definition, $scopes, $cb) {
    my $log = $c->app->log;
    my $name = $definition->{name} // 'n/a';
    my $type = $definition->{type} // 'n/a';
    my $scheme = $definition->{scheme} // 'n/a';
    #warn __PACKAGE__.':'.__LINE__.": ============================ api_auth $name $type $scheme (@$scopes)\n";
    my ($user, $reason);

    # Personal access token
    if ($type eq 'http' && $definition->{scheme} eq 'bearer') {
        return $c->$cb('[bearer] no header')
            unless my $header = $c->req->headers->authorization;
        my ($token) = $header =~ /^Bearer\s+(.+)$/;
        ($user, $reason) = $self->_token_auth($c, $reason, $token);
    }
    elsif ($type eq 'http' && $definition->{scheme} eq 'basic') {
        return $c->$cb('[basic] no userinfo')
            unless my $userinfo = $c->req->url->to_abs->userinfo;
        ($user, $reason) = $self->_token_auth($c, $reason, $userinfo);
    }
    elsif ($type eq 'apiKey' && $definition->{name} eq 'X-API-Key') {
        return $c->$cb('[apiKey] no api key')
            unless my $key = $c->req->headers->header('X-API-Key');
        ($user, $reason) = $self->_key_auth($c, $reason, $key);
    }
    elsif ($type eq 'apiKey' && $definition->{name} eq 'X-CSRF-Token') {
        return $c->$cb('[csrf] no header')
            unless $c->req->headers->header('X-CSRF-Token');
        return $c->$cb('[csrf] not logged in')
            unless my $current_user = $c->current_user;
        if ($c->req->method ne 'GET' && !$c->valid_csrf) {
            # Invalidate session-based auth if CSRF is missing; fallback to API headers if present
            $c->stash(auth_error => 'Bad CSRF token!');
        }
        $user = $current_user;

    }
    else {
        die "Should not happen";
#            $log->trace('No API key from client');
#            $reason = 'no api key';
    }

    if ($user) {
        $log->trace(sprintf 'API auth by user: %s, operator: %d', $user->username, $user->is_operator);
        $c->stash(current_user => {user => $user});
    }

    unless ($user) {
        #warn __PACKAGE__.':'.__LINE__.": ############################### NO USER\n";
        return $c->$cb('Not authenticated');
    }
    for my $scope (@$scopes) {
        my $method = "api_is_$scope";
        return $c->$cb() if $self->$method($c);
    }
    # $c->res->code(403);
    return $c->$cb("Not authorized for @$scopes");
}

sub api_is_admin ($self, $c) {
    my $user = $c->current_user;
    return 1 if $user->is_admin;

    #$c->render(json => {error => 'Operator level required'}, status => 403);
    return 0;
}

sub api_is_operator ($self, $c) {
    return 1 if $c->current_user->is_operator;
    return 0;
}
# /OpenAPI



sub _signing_url ($self, $c) {
    # Clients sign the query re-serialized by Mojo::Parameters (see OpenQA::UserAgent::_path_query), so the
    # verification must not depend on whether the received URL's query has been parsed elsewhere already.
    my $url = $c->stash('_original_url') // $c->req->url->clone;
    $url->query->pairs;
    return $url;
}

sub _key_auth ($self, $c, $reason, $key) {
    my $log = $c->app->log;

    $log->trace("API key from client: *$key*");
    if (my $api_key = $c->schema->resultset('ApiKeys')->find({key => $key})) {
        $log->trace(sprintf 'Key is for user "%s"', $api_key->user->username);

        my $headers = $c->req->headers;
        my $url = $c->req->url;
        my $msg = $url->path eq '/api/v1/auth' ? ($headers->header('X-Original-URI') // $url) : $self->_signing_url($c);
        my $hash = $headers->header('X-API-Hash');
        my $remote_timestamp = $headers->header('X-API-Microtime');
        my $our_timestamp = time;
        my $username = $api_key->user->username;

        return ($api_key->user, $reason)
          if $self->_valid_hmac($c, $hash, $msg, $our_timestamp, $remote_timestamp, $api_key);

        my $reject_msg
          = sprintf 'Rejecting authentication for user "%s" with ip "%s", valid key "%s", secret "%s"',
          $username, $c->tx->remote_address, $api_key->key, $api_key->secret;
        my ($timestamp_valid, $timestamp_reason) = $self->_is_timestamp_valid($c, $our_timestamp, $remote_timestamp);
        if (!$timestamp_valid) {
            $reason = $timestamp_reason;
        }
        elsif ($self->_is_expired($api_key)) {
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

sub _valid_hmac ($self, $c, $hash, $request, $our_timestamp, $remote_timestamp, $api_key) {
    return 0 unless defined $hash;
    return 0 unless ($self->_is_timestamp_valid($c, $our_timestamp, $remote_timestamp))[0];
    return 0 if $self->_is_expired($api_key);
    return 0 unless $api_key->secret;

    my $base_url = $c->app->config->{global}->{base_url};
    my $base_path = $base_url ? Mojo::URL->new($base_url)->path->leading_slash(0) : '';
    my $sum = hmac_sha1_sum($base_path . $request . $remote_timestamp, $api_key->secret);
    return secure_compare($hash, $sum);
}

sub _is_timestamp_valid ($self, $c, $our_timestamp, $remote_timestamp) {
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

sub _is_expired ($self, $api_key) {
    my $exp = $api_key->t_expiration;

    # It has no expiration date or it's in the future
    return 0 if (!$exp || $exp->epoch > time);
    return 1;
}

sub _token_auth ($self, $c, $reason, $userinfo) {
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
                if ($user && secure_compare($username, $name)) {
                    return ($user, undef) if secure_compare($secret, $api_key->secret);
                    $log->debug("$reject_msg, wrong secret");
                }
                else { $log->debug(qq{$reject_msg, wrong username, expected "$name"}) }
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

sub _auth_method_is_none ($self, $c) { ($c->app->config->{auth}->{method} // '') eq 'None' }

1;
