# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Controller::Test;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use Feature::Compat::Try;

use OpenQA::JobSettings::Lifecycle qw(worst_level);
use OpenQA::App;
use OpenQA::CustomTest qw(normalize_schedule);
use OpenQA::Utils;
use OpenQA::Jobs::Constants;
use OpenQA::Schema::Result::Jobs;
use OpenQA::Schema::Result::JobDependencies;
use OpenQA::YAML qw(load_yaml);
use OpenQA::Utils qw(determine_web_ui_web_socket_url get_ws_status_only_url testcasedir);
use Mojo::ByteStream;
use Mojo::Util 'xml_escape';
use Mojo::File 'path';
use File::Basename;
use POSIX 'strftime';
use Mojo::JSON qw(to_json decode_json);
use List::Util qw(any min uniq);
use HTTP::Status qw(:constants);

use constant DEPENDENCY_DEBUG_INFO => $ENV{OPENQA_DEPENDENCY_DEBUG_INFO};
use constant DEPENDENCY_BREADTH_LIMIT => $ENV{OPENQA_DEPENDENCY_BREADTH_LIMIT} // 200;
use constant DEPENDENCY_DEPTH_LIMIT => $ENV{OPENQA_DEPENDENCY_DEPTH_LIMIT} // 25;


# inspired by assets/stylesheets/openqa_theme.scss
# some colors changed to improve readability of white text
my %BADGE_RESULT_COLORS = (
    passed => '#4c1',
    failed => '#e05d44',
    parallel_failed => '#e05d44',
    softfailed => '#EEB560',
    incomplete => '#AF1E11',
    timeout_exceeded => '#AF1E11',
    blocked => '#9167b7',
    scheduled => '#67A2B7',
    cancelled => '#aaaaaa',
    user_cancelled => '#aaaaaa',
    assigned => '#8BDFFF',
    running => '#8BDFFF',
    uploading => '#7DC8E5',
);

# scaling factors for chars - determined by using a test page (see https://progress.opensuse.org/issues/124173#note-12)
# showing 20x the same char in a badge with one badge for each char or symbol
# and then adjusting the lookup table values until the size of each badge matched.
my %BADGE_CHARLENS = (
    a => 0.62,
    b => 0.64,
    c => 0.55,
    d => 0.64,
    e => 0.62,
    f => 0.35,
    g => 0.64,
    h => 0.64,
    i => 0.28,
    j => 0.28,
    k => 0.58,
    l => 0.28,
    m => 0.97,
    n => 0.64,
    o => 0.61,
    p => 0.64,
    q => 0.64,
    r => 0.40,
    s => 0.53,
    t => 0.40,
    u => 0.64,
    v => 0.60,
    w => 0.82,
    x => 0.60,
    y => 0.60,
    z => 0.53,
    A => 0.71,
    B => 0.69,
    C => 0.70,
    D => 0.77,
    E => 0.63,
    F => 0.58,
    G => 0.78,
    H => 0.76,
    I => 0.30,
    J => 0.30,
    K => 0.66,
    L => 0.56,
    M => 0.87,
    N => 0.75,
    O => 0.79,
    P => 0.61,
    Q => 0.79,
    R => 0.70,
    S => 0.64,
    T => 0.60,
    U => 0.73,
    V => 0.69,
    W => 0.99,
    X => 0.69,
    Y => 0.61,
    Z => 0.69,
    ' ' => 0.38,
    '#' => 0.84,
    ':' => 0.34,
    '-' => 0.37,
    '\.' => 0.32,
    '\!' => 0.40,
    '[0-9]' => 0.64
);

my %SUMMARY_CATEGORY_QUERY = (
    passed => {result => PASSED, state => undef},
    softfailed => {result => SOFTFAILED, state => undef},
    failed => {result => FAILED, state => undef},
    not_complete => {result => [NOT_COMPLETE_RESULTS], state => undef},
    scheduled => {result => undef, state => [PRE_EXECUTION_STATES]},
    running => {result => undef, state => [EXECUTION_STATES]},
    cancelled => {result => undef, state => [CANCELLED]},
    aborted => {result => [ABORTED_RESULTS], state => [DONE]},
    # "none" includes all jobs with unknown states/results (or jobs in state DONE and unknown result), not just NONE
    none => {
        result__not => [COMPLETE_RESULTS, NOT_COMPLETE_RESULTS, ABORTED_RESULTS],
        state__not => [PRE_EXECUTION_STATES, EXECUTION_STATES, CANCELLED]
    },
);

sub referer_check ($self) {
    return $self->reply->not_found if (!defined $self->param('testid'));
    my $referer = $self->req->headers->header('Referer') // '';
    return 1 unless $referer;
    $self->schema->resultset('Jobs')->mark_job_linked($self->param('testid'), $referer);
    return 1;
}

sub _load_test_preset ($self, $preset_key) {
    return undef unless defined $preset_key;
    # avoid reading INI file again on subsequent calls
    state %presets;
    return $presets{$preset_key} if exists $presets{$preset_key};
    $presets{$preset_key} = undef;
    # read preset from an INI section [test_preset …] or fallback to defaults assigned on setup
    my $config = $self->app->config;
    my $ini_key = "test_preset $preset_key";
    my $ini_config = $config->{ini_config};
    return $presets{$preset_key}
      = $ini_config->SectionExists($ini_key)
      ? {map { ($_ => $ini_config->val($ini_key, $_)) } $ini_config->Parameters($ini_key)}
      : $config->{$ini_key};
}

sub _load_scenario_definitions ($self, $preset) {
    return undef if exists $preset->{scenario_definitions};
    return undef unless my $distri = $preset->{distri};
    return undef unless my $casedir = testcasedir($distri, $preset->{version});
    my $scenario_definitions_path = $preset->{scenario_definitions_path} // 'scenario-definitions.yaml';
    my $defs_yaml;
    try { $defs_yaml = path($casedir, $scenario_definitions_path)->slurp('UTF-8') }
    catch ($e) {
        return $self->stash(flash_error => "Unable to read scenario definitions for the specified preset: $e")
          unless $e =~ /no.*file/i;
        my $info
          = Mojo::ByteStream->new(
qq(You first need to clone the <a href="https://github.com/os-autoinst/os-autoinst-distri-$distri">$distri</a> test distribution to automatically fill out the fields: <a href="#" class="btn btn-primary" onclick="cloneTests(this)">Clone</a>)
          );
        return $self->stash(flash_info => $info);
    }
    my $defs;
    try { $defs = load_yaml(string => $defs_yaml) }
    catch ($e) {
        return $self->stash(flash_error => "Unable to parse scenario definitions for the specified preset: $e")
    }
    my $e = join "\n", @{$self->app->validate_yaml($defs, 'JobScenarios-01.yaml')};
    return $self->stash(flash_error => "Unable to validate scenarios definitions of the specified preset:\n$e") if $e;
    $preset->{scenario_definitions} = $defs_yaml;
    return undef unless my @products = values %{$defs->{products}};
    return undef unless my @job_templates = keys %{$defs->{job_templates}};
    $preset->{$_} //= $products[0]->{$_} for qw(distri version flavor arch);
    $preset->{test} //= $job_templates[0];
}

