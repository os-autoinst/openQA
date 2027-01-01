#!/usr/bin/env perl

# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;

use DateTime;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use Test::Mojo;
use Test::Warnings qw(:all :report_warnings);
use Date::Format 'time2str';
use Mojo::Base -signatures;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::File qw(path);
use Mojo::IOLoop;
use Mojo::URL;
use Mojo::Util 'scope_guard';
use OpenQA::Test::TimeLimit '60';
use OpenQA::Test::Case;
use OpenQA::Test::Utils qw(prepare_clean_needles_dir prepare_default_needle wait_for);
use OpenQA::Client;
use OpenQA::Jobs::Constants;
use OpenQA::SeleniumTest;
use Module::Load::Conditional qw(can_load);

my $test_case = OpenQA::Test::Case->new;
my $schema_name = OpenQA::Test::Database::generate_schema_name;
my $schema = $test_case->init_data(
    schema_name => $schema_name,
    fixtures_glob =>
      '01-jobs.pl 02-workers.pl 03-users.pl 04-products.pl ui-18-tests-details/01-job_modules.pl 07-needles.pl'
);
my $jobs = $schema->resultset('Jobs');

# avoid enqueuing Minion jobs
my $jobs_mock = Test::MockModule->new('OpenQA::Schema::Result::Jobs');
$jobs_mock->noop(qw(enqueue_finalize_job_results enqueue_restart));

# prepare needles dir
my $needle_dir_fixture = $schema->resultset('NeedleDirs')->find(1);
my $needle_dir = prepare_clean_needles_dir;
prepare_default_needle($needle_dir);

sub prepare_database () {
    # set assigned_worker_id to test whether worker still displayed when job set to done
    # manually for Selenium test
    $jobs->find(99963)->update({assigned_worker_id => 1});

    # for the "investigation details test"
    my $ret = $jobs->find(99947)->duplicate;
    $jobs->find($ret->{99947}->{clone})->done(result => FAILED);

    # add a scheduled product
    my $scheduled_products = $schema->resultset('ScheduledProducts');
    my $scheduled_product_id = $scheduled_products->create(
        {
            distri => 'distri',
            flavor => 'dvd',
            build => '1234',
            settings => '{}'
        })->id;
    $jobs->find(99937)->update({scheduled_product_id => $scheduled_product_id});

    # store the needle dir's realpath within the database; that is what the lookup for the candidates menu is
    # expected to use
    $needle_dir_fixture->update({path => $needle_dir->realpath});

    my $assets = $schema->resultset('Assets');
    $assets->find({type => 'iso', name => 'openSUSE-13.1-DVD-i586-Build0091-Media.iso'})->update({size => 0});

    $schema->resultset('Needles')->create(
        {
            dir_id => 1,
            filename => 'inst-timezone.json',
            last_seen_module_id => 10,
            last_seen_time => time2str('%Y-%m-%d %H:%M:%S', time - 100000, 'UTC'),
            last_matched_module_id => 9,
            last_matched_time => time2str('%Y-%m-%d %H:%M:%S', time - 50000, 'UTC'),
            file_present => 1,
            t_created => time2str('%Y-%m-%d %H:%M:%S', time - 200000, 'UTC'),
            t_updated => time2str('%Y-%m-%d %H:%M:%S', time - 200000, 'UTC'),
        });
}

prepare_database;

driver_missing unless my $driver = call_driver;
my $baseurl = $driver->get_current_url;
sub current_tab () { $driver->find_element('.nav.nav-tabs .active')->get_text }

# returns the contents of the candidates combo box as hash (key: tag, value: array of needle names)
sub find_candidate_needles ($enabled_expected = 1) {
    # ensure the candidates menu is visible
    my $candidates_menu = wait_for_element(selector => '#candidatesMenu', is_displayed => 1);
    fail 'unable to locate candidates menu' and return {} unless $candidates_menu;
    is $candidates_menu->is_enabled, $enabled_expected, 'candidates menu is enabled/disabled';
    return {} unless $candidates_menu->is_enabled;

    $candidates_menu->click;

    # read the tags/needles from the HTML structure
    my @section_elements = $driver->find_elements('#needlediff_selector ul table');
    my %needles_by_tag;
    for my $section_element (@section_elements) {
        # find tag name
        my @tag_elements = $driver->find_child_elements($section_element, 'thead > tr');
        is scalar @tag_elements, 1, 'exactly one tag header present' . "\n";

        # find needle names
        my @needles;
        my @needle_elements = $driver->find_child_elements($section_element, 'tbody > tr');
        for my $needle_element (@needle_elements) {
            my @needle_parts = $driver->find_child_elements($needle_element, 'td');
            next unless @needle_parts;

            is scalar @needle_parts, 3, 'exactly three parts per needle present (percentage, name, diff buttons)';
            push @needles,
              OpenQA::Test::Case::trim_whitespace($needle_parts[0]->get_text()) . '%: '
              . OpenQA::Test::Case::trim_whitespace($needle_parts[1]->get_text());
        }

        $needles_by_tag{OpenQA::Test::Case::trim_whitespace($tag_elements[0]->get_text())} = \@needles;
    }

    # further assertions
    my $selected_needle_count = scalar @{$driver->find_elements('#needlediff_selector tr.selected')};
    ok $selected_needle_count <= 1, "at most one needle is selected at a time ($selected_needle_count selected)";

    # close the candidates menu again, return results
    $driver->find_element('#candidatesMenu')->click();
    return \%needles_by_tag;
}

$driver->find_element_by_link_text('Login')->click();
is $driver->find_element('#user-action a')->get_text(), 'Logged in as Demo', 'logged in as demo';

$driver->get('/tests/99937');
disable_bootstrap_animations;

subtest 'error handling when loading test modules' => sub {
    my $error = wait_for_element(selector => '#flash-messages .alert', is_displayed => 1);
    like $error->get_text, qr/malformed json.*details-broken.json/i, 'error message displayed';
    $error->child('.btn-close')->click;
};

subtest 'tab navigation via history' => sub {
    $driver->get('/tests');
    wait_for_element(selector => 'a[href="/tests/99982"]', description => 'job 99982 listed on tests page')->click();
    is current_tab, 'Details', 'starting on Details tab for completed job';
    $driver->find_element_by_link_text('Settings')->click();
    is current_tab, 'Settings', 'switched to settings tab';
    $driver->go_back();
    ok $driver->get_current_url =~ /\/tests$/, 'back to job list';
};

$driver->get('/tests/99937');

subtest 'show job modules execution time' => sub {
    wait_for_element(selector => '.component', description => 'job modules displayed');
    my $tds = $driver->find_elements('.component');
    my %modules_execution_time = (
        aplay => '2m 26s',
        consoletest_finish => '2m 44s',
        gnucash => '3m 7s',
        installer_timezone => '34s'
    );
    for my $td (@$tds) {
        my $module_name = $td->children('div')->[0]->get_text();
        is
          $td->children('span')->[0]->get_text(),
          $modules_execution_time{$module_name}, $module_name . ' execution time showed correctly'
          if $modules_execution_time{$module_name};
    }
};

subtest 'displaying audio result' => sub {
    my $aplay_step = wait_for_element(selector => '[href="#step/aplay/4"]', description => 'aplay step link displayed');
    $aplay_step->click;
    my $audio_element = wait_for_element selector => '#preview_container_in audio', desc => 'audio player shown';
    like $audio_element->get_attribute('src'), qr|/tests/99937/file/aplay-3\.wav$|, 'expected audio file referenced';
    $aplay_step->click;
};

subtest 'displaying image result with candidates' => sub {
    my $step_el = wait_for_element(selector => '[href="#step/bootloader/1"]');
    $step_el->click();
    my $needles = find_candidate_needles;
    is_deeply $needles, {'inst-bootmenu' => ['100%: bootmenu-dvd-12.3']}, 'correct tags displayed'
      or always_explain $needles;
    $step_el->click();
};

subtest 'displaying image result with deleted candidate' => sub {
    my $step_el = wait_for_element(selector => '[href="#step/installer_timezone/1"]');
    $step_el->click();
    my $needles = find_candidate_needles;
    my $inst_timezone_list = $needles->{'inst-timezone'} // [];
    is scalar @$inst_timezone_list, 1, 'exactly one candidate for inst-timezone';
    like $inst_timezone_list->[0], qr/inst-timezone\s+deleted/, 'inst-timezone has deleted badge';
    $step_el->click();
};

subtest 'displaying image result with present candidate' => sub {
    $driver->get('/tests/99946');
    my $step_el = wait_for_element(selector => '[href="#step/installer_timezone/1"]');
    $step_el->click();
    my $needles = find_candidate_needles;
    my $inst_timezone_list = $needles->{'inst-timezone'} // [];
    is scalar @$inst_timezone_list, 1, 'exactly one candidate for inst-timezone';
    like $inst_timezone_list->[0], qr/inst-timezone-text$/, 'inst-timezone-text candidate has no deleted badge';
    unlike $inst_timezone_list->[0], qr/deleted/, 'inst-timezone-text candidate does not have deleted badge';
    $driver->get('/tests/99937');
};

subtest 'preview container is sized to the step column' => sub {
    $driver->get('/tests/99946');
    wait_for_ajax(msg => 'test 99946 loaded');
    wait_for_element(selector => '[href="#step/installer_timezone/1"]')->click();
    wait_for_element(selector => '#preview_container_out', is_displayed => 1, desc => 'preview shown');
    my $geometry = $driver->execute_script(<<~'EOM');
        const pout = document.getElementById('preview_container_out');
        const pin = document.getElementById('preview_container_in');
        const cell = document.querySelector('.current_preview').closest('td');
        return [pout.getBoundingClientRect().width, cell.getBoundingClientRect().width, parseFloat(pin.style.left)];
    EOM
    my ($preview_width, $cell_width, $left) = @$geometry;
    ok $cell_width > 0, 'step column has a width';
    cmp_ok abs($preview_width - $cell_width), '<', 20, 'preview spans the step column width';
    ok $left < 0, 'preview content is placed left of the step column';
    $driver->get('/tests/99937');
};

