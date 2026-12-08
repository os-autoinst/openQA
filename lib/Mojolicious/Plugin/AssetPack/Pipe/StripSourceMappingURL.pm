# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

# Minified third-party files and bundles reference the source maps of the original
# files. Those maps are not part of the concatenated asset, so the browser asks
# AssetPack for "<asset>/<name>.map" and receives the bundle itself (see #7494).

package Mojolicious::Plugin::AssetPack::Pipe::StripSourceMappingURL;
use Mojo::Base 'Mojolicious::Plugin::AssetPack::Pipe', -signatures;

my $SOURCE_MAPPING_URL
  = qr{(?:[ \t]*//[#@][ \t]*sourceMappingURL=[^\s'"]*[ \t]*$|[ \t]*/\*[#@][ \t]*sourceMappingURL=[^\s'"]*?[ \t]*\*/[ \t]*$)}m;

sub process ($self, $assets) {
    $assets->each(
        sub ($asset, $index) {
            return unless grep { $asset->format eq $_ } qw(css js);
            return unless (my $content = $asset->content) =~ s/$SOURCE_MAPPING_URL//g;
            $asset->content($content);
        });
}

1;

=encoding utf8

=head1 NAME

Mojolicious::Plugin::AssetPack::Pipe::StripSourceMappingURL - Remove source map references

=head1 DESCRIPTION

Removes C<//# sourceMappingURL=...> and C</*# sourceMappingURL=... */> comments from assets of the
formats C<css> and C<js>. A concatenated asset cannot provide the source map of an individual input
file, and the referenced map path would otherwise be answered with the asset itself.

=head1 METHODS

=head2 process

Applies the removal to the given assets.

=cut
