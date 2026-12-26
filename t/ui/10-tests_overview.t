# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use Test::Most;
use Mojo::Base -signatures;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../external/os-autoinst-common/lib";
use Date::Format 'time2str';
use Test::Mojo;
use Test::Warnings ':report_warnings';
use OpenQA::Test::TimeLimit '25';
use OpenQA::Test::Case;
use OpenQA::SeleniumTest;
use OpenQA::Jobs::Constants;
use OpenQA::JobDependencies::Constants qw(PARALLEL);

my $test_case = OpenQA::Test::Case->new;
my $schema_name = OpenQA::Test::Database::generate_schema_name;
my $schema = $test_case->init_data(
    schema_name => $schema_name,
    fixtures_glob => '01-jobs.pl 02-workers.pl 04-products.pl 05-job_modules.pl 06-job_dependencies.pl'
);
my $jobs = $schema->resultset('Jobs');
my $comments = $schema->resultset('Comments');

sub prepare_database () {
    my $bugs = $schema->resultset('Bugs');

    $comments->create(
        {
            text => 'bsc#111111 Python > Perl',
            user_id => 1,
            job_id => 99937,
        });

    $comments->create(
        {
            text => 'bsc#222222 D > Perl',
            user_id => 1,
            job_id => 99946,
        });

    $comments->create(
        {
            text => 'bsc#222222 C++ > D',
            user_id => 1,
            job_id => 99946,
        });

    $bugs->create(
        {
            bugid => 'bsc#111111',
            refreshed => 1,
            open => 0,
        });

    # add a job result on another machine type to test rendering
    my $new = $jobs->find(99963)->to_hash->{settings};
    $new->{MACHINE} = 'uefi';
    $new->{_GROUP} = 'opensuse';
    $jobs->create_from_settings($new);

    # another one with default to have a unambiguous "preferred" machine type
    $new->{TEST} = 'kde+workarounds';
    $new->{MACHINE} = '64bit';
    $jobs->create_from_settings($new);

    # add a previous job to 99937 (opensuse-13.1-DVD-i586-kde@32bit)
    # (for subtest 'filtering does not reveal old jobs')
    $jobs->create(
        {
            id => 99920,
            group_id => 1001,
            priority => 50,
            result => OpenQA::Jobs::Constants::FAILED,
            state => OpenQA::Jobs::Constants::DONE,
            TEST => 'kde',
            VERSION => '13.1',
            BUILD => '0091',
            ARCH => 'i586',
            MACHINE => '32bit',
            DISTRI => 'opensuse',
            FLAVOR => 'DVD',
            t_finished => time2str('%Y-%m-%d %H:%M:%S', time - 36000, 'UTC'),
            t_started => time2str('%Y-%m-%d %H:%M:%S', time - 72000, 'UTC'),
            t_created => time2str('%Y-%m-%d %H:%M:%S', time - 72000, 'UTC'),
            modules => [
                {
                    script => 'tests/foo/bar.pm',
                    category => 'foo',
                    name => 'bar',
                    result => 'failed',
                },
            ],
        });
    $jobs->find(99946)->update({result => OpenQA::Jobs::Constants::FAILED});

    # add job for testing job template name
    my $job_hash = {
        id => 99990,
        group_id => 1002,
        priority => 30,
        result => OpenQA::Jobs::Constants::FAILED,
        state => OpenQA::Jobs::Constants::DONE,
        TEST => 'kde_variant',
        VERSION => '13.1',
        BUILD => '0091',
        ARCH => 'x86_64',
        MACHINE => '64bit',
        DISTRI => 'opensuse',
        FLAVOR => 'DVD',
        t_finished => time2str('%Y-%m-%d %H:%M:%S', time - 36000, 'UTC'),
        t_started => time2str('%Y-%m-%d %H:%M:%S', time - 72000, 'UTC'),
        t_created => time2str('%Y-%m-%d %H:%M:%S', time - 72000, 'UTC'),
        settings => [{key => 'JOB_TEMPLATE_NAME', value => 'kde_variant'}, {key => 'TEST_SUITE_NAME', value => 'kde'}],
    };
    $jobs->create($job_hash);
}

prepare_database;

driver_missing unless my $driver = call_driver;
disable_bootstrap_animations;

$driver->title_is('openQA', 'on main page');
my $baseurl = $driver->get_current_url();

# Test initial state of checkboxes and applying changes
$driver->get($baseurl . 'tests/overview?distri=opensuse&version=Factory&build=0048&todo=1&result=passed');
$driver->find_element('#filter-panel .card-header')->click();
$driver->find_element_by_id('filter-todo')->click();
$driver->find_element_by_id('filter-passed')->click();
$driver->find_element_by_id('filter-failed')->click();
apply_filter('failed');    # failed selected, passed and todo unselected
$driver->find_element_by_id('res_DVD_x86_64_doc');
my @filtered_out = $driver->find_elements('#res_DVD_x86_64_kde', 'css');
is scalar @filtered_out, 0, 'result filter correctly applied';

# Test whether all URL parameter are passed correctly
my $url = $baseurl . 'tests/overview?';
my $empty_params = 'arch=&flavor=&machine=&test=&modules=&module_re=&group_glob=&not_group_glob=&comment=&';
my $escaped_params = 'distri=opensuse&build=0091&version=Staging%3AI&groupid=1001';
my $url_with_escaped_parameters = $url . $empty_params . $escaped_params;
$driver->get($url_with_escaped_parameters);
$driver->find_element('#filter-panel .card-header')->click();
$driver->find_element('#filter-form button[type="submit"]')->click();
my $url_after_filter = $url . $escaped_params;
my $desc = 'escaped URL parameters are passed correctly';
wait_until sub { $driver->get_current_url eq $url_after_filter }, $desc, 10;
is $driver->get_current_url, $url_after_filter, $desc;

# Test failed module info async update
$driver->get($baseurl . 'tests/overview?distri=opensuse&version=13.1&build=0091&groupid=1001');
my $fmod = $driver->find_elements('.failedmodule', 'css')->[1];
$driver->mouse_move_to_location(element => $fmod, xoffset => 8, yoffset => 8);
wait_for_ajax;
like $driver->find_elements('.failedmodule', 'css')->[1]->get_attribute('href'),
  qr/\/kate\/1$/, 'ajax update failed module step';

