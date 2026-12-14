# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::CLI::reservation;
use Mojo::Base 'OpenQA::Command', -signatures;
use OpenQA::Utils qw(parse_duration);

has description => 'Manage worker reservations';
has usage => sub { OpenQA::CLI->_help('reservation') };

sub _worker_list ($self, $url) {
    my $client = $self->client($url)->connect_timeout(OpenQA::Command::MOJO_CONNECT_TIMEOUT);
    my $tx = $client->build_tx(GET => $url);
    $client->start($tx);
    my $res = $tx->res;
    unless ($res->is_success) {
        print STDERR 'Unable to query workers: ' . ($res->error ? $res->error->{message} : $res->message) . "\n";
        return undef;
    }
    die "Unable to determine whether the host is idle: the worker list is paginated\n"
      if $res->headers->links->{next};
    my $json = $res->json;
    unless (ref $json eq 'HASH' && ref $json->{workers} eq 'ARRAY') {
        die 'Unable to determine whether the host is idle: the workers API did not return a worker list (content type: '
          . ($res->headers->content_type // 'none') . ")\n";
    }
    return $json->{workers};
}

sub _wait_idle ($self, $host, $seconds, $interval) {
    my $url = $self->url_for('workers');
    my $deadline = time + $seconds;
    for (;;) {
        my $workers = $self->_worker_list($url);
        return undef unless defined $workers;
        my @busy = grep { ($_->{host} // '') eq $host && $_->{jobid} } @$workers;
        return 0 unless @busy;
        my $busy = join ', ', map { "job $_->{jobid} on instance $_->{instance}" } @busy;
        if (time >= $deadline) {
            print STDERR "Timed out after ${seconds}s waiting for $host to become idle ($busy)\n";
            return 1;
        }
        print STDERR "Waiting for $host to become idle ($busy), next check in ${interval}s\n";
        sleep $interval;
    }
}

sub command ($self, @args) {
    die $self->usage unless OpenQA::CLI::get_opt(reservation => \@args, [], \my %options);
    @args = $self->decode_args(@args);
    my $workerid = shift @args;
    my $host = $options{'worker-host'};
    die $self->usage unless defined $workerid xor defined $host;
    die $self->usage
      if $options{'wait-idle'} && (!defined $host || $options{release} || defined $options{class});
    die $self->usage
      if (defined $options{timeout} || defined $options{'poll-interval'}) && !$options{'wait-idle'};
    my ($idle_timeout, $poll_interval);
    if ($options{'wait-idle'}) {
        my $timeout = $options{timeout} // '30m';
        $idle_timeout = parse_duration($timeout);
        die "Invalid timeout '$timeout', expected a duration like 30m or 1h within the allowed range\n"
          unless defined $idle_timeout;
        my $duration = parse_duration($options{duration} // '');
        die "The timeout of ${idle_timeout}s is not shorter than the reservation duration of ${duration}s\n"
          if $duration && $idle_timeout >= $duration;
        $poll_interval = $options{'poll-interval'} // 10;
        die "Invalid poll interval '$poll_interval', expected a whole number of seconds of at least 1\n"
          if $poll_interval < 1;
    }
    my $url
      = $host ? $self->url_for("worker_hosts/$host/reservation") : $self->url_for("workers/$workerid/reservation");
    my $client = $self->client($url);
    my $tx;
    if ($options{release}) {
        $tx = $client->build_tx(DELETE => $url);
    }
    else {
        my %params;
        $params{comment} = $options{comment} if defined $options{comment};
        $params{duration} = $options{duration} if defined $options{duration};
        $params{worker_class} = $options{class} if defined $options{class};
        $params{force} = 1 if $options{force};
        $tx = $client->build_tx(POST => $url, form => \%params);
    }
    return 1 if $self->retry_tx($client, $tx);
    if ($options{'wait-idle'}) {
        my $wait = $self->_wait_idle($host, $idle_timeout, $poll_interval);
        if ($wait // 1) {
            print STDERR "The reservation of $host is still active; release it with --worker-host=$host --release\n";
            return 1;
        }
        say "$host is idle";
    }
    return 0;
}

1;
