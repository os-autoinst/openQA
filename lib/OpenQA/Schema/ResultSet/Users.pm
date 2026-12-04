# Copyright 2019-2021 LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Schema::ResultSet::Users;

use Mojo::Base 'DBIx::Class::ResultSet', -signatures;
use OpenQA::Log qw(log_error);

use constant SYSTEM_USER_ERROR =>
'Unable to find the "system" user (username: "system", provider: "") so automatic commenting and retrying does not work.';

sub create_user ($self, $id, %attrs) {
    return undef unless $id;

    my $user_attrs = _user_attrs($id, \%attrs);
    my $existing_user = $self->_existing_user($user_attrs);
    return $existing_user->update($user_attrs) if $existing_user;
    return $self->_insert_user($user_attrs);
}

# Registration must not adopt an existing account: looking one up by the new account's attributes
# matches the existing row through the (username, provider) unique constraint, so a second
# registration would rewrite the first account. Inserting leaves the decision to that constraint.
sub register_user ($self, $id, %attrs) {
    return undef unless $id;

    my $user_attrs = _user_attrs($id, \%attrs);
    $self->_existing_user($user_attrs);
    return $self->_insert_user($user_attrs);
}

sub _user_attrs ($id, $attrs) {
    my %user_attrs = (provider => '', %$attrs, username => $id);
    $user_attrs{provider} //= '';
    return \%user_attrs;
}

sub _existing_user ($self, $attrs) {
    my $existing_user = $self->find({username => $attrs->{username}}) or return undef;
    die "Auth provider mismatch: Account '$attrs->{username}' is registered via '"
      . ($existing_user->provider || 'default')
      . "', but login attempted via '$attrs->{provider}'. Admin migration required.\n"
      if $existing_user->provider ne $attrs->{provider};
    return $existing_user;
}

sub _insert_user ($self, $attrs) {
    my $user = $self->new_result($attrs);
    if (!$self->find({is_admin => 1}, {rows => 1})) {
        $user->is_admin(1);
        $user->is_operator(1);
    }
    $user->insert;
    return $user;
}

sub system ($self, $attrs = undef) {
    log_error SYSTEM_USER_ERROR unless my $user = $self->find({username => 'system', provider => ''}, $attrs);
    return $user;
}

1;
