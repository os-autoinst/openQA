# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Test::Warnings qw(:report_warnings warning);
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../external/os-autoinst-common/lib";

use OpenQA::Test::TimeLimit '7';
use OpenQA::CLI;
use OpenQA::CLI::monitor;
use OpenQA::CLI::schedule;
use OpenQA::CLI::api;
use OpenQA::Jobs::Constants;
use OpenQA::Test::Case;
use OpenQA::Test::Utils qw(perform_minion_jobs);
use OpenQA::Schema::Result::ScheduledProducts;
use Mojo::Server::Daemon;
use Mojo::Transaction::HTTP;
use Mojo::JSON qw(decode_json);
use Mojo::File qw(path tempdir tempfile);
use Test::Output qw(combined_like combined_from);
use Capture::Tiny qw(capture);
use Test::MockModule;

$ENV{OPENQA_CLI_RETRIES} = 0;

my $schema = OpenQA::Test::Case->new->init_data(fixtures_glob => '03-users.pl');
my $schedule = OpenQA::CLI::schedule->new;

# change API to simulate job state/result changes
my $job_controller_mock = Test::MockModule->new('OpenQA::WebAPI::Controller::API::V1::Job');
my @job_mock_results = (PASSED, SOFTFAILED, PASSED, USER_CANCELLED, PASSED, SOFTFAILED, PASSED, SOFTFAILED);
my $mock_job_completion = sub ($self) {
    # reply as usual
    $job_controller_mock->original('get_status')->($self);
    # fake that the job is done which will affect the next status query
    my $job = $self->schema->resultset('Jobs')->find(int($self->stash('jobid')));
    $job->done(result => (shift(@job_mock_results) // PASSED), reason => 'mocked') if $job && $job->result eq NONE;
};
$job_controller_mock->redefine(get_status => $mock_job_completion);

# start web server
my $daemon = Mojo::Server::Daemon->new(listen => ['http://127.0.0.1']);
my $app = $daemon->build_app('OpenQA::WebAPI');
my $port = $daemon->start->ports->[0];
my $host = "http://127.0.0.1:$port";
$app->log->level($ENV{HARNESS_IS_VERBOSE} ? 'debug' : 'error');
$app->config->{'scm git'}->{git_auto_update} = 'no';

my $fake_scheduled_product_status;
my $iso_controller_mock = Test::MockModule->new('OpenQA::WebAPI::Controller::API::V1::Iso');
$iso_controller_mock->redefine(
    create => sub ($self) {
        # reply as usual
        $iso_controller_mock->original('create')->($self);
        # schedule the product immediately or fake the status
        return perform_minion_jobs $app->minion unless $fake_scheduled_product_status;
        my $sp = $self->schema->resultset('ScheduledProducts')->search({}, {order_by => {-desc => 'id'}, rows => 1});
        $sp->update({status => $fake_scheduled_product_status});
    });

combined_like { OpenQA::CLI->new->run('help', 'schedule') } qr/Usage: openqa-cli schedule/, 'help';
subtest 'unknown options' => sub {
    like warning {
        throws_ok { $schedule->run('--unknown') } qr/Usage: openqa-cli schedule/, 'unknown option';
    }, qr/Unknown option: unknown/, 'right output';
};

# define different sets of CLI args to be used in further tests
my @basic_options = ('--apikey', 'ARTHURKEY01', '--apisecret', 'EXCALIBUR', '--host', $host, '-i', 0);
my @options = (@basic_options, '-m');
my @scenarios = ('--param-file', "SCENARIO_DEFINITIONS_YAML=$FindBin::Bin/data/09-schedule_from_file.yaml");
my @settings1 = (qw(DISTRI=example VERSION=0 FLAVOR=DVD ARCH=x86_64 TEST=simple_boot));
my @settings2 = (qw(DISTRI=opensuse VERSION=13.1 FLAVOR=DVD ARCH=i586 BUILD=0091 TEST=autoyast_btrfs));
my @settings3 = (@settings2, qw(async=1));
my @settings4 = (qw(distri=opensuse version=13.1 flavor=DVD arch=i586 build=0091 test=autoyast_btrfs));

subtest 'running into error reply' => sub {
    my $res;
    combined_like { $res = $schedule->run(@options) } qr/Error: missing parameters: DISTRI VERSION FLAVOR ARCH/,
      '"missing parameters" error';
    is $schedule->host, $host, 'host set';
    is $res, 1, 'non-zero return-code if parameters missing';

    combined_like { $res = $schedule->run(@options, @settings1) } qr/no products found for example-DVD-x86_64/,
      '"no products found" error';
    is $res, 1, 'non-zero return-code if no products could be found';
};

subtest 'scheduling and monitoring zero-sized set of jobs' => sub {
    my $res;
    combined_like { $res = $schedule->run(@options, @scenarios, @settings1) } qr/count.*0/, 'response logged';
    is $res, 0, 'zero return-code';

    combined_like { $res = $schedule->run(@options, '--require-jobs', @scenarios, @settings1) }
    qr/Scheduled product \d+ scheduled no jobs/, 'missing jobs reported with --require-jobs';
    is $res, 1, 'non-zero return-code for a zero-sized set of jobs with --require-jobs';

    throws_ok { $schedule->run('--require-jobs') } qr/Usage: openqa-cli schedule/,
      '--require-jobs without --monitor is a usage error';
};

subtest 'scheduling and monitoring set of two jobs' => sub {
    my $res;
    combined_like { $res = $schedule->run(@options, @scenarios, @settings2) }
    qr|2 jobs have been created.*(http://127.0.0.1.*/tests/\d+.*){2}passed.*softfailed|s,
      'response logged if all jobs are ok';
    is $res, 0, 'zero return-code if all jobs are ok';

    combined_like { $res = $schedule->run(@options, @scenarios, @settings2) } qr/count.*2.*passed.*user_cancelled/s,
      'response logged if one job was cancelled';
    is $res, 2, 'non-zero return-code if at least one job is not ok';

    combined_like { $res = $schedule->run(@options, @scenarios, @settings3) }
    qr|"successful_job_ids":\[\d+,\d+\].*passed.*softfailed|s, 'response logged if async=1 flag was used';
    is $res, 0, 'zero return-code if all jobs are ok with async=1 flag';

    combined_like { $res = $schedule->run(@options, @scenarios, @settings4) }
    qr|2 jobs have been created.*(http://127.0.0.1.*/tests/\d+.*){2}passed.*softfailed|s,
      'response logged if jobs created correctly from lower-case arguments';
    is $res, 0, 'zero return-code if all jobs are ok with lower-case arguments';

    $fake_scheduled_product_status = OpenQA::Schema::Result::ScheduledProducts::CANCELLED;
    combined_like { $res = $schedule->run(@options, @scenarios, @settings3) }
    qr|Scheduled product \d+ ended up cancelled|s,
      'response logged if scheduled product was cancelled when async=1 flag was used';
    is $res, 1, 'non-zero return-code if scheduled product was cancelled with async=1 flag';
};

subtest 'monitor jobs as a separate command' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    my $jobs = $schema->resultset('Jobs');
    $jobs->create({id => $_, TEST => "test-$_"}) for (100 .. 103);
    @job_mock_results = (PASSED, SOFTFAILED);
    undef $fake_scheduled_product_status;
    combined_like { $res = $monitor->run(@basic_options, 100, 101) } qr/100.*101/s, 'status logged (passing case)';
    is $res, 0, 'zero return-code if all jobs ok';
    @job_mock_results = (PASSED, FAILED);
    combined_like { $res = $monitor->run(@basic_options, 102, 103) } qr/102.*103/s, 'status logged (failing case)';
    is $res, 2, 'none-zero return-code if one job failed';
    $jobs->create({id => 105, TEST => 'test-105', result => PASSED, state => DONE});
    $jobs->create({id => 104, TEST => 'test-104', clone_id => 105, result => INCOMPLETE, state => DONE});
    $job_controller_mock->unmock('get_status');
    combined_like { $res = $monitor->run(@basic_options, '-f', 104) } qr/105/s, 'followed job via clone';
    is $res, 0, 'zero return-code if clone of followed jobs ok';
};

subtest 'monitor scheduled product as a separate command' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    my $jobs = $schema->resultset('Jobs');
    $jobs->create({id => $_, TEST => "test-$_"}) for (200 .. 201);
    $schema->resultset('ScheduledProducts')->create(
        {
            id => 50,
            distri => 'opensuse',
            version => '13.1',
            flavor => 'DVD',
            arch => 'i586',
            status => 'scheduled',
            settings => {},
            results => {
                successful_job_ids => [200, 201]}});
    $job_controller_mock->mock(
        get_status => sub ($self) {
            $job_controller_mock->original('get_status')->($self);
            my $job = $self->schema->resultset('Jobs')->find(int($self->stash('jobid')));
            $job->done(result => (shift(@job_mock_results) // PASSED), reason => 'mocked')
              if $job && $job->result eq NONE;
        });
    @job_mock_results = (PASSED, SOFTFAILED);
    combined_like { $res = $monitor->run(@basic_options, '--scheduled-product-id', 50) }
    qr/Job state of job ID 200.*Job state of job ID 201/s, 'jobs of scheduled product monitored';
    is $res, 0, 'zero return-code if all jobs of scheduled product ok';
    $job_controller_mock->unmock('get_status');
};

subtest 'monitor scheduled product error case' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    $schema->resultset('ScheduledProducts')->create(
        {
            id => 51,
            distri => 'opensuse',
            version => '13.1',
            flavor => 'DVD',
            arch => 'i586',
            status => 'fatal_error',
            settings => {},
            results => {
                error => 'scheduling failed'
            }});
    combined_like { $res = $monitor->run(@basic_options, '--scheduled-product-id', 51) } qr/scheduling failed/s,
      'error logged for scheduled product failure';
    is $res, 1, 'non-zero return-code if scheduled product failed';
};

subtest 'monitor scheduled product without jobs' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    $schema->resultset('ScheduledProducts')->create(
        {
            id => 52,
            distri => 'opensuse',
            version => '13.1',
            flavor => 'DVD',
            arch => 'i586',
            status => 'scheduled',
            settings => {},
            results => {
                successful_job_ids => []}});
    combined_like { $res = $monitor->run(@basic_options, '--scheduled-product-id', 52) }
    qr/Scheduled product 52 scheduled no jobs/, 'message logged for scheduled product without jobs';
    is $res, 0, 'zero return-code if scheduled product scheduled no jobs';

    combined_like { $res = $monitor->run(@basic_options, '--scheduled-product-id', 52, '--require-jobs') }
    qr/Scheduled product 52 scheduled no jobs/, 'missing jobs reported with --require-jobs';
    is $res, 1, 'non-zero return-code if scheduled product scheduled no jobs with --require-jobs';

    combined_like { $res = $monitor->run(@basic_options, '--scheduled-product-id', 52, '--require-jobs', 999) }
    qr/Scheduled product 52 scheduled no jobs/, '--require-jobs fails for an empty product despite explicit job IDs';
    is $res, 1, 'non-zero return-code for an empty product with --require-jobs and explicit job IDs';

    throws_ok { $monitor->run(@basic_options, '--require-jobs') } qr/Usage: openqa-cli monitor/,
      '--require-jobs without --scheduled-product-id is a usage error';
};

subtest 'monitor scheduled product in addition to job IDs' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    $schema->resultset('Jobs')->create({id => $_, TEST => "test-$_"}) for (210 .. 211);
    $schema->resultset('ScheduledProducts')->create(
        {
            id => 54,
            distri => 'opensuse',
            version => '13.1',
            flavor => 'DVD',
            arch => 'i586',
            status => 'scheduled',
            settings => {},
            results => {
                successful_job_ids => [210]}});
    @job_mock_results = (PASSED, PASSED);
    $job_controller_mock->mock(get_status => $mock_job_completion);
    my $output = combined_from { $res = $monitor->run(@basic_options, '--scheduled-product-id', 54, 211) };
    like $output, qr/Job state of job ID 210/s, 'job of scheduled product monitored';
    like $output, qr/Job state of job ID 211/s, 'job ID given as argument monitored as well';
    is $res, 0, 'zero return-code if all monitored jobs ok';
    $job_controller_mock->unmock('get_status');
};

subtest 'monitor scheduled product with failed job creation' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    $schema->resultset('ScheduledProducts')->create(
        {
            id => 55,
            distri => 'opensuse',
            version => '13.1',
            flavor => 'DVD',
            arch => 'i586',
            status => 'scheduled',
            settings => {},
            results => {
                successful_job_ids => [212],
                failed_job_info => [
                    {job_id => 213, error_messages => ['parent job not found']},
                    {job_name => 'test-214', error_message => 'duplicate job detected'}]}});
    my $output = combined_from { $res = $monitor->run(@basic_options, '--scheduled-product-id', 55) };
    like $output, qr/parent job not found/, 'failure of job creation reported';
    like $output, qr/duplicate job detected/, 'failure of further job creation reported';
    is $res, 1, 'non-zero return-code if jobs of the scheduled product could not be created';
};

