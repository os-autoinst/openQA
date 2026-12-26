# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Worker::WebUIConnection;
use Mojo::Base 'Mojo::EventEmitter', -signatures;

use OpenQA::Log qw(log_error log_debug log_warning log_info);
use OpenQA::Utils;
use OpenQA::Constants qw(WEBSOCKET_API_VERSION WORKER_SR_API_FAILURE MIN_TIMER MAX_TIMER DEFAULT_WORKER_RETRY_TIME);
use OpenQA::Worker::CommandHandler;

use Mojo::IOLoop;
use HTTP::Status qw(:constants is_client_error);
# In HTTP-Message < 6.26 HTTP::Status did not have HTTP_TOO_EARLY yet, so we
# define it here for now until we can drop support for Leap 15.6
use constant _HTTP_TOO_EARLY => 425;

use constant DEFAULT_OPENQA_WORKER_CONNECT_RETRIES => 60;
use constant RETRY_DELAY_JITTER => 0.2;
use constant MAX_WEBSOCKET_SIZE => 1024 * 1024 * 10;
use constant EPHEMERAL_RECHECK_INTERVAL => $ENV{OPENQA_WORKER_EPHEMERAL_RECHECK_INTERVAL} // 10;

has 'webui_host';    # hostname:port of the web UI to connect to
has 'url';    # URL of the web UI to connect to - initially deduced from webui_host (Mojo::URL instance)
has 'ua';    # the OpenQA::Client used to do connections
has 'status';    # the status of the connection: new, registering, establishing_ws, connected, failed, disabled
has 'worker';    # the worker this client belongs to
has 'worker_id';    # the ID the web UI uses to track this worker (populated on registration)
has 'testpool_server';    # testpool server for this web UI host
has 'working_directory';    # share directory for this web UI host
has 'cache_directory';    # cache directory for this web UI host
has 'service_port_delta';    # delta from web UI port on which to directly connect to livehandler

# the websocket connection to receive commands from the web UI and send the status (Mojo::Transaction::WebSockets instance)
has 'websocket_connection';

my $HEALTH_CHECK_WARNING = 'Worker unavailable (health check failed)';

# define list of HTTP error codes which indicate that the web UI is overloaded or down for maintenance
# (in these cases the re-try delay should be increased)
my %BUSY_ERROR_CODES = map { $_ => 1 } HTTP_REQUEST_TIMEOUT, _HTTP_TOO_EARLY, HTTP_TOO_MANY_REQUESTS, HTTP_BAD_GATEWAY,
  HTTP_SERVICE_UNAVAILABLE, HTTP_GATEWAY_TIMEOUT, 598;

sub _is_webui_busy ($error) {
    return $BUSY_ERROR_CODES{$error->{code}} || $error->{code} >= HTTP_INTERNAL_SERVER_ERROR if $error->{code};
    # The web UI is likely restarting or unreachable, so back off like when it is busy.
    return 1;
}

sub new ($class, $webui_host, $cli_options) {
    my $url = $webui_host !~ '/' ? Mojo::URL->new->scheme('http')->host_port($webui_host) : Mojo::URL->new($webui_host);
    my $ua = OpenQA::Client->new(
        api => $url->host,
        apikey => $cli_options->{apikey},
        apisecret => $cli_options->{apisecret},
    );
    $ua->base_url($url);

    # append relative paths to the existing ones
    $url->path('/api/v1/');

    # in case of redirect by server use new base_url
    $ua->max_redirects(0);
    my $target_url = $url->clone;
    $target_url->path('workers');
    $target_url->query('limit=0');
    my $res = $ua->head($target_url)->res;
    if ($res->is_redirect) {
        my $new_url = Mojo::URL->new($res->headers->location)->query('')->path('/');
        $url->host_port($new_url->host_port);
        $url->scheme($new_url->scheme);
        $ua->base_url($url->base);
        log_warning("Configured host was '$webui_host' but got redirected to '$new_url'. Will use new host now.");
    }

    # disable keep alive to avoid time outs in strange places - we only reach the
    # webapi once in a while so take the price of reopening the connection every time
    # we do
    $ua->max_connections(0)->max_redirects(3);

    return $class->SUPER::new(
        webui_host => $webui_host,
        url => $url,
        ua => $ua,
        status => 'new',
    );
}

sub DESTROY ($self) {
    return if ${^GLOBAL_PHASE} eq 'DESTRUCT';
    $self->_remove_timer;
}