my @descriptions = $driver->find_elements('td.name a', 'css');
is scalar @descriptions, 2, 'only test suites with description content are shown as links';
$descriptions[0]->click();
is wait_for_element(selector => '.popover-header')->get_text, 'kde', 'description popover shows content';

# Test bug status
my @closed_bugs = $driver->find_elements('#bug-99937 .bug_closed', 'css');
is scalar @closed_bugs, 1, 'closed bug correctly shown';

my @open_bugs = $driver->find_elements('#bug-99946 .label_bug', 'css');
@closed_bugs = $driver->find_elements('#bug-99946 .bug_closed', 'css');
is scalar @open_bugs, 1, 'open bug correctly shown, and only once despite the 2 comments';
is scalar @closed_bugs, 0, 'open bug not shown as closed bug';

sub check_build_0091_defaults () {
    wait_for_element selector => '#flavor_DVD_arch_i586', is_displayed => 1, like => qr/i586/;
    wait_for_element selector => '#flavor_DVD_arch_x86_64', is_displayed => 1, like => qr/x86_64/;
    wait_for_element selector => '#flavor_GNOME-Live_arch_i686', is_displayed => 1, like => qr/i686/;
    wait_for_element selector => '#flavor_NET_arch_x86_64', is_displayed => 1, like => qr/x86_64/;
}

subtest 'stacking of parallel children' => sub {
    $driver->get($baseurl . 'tests/overview?groupid=1001&distri=opensuse&version=13.1&build=0091');
    element_visible '#res-99963', undef, undef, 'parallel child not collapsed if parent not present (different group)';
    $driver->get($baseurl . 'tests/overview?build=0091&distri=opensuse&version=13.1');
    element_visible '#res-99963', undef, undef, 'parallel child not collapsed if in other table (different flavor)';
    element_not_present '.toggle-parallel-children', 'parallel parent has not toggle icon';
    $jobs->find(99961)->update({FLAVOR => 'DVD', TEST => 'some-parallel-parent'});
    $driver->refresh;
    my $toggle_button = wait_for_element(selector => '.toggle-parallel-children', is_displayed => 1);
    ok $toggle_button, 'toggle button present' or return;
    element_visible '#res-99963', undef, undef, 'parallel child expanded if parent in same table';
    element_visible '#res-99937', undef, undef, 'job from other architecture expanded as well';
    $toggle_button->click;
    element_hidden '#res-99963', 'parallel child collapsed after clicking stacking icon';
    element_hidden '#res-99937', 'job from other architecture collapsed as well';
    $toggle_button->click;
    element_visible '#res-99963', undef, undef, 'parallel child expanded again';
    element_visible '#res-99937', undef, undef, 'job from other architecture expanded again as well';
    my $collapse_all_button = wait_for_element(selector => '.collapse-all-button', is_displayed => 1);
    ok $collapse_all_button, 'collapse all button present' or return;
    $collapse_all_button->click;
    element_hidden '#res-99963', 'parallel child collapsed after clicking "Collapse all" button';
    $jobs->find(99963)->update({state => DONE, result => SOFTFAILED});
    $driver->refresh;
    element_hidden '#res-99963', 'parallel child collapse by default if one of OK_RESULTS';
    my %dep = (parent_job_id => 99764, child_job_id => 99982, dependency => PARALLEL);
    my $another_dependency = $schema->resultset('JobDependencies')->create(\%dep);
    $driver->refresh;
    $another_dependency->delete;
    $collapse_all_button = wait_for_element(selector => '.collapse-all-button', is_displayed => 1);
    my $expand_all_button = wait_for_element(selector => '.expand-all-button', is_displayed => 1);
    return unless $collapse_all_button && $expand_all_button;
    element_hidden '#res-99937', 'job 99937 hidden in the first place';
    element_visible '#res-99982', undef, undef, 'job 99982 shown in the first place';
    $expand_all_button->click;
    element_visible '#res-99937', undef, undef, 'job 99937 expanded via expand all button';
    element_visible '#res-99982', undef, undef, 'job 99982 stays expanded';
    $collapse_all_button->click;
    element_hidden '#res-99937', 'job 99937 collapsed via collapse all button';
    element_hidden '#res-99982', 'job 99982 collapsed via collapse all button';
};

subtest 'stacking of cyclic parallel jobs' => sub {
    my %cycle = (parent_job_id => 99963, child_job_id => 99961, dependency => PARALLEL);
    my $cycle = $schema->resultset('JobDependencies')->create(\%cycle);
    $jobs->find(99963)->update({state => RUNNING, result => NONE});
    $driver->refresh;
    $cycle->delete;
    my $toggle_button = wait_for_element(selector => '.toggle-parallel-children');
    ok $toggle_button, 'toggle button present despite cycle (first job takes role of parent)' or return;
    element_visible '#res-99961', undef, undef, 'all parallel jobs expanded (1)';
    element_visible '#res-99963', undef, undef, 'all parallel jobs expanded (2)';
    element_visible '#res-99937', undef, undef, 'job from other architecture expanded as well (1)';
    $toggle_button->click;
    my $find_parent = 'return document.getElementsByClassName("parallel-parent")[0].dataset.parallelParents';
    my $parent_id = $driver->execute_script($find_parent);
    note "job taking role of parent: $parent_id";
    element_hidden($parent_id eq '99963' ? '#res-99961' : '#res-99963'), 'child job collapsed after expanding (1)';
};

$jobs->find(99961)->update({FLAVOR => 'NET', TEST => 'kde'});