sub create ($self) {
    my $preset_key = $self->param('preset');
    my $preset = $self->_load_test_preset($preset_key);
    my $user = $self->current_user;
    $self->stash(flash_warning => 'You have to request operator permissions before you can create tests.')
      unless $user && $user->is_operator;
    if (defined $preset) {
        $self->stash(flash_info => $preset->{info});
        $self->_load_scenario_definitions($preset);
    }
    elsif (defined $preset_key) {
        $self->stash(flash_error => "The specified preset '$preset_key' does not exist.");
    }
    $self->stash(preset => ($preset // {}));
}

sub create_custom_test ($self) {
    my $user = $self->current_user;
    $self->stash(flash_warning => 'You have to request operator permissions before you can create tests.')
      unless $user && $user->is_operator;
    my $schedule = $self->app->config->{custom_test}->{schedule} // '';
    my $job_id = $self->param('job') // '';
    if (length $job_id && valid_job_id $job_id) {
        my $job = $self->schema->resultset('Jobs')->find($job_id);
        $schedule = $job->settings_hash->{SCHEDULE} // $schedule if $job;
    }
    $self->stash(schedule => join ',', normalize_schedule($schedule));
}

sub clone ($self) {
    my $preset = $self->_load_test_preset($self->param('preset'));
    return $self->render(status => HTTP_BAD_REQUEST, text => 'unable to find preset') unless defined $preset;
    return $self->render(status => HTTP_BAD_REQUEST, text => 'preset has no distri')
      unless my $distri = $preset->{distri};
    return $self->render(status => HTTP_BAD_REQUEST, text => 'preset has no casedir')
      unless my $casedir = $preset->{casedir};
    $self->gru->enqueue_and_keep_track(
        task_name => 'git_clone',
        task_description => 'cloning test distribution',
        task_args => {testcasedir($distri, $preset->{version}) => $casedir}    # uncoverable statement
      )->then(sub ($result) { return unless $self->tx; $self->render(json => $result) })    # uncoverable statement
      ->catch(sub ($error, @) { $self->reply->gru_result($error, HTTP_BAD_REQUEST) });
}

sub get_match_param ($self) {
    return undef unless defined(my $match = $self->param('match'));
    return $match =~ s/[^\w\[\]\{\}\(\),:.+*?\\\$^|-]//gr;    # sanitize
}

sub list_ajax ($self) {
    my $scope = $self->param('relevant');
    $scope = $scope && $scope ne 'false' && $scope ne '0' ? 'relevant' : '';
    my $limits = OpenQA::App->singleton->config->{misc_limits};
    $self->validation->optional('job_setting', 'not_empty')->like(qr/.+=.*/);
    my $jobs_rs = $self->schema->resultset('Jobs');
    my @jobs = $jobs_rs->complex_query(
        state => [OpenQA::Jobs::Constants::FINAL_STATES],
        scope => $scope,
        match => $self->get_match_param,
        comment_text => $self->param('comment'),
        groupids => $self->_prepare_groupids,
        limit => min(
            $limits->{all_tests_max_finished_jobs},
            $self->param('limit') // $limits->{all_tests_default_finished_jobs}
        ),
        order_by => \'COALESCE(me.t_finished, me.t_updated) DESC, me.id DESC',
        job_settings => $self->every_key_value_param('job_setting'),
        columns => [
            qw(id MACHINE DISTRI VERSION FLAVOR ARCH BUILD TEST
              state clone_id result group_id t_finished t_started t_created t_updated
              passed_module_count softfailed_module_count
              failed_module_count skipped_module_count
              externally_skipped_module_count
            )
        ],
        prefetch => [qw(children parents)],
    )->all;

    my $comment_data = $self->schema->resultset('Comments')->comment_data_for_jobs(\@jobs, {bugdetails => 1});
    my $job_ids = [map { $_->id } @jobs];
    my $ancestors_by_job = $jobs_rs->ancestors_count_for_jobs($job_ids);
    my $todo = $self->param('todo');
    my @list;
    for my $job (@jobs) {
        my $job_id = $job->id;
        my $restarts = $ancestors_by_job->{$job_id} || 0;
        next
          if $todo && !$job->overview_result(
            job_labels => $comment_data,
            aggregated => {},
            actually_failed_modules => [],
            todo => $todo,
            restarts => $restarts
          );
        my $job_data = $self->_format_ajax_job($job, $restarts);
        $job_data->{result_stats} = $job->result_stats;
        $job_data->{deps} = $job->dependencies;
        $job_data->{comment_data}
          = $comment_data->{$job_id}
          ? $self->_render_comment_data_for_ajax($job_id, $comment_data->{$job_id})
          : 0;
        push @list, $job_data;
    }
    $self->render(json => {data => \@list});
}

sub _format_ajax_job ($self, $job, $restarts) {
    return {
        DT_RowId => 'job_' . $job->id,
        id => $job->id,
        clone => $job->clone_id,
        restarts => $restarts // 0,
        test => $job->TEST . '@' . ($job->MACHINE // ''),
        distri => $job->DISTRI // '',
        version => $job->VERSION // '',
        flavor => $job->FLAVOR // '',
        arch => $job->ARCH // '',
        machine => $job->MACHINE // '',
        build => $job->BUILD // '',
        testtime => ($job->t_finished // $job->t_started // $job->t_created // $job->t_updated // '') . 'Z',
        finished => $job->t_finished ? $job->t_finished->datetime() . 'Z' : undef,
        result => $job->result,
        group => $job->group_id,
        state => $job->state,
    };
}

sub _render_comment_data_for_ajax ($self, $job_id, $comment_data) {
    my %data;
    $data{comments} = $comment_data->{comments};
    $data{reviewed} = $comment_data->{reviewed};
    $data{label} = $comment_data->{label};
    $data{label_url} = $comment_data->{label_url};
    $data{comment_icon} = $self->comment_icon($job_id, $data{comments});
    my $bugs = $comment_data->{bugs};
    $data{bugs} = [
        map {
            my $bug = $comment_data->{bugdetails}->{$_};
            +{
                content => $_,
                title => $self->bugtitle_for($_, $bug),
                url => $self->bugurl_for($_),
                css_class => $self->bugicon_for($_, $bug),
            };
        } sort keys %$bugs
    ];
    return \%data;
}

sub list_running_ajax ($self) {
    $self->validation->optional('job_setting', 'not_empty')->like(qr/.+=.*/);
    my $running = $self->schema->resultset('Jobs')->complex_query(
        state => [OpenQA::Jobs::Constants::EXECUTION_STATES],
        match => $self->get_match_param,
        comment_text => $self->param('comment'),
        groupid => $self->param('groupid'),
        order_by => [{-desc => 'me.t_started'}, {-desc => 'me.id'}],
        job_settings => $self->every_key_value_param('job_setting'),
        columns => [
            qw(id MACHINE DISTRI VERSION FLAVOR ARCH BUILD TEST
              state result clone_id group_id t_finished t_started t_created t_updated
              blocked_by_id priority
              passed_module_count failed_module_count softfailed_module_count
              skipped_module_count externally_skipped_module_count
            )
        ],
    );

    my @jobs = $running->all;
    my $job_ids = [map { $_->id } @jobs];
    my $ancestors_by_job = $self->schema->resultset('Jobs')->ancestors_count_for_jobs($job_ids);

    my @running;
    for my $job (@jobs) {
        my $job_data = $self->_format_ajax_job($job, $ancestors_by_job->{$job->id} || 0);
        $job_data->{progress} = $job->progress_info;
        push @running, $job_data;
    }
    my %response = (data => \@running);
    my $app = OpenQA::App->singleton;
    my $config = $app->config->{scheduler};
    my $max_running = $config->{max_running_jobs};
    my $has_filters
      = $self->get_match_param
      || $self->param('comment')
      || $self->param('groupid')
      || %{$self->every_key_value_param('job_setting')};
    my $global_running
      = $has_filters
      ? $self->schema->resultset('Jobs')->count({state => [OpenQA::Jobs::Constants::EXECUTION_STATES]})
      : scalar @jobs;
    if ($config->{dynamic_job_limit_enabled}) {
        my $effective = $app->dynamic_limit->current_limit($config);
        if ($effective >= 0 && $global_running >= $effective) {
            $response{dynamic_job_limit} = $effective;
            $response{max_running_jobs} = $max_running if $max_running >= 0;
        }
    }
    elsif ($max_running >= 0 && $global_running >= $max_running) {
        $response{max_running_jobs} = $max_running;
    }
    $self->render(json => \%response);
}

sub list_scheduled_ajax ($self) {
    my $limits = OpenQA::App->singleton->config->{misc_limits};
    my $limit = min($limits->{generic_max_limit}, $self->param('limit') // $limits->{generic_default_limit});
    $self->validation->optional('job_setting', 'not_empty')->like(qr/.+=.*/);

    my $jobs_rs = $self->schema->resultset('Jobs')->complex_query(
        state => [OpenQA::Jobs::Constants::PRE_EXECUTION_STATES],
        match => $self->get_match_param,
        comment_text => $self->param('comment'),
        groupid => $self->param('groupid'),
        order_by => [{-desc => 'me.t_created'}, {-desc => 'me.id'}],
        job_settings => $self->every_key_value_param('job_setting'),
        columns => [
            qw(id MACHINE DISTRI VERSION FLAVOR ARCH BUILD TEST
              state clone_id result group_id t_finished t_started t_created t_updated
              blocked_by_id priority reason
            )
        ],
    );

    my $count_row = $jobs_rs->search(
        {},
        {
            select => [\['count(*)'], \['count(*) filter (where me.blocked_by_id is not null)']],
            as => [qw(total_count blocked_count)],
            order_by => undef,
        },
    )->next;
    my $total_count = $count_row->get_column('total_count');
    my $blocked_count = $count_row->get_column('blocked_count');
    my @jobs = $limit ? $jobs_rs->search({}, {rows => $limit})->all : $jobs_rs->all;
    my $job_ids = [map { $_->id } @jobs];
    my $ancestors_by_job = $self->schema->resultset('Jobs')->ancestors_count_for_jobs($job_ids);

    my @scheduled;
    for my $job (@jobs) {
        my $job_data = $self->_format_ajax_job($job, $ancestors_by_job->{$job->id} || 0);
        $job_data->{blocked_by_id} = $job->blocked_by_id;
        $job_data->{prio} = $job->priority;
        $job_data->{prio_explanation} = $job->settings_hash->{_PRIORITY_EXPLANATION};
        $job_data->{reason} = $job->reason;
        push @scheduled, $job_data;
    }
    my %response = (data => \@scheduled, total_count => $total_count, blocked_count => $blocked_count);
    $response{job_skipped_by_disk_limits} = 1
      if any { ($_->{reason} // '') eq 'storage space below threshold' } @scheduled;
    $self->render(json => \%response);
}

sub _stash_job ($self, $args = undef) {
    return undef unless my $job_id = $self->param('testid');
    return undef unless my $job = $self->schema->resultset('Jobs')->find({id => $job_id}, $args);
    $self->stash(job => $job);
    return $job;
}

sub _stash_job_and_module_list ($self, $args = undef) {
    return undef unless my $job = $self->_stash_job($args);
    my $test_modules = read_test_modules($job);
    $self->stash(modlist => ($test_modules ? $test_modules->{modules} : []));
    return $job;
}

sub details ($self) {
    return $self->reply->not_found unless my $job = $self->_stash_job;

    if ($job->should_show_autoinst_log) {
        my $log = $self->render_to_string('test/autoinst_log_within_details');
        return $self->render(json => {snippets => {header => $log}});
    }

    my @ret;
    my $modules = read_test_modules($job) // {};
    for my $module (@{$modules->{modules} // []}) {
        delete $_->{needles} for @{$module->{details}};
        my $hash = {
            name => $module->{name},
            category => $module->{category},
            result => $module->{result},
            execution_time => $module->{execution_time},
            details => $module->{details},
            flags => []};

        for my $flag (qw(important fatal milestone always_rollback always_run)) {
            push @{$hash->{flags}}, $flag if $module->{$flag};
        }

        push @ret, $hash;
    }

    my %tplargs = (moduleid => '$MODULE$', stepid => '$STEP$');
    my $snips = {
        header => $self->render_to_string('test/details'),
        bug_actions => $self->include_branding('external_reporting', %tplargs),
        src_url => $self->url_for('src_step', testid => $job->id, moduleid => '$MODULE$', stepid => 1),
        module_url => $self->url_for('step', testid => $job->id, %tplargs),
        md5thumb_url => $self->url_for('thumb_image', md5_dirname => '$DIRNAME$', md5_basename => '$BASENAME$'),
        thumbnail_url => $self->url_for('test_thumbnail', testid => $job->id, filename => '$FILENAME$')};

    return $self->render(json => {snippets => $snips, modules => \@ret, errors => $modules->{errors}});
}

sub external ($self) {
    $self->_stash_job_and_module_list or return $self->reply->not_found;
    $self->render('test/external');
}

sub live ($self) {
    my $job = $self->_stash_job or return $self->reply->not_found;
    my $current_user = $self->current_user;
    my $worker = $job->worker;
    my $worker_vnc = $worker ? $worker->vnc_argument : undef;
    $self->stash(
        {
            ws_developer_url => determine_web_ui_web_socket_url($job->id),
            ws_status_only_url => get_ws_status_only_url($job->id),
            developer_session => $job->developer_session,
            is_devel_mode_accessible => $current_user && $current_user->is_operator,
            current_user_id => $current_user ? $current_user->id : 'undefined',
            service_port_delta => $self->config->{global}->{service_port_delta},
        });
    $self->render('test/live');
}

sub downloads ($self) {
    my $job = $self->_stash_job({prefetch => [qw(settings jobs_assets)]}) or return $self->reply->not_found;
    if ($job->archived && (my $error = archive_marker_error($self->app))) {
        $self->stash(error => $error, resultfiles => [], ulogs => []);
        return $self->render('test/downloads');
    }
    $self->stash(
        $job->result_dir
        ? {resultfiles => $job->test_resultfile_list, ulogs => $job->test_uploadlog_list}
        : {resultfiles => [], ulogs => []});
    $self->render('test/downloads');
}

sub settings ($self) {
    my $job = $self->_stash_job({prefetch => 'settings'}) or return $self->reply->not_found;
    my @matches = $self->lifecycle_matches($job->settings_hash);
    my %deprecated_by_key;
    for my $match (@matches) {
        my $k = $match->{key};
        $deprecated_by_key{$k} = $match if !$deprecated_by_key{$k} || $match->{level} eq 'error';
    }
    $self->stash(
        deprecated_settings => \%deprecated_by_key,
        has_deprecated_settings => @matches ? 1 : 0,
        deprecated_level => worst_level(\@matches),
    );
    $self->render('test/settings');
}

sub test_file_path ($self, $testcasedir, $dir, $data_uri) {
    return path($dir, $data_uri) if -d path($testcasedir)->child($dir);
    my $default_data_dir = $self->app->config->{job_settings_ui}->{default_data_dir};
    return path($default_data_dir, $dir, $data_uri);
}

sub _casedir_url ($self, $job, $filepath) {
    return undef unless my $casedir = $job->settings->single({key => 'CASEDIR'});
    my $casedir_url = Mojo::URL->new($casedir->value);
    # if CASEDIR points to a remote location let's assume it is a git repo that we can reference like gitlab/github
    return undef unless $casedir_url->scheme;
    my $refspec = $casedir_url->fragment;
    # try to read vars.json from resultdir and replace branch by actual git hash if possible
    try {
        my $vars_json = Mojo::File->new($job->result_dir(), 'vars.json')->slurp;
        my $vars = decode_json($vars_json);
        $refspec = $vars->{TEST_GIT_HASH} if $vars->{TEST_GIT_HASH};
    }
    catch ($e) { }
    return undef unless $refspec;
    my $src_path = path('/blob', $refspec, $filepath);
    # github treats '.git' as optional extension which needs to be stripped
    $casedir_url->path($casedir_url->path =~ s/\.git//r . $src_path)->fragment('');
}

=over 4

=item show_filesrc()

Returns the context of a config file of the selected job.
So this works in the same way as the test module source.

=back

=cut

sub show_filesrc ($self) {
    my $job = $self->_stash_job or return $self->reply->not_found;
    my $jobid = $self->param('testid');
    my $dir = $self->stash('dir');
    my $data_uri = $self->stash('link_path');
    my $testcasedir = testcasedir($job->DISTRI, $job->VERSION);
    my $filepath = $self->test_file_path($testcasedir, $dir, $data_uri);
    if (my $casedir_url = $self->_casedir_url($job, $filepath)) { return $self->redirect_to($casedir_url) }
    my $setting_file_path = path($testcasedir, $filepath);
    return $self->reply->not_found unless $setting_file_path && -f $setting_file_path;
    my $context = path($setting_file_path)->slurp;
    $self->render(
        'test/link_context',
        jid => $jobid,
        title => $setting_file_path,
        context => "$context",
        contextpath => $setting_file_path
    );
}

sub comments ($self) {
    $self->_stash_job({prefetch => 'comments', order_by => 'comments.id'}) or return $self->reply->not_found;
    $self->render('test/comments');
}

my $ANCESTORS_LIMIT = 10;

sub _stash_clone_info ($self, $job) {
    $self->stash(
        {
            ancestors => $job->ancestors($ANCESTORS_LIMIT),
            ancestors_limit => $ANCESTORS_LIMIT,
            clone_of => $self->schema->resultset('Jobs')->find({clone_id => $job->id}),
        });
}

sub _gru_tasks_items ($self, $job) {
    my @items;
    for my $dependency ($job->gru_dependencies) {
        next unless my $task = $dependency->gru_task;
        my ($id, $name) = ($task->id, $task->taskname);
        my $href
          = $self->is_operator ? $self->url_for('/minion/jobs')->query(note => 'gru_id_' . $id, task => $name) : '';
        push @items, {label => "id: $id, name: $name", href => $href};
    }
    return \@items;
}

sub infopanel ($self) {
    my $job = $self->_stash_job or return $self->reply->not_found;
    $self->stash(gru_dependencies => $self->_gru_tasks_items($job));
    $self->stash({worker => $job->assigned_worker, additional_data => 1});
    $self->_stash_clone_info($job);
    $self->render('test/infopanel');
}

sub _get_current_job ($self, $with_assets = 0) {
    return undef unless defined(my $testid = $self->param('testid'));
    return $self->schema->resultset('Jobs')->find($testid, {$with_assets ? (prefetch => qw(jobs_assets)) : ()});
}

sub show ($self) { $self->_show($self->_get_current_job(1)) }

sub _show ($self, $job = undef) {
    return $self->reply->not_found unless $job;

    my @matches = $self->lifecycle_matches($job->settings_hash);
    my $has_deprecated = @matches ? 1 : 0;
    my $deprecated_level = worst_level(\@matches);

    $self->stash(
        {
            job => $job,
            testname => $job->name,
            distri => $job->DISTRI,
            version => $job->VERSION,
            build => $job->BUILD,
            scenario => $job->scenario_name,
            worker => $job->worker,
            assigned_worker => $job->assigned_worker,
            show_dependencies => $job->has_dependencies,
            show_autoinst_log => $job->should_show_autoinst_log,
            show_live_tab => $job->state ne DONE,
            has_deprecated_settings => $has_deprecated,
            deprecated_level => $deprecated_level,
        });
    $self->stash(gru_dependencies => $self->_gru_tasks_items($job));
    $self->_stash_clone_info($job);
    $self->render('test/result');
}

sub badge ($self) { $self->_badge($self->_get_current_job(1)) }

sub _badge ($self, $job) {
    my $badge_text = 'Error 404: Job not found!';
    my $badge_color = $BADGE_RESULT_COLORS{cancelled};
    my $status = HTTP_NOT_FOUND;

    if ($job) {
        my $result = $job->concise_result;
        $badge_color = $BADGE_RESULT_COLORS{$result} // $BADGE_RESULT_COLORS{cancelled};
        $badge_text = $result =~ s/_/ /rg;
        $badge_text = $job->BUILD . ': ' . $badge_text if ($self->param('show_build'));
        $status = HTTP_OK;
    }

    $self->_render_badge($badge_text, $badge_color, $status);
}

sub _measure_text ($self, $text) {
    # determine the approximate required width of the text
    my $charlen = 11;
    my $width = $charlen * length $text;
    for my $char (keys %BADGE_CHARLENS) {
        $width -= $charlen * (() = $text =~ /$char/g) * (1 - $BADGE_CHARLENS{$char});
    }
    return $width;
}

sub _render_badge ($self, $badge_text, $badge_color, $status = HTTP_OK) {
    # determine the approximate required width of the badge
    my $badge_prefix_text = $self->param('label') // 'openQA';
    my $badge_prefix_width = 85;
    my $prefix_x = 29;

    if ($badge_prefix_text ne 'openQA') {
        my $padding = 10;
        $badge_prefix_width = $padding + $self->_measure_text($badge_prefix_text);
        $prefix_x = 5;
    }

    my $badge_suffix_padding = 2 * 5;
    my $badge_width = $badge_prefix_width + $badge_suffix_padding + $self->_measure_text($badge_text);

    $self->stash(
        {
            badge_text => $badge_text,
            badge_color => $badge_color,
            badge_width => $badge_width,
            badge_prefix_text => $badge_prefix_text,
            badge_prefix_width => $badge_prefix_width,
            prefix_x => $prefix_x,
        });
    $self->res->headers->cache_control('max-age=0, no-cache');
    $self->render('test/badge', format => 'svg', status => $status);
}

sub _gather_overview_results ($self, %args) {
    my ($search_args, $groups) = $self->compose_job_overview_search_args;
    return undef unless $search_args;
    my $jobs_rs = $self->schema->resultset('Jobs');
    my $latest_job_ids = $jobs_rs->complex_query_latest_ids(%$search_args);
    my $limit = $search_args->{limit};
    my $jobs = $jobs_rs->latest_jobs_from_ids($latest_job_ids, $limit);
    my ($archs, $results, $aggregated, $job_ids, $seen_groups)
      = $self->_prepare_job_results($jobs, $latest_job_ids, %args);
    return {
        search_args => $search_args,
        groups => $groups,
        latest_job_ids => $latest_job_ids,
        limit => $limit,
        archs => $archs,
        results => $results,
        aggregated => $aggregated,
        job_ids => $job_ids,
        seen_groups => $seen_groups,
    };
}

sub overview_badge ($self) {
    my $data = $self->_gather_overview_results(only_aggregated => 1);
    return undef unless $data;

    state $mapping = {not_complete => 'incomplete', aborted => 'cancelled', none => 'cancelled'};
    my $status = calculate_aggregate_status($data->{aggregated});
    my $badge_color_key = $mapping->{$status} // $status;

    my $badge_text = $status =~ tr/_/ /r;
    if ($self->param('show_build')) {
        if (my $build = $data->{search_args}->{build}) {
            my $build_str = ref $build eq 'ARRAY' ? (@$build == 1 ? $build->[0] : 'multi') : $build;
            $badge_text = "$build_str: $badge_text";
        }
    }

    $self->_render_badge($badge_text, $BADGE_RESULT_COLORS{$badge_color_key});
}

sub job_next_previous_ajax ($self) {
    return $self->reply->not_found unless my $main_job = $self->_get_current_job;
    my $main_jobid = $main_job->id;

    my $limits = OpenQA::App->singleton->config->{misc_limits};
    my $p_limit = min($limits->{previous_jobs_max_limit},
        $self->param('previous_limit') // $limits->{previous_jobs_default_limit});
    my $n_limit = min($limits->{next_jobs_max_limit}, $self->param('next_limit') // $limits->{next_jobs_default_limit});

    my $schema = $self->schema;
    my $jobs_rs = $schema->resultset('Jobs');
    # history isolation: `strict=1` isolates on all declared keys, an explicit
    # `isolation_keys` comma-list selects a subset; default is the generalized
    # history matching legacy behavior
    my $isolation_keys
      = $self->param('strict') ? undef : [grep { length } split /\s*,\s*/, $self->param('isolation_keys') // ''];
    my @jobs = $jobs_rs->next_previous_jobs_query(
        $main_job, $main_jobid,
        previous_limit => $p_limit,
        next_limit => $n_limit,
        isolation_keys => $isolation_keys,
    )->all;

    my $job_ids = [map { $_->id } @jobs];
    my $failed_modules_by_job = $self->_fetch_failed_modules_by_jobs($job_ids);
    my ($children_by_job, $parents_by_job) = $self->_fetch_dependencies_by_jobs($job_ids);
    my $ancestors_by_job = $jobs_rs->ancestors_count_for_jobs($job_ids);

    # Batch query workers: JobNextPrevious overrides `from` with a custom CTE SQL
    # for history isolation, where DBIx::Class relationship prefetch is not supported.
    my @worker_ids = uniq grep { defined } map { $_->assigned_worker_id } @jobs;
    my %worker_names_by_id = map { $_->id => $_->name }
      $schema->resultset('Workers')->search({id => {-in => \@worker_ids}}, {columns => [qw(id host instance)]})->all;

    my $comment_data = $self->schema->resultset('Comments')->comment_data_for_jobs(\@jobs, {bugdetails => 1});
    my (@data, @info);
    my %source_count;    # keep track of how many jobs of which source (latest, next, previous) we got for limiting
    if (@jobs >= 2 && $jobs[0]->id == $jobs[1]->id) {
        $source_count{$jobs[0]->source} += 1;
        undef $jobs[0];
    }
    for my $job (@jobs) {
        next unless $job;
        my $job_id = $job->id;
        $source_count{$job->source} += 1;
        my $rendered_data = 0;
        if (my $cd = $comment_data->{$job_id}) {
            $rendered_data = $self->_render_comment_data_for_ajax($job_id, $cd);
        }
        my $dependencies = $job->dependencies($children_by_job->{$job_id} || [], $parents_by_job->{$job_id} || []);
        my $worker_id = $job->assigned_worker_id;
        my $worker_info = defined $worker_id ? {id => $worker_id, name => $worker_names_by_id{$worker_id}} : undef;
        push @data,
          {
            %{$self->_format_ajax_job($job, $ancestors_by_job->{$job_id} || 0)},
            DT_RowId => 'job_result_' . $job_id,
            name => $job->name,
            deps => $dependencies,
            result_stats => $job->result_stats,
            failedmodules => $failed_modules_by_job->{$job_id} // [],
            iscurrent => $job_id == $main_jobid ? 1 : undef,
            duration => $job->t_started
              && $job->t_finished ? $self->format_time_duration($job->t_finished - $job->t_started) : 0,
            comment_data => $rendered_data,
            worker => $worker_info,
          };
    }
    $data[0]->{islatest} = 1 if @data;

    if (($source_count{p} // 0) > $p_limit) {  # the query requests `$p_limit + 1` so we know when the limit was reached
        $data[-1]->{note} = qq{There are more "Previous" jobs but the display limit of $p_limit was exceeded.};
    }
    if (($source_count{n} // 0) > $n_limit) {  # the query requests `$n_limit + 1` so we know when the limit was reached
        $data[1]->{note} = qq{Jobs have been omitted as the display limit of $n_limit for "Next" jobs was exceeded. }
          . 'The first job in this table is still the latest.';
    }
    $self->render(json => {info => \@info, data => \@data});
}

sub _calculate_preferred_machines ($jobs) {
    my %machines;
    for my $job (@$jobs) {
        next unless my $machine = $job->MACHINE;
        ($machines{$job->ARCH} ||= {})->{$machine}++;
    }
    my %preferred_machines;
    for my $arch (keys %machines) {
        my $max = 0;
        my $machines = $machines{$arch};
        for my $machine (sort keys %$machines) {
            my $machine_count = $machines->{$machine};
            if ($machine_count > $max) {
                $max = $machine_count;
                $preferred_machines{$arch} = $machine;
            }
        }
    }
    return \%preferred_machines;
}

# Take an job objects arrayref and prepare data structures for 'overview'
sub _prepare_job_results ($self, $jobs, $job_ids, %args) {
    my $only_aggregated = $args{only_aggregated};
    my %archs;
    my %results;
    my @job_ids;
    my $aggregated = {
        none => 0,
        passed => 0,
        failed => 0,
        not_complete => 0,
        aborted => 0,
        scheduled => 0,
        running => 0,
        unknown => 0
    };
    my @jobs = $jobs->all;

    # prefetch the number of available labels for those jobs
    my $schema = $self->schema;
    my $comment_data = $schema->resultset('Comments')->comment_data_for_jobs(\@jobs, {bugdetails => 1});

    my %settings_by_job_id;
    my %descriptions;
    my $failed_modules_by_job = {};
    my $ancestors_by_job = {};
    my $children_by_job = {};
    my $parents_by_job = {};
    my $preferred_machines = {};
    my %test_suite_names;

    unless ($only_aggregated) {
        $preferred_machines = _calculate_preferred_machines(\@jobs);

        # prefetch test suite names from job settings
        my $job_settings
          = $schema->resultset('JobSettings')
          ->search({job_id => {-in => $job_ids}, key => {-in => [qw(JOB_DESCRIPTION TEST_SUITE_NAME)]}});
        for my $js ($job_settings->all) {
            $settings_by_job_id{$js->job_id}->{$js->key} = $js->value;
        }

        %test_suite_names = map { $_->id => ($settings_by_job_id{$_->id}->{TEST_SUITE_NAME} // $_->TEST) } @jobs;

        # prefetch descriptions from test suites
        my %desc_args = (in => [values %test_suite_names]);
        my @descriptions
          = $schema->resultset('TestSuites')->search({name => \%desc_args}, {columns => [qw(name description)]});
        %descriptions = map { $_->name => $_->description } @descriptions;

        $failed_modules_by_job = $self->_fetch_failed_modules_by_jobs($job_ids);
        $ancestors_by_job = $schema->resultset('Jobs')->ancestors_count_for_jobs($job_ids);
        ($children_by_job, $parents_by_job) = $self->_fetch_dependencies_by_jobs($job_ids);
    }

    my %seen_groups;
    foreach my $job (@jobs) {
        my $id = $job->id;
        $seen_groups{$job->group_id} = 1 if $job->group_id;
        my $result = $job->overview_result(
            job_labels => $comment_data,
            aggregated => $aggregated,
            failed_modules => $self->param_hash('failed_modules'),
            actually_failed_modules => $failed_modules_by_job->{$id} || [],
            todo => $self->param('todo'),
            restarts => $ancestors_by_job->{$id} || 0
        ) or next;


        next if $only_aggregated;

        my $test = $job->TEST;
        my $flavor = $job->FLAVOR || 'sweet';
        my $arch = $job->ARCH || 'noarch';
        my $children = $children_by_job->{$id} || [];
        my $parents = $parents_by_job->{$id} || [];
        my $deps = $job->dependencies($children, $parents);
        $result->{dep_count} = (scalar @$children) + (scalar @$parents);
        $result->{deps} = to_json($deps);

        # Append machine name to TEST if it does not match the most frequently used MACHINE
        # for the jobs architecture
        if (   $job->MACHINE
            && $preferred_machines->{$job->ARCH}
            && $preferred_machines->{$job->ARCH} ne $job->MACHINE)
        {
            $test .= "@" . $job->MACHINE;
        }

        # Populate %archs
        my $distri = $job->DISTRI;
        my $version = $job->VERSION;
        $archs{$distri}{$version}{$flavor} //= [];
        push @{$archs{$distri}{$version}{$flavor}}, $arch
          unless (grep { $arch eq $_ } @{$archs{$distri}{$version}{$flavor}});

        # Populate %results by putting all distri, version, build, flavor into
        # levels of the hashes and just iterate over all levels in template.
        # if there is only one member on each level, do not output the key of
        # that level to resemble previous behaviour or maybe better, show it
        # in aggregation only
        $results{$distri} //= {};
        $results{$distri}{$version} //= {};
        $results{$distri}{$version}{$flavor} //= {};
        $results{$distri}{$version}{$flavor}{$test} //= {};
        $results{$distri}{$version}{$flavor}{$test}{$arch} = $result;
        push @job_ids, $id;

        # add description
        my $description = $settings_by_job_id{$id}->{JOB_DESCRIPTION} // $descriptions{$test_suite_names{$id}};
        $results{$distri}{$version}{$flavor}{$test}{description} //= $description;
    }
    return (\%archs, \%results, $aggregated, \@job_ids, \%seen_groups);
}

sub _prepare_groupids ($self) {
    return [0] unless my $groups = $self->groups_for_globs;
    return [map { $_->id } @$groups] if @$groups;

    my $v = $self->validation;
    $v->optional('groupid')->num(0, undef);
    return $v->is_valid('groupid') ? $self->every_param('groupid') : undef;
}

# avoid running a SELECT for each job
sub _fetch_failed_modules_by_jobs ($self, $ids) {
    my $schema = $self->schema;
    my $modules = $schema->resultset('JobModules')
      ->search({job_id => {-in => $ids}, result => 'failed'}, {select => [qw(name job_id)], order_by => 't_updated'},);
    my %failed;
    push @{$failed{$_->job_id}}, $_->name for $modules->all;
    return \%failed;
}

sub _fetch_dependencies_by_jobs ($self, $ids) {
    my $schema = $self->schema;
    my %children;
    my %parents;
    my $s = $schema->resultset('JobDependencies')->search(
        {
            -or => [
                parent_job_id => {-in => $ids},
                child_job_id => {-in => $ids},
            ],
        });
    while (my $dep = $s->next) {
        push @{$children{$dep->parent_job_id}}, $dep;
        push @{$parents{$dep->child_job_id}}, $dep;
    }
    return (\%children, \%parents);
}

# appends the specified $distri and $version to $array_to_add_parts_to as string or if $raw as Mojo::ByteStream
sub _add_distri_and_version_to_summary ($array_to_add_parts_to, $distri, $version, $raw = undef) {
    for my $part ($distri, $version) {
        # handle case when multiple distri/version parameters have been specified
        $part = $part->{-in} if (ref $part eq 'HASH');
        next unless $part;

        # separate distri and version with a whitespace
        push @$array_to_add_parts_to, ' ' if (@$array_to_add_parts_to);

        if (ref $part eq 'ARRAY') {
            # separate multiple distris/versions using a slash
            if (@$part) {
                push @$array_to_add_parts_to, map { ($raw ? Mojo::ByteStream->new($_) : $_, '/') } @$part;
                pop @$array_to_add_parts_to;
            }
        }
        elsif (ref $part ne 'HASH') {
            push @$array_to_add_parts_to, $raw ? Mojo::ByteStream->new($part) : $part;
        }
    }
}

# A generic query page showing test results in a configurable matrix
sub overview ($self) {
    my $data = $self->_gather_overview_results;
    return undef unless $data;
    my $search_args = $data->{search_args};
    my $groups = $data->{groups};
    my $latest_job_ids = $data->{latest_job_ids};
    my $limit = $data->{limit};
    my $archs = $data->{archs};
    my $results = $data->{results};
    my $aggregated = $data->{aggregated};
    my $job_ids = $data->{job_ids};

    my $config = OpenQA::App->singleton->config;
    my $distri = $search_args->{distri};
    my $version = $search_args->{version};
    my $exceeded_limit = @$latest_job_ids >= $limit ? $limit - 1 : 0;

    # determine distri/version from job results if not explicitly specified via search args
    my @distris = keys %$results;
    my $formatted_distri;
    my $formatted_version;
    my $only_distri = scalar @distris == 1;
    if (!defined $distri && $only_distri) {
        $formatted_distri = $distris[0];
        if (!defined $version) {
            my @versions = keys %{$results->{$formatted_distri}};
            $formatted_version = $versions[0] if scalar @versions == 1;
        }
    }

    # compose summary for "Overall Summary of ..."
    my @summary_parts;
    if (@$groups) {
        # use groups if present
        my $seen_groups = $data->{seen_groups};
        $groups = [grep { $seen_groups->{$_->id} } @$groups];
    }

    if (@$groups) {
        push @summary_parts,
          map { ($self->link_to($_->name => $self->url_for('group_overview', groupid => $_->id)), ', ') } @$groups;
        pop @summary_parts;
    }
    else {
        # add pre-formatted distri and version as Mojo::ByteStream
        _add_distri_and_version_to_summary(\@summary_parts, $formatted_distri, $formatted_version, 1);

        # add distri and version from query parameters as regular strings
        _add_distri_and_version_to_summary(\@summary_parts, $distri, $version, 0);
    }

    my %stash = (
        # build, version, distri are not mandatory and therefore not
        # necessarily come from the search args so they can be undefined.
        build => ref $search_args->{build} eq 'ARRAY' ? join(',', @{$search_args->{build}}) : $search_args->{build},
        distri => $distri,
        version => $version,
        groups => $groups,
        archs => $archs,
        results => $results,
        aggregated => $aggregated,
        aggregate_status => calculate_aggregate_status($aggregated),
        job_ids => $job_ids,
        until => $search_args->{until},
        parallel_children_collapsable_results_sel => $config->{global}->{parallel_children_collapsable_results_sel},
        summary_parts => \@summary_parts,
        max_groups => $config->{misc_limits}->{tests_overview_summary_max_groups} // 7,
        summary_category_query => \%SUMMARY_CATEGORY_QUERY,
        only_distri => $only_distri,
        limit_exceeded => $exceeded_limit,
        meta_mapping => META_MAPPING,
    );
    $self->stash(\%stash);
    $self->respond_to(json => {json => \%stash}, html => {template => 'test/overview'});
}

sub _get_latest_job ($self) {
    my %search_args = (limit => 1);
    for my $arg (OpenQA::Schema::Result::Jobs::SCENARIO_WITH_MACHINE_KEYS, keys %{META_MAPPING()}) {
        my $key = lc $arg;
        next unless defined $self->param($key);
        $search_args{$key} = $self->param($key);
    }
    return $self->schema->resultset('Jobs')->complex_query(%search_args)->first;
}

sub latest ($self) {
    my $job = $self->_get_latest_job();
    return $self->render(text => 'No matching job found', status => HTTP_NOT_FOUND) unless $job;
    $self->stash(testid => $job->id);
    return $self->_show($job);
}

sub latest_badge ($self) { $self->_badge($self->_get_latest_job) }

sub module_fails ($self) {
    return $self->reply->not_found unless defined $self->param('testid') and defined $self->param('moduleid');
    my $module = $self->app->schema->resultset('JobModules')->search(
        {
            job_id => $self->param('testid'),
            name => $self->param('moduleid'),
        })->first;
    return $self->reply->not_found unless defined $module;

    my @needles;

    my $counter = 0;
    my $first_failed_step = 0;
    for my $detail (@{$module->results->{details}}) {
        $counter++;
        next unless ($detail->{result} // '') eq 'fail';
        $first_failed_step = $counter if $first_failed_step == 0;
        push @needles, $_->{name} for @{$detail->{needles}};
    }

    # Fallback to first step
    $first_failed_step = 1 if $first_failed_step == 0;

    $self->render(
        json => {
            first_failed_step => $first_failed_step,
            failed_needles => \@needles
        });
}

sub _add_dependency_to_graph ($dependency_data, $parent_job_id, $child_job_id, $dependency_type) {

    # add edge for chained dependencies
    if (   $dependency_type eq OpenQA::JobDependencies::Constants::CHAINED
        || $dependency_type eq OpenQA::JobDependencies::Constants::DIRECTLY_CHAINED)
    {
        push @{$dependency_data->{edges}}, {from => $parent_job_id, to => $child_job_id};
        return undef;
    }

    # add job to a cluster if dependency is parallel with
    return undef unless ($dependency_type eq OpenQA::JobDependencies::Constants::PARALLEL);

    # check whether the jobs are already parted of a cluster
    my $cluster_by_job = $dependency_data->{cluster_by_job};
    my $job1_cluster_id = $cluster_by_job->{$child_job_id};
    my $job2_cluster_id = $cluster_by_job->{$parent_job_id};

    # merge existing cluster, extend existing cluster or create new cluster
    my $cluster = $dependency_data->{cluster};
    if ($job1_cluster_id && $job2_cluster_id) {
        # both jobs are already part of a cluster: merge clusters unless they're already the same
        return undef if $job1_cluster_id eq $job2_cluster_id;
        my $jobs_to_move = delete $cluster->{$job2_cluster_id};
        push @{$cluster->{$job1_cluster_id}}, @$jobs_to_move;
        $cluster_by_job->{$_} = $job1_cluster_id for @$jobs_to_move;
    }
    elsif ($job1_cluster_id) {
        # only job1 is already in a cluster: move job2 into that cluster, too
        my $cluster = $cluster->{$job1_cluster_id};
        push @$cluster, $parent_job_id;
        $cluster_by_job->{$parent_job_id} = $job1_cluster_id;
    }
    elsif ($job2_cluster_id) {
        # only job2 is already in a cluster: move job1 into that cluster, too
        my $cluster = $cluster->{$job2_cluster_id};
        push @$cluster, $child_job_id;
        $cluster_by_job->{$child_job_id} = $job2_cluster_id;
    }
    else {
        # none of the jobs is already in a cluster: create a new one
        my $new_cluster_id = 'cluster_' . $child_job_id;
        $cluster->{$new_cluster_id} = [$child_job_id, $parent_job_id];
        $cluster_by_job->{$child_job_id} = $new_cluster_id;
        $cluster_by_job->{$parent_job_id} = $new_cluster_id;
    }
}

sub _add_dependency_to_node ($node, $parent, $dependency_type) {
    if (my $key = OpenQA::JobDependencies::Constants::name($dependency_type)) {
        push @{$node->{$key}}, $parent->TEST;
    }
}

sub _add_job (
    $dependency_data, $job, $as_child_of, $preferred_depth,
    $breadth_limit = DEPENDENCY_BREADTH_LIMIT,
    $depth_limit = DEPENDENCY_DEPTH_LIMIT
  )
{

    # add current job; return if already visited
    my $job_id = $job->id;
    my $visited = $dependency_data->{visited};
    return $job_id if $visited->{$job_id};

    # show only the latest child jobs but still require the cloned job to be an actual child
    if ($as_child_of) {
        my $latest_job = $job->latest_job;
        if ($latest_job != $job && $latest_job->is_child_of($as_child_of)) {
            return _add_job($dependency_data, $latest_job, $as_child_of, $preferred_depth);
        }
    }

    my $name = $job->name;
    my ($descendants, $ancestors);
    if (DEPENDENCY_DEBUG_INFO) {
        ($descendants, $ancestors) = ($job->descendants, $job->ancestors);
        $name .= " (ancestors: $ancestors, descendants: $descendants, ";
        $name .= "as child: $as_child_of, preferred depth: $preferred_depth)";
    }
    my %node = (
        id => $job_id,
        label => $job->label,
        name => $name,
        state => $job->state,
        result => $job->result,
        blocked_by_id => $job->blocked_by_id,
    );
    $node{$_} = [] for OpenQA::JobDependencies::Constants::names;
    $visited->{$job_id} = 1;
    push @{$dependency_data->{nodes}}, \%node;

    # add parents
    return $job_id if --$depth_limit <= 0;
    for my $parent ($job->parents->search({}, {rows => $breadth_limit})) {
        my ($parent_job, $dependency_type) = ($parent->parent, $parent->dependency);
        my $parent_job_id
          = _add_job($dependency_data, $parent_job, $as_child_of, $preferred_depth, $breadth_limit, $depth_limit)
          or next;
        _add_dependency_to_graph($dependency_data, $parent_job_id, $job_id, $dependency_type);
        _add_dependency_to_node(\%node, $parent_job, $dependency_type);
    }

    # add children
    for my $child ($job->children->search({}, {rows => $breadth_limit})) {
        # add chained deps only if we're still on the preferred depth to avoid dragging too many jobs into the tree
        next
          if ($ancestors //= $job->ancestors) > $preferred_depth
          && $child->dependency != OpenQA::JobDependencies::Constants::PARALLEL;
        _add_job($dependency_data, $child->child, $job_id, $preferred_depth, $breadth_limit, $depth_limit);
    }

    return $job_id;
}

sub dependencies ($self) {
    # build dependency graph starting from the current job
    my $job = $self->_get_current_job or return $self->reply->not_found;
    my (@nodes, @edges, %cluster);
    my %data = (visited => {}, nodes => \@nodes, edges => \@edges, cluster => \%cluster, cluster_by_job => {});
    _add_job(\%data, $job, 0, $job->ancestors);
    $self->render(json => {nodes => \@nodes, edges => \@edges, cluster => \%cluster});
}

sub investigate ($self) {
    return $self->reply->not_found unless my $job = $self->_get_current_job;
    my $git_limit = OpenQA::App->singleton->config->{global}->{job_investigate_git_log_limit} // HTTP_OK;
    my $strict = $self->param('strict') // '1';
    my $isolation_keys = $strict && $strict ne '0' ? undef : [];
    my $investigation = $job->investigate(git_limit => $git_limit, isolation_keys => $isolation_keys);
    $self->render(json => $investigation);
}

1;