sub _remove_timer ($self) {
    if (my $timer_id = delete $self->{_send_status_timer}) {
        Mojo::IOLoop->remove($timer_id);
    }
}

sub _set_status ($self, $status, $event_data) {
    $event_data->{client} = $self;
    $event_data->{status} = $status;
    $self->status($status);
    # set the error message from the event data as last error so it can added to the reason when setting the job done
    delete $self->{_last_ws_error} if $status eq 'connected';
    if (my $error_message = $event_data->{error_message}) { $self->{_last_error} = $error_message }
    if (my $ws_error_message = $event_data->{ws_error_message}) { $self->{_last_ws_error} = $ws_error_message }
    $self->emit(status_changed => $event_data);
}

# registers the worker in the web UI and establishes the websocket connection
sub register ($self) {
    $self->_set_status(registering => {});

    # get required parameter
    my $worker = $self->worker or die 'client has no worker assigned';
    my $webui_host = $self->webui_host;
    my $worker_hostname = $worker->worker_hostname;
    my $capabilities = $worker->capabilities;
    my $working_dir = $self->working_directory;
    my $ua = $self->ua;
    my $url = $self->url->clone;
    die 'client not correctly initialized before registration' unless ($webui_host && $working_dir && $ua && $url);
    if (is_host_local($worker_hostname) && !is_host_local($url->host)) {
        $self->_set_status(
            disabled => {
                error_message =>
                  "Rejecting registration as ambiguous '$worker_hostname' to remote web UI host '$webui_host'"
            });
        return undef;
    }

    # finish any existing websocket connection
    $self->finish_websocket_connection;

    # register via REST API
    $url->path('workers');
    $url->query($capabilities);
    my $tx = $ua->post($url, json => $capabilities);
    my $json_res = $tx->res->json;
    if (my $error = $tx->error) {
        my $error_code = $error->{code};
        my $error_class = $error_code ? "$error_code response" : 'connection error';
        my $error_message;
        $error_message = $json_res->{error} if ref($json_res) eq 'HASH';
        $error_message //= $tx->res->body || $error->{message};
        $error_message = "Failed to register at $webui_host - $error_class: $error_message";
        my $is_webui_busy = _is_webui_busy($error);
        my $status = (!$is_webui_busy && is_client_error($error_code) ? 'disabled' : 'failed');
        $status = 'failed'
          if $error_message
          =~ /timestamp mismatch - check whether clocks on the local host and the web UI host are in sync/;
        # Registration failures are retried so they must not become the reason of an unrelated job abort.
        my %event_data = (ws_error_message => $error_message);
        $event_data{retry_after} = $self->_retry_delay(1, $tx) if $is_webui_busy;
        $self->_set_status($status => \%event_data);
        return undef;
    }
    $self->service_port_delta($json_res->{service_port_delta});
    my $worker_id = $json_res->{id};
    $self->worker_id($worker_id);
    if (!defined $worker_id) {
        $self->_set_status(
            disabled => {ws_error_message => "Failed to register at $webui_host: host did not return a worker ID"});
        return undef;
    }

    # setup the websocket connection which is mainly required to get *new* jobs but not strictly necessary while
    # already running a job
    $self->_setup_websocket_connection();
}

