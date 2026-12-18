# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Log;

use Mojo::Base -strict, -signatures;

use Carp;
use Cpanel::JSON::XS ();
use Exporter 'import';
use Mojo::File 'path';
use Mojo::JSON qw(decode_json);
use File::Path 'make_path';
use OpenQA::App;
use Time::Moment;
use File::Spec::Functions 'catfile';
use Sys::Hostname;
use Feature::Compat::Try;
use Scalar::Util 'refaddr';

our @EXPORT_OK = qw(
  log_debug
  log_trace
  log_warning
  log_info
  log_error
  log_fatal
  add_log_channel
  remove_log_channel
  log_format_callback
  get_channel_handle
  setup_log
  setup_log_format
  redirect_warnings_to_log
  redact_settings
  redact_settings_in_file
  format_settings
);

my %CHANNELS;
my %LOG_DEFAULTS = (LOG_TO_STANDARD_CHANNEL => 1, CHANNELS => []);

# logging helpers - _log_msg wrappers

# log_debug("message"[, param1=>val1, param2=>val2]);
# please check the _log_msg function for a brief description of the accepted params
# examples:
#  log_debug("message");
#  log_debug("message", channels=>'channel1')
#  log_debug("message", channels=>'channel1', standard=>0)
sub log_debug (@args) { _log_msg('debug', @args); }

# log_trace("message"[, param1=>val1, param2=>val2]);
sub log_trace (@args) { _log_msg('trace', @args); }

# log_info("message"[, param1=>val1, param2=>val2]);
sub log_info (@args) { _log_msg('info', @args); }

# log_warning("message"[, param1=>val1, param2=>val2]);
sub log_warning (@args) { _log_msg('warn', @args); }

# log_error("message"[, param1=>val1, param2=>val2]);
sub log_error (@args) { _log_msg('error', @args); }
# log_fatal("message"[, param1=>val1, param2=>val2]);
sub log_fatal (@args) {
    _log_msg('fatal', @args);
    croak $args[0];
}

sub _current_log_level () {
    my $app = OpenQA::App->singleton;
    return 0 unless defined $app && $app->can('log');
    return 0 unless my $log = $app->log;
    return $log->can('level') && $log->level;
}