subtest 'monitor non-existent scheduled product' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    my $output = combined_from { $res = $monitor->run(@basic_options, '--scheduled-product-id', 999999) };
    like $output, qr/Scheduled product does not exist/, 'api error reported for non-existent scheduled product';
    (my $plain_output = $output) =~ s/\e\[[0-9;]*m//g;
    unlike $plain_output, qr/^\d+$/m, 'no bare return code printed as error message';
    is $res, 1, 'non-zero return-code if scheduled product does not exist';
};

subtest 'monitor without job IDs or scheduled product' => sub {
    my $monitor = OpenQA::CLI::monitor->new;
    throws_ok { $monitor->run(@basic_options) } qr/Usage: openqa-cli monitor/, 'usage error without job IDs';
};

subtest 'monitor scheduled product still being scheduled' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    $schema->resultset('Jobs')->create({id => 220, TEST => 'test-220'});
    my @statuses = qw(scheduling scheduled);
    my $iso_mock = Test::MockModule->new('OpenQA::WebAPI::Controller::API::V1::Iso');
    $iso_mock->redefine(
        show_scheduled_product => sub ($self) {
            $self->render(
                json => {status => (shift @statuses // 'scheduled'), results => {successful_job_ids => [220]}});
        });
    @job_mock_results = (PASSED);
    $job_controller_mock->mock(get_status => $mock_job_completion);
    my $output = combined_from { $res = $monitor->run(@basic_options, '--scheduled-product-id', 56) };
    is scalar @statuses, 0, 'product polled again while it was still being scheduled';
    like $output, qr/Job state of job ID 220/s, 'job of the product monitored after scheduling finished';
    is $res, 0, 'zero return-code if the product scheduled an ok job';
    $job_controller_mock->unmock('get_status');
    $iso_mock->unmock('show_scheduled_product');
};

subtest 'timeouts' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;

    throws_ok { $monitor->run(@basic_options, '--timeout=soon', 100) } qr/Invalid timeout 'soon'/,
      'monitor rejects an invalid timeout';
    throws_ok { $schedule->run('--timeout=1h') } qr/Usage: openqa-cli schedule/,
      'schedule --timeout without --monitor is a usage error';
    throws_ok { $schedule->run(@options, '--timeout=soon', @settings2) } qr/Invalid timeout 'soon'/,
      'schedule rejects an invalid timeout';

    my $iso_mock = Test::MockModule->new('OpenQA::WebAPI::Controller::API::V1::Iso');
    $iso_mock->redefine(
        show_scheduled_product => sub ($self) {
            $self->render(json => {status => 'scheduling', results => {}});
        });
    combined_like { $res = $monitor->run(@basic_options, '--scheduled-product-id', 57, '--timeout=0') }
    qr/Timed out waiting for scheduled product 57/, 'monitor reports a scheduling timeout';
    is $res, 1, 'non-zero return-code when waiting for scheduling times out';
    $iso_mock->unmock('show_scheduled_product');

    $fake_scheduled_product_status = OpenQA::Schema::Result::ScheduledProducts::SCHEDULING;
    combined_like { $res = $schedule->run(@options, '--timeout=0', @scenarios, @settings3) }
    qr/Timed out waiting for scheduled product \d+/, 'schedule reports a scheduling timeout';
    is $res, 1, 'non-zero return-code when schedule waiting times out';
    combined_like {
        $res = $schedule->run(@options, '--scenario-file', "$FindBin::Bin/data/09-schedule_from_file.yaml",
            '--all-products', '--timeout=0', 'async=1', 'BUILD=0109');
    }
    qr/Timed out waiting for scheduled product \d+/, 'all-products schedule reports a scheduling timeout';
    is $res, 1, 'non-zero return-code when all-products waiting for scheduling times out';
    $fake_scheduled_product_status = undef;

    my $jobs = $schema->resultset('Jobs');
    $jobs->create({id => 230, TEST => 'test-230'});
    $job_controller_mock->mock(
        get_status => sub ($self) {
            $self->render(json => {state => 'running', result => 'none'});
        });
    combined_like { $res = $monitor->run(@basic_options, '--timeout=0', 230) }
    qr/Timed out waiting for jobs/, 'monitor reports a job timeout';
    is $res, 1, 'non-zero return-code when waiting for jobs times out';

    combined_like { $res = $schedule->run(@options, '--timeout=0', @scenarios, @settings2) }
    qr/Timed out waiting for jobs/, 'schedule reports a job timeout';
    is $res, 1, 'non-zero return-code when schedule waiting for jobs times out';
    combined_like {
        $res = $schedule->run(@options, '--scenario-file', "$FindBin::Bin/data/09-schedule_from_file.yaml",
            '--all-products', '--timeout=0', 'BUILD=0110');
    }
    qr/Timed out waiting for jobs/, 'all-products schedule reports a job timeout';
    is $res, 1, 'non-zero return-code when all-products waiting for jobs times out';
    $job_controller_mock->unmock('get_status');

    $jobs->create({id => 900, TEST => 'test-900', state => DONE, result => PASSED});
    combined_like { $res = $monitor->run(@basic_options, '--timeout=1h', 900) } qr/./s,
      'monitor accepts a valid timeout';
    is $res, 0, 'zero return-code when finishing within a valid timeout';
};

subtest 'json output' => sub {
    my $res;
    my $monitor = OpenQA::CLI::monitor->new;
    my $jobs = $schema->resultset('Jobs');
    $jobs->create({id => $_, TEST => "test-$_"}) for (240 .. 241);
    $schema->resultset('ScheduledProducts')->create(
        {
            id => 58,
            distri => 'opensuse',
            version => '13.1',
            flavor => 'DVD',
            arch => 'i586',
            status => 'scheduled',
            settings => {},
            results => {
                successful_job_ids => [240, 241]}});
    @job_mock_results = (PASSED, SOFTFAILED);
    $job_controller_mock->mock(get_status => $mock_job_completion);
    my $output = combined_from { $res = $monitor->run(@basic_options, '--json', '--scheduled-product-id', 58) };
    is_deeply decode_json($output),
      {scheduled_product_id => 58, job_ids => [240, 241], results => {240 => 'passed', 241 => 'softfailed'}},
      'monitor prints only the JSON result of the scheduled product with --json';
    is $res, 0, 'zero return-code for passing jobs with --json';
    $job_controller_mock->unmock('get_status');

    $output = combined_from { $res = $monitor->run(@basic_options, '--json', 240, 241) };
    is_deeply decode_json($output), {job_ids => [240, 241], results => {240 => 'passed', 241 => 'softfailed'}},
      'monitor prints the JSON result of explicit job IDs with --json';
    is $res, 0, 'zero return-code for explicit job IDs with --json';

    $jobs->create({id => 902, TEST => 'test-902', state => DONE, result => FAILED});
    $output = combined_from { $res = $monitor->run(@basic_options, '--json', 902) };
    is_deeply decode_json($output), {job_ids => [902], results => {902 => 'failed'}},
      'monitor prints the JSON result of a failed job with --json';
    is $res, 2, 'non-zero return-code for a failed job with --json';

    $output = combined_from { $res = $monitor->run(@basic_options, '--json', '--scheduled-product-id', 52) };
    is_deeply decode_json($output), {scheduled_product_id => 52, job_ids => [], results => {}},
      'monitor prints an empty job list for a product without jobs with --json';
    is $res, 0, 'zero return-code for a product without jobs with --json';

    my $verbose_output
      = combined_from { $res = $monitor->run(@basic_options, '--json', '--verbose', '--scheduled-product-id', 52) };
    is_deeply decode_json($verbose_output), {scheduled_product_id => 52, job_ids => [], results => {}},
      'monitor suppresses verbose HTTP headers with --json';
    is $res, 0, 'zero return-code with --json and --verbose';

    @job_mock_results = (PASSED, SOFTFAILED);
    $job_controller_mock->mock(get_status => $mock_job_completion);
    $output = combined_from { $res = $schedule->run(@options, '--json', @scenarios, @settings2) };
    my $data = decode_json($output);
    is scalar @{$data->{job_ids}}, 2, 'schedule prints two job IDs with --monitor and --json';
    is_deeply [sort values %{$data->{results}}], [sort 'passed', 'softfailed'],
      'schedule prints the job results with --monitor and --json';
    is $res, 0, 'zero return-code for a monitored schedule with --json';

    @job_mock_results = (PASSED, FAILED);
    $output = combined_from { $res = $schedule->run(@options, '--json', @scenarios, @settings2) };
    my $failed_data = decode_json($output);
    is_deeply [sort values %{$failed_data->{results}}], [sort 'passed', 'failed'],
      'schedule prints the job results of a failed job with --json';
    is $res, 2, 'non-zero return-code for a failed monitored schedule with --json';
    $job_controller_mock->unmock('get_status');

    $output = combined_from { $res = $schedule->run(@basic_options, '--json', @scenarios, @settings2) };
    $data = decode_json($output);
    is scalar @{$data->{job_ids}}, 2, 'schedule prints two job IDs without --monitor and with --json';
    ok !exists $data->{results}, 'schedule omits results without --monitor and with --json';
    is $res, 0, 'zero return-code for an unmonitored schedule with --json';

    $output = combined_from { $res = $schedule->run(@options, '--json', @scenarios, @settings1) };
    $data = decode_json($output);
    is_deeply $data->{job_ids}, [], 'schedule prints an empty job list for a zero-sized product with --json';
    is_deeply $data->{results}, {}, 'schedule prints empty results for a zero-sized product with --json';
    is $res, 0, 'zero return-code for a zero-sized product with --json';

    $output = combined_from { $res = $schedule->run(@basic_options, '--json', @scenarios, @settings3) };
    $data = decode_json($output);
    ok defined $data->{scheduled_product_id}, 'schedule prints the product ID for asynchronous scheduling with --json';
    ok !exists $data->{job_ids}, 'schedule omits job IDs for asynchronous scheduling without --monitor';
    is $res, 0, 'zero return-code for an asynchronous schedule with --json';

    combined_like { $res = $schedule->run(@basic_options, @scenarios, @settings2) }
    qr/2 jobs have been created/, 'schedule prints human-readable output after a --json run on the same object';
    is $res, 0, 'zero return-code after a --json run on the same schedule object';

    $jobs->create({id => 901, TEST => 'test-901', state => DONE, result => PASSED});
    combined_like { $res = $monitor->run(@basic_options, 901) } qr/"result"\s*:\s*"passed"/,
      'monitor prints response output after a --json run on the same object';
    is $res, 0, 'zero return-code after a --json run on the same monitor object';

    my ($error_stdout, $error_stderr, $error_res) = capture sub { $schedule->run(@basic_options, '--json') };
    is $error_res, 1, 'non-zero return-code for a failing request with --json';
    like $error_stderr, qr/missing parameters/, 'error details are printed to stderr with --json';
    is $error_stdout, '', 'no JSON error output on stdout with --json';
};

subtest 'scenario files and all products' => sub {
    my $res;
    my $scenario_file = "$FindBin::Bin/data/09-schedule_from_file.yaml";

    throws_ok { $schedule->run(@options, '--all-products') } qr/Usage: openqa-cli schedule/,
      '--all-products without --scenario-file is a usage error';
    throws_ok { $schedule->run(@options, '--scenario-file', $scenario_file, '--all-products', @settings2) }
    qr/Cannot specify ARCH, DISTRI, FLAVOR, VERSION together with --all-products/,
      '--all-products rejects explicit scheduling parameters';
    throws_ok { $schedule->run(@options, '--scenario-file', $scenario_file, @scenarios, @settings2) }
    qr/--scenario-file cannot be combined with SCENARIO_DEFINITIONS_YAML/,
      '--scenario-file rejects a scenario definitions parameter';

    my $dir = tempdir(CLEANUP => 1);
    my $empty_products = $dir->child('no-products.yaml');
    $empty_products->spurt("job_templates: {}\n");
    throws_ok { $schedule->run(@options, '--scenario-file', $empty_products, '--all-products') }
    qr/The scenario file does not define any products/, '--all-products rejects a scenario file without products';

    my $not_mapping = $dir->child('not-mapping.yaml');
    $not_mapping->spurt("products:\n  broken: value\n");
    throws_ok { $schedule->run(@options, '--scenario-file', $not_mapping, '--all-products') }
    qr/The scenario product 'broken' is not a mapping/, '--all-products rejects a product that is not a mapping';

    my $no_arch = $dir->child('no-arch.yaml');
    $no_arch->spurt("products:\n  incomplete:\n    distri: opensuse\n    version: '13.1'\n    flavor: DVD\n");
    throws_ok { $schedule->run(@options, '--scenario-file', $no_arch, '--all-products') }
    qr/The scenario product 'incomplete' does not define 'arch'/, '--all-products rejects a product without arch';

    my $empty_map = $dir->child('empty-products.yaml');
    $empty_map->spurt("products: {}\njob_templates: {}\n");
    throws_ok { $schedule->run(@options, '--scenario-file', $empty_map, '--all-products') }
    qr/The scenario file does not define any products/, '--all-products rejects an empty products map';

    my $list_root = $dir->child('list-root.yaml');
    $list_root->spurt("- products\n");
    throws_ok { $schedule->run(@options, '--scenario-file', $list_root, '--all-products') }
    qr/The scenario file does not define any products/, '--all-products rejects a scenario file without a mapping root';

    my $wrong_type = $dir->child('wrong-type.yaml');
    $wrong_type->spurt(<<'EOF');
products:
  bad:
    distri: [opensuse]
    version: '13.1'
    flavor: DVD
    arch: x86_64
job_templates: {}
EOF
    throws_ok { $schedule->run(@options, '--scenario-file', $wrong_type, '--all-products') }
    qr/The scenario product 'bad' does not define 'distri'/, '--all-products rejects a non-scalar product field';

    my $null_field = $dir->child('null-field.yaml');
    $null_field->spurt(<<'EOF');
products:
  bad:
    distri: opensuse
    version: '13.1'
    flavor: ~
    arch: x86_64
job_templates: {}
EOF
    throws_ok { $schedule->run(@options, '--scenario-file', $null_field, '--all-products') }
    qr/The scenario product 'bad' does not define 'flavor'/, '--all-products rejects a null product field';

    my $wildcard = $dir->child('wildcard.yaml');
    $wildcard->spurt(<<'EOF');
products:
  wild:
    distri: opensuse
    version: '*'
    flavor: DVD
    arch: x86_64
job_templates: {}
EOF
    throws_ok { $schedule->run(@options, '--scenario-file', $wildcard, '--all-products') }
    qr/The scenario product 'wild' has a wildcard version that --all-products cannot resolve/,
      '--all-products rejects a product with a wildcard version';

    my $merged = $dir->child('merged.yaml');
    $merged->spurt(<<'EOF');
products:
  first: &first
    distri: example
    version: '0'
    flavor: DVD
    arch: x86_64
  second:
    <<: *first
job_templates: {}
EOF
    my $merged_output = combined_from {
        $res = $schedule->run(@basic_options, '--scenario-file', $merged, '--all-products', '--json');
    };
    my $merged_data = decode_json($merged_output);
    is $res, 0, 'all-products accepts a product defined via a YAML merge key';
    is_deeply [map { $_->{name} } @{$merged_data->{products}}], ['first', 'second'],
      'merged product is scheduled alongside its anchor';

    is_deeply $schedule->_product_result({id => 42, scheduled_product_id => 1})->{job_ids}, [42],
      'a single job ID in the scheduling response is captured';

    throws_ok { $schedule->run(@options, '--scenario-file', 'http://127.0.0.1:1/scenario.yaml') }
    qr/Unable to download scenario file/, 'an unreachable scenario file URL is reported';

    my $error_ua_mock = Test::MockModule->new('Mojo::UserAgent');
    $error_ua_mock->mock(
        get => sub {
            my $tx = Mojo::Transaction::HTTP->new;
            $tx->res->code(404)->message('Not Found');
            return $tx;
        });
    throws_ok { $schedule->run(@options, '--scenario-file', 'https://example.invalid/missing.yaml') }
    qr/Unable to download scenario file from .*: Not Found/, 'an HTTP error from the scenario file URL is reported';
    $error_ua_mock->unmock('get');

    @job_mock_results = (PASSED, SOFTFAILED);
    $job_controller_mock->mock(get_status => $mock_job_completion);
    combined_like { $res = $schedule->run(@options, '--scenario-file', $scenario_file, @settings2) }
    qr/2 jobs have been created.*http:\/\/127\.0\.0\.1.*\/tests\/\d+/s, 'scheduling from a scenario file creates jobs';
    is $res, 0, 'zero return-code for scheduling from a scenario file';
    $job_controller_mock->unmock('get_status');

    my $yaml_content = path($scenario_file)->slurp;
    my $ua_mock = Test::MockModule->new('Mojo::UserAgent');
    $ua_mock->mock(
        get => sub {
            my $tx = Mojo::Transaction::HTTP->new;
            $tx->res->code(200)->body($yaml_content);
            return $tx;
        });
    combined_like {
        $res = $schedule->run(@basic_options, '--scenario-file', 'https://example.invalid/scenario.yaml', @settings2);
    }
    qr/2 jobs have been created/, 'scheduling from a scenario file URL creates jobs';
    is $res, 0, 'zero return-code for scheduling from a scenario file URL';
    $ua_mock->unmock('get');

    @job_mock_results = (PASSED, SOFTFAILED, PASSED);
    $job_controller_mock->mock(get_status => $mock_job_completion);
    my $output = combined_from {
        $res = $schedule->run(@options, '--scenario-file', $scenario_file, '--all-products', '--json', 'BUILD=0101');
    };
    $job_controller_mock->unmock('get_status');
    my $data = decode_json($output);
    is $res, 0, 'zero return-code for scheduling all products';
    is_deeply [map { $_->{name} } @{$data->{products}}], ['sle-offline-x86_64-*', 'sle-online-aarch64-*'],
      'all products are scheduled in name order';
    is_deeply [map { scalar @{$_->{job_ids}} } @{$data->{products}}], [1, 2], 'each product reports its job count';
    is_deeply [sort map { values %{$_->{results}} } @{$data->{products}}], [sort qw(passed passed softfailed)],
      'all products report their job results';

    @job_mock_results = (PASSED, SOFTFAILED, PASSED);
    $job_controller_mock->mock(get_status => $mock_job_completion);
    combined_like {
        $res = $schedule->run(@options, '--scenario-file', $scenario_file, '--all-products', 'BUILD=0105');
    }
    qr/sle-offline-x86_64-\*: 1 job has been created:.*sle-online-aarch64-\*: 2 jobs have been created:/s,
      'all-products scheduling prints the created jobs per product';
    is $res, 0, 'zero return-code for all-products scheduling without JSON';
    $job_controller_mock->unmock('get_status');

    combined_like {
        $res = $schedule->run(@options, '--scenario-file', $scenario_file, '--all-products', '--require-jobs',
            'TEST=autoyast_btrfs', 'BUILD=0102');
    }
qr/sle-online-aarch64-\*: \d+ jobs? ha(?:s|ve) been created:.*Scheduled product \d+ scheduled no jobs for product 'sle-offline-x86_64-\*'/s,
      'an empty product fails with --require-jobs for all products after printing created jobs';
    is $res, 1, 'non-zero return-code for an empty product with --all-products and --require-jobs';

    @job_mock_results = (PASSED, PASSED, SOFTFAILED);
    $job_controller_mock->mock(get_status => $mock_job_completion);
    $output = combined_from {
        $res = $schedule->run(@options, '--scenario-file', $scenario_file, '--all-products', '--json', 'async=1',
            'BUILD=0103');
    };
    $job_controller_mock->unmock('get_status');
    $data = decode_json($output);
    is $res, 0, 'zero return-code for asynchronous scheduling of all products';
    is_deeply [map { scalar @{$_->{job_ids}} } @{$data->{products}}], [1, 2],
      'asynchronous all-products scheduling waits for job IDs when monitoring';

    $output = combined_from {
        $res = $schedule->run(@basic_options, '--scenario-file', $scenario_file, '--all-products', '--json',
            'async=1', 'BUILD=0104');
    };
    $data = decode_json($output);
    is $res, 0, 'zero return-code for asynchronous scheduling of all products without monitoring';
    ok !exists $data->{products}[0]{job_ids}, 'asynchronous all-products scheduling without monitoring omits job IDs';

    my $no_jobs = $dir->child('no-jobs.yaml');
    $no_jobs->spurt(<<'EOF');
products:
  unmatched:
    distri: example
    version: '0'
    flavor: DVD
    arch: x86_64
job_templates:
  other:
    product: different-product
    settings:
      TEST: other
EOF
    combined_like {
        $res = $schedule->run(@options, '--scenario-file', $no_jobs, '--all-products', '--require-jobs');
    }
    qr/Scheduled product \d+ scheduled no jobs for product 'unmatched'/,
      'a product without matching templates fails with --require-jobs';
    is $res, 1, 'non-zero return-code for a product without matching templates';

    my $post_mock = Test::MockModule->new('OpenQA::CLI::schedule');
    my $orig_post = $post_mock->original('_post_isos');
    my $calls = 0;
    $post_mock->redefine(
        _post_isos => sub {
            my ($self, $client, $params) = @_;
            return ++$calls == 1 ? $orig_post->($self, $client, $params) : {error => 'Error: triggered failure'};
        });
    combined_like {
        $res = $schedule->run(@basic_options, '--scenario-file', $scenario_file, '--all-products', 'BUILD=0106');
    }
    qr/job has been created.*Error: triggered failure/s,
      'created jobs of earlier products are printed when a later product fails';
    is $res, 1, 'non-zero return-code when a product request fails during all-products scheduling';

    $calls = 0;
    $post_mock->redefine(
        _post_isos => sub {
            my ($self, $client, $params) = @_;
            return ++$calls == 1 ? $orig_post->($self, $client, $params) : undef;
        });
    combined_like {
        $res = $schedule->run(@basic_options, '--scenario-file', $scenario_file, '--all-products', 'BUILD=0107');
    }
    qr/sle-offline-x86_64-\*: 1 job has been created:/,
      'created jobs of earlier products are printed when a later product request returns no response';
    is $res, 1, 'non-zero return-code when a product request returns no response';
    $post_mock->unmock('_post_isos');

    my $wait_calls = 0;
    my $wait_mock = Test::MockModule->new('OpenQA::CLI::schedule');
    $wait_mock->redefine(
        _wait_for_jobs => sub {
            my ($self, $client, $poll_interval, $scheduled_product_id, $job_ids) = @_;
            return 1 if ++$wait_calls > 1;
            push @$job_ids, 999_999;
            return 0;
        });
    combined_like {
        $res = $schedule->run(@options, '--scenario-file', $scenario_file, '--all-products', 'async=1', 'BUILD=0108');
    }
    qr/sle-offline-x86_64-\*: 1 job has been created:/,
      'created jobs of completed products are printed when waiting for a later product fails';
    is $res, 1, 'non-zero return-code when waiting for a product fails during all-products scheduling';
    $wait_mock->unmock('_wait_for_jobs');
};

subtest 'api command preserves lowercase keys for routes expecting them' => sub {
    my $res;
    my $api = OpenQA::CLI::api->new;
    my @api_options = ('--apikey', 'ARTHURKEY01', '--apisecret', 'EXCALIBUR', '--host', $host);
    combined_like {
        $res = $api->run(@api_options, 'isos/job_stats', 'distri=example', 'version=0', 'flavor=DVD', 'arch=x86_64',
            'build=123')
    }
    qr/\{\}/s, 'response logged successfully because lower-case arguments were preserved';
    is $res, 0, 'zero return-code for successful api call with lower-case arguments';
};

done_testing();