sub _setup_websocket_connection ($self, $websocket_url = undef) {
    # prevent messing around when there's still an active websocket connection
    return undef if $self->websocket_connection;

   # make URL for websocket connection unless specified as argument (which would be the case when following redirection)
    if (!$websocket_url) {
        my $worker_id = $self->worker_id;
        my $webui_host = $self->webui_host;
        if (!$worker_id) {
            $self->_set_status(
                disabled => {
                    error_message => "Unable to establish ws connection to $webui_host without worker ID"
                });
            return undef;
        }
        $websocket_url = $self->url->clone;
        my %ws_scheme = (http => 'ws', https => 'wss');
        $websocket_url->scheme($ws_scheme{$websocket_url->scheme}) if $websocket_url->scheme =~ /http|https/;
        $websocket_url->path("ws/$worker_id");
    }

    $self->_set_status(establishing_ws => {url => $websocket_url});

    # We need to make sure not to reconnect in subprocesses
    my $websocket_pid = $$;

    # start the websocket connection
    $self->ua->websocket(
        $websocket_url,
        {'Sec-WebSocket-Extensions' => 'permessage-deflate'},
        sub {
            my ($ua, $tx) = @_;

            # handle case when we've only got a regular HTTP connection
            if (!$tx->is_websocket) {
                $self->websocket_connection(undef);

                my $error = $tx->error;
                my $retry_after = $tx->res->headers->header('Retry-After');
                my $error_message = "Unable to upgrade to ws connection via $websocket_url";

                if ($tx->res->error && $tx->res->error->{message}) {
                    $error_message .= sprintf(", %s in %s", $tx->res->error->{message}, $tx->req->url);
                }

                $error_message .= ", code $error->{code}" if ($error && $error->{code});
                $self->_set_status(failed => {ws_error_message => $error_message, retry_after => $retry_after});
                return undef;
            }

            my $command_handler = OpenQA::Worker::CommandHandler->new($self);
            $tx->on(
                json => sub {
                    $command_handler->handle_command(@_);
                });
            $tx->on(
                # uncoverable statement
                finish => sub ($tx, $code, $reason = undef) {
                    # https://progress.opensuse.org/issues/55364
                    # uncoverable subroutine
                    # uncoverable statement
                    $reason //= 'no reason';

                    # Subprocesses reset the event loop (which triggers this event),
                    # and since only the main worker process uses the WebSocket we
                    # can safely ignore this (and do not want to reconnect)
                    # uncoverable statement
                    return unless $websocket_pid == $$;

                    # ignore if the connection was disabled from our side
                    # uncoverable statement
                    return log_debug("Websocket connection to $websocket_url finished from our side.")
                      unless $self->websocket_connection;

                    $self->websocket_connection(undef)->_set_status(    # uncoverable statement
                        failed => {
                            ws_error_message =>
                              "Websocket connection to $websocket_url finished by remote side with code $code, $reason"
                        });

                    # note: The worker is supposed to handle this event and e.g. try to re-register again.
                });
            $tx->max_websocket_size(MAX_WEBSOCKET_SIZE);
            $self->websocket_connection($tx);
            $self->send_status();
            $self->_set_status(connected => {});
        });
}

sub finish_websocket_connection ($self) {
    if (my $websocket_connection = $self->websocket_connection) {
        $self->websocket_connection(undef);
        $websocket_connection->finish();
    }
}

sub _retry_delay ($self, $is_webui_busy, $tx = undef) {
    my $key = $is_webui_busy ? 'RETRY_DELAY_IF_WEBUI_BUSY' : 'RETRY_DELAY';
    my $settings = $self->worker->settings;
    my $host_specific_settings = $settings->webui_host_specific_settings->{$self->webui_host} // {};
    my $retry_after_delay = $self->ua->evaluate_retry_after($tx);
    # treat Retry-After of 0 or a date in the past as if it was not specified
    return $retry_after_delay if defined $retry_after_delay && $retry_after_delay > 0;
    my $delay = $host_specific_settings->{$key} // $settings->global_settings->{$key};
    # Only shorten the configured delay so the configured upper bound is still respected.
    return $delay * (1 - rand RETRY_DELAY_JITTER);
}

sub evaluate_error ($self, $tx, $remaining_tries) {
    my ($msg, $retry_delay, $is_webui_busy);
    return ($msg, $retry_delay) unless my $error = $tx->error;
    $$remaining_tries -= 1;
    $msg = $tx->res->json->{error} if $tx->res && $tx->res->json;
    $msg = $error->{message} unless $msg;
    if (my $error_code = $error->{code}) {
        $msg = "$error_code response: $msg";
        if (   $error_code < HTTP_INTERNAL_SERVER_ERROR
            && $error_code != HTTP_REQUEST_TIMEOUT
            && $error_code != _HTTP_TOO_EARLY
            && $error_code != HTTP_TOO_MANY_REQUESTS
            && $error_code != 490)
        {
            # don't retry on most 4xx errors (in this case we can't expect different results on further attempts)
            $$remaining_tries = 0;
        }
        else {
            # A database restart or an overloaded web UI yields arbitrary 5xx responses, not only the explicit
            # "busy" codes, so treat all of them as such to avoid giving up while a maintenance outage is ongoing.
            $is_webui_busy = $BUSY_ERROR_CODES{$error_code} || $error_code >= HTTP_INTERNAL_SERVER_ERROR;
        }
    }
    else {
        $msg = "Connection error: $msg";
        # The web UI is likely restarting or unreachable, so back off like when it is busy.
        $is_webui_busy = 1;
    }
    $retry_delay = $self->_retry_delay($is_webui_busy, $tx) if $$remaining_tries > 0;
    return ($msg, $retry_delay);
}

