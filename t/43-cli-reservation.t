# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings qw(:report_warnings warning);
use Test::MockModule;
use Mojo::URL;
use Time::HiRes ();

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";

use Capture::Tiny qw(capture capture_stdout);
use Mojo::Server::Daemon;
use OpenQA::CLI;
use OpenQA::CLI::reservation;
use OpenQA::Test::Case;
use OpenQA::Test::TimeLimit '15';

OpenQA::Test::Case->new->init_data(fixtures_glob => '01-jobs.pl 02-workers.pl 03-users.pl');

# Mock WebAPI using the real application
my $daemon = Mojo::Server::Daemon->new(listen => ['http://127.0.0.1']);
my $app = $daemon->build_app('OpenQA::WebAPI');
$app->log->level('error');
my $port = $daemon->start->ports->[0];
my $host = "http://127.0.0.1:$port";

my @host = ('--host', $host);
my @auth_op = ('--apikey', 'PERCIVALKEY02', '--apisecret', 'PERCIVALSECRET02', @host);
my @auth_admin = ('--apikey', 'ARTHURKEY01', '--apisecret', 'EXCALIBUR', @host);

my $cli = OpenQA::CLI->new;
my $reservation = OpenQA::CLI::reservation->new;

subtest 'Help' => sub {
    my ($stdout, $stderr, @result) = capture sub { $cli->run('help', 'reservation') };
    like $stdout, qr/Usage: openqa-cli reservation/, 'help';
    like $stdout, qr/--class/, 'help describes class option';
    like $stdout, qr/--comment/, 'help describes comment option';
    like $stdout, qr/--duration/, 'help describes duration option';
    like $stdout, qr/--force/, 'help describes force option';
    like $stdout, qr/--release/, 'help describes release option';
    like $stdout, qr/--timeout/, 'help describes timeout option';
    like $stdout, qr/--wait-idle/, 'help describes wait-idle option';
    like $stdout, qr/--poll-interval/, 'help describes poll-interval option';
};

subtest 'Unknown options' => sub {
    like warning {
        throws_ok { $reservation->run('--unknown') } qr/Usage: openqa-cli reservation/, 'unknown option';
    }, qr/Unknown option: unknown/, 'warning about unknown option';
};

subtest 'Defaults' => sub {
    is $reservation->apibase, '/api/v1', 'apibase';
    is $reservation->apikey, undef, 'no apikey';
    is $reservation->apisecret, undef, 'no apisecret';
    is $reservation->host, 'http://localhost', 'host';
};