sub serial_step_thumbnail ($step) {
    $driver->get('/tests/99937');
    return wait_for_element(selector => qq{[href="#step/sshfs/$step"]})->child('.resborder')->get_text;
}

subtest 'serial step thumbnail shows executed command' => sub {
    my $thumbnail = serial_step_thumbnail(2);
    is $thumbnail, 'ip a del 10.0.2.2/15 dev br1',
      'thumbnail box shows the command which was executed on the serial terminal';
    unlike $thumbnail, qr/Exit code/, 'thumbnail box does not show the exit code of the command';
    my $step_link = $driver->find_element('[href="#step/sshfs/2"]');
    $step_link->click;
    my $expanded = wait_for_element(selector => '#preview_container_in pre', is_displayed => 1);
    is scalar(grep { /ip a del/ } split /\n/, $expanded->get_text), 1, 'expanded detail lists the command once';
    $step_link->click;
};

subtest 'serial step thumbnail drops internal serial marker' => sub {
    is serial_step_thumbnail(7), 'sudo systemctl is-active guestregister',
      'thumbnail box shows the command without the internal SCRIPT_FINISHED marker';
};

subtest 'serial step thumbnail drops serial marker containing base64 slash substitute' => sub {
    is serial_step_thumbnail(9), 'sudo systemctl is-active guestregister',
      'thumbnail box shows the command without a marker containing a tilde';
};

subtest 'serial step thumbnail skips openQA script runner wrapper' => sub {
    my $thumbnail = serial_step_thumbnail(8);
    is $thumbnail, 'guestregister is active',
      'thumbnail box shows the serial output of a step whose command is openQA script boilerplate';
    unlike $thumbnail, qr{SCRIPT_FINISHED|/tmp/script}, 'thumbnail box neither shows the marker nor the wrapper';
};

subtest 'serial step thumbnail skips openQA script runner wrapper with base64 slash substitute' => sub {
    my $thumbnail = serial_step_thumbnail(10);
    is $thumbnail, 'guestregister is active',
      'thumbnail box shows the serial output of a step whose wrapper marker contains a tilde';
    unlike $thumbnail, qr{SCRIPT_FINISHED|/tmp/script}, 'thumbnail box neither shows the marker nor the wrapper';
};

subtest 'serial step thumbnail skips openQA script runner wrapper with no-marker prefix' => sub {
    my $thumbnail = serial_step_thumbnail(13);
    is $thumbnail, 'guestregister is active',
      'thumbnail box shows the serial output of a step whose wrapper carries the _OANM=1 prefix';
    unlike $thumbnail, qr{SCRIPT_FINISHED|/tmp/script}, 'thumbnail box neither shows the marker nor the wrapper';
};

subtest 'serial step thumbnail ignores command-like serial output line' => sub {
    is serial_step_thumbnail(11), '# Command: fake command',
      'thumbnail box shows serial output even when a result line starts with the command prefix';
};

subtest 'serial step thumbnail keeps command containing internal marker text' => sub {
    is serial_step_thumbnail(12), 'echo ok; echo SCRIPT_FINISHEDM98FO-$?- && echo done',
      'thumbnail box shows the full command when a marker-like sequence is not at the end';
};

subtest 'serial step thumbnail falls back to serial output' => sub {
    my $thumbnail = serial_step_thumbnail(6);
    my $expected = 'warning: virtio-net throughput degraded, the serial console buffered '
      . 'the transcript and the openQA marker was emitted la…';
    is $thumbnail, $expected,
      'thumbnail shows the serial output of a plain wait_serial step truncated to the preview limit';
};

subtest 'filtering' => sub {
    # load Selenium::Remote::WDKeys module or skip this test if not available
    return plan skip_all => 'Install Selenium::Remote::WDKeys to run this test'
      unless can_load(modules => {'Selenium::Remote::WDKeys' => undef,});

    # define test helper
    my $count_steps = sub {
        my ($result) = @_;
        return $driver->execute_script(qq{return \$('#results .result${result}:visible').length;});
    };
    my $count_headings = sub {
        return $driver->execute_script(q{return $('#results td[colspan="3"]:visible').length;});
    };

    # check initial state (no filters enabled)
    wait_for_element(
        selector => '#details-name-filter',
        is_displayed => 0,
        description => 'name filter initially not displayed'
    );
    wait_for_element(
        selector => '#details-only-failed-filter',
        is_displayed => 0,
        description => 'failed filter initially not displayed'
    );
    is $count_steps->('ok'), 6, 'number of passed steps without filter';
    is $count_steps->('failed'), 2, 'number of failed steps without filter';
    is $count_headings->(), 3, 'number of module headings without filter';

    # show filter form
    wait_for_element(selector => '#details-filter-toggle')->click();

    # enable name filter
    wait_for_element(
        selector => '#details-name-filter',
        is_displayed => 1,
        description => 'name filter displayed after opening the filter form'
    );
    $driver->find_element('#details-name-filter')->send_keys('er');
    is $count_steps->('ok'), 2, 'number of passed steps only with name filter';
    is $count_steps->('failed'), 1, 'number of failed steps only with name filter';
    is $count_headings->(), 0, 'no module headings shown when filter active';

    # enable failed filter
    wait_for_element(
        selector => '#details-only-failed-filter',
        is_displayed => 1,
        description => 'failed filter displayed after opening the filter form'
    );
    $driver->find_element('#details-only-failed-filter')->click();
    is $count_steps->('ok'), 0, 'number of passed steps with both filters';
    is $count_steps->('failed'), 1, 'number of failed steps with both filters';
    is $count_headings->(), 0, 'no module headings shown when filter active';

    # disable name filter
    $driver->find_element('#details-name-filter')->send_keys(
        Selenium::Remote::WDKeys->KEYS->{end},
        Selenium::Remote::WDKeys->KEYS->{backspace},
        Selenium::Remote::WDKeys->KEYS->{backspace},
    );
    is $count_steps->('ok'), 0, 'number of passed steps only with failed filter';
    is $count_steps->('failed'), 2, 'number of failed steps only with failed filter';
    is $count_headings->(), 0, 'no module headings shown when filter active';

    # disable failed filter
    $driver->find_element('#details-only-failed-filter')->click();
    is $count_steps->('ok'), 6, 'same number of passed steps as initial';
    is $count_steps->('failed'), 2, 'same number of failed steps as initial';
    is $count_headings->(), 3, 'module headings shown again';
};

subtest 'expand and collapse all rows' => sub {
    my $expand_all
      = wait_for_element(selector => '#expand-all-rows', description => 'expand-all-rows button displayed');
    ok $expand_all->is_displayed(), 'expand-all-rows button is displayed';
    my $collapse_all
      = wait_for_element(selector => '#collapse-all-rows', description => 'collapse-all-rows button displayed');
    ok $collapse_all->is_displayed(), 'collapse-all-rows button is displayed';

    my $expand_btns_count = $driver->execute_script(q{return $('button.logview_expand_btn').length;});
    ok $expand_btns_count > 0, "found $expand_btns_count expand buttons";

    my $expanded_count_init = $driver->execute_script(q{return $('#results td[mode="log"]').length;});
    is $expanded_count_init, 0, 'no rows expanded initially';

    $expand_all->click();

    my $expanded_count_after = $driver->execute_script(q{return $('#results td[mode="log"]').length;});
    is $expanded_count_after, $expand_btns_count, 'all rows are expanded';

    $collapse_all->click();

    my $expanded_count_final = $driver->execute_script(q{return $('#results td[mode="log"]').length;});
    is $expanded_count_final, 0, 'all rows are collapsed';
};

sub check_report_links ($failed_module, $failed_step, $container = undef) {
    my @report_links
      = $container
      ? $driver->find_child_elements($container, '.report')
      : $driver->find_elements('#preview_container_in .report');
    my @title = map { $_->get_attribute('title') } @report_links;
    is $title[0], 'Report product bug', 'product bug report URL available';
    is $title[1], 'Report kernel product bug', 'product bug report URL available';
    is $title[2], 'Report BCI image bug', 'product bug report URL available';
    is $title[3], 'Report test issue', 'test issue report URL available';
    my @url = map { $_->get_attribute('href') } @report_links;
    like $url[0], qr{bugzilla.*enter_bug.*tests%2F99937}, 'bugzilla link referencing current test';
    like $url[0], qr{in\+scenario\+%60opensuse-13\.1-DVD-i586-kde}, 'bugzilla link contains scenario marked verbatim';
    like $url[1], qr{bugzilla.*enter_bug}, 'kernel product bug uses bugzilla enter_bug';
    like $url[1], qr{[?&]product=openSUSE\+Distribution(?:&|$)}, 'kernel product bug sets product';
    like $url[1],
      qr{[?&]short_desc=%5BQE%5D%5BBuild\+0091%5D\+Kernel\+test\+fails\+in\+bootloader},
      'kernel short_desc correct';
    like $url[1], qr{[?&]comment=}, 'kernel product bug has comment template';
    like $url[2], qr{bugzilla.*enter_bug}, 'BCI bug enters bugzilla report';
    like $url[2], qr{[?&]product=(Public\+)?SUSE\+Linux\+Base\+Container}, 'BCI bug sets product';
    like $url[3], qr{progress.*new}, 'progress/redmine link for reporting test issues';
    like $url[3], qr{in\+scenario\+%60opensuse-13\.1-DVD-i586-kde}, 'progress/redmine link contains scenario';
    like $url[3],
      qr{in.*$failed_module.*$failed_module%2Fsteps%2F$failed_step},
      'progress/redmine link refers to right module/step';
}

