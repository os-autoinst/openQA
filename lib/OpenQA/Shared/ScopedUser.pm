# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Shared::ScopedUser;
use Mojo::Base -base, -signatures;

has [qw(user api_key)];

sub is_admin ($self) {
    my $user = $self->user or return 0;
    my $api_key = $self->api_key;
    return $user->is_admin && (!$api_key || $api_key->is_admin);
}

sub is_operator ($self) {
    my $user = $self->user or return 0;
    return 0 unless $user->is_admin || $user->is_operator;
    my $api_key = $self->api_key;
    return !$api_key || $api_key->is_admin || $api_key->is_operator;
}

sub role ($self) {
    return 'admin' if $self->is_admin;
    return 'operator' if $self->is_operator;
    return 'user';
}

sub id ($self) { $self->user->id }

sub name ($self) { $self->user->name }

sub username ($self) { $self->user->username }

1;

=encoding utf8

=head1 NAME

OpenQA::Shared::ScopedUser - an account together with the API key authenticating the request

=head1 DESCRIPTION

Wraps the account of an authenticated request and the API key it was authenticated with. The
account roles stay authoritative; an API key can only narrow them. An administrator account is an
operator, and an administrator key is an operator key, matching the account without a key.

=head2 is_admin

Returns true if the account is an administrator and the request is either unauthenticated by an API
key or authenticated by an administrator key.

=head2 is_operator

Returns true if the account is an administrator or operator and the request is either
unauthenticated by an API key or authenticated by an administrator or operator key.

=head2 role

Returns C<admin>, C<operator> or C<user> for the effective role of the request.

=cut
