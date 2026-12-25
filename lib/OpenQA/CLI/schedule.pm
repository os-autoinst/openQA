# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::CLI::schedule;
use Mojo::Base 'OpenQA::CLI::monitor', -signatures;

use Mojo::File qw(path);
use Mojo::UserAgent;
use OpenQA::Utils qw(format_tx_error SCENARIO_DEFS_YAML_MAX_REDIRECTS SCENARIO_DEFS_YAML_MAX_SIZE);
use OpenQA::YAML qw(load_yaml dump_yaml);

has description => 'Schedules a set of jobs (via "isos post" creating a schedule product)';
has usage => sub { OpenQA::CLI->_help('schedule') };
has post_url => sub { shift->url_for('isos') };
has scheduled_product_id => undef;
has jobs_known => 0;

sub _scenario_content ($self, $location) {
    return path($location)->slurp unless $location =~ m!^https?://!;
    my $tx = Mojo::UserAgent->new(
        max_redirects => SCENARIO_DEFS_YAML_MAX_REDIRECTS,
        max_response_size => SCENARIO_DEFS_YAML_MAX_SIZE,
    )->get($location);
    if (my $error = $tx->error) {
        die "Unable to download scenario file from '$location': " . format_tx_error($error) . "\n";
    }
    return $tx->res->body if $tx->res->is_success;
    die "Unable to download scenario file from '$location': " . $tx->res->message . "\n";
}

sub _scenario_data ($self, $content) {
    my $data = load_yaml('string', $content);
    my $products = ref $data eq 'HASH' ? $data->{products} : undef;
    die "The scenario file does not define any products\n" unless ref $products eq 'HASH' && %$products;
    my @unknown_keys = grep { !/^(?:products|machines|job_templates)$/ && !/^\.[a-z0-9_]+$/ } sort keys %$data;
    die 'The scenario file has unknown top-level keys: ' . join(', ', @unknown_keys) . "\n" if @unknown_keys;
    my $templates = $data->{job_templates};
    die "The scenario file does not define a job_templates mapping\n" unless ref $templates eq 'HASH';
    for my $name (keys %$templates) {
        my $template = $templates->{$name};
        die "The scenario job template '$name' is not a mapping\n" unless ref $template eq 'HASH';
        die "The scenario job template '$name' has a null or non-scalar product\n"
          if exists $template->{product} && (!defined $template->{product} || ref $template->{product});
    }
    return $data;
}

sub _scenario_content_for_product ($self, $data, $name, $include_productless) {
    my %templates;
    for my $template_name (keys %{$data->{job_templates}}) {
        my $template = $data->{job_templates}{$template_name};
        my $product_name = $template->{product};
        $templates{$template_name} = $template
          if $product_name ? $product_name eq $name : $include_productless;
    }
    my %subset = (products => {$name => $data->{products}{$name}}, job_templates => \%templates);
    $subset{$_} = $data->{$_} for grep { $_ eq 'machines' || /^\./ } keys %$data;
    return dump_yaml(\%subset);
}

sub _reject_scenario_params ($self, $params) {
    die "--scenario-file cannot be combined with SCENARIO_DEFINITIONS_YAML or SCENARIO_DEFINITIONS_YAML_FILE\n"
      if grep { /^SCENARIO_DEFINITIONS_YAML(?:_FILE)?$/i } keys %$params;
}

sub _params ($self, $args, $options, $content = undef) {
    my $params = $self->parse_params($args, $options->{'param-file'});
    return $params unless defined $content;
    $self->_reject_scenario_params($params);
    $params->{SCENARIO_DEFINITIONS_YAML} = [$content];
    return $params;
}

sub _product_params ($self, $name, $definition) {
    die "The scenario product '$name' is not a mapping\n" unless ref $definition eq 'HASH';
    my %params;
    for my $key (qw(distri version flavor arch)) {
        my $value = $definition->{$key};
        die "The scenario product '$name' does not define '$key'\n"
          if !defined $value || ref $value || !length $value;
        die "The scenario product '$name' has a wildcard version that --all-products cannot resolve\n"
          if $key eq 'version' && $value eq '*';
        $params{uc $key} = [$value];
    }
    return \%params;
}

