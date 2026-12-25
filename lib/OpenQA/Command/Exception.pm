# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Command::Exception;

use Mojo::Base -signatures;

use Exception::Class (
    'OpenQA::Command::Exception::General' => {
        description => 'A general command error',
        fields => [qw(code)],
    },
);

1;
