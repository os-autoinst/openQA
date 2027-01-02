# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Command;
use Mojo::Base 'Mojolicious::Command', -signatures;

use Cpanel::JSON::XS ();
use Feature::Compat::Try;
use IO::Interactive qw(is_interactive);
use IO::Select;
use OpenQA::Command::Exception;
use OpenQA::Client;
use OpenQA::Utils qw(parse_duration);
use Mojo::IOLoop;
use Mojo::Util qw(encode decode getopt);
use Mojo::URL;
use Mojo::File qw(path);
use Mojo::Transaction::HTTP;
use Term::ANSIColor qw(colored);

use constant MOJO_CONNECT_TIMEOUT => $ENV{MOJO_CONNECT_TIMEOUT} // 30;

my $JSON = Cpanel::JSON::XS->new->utf8->canonical->allow_nonref->allow_unknown->allow_blessed->convert_blessed
  ->stringify_infnan->escape_slash->allow_dupkeys->pretty;
my $PARAM_RE = qr/^([[:alnum:]_\[\]\.\:]+)=(.*)$/s;

has apibase => '/api/v1';
has [qw(apikey apisecret host)];
has name => 'openqa-cli';
has host => 'http://localhost';
has options => undef;

sub client ($self, $url) {
    my $client = OpenQA::Client->new(apikey => $self->apikey, apisecret => $self->apisecret, api => $url->host)
      ->ioloop(Mojo::IOLoop->singleton);
    $client->transactor->name($self->name);
    return $client;
}

sub data_from_stdin ($self = undef) {
    return '' if is_interactive;
    my $s = IO::Select->new();
    $s->add(\*STDIN);
    return '' unless $s->can_read(0);
    local $/;
    return <STDIN>;
}

sub decode_args ($self, @args) {
    return map { decode 'UTF-8', $_ } @args;
}

sub handle_result ($self, $tx, $orig_tx = undef) {
    my $res = $tx->res;
    my $is_json = ($res->headers->content_type // '') =~ m!application/json!;

    my $err = $res->error;
    my $is_connection_error = $err && !$err->{code};

    my $options = $self->options;
    my $json = $is_json ? $res->json : undef;
    if (  !$options->{quiet}
        && $is_json
        && ref $json eq 'HASH'
        && ref $json->{warnings} eq 'ARRAY'
        && @{$json->{warnings}})
    {
        print STDERR colored(['yellow'], join("\n", map { "Warning: $_" } @{$json->{warnings}}), "\n");
    }
    if ($options->{links}) {
        my $links = $res->headers->links;
        for my $rel (sort keys %$links) {
            print STDERR colored(['green'], "$rel: $links->{$rel}{link}", "\n");
        }
    }

    if ($options->{verbose} && !$is_connection_error) {
        my $version = $res->version;
        my $code = $res->code;
        my $msg = $res->message;
        print "HTTP/$version $code $msg\n", $res->headers->to_string, "\n\n";
    }

    elsif (!$options->{quiet} && $err) {
        my $code = $err->{code} // '';
        $code .= ' ' if length $code;
        my $msg = $err->{message};
        print STDERR colored(['red'], "$code$msg", "\n");
    }

    if ($options->{pretty} && $is_json) { print $JSON->encode($res->json) }
    elsif (length(my $body = $res->body)) { say $body }

    $orig_tx->res($tx->res) if $orig_tx;
    return $err ? 1 : 0;
}

sub parse_headers ($self, @headers) {
    return {map { /^\s*([^:]+)\s*:\s*(.*+)$/ ? ($1, $2) : () } @headers};
}

sub parse_duration_or_die ($self, $value) {
    my $seconds = parse_duration($value);
    die "Invalid timeout '$value', expected a duration like 30m or 1h\n" unless defined $seconds;
    return $seconds;
}

sub parse_params ($self, $args, $param_file) {
    my %params;
    for my $arg (@{$args}) {
        next unless $arg =~ $PARAM_RE;
        push @{$params{$1}}, $2;
    }

    for my $arg (@{$param_file}) {
        next unless $arg =~ $PARAM_RE;
        push @{$params{$1}}, path($2)->slurp;
    }

    return \%params;
}

sub run ($self, @args) {
    my %options = (pretty => 0, quiet => 0, links => 0, verbose => 0);
    OpenQA::CLI::get_opt(global => \@args, ['pass_through'], \%options);
    for (qw(apibase apikey apisecret name)) {
        $self->$_($options{$_}) if defined $options{$_};
    }
    my $host = $options{host};
    $self->host($host =~ m!^/|://! ? $host : "https://$host") if $host;
    $self->host('https://openqa.opensuse.org') if $options{o3};
    $self->host('http://openqa.suse.de') if $options{osd};
    $self->host('https://openqa.debian.net') if $options{odn};

    try {
        return $self->options(\%options)->command(@args);
    }
    catch ($e) {
        if ((ref $e) =~ 'OpenQA::Command::Exception::') {
            my $error = $e->error;
            print STDERR colored(['red'], $error, "\n") if length $error;
            return $e->code;
        }
        die $e;
    }
}

sub url_for ($self, $path) {
    # Already absolute URL
    return Mojo::URL->new($path) if $path =~ m!^(?:[^:/?#]+:|//|#)!;

    $path = "/$path" unless $path =~ m!^/!;
    return Mojo::URL->new($self->apibase . $path)->to_abs(Mojo::URL->new($self->host));
}

sub retry_tx ($self, $client, $tx, $retries = undef, $delay = undef) {
    $client->connect_timeout(MOJO_CONNECT_TIMEOUT);
    $delay //= $ENV{OPENQA_CLI_RETRY_SLEEP_TIME_S} // 3;
    $retries //= $ENV{OPENQA_CLI_RETRIES} // 0;
    my $factor = $ENV{OPENQA_CLI_RETRY_FACTOR} // 1;
    my $start = time;
    for (;; --$retries) {
        my $new_tx = $client->start(Mojo::Transaction::HTTP->new(req => $tx->req));
        my $res_code = $new_tx->res->code // 0;
        return $self->handle_result($new_tx, $tx) if $res_code !~ /^(?:408|429|50[0234]|0)$/ || $retries <= 0;
        my $waited = time - $start;
        my $error = $new_tx->error;
        my $error_msg = $error ? " ($error->{message})" : '';
        my $error_info = $res_code == 0 ? "connection error$error_msg" : "error $res_code$error_msg";
        my $sleep_duration = $client->evaluate_retry_after($new_tx) // $delay;
        my $url = $new_tx->req->url;
        my $port = $url->port // ($url->scheme && $url->scheme eq 'https' ? 443 : 80);
        my $target = ($url->host || 'localhost') . ":$port";
        print STDERR encode('UTF-8',
"Request to $target failed, hit $error_info, retrying up to $retries more times after waiting … (delay: $sleep_duration; waited ${waited}s)\n"
        );
        sleep $sleep_duration;
        $delay *= $factor;
    }
}

sub report_error ($self, $msg, $code = 1) {
    OpenQA::Command::Exception::General->throw(error => $msg, code => $code);
}

1;
