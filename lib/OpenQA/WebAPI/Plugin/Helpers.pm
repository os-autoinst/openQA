# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Plugin::Helpers;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use Mojo::ByteStream;
use OpenQA::Constants qw(JOBS_OVERVIEW_SEARCH_CRITERIA MAX_RESTART_FILTER_JOINS);
use OpenQA::Schema;
use OpenQA::Utils qw(bugurl human_readable_size render_escaped_refs href_to_bugref);
use OpenQA::Events;
use OpenQA::Jobs::Constants qw(
  EXECUTION_STATES PRE_EXECUTION_STATES ABORTED_RESULTS FAILED NOT_COMPLETE_RESULTS
  COMPLETE NOT_COMPLETE ABORTED COMPLETE_RESULTS
  OK NOT_OK OK_RESULTS NOT_OK_RESULTS
  PRE_EXECUTION EXECUTION FINAL FINAL_STATES
  META_RESULTS META_STATES META_MAPPING
);
use Text::Glob qw(glob_to_regex_string);
use List::Util qw(any min);
use Feature::Compat::Try;

my %THEME_SETTINGS = (light => 1, dark => 1, detect => 1);
my %SEASONAL_DECORATION_SETTINGS = (auto => 1, on => 1, off => 1);

sub register ($self, $app, $config) {
    $app->helper(label_from_const => sub ($c, $val) { ucfirst $val =~ tr/_/ /r });
    $app->helper(
        format_time => sub ($c, $timedate, $format = undef) {
            return unless $timedate;
            $format ||= '%Y-%m-%d %H:%M:%S %z';
            return $timedate->strftime($format);
        });

    $app->helper(format_time_duration => \&_format_time_duration);

    $app->helper(bugurl_for => sub ($c, $bugref = undef) { bugurl($bugref) });

    $app->helper(
        bugicon_for => sub ($c, $text, $bug = undef) {
            my $css_class = ($text =~ /(poo|gh)#/) ? 'label_bug fa-solid fa-bolt' : 'label_bug fa-solid fa-bug';
            $css_class .= ' bug_closed' if $bug && !$bug->open;
            return $css_class;
        });

    $app->helper(
        bugtitle_for => sub ($c, $bugid, $bug = undef) {
            my $text = "Bug referenced: $bugid";
            $text .= "\n" . $bug->title if $bug && $bug->existing && $bug->title;
            return $text;
        });

    $app->helper(bug_report_actions => sub ($c, %args) { $c->include_branding('external_reporting', %args) });
    $app->helper(human_readable_size => sub ($c, $size) { human_readable_size($size) });

    $app->helper(
        stepaction_for => sub ($c, $title, $url, $icon, $class = '') {
            my $icons = $c->t(i => (class => "step_action fa-solid $icon fa-lg fa-stack-1x"))
              . $c->t(i => (class => 'new fa-solid fa-plus fa-stack-1x'));
            my $content = $c->t(span => (class => 'fa-stack') => sub { $icons });
            return $c->link_to($url => (title => $title, class => $class) => sub { $content });
        });

    $app->helper(
        steploglink_for => sub ($c, $title, $url, $icon, $class = '') {
            my $icons = $c->t(i => (class => "step_action fa-regular fa-lg fa-stack-1x $icon"));
            my $content = $c->t(span => (class => 'fa-stack') => sub { $icons });
            return $c->link_to($url => (title => $title, class => $class) => sub { $content });
        });

    $app->helper(
        stepvideolink_for => sub ($c, $testid, $file_name, $frametime) {
            my $t = sprintf '&t=%s,%s', $frametime->[0], $frametime->[1];
            my $url = $c->url_for('video', testid => $testid)->query(filename => $file_name) . $t;
            my $icon = 'fa-file-video';
            my $icons = $c->t(i => (class => "fa-regular fa-lg fa-stack-1x $icon"));
            my $content = $c->t(span => (class => 'fa-stack') => sub { $icons });
            return $c->link_to($url => (title => 'Jump to video', class => 'step_action') => sub { $content });
        });

    $app->helper(rendered_refs_no_shortening => sub ($c, $text) { render_escaped_refs($text) });

    $app->helper(current_job_group => \&_current_job_group);

    $app->helper(current_job => sub ($c) { $c->stash('job') });
    # the cookies are not signed, so only accept known values
    $app->helper(current_theme => sub ($c) { _appearance_cookie($c, theme => \%THEME_SETTINGS, 'light') });
    $app->helper(
        seasonal_decorations => sub ($c) {
            _appearance_cookie($c, seasonal_decorations => \%SEASONAL_DECORATION_SETTINGS, 'auto');
        });
    $app->helper(is_seasonal_period => sub ($c = undef) { (localtime)[4] == 9 });
    $app->helper(
        seasonal_decorations_enabled => sub ($c) {
            my $mode = $c->seasonal_decorations;
            $mode eq 'on' || ($mode eq 'auto' && $c->is_seasonal_period);
        });
    $app->helper(is_operator_js => sub ($c) { Mojo::ByteStream->new($c->helpers->is_operator ? 'true' : 'false') });
    $app->helper(is_admin_js => sub ($c) { Mojo::ByteStream->new($c->helpers->is_admin ? 'true' : 'false') });

    $app->helper(
        # Just like 'include', but includes the template with the given
        # name from the correct directory for the 'branding' config setting
        # falls back to 'plain' if brand doesn't include the template, so
        # allowing partial brands
        include_branding => sub ($c, $name, %args) {
            my $path = 'branding/' . $c->app->config->{global}->{branding} . "/$name";
            my $ret = $c->render_to_string($path, %args);
            return $ret if defined $ret;
            return $c->render_to_string("branding/plain/$name", %args);
        });

    $app->helper(
        icon_url => sub ($c, $icon) {
            my $icon_asset = $c->app->asset->processed($icon)->[0];
            die "Could not find icon '$icon' in assets" unless $icon_asset;
            return $c->url_for(assetpack => $icon_asset->TO_JSON);
        });

    $app->helper(favicon_url => \&_favicon_url);
    $app->helper(status_border_class => \&_status_border_class);

    $app->helper(
        # generate popover help button with title, content and optional details_url
        # Examples:
        #   help_popover 'Help for me' => 'This is me'
        #   help_popover 'Help for button' => 'Do not press this button!', 'http://nuke.me' => 'Nuke'
        help_popover =>
          sub ($c, $title, $content, $details_url = undef, $details_text = undef, $placement = undef, @args) {
            my $class = 'help_popover fa-solid fa-circle-question';
            if ($details_url) {
                $content
                  .= '<p>See '
                  . $c->link_to($details_text ? $details_text : here => $details_url, target => 'blank')
                  . ' for details</p>';
            }
            my %d = ('bs-toggle' => 'popover', 'bs-trigger' => 'focus', 'bs-title' => $title, 'bs-content' => $content);
            $d{placement} = $placement if $placement;
            return $c->t(a => (tabindex => 0, class => $class, role => 'button', data => \%d, @args));
          });



    $app->helper(
        badge_markdown_copy_button => sub ($c, $id, $markdown, $outer_classes = 'd-inline') {
            my $button = $c->t(
                button => (
                    class => "btn btn-sm btn-outline-secondary copy-badge-btn $outer_classes",
                    type => 'button',
                    id => "badgeCopyButton-$id",
                    'data-clipboard-text' => $markdown,
                    'data-bs-toggle' => 'tooltip',
                    title => 'Copy Markdown snippet to embed this status badge'
                ) => sub {
                    $c->t(i => (class => 'fa-solid fa-image') => '') . ' Badge';
                });
            return Mojo::ByteStream->new($button);
        });

    $app->helper(
        help_popover_todo => sub ($c) {
            $c->help_popover(
                'Help for the <em>TODO</em>-filter',
                '<p>Shows only jobs that need to be labeled for the black review badge to show up</p>',
                'https://open.qa/docs/#review-badges',
                'documentation about review badges'
            );
        });

    $app->helper(
        job_group_ignored_info => sub ($c, $group, $is_parent) {
            my $ignored_groups = $c->app->ignored_groups;
            my $ignored_by_config = $ignored_groups->{$group->name}
              || (!$is_parent && $group->parent && $ignored_groups->{$group->parent->name});
            my $ignored_title = 'Exclude from evaluation for the main dashboard page';
            if ($ignored_by_config) {
                my $reason = $ignored_groups->{$group->name} ? 'the group name' : 'the parent group name';
                $ignored_title
                  = "Excluded from evaluation for the main dashboard page because $reason is configured in the 'ignored_job_groups' ini file setting";
            }
            return {ignored_by_config => $ignored_by_config, ignored_title => $ignored_title};
        });

    $app->helper(
        # emit_event helper, adds user, connection to events
        emit_event => sub ($c, $event, $data = undef) {
            die 'Missing event name' unless $event;
            my $user = $c->current_user ? $c->current_user->id : undef;
            return OpenQA::Events->singleton->emit($event, [$user, $c->tx->connection, $event, $data]);
        });

    $app->helper(text_with_title => sub ($c, $text) { $c->tag('span', title => $text, $text) });

    my %progress_bar_query_by_key = (
        unfinished => [state => [EXECUTION_STATES, PRE_EXECUTION_STATES]],
        skipped => [result => [ABORTED_RESULTS]],
        failed => [result => [FAILED, NOT_COMPLETE_RESULTS]],
    );
    $app->helper(
        build_progress_bar_section => sub ($c, $key, $res, $max, $params, $class = '') {
            return '' unless $res;
            my $url = $params->{url};
            my $text = "$res $key";
            my $link_or_text = $url
              ? sub {
                $url->query(@{$progress_bar_query_by_key{$key} // [result => $key]});
                $c->tag('a', href => $url->query($params->{query_params}), $text);
              }
              : $text;
            return $c->tag(
                'div',
                class => "progress-bar progress-bar-$key $class",
                style => 'width: ' . ($res * 100 / $max) . '%;',
                role => 'progressbar',
                'aria-label' => "progress-bar-$key",
                'aria-valuenow' => $res * 100 / $max,
                'aria-valuemin' => '0',
                'aria-valuemax' => '100',
                $link_or_text
            );
        });

    $app->helper(
        build_progress_bar_title => sub ($c, $res) {
            my @keys = qw(passed unfinished softfailed failed skipped total);
            return join "\n", map { "$_: $res->{$_}" } grep { $res->{$_} } @keys;
        });

    $app->helper(
        group_link_menu_entry => sub ($c, $group) {
            return $c->tag(
                'li',
                $c->link_to(
                    $group->name => $c->url_for('group_overview', groupid => $group->id) => class => 'dropdown-item'
                ));
        });

    $app->helper(
        comment_icon => sub ($c, $jobid, $comment_count = undef) {
            return '' unless $comment_count;
            return $c->link_to(
                $c->url_for('test', testid => $jobid) . '#' . comments => sub {
                    $c->tag(
                        'i',
                        class => 'test-label label_comment fa-solid fa-comment',
                        title => $comment_count . ($comment_count != 1 ? ' comments available' : ' comment available'));
                });
        });

    $app->helper(populate_hash_with_needle_timestamps_and_urls => \&_populate_hash_with_needle_timestamps_and_urls);

    $app->helper(
        popover_link => sub ($c, $text, $url = undef) {
            return $text unless $url;
            return "<a href='$url'>$text</a>";
        });

    $app->helper(
        setting_link => sub ($c, $uri, $jobid = undef) {
            my $uri_link = $uri =~ m{^https?://} ? $uri : "$jobid/settings/$uri";
            return $c->link_to($uri => $uri_link);
        });

    $app->helper(find_job_or_render_not_found => \&_find_job_or_render_not_found);
    $app->helper(
        'reply.gru_result' => sub ($c, $result, $error_code = 200) {
            return unless $c->tx;
            return $c->render(json => $result, status => $error_code);
        });

    $app->helper('reply.validation_error' => \&_validation_error);
    $app->helper('reply.openapi_validate' => \&_openapi_validate);

    $app->helper(compose_job_overview_search_args => \&_compose_job_overview_search_args);
    $app->helper(every_non_empty_param => \&_every_non_empty_param);
    $app->helper(every_key_value_param => \&_every_key_value_param);
    $app->helper(compute_overview_filtering_params => \&_compute_overview_filtering_params);
    $app->helper(groups_for_globs => \&_groups_for_globs);
    $app->helper(param_hash => \&_param_hash);
    $app->helper(link_key_exists => sub ($c, $value) { exists $c->app->config->{settings_ui_links}->{$value} });

    $app->helper(
        render_testfile => sub ($c, $name) {
            $c->param('filename') ? $c->render($name) : $c->reply->not_found;
        });

    $app->helper(
        pagination_links_header => sub ($c, $limit, $offset, $has_more) {
            my $url = $c->url_with->query({limit => $limit})->to_abs;
            my $links = {first => $url->clone->query({offset => 0})};
            $links->{next} = $url->clone->query({offset => $offset + $limit}) if $has_more;
            $links->{prev} = $url->clone->query({offset => $limit > $offset ? 0 : $offset - $limit}) if $offset > 0;
            $c->res->headers->links($links);
        });

    $app->helper(regex_problem => \&_regex_problem);

    $app->helper(
        log_url => sub ($c, $testid, $resultfile, $is_userfile = 1) {
            my $url = $c->url_for('test_file', testid => $testid, filename => $resultfile);
            return _domain_url_for($c, $url, $is_userfile);
        });
}

sub _format_time_duration ($c, $timedate = undef) {
    return undef unless $timedate;
    if ($timedate->days() > 0) {
        return sprintf '%d days %02d:%02d hours', $timedate->days(), $timedate->hours(), $timedate->minutes();
    }
    elsif ($timedate->hours() > 0) {
        return sprintf '%02d:%02d hours', $timedate->hours(), $timedate->minutes();
    }
    return sprintf '%02d:%02d minutes', $timedate->minutes(), $timedate->seconds();
}

sub _appearance_cookie ($c, $name, $allowed, $default) {
    my $value = $c->cookie($name) // '';
    return $allowed->{$value} ? $value : $default;
}

sub _current_job_group ($c) {
    my $job = $c->stash('job') or return undef;
    my $distri = $c->stash('distri');
    my $build = $c->stash('build');
    my $version = $c->stash('version');
    my $group_id = $job->group_id;
    return undef if !$group_id && !($distri && $build && $version);

    my %query = (build => $build, distri => $distri, version => $version);
    my ($crumbs, $overview_text);
    if ($group_id) {
        $query{groupid} = $group_id;
        $crumbs .= "\n<li id='current-group-overview'>";
        $crumbs
          .= $c->link_to($c->url_for('group_overview', groupid => $group_id) => (class => 'dropdown-item') =>
              sub { return $job->group->name . ' (current)' });
        $crumbs .= '</li>';
        $overview_text = 'Build ' . $job->BUILD;
    }
    else {
        $overview_text = qq{Build $build\@$distri $version};
    }
    my $overview_url = $c->url_for('tests_overview')->query(%query);

    $crumbs .= "\n<li id='current-build-overview'>";
    $crumbs .= $c->link_to($overview_url => (class => 'dropdown-item') =>
          sub { '<i class="fa-solid fa-arrow-right"></i> ' . $overview_text });
    $crumbs .= '</li>';
    $crumbs .= "\n<li role='separator' class='dropdown-divider'></li>\n";
    return Mojo::ByteStream->new($crumbs);
}

sub _favicon_url ($c, $suffix) {
    if (my $job = $c->stash('job')) {
        my $status = $job->status;
        return $c->icon_url("logo-$status$suffix");
    }
    if (my $agg_status = $c->stash('aggregate_status')) {
        $agg_status = 'aborted' if $agg_status eq 'cancelled';
        return $c->icon_url("logo-aggregate-$agg_status$suffix") if $agg_status ne 'none';
    }
    return $c->icon_url("logo$suffix");
}

sub _status_border_class ($c, $status) {
    state $status_border_class = {
        running => 'border-primary',
        scheduled => 'border-info',
        blocked => 'border-info',
        softfailed => 'border-warning',
        failed => 'border-danger',
        not_complete => 'border-danger',
        passed => 'border-success',
        aborted => 'border-secondary',
        cancelled => 'border-secondary',
        none => 'border-secondary',
    };
    return $status_border_class->{$status} // 'border-secondary';
}

sub _populate_hash_with_needle_timestamps_and_urls ($c, $needle, $hash) {
    $hash->{last_seen} = $needle ? $needle->last_seen_time_fmt : 'unknown';
    $hash->{last_match} = $needle ? $needle->last_matched_time_fmt : 'unknown';
    return $hash unless $needle;
    if (my $last_seen_module_id = $needle->last_seen_module_id) {
        $hash->{last_seen_link} = $c->url_for(
            'admin_needle_module',
            module_id => $last_seen_module_id,
            needle_id => $needle->id
        );
    }
    if (my $last_matched_module_id = $needle->last_matched_module_id) {
        $hash->{last_match_link} = $c->url_for(
            'admin_needle_module',
            module_id => $last_matched_module_id,
            needle_id => $needle->id
        );
    }
    return $hash;
}

sub _regex_problem ($c, $regexes, $context = undef) {
    my $regex_problem;
    for my $regex_string (@$regexes) {
        # treat regex warnings as fatal as apparently not all problems are fatal errors
        # note: We should not leave those warnings unhandled as they would end up in the log.
        #       An example for such a warning is "$* matches null string many times in regex".
        use warnings FATAL => 'regexp';
        # test regex compilation and matching as some problems are only warned about when matching
        try { '' =~ qr/$regex_string/ }
        catch ($e) {
            # strip last part of error/warning as it does not contain anything useful for the user
            $regex_problem = $e;
            $regex_problem =~ s{/ at .*}{}s;
            last;
        }
    }
    return $regex_problem && $context ? "$context: $regex_problem" : $regex_problem;
}

sub _domain_url_for ($c, $url, $is_userfile) {
    if ($is_userfile and my $file_domain = $c->app->config->{global}->{file_domain}) {
        $url->host($file_domain);
        $url->scheme($c->req->url->scheme // 'http');
    }
    return $url;
}

# returns the search args for the job overview according to the parameter of the specified controller
sub _compose_job_overview_search_args ($c) {
    my %search_args;

    my $v = $c->validation;
    $v->optional($_, 'not_empty') for JOBS_OVERVIEW_SEARCH_CRITERIA;
    $v->optional('comment');
    $v->optional('groupid')->num(0, undef);
    $v->optional('min_restarts')->num(1, undef);
    $v->optional('modules', 'comma_separated');
    $v->optional('flavor', 'comma_separated');
    $v->optional('limit', 'not_empty')->num(1, undef);
    $v->optional('job_setting', 'not_empty')->like(qr/.+=.*/);
    $v->optional('t')->datetime;

    # add simple query params to search args
    for my $arg (qw(distri version flavor test)) {
        next unless $v->is_valid($arg);
        my @params = @{$v->every_param($arg) // []};
        $search_args{$arg} = @params == 1 ? $params[0] : {-in => \@params} if @params;
    }

    # handle build separately
    my $build = $v->every_param('build');
    $search_args{build} = $build if $build && @$build;

    my $modules = $v->every_param('modules');
    $search_args{modules} = $modules if $modules && @$modules;
    my $result = $v->every_param('modules_result');
    $search_args{modules_result} = $result if $result && @$result;

    # allow filtering by regular expression
    my $regexp = $v->every_param('module_re');
    $search_args{module_re} = shift @$regexp if $regexp && @$regexp;

    # add group query params to search args
    # (By 'every_param' we make sure to use multiple values for groupid and
    # group at the same time as a logical or, i.e. all specified groups are
    # returned.)
    my $schema = $c->schema;
    my @groups;
    if ($v->is_valid('groupid') || $v->is_valid('group')) {
        my @group_id_search = map { {id => $_} } @{$v->every_param('groupid')};
        my @group_name_search = map { {name => $_} } @{$v->every_param('group')};
        my @search_terms = (@group_id_search, @group_name_search);
        @groups = $schema->resultset('JobGroups')->search(\@search_terms)->all;
        if (!@groups) {
            my %json_error = (json => {error => 'Group does not exist'}, status => 400);
            if ($c->req->url->path =~ m{^/api/}) {
                $c->render(%json_error);
                return undef;
            }
            $c->stash(error_message => 'Group does not exist');
            $c->respond_to(
                json => \%json_error,
                any => sub { $c->render(template => 'main/specific_not_found', status => 400) });
            return undef;
        }
    }

    else {
        my $groups = $c->groups_for_globs;
        if (defined $groups) { @groups = @$groups }
        else { $search_args{groupids} = [0] }
    }

    # add flash message if optional "groupid" parameter is invalid
    $c->stash(flash_error => 'Specified "groupid" is invalid and therefore ignored.')
      if $c->param('groupid') && !$v->is_valid('groupid');

    # determine build number
    _determine_job_overview_build($c, \%search_args, \@groups);

    # limit results to return one row more than the configured/specified limit so we know when the limit is exceeded
    my $configured_limit = $c->app->config->{misc_limits}->{tests_overview_max_jobs};
    $search_args{limit} = ($v->is_valid('limit') ? min($configured_limit, $v->param('limit')) : $configured_limit) + 1;

    # exclude jobs which are already cloned by setting scope for OpenQA::Jobs::complex_query() unless t param is used
    if (my $until = $v->param('t')) { $search_args{until} = $until }
    else { $search_args{scope} = 'current' }

    # allow filtering by job ID
    my $ids = $v->every_param('id');
    $search_args{id} = $ids if $ids && @$ids;
    # note: filter for results, states and failed modules are applied after the initial search
    #       so old jobs are not revealed by applying those filters

    # allow filtering by group ID or group name
    $search_args{groupids} = [map { $_->id } @groups] if @groups;

    # allow filtering by comment text
    if (my $c = $v->param('comment')) { $search_args{comment_text} = $c }

    # allow filtering by job settings
    $search_args{filters} = $c->compute_overview_filtering_params;
    $search_args{job_settings} = $c->every_key_value_param('job_setting');

    return (\%search_args, \@groups);
}

sub _determine_job_overview_build ($c, $search_args, $groups) {
    return if $search_args->{build};

    my $schema = $c->schema;
    if (@$groups) {
        my %builds;
        for my $group (@$groups) {
            my $last_build = $schema->resultset('Jobs')->latest_build(%$search_args, groupid => $group->id) or next;
            $builds{$last_build}++;
        }
        $search_args->{build} = [sort keys %builds] if %builds;
    }
    else {
        my $build = $schema->resultset('Jobs')->latest_build(%$search_args);
        $search_args->{build} = $build if $build;
    }

    # print debug output
    if (@$groups == 0) {
        $c->app->log->debug('No build and no group specified, will lookup build based on the other parameters');
    }
    elsif (@$groups == 1) {
        $c->app->log->debug('Only one group but no build specified, searching for build');
    }
    else {
        $c->app->log->info('More than one group but no build specified, selecting all latest builds in groups');
    }
}

sub _every_non_empty_param ($c, $param_key) {
    [map { split /,/ } @{$c->every_param($param_key)}]
}

sub _every_key_value_param ($c, $param_key) {
    return {map { split /=/, $_, 2 } @{$c->validation->every_param($param_key)}};
}

sub _compute_overview_filtering_params ($c) {
    my $states = $c->every_non_empty_param('state');
    my $results = $c->every_non_empty_param('result');
    my $states_not = $c->every_non_empty_param('state__not');
    my $results_not = $c->every_non_empty_param('result__not');

    # expansion of meta-values
    my $expand = sub ($params, $meta) {
        [map { $meta->{$_} ? @{$meta->{$_}} : $_ } @$params]
    };
    $states = $expand->($states, META_MAPPING->{state});
    $results = $expand->($results, META_MAPPING->{result});
    $states_not = $expand->($states_not, META_MAPPING->{state});
    $results_not = $expand->($results_not, META_MAPPING->{result});

    my $archs = $c->every_non_empty_param('arch');
    my $machines = $c->every_non_empty_param('machine');
    my $failed_modules = $c->every_non_empty_param('failed_modules');
    my $min_restarts = $c->validation->param('min_restarts');
    my $capped_restarts = $min_restarts ? min($min_restarts, MAX_RESTART_FILTER_JOINS) : 0;
    my @conds = (
        (
            $min_restarts
            ? \[
                'EXISTS (
                    WITH RECURSIVE job_restart_chain AS (
                        SELECT id AS ancestor_id, 1 AS level
                        FROM jobs
                        WHERE clone_id = me.id
                        UNION ALL
                        SELECT j.id AS ancestor_id, c.level + 1 AS level
                        FROM jobs j
                        JOIN job_restart_chain c ON j.clone_id = c.ancestor_id
                        WHERE c.level < ?
                    )
                    SELECT 1 FROM job_restart_chain WHERE level >= ? LIMIT 1
                )',
                ($capped_restarts) x 2
              ]
            : ()
        ),
        (@$states ? {'me.state' => {-in => $states}} : ()),
        (@$results ? {'me.result' => {-in => $results}} : ()),
        (@$states_not ? {'me.state' => {-not_in => $states_not}} : ()),
        (@$results_not ? {'me.result' => {-not_in => $results_not}} : ()),
        (@$failed_modules ? {'me.result' => FAILED} : ()),
        (@$archs ? {ARCH => {-in => $archs}} : ()),
        (@$machines ? {MACHINE => {-in => $machines}} : ()),
    );
    return \@conds;
}

sub _groups_for_globs ($c) {
    my $v = $c->validation;
    $v->optional($_, 'not_empty') for qw(group_glob not_group_glob);

    my $group_glob = [split /\s*,\s*/, $v->param('group_glob') // ''];
    my $not_group_glob = [split /\s*,\s*/, $v->param('not_group_glob') // ''];

    # use globs to filter job groups, first include all groups that match "group_glob" values, and then exclude those
    # that also match "not_group_glob" values
    my @groups;
    if (@$group_glob || @$not_group_glob) {
        my @inclusive = map { qr/^$_$/i } map { glob_to_regex_string($_) } @$group_glob;
        my @exclusive = map { qr/^$_$/i } map { glob_to_regex_string($_) } @$not_group_glob;
        @groups = $c->schema->resultset('JobGroups')->all;
        @groups = grep { _match_group(\@inclusive, $_) } @groups if @inclusive;
        @groups = grep { !_match_group(\@exclusive, $_) } @groups if @exclusive;

        # No matches at all needs to be a special case to be handled gracefully by the caller
        return undef unless @groups;
    }

    return \@groups;
}

sub _match_group ($regexes, $group) {
    my $name = $group->name;
    return any { $name =~ $_ } @$regexes;
}

sub _param_hash ($c, $name) {
    my $v = $c->validation;
    $v->optional($name, 'comma_separated', 'not_empty');
    my $values = $v->every_param($name);
    return @$values ? {map { $_ => 1 } @$values} : undef;
}

sub _find_job_or_render_not_found ($c, $job_id, $query_settings = {}) {
    my $job = $c->schema->resultset('Jobs')->find(int($job_id), $query_settings);
    return $job if $job;
    $c->render(json => {error => 'Job does not exist'}, status => 404);
    return undef;
}

sub _validation_error ($c, $args = {}) {
    my $format = $args->{format} // 'text';
    my @errors;
    for my $parameter (@{$c->validation->failed}) {
        push @errors, exists($c->validation->input->{$parameter}) ? "$parameter invalid" : "$parameter missing";
    }
    my $error = 'Erroneous parameters (' . join(', ', @errors) . ')';
    return $c->render(json => {error => $error}, status => 400) if $format eq 'json';
    return $c->render(text => $error, status => 400);
}

sub _openapi_validate ($c) {
    return 1 unless my @errors = $c->openapi->validate;
    my %errors;
    for my $error (@errors) {
        my $path = $error->path =~ s{^/}{}r;
        $path =~ tr{/}{_};
        $errors{$path} = {message => $error->message};
    }
    my $failed = join(', ', map { "$_: $errors{$_}->{message}" } sort keys %errors);
    my $msg = "Erroneous parameters ($failed)";
    $c->render(json => {error_status => 400, error => $msg, details => \%errors}, status => 400);
    return 0;
}

1;