subtest 'bug reporting' => sub {
    subtest 'screenshot' => sub {
        my @previews = $driver->find_elements('.links_a.current_preview');
        if (!@previews) {
            wait_for_element(selector => '[href="#step/bootloader/1"]')->click();
            wait_for_element(selector => '#preview_container_in .report', is_displayed => 1);
        }
        # note: image of bootloader step from previous test 'correct tags displayed' is still shown
        check_report_links(bootloader => 1);
        # close bootloader step preview so it will not hide other elements used by subsequent tests
        $driver->find_element('.links_a.current_preview')->click;
    };
};

subtest 'scheduled product shown' => sub {
    # still on test 99937
    my $scheduled_product_link = $driver->find_element('#scheduled-product-info > a');
    my $expected_scheduled_product_id = $schema->resultset('Jobs')->find(99937)->scheduled_product_id;
    is $scheduled_product_link->get_text(), 'distri-dvd-1234', 'scheduled product name';
    like
      $scheduled_product_link->get_attribute('href'),
      qr/\/admin\/productlog\?id=$expected_scheduled_product_id/,
      'scheduled product href';
    my $reschedule_link = $driver->find_element('#restart-scheduled-product');
    my $expected_params = qr/scheduled_product_clone_id=$expected_scheduled_product_id&TEST=kde/;
    like $reschedule_link->get_attribute('data-url'), $expected_params, 'reschedule link shown';
    $reschedule_link->click;
    $driver->accept_alert;
    wait_for_ajax msg => 'message for rescheduling';
    element_visible '#flash-messages .alert > span', qr/Scheduled product to clone settings from misses DISTRI/, undef,
      'error shown';
    $driver->get('/tests/99963');
    like
      $driver->find_element_by_id('scheduled-product-info')->get_text(),
      qr/job has not been created by posting an ISO.*but possibly the original job/,
      'scheduled product not present, clone';
    $driver->get('/tests/99926');
    like
      $driver->find_element_by_id('scheduled-product-info')->get_text(),
      qr/job has not been created by posting an ISO/,
      'scheduled product not present, no clone';
};

subtest 'reason and log details on incomplete jobs' => sub {
    # still on test 99926
    is current_tab, 'Details', 'starting on Details tab also for incomplete jobs';
    like $driver->find_element('#info_box')->get_text(), qr/Reason: just a test/, 'reason shown';
    wait_for_ajax(msg => 'test details tab for job 99926 loaded');
    my $log_element_path = '//*[@id="details"]//*[contains(@class, "embedded-logfile")][table]';
    my $log_element = $driver->find_element_by_xpath($log_element_path);
    like $log_element->get_attribute('data-src'), qr/autoinst-log.txt/, 'log file embedded';
    like $log_element->get_text(), qr/Crashed\?/, 'log contents loaded';
    $driver->find_element_by_link_text('Investigation')->click;
    wait_for_element(selector => 'table#investigation_status_entry', description => 'investigation status entry shown')
      ->text_like(qr/cannot provide hints/, 'investigation status content shown as table');
};

sub update_status (@args) {
    $driver->execute_script('window.enableStatusUpdates = true; updateStatus(); window.enableStatusUpdates = false;');
    wait_until @args, 10;
}

subtest 'running job' => sub {
    # assume there's a running job module
    my $job_modules = $schema->resultset('JobModules');
    $job_modules->search({job_id => 99963, name => 'glibc_i686'})->update({result => RUNNING});

    # assume the running job has no job modules so far (by temporarily assigning it to some other job which has
    # no modules)
    my $job_module_count = $job_modules->search({job_id => 99963})->update({job_id => 99961});

    # assume the text result in the aplay module is missing in the first place (happens in production if the result has
    # not been uploaded yet when the module data is loaded, see poo#102786)
    my $aplay_text_result = path($jobs->find(99963)->result_dir, 'aplay-1.txt');
    $aplay_text_result->remove if -e $aplay_text_result;

    $driver->get('/tests/99963');
    like current_tab, qr/live/i, 'live tab active by default';

    # avoid elements being replaced in the background, we later call updateStatus() manually to avoid wasting time
    # waiting for the periodic call anyways
    $driver->execute_script('window.enableStatusUpdates = false');

    subtest 'liveview loading animation is displayed' => sub {
        $driver->find_element_by_link_text('Details')->click();
        like current_tab, qr/details/i, 'switched to details tab';
        $driver->find_element_by_link_text('Live View')->click();
        like current_tab, qr/live/i, 'switched back to live tab';
        my $loading_element = $driver->find_element('#liveview-loading');
        ok $loading_element, 'liveview-loading element exists after tab switch';
        ok $loading_element->is_displayed(), 'liveview-loading is visible after tab switch';
    };
    subtest 'liveview loading animation hides after live view starts' => sub {
        my $loading_element = $driver->find_element('#liveview-loading');
        ok $loading_element->is_displayed(), 'liveview-loading is initially visible';
        # simulate the live view starting
        $driver->execute_script(
            q{
            var canvas = document.getElementById('livestream');
            var dataURL = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR4nGNgYAAAAAMAAWgmWQ0AAAAASUVORK5CYII=';
            loadCanvas(canvas, dataURL);
        }
        );
        wait_until sub {
            !$loading_element->is_displayed();
        }, 'liveview-loading is hidden after live view starts', 5;
        my $canvas = $driver->find_element('#livestream');
        ok $canvas->is_displayed(), 'livestream canvas is displayed';
        $driver->find_element_by_link_text('Details')->click();
        like current_tab, qr/details/i, 'switched to details tab';
        $driver->find_element_by_link_text('Live View')->click();
        like current_tab, qr/live/i, 'switched back to live tab';
        $loading_element = $driver->find_element('#liveview-loading');
        ok $loading_element, 'liveview-loading element exists after tab switch';
        ok !$loading_element->is_displayed(), 'liveview-loading is still hidden after tab switch';
    };

    subtest 'info panel contents' => sub {
        like
          $driver->find_element('#assigned-worker')->get_text,
          qr/[ \n]*Assigned worker:[ \n]*localhost:1[ \n]*/,
          'worker displayed when job running';
        like $driver->find_element('#assigned-worker a')->get_attribute('href'),
          qr{.*/admin/workers/1$}, 'link to worker correct';
        like
          $driver->find_element('#scenario-description')->get_text,
          qr/[ \n]*Simple kde test, before advanced_kde[ \n]*/,
          'scenario description is displayed';
    };
    subtest 'details tab with empty test module table' => sub {
        $driver->find_element_by_link_text('Details')->click;
        wait_for_ajax(msg => 'details tab rendered');
        my $test_modules_table = $driver->find_element_by_id('results');
        isnt $test_modules_table, undef, 'results table shown' or return undef;
        is scalar @{$driver->find_child_elements($test_modules_table, 'tbody tr')}, 0, 'no results shown so far';
    };
    subtest 'test module table is populated (without reload) when test modules become available' => sub {
        $job_modules->search({job_id => 99961})->update({job_id => 99963});
        update_status sub { scalar @{$driver->find_elements('#results .result')} >= 1 }, 'test modules shown';
        is $driver->find_element('#module_glibc_i686 .result')->get_text, RUNNING, 'glibc_i686 is running';
        is scalar @{$driver->find_elements('#results .result')},
          $job_module_count, "all $job_module_count job modules rendered";
    };
    subtest 'missing text results are attempted to be reloaded' => sub {
        my $step_detail_element = $driver->find_element('#module_aplay .links');
        ok $step_detail_element, 'step detail present' or return;
        like $step_detail_element->get_text, qr/Unable to read/, '"Unable to read" shown in the first place';
        # pretend the text result has been uploaded
        $aplay_text_result->spew('some text result');
        update_status sub {
            my $text = $driver->execute_script('return document.querySelector("#module_aplay .links")?.textContent');
            ($text !~ qr/Unable to read/) && ($step_detail_element = $driver->find_element('#module_aplay .links'));
        }, 'step detail shows no longer "Unable to read"';
        ok $step_detail_element, 'step detail still present' or return;
        like $step_detail_element->get_text, qr/some text result/, 'text result finally shown';
    };
};

subtest 'render bugref links in thumbnail text windows' => sub {
    $driver->get('/tests/99946');
    wait_for_ajax(msg => 'details tab for job 99946 loaded (2)');
    $driver->find_element('[title="Soft Failed"]')->click();
    wait_for_ajax(msg => 'preview container for softfailed step loaded');
    is
      $driver->find_element_by_id('preview_container_in')->get_text(),
      'Test bugref bsc#1234 https://fate.suse.com/321208',
      'bugref text correct';
    my @a = $driver->find_elements('#preview_container_in pre a', 'css');
    is +(shift @a)->get_attribute('href'), 'https://bugzilla.suse.com/show_bug.cgi?id=1234', 'bugref href correct';
    is +(shift @a)->get_attribute('href'), 'https://fate.suse.com/321208', 'regular href correct';
};

subtest 'number of restarts displayed (two times)' => sub {
    # still on 99946
    $driver->find_element_by_id('clones')->text_like(qr/\(restarted already 2 times\)/, 'restarted two times');
};

