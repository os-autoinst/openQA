# Copyright 2023 LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Schema::ResultSet::ScheduledProducts;

use Mojo::Base 'DBIx::Class::ResultSet', -signatures;
use Mojo::JSON qw(encode_json);
use OpenQA::Schema::Result::Jobs;
use OpenQA::Schema::Result::ScheduledProducts qw(CANCELLED normalize_scheduled_product_settings);
use OpenQA::App;

sub create_with_event ($self, $params, $user, $webhook_id = undef) {
    my $scheduled_product = $self->create(
        {
            distri => $params->{DISTRI} // '',
            version => $params->{VERSION} // '',
            flavor => $params->{FLAVOR} // '',
            arch => $params->{ARCH} // '',
            build => $params->{BUILD} // '',
            iso => $params->{ISO} // '',
            settings => $params,
            user_id => $user->id,
            webhook_id => $webhook_id,
        });
    OpenQA::App->singleton->emit_event(openqa_iso_create => {scheduled_product_id => $scheduled_product->id});
    return $scheduled_product;
}

sub _settings_equivalence_key ($self, $params) {
    my $normalized = normalize_scheduled_product_settings($params);
    return encode_json(
        [
            (map { $params->{$_} // '' } qw(DISTRI VERSION FLAVOR ARCH BUILD)),
            (map { [$_ => $normalized->{$_}] } sort keys %$normalized),
        ]);
}

sub _acquire_equivalence_lock ($self, $key) {
    my $dbh = $self->result_source->schema->storage->dbh;
    return 0 unless ($dbh->{Driver}{Name} // '') eq 'Pg';
    $dbh->selectrow_array('SELECT pg_advisory_xact_lock(hashtext(?))', undef, $key);
    return 1;
}

sub find_equivalent_scheduled_product ($self, $params) {
    my $candidates = $self->search(
        {
            distri => $params->{DISTRI} // '',
            version => $params->{VERSION} // '',
            flavor => $params->{FLAVOR} // '',
            arch => $params->{ARCH} // '',
            build => $params->{BUILD} // '',
        },
        {order_by => {-desc => 'id'}},
    );
    while (my $candidate = $candidates->next) {
        return $candidate if $candidate->settings_equivalent_to($params);
    }
    return undef;
}

sub find_or_create_with_event ($self, $params, $user, $webhook_id = undef) {
    my $schema = $self->result_source->schema;
    my $key = $self->_settings_equivalence_key($params);
    my $result = $schema->txn_do(
        sub {
            $self->_acquire_equivalence_lock($key);
            if (my $existing = $self->find_equivalent_scheduled_product($params)) {
                return [$existing, 1];
            }
            return [$self->create_with_event($params, $user, $webhook_id), 0];
        });
    return @$result;
}

sub cancel_by_webhook_id ($self, $webhook_id, $reason) {
    my $count = 0;
    $count += $_->cancel($reason) for $self->search({webhook_id => $webhook_id, -not => {status => CANCELLED}});
    return {jobs_cancelled => $count};
}

sub update_note ($self, $params, $note) {
    my $sth = $self->result_source->schema->storage->dbh->prepare(
        <<~'END_SQL'
        UPDATE scheduled_products SET results['note'] = ? where id = (
            SELECT id
            FROM scheduled_products
            WHERE distri = ? and version = ? and flavor = ? and arch = ? and build = ?
            ORDER BY id DESC
            LIMIT 1
        ) RETURNING id;
        END_SQL
    );
    $sth->execute(encode_json($note), @$params);
    return {updated_product_id => $sth->fetchrow_arrayref->[0]};
}

my $MAIN_SETTINGS_GROUP_BY = join ',', OpenQA::Schema::Result::Jobs::MAIN_SETTINGS;

sub job_statistics ($self, $params, $group_ids, $include_null_groups) {
    my $group_filter = '';
    my @binds;
    if ($group_ids && @$group_ids) {
        $group_filter = 'AND (mrj.group_id = ANY(?)' . ($include_null_groups ? ' OR mrj.group_id IS NULL' : '') . ')';
        @binds = ($group_ids);
    }

    my $sth = $self->result_source->schema->storage->dbh->prepare(
        <<~"END_SQL"
        WITH RECURSIVE
        -- get the scheduled product
        most_recent_scheduled_product AS (
            SELECT
                max(id) as id,
                max(t_created) as t_created,
                any_value(settings ->> ?) as submission_id
            FROM
                scheduled_products
            WHERE
                status in ('new', 'scheduling', 'scheduled') and distri = ? and version = ? and flavor = ? and arch = ? and build = ?
            GROUP BY
                arch
            ORDER BY
                id DESC
            LIMIT 1
        ),
        -- get the initial set of jobs in the scheduled product
        initial_job_ids AS (
            SELECT
                jobs.id AS job_id,
                jobs.scheduled_product_id AS scheduled_product_id
            FROM
                jobs
            WHERE
                jobs.scheduled_product_id in (SELECT id FROM most_recent_scheduled_product)
            UNION ALL
            SELECT
                job_settings.job_id AS job_id,
                null AS scheduled_product_id
            FROM
                job_settings
            JOIN
                jobs ON jobs.id = job_settings.job_id
            WHERE
                key = ? and value = (SELECT submission_id FROM most_recent_scheduled_product)
                and jobs.t_created >= (SELECT t_created FROM most_recent_scheduled_product)
                and distri = ? and version = ? and flavor = ? and arch = ? and build = ?
        ),
        -- find more recent jobs for each initial job recursively
        latest_id_resolver AS (
            -- start with each job_id from initial_job_ids
            SELECT
                ij.job_id,
                ij.job_id AS latest_job_id,
                ij.scheduled_product_id AS scheduled_product_id,
                1 AS level
            FROM
                initial_job_ids AS ij
            UNION ALL
            -- find the clone_id for the current latest_job_id
            SELECT
                lir.job_id,
                j.clone_id AS latest_job_id,
                lir.scheduled_product_id AS scheduled_product_id,
                lir.level + 1 AS level
            FROM
                jobs AS j
            JOIN latest_id_resolver AS lir ON lir.latest_job_id = j.id
            -- limit the recursion
            WHERE
                lir.level < 50
        ),
        -- filter jobs to only get the latest
        most_recent_jobs AS (
            SELECT DISTINCT ON (job_id)
                job_id as initial_job_id,
                latest_job_id,
                $MAIN_SETTINGS_GROUP_BY,
                mrj.state as latest_job_state,
                mrj.result as latest_job_result,
                mrj.scheduled_product_id as scheduled_product_id,
                level as chain_length
            FROM
                latest_id_resolver
            JOIN jobs AS mrj ON mrj.id = latest_job_id
            WHERE
                latest_job_id IS NOT NULL
                $group_filter
            ORDER BY
                job_id DESC, $MAIN_SETTINGS_GROUP_BY,
                level DESC
        ),
        -- deduplicated jobs by $MAIN_SETTINGS_GROUP_BY returning only the "latest"
        deduplicated_jobs AS (
            SELECT DISTINCT ON ($MAIN_SETTINGS_GROUP_BY)
                latest_job_id,
                latest_job_state,
                latest_job_result,
                scheduled_product_id,
                $MAIN_SETTINGS_GROUP_BY
            FROM most_recent_jobs
            ORDER BY $MAIN_SETTINGS_GROUP_BY, latest_job_id DESC
        )
        SELECT
            latest_job_state,
            latest_job_result,
            array_agg(latest_job_id) as job_ids,
            array_agg(DISTINCT scheduled_product_id) as scheduled_product_ids,
            (SELECT submission_id from most_recent_scheduled_product)
        FROM
            deduplicated_jobs
        WHERE
            latest_job_id IS NOT NULL
        GROUP BY
            latest_job_state,
            latest_job_result
        END_SQL
    );
    $sth->execute((@$params) x 2, @binds);
    return $sth->fetchall_hashref([qw(latest_job_state latest_job_result)]);
}

sub delete_expired_entries ($self) {
    # delete all scheduled products without jobs that are older than "scheduled_product_min_storage_duration"
    my $min_storage_duration = OpenQA::App->singleton->config->{misc_limits}->{scheduled_product_min_storage_duration};
    my $sth = $self->result_source->schema->storage->dbh->prepare(
        <<~'END_SQL'
        DELETE FROM scheduled_products
            WHERE
                (t_created < current_date - ?::interval)
                AND (SELECT count(id) FROM jobs WHERE jobs.scheduled_product_id = scheduled_products.id LIMIT 1) = 0
        END_SQL
    );
    $sth->execute("$min_storage_duration days");
}

1;