# The %options parameter is used to control which destinations the message should go.
# Accepted parameters: channels, standard.
#  - channels. Scalar or a arrayref containing the name of the channels to log to.
#  - standard. Boolean to indicate if it should use the *defaults* to log.
#
# If any of parameters above don't exist, this function will log to the defaults (by
# default it is $app). The standard option need to be set to true. Please check the function
# add_log_channel to learn on how to set a channel as default.
sub _log_msg ($level, $msg, %options) {
    # use default options
    return _log_msg(
        $level, $msg,
        channels => $LOG_DEFAULTS{CHANNELS},
        standard => $LOG_DEFAULTS{LOG_TO_STANDARD_CHANNEL}) unless %options;

    # prepend process ID on debug level
    $msg = "[pid:$$] $msg" if _current_log_level eq 'debug';

    # log to channels
    my $wrote_to_at_least_one_channel = 0;
    if (my $channels = $options{channels}) {
        for my $channel (ref($channels) eq 'ARRAY' ? @$channels : $channels) {
            $wrote_to_at_least_one_channel |= _log_to_channel_by_name($level, $msg, $channel);
        }
    }

    # log to standard (as fallback or when explicitly requested)
    # use Mojolicious app if available and otherwise just STDERR/STDOUT
    _log_via_mojo_app($level, $msg)
      or _log_to_stderr_or_stdout($level, $msg)
      if !$wrote_to_at_least_one_channel || ($options{standard} // $LOG_DEFAULTS{LOG_TO_STANDARD_CHANNEL});
}

sub _log_to_channel_by_name ($level, $msg, $channel_name) {
    return 0 unless ($channel_name);
    my $channel = $CHANNELS{$channel_name} or return 0;
    return _try_logging_to_channel($level, $msg, $channel);
}

sub _log_via_mojo_app ($level, $msg) {
    return 0 unless my $app = OpenQA::App->singleton;
    return 0 unless my $log = $app->log;
    return _try_logging_to_channel($level, $msg, $log);
}

sub _try_logging_to_channel ($level, $msg, $channel) {
    try {
        $channel->$level($msg);
        return 1
    }
    catch ($e) { return 0 }
}

sub _log_to_stderr_or_stdout ($level, $msg) {
    if ($level =~ /warn|error|fatal/) {
        STDERR->printflush("[@{[uc $level]}] $msg\n");
    }
    else {
        STDOUT->printflush("[@{[uc $level]}] $msg\n");
    }
}

# When a developer wants to log constantly to a channel he can either constantly pass the parameter
# 'channels' in the log_* functions, or when creating the channel, pass the parameter 'default'.
# This parameter can have two values:
# - "append". This value will append the channel to the defaults, so the simple call to the log_*
#   functions will try to log to the channels set as default.
# - "set". This value will replace all the defaults with the channel being created.
#
# All the parameters set in %options are passed to the Mojo::Log constructor.
sub add_log_channel ($channel, %options) {
    if ($options{default}) {
        if ($options{default} eq 'append') {
            push @{$LOG_DEFAULTS{CHANNELS}}, $channel;
        }
        elsif ($options{default} eq 'set') {
            $LOG_DEFAULTS{CHANNELS} = [$channel];
            $LOG_DEFAULTS{LOG_TO_STANDARD_CHANNEL} = 0;
        }
        delete $options{default};
    }
    $CHANNELS{$channel} = Mojo::Log->new(%options);
    $CHANNELS{$channel}->format(\&log_format_callback);
}

# The default format for logging
sub log_format_callback ($time, $level, @lines) { '[' . Time::Moment->now . "] [$level] " . join(' ', @lines) . "\n" }

sub _stdout_format_callback ($time, $level, @parts) { "[$level] " . join(' ', @parts) . "\n" }

# see sd-daemon(3): journald assigns the priority given via a "<N>" prefix to each line
# note: These are the levels from syslog.h; Mojo::Log's short format uses notice (5) for info and info (6) for debug
#       instead which is why it is not used.
my %JOURNAL_PRIORITIES = (trace => 7, debug => 7, info => 6, warn => 4, error => 3, fatal => 2);

sub _journal_format_callback ($time, $level, @parts) {
    my $prefix = '<' . ($JOURNAL_PRIORITIES{$level} // 6) . '>';
    my $msg = _stdout_format_callback($time, $level, @parts);
    $msg =~ s/^/$prefix/mg;
    return $msg;
}

# see systemd.exec(5): JOURNAL_STREAM contains device and inode of the stream connected to journald
sub _handle_is_journal ($handle) {
    return 0 unless my $journal_stream = $ENV{JOURNAL_STREAM};
    my ($dev, $ino) = stat $handle;
    return defined $ino && $journal_stream eq "$dev:$ino";
}

# sets the format for logging to stdout/stderr, passing log levels as priorities if connected to journald
sub setup_log_format ($log) {
    $log->format(_handle_is_journal($log->handle) ? \&_journal_format_callback : \&_stdout_format_callback);
}

# log Perl warnings (which would otherwise end up on STDERR without any log level) as warnings and pass them on to
# any previously installed handler (e.g. the one of Carp::Always or Test::Warnings)
my $WARN_HANDLER;

sub redirect_warnings_to_log ($log = undef) {
    my $previous = $SIG{__WARN__};
    return if ref $previous && $WARN_HANDLER && refaddr $previous == refaddr $WARN_HANDLER;
    $WARN_HANDLER = $SIG{__WARN__} = sub (@args) {
        my $msg = join '', @args;
        chomp $msg;
        $log ? _try_logging_to_channel(warn => $msg, $log) : log_warning($msg);
        $previous->(@args) if ref $previous eq 'CODE';
    };
}

# Removes a channel from defaults.
sub _remove_channel_from_defaults ($channel) {
    $LOG_DEFAULTS{CHANNELS} = [grep { $_ ne $channel } @{$LOG_DEFAULTS{CHANNELS}}];
    $LOG_DEFAULTS{LOG_TO_STANDARD_CHANNEL} = 1 if !@{$LOG_DEFAULTS{CHANNELS}};
}

sub remove_log_channel ($channel) {
    _remove_channel_from_defaults($channel);
    delete $CHANNELS{$channel} if $channel;
}

sub get_channel_handle ($channel = undef) {
    return $CHANNELS{$channel} ? $CHANNELS{$channel}->handle : undef if $channel;
    return undef unless my $app = OpenQA::App->singleton;
    return $app->log->handle;
}

sub setup_log ($app, $logfile = undef, $logdir = undef, $level = undef) {
    if ($logdir) {
        make_path($logdir) unless -e $logdir;
        die 'Please point the logs to a valid folder!' unless -d $logdir;
    }

    $level //= $app->config->{logging}->{level} // 'info';
    $logfile = $ENV{OPENQA_LOGFILE} || $app->config->{logging}->{file};

    my %settings = (level => $level);

    my $log;
    if ($logfile || $logdir) {
        $logfile = catfile($logdir, $logfile) if $logfile && $logdir;
        # So each worker from each host get its own log (as the folder can be shared).
        # Hopefully the machine hostname is already sanitized. Otherwise we need to check
        $logfile //= catfile($logdir, hostname() . (defined $app->instance ? '-' . $app->instance : '') . '.log');
        $log = Mojo::Log->new(%settings, handle => path($logfile)->open('>>'));
        $log->format(\&log_format_callback);
    }
    else {
        $log = Mojo::Log->new(%settings, handle => \*STDOUT);
        setup_log_format($log);
    }

    $app->log($log);
    OpenQA::App->set_singleton($app);
    if ($ENV{OPENQA_SQL_DEBUG} // $app->config->{logging}->{sql_debug} // 'false' eq 'true') {
        require OpenQA::Schema::Profiler;
        # avoid enabling the SQL debug unless we really want to see it
        # it's rather expensive
        OpenQA::Schema::Profiler->enable_sql_debugging;
    }
}

# same approach as in os-autoinst bmwqemu.pm
sub redact_settings ($vars) {
    my $hide_re = qr/^_SECRET_|_PASSWORD/;
    my $error;

    if (my $custom = $vars->{_HIDE_SECRETS_REGEX}) {
        try { $hide_re = qr/$hide_re|$custom/ }
        catch ($e) {
            ($error = $e) =~ s/ at .*//s;
            $error =~ s/\s+$//;
        }
    }

    my $redacted = {map { $_ =~ $hide_re ? ($_ => '[redacted]') : ($_ => $vars->{$_}) } keys %$vars};
    $redacted->{_HIDE_SECRETS_REGEX} = "(invalid regex specified: $error)" if $error;
    return $redacted;
}

sub redact_settings_in_file ($file) {
    $file = path($file);
    $file->spew(Cpanel::JSON::XS->new->pretty->canonical->encode(redact_settings(decode_json($file->slurp))));
}

sub format_settings ($vars) {
    $vars = redact_settings($vars);
    return join "\n", map { "    $_=$vars->{$_}" } sort keys %$vars;
}

1;