subtest 'Reserve and Release Worker via CLI' => sub {
    my ($stdout, $stderr, @result) = capture sub { $cli->run('reservation', @auth_op, 2, '--duration=1h') };
    is_deeply \@result, [1],
      'A reservation attempt without comment fails with a non-zero exit code because comments are required';
    like $stdout, qr/comment/, 'The error details on stdout describe the missing comment requirement';
    like $stderr, qr/400 Bad Request/, 'The HTTP response on stderr is a 400 Bad Request';

    ($stdout, $stderr, @result)
      = capture sub { $cli->run('reservation', @auth_op, 2, '--comment=Testing', '--duration=1h') };
    is_deeply \@result, [0], 'A valid reservation with a comment and a duration succeeds with exit code 0';
    like $stdout, qr/reserved successfully/, 'The response on stdout confirms the worker is reserved successfully';

    ($stdout, $stderr, @result)
      = capture sub { $cli->run('reservation', @auth_op, 2, '--comment=Double', '--duration=1h') };
    is_deeply \@result, [1],
      'A double reservation attempt on an already reserved worker fails with a non-zero exit code';
    like $stdout, qr/already reserved/, 'The error details on stdout describe the reservation conflict';
    like $stderr, qr/409 Conflict/, 'The HTTP response on stderr is a 409 Conflict';

    ($stdout, $stderr, @result) = capture sub { $cli->run('reservation', @auth_op, 2, '--release') };
    is_deeply \@result, [0], 'Releasing the active reservation by the same operator succeeds with exit code 0';
    like $stdout, qr/released successfully/, 'The response on stdout confirms the reservation is released successfully';

    ($stdout, $stderr, @result)
      = capture
      sub { $cli->run('reservation', @auth_op, 'remotehost:1', '--comment=CLI HostInstance', '--duration=1h') };
    is_deeply \@result, [0], 'A valid reservation with a comment and a duration on remotehost:1 succeeds';
    like $stdout, qr/reserved successfully/, 'The response confirms reservation of remotehost:1';

    ($stdout, $stderr, @result) = capture sub { $cli->run('reservation', @auth_op, 'remotehost:1', '--release') };
    is_deeply \@result, [0], 'Releasing the active reservation on remotehost:1 succeeds';
    like $stdout, qr/released successfully/, 'The response confirms release of remotehost:1';

    ($stdout, $stderr, @result)
      = capture
      sub { $cli->run('reservation', @auth_op, 2, '--comment=Testing', '--duration=1h', '--class=invalid tag') };
    is_deeply \@result, [1], 'A reservation attempt with an invalid tag fails with a non-zero exit code';
    like $stdout, qr/Invalid specific worker class/, 'The error details on stdout describe the invalid tag';

    ($stdout, $stderr, @result)
      = capture sub { $cli->run('reservation', @auth_op, 2, '--comment=Testing', '--duration=1h', '-C', 'poo123') };
    is_deeply \@result, [0], 'A valid reservation with a valid class tag succeeds';
    like $stdout, qr/"worker_class":\s*"poo123"/, 'The response JSON contains the expected worker_class';

    ($stdout, $stderr, @result) = capture sub { $cli->run('reservation', @auth_op, 2, '--release') };
};

subtest 'Reserve and Release Host via CLI' => sub {
    my $workers = $app->schema->resultset('Workers');
    my $w1 = $workers->create({host => 'cli-host', instance => 1});
    my $w2 = $workers->create({host => 'cli-host', instance => 2});

    throws_ok { $reservation->run() }
    qr/Usage: openqa-cli reservation/,
      'Command usage error is thrown when neither WORKER_ID nor --worker-host is supplied';

    throws_ok { $reservation->run(2, '--worker-host=cli-host') }
    qr/Usage: openqa-cli reservation/,
      'Command usage error is thrown when both WORKER_ID and --worker-host are supplied';

    my ($stdout, $stderr, @result) = capture sub {
        $cli->run('reservation', @auth_op, '--worker-host=cli-host', '--comment=maint', '--duration=1h', '-C',
            'poo167749');
    };
    is_deeply \@result, [0], 'Complete host reservation via CLI succeeds with exit code 0';
    like $stdout, qr/reserved successfully/, 'CLI stdout response confirms success';
    like $stdout, qr/"worker_ids":/, 'CLI stdout response contains the list of reserved worker IDs';

    $w1->discard_changes;
    ok $w1->is_reserved, 'Worker instance is successfully marked as reserved in the database';
    is $w1->reservation->{worker_class}, 'poo167749', 'Worker class tag is correctly set in database';

    ($stdout, $stderr, @result) = capture sub {
        $cli->run('reservation', @auth_op, '--worker-host=cli-host', '--release');
    };
    is_deeply \@result, [0], 'Complete host release via CLI succeeds with exit code 0';
    like $stdout, qr/released successfully/, 'CLI stdout response confirms host release';

    $w1->discard_changes;
    ok !$w1->is_reserved, 'Worker instance reservation is successfully removed from the database';

    $w1->delete;
    $w2->delete;
};

