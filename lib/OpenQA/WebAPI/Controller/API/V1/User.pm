# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::WebAPI::Controller::API::V1::User;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use DateTime::Format::Pg;
use Feature::Compat::Try;
use List::Util qw(min);
use Mojo::JSON qw(decode_json);
use Scalar::Util qw(blessed);
use OpenQA::App;
use OpenQA::Constants 'API_KEY_COMMENT_MAX_LENGTH';

=pod

=head1 NAME

OpenQA::WebAPI::Controller::API::V1::User

=head1 SYNOPSIS

  use OpenQA::WebAPI::Controller::API::V1::User;

=head1 DESCRIPTION

Implements User API.

=head1 METHODS

=over 4

=item list()

List users. Accepts optional pagination parameters C<limit> and C<offset>,
and optional C<deleted> query parameter to filter by active or deleted users.

=back

=cut

sub list ($self) {
    my $validation = $self->validation;
    $validation->optional('limit')->num;
    $validation->optional('offset')->num;
    $validation->optional('deleted')->num(0, 1);
    return $self->reply->validation_error({format => 'json'}) if $validation->has_error;

    my $limits = OpenQA::App->singleton->config->{misc_limits};
    my $limit
      = min($limits->{admin_table_max_limit}, $validation->param('limit') // $limits->{admin_table_default_limit});
    my $offset = $validation->param('offset') // 0;

    my $deleted = $validation->param('deleted');
    my $condition
      = !defined $deleted ? {}
      : $deleted == 1 ? {deleted_at => {'!=' => undef}}
      : {deleted_at => undef};

    my $users = $self->schema->resultset('Users');
    my @paged = $users->search($condition, {rows => $limit + 1, offset => $offset, order_by => 'id'})->all;
    pop @paged if my $has_more = @paged > $limit;
    $self->pagination_links_header($limit, $offset, $has_more);

    my @users_data = map {
        {
            id => $_->id,
            username => $_->username,
            nickname => $_->nickname,
            fullname => $_->fullname,
            email => $_->email,
            is_operator => $_->is_operator ? 1 : 0,
            is_admin => $_->is_admin ? 1 : 0,
            deleted_at => _format_datetime($_->deleted_at),
            t_created => _format_datetime($_->t_created),
            t_updated => _format_datetime($_->t_updated),
        }
    } @paged;

    $self->render(json => {users => \@users_data});
}

sub _format_datetime ($dt) {
    return undef unless defined $dt;
    return DateTime::Format::Pg->format_datetime($dt);
}

=over 4

=item delete()

Deletes an existing user.

=back

=cut

sub delete ($self) {
    my $user = $self->schema->resultset('Users')->find($self->param('id'));
    return $self->render(json => {error => 'Not found'}, status => 404) unless $user;
    my $username = $user->username;
    $user->anonymize;
    $self->emit_event('openqa_user_deleted', {username => $username});
    $self->render(json => {result => 1});
}

=over 4

=item delete_self()

Delete the current user's own account (anonymize all data).

=back

=cut

sub delete_self ($self) {
    my $user = $self->current_user;
    return $self->render(json => {error => 'Not found'}, status => 404) unless $user;
    return $self->render(json => {error => 'User already deleted'}, status => 400) if $user->is_deleted;
    my $username = $user->username;
    $user->anonymize;
    $self->emit_event('openqa_user_deleted', {username => $username});
    $self->render(json => {result => 1});
}

=over 4

=item create_api_key()

Create a new API key. Accepts optional C<expiration> datetime, optional
C<comment>, and either C<role> (C<admin>, C<operator> or C<user>) or the flag
pair C<is_operator> and C<is_admin> (C<0> or C<1>), which must be passed
together. Parameters are accepted as form params or in a JSON request body.
Without a role or flag pair the key inherits the scope of the caller. Returns
the key, secret, comment, C<is_operator>, C<is_admin> and expiration.

=back

=cut

sub create_api_key ($self) {
    my $user = $self->current_user;
    my $expiration;
    my $validation = $self->validation;
    my $content_type = $self->req->headers->content_type // '';
    if ($content_type =~ m{^application/json}) {
        my $json;
        try { $json = decode_json($self->req->body) }
        catch ($e) { return $self->render(json => {error => 'Request body is not valid JSON'}, status => 400) }
        return $self->render(json => {error => 'JSON payload must be an object'}, status => 400)
          unless ref $json eq 'HASH';
        my %input;
        for my $name (keys %$json) {
            my $value = $json->{$name};
            if (blessed $value) { $value = $value ? 1 : 0 }    # JSON booleans
            elsif (ref $value) {
                return $self->render(
                    json => {error => "JSON payload value '$name' must be a string or number"},
                    status => 400
                );
            }
            $input{$name} = $value;
        }
        $validation->input(\%input);
    }
    $validation->optional('expiration', 'seconds_optional')->datetime;
    $validation->optional('comment')->size(0, API_KEY_COMMENT_MAX_LENGTH);
    $validation->optional('is_operator')->in('0', '1');
    $validation->optional('is_admin')->in('0', '1');
    $validation->optional('role')->in('admin', 'operator', 'user');
    if ($validation->has_error) {
        my $error = $self->api_key_role_validation_error($validation)
          // 'Date must be in format ' . DateTime::Format::Pg->format_datetime(DateTime->now());
        return $self->render(json => {error => $error}, status => 400);
    }

    my ($role_error, $is_operator, $is_admin) = $self->api_key_role_params($validation);
    if (!$role_error && (my $perm_error = $self->current_scoped_user->validate_grant($is_admin, $is_operator))) {
        $role_error = $perm_error;
    }
    return $self->render(json => {error => $role_error}, status => 400) if $role_error;

    $expiration
      = $validation->is_valid('expiration')
      ? DateTime::Format::Pg->parse_datetime($validation->param('expiration'))
      : DateTime->now->add(years => 1);
    my $apikey = $user->api_keys->create(
        {
            t_expiration => $expiration,
            comment => $validation->param('comment'),
            is_operator => $is_operator,
            is_admin => $is_admin,
        });
    $self->render(
        json => {
            id => $apikey->id,
            key => $apikey->key,
            secret => $apikey->secret,
            comment => $apikey->comment,
            is_operator => $apikey->is_operator,
            is_admin => $apikey->is_admin,
            t_expiration => $apikey->t_expiration
        });
}

=over 4

=item list_api_keys()

List API keys of the current user. Includes C<comment>, C<is_operator>, and C<is_admin> for each key; the secret is omitted.

=back

=cut

sub list_api_keys ($self) {
    my $user = $self->current_user;
    my @keys = map {
        {
            key => $_->key,
            comment => $_->comment,
            is_operator => $_->is_operator,
            is_admin => $_->is_admin,
            t_expiration => $_->t_expiration,
            t_created => $_->t_created,
            t_updated => $_->t_updated,
        }
    } $user->api_keys->all;
    $self->render(json => {keys => \@keys});
}

=over 4

=item delete_api_key()

Delete a specific API key of the current user.

=back

=cut

sub delete_api_key ($self) {
    my $user = $self->current_user;
    my $key = $user->api_keys->find({key => $self->param('key')});
    return $self->render(json => {error => 'Not found'}, status => 404) unless $key;
    $key->delete;
    $self->render(json => {result => 1});
}

1;
