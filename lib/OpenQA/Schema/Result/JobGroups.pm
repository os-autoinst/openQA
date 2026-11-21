# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Schema::Result::JobGroups;

use Mojo::Base 'DBIx::Class::Core', -signatures;
use OpenQA::App;
use OpenQA::Markdown 'markdown_to_html';
use OpenQA::JobGroupDefaults;
use OpenQA::Jobs::Constants;
use Class::Method::Modifiers;
use OpenQA::Log qw(log_debug);
use OpenQA::Utils qw(parse_tags_from_comments regex_match archive_marker_error);
use Date::Format 'time2str';
use OpenQA::YAML 'dump_yaml';
use OpenQA::Constants qw(BUILD_SORT_BY_NAME);
use Storable 'dclone';
use Text::Diff 'diff';
use Time::Seconds;

__PACKAGE__->table('job_groups');
__PACKAGE__->load_components(qw(Timestamps));

__PACKAGE__->add_columns(
    id => {
        data_type => 'bigint',
        is_auto_increment => 1,
    },
    name => {
        data_type => 'text',
        is_nullable => 0,
    },
    parent_id => {
        data_type => 'bigint',
        is_foreign_key => 1,
        is_nullable => 1,
    },
    size_limit_gb => {
        data_type => 'integer',
        is_nullable => 1,
    },
    exclusively_kept_asset_size => {
        data_type => 'bigint',
        is_nullable => 1,
    },
    keep_logs_in_days => {
        data_type => 'integer',
        is_nullable => 1,
    },
    keep_important_logs_in_days => {
        data_type => 'integer',
        is_nullable => 1,
    },
    keep_results_in_days => {
        data_type => 'integer',
        is_nullable => 1,
    },
    keep_important_results_in_days => {
        data_type => 'integer',
        is_nullable => 1,
    },
    keep_jobs_in_days => {
        data_type => 'integer',
        is_nullable => 1,
    },
    keep_important_jobs_in_days => {
        data_type => 'integer',
        is_nullable => 1,
    },
    default_priority => {
        data_type => 'integer',
        is_nullable => 1,
    },
    sort_order => {
        data_type => 'integer',
        is_nullable => 1,
    },
    description => {
        data_type => 'text',
        is_nullable => 1,
    },
    template => {
        data_type => 'text',
        is_nullable => 1,
    },
    build_version_sort => {
        data_type => 'integer',
        default_value => BUILD_SORT_BY_NAME,
        is_nullable => 0,
    },
    carry_over_bugrefs => {
        data_type => 'boolean',
        is_nullable => 1,
    },
    ignore_on_dashboard => {
        data_type => 'boolean',
        default_value => 0,
        is_nullable => 0,
    },
    always_show_version => {
        data_type => 'boolean',
        is_nullable => 1,
    });

__PACKAGE__->add_unique_constraint([qw(name parent_id)]);

__PACKAGE__->add_timestamps;
__PACKAGE__->set_primary_key('id');
__PACKAGE__->has_many(jobs => 'OpenQA::Schema::Result::Jobs', 'group_id');
__PACKAGE__->has_many(comments => 'OpenQA::Schema::Result::Comments', 'group_id', {order_by => 'id'});
__PACKAGE__->belongs_to(
    parent => 'OpenQA::Schema::Result::JobGroupParents',
    'parent_id', {join_type => 'left', on_delete => 'SET NULL'});
__PACKAGE__->has_many(job_templates => 'OpenQA::Schema::Result::JobTemplates', 'group_id');

sub _get_column_or_default ($self, $column, $setting) {
    if (defined(my $own_value = $self->get_column($column))) {
        return $own_value;
    }
    if (defined(my $parent = $self->parent)) {
        my $parent_column = 'default_' . $column;
        return $self->parent->$parent_column();
    }
    my $config = OpenQA::App->singleton->config;
    my $limits = $self->in_storage ? $config->{default_group_limits} : $config->{no_group_limits};
    return $limits->{$setting};
}

around size_limit_gb => sub ($orig, $self) {
    if (defined(my $own_value = $self->get_column('size_limit_gb'))) {
        return $own_value;
    }
    return OpenQA::App->singleton->config->{default_group_limits}->{asset_size_limit};

    # note: In contrast to other cleanup-related properties the limit for assets is not inherited from
    #       the parent group. So the default is directly read from the config.
};

around keep_logs_in_days => sub ($orig, $self) {
    return $self->_get_column_or_default('keep_logs_in_days', 'log_storage_duration');
};