subtest 'render text results' => sub {
    # still on 99946

    # select a text result
    $driver->find_element('[title="Some text result from external parser"]')->click();
    like $driver->get_current_url(), qr/#step\/logpackages\/6/, 'url contains step';
    is
      $driver->find_element('.current_preview .resborder')->get_text(),
      'This is a dummy result to test rendering text results from external parsers.',
      'text result rendered correctly';

    # select another text result
    $driver->find_element('[title="Another text result from external parser"]')->click();
    like $driver->get_current_url(), qr/#step\/logpackages\/7/, 'url contains step';
    my @lines = split /\n/, $driver->find_element('.current_preview .resborder')->get_text();
    is scalar @lines, 11, 'correct number of lines';

    # unselecting text result
    $driver->find_element('[title="Another text result from external parser"]')->click();
    unlike $driver->get_current_url(), qr/#step/, 'step removed from url';

    # check whether other text results (not parser output) are unaffected
    $driver->find_element('[title="One more text result"]')->click();
    wait_for_ajax(msg => 'preview container for text result step loaded');
    is
      $driver->find_element_by_id('preview_container_in')->get_text(),
      "But this one doesn't come from parser so\nit should not be displayed in a special way.",
      'text results not from parser shown in ordinary preview container';
    # note: check whether the softfailure is unaffected is already done in subtest 'render bugref links in thumbnail
    # text windows'

    subtest 'external table' => sub {
        element_not_present('#external-table');
        $driver->find_element_by_link_text('External results')->click();
        wait_for_ajax(msg => 'external results tab for job 99946 loaded');
        my $external_table = $driver->find_element_by_id('external-table');
        is $external_table->is_displayed(), 1, 'external table visible after clicking its tab header';
        my @rows = $driver->find_child_elements($external_table, 'tr');
        is scalar @rows, 3, 'external table has 3 rows (heading and 2 results)';
        my $res1
          = 'logpackages Some text result from external parser This is a dummy result to test rendering text results from external parsers.';
        my $res2
          = qr/logpackages Another text result from external parser Another dummy result to test rendering text results from external parsers\..*/;
        is $rows[1]->get_text(), $res1, 'first result displayed';
        like $rows[2]->get_text(), $res2, 'second result displayed';

        $driver->find_element_by_id('external-only-failed-filter')->click();
        @rows = $driver->find_child_elements($external_table, 'tr');
        is scalar @rows, 2, 'passed results filtered out';
        is $rows[1]->get_text(), $res1, 'softfailure still displayed';
    };
};