subtest 'Wait for idle' => sub {
    my $workers = $app->schema->resultset('Workers');
    my $idle = $workers->create({host => 'idle-host', instance => 1});

    my ($stdout, $stderr, @result) = capture sub {
        $cli->run('reservation', @auth_op, '--worker-host=idle-host', '--comment=idle', '--duration=1h', '--wait-idle',
            '--timeout=5s', '--poll-interval=1');
    };
    is_deeply \@result, [0], 'Reserving an idle host with --wait-idle succeeds with exit code 0';
    like $stdout, qr/reserved successfully/, 'The command reports the reservation of the idle host';
    like $stdout, qr/idle-host is idle/, 'The command reports the idle host';

    my $timeout_started = Time::HiRes::time();
    ($stdout, $stderr, @result) = capture sub {
        $cli->run('reservation', @auth_op, '--worker-host=localhost', '--comment=busy', '--duration=1h', '--wait-idle',
            '--timeout=0', '--poll-interval=5');
    };
    cmp_ok Time::HiRes::time() - $timeout_started, '<', 2,
      'A zero timeout times out without sleeping a poll interval first';
    is_deeply \@result, [1], 'A host with a worker holding a job times out with a non-zero exit code';
    like $stderr, qr/Timed out after 0s waiting for localhost to become idle/,
      'The timeout names the host and duration';
    like $stderr, qr/The reservation of localhost is still active; release it with --worker-host=localhost --release/,
      'The timeout points at the active reservation';
    unlike $stdout, qr/"workers":\[\{/, 'Polling for idle does not dump the workers document';

    ($stdout, $stderr, @result)
      = capture sub { $cli->run('reservation', @auth_op, '--worker-host=localhost', '--release') };
    is_deeply \@result, [0], 'The reservation of the timed out host can be released';

    my $polls = 0;
    my $mock = Test::MockModule->new('OpenQA::CLI::reservation');
    $mock->redefine(
        _worker_list => sub {
            return ++$polls == 1
              ? [{host => 'later-host', instance => 1, jobid => 42}]
              : [{host => 'later-host', instance => 1}];
        });
    my $later = $workers->create({host => 'later-host', instance => 1});
    my $wait_started = Time::HiRes::time();
    ($stdout, $stderr, @result) = capture sub {
        $cli->run('reservation', @auth_op, '--worker-host=later-host', '--comment=later', '--duration=1h',
            '--wait-idle', '--timeout=5s', '--poll-interval=2');
    };
    my $wait_duration = Time::HiRes::time() - $wait_started;
    $mock->unmock_all;
    cmp_ok $wait_duration, '>=', 2, 'The wait sleeps for the interval from --poll-interval between polls';
    cmp_ok $wait_duration, '<', 5, 'The wait uses the poll interval from --poll-interval, not the default of 10s';
    is_deeply \@result, [0], 'A host that becomes idle on a later poll succeeds with exit code 0';
    is $polls, 2, 'The wait polls until the host is idle';
    like $stdout, qr/later-host is idle/, 'The command reports the host once it is idle';
    like $stderr, qr/Waiting for later-host to become idle \(job 42 on instance \d+\)/,
      'The wait reports the job that keeps the host busy';

    ($stdout, $stderr, @result)
      = capture sub { $cli->run('reservation', @auth_op, '--worker-host=later-host', '--release') };
    is_deeply \@result, [0], 'The reservation of the later idle host can be released';

    ($stdout, $stderr, @result)
      = capture sub { $cli->run('reservation', @auth_op, '--worker-host=idle-host', '--release') };
    is_deeply \@result, [0], 'The reservation of the idle host can be released';

    my $failing = Test::MockModule->new('OpenQA::CLI::reservation');
    $failing->redefine(_worker_list => undef);
    ($stdout, $stderr, @result) = capture sub {
        $cli->run('reservation', @auth_op, '--worker-host=idle-host', '--comment=failing', '--duration=1h',
            '--wait-idle', '--timeout=5s');
    };
    $failing->unmock_all;
    is_deeply \@result, [1], 'A failing workers query during the wait exits non-zero';
    unlike $stdout, qr/is idle/, 'A failing workers query is not reported as an idle host';
    unlike $stderr, qr/Timed out/, 'A failing workers query is not reported as a timeout';
    like $stderr, qr/The reservation of idle-host is still active/,
      'A failing workers query names the reservation it leaves active';

    ($stdout, $stderr, @result)
      = capture sub { $cli->run('reservation', @auth_op, '--worker-host=idle-host', '--release') };
    is_deeply \@result, [0], 'The reservation after a failing query can be released';

    throws_ok { $reservation->run(2, '--wait-idle') }
    qr/Usage: openqa-cli reservation/, 'Waiting for idle without --worker-host is a usage error';

    throws_ok { $reservation->run('--worker-host=idle-host', '--wait-idle', '--release') }
    qr/Usage: openqa-cli reservation/, 'Waiting for idle combined with --release is a usage error';

    throws_ok { $reservation->run('--worker-host=idle-host', '--wait-idle', '--class=poo167749') }
    qr/Usage: openqa-cli reservation/,
      'Waiting for idle combined with --class is a usage error because a class reservation keeps admitting jobs';

    throws_ok { $reservation->run('--worker-host=idle-host', '--wait-idle', '--poll-interval=0') }
    qr/Invalid poll interval '0', expected a whole number of seconds of at least 1/,
      'A zero poll interval is rejected instead of polling without a pause';

    throws_ok { $reservation->run('--worker-host=idle-host', '--wait-idle', '--poll-interval=-1') }
    qr/Invalid poll interval '-1', expected a whole number of seconds of at least 1/,
      'A negative poll interval is rejected instead of polling without a pause';

    throws_ok { $reservation->run('--worker-host=idle-host', '--timeout=1h') }
    qr/Usage: openqa-cli reservation/, 'A timeout without --wait-idle is a usage error';

    throws_ok { $reservation->run('--worker-host=idle-host', '--timeout=0') }
    qr/Usage: openqa-cli reservation/, 'A zero timeout without --wait-idle is a usage error';

    throws_ok { $reservation->run('--worker-host=idle-host', '--poll-interval=5') }
    qr/Usage: openqa-cli reservation/, 'A poll interval without --wait-idle is a usage error';

    throws_ok { $reservation->run('--worker-host=idle-host', '--wait-idle', '--timeout=soon') }
    qr/Invalid timeout 'soon'/, 'An invalid timeout is rejected before reserving';

    throws_ok { $reservation->run('--worker-host=idle-host', '--duration=10m', '--wait-idle', '--timeout=30m') }
    qr/The timeout of 1800s is not shorter than the reservation duration of 600s/,
      'A timeout longer than the reservation duration is rejected';

    throws_ok { $reservation->run('--worker-host=idle-host', '--duration=30m', '--wait-idle', '--timeout=30m') }
    qr/The timeout of 1800s is not shorter than the reservation duration of 1800s/,
      'A timeout equal to the reservation duration is rejected';

    throws_ok { $reservation->run('--worker-host=idle-host', '--duration=20m', '--wait-idle') }
    qr/The timeout of 1800s is not shorter than the reservation duration of 1200s/,
      'The default timeout of 30m applies when --timeout is not given';

    throws_ok { $reservation->_worker_list(Mojo::URL->new("$host/api/v1/workers/1")) }
    qr/did not return a worker list/,
      'A response without a worker list is rejected instead of being read as an idle host';

    throws_ok { $reservation->_worker_list(Mojo::URL->new("$host/tests")) }
    qr/did not return a worker list/, 'A non-JSON 200 response is rejected instead of being read as an idle host';

    throws_ok { $reservation->_worker_list(Mojo::URL->new("$host/api/v1/workers?limit=1")) }
    qr/the worker list is paginated/, 'A paginated worker list is rejected instead of being read as an idle host';

    my ($unreachable_stdout, $unreachable_stderr, $unreachable)
      = capture sub { $reservation->_worker_list(Mojo::URL->new('http://127.0.0.1:1/api/v1/workers')) };
    ok !defined $unreachable, 'An unreachable workers API is reported as an error';
    like $unreachable_stderr, qr/Unable to query workers/, 'The error names the failed query';

    $later->delete;
    $idle->delete;
};

done_testing;