around keep_important_logs_in_days => sub ($orig, $self) {
    return $self->_get_column_or_default('keep_important_logs_in_days', 'important_log_storage_duration');
};

around keep_results_in_days => sub ($orig, $self) {
    return $self->_get_column_or_default('keep_results_in_days', 'result_storage_duration');
};

around keep_important_results_in_days => sub ($orig, $self) {
    return $self->_get_column_or_default('keep_important_results_in_days', 'important_result_storage_duration');
};

around keep_jobs_in_days => sub ($orig, $self) {
    return $self->_get_column_or_default('keep_jobs_in_days', 'job_storage_duration');
};

around keep_important_jobs_in_days => sub ($orig, $self) {
    return $self->_get_column_or_default('keep_important_jobs_in_days', 'important_job_storage_duration');
};

around default_priority => sub ($orig, $self) {
    return $self->get_column('default_priority')
      // ($self->parent ? $self->parent->default_priority : OpenQA::JobGroupDefaults::PRIORITY);
};

around carry_over_bugrefs => sub ($orig, $self) {
    return $self->get_column('carry_over_bugrefs')
      // ($self->parent ? $self->parent->carry_over_bugrefs : OpenQA::JobGroupDefaults::CARRY_OVER_BUGREFS);
};

around always_show_version => sub ($orig, $self) {
    return $self->get_column('always_show_version')
      // ($self->parent ? $self->parent->always_show_version : OpenQA::JobGroupDefaults::ALWAYS_SHOW_VERSION);
};

sub rendered_description ($self) {
    return undef unless my $desc = $self->description;
    return Mojo::ByteStream->new(markdown_to_html($desc));
}

sub full_name ($self) {
    if (my $parent = $self->parent) {
        return $parent->name . ' / ' . $self->name;
    }
    return $self->name;
}

sub matches_nested ($self, $regex) { regex_match $regex, $self->full_name }

# check the group comments for important builds
sub important_builds ($self) {
    if (my $cached = $self->{_important_builds}) { return $cached }

    # determine relevant comments including those on the parent-level
    # note: Assigning to scalar first because ->comments would return all results at once when
    #       called in an array-context.
    my $not_an_array = $self->comments;
    my @comments = ($not_an_array);
    if (my $parent = $self->parent) {
        my $not_an_array = $parent->comments;
        push @comments, $not_an_array;
    }

    # look for "important" tags in the comments
    my (%with_version, %without_version);
    for my $comments (@comments) {
        while (my $comment = $comments->next) {
            my ($build, $type, $desc, $version) = $comment->tag;
            next unless $build;
            my $tag_id = $version ? "$version-$build" : $build;
            my $res = $version ? \%with_version : \%without_version;
            if ($type eq 'important') {
                $res->{$tag_id} = 1;
            }
            elsif ($type eq '-important') {
                delete $res->{$tag_id};
            }
        }
    }
    return $self->{_important_builds} = [[sort keys %with_version], [sort keys %without_version]];
}

sub _find_expired_jobs ($self, $keep_in_days, $keep_important_in_days, $preserved_important_jobs_out = undef) {
    return undef unless $keep_in_days;    # 0 means forever

    my $now = time;
    my $timecond = {'<' => time2str('%Y-%m-%d %H:%M:%S', $now - ONE_DAY * $keep_in_days, 'UTC')};

    # filter out linked jobs
    # note: As we use this function also for the homeless group (with id=null), we can't use $self->jobs, but
    #       need to add it directly.
    my $jobs = $self->result_source->schema->resultset('Jobs');
    my ($important_builds_with_version, $important_builds_without_version) = @{$self->important_builds};
    my @group_cond = ('me.group_id' => $self->id);
    my @not_important_cond = (
        TAG_ID_COLUMN, => {-not_in => $important_builds_with_version},
        BUILD => {-not_in => $important_builds_without_version});
    my @linked_jobs_cond = (text => {like => 'label:linked%'}, 'me.t_created' => $timecond, @group_cond);
    my @linked_jobs_search = ({@not_important_cond, @linked_jobs_cond}, {order_by => 'me.id', join => 'comments'});
    my @linked_job_ids = map { $_->id } $jobs->search(@linked_jobs_search)->all;

    # define condition for expired jobs in unimportant builds
    my @ors = ({@not_important_cond, 'me.t_created' => $timecond, id => {-not_in => \@linked_job_ids}});

    # define condition for expired jobs in important builds
    my ($important_timestamp, @important_cond);
    if ($keep_important_in_days) {
        $important_timestamp = time2str('%Y-%m-%d %H:%M:%S', $now - ONE_DAY * $keep_important_in_days, 'UTC');
        @important_cond = (
            -or => [
                TAG_ID_COLUMN, => {-in => $important_builds_with_version},
                BUILD => {-in => $important_builds_without_version},
                id => {-in => \@linked_job_ids}]);
        push @ors, {@important_cond, 'me.t_created' => {'<' => $important_timestamp}};
    }

    # make additional query for jobs not being expired because they're important
    if ($preserved_important_jobs_out) {
        my @time_conds = ({'me.t_created' => $timecond});
        push @time_conds, {'me.t_created' => {'>=' => $important_timestamp}} if $important_timestamp;
        my @can_archive = (archived => 0, state => {-in => [FINAL_STATES]});
        my %conds = (@important_cond, @group_cond, -and => \@time_conds, @can_archive);
        push @$preserved_important_jobs_out, $jobs->search(\%conds, {order_by => qw(id)});
    }

    # make query for expired jobs
    return $jobs->search({-and => {@group_cond, -or => \@ors}}, {order_by => qw(id)});
}