sub _post_isos ($self, $client, $params) {
    my $tx = $client->build_tx(POST => $self->post_url, {}, form => $params);
    return undef if $self->retry_tx($client, $tx);
    my $json = $tx->res->json;
    unless (ref $json eq 'HASH') {
        $self->_report_error('Unable to parse scheduling API response as JSON');
        return undef;
    }
    return $json;
}

sub _product_result ($self, $json) {
    my $result = {scheduled_product_id => $json->{scheduled_product_id}, job_ids => [], jobs_known => 0};
    push @{$result->{job_ids}}, $json->{id} if defined $json->{id} && ref $json->{id} eq '';
    push @{$result->{job_ids}}, @{$json->{ids}} if ref $json->{ids} eq 'ARRAY';
    $result->{jobs_known} = 1 if defined $json->{id} || ref $json->{ids} eq 'ARRAY';
    return $result;
}

sub _product_json ($self, $result, $results, $monitor) {
    my %entry = (name => $result->{name}, scheduled_product_id => 0 + $result->{scheduled_product_id});
    $entry{job_ids} = [map { 0 + $_ } @{$result->{job_ids}}] if $result->{jobs_known};
    $entry{results} = {map { $_ => $results->{$_} } grep { exists $results->{$_} } @{$result->{job_ids}}}
      if $monitor;
    return \%entry;
}

sub _print_created_jobs ($self, $job_ids, $prefix = '') {
    return unless my $job_count = @$job_ids;
    my $host_url = Mojo::URL->new($self->host);
    say $prefix . ($job_count == 1 ? '1 job has been created:' : "$job_count jobs have been created:");
    say ' - ' . $host_url->clone->path("tests/$_") for @$job_ids;
}

sub _print_created_product_jobs ($self, $results) {
    return if $self->suppress_output;
    $self->_print_created_jobs($_->{job_ids}, $_->{name} . ': ') for @$results;
}