sub configured_retries ($self) {
    $ENV{OPENQA_WORKER_CONNECT_RETRIES} // $self->worker->settings->global_settings->{RETRIES}
      // DEFAULT_OPENQA_WORKER_CONNECT_RETRIES;
}

# The number of attempts alone is not a reliable bound because the actual delay depends on the error, so additionally
# limit the overall time spent on retries. This ensures a worker survives a web UI maintenance outage which is shorter
# than the web UI's own worker timeout instead of aborting jobs prematurely.
sub configured_retry_time ($self) {
    $ENV{OPENQA_WORKER_RETRY_MAX_TIME} // $self->worker->settings->global_settings->{RETRY_MAX_TIME}
      // DEFAULT_WORKER_RETRY_TIME;
}

# sends a command to the web UI via its REST API
# note: This function may be called when the websocket connection has been interrupted as long as we still have a
#       worker ID. If the websocket connection is down that should not affect any of the REST API calls.
sub send ($self, $method, $path, %args) {
    my $host = $self->webui_host;
    my $params = $args{params};
    my $json_data = $args{json};
    my $callback = $args{callback} // sub { };
    my $tries = $args{tries} // $self->configured_retries;
    my $deadline = time + ($args{max_time} // $self->configured_retry_time);

    # if set ignore errors completely and don't retry
    my $ignore_errors = $args{ignore_errors} // 0;

    # if set apply usual error handling (retry attempts) but treat failure as non-critical
    my $non_critical = $args{non_critical} // 0;

    die "attempt to send command to web UI $host with no worker ID" unless $self->worker_id;

    # build URL
    $method = uc $method;
    my $ua_url = $self->url->clone;
    my $ua = $self->ua;
    $ua_url->path($path);
    $ua_url->query($params) if $params;

    # adjust port for separate daemons like the liveviewhandler
    # (see also makeWsUrlAbsolute() in openqa.js)
    if (my $service_port_delta = $args{service_port_delta}) {
        if (my $webui_port = $ua_url->port()) {
            $ua_url->port($webui_port + $service_port_delta);
        }
    }
    log_debug(qq{REST-API call: $method "$ua_url"});

    my @args = ($method, $ua_url);
    push @args, 'json', $json_data if $json_data;
    my $tx = $ua->build_tx(@args);
    my $cb;
    $cb = sub {
        my ($ua, $tx, $tries) = @_;

        # check for errors
        my $json = $tx->res ? $tx->res->json : undef;
        my ($error_msg, $retry_delay) = $self->evaluate_error($tx, \$tries);
        return $callback->($json) if !$error_msg && $json;
        return $callback->() if $ignore_errors;
        if (!$error_msg) {
            # Without valid JSON the response cannot be processed. Count this as a failure so we do not retry forever.
            $error_msg = 'Response does not contain valid JSON';
            $tries--;
            $retry_delay = $self->_retry_delay(1, $tx);
        }
        log_error(qq{REST-API error ($method "$ua_url"): $error_msg (remaining tries: $tries)});
        my $out_of_time = time >= $deadline;
        log_error(qq{REST-API retry time exceeded for $method "$ua_url"}) if $out_of_time;

        # handle critical error when no more attempts remain
        if (($tries <= 0 || $out_of_time) && !$non_critical) {
            # abort the current job, we're in trouble - but keep running to grab the next
            my $worker = $self->worker;
            $self->{_last_error} = $error_msg;
            my $current_webui_host = $worker->current_webui_host;
            if ($current_webui_host && $current_webui_host eq $self->webui_host) {
                $worker->stop_current_job(WORKER_SR_API_FAILURE);
            }
            $callback->();
            return undef;
        }

        # handle non-critical error when no more attempts remain
        if ($tries <= 0 || $out_of_time) {
            # uncoverable subroutine
            # we reach here in full stack tests which produce flaky results
            # https://progress.opensuse.org/issues/55364
            $callback->();    # uncoverable statement class:ignore_covered_err
            return undef;    # uncoverable statement class:ignore_covered_err
        }

        # retry later if there are remaining attempts
        $tx = $ua->build_tx(@args);
        Mojo::IOLoop->timer(
            $retry_delay,
            sub {
                $ua->start($tx => sub { $cb->(@_, $tries) });
            });
    };
    $ua->start($tx => sub { $cb->(@_, $tries) });
}

# Only errors of critical API requests which have exhausted all retries are relevant to explain why the current job has
# been aborted; connectivity errors are usually transient.
sub last_api_error ($self) { $self->{_last_error} }

sub reset_last_error ($self) { delete $self->{_last_error}; delete $self->{_last_ws_error} }

sub add_context_to_last_error ($self, $context) {
    if (my $last_error = $self->{_last_error}) {
        $self->{_last_error} = "$last_error on $context";
    }
    elsif (my $last_ws_error = $self->{_last_ws_error}) {
        $self->{_last_ws_error} = "$last_ws_error on $context";
    }
}

sub calculate_status_update_interval ($self) {
    my $global_settings = $self->worker->settings->global_settings;
    my $min = $ENV{OPENQA_WORKER_STATUS_MIN_INTERVAL} // $global_settings->{STATUS_MIN_INTERVAL} // MIN_TIMER;
    my $max = $ENV{OPENQA_WORKER_STATUS_MAX_INTERVAL} // $global_settings->{STATUS_MAX_INTERVAL} // MAX_TIMER;
    return sprintf '%.2f', ($min + (rand($max - $min)));
}

# sends the overall worker status
sub send_status ($self, %args) {
    # ensure an ongoing timer is cancelled in case send_status has been called manually
    if (my $send_status_timer = delete $self->{_send_status_timer}) {
        Mojo::IOLoop->remove($send_status_timer);
    }

    # send the worker status (unless the websocket connection has been lost)
    my $websocket_connection = $self->websocket_connection;
    return undef unless $websocket_connection;
    my $status = $self->{_last_worker_status} = $args{status} // $self->worker->status;
    $websocket_connection->send({json => $status}) if !$args{on_error} || defined $status->{reason};
}

sub send_status_delayed ($self) {
    return undef if $self->{_send_status_timer} || !$self->websocket_connection;

    # re-evaluate the error status after just a few seconds if the current error is ephemeral
    my $worker = $self->worker;
    return $self->{_send_status_timer} = Mojo::IOLoop->timer(
        EPHEMERAL_RECHECK_INTERVAL,
        sub {
            my $worker = $self->worker;
            my $status = $self->{_last_worker_status} = $self->worker->status;
            return $self->send_status(status => $status) unless $worker->current_error;
            delete $self->{_send_status_timer};
            $self->send_status_delayed;
        }) if $worker->current_error_is_ephemeral;

    my $interval = $self->calculate_status_update_interval;
    if (my $reason = ($self->{_last_worker_status} // {})->{reason}) {
        my $for = @{$worker->settings->webui_hosts} > 1 ? sprintf(" for web UI '%s'", $self->webui_host) : '';
        log_warning "$HEALTH_CHECK_WARNING: $reason - checking again$for in $interval s";
    }
    $self->{_send_status_timer} = Mojo::IOLoop->timer($interval, sub { $self->send_status });
}

# send "quit" message when intentionally "going offline" so the worker is immediately considered
# offline by the web UI and not just after the timeout
sub quit ($self, $callback) {
    # ensure we're not sending any further status updates (which would let the web UI consider the
    # worker online again)
    if (my $send_status_timer = delete $self->{_send_status_timer}) {
        Mojo::IOLoop->remove($send_status_timer);
    }

    # do nothing if the ws connection has been lost anyways
    my $websocket_connection = $self->websocket_connection;
    if (!defined $websocket_connection) {
        Mojo::IOLoop->next_tick($callback) if defined $callback;
        return undef;
    }

    $websocket_connection->send({json => {type => 'quit'}}, $callback);
}

# send "rejected" message when refusing to take one or more jobs assigned by the web UI
sub reject_jobs ($self, $job_ids, $reason, $callback = undef) {
    # send rejection message via web sockets if connected
    my $websocket_connection = $self->websocket_connection;
    return $websocket_connection->send({json => {type => 'rejected', job_ids => $job_ids, reason => $reason}},
        $callback)
      if defined $websocket_connection;

    # try sending the message when the web socket connection becomes available again
    $self->once(connected => sub { $self->reject_jobs($job_ids, $reason, $callback); });
}

1;