sub find_expired_jobs ($self, $preserved_important_jobs_out = undef) {
    my $expired = $self->_find_expired_jobs($self->keep_jobs_in_days, $self->keep_important_jobs_in_days,
        $preserved_important_jobs_out);
    return $expired ? [$expired->all] : [];
}

sub find_jobs_with_expired_results ($self, $preserved_important_jobs_out = undef) {
    my $expired = $self->_find_expired_jobs(
        $self->keep_results_in_days,
        $self->keep_important_results_in_days,
        $preserved_important_jobs_out
    );
    return $expired ? [$expired->search({result_size => [{'>' => 0}, undef]})->all] : [];
}

sub find_jobs_with_expired_logs ($self, $preserved_important_jobs_out = undef) {
    my $expired = $self->_find_expired_jobs($self->keep_logs_in_days, $self->keep_important_logs_in_days,
        $preserved_important_jobs_out);
    return $expired ? [$expired->search({logs_present => 1})->all] : [];
}

# jobs past the results retention, limited to the ones the size accounting can tell apart. These are queries for
# the results crosscheck, so they return a resultset with the columns needed to locate the job directory instead of
# loading all jobs of a group into memory.
sub _find_results_jobs_by_size ($self, $size_cond) {
    return undef
      unless my $expired
      = $self->_find_expired_jobs($self->keep_results_in_days, $self->keep_important_results_in_days);
    return $expired->search({result_size => $size_cond, state => {-in => [FINAL_STATES]}},
        {columns => [qw(id result_dir archived)]});
}

sub find_jobs_with_cleaned_results ($self) { _find_results_jobs_by_size($self, 0) }

sub find_jobs_with_present_results ($self) { _find_results_jobs_by_size($self, {'>' => 0}) }