sub _print_partial_products_json ($self, $options, $results, $job_results = undef) {
    return unless $options->{json};
    my $monitor = $options->{monitor};
    my @products = map { $self->_product_json($_, $job_results // {}, $monitor) }
      grep { defined $_->{scheduled_product_id} } @$results;
    $self->_print_json({products => \@products});
}

sub _create_jobs ($self, $client, $args, $options, $job_ids, $deadline = undef, $content = undef) {
    my $json = $self->_post_isos($client, $self->_params($args, $options, $content));
    return 1 unless defined $json;
    my $scheduled_product_id = $json->{scheduled_product_id};
    $self->scheduled_product_id($scheduled_product_id);
    my $result = $self->_product_result($json);
    push @$job_ids, @{$result->{job_ids}};
    $self->jobs_known(1) if $result->{jobs_known};
    $self->_print_created_jobs($job_ids) unless $self->suppress_output;
    my $error = $self->_error_from_json($json);
    return $self->_report_error($error) if $error;
    return 0 if @$job_ids || !$options->{monitor};
    my $wait_res
      = $self->_wait_for_jobs($client, $options->{'poll-interval'}, $scheduled_product_id, $job_ids, $deadline) // 0;
    return $wait_res if $wait_res;
    $self->jobs_known(1);
    return $self->_report_error("Scheduled product $scheduled_product_id scheduled no jobs")
      if $options->{'require-jobs'} && !@$job_ids;
    return 0;
}

sub _schedule_all_products ($self, $client, $args, $options, $data, $poll_interval, $deadline) {
    my $common = $self->_params($args, $options);
    $self->_reject_scenario_params($common);
    my @conflicts = grep { /^(?:DISTRI|VERSION|FLAVOR|ARCH)$/i } sort keys %$common;
    die 'Cannot specify ' . join(', ', @conflicts) . " together with --all-products\n" if @conflicts;
    my @product_params;
    my $first = 1;
    for my $name (sort keys %{$data->{products}}) {
        my $product = $self->_product_params($name, $data->{products}{$name});
        my $content = $self->_scenario_content_for_product($data, $name, $first);
        $first = 0;
        push @product_params, {name => $name, params => $product, content => $content};
    }
    my @results;
    for my $product (@product_params) {
        my %params = (%$common, %{$product->{params}}, SCENARIO_DEFINITIONS_YAML => [$product->{content}]);
        my $json = $self->_post_isos($client, \%params);
        unless (defined $json) {
            $self->_print_created_product_jobs(\@results);
            $self->_print_partial_products_json($options, \@results);
            return 1;
        }
        my $result = {%{$self->_product_result($json)}, name => $product->{name}};
        my $error = $self->_error_from_json($json);
        if ($error) {
            my @handled_results = (@results, $result);
            $self->_print_created_product_jobs(\@handled_results);
            $self->_print_partial_products_json($options, \@handled_results);
            return $self->_report_error($error);
        }
        push @results, $result;
    }
    for my $result (@results) {
        next if $result->{jobs_known} || !$options->{monitor};
        my $wait_res
          = $self->_wait_for_jobs($client, $poll_interval, $result->{scheduled_product_id}, $result->{job_ids},
            $deadline) // 0;
        unless ($wait_res == 0) {
            $self->_print_created_product_jobs(\@results);
            $self->_print_partial_products_json($options, \@results);
            return $wait_res;
        }
        $result->{jobs_known} = 1;
    }
    $self->_print_created_product_jobs(\@results);
    for my $result (@results) {
        if ($options->{'require-jobs'} && !@{$result->{job_ids}}) {
            $self->_print_partial_products_json($options, \@results);
            return $self->_report_error(
                "Scheduled product $result->{scheduled_product_id} scheduled no jobs for product '$result->{name}'");
        }
    }
    my @all_job_ids = map { @{$_->{job_ids}} } @results;
    my %results;
    my $rc = 0;
    if ($options->{monitor}) {
        $rc
          = $self->_monitor_and_return($client, $options->{follow}, $poll_interval, \@all_job_ids, $deadline,
            \%results);
        if ($rc == 1) {
            $self->_print_partial_products_json($options, \@results, \%results);
            return $rc;
        }
    }
    if ($options->{json}) {
        my @products = map { $self->_product_json($_, \%results, $options->{monitor}) } @results;
        $self->_print_json({products => \@products});
    }
    return $rc;
}

sub command ($self, @args) {
    die $self->usage unless OpenQA::CLI::get_opt(schedule => \@args, [], \my %options);
    die $self->usage if ($options{'require-jobs'} || defined $options{timeout}) && !$options{monitor};
    die $self->usage if $options{'all-products'} && !defined $options{'scenario-file'};
    my $deadline = $self->_timeout_deadline($options{timeout});
    my $json = $options{json};
    $self->suppress_output($json ? 1 : 0);
    $self->scheduled_product_id(undef);
    $self->jobs_known(0);

    @args = $self->decode_args(@args);
    my $client = $self->client($self->post_url);
    my $poll_interval = ($options{'poll-interval'} //= 1);

    my $content;
    if (defined(my $scenario_file = $options{'scenario-file'})) {
        $content = $self->_scenario_content($scenario_file);
    }
    if ($options{'all-products'}) {
        my $data = $self->_scenario_data($content);
        return $self->_schedule_all_products($client, \@args, \%options, $data, $poll_interval, $deadline);
    }

    my @job_ids;
    my $create_res = $self->_create_jobs($client, \@args, \%options, \@job_ids, $deadline, $content);
    return $create_res if $create_res != 0;
    my $scheduled_product_id = $self->scheduled_product_id;
    my $scheduled_product_id_data = defined $scheduled_product_id ? 0 + $scheduled_product_id : undef;
    unless ($options{monitor}) {
        if ($json) {
            my %data = (scheduled_product_id => $scheduled_product_id_data);
            $data{job_ids} = [map { 0 + $_ } @job_ids] if $self->jobs_known;
            $self->_print_json(\%data);
        }
        return 0;
    }
    my %results;
    my $rc = $self->_monitor_and_return($client, $options{follow}, $poll_interval, \@job_ids, $deadline, \%results);
    return $rc if $rc == 1 || !$json;
    $self->_print_json(
        {
            scheduled_product_id => $scheduled_product_id_data,
            job_ids => [map { 0 + $_ } @job_ids],
            results => \%results,
        });
    return $rc;
}

1;