subtest 'render log links from steps' => sub {
    $driver->find_element_by_link_text('Details')->click();
    for my $test ([1, 'text'], [2, 'screenshot']) {
        my ($step, $label) = @$test;
        subtest "step $step - $label" => sub {
            $driver->find_element(qq{[href="#step/bootloader/$step"]})->click();
            wait_for_ajax(msg => "step $step of bootloader test module loaded");
            my @log_link_elems
              = $driver->find_elements(
                q{//span[contains(@class, 'step_actions')]//i[contains(@class, 'fa-file-lines')]/../..}, 'xpath');
            my $link = $log_link_elems[0];
            is $link->get_attribute('title'), 'Jump to logfile', 'log link exists';
            like $link->get_attribute('href'),
              qr{/tests/99946/logfile\?filename=autoinst-log\.txt&search=.*step.*installation.*bootloader.*$step.*sl=1},
              'log href correct';

            $link->click;
            wait_for_ajax msg => 'log contents';
            my $sl = wait_for_element(selector => '.source-link', description => 'source link shown');
            like $driver->find_element('.embedded-logfile')->get_text,
              qr/ \[step:installation,bootloader,$step\].* called /, 'test';
            is $sl->get_attribute('href'),
              'https://example.org/fortest/blob/c0ffee/tests/installaton/bootloader.pm#L5', 'source link ok';
            $driver->go_back;
        };
    }
};

subtest 'render video link if frametime is available' => sub {
    $driver->find_element_by_link_text('Details')->click();
    wait_for_element(selector => '[href="#step/bootloader/1"]')->click();
    wait_for_ajax(msg => 'first step of bootloader test module loaded');
    my @links = $driver->find_elements('.step_actions .fa-file-video');
    is $#links, -1, 'no link without frametime';

    wait_for_element(selector => '[href="#step/bootloader/2"]')->click();
    wait_for_ajax(msg => 'second step of bootloader test module loaded');

    my @video_link_elems
      = $driver->find_elements(q{//span[contains(@class, 'step_actions')]//i[contains(@class, 'fa-file-video')]/../..},
        'xpath');
    my $link = $video_link_elems[0];
    is $link->get_attribute('title'), 'Jump to video', 'video link exists';
    like $link->get_attribute('href'), qr!/tests/99946/video\?filename=video\.ogv&t=0\.00,1\.00!, 'video href correct';
    $link->click();
    like
      $driver->find_element('video')->get_attribute('src'),
      qr!/tests/99946/file/video\.ogv#t=0!,
      'video src correct and starts on timestamp';
};

subtest 'arrow key navigation between steps' => sub {
    $driver->get_log('browser');
    $driver->get('/tests/99946');
    wait_for_ajax(msg => 'test 99946 loaded');
    $driver->find_element_by_link_text('Details')->click();
    wait_for_ajax(msg => 'details tab loaded');

    wait_for_element(selector => '[href="#step/bootloader/1"]')->click();
    wait_for_ajax(msg => 'first step of bootloader loaded');
    my $first_step_url = $driver->get_current_url();
    like $first_step_url, qr/#step\/bootloader\/1/, 'first step selected';

    $driver->execute_script(q{$(window).trigger($.Event('keydown', {key: 'ArrowRight'}))});
    wait_for_ajax(msg => 'arrow right pressed via jQuery');
    my $second_step_url = $driver->get_current_url();
    like $second_step_url, qr/#step\/bootloader\/2/, 'second step selected after right arrow';

    $driver->execute_script(q{$(window).trigger($.Event('keydown', {key: 'ArrowLeft'}))});
    wait_for_ajax(msg => 'arrow left pressed via jQuery');
    my $back_to_first_url = $driver->get_current_url();
    like $back_to_first_url, qr/#step\/bootloader\/1/, 'back to first step after left arrow';

    $driver->execute_script(q{$(window).trigger($.Event('keydown', {key: 'Escape'}))});
    wait_for_ajax(msg => 'escape pressed to close preview');
    ok javascript_console_has_no_warnings_or_errors, 'no JavaScript problems when navigating between steps';
};

subtest 'misc details: title, favicon, go back, go to source view, go to log view' => sub {
    $driver->get_log('browser');
    $driver->get('/tests/99946');
    wait_for_ajax(msg => 'test 99946 loaded');
    $driver->title_is('openQA: opensuse-13.1-DVD-i586-Build0091-textmode@32bit test results', 'tests/99946 followed');
    like $driver->find_element('link[rel=icon]')->get_attribute('href'),
      qr/logo-passed/, 'favicon is based on job result';
    wait_for_ajax(msg => 'test details tab for job 99946 loaded (1)');
    if (my @previews = $driver->find_elements('.current_preview')) {
        $previews[0]->click;    # uncoverable statement
    }
    $driver->find_element_by_link_text('installer_timezone')->click();
    like
      $driver->get_current_url(),
      qr{.*/tests/99946/modules/installer_timezone/steps/1/src$},
      'on src page for installer_timezone test';
    is @{$driver->find_elements('.ace_comment')}[0]->get_text, '#!/usr/bin/env perl', 'shebang rendered as comment';

    # load "Logs & Assets" tab contents directly because accessing the tab within the whole page in a straight forward
    # way lead to unstability (see poo#94060)
    $driver->get('/tests/99946/downloads_ajax');
    like $driver->find_element_by_id('asset-list')->get_text,
      qr/openSUSE-13.1-DVD-i586-Build0091-Media.iso \(0 Byte\)[\n|\s]+openSUSE-13.1-x86_64.hda \(does not exist\)/,
      'asset list';
    like $driver->find_element('#asset-list li:first-child a + a')->get_attribute('href'),
      qr{/admin/assets\?search=openSUSE-13\.1-DVD-i586-Build0091-Media\.iso},
      'link to asset table';
    $driver->find_element_by_link_text('autoinst-log.txt')->click;

    wait_for_ajax msg => 'log contents';
    my $colorful
      = wait_for_element(selector => '.embedded-logfile .ansi-blue-fg', description => 'colorful log line shown');
    like $colorful->get_text, qr/send(autotype|key)/, 'log is colorful';
    like $driver->find_element('.embedded-logfile')->get_text, qr{/usr/bin/qemu-kvm}, 'qemu-kvm is shown in log viewer';

    my $filter_box_top = sub {
        return $driver->execute_script(
            'return document.getElementById("filter-log-file").getBoundingClientRect().top;');
    };
    $driver->execute_script('document.querySelector(".embedded-logfile tr:last-child").scrollIntoView()');
    wait_until(sub { my $top = $filter_box_top->(); defined $top && $top >= 0 && $top < 100 },
        'filter box remains visible after scrolling down');
    $driver->execute_script('window.scrollTo(0, 0)');

    $driver->execute_script('window.location.hash = "line-1000"');
    wait_until(
        sub {
            return $driver->execute_script(<<~'EOM');
                const line = document.getElementById("line-1000").getBoundingClientRect();
                const toolbar = document.querySelector(".logfile-toolbar").getBoundingClientRect();
                return line.top >= toolbar.bottom - 1 && line.top < window.innerHeight;
            EOM
        },
        'line selected via hash is not hidden by the sticky toolbar'
    );
    $driver->execute_script('window.location.hash = ""; window.scrollTo(0, 0)');

    $driver->find_element('#filter-log-file')->send_keys('kate');
    wait_until(sub { $driver->find_element('#filter-info')->get_text =~ qr{Showing 3 / 1296 lines} },
        'Showing filter result info for substring');
    unlike $driver->find_element('.embedded-logfile')->get_text, qr{/usr/bin/qemu-kvm},
      'qemu-kvm is not shown when filtering for something else';
    $driver->find_element('#filter-log-file')->clear;
    wait_until(sub { $driver->find_element('#filter-info')->get_text eq '' }, 'Filter result info cleared');
    $driver->find_element('#filter-log-file')->send_keys('/kate-[12]/');
    wait_until(sub { $driver->find_element('#filter-info')->get_text =~ qr{Showing 2 / 1296 lines} },
        'Showing filter result info for regex');

    my $url = Mojo::URL->new($driver->execute_script('return document.location.toString()'));
    is $url->query->param('filename'), 'autoinst-log.txt', 'URL still contains filename after filtering';
    is $url->query->param('filter'), '/kate-[12]/', 'URL contains filter';
    is $url->fragment, undef, 'URL contains no fragment';
    wait_for_element
      selector => '#line-68 .line-current',
      is_displayed => 1,
      description => 'clicked line highlighted',
      trigger_function => sub () { $driver->find_element('#line-68 a')->click };
    $url = Mojo::URL->new($driver->execute_script('return document.location.toString()'));
    is $url->query->param('filename'), 'autoinst-log.txt', 'URL still contains filename after clicking on line number';
    is $url->query->param('filter'), '/kate-[12]/', 'URL still contains filter after clicking on line number';
    is $url->fragment, 'line-68', 'URL fragment points to clicked line';
    ok javascript_console_has_no_warnings_or_errors, 'no JavaScript problems on details and log views';
};

subtest 'logfile search mode' => sub {
    $driver->get_log('browser');
    $driver->get('/tests/99946/logfile?filename=autoinst-log.txt&search=kate');
    wait_for_ajax(msg => 'logfile with search query loaded');
    ok $driver->find_element_by_id('logfile-mode-search')->is_selected, 'search mode selected from URL';
    is $driver->find_element_by_id('filter-log-file')->get_value, 'kate', 'search query restored from URL';
    wait_until(sub { $driver->find_element('#filter-info')->get_text =~ qr{Highlighting 3 / 1296 lines} },
        'Highlighting search result info for substring');
    is scalar @{$driver->find_elements('.line-search-match')}, 3, 'all matching lines highlighted';
    like $driver->find_element('.embedded-logfile')->get_text, qr{/usr/bin/qemu-kvm},
      'non-matching lines are still shown in search mode';
    wait_until(
        sub {
            return $driver->execute_script(<<~'EOM');
                const line = document.querySelector(".line-search-match").getBoundingClientRect();
                const toolbar = document.querySelector(".logfile-toolbar").getBoundingClientRect();
                return line.top >= toolbar.bottom - 1 && line.top < window.innerHeight;
            EOM
        },
        'first search match is not hidden by the sticky toolbar'
    );

    my $url = Mojo::URL->new($driver->execute_script('return document.location.toString()'));
    is $url->query->param('filename'), 'autoinst-log.txt', 'URL still contains filename after searching';
    is $url->query->param('search'), 'kate', 'URL contains search query';
    is $url->query->param('filter'), undef, 'URL does not contain filter in search mode';

    $driver->find_element_by_id('logfile-mode-filter')->click;
    wait_until(sub { $driver->find_element('#filter-info')->get_text =~ qr{Showing 3 / 1296 lines} },
        'Showing filter result info after switching to filter mode');
    is scalar @{$driver->find_elements('.line-search-match')}, 0, 'no lines highlighted in filter mode';
    unlike $driver->find_element('.embedded-logfile')->get_text, qr{/usr/bin/qemu-kvm},
      'non-matching lines hidden in filter mode';
    $url = Mojo::URL->new($driver->execute_script('return document.location.toString()'));
    is $url->query->param('filter'), 'kate', 'URL contains filter query after switching mode';
    is $url->query->param('search'), undef, 'URL does not contain search in filter mode';

    $driver->find_element_by_id('logfile-mode-search')->click;
    wait_until(sub { $driver->find_element('#filter-info')->get_text =~ qr{Highlighting 3 / 1296 lines} },
        'Highlighting search result info after switching back to search mode');
    is scalar @{$driver->find_elements('.line-search-match')}, 3, 'matching lines highlighted again';
    like $driver->find_element('.embedded-logfile')->get_text, qr{/usr/bin/qemu-kvm},
      'non-matching lines shown again in search mode';

    $driver->find_element('#filter-log-file')->clear;
    $driver->find_element('#filter-log-file')->send_keys('ALARM');
    wait_until(sub { $driver->find_element('#filter-info')->get_text =~ qr{Highlighting 1 / 1296 lines} },
        'Highlighting search result info after typing a new query');
    is scalar @{$driver->find_elements('.line-search-match')}, 1, 'only the new matching line highlighted';
    wait_until(
        sub {
            return $driver->execute_script(<<~'EOM');
                const line = document.querySelector(".line-search-match").getBoundingClientRect();
                const toolbar = document.querySelector(".logfile-toolbar").getBoundingClientRect();
                return line.top >= toolbar.bottom - 1 && line.top < window.innerHeight;
            EOM
        },
        'new search match is scrolled into view'
    );
    $url = Mojo::URL->new($driver->execute_script('return document.location.toString()'));
    is $url->query->param('search'), 'ALARM', 'URL updated with new search query';
    ok javascript_console_has_no_warnings_or_errors, 'no JavaScript problems in logfile search mode';
};

subtest ansiToHtml => sub {
    my @links = ('https://bar/?x=%20&y=@;z=!#ab(c)', 'https://bar/', "https://bar/with'quote");
    my $text = qq{\e[34mfoo "$links[0]" <$links[1]> $links[2]\e[0m} =~ s/'/\\'/gr;
    my $html = $driver->execute_script(qq{return ansiToHtml('$text')});
    my @matched = $html =~ m/href="(.*?)"/g;
    is $matched[$_], $links[$_] =~ s/&/&amp;/gr, "linkify $_: $links[$_]" for (0 .. $#links);
};

my $t = Test::Mojo->new('OpenQA::WebAPI');

subtest 'infopanel class' => sub {
    $t->get_ok('/tests/99927')->status_is(200)
      ->element_exists('#info_box.card.border-info', 'scheduled job gets border-info');
    $t->get_ok('/tests/99963')->status_is(200)
      ->element_exists('#info_box.card.border-primary', 'running job gets border-primary');
    $t->get_ok('/tests/99936')->status_is(200)
      ->element_exists('#info_box.card.border-warning', 'softfailed job gets border-warning');
    $t->get_ok('/tests/99938')->status_is(200)
      ->element_exists('#info_box.card.border-danger', 'failed job gets border-danger');
    $t->get_ok('/tests/99937')->status_is(200)
      ->element_exists('#info_box.card.border-success', 'passed job gets border-success');
    $t->get_ok('/tests/99928')->status_is(200)
      ->element_exists('#info_box.card.border-info', 'blocked job gets border-info');
};

subtest 'immediate priority actions require admin and respect config' => sub {
    my $limits = $t->app->config->{misc_limits};
    my $orig_prio = $limits->{immediate_job_priority};
    my $cleanup = scope_guard sub {
        $limits->{immediate_job_priority} = $orig_prio;
        $t->get_ok('/logout');
    };

    $test_case->login($t, 'percival');
    $t->get_ok('/tests/99946')->status_is(200)
      ->element_exists('#restart-result', 'regular operator sees standard restart button')
      ->element_exists_not('#restart-result-now', 'non-admin operator does not see restart-now button');
    $t->get_ok('/tests/99927')->status_is(200)
      ->element_exists('.prio-down', 'regular operator sees incremental prio controls')
      ->element_exists_not('.prio-now', 'non-admin operator does not see prio-now button');

    $test_case->login($t, 'arthur');
    $t->get_ok('/tests/99946')->status_is(200)
      ->element_exists('#restart-result-now[href*="prio=-1"]', 'admin sees restart-now')
      ->element_exists('#restart-result-now[href*="preserve_higher_prio=1"]', 'restart-now preserves prio');
    $t->get_ok('/tests/99927')->status_is(200)->element_exists('.prio-now', 'admin sees prio-now button');

    $limits->{immediate_job_priority} = 10;
    $t->get_ok('/tests/99946')->status_is(200)
      ->element_exists('#restart-result-now[href*="prio=10"]', 'restart-now uses custom prio')
      ->element_exists('#restart-result-now[href*="preserve_higher_prio=1"]', 'custom restart-now preserves prio');
    $t->get_ok('/tests/99927')->status_is(200)
      ->element_exists('.prio-now[onclick*="10"]', 'prio-now passes custom configured prio');

    $limits->{immediate_job_priority} = undef;
    $t->get_ok('/tests/99946')->status_is(200)
      ->element_exists_not('#restart-result-now', 'restart-now hidden when disabled');
    $t->get_ok('/tests/99927')->status_is(200)->element_exists_not('.prio-now', 'prio-now hidden when disabled');
};

subtest 'GRU dependency shown in infopanel' => sub {
    my $job = $jobs->find(99927);
    $job->update({state => SCHEDULED, result => NONE});

    my $task = $schema->resultset('GruTasks')->create(
        {
            taskname => 'git_clone',
            args => {},
            run_at => DateTime->now(),
            priority => 0,
        });
    my $gru_dep = $schema->resultset('GruDependencies')->create(
        {
            job_id => $job->id,
            gru_task_id => $task->id,
        });

    $driver->get('/tests/' . $job->id);
    wait_for_ajax msg => 'job with GRU dependency loaded';

    my $gru_task_id = $gru_dep->gru_task_id;

    subtest 'operator sees link and it works' => sub {
        ok my $link = $driver->find_element_by_link_text("id: $gru_task_id, name: git_clone"), 'found link';
        like $link->get_attribute('href'), qr{minion/jobs\?note=gru_id_$gru_task_id&task=git_clone},
          'link to minion job shown';
    };

    subtest 'guest user sees no link' => sub {
        $driver->get('/logout');
        wait_for_ajax msg => 'job with GRU dependency loaded';
        $driver->get('/tests/' . $job->id);
        wait_for_ajax msg => 'job with GRU dependency loaded';

        my $txt = $driver->find_element('#info_box')->get_text;
        like $txt, qr{State: .*, waiting for background tasks \(id: $gru_task_id, name: git_clone\)},
          'The infobox is properly formatted';

        my $links = $driver->find_elements('#info_box a[href*="/minion/jobs"]');
        is scalar(@{$links}), 0, 'Expect 0 link to minion jobs as guest';
    };
};

subtest 'dependency graph is rendered' => sub {
    $schema->resultset('JobDependencies')->create({parent_job_id => 99937, child_job_id => 99938, dependency => 1});
    $driver->get('/tests/99938');
    wait_for_ajax(msg => 'job with dependencies loaded');
    $driver->find_element_by_id('nav-item-for-dependencies')->click;
    wait_for_element(selector => '#dependencygraph g.node', desc => 'dependency graph nodes rendered');
    cmp_ok scalar @{$driver->find_elements('#dependencygraph g.node', 'css')}, '>=', 2,
      'both jobs shown in the dependency graph';
    ok javascript_console_has_no_warnings_or_errors, 'no JavaScript problems on the dependencies tab';
};

subtest 'scheduled job' => sub {
    $t->get_ok('/tests/99927/infopanel_ajax')->status_is(200);
    $t->content_like(qr/scheduled.*, created.*\d\d\d\d-\d\d-\d\d \d\d:\d\d:\d\d/s, 'creation date displayed');
};


subtest 'route to latest' => sub {
    $t->get_ok('/tests/latest?distri=opensuse&version=13.1&flavor=DVD&arch=x86_64&test=kde&machine=64bit')
      ->status_is(200);
    my $dom = $t->tx->res->dom;
    my $header = $dom->at('#info_box .card-header a');
    is $header->text, '99963', 'link shows correct test';
    is $header->{href}, '/tests/99963', 'latest link shows tests/99963';
    my $details_url = $dom->at('#details')->{'data-src'};
    is $details_url, '/tests/99963/details_ajax', 'URL for loading details via AJAX points to correct test';
    $t->get_ok($details_url)->status_is(200);
    is $t->tx->res->json->{modules}->[0]->{name}, 'isosize', 'correct first module';
    $t->get_ok('/tests/latest?flavor=DVD&arch=x86_64&test=kde')->status_is(200);
    $header = $t->tx->res->dom->at('#info_box .card-header a');
    is $header->{href}, '/tests/99963', '... as long as it is unique';
    $t->get_ok('/tests/latest?version=13.1')->status_is(200);
    $header = $t->tx->res->dom->at('#info_box .card-header a');
    is $header->{href}, '/tests/99982', 'returns highest job nr of ambiguous group';
    $t->get_ok('/tests/latest?test=kde&machine=32bit')->status_is(200);
    $dom = $t->tx->res->dom;
    $header = $dom->at('#info_box .card-header a');
    is $header->{href}, '/tests/99937', 'also filter on machine';
    my $job_groups_links = $dom->find('.navbar .dropdown a + ul.dropdown-menu a');
    my ($job_group_text, $build_text) = $job_groups_links->map('text')->each;
    my ($job_group_href, $build_href) = $job_groups_links->map('attr', 'href')->each;
    is $job_group_text, 'opensuse (current)', 'link to current job group overview';
    is $build_text, ' Build 0091', 'link to test overview';
    is $job_group_href, '/group_overview/1001', 'href to current job group overview';
    like $build_href, qr/distri=opensuse/, 'href to test overview';
    like $build_href, qr/groupid=1001/, 'href to test overview';
    like $build_href, qr/version=13.1/, 'href to test overview';
    like $build_href, qr/build=0091/, 'href to test overview';
    $jobs->find(99963)->update({result => FAILED, state => DONE});
    $jobs->find(99962)->update({result => PASSED, state => DONE});
    $t->get_ok('/tests/latest?test=kde&machine=64bit')->status_is(200);
    is $t->tx->res->dom->at('#info_box .card-header a')->{href}, '/tests/99963', 'returns latest job';
    $t->get_ok('/tests/latest?test=kde&machine=64bit&result=failed')->status_is(200);
    is $t->tx->res->dom->at('#info_box .card-header a')->{href}, '/tests/99963', 'returns latest failed job';
    $t->get_ok('/tests/latest?test=kde&machine=64bit&result=passed')->status_is(200);
    is $t->tx->res->dom->at('#info_box .card-header a')->{href}, '/tests/99962',
      'returns latest passed job (skipping newer failed one)';
    $t->get_ok('/tests/latest?test=kde&machine=64bit&result=parallel_failed')->status_is(404);
    $t->get_ok('/tests/latest?test=foobar')->status_is(404);
};

# create 2 additional needle files for this particular test; fixtures are deleted in other tests
my $ntext = <<'EOM';
{
  "area": [
    {
      "type": "match",
      "height": 42,
      "ypos": 444,
      "width": 131,
      "xpos": 381
    }
  ],
  "tags": [
      "sudo-passwordprompt",
      "some-other-tag"
  ]
}
EOM
$needle_dir->child("$_.json")->spew($ntext) for qw(sudo-passwordprompt-lxde sudo-passwordprompt);

sub test_with_error ($needle_to_modify, $error, $tags, $expect, $test_name, $invalid = 0) {
    # modify the fixture test data: parse JSON -> modify -> write JSON
    if (defined $needle_to_modify || defined $tags) {
        my $details_file = path('t/data/openqa/testresults/00099/'
              . '00099946-opensuse-13.1-DVD-i586-Build0091-textmode/details-yast2_lan.json');
        my $details = decode_json($details_file->slurp);
        my $detail = $details->[0];
        $detail->{needles}->[$needle_to_modify]->{error} = $error if defined $needle_to_modify && defined $error;
        $detail->{tags} = $tags;
        push @$details, {} if $invalid;
        $details_file->spew(encode_json($details));
    }

    # check whether candidates are displayed as expected
    my $random_number = int rand 100000;
    my $step = $invalid ? 5 : 1;
    $driver->get("/tests/99946?prevent_caching=$random_number#step/yast2_lan/$step");
    wait_for_ajax(msg => 'step of yast2_lan test module loaded');
    return undef if $invalid;
    my $candidates = find_candidate_needles($tags ? @$tags > 0 : 1);
    is_deeply $candidates, $expect, $test_name // 'candidates displayed as expected' or always_explain $candidates;
}

subtest 'test candidate list' => sub {
    test_with_error(undef, undef, [], {}, 'no tags at all');

    my %expected_candidates = (
        'this-tag-does-not-exist' => [],
        'sudo-passwordprompt' => ['63%: sudo-passwordprompt-lxde', '52%: sudo-passwordprompt'],
    );
    my @tags = sort keys %expected_candidates;
    test_with_error(undef, undef, \@tags, \%expected_candidates, '63%, 52%');
    # notes:
    # - some-other-tag is not in the list because the fixture test isn't looking for it
    # - this-tag-does-not-exist is in the list because the test is looking for it, even though
    #   no needle with the tag actually exists

    $expected_candidates{'sudo-passwordprompt'} = ['68%: sudo-passwordprompt-lxde', '52%: sudo-passwordprompt'];
    test_with_error(1, 0.1, \@tags, \%expected_candidates, '68%, 52%');

    $expected_candidates{'sudo-passwordprompt'} = ['100%: sudo-passwordprompt-lxde', '52%: sudo-passwordprompt'];
    test_with_error(1, 0, \@tags, \%expected_candidates, '100%, 52%');

    $expected_candidates{'sudo-passwordprompt'} = ['100%: sudo-passwordprompt', '100%: sudo-passwordprompt-lxde'];
    test_with_error(0, 0, \@tags, \%expected_candidates, '100%, 100%');

    subtest 'navigation via shift+arrow keys' => sub {
        my $selected_label = sub {
            return $driver->execute_script(
                q{const row = document.querySelector('#needlediff_selector tbody tr.selected');
                  return row ? row.dataset.label : null;}
            );
        };
        my $labels
          = $driver->execute_script(
            q{return Array.from(document.querySelectorAll('#needlediff_selector tbody tr')).map(r => r.dataset.label);}
          );
        cmp_ok scalar @$labels, '>=', 2, 'at least two needle candidates present';
        $driver->execute_script(q{document.querySelectorAll('#needlediff_selector tbody tr')[0].click();});
        is $selected_label->(), $labels->[0], 'first candidate selected after clicking it';
        $driver->execute_script(
            "window.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowDown', shiftKey: true}));");
        is $selected_label->(), $labels->[1], 'shift+arrow down selects the next candidate';
        is $driver->find_element_by_id('current_needle_label')->get_text, $labels->[1],
          'label shows the newly selected candidate';
        $driver->execute_script(
            "window.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowUp', shiftKey: true}));");
        is $selected_label->(), $labels->[0], 'shift+arrow up selects the previous candidate again';
    };

    # modify fixture tests to look for some-other-tag as well, needles should now appear twice
    %expected_candidates = (
        'sudo-passwordprompt' => $expected_candidates{'sudo-passwordprompt'},
        'some-other-tag' => $expected_candidates{'sudo-passwordprompt'},
    );
    test_with_error(0, 0, ['sudo-passwordprompt', 'some-other-tag'],
        \%expected_candidates, 'needles appear twice, each time under different tag');

    subtest 'no tags present' => sub {
        my $needle_file = path('t/data/openqa/share/tests/opensuse/needles/sudo-passwordprompt.json');
        my %area = (xpos => 200, ypos => 200, width => 384, height => 217, type => 'match', match => 99);
        my %needle = (area => [\%area], properties => [], tags => undef);
        $needle_file->spew(encode_json(\%needle));
        %expected_candidates = ('tags unknown' => ['100%: sudo-passwordprompt']);
        test_with_error(0, 0, undef, \%expected_candidates, 'candidates with unknown tags');
    };

    subtest 'unsupported result present' => sub {
        test_with_error(0, 0, undef, undef, 'invalid result', 1);
        my $step_details = wait_for_element selector => '#preview_container_in', description => 'step details shown';
        like $step_details->get_text, qr/can not display/, 'info about unsupported result';
    };

    my $random_number = int rand 100000;
    $driver->get("/tests/99946?prevent_caching=$random_number#step/installer_timezone/1");
    wait_for_ajax(msg => 'step of installer_timezone test module loaded');
    my $checks = 0;
    wait_for_element(
        selector => '#needlediff_selector .show-needle-info',
        is_displayed => 1,
        trigger_function => sub () {
            # open the candidates menu at the beginning and try clicking again after 50 checks (so after around 5 s)
            # note: Opening the menu is retried because it is not working reliably (see poo#164745). Trying to open
            #       after every 2nd attempt (as introduced in a134be8) is also not reliable as the 2nd click might
            #       accidentally close the menu again if it shows up after all (see poo#196829). So we now give the
            #       menu around 5 seconds to show up. If it hasn't shown up then, it is most likely also not going to
            #       show up anymore and we can try clicking again.
            return if ($checks++ % 50) != 0;
            wait_for_element(selector => '#candidatesMenu', is_displayed => 1)->click;
        })->click;
    like
      wait_for_element(selector => '.needle-info-table', description => 'needle info table shown')->get_text(),
      qr/Last match.*T.*Last seen.*T.*/s,
      'last match and last seen shown',
      ;
    $driver->find_element('#needlediff_selector .show-needle-info')->click();
    wait_until_element_gone('.needle-info-table');
    $driver->find_element('#candidatesMenu')->click();
};

# set job 99963 to done via API to tests whether worker is still displayed then
my $app = $t->app;
$t->ua(
    OpenQA::Client->new(apikey => '1234567890ABCDEF', apisecret => '1234567890ABCDEF')->ioloop(Mojo::IOLoop->singleton)
);
$t->app($app);
my $post
  = $t->post_ok($baseurl . 'api/v1/jobs/99963/set_done', form => {result => FAILED})->status_is(200, 'set job as done');
always_explain $t->tx->res->body unless $t->success;

$t->get_ok($baseurl . 'tests/99963')->status_is(200);
my @worker_text = $t->tx->res->dom->find('#assigned-worker')->map('all_text')->each;
like $worker_text[0], qr/[ \n]*Assigned worker:[ \n]*localhost:1[ \n]*/, 'worker still displayed when job set to done';
my @scenario_description = $t->tx->res->dom->find('#scenario-description')->map('all_text')->each;
like $scenario_description[0],
  qr/[ \n]*Simple kde test, before advanced_kde[ \n]*/,
  'scenario description is displayed';

# now test the details of a job with nearly no settings which should yield no
# warnings
$t->get_ok('/tests/80000')->status_is(200);

subtest 'test module flags are displayed correctly' => sub {
    # for this job we have exactly each flag set once, so check that not to rely on the order of the test modules
    $driver->get('/tests/99764');
    wait_for_ajax(msg => 'details tab for job 99764 loaded');
    my $flags = $driver->find_elements(q{//div[@class='flags']/i[(starts-with(@class, 'flag fa-solid fa-'))]}, 'xpath');
    is scalar(@{$flags}), 4, 'Expect 4 flags in the job 99764';

    my $flag = $driver->find_element(q{//div[@class='flags']/i[@class='flag fa-solid fa-minus']}, 'xpath');
    ok $flag, 'Ignore failure flag is displayed for test modules which are not important, neither fatal';
    is
      $flag->get_attribute('title'),
      'Ignore failure: failure or soft failure of this test does not impact overall job result',
      'Description of Ignore failure flag is correct';

    $flag = $driver->find_element(q{//div[@class='flags']/i[@class='flag fa-solid fa-rotate-left']}, 'xpath');
    ok $flag, 'Always rollback flag is displayed correctly';
    is
      $flag->get_attribute('title'),
      'Always rollback: revert to the last milestone snapshot even if test module is successful',
      'Description of always_rollback flag is correct';

    $flag = $driver->find_element(q{//div[@class='flags']/i[@class='flag fa-solid fa-anchor']}, 'xpath');
    ok $flag, 'Milestone flag is displayed correctly';
    is
      $flag->get_attribute('title'),
      'Milestone: snapshot the state after this test for restoring',
      'Description of milestone flag is correct';

    $flag = $driver->find_element(q{//div[@class='flags']/i[@class='flag fa-solid fa-plug']}, 'xpath');
    ok $flag, 'Fatal flag is displayed correctly';
    is
      $flag->get_attribute('title'),
      'Fatal: testsuite is aborted if this test fails',
      'Description of fatal flag is correct';

    $flag = $driver->find_element(q{//div[@class='flags']/i[@class='flag fa fa-play']}, 'xpath');
    ok $flag, 'Always run flag is displayed correctly';
    is
      $flag->get_attribute('title'),
      'Always run: test module is executed even if a previous test module failed with fatal',
      'Description of always_run flag is correct';
};

subtest 'number of restarts displayed (zero times)' => sub {
    $driver->get('/tests/99947');
    $driver->find_element_by_id('clones')->text_unlike(qr/restarted/, 'not restarted');
};

subtest 'helper functions of investigation tab' => sub {
    is $driver->execute_script('return githashToLink("foobar")'), undef, 'null returned for invalid value';

    my $value = '9b8aaf060 Containers: Inc…\n stat1\n stat2\na54a4bb34 Remove select…\n stat3\n stat4\n';
    my @expected_links = (
        {link => '<a href="test/9b8aaf060">9b8aaf060</a>', msg => 'Containers: Inc…', stat => [' stat1', ' stat2']},
        {link => '<a href="test/a54a4bb34">a54a4bb34</a>', msg => 'Remove select…', stat => [' stat3', ' stat4']},
    );
    my $links = $driver->execute_script(qq{return githashToLink("$value", 'test/')});
    is_deeply $links, \@expected_links, 'links returned for valid value' or always_explain $links;

    $value = '9b8aaf060 Containers: Inc…\n stat1\n stat2\na54a4bb34Remove select…\n stat3\n stat4\n';
    $links = $driver->execute_script(qq{return githashToLink("$value", 'test/')});
    is_deeply $links, undef, 'null returned as second line is invalid' or always_explain $links;

    my $html = sub ($msg, $repo) {
        $driver->execute_script(
'const d = document.createElement("div"); d.appendChild(createCommitMessageLink(arguments[0], arguments[1]));'
              . 'return d.innerHTML;',
            $msg, $repo
        );
    };
    is $html->('Fix <b>foo</b> (#42)', 'https://github.com/o/r/commit/'),
      'Fix &lt;b&gt;foo&lt;/b&gt; (<a href="https://github.com/o/r/pull/42">#42</a>)',
      'pull request linked and message escaped for GitHub';
    like $html->('Fix foo (#42)', 'https://gitea.example.com/o/r/commit/'),
      qr{href="https://gitea.example.com/o/r/pulls/42"},
      'pull request linked for Gitea';
    like $html->('Fix foo (#42)', 'https://src.opensuse.org/o/r/commit/'),
      qr{href="https://src.opensuse.org/o/r/pulls/42"},
      'pull request linked for src.opensuse.org';
    is $html->('Fix foo (#42)', 'https://gitlab.com/o/r/commit/'), 'Fix foo (#42)', 'no link for GitLab';
    is $html->('Fix foo (#42)', 'https://github.example.com/o/r/commit/'), 'Fix foo (#42)', 'no link for unknown host';
    is $html->('Fix foo (#42)', 'https://github.com/o/r/'), 'Fix foo (#42)', 'no link for unexpected URL';
    is $html->('Fix foo (#42)', 'undefined'), 'Fix foo (#42)', 'no link without repository URL';
    is $html->('Fix foo', 'https://github.com/o/r/commit/'), 'Fix foo', 'message without pull request unchanged';

    is_deeply $driver->execute_script(
        'return sortDiffLines(arguments[0]);',
        [qw(-b-1-1.x -grub2-2.12-2.1.x +grub2-2.12-1.1.x +a-1-1.x odd)]
      ),
      [qw(+a-1-1.x -b-1-1.x -grub2-2.12-2.1.x +grub2-2.12-1.1.x odd)],
      'sorted by package name, "-" before "+"'
      or always_explain $driver->execute_script('return sortDiffLines(arguments[0]);',
        [qw(-b-1-1.x -grub2-2.12-2.1.x +grub2-2.12-1.1.x +a-1-1.x odd)]);
    is_deeply $driver->execute_script(
        'return sortDiffLines(arguments[0]);',
        [q{-   "B" : 1,}, q{+   "B" : 2,}, q{-   "A" : 1,}]
      ),
      [q{-   "A" : 1,}, q{-   "B" : 1,}, q{+   "B" : 2,}],
      'settings sorted by key';

    my $line = sub ($sign, @parts) {
        {sign => $sign, parts => [map { ref $_ ? $_ : ['', $_] } @parts]}
    };
    my $groups = sub (@lines) { $driver->execute_script('return diffLineGroups(arguments[0]);', [@lines]) };
    is_deeply $groups->('-C-1-1.x', '-D-1-1.x', '+D-2-1.x'),
      [
        [$line->('-', 'C-1-1.x')],
        [$line->('-', 'D-', [changed => '1'], '-1.x'), $line->('+', 'D-', [changed => '2'], '-1.x')]
      ],
      'lines are paired by key, an unmatched line before the pair does not shift it'
      or always_explain $groups->('-C-1-1.x', '-D-1-1.x', '+D-2-1.x');
    is_deeply $groups->('-a-1-1.x.z', '+a-1-1.x'),
      [[$line->('-', 'a-1-1.x', [missing => '.z']), $line->('+', 'a-1-1.x')]],
      'token without counterpart is missing';
    is_deeply $groups->('-a-1-1.x', '+a-1-1.x.y.z'),
      [[$line->('-', 'a-1-1.x'), $line->('+', 'a-1-1.x', [missing => '.y.z'])]], 'missing tokens in new line';
    is_deeply $groups->('-a-1-1', '+a-2-1'),
      [[$line->('-', 'a-', [changed => '1'], '-1'), $line->('+', 'a-', [changed => '2'], '-1')]],
      'similar line just above the threshold is paired';
    is_deeply $groups->('-a-12-1', '+a-34-5'), [[$line->('-', 'a-12-1')], [$line->('+', 'a-34-5')]],
      'dissimilar line just below the threshold is not paired';
    is_deeply $groups->('-k-1-1', '-k-2-1', '+k-3-1'),
      [
        [$line->('-', 'k-', [changed => '1'], '-1'), $line->('+', 'k-', [changed => '3'], '-1')],
        [$line->('-', 'k-2-1')]
      ],
      'unequal runs of the same key leave the rest unpaired';
    is_deeply $groups->('plain'), [[$line->('', 'plain')]], 'other lines are a group of one';

    is $driver->execute_script(
        'const d = document.createElement("div"); d.appendChild(renderDiffGroups(arguments[0])); return d.innerHTML;',
        [
            [
                {sign => '-', parts => [['', 'a-'], ['changed', '40'], ['', '-1.x'], ['missing', '.z']]},
                {sign => '+', parts => [['', 'a-<b>'], ['changed', '37'], ['', '-1.x']]}
            ],
            [{sign => '', parts => [['', 'plain <i>&']]}]]
      ),
      '<span class="diff-line diff-del">-a-<b class="diff-changed">40</b>-1.x<i class="diff-missing">.z</i></span>'
      . '<span class="diff-line diff-add">+a-&lt;b&gt;<b class="diff-changed">37</b>-1.x</span>'
      . '<span class="diff-line">plain &lt;i&gt;&amp;</span>',
      'groups rendered as lines with marked tokens and escaped text';

    my $render = sub ($response) {
        $driver->execute_script(
            'const el = document.createElement("div"); renderInvestigationTab.call({panelElement: el}, arguments[0]);'
              . 'const pres = [...el.querySelectorAll("pre")];'
              . 'return [pres.map(p => p.querySelectorAll(".diff-line").length), el.querySelectorAll("tbody tr").length,'
              . ' el.querySelectorAll("a").length, pres.map(p => p.textContent)];',
            $response
        );
    };
    my $diff = join "\n", '-single', (map { ("-p$_-1-1", "+p$_-1-2") } 1 .. 6);
    my $res = $render->({diff_x => $diff, other => '-x'});
    is_deeply [@$res[0 .. 2]], [[11, 2, 0], 2, 1],
      'line limit does not split a pair, "Show more" has the rest, other values stay text'
      or always_explain $res;
    $res = $render->({diff_x => "-a-1-1\n+b-1-1", diff_y => 'Diff of packages not available'});
    is_deeply $res->[3], ['-a-1-1+b-1-1', 'Diff of packages not available'], 'diff lines rendered as marked lines'
      or always_explain $res;
};

subtest 'additional investigation notes provided on new failed' => sub {
    # still on 99947
    wait_for_ajax(msg => 'details tab for job 99947 loaded to test investigation');
    $driver->find_element('#clones a')->click;    # navigates to 99982
    $driver->find_element_by_link_text('Investigation')->click;
    wait_for_element(selector => '#investigation_status_entry', description => 'investigation status entry shown')
      ->text_like(qr/No result dir/, 'investigation status content shown as table');
};

subtest 'number of restarts displayed (one time)' => sub {
    $driver->find_element_by_id('clones')->text_like(qr/\(restarted already 1 time\)/, 'restarted one time');
};

subtest 'alert box shown if not already on first bad' => sub {
    $driver->get('/tests/99940');
    wait_for_ajax(msg => 'details tab for job 99940 loaded to test investigation');
    $driver->find_element_by_link_text('Investigation')->click;
    wait_for_element(
        selector => q{//div[@class='alert alert-info']},
        method => 'xpath',
        description => 'alert box shown'
    )->text_like(qr/Investigate the first bad test directly: 99938/);

    $driver->find_element_by_xpath(q{//div[@class='alert alert-info']/a[@class='alert-link']})->click;
    wait_for_ajax(msg => 'details tab for job 99938 loaded to test investigation');
    wait_for_element(selector => '#investigation_status_entry', description => 'investigation status entry shown')
      ->text_like(qr/error\nNo previous job in this scenario, cannot provide hints/,
        'linked to investigation tab directly');
    is $driver->find_element_by_id('investigation')->get_attribute('data-testgiturl'), undef,
      'no repository URL set if unknown';
    $driver->find_element_by_xpath(q{//div[@class='tab-content']})
      ->text_unlike(qr/Investigate the first bad test/, 'no alert shown for first bad itself');
};

subtest 'archived icon' => sub {
    $t->get_ok('/tests/99947/infopanel_ajax')->status_is(200);
    is $t->tx->res->dom->find('#job-archived-badge')->size, 0, 'archived icon not shown by default';
    $jobs->find(99947)->update({archived => 1});
    $t->get_ok('/tests/99947/infopanel_ajax')->status_is(200);
    is $t->tx->res->dom->find('#job-archived-badge')->size, 1, 'archived icon shown if job is archived';
};

subtest 'test duration' => sub {
    my $start = DateTime->new(
        year => 2021,
        month => 9,
        day => 14,
        hour => 15,
        minute => 0,
        second => 0,
        nanosecond => 0,
        time_zone => 'UTC',
    );
    my $end = DateTime->new(
        year => 2021,
        month => 9,
        day => 16,
        hour => 17,
        minute => 30,
        second => 0,
        nanosecond => 0,
        time_zone => 'UTC',
    );
    my $duration = $t->app->format_time_duration($end - $start);
    like $duration, qr/2 days 02:30 hours/, 'duration formatted';
};

subtest 'strict scenario toggle on investigation tab' => sub {
    my $job = $jobs->find(99940);
    $job->settings->create({key => 'SUBMISSION_ID', value => 'abc'});
    $job->discard_changes;

    $driver->get('/tests/99940');
    wait_for_ajax msg => 'details tab for job 99940 loaded';
    $driver->find_element_by_link_text('Investigation')->click;
    wait_for_element selector => '#investigation_status_entry', desc => 'investigation tab contents loaded';

    my $toggle = wait_for_element selector => '#investigation_strict', desc => 'strict toggle present';
    ok $toggle->is_selected, 'strict scenario checkbox is checked by default';

    $toggle->click;
    wait_for_url qr/investigation_strict=0/, 'URL reflects the non-strict view';
    ok !$toggle->is_selected, 'strict scenario checkbox is unchecked';
    wait_for_element selector => '#investigation_status_entry', desc => 'investigation tab contents re-loaded';

    $toggle->click;
    wait_for { $driver->get_current_url !~ qr/investigation_strict/ } 'investigation reloaded after enabling strict';
    unlike $driver->get_current_url, qr/investigation_strict/, 'URL does not contain investigation_strict anymore';
    ok $toggle->is_selected, 'strict scenario checkbox is checked';
};

subtest 'render log links from steps when viewing via route to latest' => sub {
    $jobs->find(99982)->delete;
    $jobs->find(99947)->delete;
    $driver->get('/tests/latest?test=textmode&machine=32bit');
    wait_for_ajax(msg => 'test latest loaded');
    $driver->find_element_by_link_text('Details')->click();
    wait_for_ajax(msg => 'details tab loaded');

    my $step = 1;
    $driver->find_element(qq{[href="#step/bootloader/$step"]})->click();
    wait_for_ajax(msg => "step $step of bootloader test module loaded");
    my @log_link_elems
      = $driver->find_elements(q{//span[contains(@class, 'step_actions')]//i[contains(@class, 'fa-file-lines')]/../..},
        'xpath');
    my $link = $log_link_elems[0];
    is $link->get_attribute('title'), 'Jump to logfile', 'log link exists';
    like $link->get_attribute('href'),
      qr{/tests/99946/logfile\?filename=autoinst-log\.txt&search=.*step.*installation.*bootloader.*$step.*sl=1},
      'log href points to 99946 instead of latest';

    $link->click;
    wait_for_ajax msg => 'log contents';
    wait_for_element(
        selector => '.embedded-logfile',
        like => qr/ \[step:installation,bootloader,$step\].* called /,
        description => 'log file view loaded successfully'
    );
    $driver->get('/tests/99946');
    wait_for_ajax(msg => 'test 99946 loaded');
};

subtest 'investigation tab is available on passed and force_result jobs' => sub {
    $driver->get('/tests/99937');
    wait_for_ajax msg => 'details tab for passed job 99937 loaded';
    my $inv_tab = wait_for_element
      selector => '#nav-item-for-investigation',
      desc => 'investigation tab nav present for passed job';
    ok $inv_tab->is_displayed, 'investigation tab visible for passed job';
    $driver->find_element_by_link_text('Investigation')->click;
    wait_for_element selector => '#investigation_status_entry', desc => 'investigation content loaded for passed job';

    $schema->resultset('Comments')
      ->create({job_id => 99938, user_id => 1, text => 'label:force_result:passed:bsc#1234'});
    $driver->get('/tests/99938');
    wait_for_ajax msg => 'details tab for force_result job 99938 loaded';
    my $force_tab = wait_for_element
      selector => '#nav-item-for-investigation',
      desc => 'investigation tab nav present for force_result job';
    ok $force_tab->is_displayed, 'investigation tab visible for force_result job';
    $driver->find_element_by_link_text('Investigation')->click;
    wait_for_element
      selector => '#investigation_status_entry',
      desc => 'investigation content loaded for force_result job';
};

kill_driver();
done_testing();