# helper function for cleanup task
# note: Returns the amount of data cleaned up or, in a dry run, the amount of data that would have been cleaned up.
sub limit_results_and_logs ($self, $preserved_important_jobs_out = undef, $dry = 0) {
    my $config = OpenQA::App->singleton->config;
    my $preserved = $config->{archiving}->{archive_preserved_important_jobs} ? $preserved_important_jobs_out : undef;
    my %stats = (jobs_deleted => 0, results_bytes => 0, logs_bytes => 0, screenshots_bytes => 0);

    my $archive_err = archive_marker_error();
    my $filter_archived = sub ($jobs) {
        return $archive_err ? [grep { !$_->archived } @$jobs] : $jobs;
    };

    my $expired_jobs = $filter_archived->($self->find_expired_jobs($preserved));
    $stats{jobs_deleted} = $dry ? scalar @$expired_jobs : grep { $_->delete } @$expired_jobs;
    # note: a regular run deletes these jobs and with them their result directory in this first pass, so the following
    #       passes never see them; a dry run keeps them, so skip them there to report the same bytes as a regular run.
    my %deleted_in_first_pass = $dry ? map { $_->id => 1 } @$expired_jobs : ();

    my %results_cleaned;
    # note: delete_results deletes the screenshot links, so a regular run only accounts a shared screenshot to the last
    #       candidate linking it; a dry run keeps the links, so pass the already processed candidates to match that.
    #       The first pass removes its jobs with their screenshot links via cascading deletion, hence start with those.
    my @results_processed = keys %deleted_in_first_pass;
    for my $job (@{$filter_archived->($self->find_jobs_with_expired_results($preserved))}) {
        next if $deleted_in_first_pass{$job->id};
        my ($results_bytes, $screenshots_bytes) = $job->delete_results($dry, \@results_processed);
        $stats{results_bytes} += $results_bytes;
        $stats{screenshots_bytes} += $screenshots_bytes;
        $results_cleaned{$job->id} = 1;
        push @results_processed, $job->id if $dry;
    }

    # note: delete_results clears logs_present so a regular run drops these jobs from the logs candidates;
    #       a dry run keeps the flag, so skip them here to report the same bytes as a regular run.
    my $jobs_with_expired_logs = $filter_archived->($self->find_jobs_with_expired_logs($preserved));
    for my $job (@$jobs_with_expired_logs) {
        next if $results_cleaned{$job->id} || $deleted_in_first_pass{$job->id};
        $stats{logs_bytes} += ($job->delete_logs($dry) // 0);
    }

    return \%stats;
}

sub tags ($self) {
    my %res;
    if (my $parent = $self->parent) {
        parse_tags_from_comments($parent, \%res);
    }
    parse_tags_from_comments($self, \%res);
    return \%res;
}

sub to_template ($self) {
    # already has yaml template
    return undef if $self->template;

    # Compile a YAML template from the current state
    my $templates = $self->search_related(
        job_templates => {group_id => $self->id},
        {order_by => 'me.test_suite_id'});

    # Always set the hash of test suites to account for empty groups
    my %group = (scenarios => {}, products => {});

    my %machines;
    my %test_suites;
    # Extract products and tests per architecture
    while (my $template = $templates->next) {
        $group{products}{$template->product->name} = {
            distri => $template->product->distri,
            flavor => $template->product->flavor,
            version => $template->product->version
        };

        my %test_suite = (machine => $template->machine->name);

        $machines{$template->product->arch}{$template->machine->name}++;
        if ($template->prio && $template->prio != $self->default_priority) {
            $test_suite{priority} = $template->prio;
        }

        my $settings = $template->settings_hash;
        $test_suite{settings} = $settings if %$settings;
        my $description = $template->description;
        $test_suite{description} = $description if length $description;

        my $scenarios = $group{scenarios}{$template->product->arch}{$template->product->name};
        push @$scenarios, {$template->test_suite->name => \%test_suite};
        $group{scenarios}{$template->product->arch}{$template->product->name} = $scenarios;
        $test_suites{$template->product->arch}{$template->test_suite->name}++;
    }

    # Split off defaults
    foreach my $arch (sort keys %{$group{scenarios}}) {
        $group{defaults}{$arch}{priority} = $self->default_priority;
        my $default_machine
          = (sort { $machines{$arch}->{$b} <=> $machines{$arch}->{$a} or $b cmp $a } keys %{$machines{$arch}})[0];
        $group{defaults}{$arch}{machine} = $default_machine;

        foreach my $product (sort keys %{$group{scenarios}->{$arch}}) {
            my @scenarios;
            _remove_test_suite_defaults($product, $default_machine, $arch, \%group, \%test_suites, \@scenarios);
        }
    }

    return \%group;
}

sub _remove_test_suite_defaults ($product, $default_machine, $arch, $group, $test_suites, $scenarios) {
    foreach my $test_suite (@{$group->{scenarios}->{$arch}->{$product}}) {
        foreach my $name (sort keys %$test_suite) {
            my $attr = $test_suite->{$name};
            if ($attr->{machine} eq $default_machine) {
                delete $attr->{machine} if $test_suites->{$arch}{$name} == 1;
            }
            if (keys %$attr) {
                $test_suite->{$name} = $attr;
                push @$scenarios, $test_suite;
            }
            else {
                push @$scenarios, $name;
            }
        }
    }
    $group->{scenarios}{$arch}{$product} = $scenarios;
}

sub to_yaml ($self) {
    if ($self->template) {
        return $self->template;
    }
    my $hash = $self->to_template;

    return dump_yaml($hash);
}

sub template_data_from_yaml ($self, $yaml) {
    my %job_template_names;

    # Add/update job templates from YAML data
    # (create test suites if not already present, fail if referenced machine and product is missing)
    my $yaml_archs = $yaml->{scenarios};
    my $yaml_products = $yaml->{products};
    my $yaml_defaults = $yaml->{defaults};
    foreach my $arch (sort keys %$yaml_archs) {
        my $yaml_products_for_arch = $yaml_archs->{$arch};
        my $yaml_defaults_for_arch = $yaml_defaults->{$arch};
        my $ret = _parse_job_template_products($yaml_products_for_arch, $yaml_defaults_for_arch, $arch, $yaml_products,
            $yaml_defaults, \%job_template_names);
        return $ret if defined $ret;
    }

    return \%job_template_names;
}

sub _parse_job_template_products ($yaml_products_for_arch, $yaml_defaults_for_arch, $arch, $yaml_products,
    $yaml_defaults, $job_template_names)
{
    foreach my $product_name (sort keys %$yaml_products_for_arch) {
        foreach my $spec (@{$yaml_products_for_arch->{$product_name}}) {
            # Get testsuite, machine, prio and job template settings from YAML data
            my $testsuite_name;
            my $job_template_name;
            # Assign defaults
            my $prio = $yaml_defaults_for_arch->{priority};
            my $machine_names = $yaml_defaults_for_arch->{machine};
            my $settings = dclone($yaml_defaults_for_arch->{settings} // {});
            my $description = '';
            if (ref $spec eq 'HASH') {
                # We only have one key. Asserted by schema
                $testsuite_name = (keys %$spec)[0];
                my $attr = $spec->{$testsuite_name};
                if ($attr->{priority}) {
                    $prio = $attr->{priority};
                }
                if ($attr->{machine}) {
                    $machine_names = $attr->{machine};
                }
                if (exists $attr->{testsuite}) {
                    $job_template_name = $testsuite_name;
                    $testsuite_name = $attr->{testsuite};
                }
                if ($attr->{settings}) {
                    %$settings = (%{$settings // {}}, %{$attr->{settings}});
                }
                if (defined $attr->{description}) {
                    $description = $attr->{description};
                }
            }
            else {
                $testsuite_name = $spec;
            }

            $machine_names = [$machine_names] if ref($machine_names) ne 'ARRAY';
            my $ret = _parse_job_template_machines(
                $machine_names,
                $job_template_names,
                {
                    prio => $prio,
                    arch => $arch,
                    product_name => $product_name,
                    product_spec => $yaml_products->{$product_name},
                    job_template_name => $job_template_name,
                    testsuite_name => $testsuite_name,
                    settings => $settings,
                    description => $description,
                });
            return $ret if defined $ret;
        }
    }
    return undef;
}

sub _parse_job_template_machines ($machine_names, $job_template_names, $scenario) {
    my ($arch, $product_name, $job_template_name, $testsuite_name, $description)
      = @$scenario{qw(arch product_name job_template_name testsuite_name description)};
    foreach my $machine_name (@{$machine_names}) {
        my $job_template_key
          = $arch . $product_name . $machine_name . ($testsuite_name // '') . ($job_template_name // '');
        if ($job_template_names->{$job_template_key}) {
            my $name = $job_template_name // $testsuite_name;
            my $error = "Job template name '$name' is defined more than once. "
              . "Use a unique name and specify 'testsuite' to reuse test suites in multiple scenarios.";
            return {error => $error};
        }
        $job_template_names->{$job_template_key} = {
            prio => $scenario->{prio},
            machine_name => $machine_name,
            arch => $arch,
            product_name => $product_name,
            product_spec => $scenario->{product_spec},
            job_template_name => $job_template_name,
            testsuite_name => $testsuite_name,
            settings => $scenario->{settings},
            length $description ? (description => $description) : (),
        };
    }
    return undef;
}

sub expand_yaml ($self, $job_template_names) {
    my $result = {};
    foreach my $job_template_key (sort keys %$job_template_names) {
        my $spec = $job_template_names->{$job_template_key};
        my $scenario = {
            $spec->{job_template_name} // $spec->{testsuite_name} => {
                machine => $spec->{machine_name},
                priority => $spec->{prio},
                settings => $spec->{settings},
                length $spec->{description} ? (description => $spec->{description}) : (),
            }};
        push @{$result->{scenarios}->{$spec->{arch}}->{$spec->{product_name}}}, {%$scenario,};
        $result->{products}->{$spec->{product_name}} = $spec->{product_spec};
    }
    return dump_yaml($result);
}

sub text_diff ($self, $new) {
    my $changes;
    if ($self->template && $self->template ne $new) {
        $changes = "\n" . diff \$self->template, \$new;
        # Remove the warning about new lines. We don't require that!
        $changes =~ s/\\ No newline at end of file\n//;
        # Remove leading and trailing whitespace
        $changes =~ s/^\s+|\s+$//g;
    }
    return $changes;
}

1;