sub apply_filter ($filter) {
    # submit the filter form and wait via a single XPath query until the page has been reloaded with the filter present
    # note: Using a single selector (instead of a selector and then querying the element text/visibility) avoids
    #       possible race conditions where querying the element text/visibility would run into an error because the
    #       element got stale.
    $driver->find_element('#filter-panel button[type="submit"]')->click();
    my $s = qq{//*[\@id='filter-panel']/*[\@class='card-header']/span[text()='current: $filter']};
    wait_for_element(selector => $s, method => 'xpath', desc => "filter '$filter' visible on form header");
}

subtest 'filtering by architecture' => sub {
    $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091');

    subtest 'by default, all archs for all flavors present' => sub {
        check_build_0091_defaults;
    };

    subtest 'filter for specific archs' => sub {
        $driver->find_element('#filter-panel .card-header')->click();
        $driver->find_element('#filter-arch')->send_keys('i586,i686');
        apply_filter('i586,i686');

        element_visible('#flavor_DVD_arch_i586', qr/i586/);
        element_not_present('#flavor_DVD_arch_x86_64');
        element_visible('#flavor_GNOME-Live_arch_i686', qr/i686/);
        element_not_present('#flavor_NET_arch_x86_64');
    };
};

subtest 'filtering by flavor' => sub {
    $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091');

    subtest 'by default, all flavors present' => sub {
        check_build_0091_defaults;
    };

    subtest 'filter for specific flavors' => sub {
        $driver->find_element('#filter-panel .card-header')->click();
        $driver->find_element('#filter-flavor')->send_keys('DVD');
        apply_filter('DVD');
        like $driver->get_current_url, qr/flavor=DVD/, 'url contains single flavor';
        element_visible('#flavor_DVD_arch_i586', qr/i586/);
        element_visible('#flavor_DVD_arch_x86_64', qr/x86_64/);
        element_not_present('#flavor_GNOME-Live_arch_i686');
        element_not_present('#flavor_NET_arch_x86_64');
        $driver->find_element('#filter-panel .card-header')->click();
        $driver->find_element('#filter-flavor')->send_keys(',NET');
        apply_filter('DVD,NET');
        like $driver->get_current_url, qr/flavor=DVD.*NET/, 'url contains both flavors';
        element_visible('#flavor_DVD_arch_i586', qr/i586/);
        element_visible('#flavor_DVD_arch_x86_64', qr/x86_64/);
        element_not_present('#flavor_GNOME-Live_arch_i686');
        element_visible('#flavor_NET_arch_x86_64');
    };

    subtest 'options from url are carried over to the form' => sub {
        $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091&flavor=DVD%2CNET');
        like $driver->find_element('#filter-flavor')->get_attribute('value'), qr/DVD,NET/,
          'comma-separated flavor options from the URL are present in the form';
        element_visible('#flavor_DVD_arch_i586', qr/i586/);
        element_visible('#flavor_DVD_arch_x86_64', qr/x86_64/);
        element_not_present('#flavor_GNOME-Live_arch_i686');
        element_visible('#flavor_NET_arch_x86_64');
        $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091&flavor=DVD&flavor=NET');
        like $driver->find_element('#filter-flavor')->get_attribute('value'), qr/DVD,NET/,
          'multiple flavor options from the URL are present in the form';
        element_visible('#flavor_DVD_arch_i586', qr/i586/);
        element_visible('#flavor_DVD_arch_x86_64', qr/x86_64/);
        element_not_present('#flavor_GNOME-Live_arch_i686');
        element_visible('#flavor_NET_arch_x86_64');
    }
};

sub check_textmode_test ($test_row) {
    wait_for_element selector => '#flavor_DVD_arch_i586', like => qr/i586/;
    my @job_rows = map {
        my $text = $_->get_text;
        $text =~ s/\s+\d+\b//g;    # strip restart counter
        $text;
    } @{$driver->find_elements('#content tbody tr')};
    is_deeply \@job_rows, [$test_row], 'only the textmode job is present' or always_explain \@job_rows;
}

subtest 'filtering by test' => sub {

    subtest 'request for specific test' => sub {
        $driver->get('/tests/overview?test=textmode');
        check_textmode_test 'textmode';
        like
          OpenQA::Test::Case::trim_whitespace($driver->find_element('#summary .card-header')->get_text()),
          qr/Overall Summary of opensuse 13\.1 build 0092/,
          'summary states "opensuse 13.1" although no explicit search params',
          ;
    };

    $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091');
    subtest 'by default, all tests present' => sub { check_build_0091_defaults };
    subtest 'filter for specific test' => sub {
        $driver->find_element('#filter-panel .card-header')->click();
        $driver->find_element('#filter-test')->send_keys('textmode');
        apply_filter 'textmode';
        check_textmode_test 'textmode zypper_up';
    };
};

subtest 'empty flavor value does not result in all jobs being loaded (regression test)' => sub {
    $driver->get('/tests/overview?test=textmode&flavor=');
    like
      OpenQA::Test::Case::trim_whitespace($driver->find_element('#summary .card-header')->get_text()),
      qr/Overall Summary of opensuse 13\.1 build 0092/,
      'summary states "opensuse 13.1" although no explicit search params',
      ;
};

subtest 'filtering by distri' => sub {
    subtest 'no distri filter yields everything' => sub {
        $driver->get('/tests/overview?version=13.1&build=0091');
        check_build_0091_defaults;
    };

    subtest 'distri filters are ORed' => sub {
        $driver->get('/tests/overview?distri=foo&distri=opensuse&distri=bar&version=13.1&build=0091');
        check_build_0091_defaults;
        is
          OpenQA::Test::Case::trim_whitespace($driver->find_element('#summary .card-header strong')->get_text()),
          'foo/opensuse/bar 13.1',
          'filter also visible in summary';
        my $form_inputs = $driver->find_elements('#filter-form input');
        my @distris = grep { $_->get_attribute('name') eq 'distri' && $_->get_attribute('hidden') } @$form_inputs;
        is scalar(@distris), 3, 'Got expected number of distri form fields';
    };

    subtest 'everything filtered out' => sub {
        $driver->get('/tests/overview?distri=foo&distri=bar&version=13.1&build=0091');
        element_not_present('#flavor_DVD_arch_i586');
        element_not_present('#flavor_DVD_arch_x86_64');
        element_not_present('#flavor_GNOME-Live_arch_i686');
        element_not_present('#flavor_NET_arch_x86_64');
    };
};

subtest 'filtering does not reveal old jobs' => sub {
    $driver->get('/tests/overview?arch=&result=failed&distri=opensuse&version=13.1&build=0091&groupid=1001');
    is $driver->find_element('#summary .text-bg-danger')->get_text(), '1', 'filtering for failures gives only one job';
    is scalar @{$driver->find_elements('#res-99946')}, 1, 'textmode job still shown';
    is scalar @{$driver->find_elements('#res-99920')}, 0, 'and old kde job not revealed';

    $driver->get('/tests/overview?arch=&failed_modules=zypper_up&distri=opensuse&version=13.1&build=0091&groupid=1001');
    is $driver->find_element('#summary .text-bg-danger')->get_text(),
      '1', 'filtering for failed modules works for latest job';
    is scalar @{$driver->find_elements('#res-99946')}, 1, 'textmode job matches failed modules filter';

    $driver->get('/tests/overview?arch=&failed_modules=bar&distri=opensuse&version=13.1&build=0091&groupid=1001');
    is scalar @{$driver->find_elements('#summary .text-bg-danger')}, 0,
      'filtering for failed modules does not reveal old job';
};

subtest 'filtering by module' => sub {
    my $module = 'kate';
    my $JOB_ICON_SELECTOR = 'td[id^="res_DVD_"]';
    my $query_all_job_ids_sorted
      = qq|return Array.from(document.querySelectorAll('[name^="jobid_td"')).map(e => e.attributes.name.value).sort()|;
    my $result = 'failed';

    subtest 'jobs containing the module with any result are present' => sub {
        my $number_of_found_jobs = 3;
        $driver->get("/tests/overview?arch=&distri=opensuse&modules=$module");
        my @jobs = $driver->find_elements($JOB_ICON_SELECTOR);
        # Assert that all the jobs with the specified module are shown in the results
        is scalar @jobs, $number_of_found_jobs, qq{$number_of_found_jobs jobs with "$module" module found};
        element_visible('#res_DVD_i586_kde');
        element_visible('#res_DVD_x86_64_kde');
        element_visible('#res_DVD_x86_64_doc');
    };

    subtest 'jobs containing the module with the specified result are present' => sub {
        my $number_of_found_jobs = 1;
        $driver->get("/tests/overview?arch=&distri=opensuse&modules=$module&modules_result=$result");
        my @jobs = $driver->find_elements($JOB_ICON_SELECTOR);
        # Assert that all the jobs with the specified module and result are shown in the results
        is scalar @jobs, $number_of_found_jobs, qq{$number_of_found_jobs jobs with "$module" module found};
        element_visible('#res_DVD_i586_kde');
    };
    subtest 'jobs containing all the modules with the specified result are present' => sub {
        my $number_of_found_jobs = 4;
        $driver->get("/tests/overview?arch=&distri=opensuse&modules_result=$result");
        my @jobs = $driver->find_elements($JOB_ICON_SELECTOR);
        # Assert that all the jobs with the specified result are shown in the results
        is scalar @jobs, $number_of_found_jobs,
          qq{$number_of_found_jobs jobs where modules with "$result" result found};
        element_visible('#res_DVD_i586_kde');
        element_visible('#res_DVD_x86_64_kde');
        element_visible('#res_DVD_i586_textmode');
        element_visible('#res_DVD_x86_64_doc');
    };
    my $modules = 'kate,zypper_up';
    subtest 'jobs containing all the modules separated by comma are present' => sub {
        my $number_of_found_jobs = 2;
        $driver->get("/tests/overview?arch=&distri=opensuse&modules=$modules&modules_result=$result");
        my @jobs = $driver->find_elements($JOB_ICON_SELECTOR);
        # Assert that all the jobs with the specified modules and result are shown in the results
        is scalar @jobs, $number_of_found_jobs, qq{$number_of_found_jobs jobs with "$modules" modules found};
        element_visible('#res_DVD_i586_kde');
        element_visible('#res_DVD_i586_textmode');
    };
    subtest 'combining module result and test result filters' => sub {
        $driver->get("/tests/overview?result=$result&modules_result=$result");
        my $jobs = $driver->execute_script($query_all_job_ids_sorted);
        is_deeply $jobs, [qw(jobid_td_99938 jobid_td_99946)], 'expected jobs present';
    };

    subtest 'module filter is populated in the form and clear filter button resets it' => sub {
        $driver->get("/tests/overview?arch=&distri=opensuse&modules=$module");
        is element_prop('modules'), $module, 'module filter is populated in form';
        wait_for_element(
            selector => qq{//*[\@id='filter-panel']/*[\@class='card-header']/span[text()='current: $module']},
            method => 'xpath',
            desc => "module filter '$module' visible on form header",
        );
        $driver->find_element('#filter-panel .card-header')->click();
        $driver->find_element_by_id('filter-reset-button')->click();
        wait_until sub { $driver->get_current_url !~ /modules=$module/ },
          'clear filter button removes module filter from URL', 10;
        like $driver->get_current_url, qr/distri=opensuse/, 'clear filter button keeps page context parameters in URL';
        is element_prop_by_selector('#filter-panel .card-header span', 'textContent'),
          'no filter present, click to toggle filter form',
          'clear filter button resets filter form header text';
    };

    subtest 'clear filter button updates chosen module result filter' => sub {
        $driver->get('/tests/overview');
        wait_for_ajax;
        $driver->find_element('#filter-panel .card-header')->click();
        my $filter_input
          = wait_for_element(selector => '#modules_result_chosen input', description => 'chosen module result filter');
        $filter_input->click();
        $filter_input->send_keys('failed');
        wait_for_element(selector => '#modules_result_chosen .active-result', description => 'module result option')
          ->click();
        is scalar @{$driver->find_elements('#modules_result_chosen .search-choice', 'css')}, 1,
          'selected module result shown by Chosen';
        $driver->execute_script('window._filterResetMarker = true;'
              . 'window._originalChosen = window.jQuery.fn.chosen;'
              . 'window.jQuery.fn.chosen = undefined;');
        $driver->find_element_by_id('filter-reset-button')->click();
        ok $driver->execute_script('return window._filterResetMarker === true;'), 'reset did not reload the page';
        is scalar @{$driver->find_elements('#modules_result_chosen .search-choice', 'css')}, 0,
          'Chosen module result selection cleared without jQuery helper';
        is $driver->execute_script('return document.querySelectorAll("#modules_result option:checked").length'),
          0, 'module result selection cleared in form';
        $driver->execute_script('window.jQuery.fn.chosen = window._originalChosen; delete window._originalChosen;');
    };
};

subtest 'filtering by module_re' => sub {
    my $module_re = 'Maintainer.*okurz';
    my $job_icon_selector = 'td[id^="res_DVD_"]';
    my $result = 'failed';

    subtest 'jobs containing the module with any result are present' => sub {
        my $number_of_found_jobs = 3;
        $driver->get("/tests/overview?arch=&distri=opensuse&module_re=$module_re");
        my @jobs = $driver->find_elements($job_icon_selector);
        # Assert that all the jobs with the specified module are shown in the results
        is scalar @jobs, $number_of_found_jobs, qq{$number_of_found_jobs jobs with "$module_re" regexp module found};
        element_visible('#res_DVD_i586_kde');
        element_visible('#res_DVD_x86_64_kde');
        element_visible('#res_DVD_x86_64_doc');
    };

    subtest 'jobs containing the module with the specified result are present' => sub {
        my $number_of_found_jobs = 1;
        $driver->get("/tests/overview?arch=&distri=opensuse&module_re=$module_re&modules_result=$result");
        my @jobs = $driver->find_elements($job_icon_selector);
        # Assert that all the jobs with the specified module and result are shown in the results
        is scalar @jobs, $number_of_found_jobs, qq{$number_of_found_jobs jobs with "$module_re" module regexp found};
        element_visible('#res_DVD_i586_kde');
    };

};

subtest 'filtering by machine' => sub {
    $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091');

    subtest 'by default, all machines for all flavors present' => sub {
        check_build_0091_defaults;
    };

    subtest 'filter for specific machine' => sub {
        $driver->find_element('#filter-panel .card-header')->click();
        $driver->find_element('#filter-machine')->send_keys('uefi');
        apply_filter('uefi');

        wait_for_element(selector => '#flavor_DVD_arch_x86_64', like => qr/x86_64/, desc => 'DVD/x86_64 present');
        element_not_present("#$_") for qw(flavor_DVD_arch_i586 flavor_GNOME-Live_arch_i686 flavor_NET_arch_x86_64);
        is element_prop('filter-machine'), 'uefi', 'machine filter still visible in form';

        my $get_job_ids = qq|return Array.from(document.querySelectorAll('span[id^="res-"]')).map(e => e.id.substr(4))|;
        my $job_ids = $driver->execute_script($get_job_ids);
        is_deeply $job_ids, ['99982'], 'only the job with machine uefi is shown' or always_explain $job_ids;

        $driver->find_element('#filter-panel .card-header')->click();
        $driver->find_element('#filter-machine')->clear();
        $driver->find_element('#filter-machine')->send_keys('64bit,uefi');
        apply_filter('64bit,uefi');

        wait_for_element(selector => '#flavor_NET_arch_x86_64', like => qr/x86_64/, desc => 'NET/x86_64 present');
        wait_for_element(selector => '#flavor_DVD_arch_x86_64', like => qr/x86_64/, desc => 'DVD/x86_64 still present');
        element_not_present("#$_") for qw(flavor_DVD_arch_i586 flavor_GNOME-Live_arch_i686);
    };
};

subtest 'filtering by job group' => sub {
    $schema->resultset('JobGroups')->create($_)
      for (
        {
            id => 1003,
            sort_order => 0,
            name => 'opensuse development'
        },
        {
            id => 1004,
            sort_order => 0,
            name => 'Tumbleweed'
        },
        {
            id => 1005,
            sort_order => 0,
            name => 'SLE 15 SP5'
        },
        {
            id => 1006,
            sort_order => 0,
            name => 'SLE 15 SP5 development'
        });

    for my $id (1003 .. 1006) {
        $jobs->create(
            {
                group_id => $id,
                priority => 50,
                state => 'done',
                result => 'passed',
                BUILD => '0091',
                DISTRI => 'opensuse',
                VERSION => '13.1',
                ARCH => 'x86_64',
                MACHINE => '64bit',
                FLAVOR => 'DVD',
                TEST => "test_group_$id",
            });
    }
    # Also for group 1002 which is 'opensuse test'
    # Actually 1002 already has jobs in build 0091 in fixtures (job 99961)

    my $get_text = sub ($url) {
        $driver->get($url);
        my @el = $driver->find_element('.card-header');
        return $el[0]->get_text;
    };

    subtest 'filter with exact include' => sub {
        my $text = $get_text->('/tests/overview?group_glob=opensuse');
        like $text, qr/Summary of opensuse build/, 'job group match';
    };

    subtest 'filter with glob include' => sub {
        my $text = $get_text->('/tests/overview?group_glob=*opensuse*');
        like $text, qr/Summary of opensuse, opensuse test, opensuse development build/, 'job group match';
    };

    subtest 'filter with multiple glob includes' => sub {
        my $text = $get_text->('/tests/overview?group_glob=opensuse*,SLE*');
        like $text,
          qr/Summary of opensuse, opensuse test, opensuse development, SLE 15 SP5, SLE 15 SP5 development build/,
          'job group match';
    };

    subtest 'filter with exact exclude' => sub {
        my $text = $get_text->('/tests/overview?not_group_glob=opensuse');
        like $text,
          qr/Summary of opensuse test, opensuse development, Tumbleweed, SLE 15 SP5, SLE 15 SP5 development build/,
          'job group match';
    };

    subtest 'filter with glob exclude' => sub {
        my $text = $get_text->('/tests/overview?not_group_glob=*SLE*');
        like $text, qr/Summary of opensuse, opensuse test, opensuse development, Tumbleweed build/, 'job group match';
    };

    subtest 'filter with glob include and exclude' => sub {
        my $text = $get_text->('/tests/overview?group_glob=*opensuse*,*SLE*&not_group_glob=*development*');
        like $text, qr/Summary of opensuse, opensuse test, SLE 15 SP5 build/, 'job group match';
    };

    subtest 'filter with glob and no match' => sub {
        my $text = $get_text->('/tests/overview?group_glob=does_not_exist');
        like $text, qr/Overall Summary of multiple distri\/version/, 'no match';
    };
};

subtest 'filter by result and state' => sub {
    $driver->get('/tests/overview?state=done&result=incomplete');
    my $header = $driver->find_element('#filter-panel .card-header');
    like $header->get_text, qr/Filter.*done.*incomplete/, 'filter parameters shown in header';
    ok $driver->find_element_by_id('filter-incomplete')->is_selected, 'incomplete checkbox checked';
    ok $driver->find_element_by_id('filter-done')->is_selected, 'done checkbox checked';
    ok !$driver->find_element_by_id('filter-failed')->is_selected, 'other checkbox not checked';
};

subtest "job template names displayed on 'Test result overview' page" => sub {
    $driver->get('/group_overview/1002');
    is $driver->find_element('.progress-bar-unfinished')->get_text(),
      '1 unfinished', 'expected number of unfinished jobs';

    $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091&groupid=1002');
    my @tds = $driver->find_elements('#results_DVD tbody tr .name');
    is $tds[0]->get_text(), 'kde_variant', 'job template name kde_variant displayed correctly';

    my @descriptions = $driver->find_elements('td.name a', 'css');
    is scalar @descriptions, 2, 'only test suites with description content are shown as links';
    $descriptions[0]->click();
    is wait_for_element(selector => '.popover-header')->get_text, 'kde_variant', 'description popover shows content';
};

subtest 'add comments' => sub {
    my @buttons = $driver->find_elements('button[title="Restart or comment jobs"]');
    is @buttons, 0, 'button for adding comments not present if not logged-in';

    $driver->find_element_by_link_text('Login')->click;
    $driver->get('/tests/overview?state=done&result=failed');
    $driver->execute_script("document.cookie = 'berghain=test_session_data';");
    $driver->find_element('button[title="Restart or comment jobs"]')->click;
    my $comment_text = 'comment via add-comments';
    my $submit_button = $driver->find_element('#add-comments-controls button[id="commentJobsBtn"]');
    $driver->find_element_by_id('text')->send_keys($comment_text);
    is $submit_button->get_text, 'Comment on all 2 jobs', 'submit button displayed with number of jobs';
    $submit_button->click;
    ok wait_for_element(selector => '#flash-messages .alert-info span', like => qr/^The comments have been created\.$/),
      'info about success shown without cookie data';
    like $driver->execute_script('return document.cookie'), qr/berghain=test_session_data/, 'other cookies not cleared';
    unlike $driver->execute_script('return document.cookie'), qr/\bflash=/, 'flash cookie cleared';
    ok wait_for_element(selector => '.label_comment', is_displayed => 1), 'comment shown without manual reloading';

    my @failed_job_ids = map { $_->id } $jobs->search({result => FAILED})->all;
    is $comments->search({job_id => {-in => \@failed_job_ids}, text => $comment_text})->count, 2,
      'comments created on all relevant jobs';
    is $comments->search({job_id => {-not_in => \@failed_job_ids}, text => $comment_text})->count, 0,
      'comments not created on other jobs';

    subtest 'restart jobs with comment' => sub {
        $driver->get('/tests/overview?state=done&result=failed');
        $driver->find_element('button[title="Restart or comment jobs"]')->click;
        my $comment_text = 'comment current jobs and restart';
        my $submit_button = $driver->find_element('#restartAndCommentJobsBtn');
        $driver->find_element_by_id('text')->send_keys($comment_text);
        is $submit_button->get_text, 'Restart and comment on 2 jobs', 'submit button displayed with number of jobs';
        $submit_button->click;
        wait_for_ajax msg => 'comments created';
        like $driver->find_element_by_id('flash-messages')->get_text, qr/Reload the page to show changes/,
          'info about successful restart shown';
        my @failed_job_ids = map { $_->id } $jobs->search({result => FAILED})->all;
        is $comments->search({job_id => {-in => \@failed_job_ids}, text => $comment_text})->count, 2,
          'comments created on all relevant jobs';
        is $comments->search({job_id => {-not_in => \@failed_job_ids}, text => $comment_text})->count, 0,
          'comments not created on other jobs';
        my $running_job_ids = map { $_->id } $jobs->search({state => RUNNING})->all;
        is $running_job_ids, 2, 'all relevant jobs restarted';
    };

    subtest 'TODO filter' => sub {
        $driver->get('/tests/overview?todo=1&build=0048&distri=opensuse&version=Factory&groupid=1001');
        my $submit_button = $driver->find_element('#add-comments-controls button[id="commentJobsBtn"]');
        $driver->find_element('button[title="Restart or comment jobs"]')->click;
        $driver->find_element_by_id('text')->send_keys('comment text');
        is $submit_button->get_text, 'Comment on all 1 jobs',
          'submit button displayed with number of jobs (reduced by TODO filter)';
        $submit_button->click;
        ok wait_for_element(selector => '#flash-messages .alert-info', like => qr/The comments have been created\./),
          'info about success shown';

        # reload without TO-DO filter to check whether only the one job that matched the TO-DO filter was commented on
        $driver->get('/tests/overview?build=0048&distri=opensuse&version=Factory&groupid=1001');
        ok wait_for_element(selector => '[name=jobid_td_99938] .label_comment'),
          'the one job that matched the TODO filter has a comment';
        is @{$driver->find_elements('.status[class*="fa-"].fa-solid.fa-circle')}, 3,
          'more than one job displayed without TODO filter';
        is @{$driver->find_elements('.label_comment')}, 1,
          'only the one job that matched with the TODO filter has a comment';
    };
};

subtest "job dependencies displayed on 'Test result overview' page" => sub {
    $jobs->find(99938)->update({VERSION => '13.1', BUILD => '0091'});
    $driver->get($baseurl . 'tests/overview?distri=opensuse&version=13.1&build=0091&groupid=1001');
    my $deps = $driver->find_element('td#res_DVD_x86_64_kde .dependency');
    my @child_elements = $driver->find_child_elements($deps, 'a');
    my $details = $child_elements[0];
    like $details->get_attribute('href'), qr{tests/99963\#dependencies}, 'job href is shown correctly';
    is $details->get_attribute('title'), "1 parallel parent\ndependency passed", 'dependency is shown correctly';

    my $parent_ele = $driver->find_element('td#res_DVD_i586_kde .parents_children');
    $driver->move_to(element => $parent_ele);
    my @child_deps = $driver->find_elements('tr.highlight_child');
    is scalar @child_deps, 1, 'child job was highlighted';
    is $driver->find_child_element($child_deps[0], '#res_DVD_x86_64_doc')->get_attribute('name'), 'jobid_td_99938',
      'child job was highlighted correctly';
    my $child_ele = $driver->find_element('td#res_DVD_x86_64_doc .parents_children');
    $driver->move_to(element => $child_ele);
    my @parent_deps = $driver->find_elements('tr.highlight_parent');
    is scalar @parent_deps, 1, 'parent job was highlighted';
    is $driver->find_child_element($parent_deps[0], '#res_DVD_i586_kde')->get_attribute('name'), 'jobid_td_99937',
      'parent job was highlighted correctly';
};

subtest 'filter helper links' => sub {
    $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091');
    $driver->find_element('#filter-panel .card-header')->click();
    wait_for_element(selector => '#filter-results .filter-bulk-master', is_displayed => 1);
    my $results_div = $driver->find_element('#filter-results');
    my $master = $driver->find_child_element($results_div, '.filter-bulk-master');
    subtest 'select all' => sub {
        $master->click();
        my @checkboxes = $driver->find_child_elements($results_div,
            'input[type="checkbox"]:not(.filter-bulk-master):not(.filter-meta)');
        my $all_selected = 1;
        for my $cb (@checkboxes) { $all_selected = 0 unless $cb->is_selected; }
        ok $all_selected, 'all base checkboxes selected after master checkbox click';
        ok $master->is_selected, 'master checkbox is checked';
    };
    subtest 'select none' => sub {
        $master->click();
        my @checkboxes = $driver->find_child_elements($results_div,
            'input[type="checkbox"]:not(.filter-bulk-master):not(.filter-meta)');
        my $none_selected = 1;
        for my $cb (@checkboxes) { $none_selected = 0 if $cb->is_selected; }
        ok $none_selected, 'all base checkboxes deselected after master checkbox click again';
        ok !$master->is_selected, 'master checkbox is unchecked';
    };
    subtest 'partially selected' => sub {
        $driver->find_element_by_id('filter-passed')->click();
        is $master->get_attribute('indeterminate'), 'true', 'master checkbox is indeterminate when partially selected';

        $driver->find_child_element($results_div, '.filter-bulk-invert')->click();
        ok !$driver->find_element_by_id('filter-passed')->is_selected, '"passed" deselected after invert';
        ok $driver->find_element_by_id('filter-failed')->is_selected, '"failed" selected after invert';
    };
    $driver->find_element('#filter-form button[type="submit"]')->click();
    wait_until sub { $driver->get_current_url =~ qr/result__not?=/ }, 'form submitted after using helper links';
    like $driver->get_current_url, qr/result__not?=/, 'URL contains result parameter';
};

subtest 'Inverted filters optimization' => sub {
    $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091');
    $driver->find_element('#filter-panel .card-header')->click();

    my $results_div = $driver->find_element('#filter-results');
    my $results_master = $driver->find_child_element($results_div, '.filter-bulk-master');

    subtest 'Inverted results' => sub {
        $results_master->click() unless $results_master->is_selected;
        $driver->find_element_by_id('filter-passed')->click();
        $driver->find_element('#filter-form button[type="submit"]')->click();
        wait_until sub { $driver->get_current_url =~ qr/result__not=passed/ },
          'URL optimized to use result__not=passed';
        like $driver->get_current_url, qr/result__not=passed/, 'URL contains result__not=passed';
        $driver->find_element('#filter-panel .card-header')->click();
        ok !$driver->find_element_by_id('filter-passed')->is_selected, 'filter-passed is NOT selected after reload';
        ok $driver->find_element_by_id('filter-failed')->is_selected, 'filter-failed is selected after reload';
    };

    subtest 'Inverted states' => sub {
        $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091');
        $driver->find_element('#filter-panel .card-header')->click();
        my $states_div = $driver->find_element('#filter-states');
        my $states_master = $driver->find_child_element($states_div, '.filter-bulk-master');
        $states_master->click() unless $states_master->is_selected;
        $driver->find_element_by_id('filter-done')->click();
        $driver->find_element('#filter-form button[type="submit"]')->click();
        wait_until sub { $driver->get_current_url =~ qr/state__not=done/ }, 'URL optimized to use state__not=done';
        like $driver->get_current_url, qr/state__not=done/, 'URL contains state__not=done';
        $driver->find_element('#filter-panel .card-header')->click();
        ok !$driver->find_element_by_id('filter-done')->is_selected, 'filter-done is NOT selected after reload';
        ok $driver->find_element_by_id('filter-running')->is_selected, 'filter-running is selected after reload';
    };

    subtest 'Multiple inverted filters' => sub {
        $driver->get('/tests/overview?distri=opensuse&version=13.1&build=0091');
        $driver->find_element('#filter-panel .card-header')->click();
        $driver->find_child_element($driver->find_element('#filter-results'), '.filter-bulk-master')->click();
        $driver->find_element_by_id('filter-passed')->click();
        $driver->find_element_by_id('filter-failed')->click();
        $driver->find_child_element($driver->find_element('#filter-states'), '.filter-bulk-master')->click();
        $driver->find_element_by_id('filter-done')->click();
        $driver->find_element('#filter-form button[type="submit"]')->click();
        wait_until sub {
            my $url = $driver->get_current_url;
            $url =~ qr/result__not=passed/ && $url =~ qr/result__not=failed/ && $url =~ qr/state__not=done/;
        }, 'URL optimized with multiple inverted filters';
        $driver->find_element('#filter-panel .card-header')->click();
        ok !$driver->find_element_by_id('filter-passed')->is_selected, 'passed not selected';
        ok !$driver->find_element_by_id('filter-failed')->is_selected, 'failed not selected';
        ok $driver->find_element_by_id('filter-softfailed')->is_selected, 'softfailed selected';
        ok !$driver->find_element_by_id('filter-done')->is_selected, 'done not selected';
        ok $driver->find_element_by_id('filter-running')->is_selected, 'running selected';
    };
};

subtest 'empty query parameters are removed' => sub {
    $driver->get('/tests/overview');
    $driver->find_element('#filter-panel .card-header')->click();
    wait_for_element(selector => 'input[name="arch"]', is_displayed => 1);
    $driver->find_element('input[name="arch"]')->send_keys('x86_64');
    $driver->find_element('#filter-form button[type="submit"]')->click();
    wait_until sub { $driver->get_current_url =~ qr/arch=x86_64/ }, 'form submitted';
    my $url = $driver->get_current_url;
    like $url, qr/arch=x86_64/, 'URL contains arch parameter';
    unlike $url, qr/flavor=/, 'URL does not contain empty flavor parameter';
    unlike $url, qr/machine=/, 'URL does not contain empty machine parameter';
};

subtest 'meta-filter checkboxes' => sub {
    $driver->get('/tests/overview');
    $driver->find_element('#filter-panel .card-header')->click();
    wait_for_element(selector => '#filter-complete', is_displayed => 1);
    ok $driver->find_element_by_id('filter-complete'), 'complete meta-result checkbox present';
    ok $driver->find_element_by_id('filter-final'), 'final meta-state checkbox present';
    $driver->find_element_by_id('filter-complete')->click();
    $driver->find_element('#filter-form button[type="submit"]')->click();
    wait_until sub { $driver->get_current_url =~ qr/result=complete/ }, 'form submitted with meta-result';
    like $driver->get_current_url, qr/result=complete/, 'URL contains meta-result parameter';
};

subtest 'meta-checkbox updates individual checkboxes' => sub {
    $driver->get('/tests/overview');
    $driver->find_element('#filter-panel .card-header')->click();
    wait_for_element(selector => '#filter-ok', is_displayed => 1);
    my $ok_cb = $driver->find_element_by_id('filter-ok');
    my $passed_cb = $driver->find_element_by_id('filter-passed');
    my $softfailed_cb = $driver->find_element_by_id('filter-softfailed');
    ok !$passed_cb->is_selected, 'passed checkbox initially unchecked';
    ok !$softfailed_cb->is_selected, 'softfailed checkbox initially unchecked';
    $ok_cb->click();
    ok $passed_cb->is_selected, 'passed checkbox checked after meta-ok click';
    ok $softfailed_cb->is_selected, 'softfailed checkbox checked after meta-ok click';
    $ok_cb->click();
    ok !$passed_cb->is_selected, 'passed checkbox unchecked after meta-ok click again';
    ok !$softfailed_cb->is_selected, 'softfailed checkbox unchecked after meta-ok click again';
};

subtest 'redundant parameters are removed' => sub {
    $driver->get('/tests/overview');
    $driver->find_element('#filter-panel .card-header')->click();
    wait_for_element(selector => '#filter-ok', is_displayed => 1);
    $driver->find_element_by_id('filter-ok')->click();
    my $passed_cb = $driver->find_element_by_id('filter-passed');
    ok $passed_cb->is_selected, 'passed selected by meta-ok';
    $passed_cb->click();
    $passed_cb->click();
    $driver->find_element('#filter-form button[type="submit"]')->click();
    wait_until sub { $driver->get_current_url =~ qr/result=ok/ }, 'form submitted';
    my $url = $driver->get_current_url;
    like $url, qr/result=ok/, 'URL contains result=ok';
    unlike $url, qr/result=passed/, 'URL does not contain redundant result=passed';
};

subtest 'all but one results in negative filter' => sub {
    $driver->get('/tests/overview');
    $driver->find_element('#filter-panel .card-header')->click();
    wait_for_element(selector => '#filter-results', is_displayed => 1);
    my $results_div = $driver->find_element('#filter-results');
    $driver->find_child_element($results_div, '.filter-bulk-master')->click();
    $driver->find_element_by_id('filter-passed')->click();
    $driver->find_element('#filter-form button[type="submit"]')->click();
    wait_until sub { $driver->get_current_url =~ qr/result__not=passed/ }, 'form submitted';
    like $driver->get_current_url, qr/result__not=passed/, 'URL contains result__not=passed';
};

subtest 'aggregate favicon' => sub {
    $driver->get($baseurl . 'tests/overview?distri=opensuse&version=13.1&build=0091');
    my $favicon_16 = $driver->find_element('#favicon-16', 'css');
    like $favicon_16->get_attribute('href'), qr/logo-aggregate-running-16\.png/, 'correct favicon present';
};

subtest 'meta-checkboxes are ignored by bulk operations' => sub {
    $driver->get('/tests/overview');
    $driver->find_element('#filter-panel .card-header')->click();
    wait_for_element(selector => '#filter-ok', is_displayed => 1);
    my $results_div = $driver->find_element('#filter-results');
    my $master = $driver->find_child_element($results_div, '.filter-bulk-master');
    my $ok_cb = $driver->find_element_by_id('filter-ok');
    ok !$ok_cb->is_selected, 'meta-ok initially unchecked';
    $master->click();
    ok $driver->find_element_by_id('filter-passed')->is_selected, 'passed selected by master';
    ok !$ok_cb->is_selected, 'meta-ok NOT selected by master';
    $driver->find_child_element($results_div, '.filter-bulk-invert')->click();
    ok !$driver->find_element_by_id('filter-passed')->is_selected, 'passed deselected by invert';
    ok !$ok_cb->is_selected, 'meta-ok still NOT selected by invert';
};

kill_driver();

done_testing();
