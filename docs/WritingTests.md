<a id="writingtests"></a>

# Writing Tests

## Introduction

openQA is an automated test tool that makes it possible to test the whole
installation process of an operating system. It's free software released under
the [GPLv2 license](http://www.gnu.org/licenses/gpl-2.0.html). The source code
and documentation are hosted in the [os-autoinst organization on
GitHub](https://github.com/os-autoinst).

This document provides the information needed to start developing new tests for
openQA or to improve the existing ones. It's assumed that the reader is already
familiar with openQA and has already read the Starter Guide, available at the
[official repository](https://github.com/os-autoinst/openQA).

## Basic

This section explains the basic layout of an openQA test and the API available.
Tests can be written in the programming languages **Perl**, \*Python\*¹ and
\*Lua\*². So basic but no in-depth knowledge of Perl, Python or Lua is needed.
This document assumes that the reader is already familiar with Perl, Python or
Lua.

---

¹ requires the Perl module `Inline::Python` +

² requires the Perl module `Inline::Lua`

## Test API

<a id="api"></a>

[os-autoinst](https://github.com/os-autoinst/os-autoinst/blob/master/testapi.pm)
provides the API for the test using the os-autoinst backend. Take a look at the
[test API documentation](http://open.qa/api/testapi) for further information.
Note that this test API is sometimes also referred to as an openQA DSL, because
in some contexts it can look like a domain specific language.

## How to write tests

### Test module interface

An openQA test needs to implement at least the `run` subroutine containing the
actual test code and the test needs to be loaded in the distribution's
`main.pm`.

Here is an example in Perl:

```perl
use Mojo::Base 'basetest', -signatures;
use testapi;

sub run {
    # write in this block the code for your test.
}
```

**Note:** The line `use Mojo::Base ...` automatically enables modern Perl
conventions/features which is highly recommended. Check out the
[Mojo::Base description](https://docs.mojolicious.org/Mojo/Base#DESCRIPTION)
for details. Alternatively, you may set the test variable
`ENABLE_MODERN_PERL_FEATURES=1` (e.g. in `main.pm` before invoking `loadtest`).
This only applies to test modules, though. In other Perl modules and `main.pm`
modern Perl features still need to be enabled manually.

And here is an example in Python:

```python
from testapi import *

def run(self):
    # write in this block the code for your test.
```

And here is an example in Lua:

```lua
use("testapi")

function run(self)
    -- write in this block the code for your test.
end
```

There are more optional subroutines that can be defined to extend the behavior
of a test. A test must comply with the interface defined below. *Please note
that the subroutine marked with `*1` are optional.\*

```python
# Written in type-hinted python to indicate explicitly return types
def run(self): -> None
def test_flags(): -> dict # *1
def post_fail_hook(): -> None # *1
def pre_run_hook(): -> None # *1
def post_run_hook(): -> None # *1
```

#### `run`

Defines the actual steps to be performed during the module execution.

An example usage:

```perl
sub run {
    # wait for bootloader to appear
    # with a timeout explicitly lower than the default because
    # the bootloader screen will timeout itself
    assert_screen "bootloader", 15;

    # press enter to boot right away
    send_key "ret";

    # wait for the desktop to appear
    assert_screen "desktop", 300;
}
```

`assert_screen` & `send_key` are provided by
[os-autoinst](https://github.com/os-autoinst/os-autoinst/blob/master/testapi.pm).

#### `test_flags`

Specifies what should happen when test execution of the current test module is
finished depending on the result.

Each flag is defined with a hash key, the possible hash keys are:

- **fatal**: When set to `1` the whole test suite is aborted if the test module fails. The overall state is set to `failed`.
- **always_run**: When set to `1` the test module is executed even if a previous test module failed with `fatal`.
- **ignore_failure**: When set to `1` and the test module fails, it will not
  affect the overall result at all.

- **milestone**: After this test succeeds, update the 'lastgood' snapshot of the
  SUT.

- **no_rollback**: Don't roll back to the 'lastgood' snapshot of the SUT if the
  test module fails.

- **always_rollback**: Roll back to the 'lastgood' snapshot of the SUT even if
  test was successful.

See the example below for how to enable a test flag. Note that snapshots are
only supported by the QEMU backend. When using other backends `fatal` is
therefore enabled by default. One can explicitly set it to `0` to disable the
behavior for all backends even though it is not possible to roll back.

An example usage:

```perl
sub test_flags {
    return {fatal => 1};
}
```

```lua
function test_flags(self)
    return {fatal = 1}
end
```

#### `pre_run_hook`

It is called before the `run` function - mainly useful for a whole group of tests.
It is useful to setup the start point of the test.

An example usage:

```perl
sub pre_run_hook {
    # Make sure to begin the test in the root console.
    select_console 'root-console';
}
```

#### `post_fail_hook`

It is called after `run` failed. It is useful to upload log files or to
determine the state of the machine.

An example usage:

```perl
sub post_fail_hook {
    # Take an screenshot when the test failed
    save_screenshot;
}
```

#### `post_run_hook`

It is called after `run` completes, regardless of its return value, but only if
the `run` subroutine completes without any exceptions.

An example usage:

```perl
sub post_run_hook {
    send_key 'ctrl-alt-f3';

    assert_script_run 'openqa-cli api experimental/search q=shutdown.pm' ;
}
```

### Notes on the Python API

The Python integration that openQA offers through `Inline Python` also allows
the test modules to import other Perl modules with the usage of the `perl`

virtual package provided by `Inline Python`.

Because of the way `Inline Python` binds Perl functions to Python it is not
possible to use keywords arguments from Python to Perl functions. They must be
passed as positional arguments, for example `"key", "value"`.

See the following snippet of Perl code

```perl
use x11utils;

# [...] omitted for brevity

sub run {
    # [...] omitted for brevity

    # Start vncviewer - notice the named arguments
    x11_start_program('vncviewer :0',
        target_match => 'virtman-gnome_virt-install',
        match_timeout => 100
    );
    # [...] omitted for brevity
}
```

versus the equivalent Python code:

```python
from testapi import *

# [...] omitted for brevity


def run(self):
    perl.require("x11utils")

    # Start vncviewer - notice the named arguments passed as positional arguments
    # Formatted in pairs for better visibility.

    perl.x11utils.x11_start_program("vncviewer :0", "target_match", "virtman-gnome_virt-install", "match_timeout", 100)
    # [...] omitted for brevity
```

Additionally, Python tests do not support `run_args` and treat the presence of
`run_args` as error. This is because of the way `Inline::Python` does not pass
references to complex Perl objects to Python.

### Notes on the Lua API

The Lua integration that openQA offers through `Inline Lua` also allows
the test modules to import other Perl modules via the `use()` function which
works similar to Perl's native `use` function.

```lua
use("testapi") -- imports all functions that testapi.pm exports
use("testapi", {"check_screen"}) -- only imports the check_screen function from the testapi
```

> **NOTE:**
> The `use()` function will import everything into the global scope. Libraries written in Lua can be placed as `.lua` files into the `tests/lib/` directory.

```lua
-- example test library to be imported by lua test modules

local modname = "luatestlib"
local M = {}
_G[modname] = M
package.loaded[modname] = M

function M.testfunc3()
    print("testfunc3")
    return 44
end
```

The above library can be imported from a Lua test using the `require` function.

> **NOTE:**
> Lua libraries are - other than perl libraries - imported into their own scope.

```lua
require 'luatestlib'
luatestlib.testfunc3() -- returns 44
```

Because of the way `Inline Lua` binds Perl functions to Lua it is not
possible to use keywords arguments from Lua to Perl functions. They must be
passed as positional arguments of alternating key and value entries.

See the following snippet of Perl code

```perl
x11_start_program('vncviewer :0',
    target_match => 'virtman-gnome_virt-install',
    match_timeout => 100
);
```

versus the equivalent Lua code:

```lua
x11_start_program('vncviewer :0',
    'target_match', 'virtman-gnome_virt-install',
    'match_timeout', 100
)
```

### Example Perl test modules

The following examples are short complete test modules written in Perl
implementing the interface described above.

#### Boot to desktop

Boots into desktop when pressing enter at the boot loader screen.

The following example is a basic test that assumes some live image that boots
into the desktop when pressing enter at the boot loader:

```perl
use Mojo::Base "basetest";
use testapi;

sub run {
    # wait for bootloader to appear
    # with a timeout explicitly lower than the default because
    # the bootloader screen will timeout itself
    assert_screen "bootloader", 15;

    # press enter to boot right away
    send_key "ret";

    # wait for the desktop to appear
    assert_screen "desktop", 300;
}

sub test_flags {
    return {fatal => 1};
}
```

#### Install software via `zypper`

Console test that installs software from remote repository via zypper command

```perl
sub run {
    # change to root
    become_root;

    # output zypper repos to the serial
    script_run "zypper lr -d > /dev/$serialdev";

    # install xdelta and check that the installation was successful
    assert_script_run 'zypper --gpg-auto-import-keys -n in xdelta';

    # additionally write a custom string to serial port for later checking
    script_run "echo 'xdelta_installed' > /dev/$serialdev";

    # detecting whether 'xdelta_installed' appears in the serial within 200 seconds
    die "we could not see expected output" unless wait_serial "xdelta_installed", 200;

    # capture a screenshot and compare with needle 'test-zypper_in'
    assert_screen 'test-zypper_in';
}
```

#### Sample X11 Test

Typical X11 test testing kate

```perl
sub run {
    # make sure kate was installed
    # if not ensure_installed will try to install it
    ensure_installed 'kate';

    # start kate
    x11_start_program 'kate';

    # check that kate execution succeeded
    assert_screen 'kate-welcome_window';

    # close kate's welcome window and wait for the window to disappear before
    # continuing
    wait_screen_change { send_key 'alt-c' };

    # typing a string in the editor window of kate
    type_string "If you can see this text kate is working.\n";

    # check the result
    assert_screen 'kate-text_shown';

    # quit kate
    send_key 'ctrl-q';

    # make sure kate was closed
    assert_screen 'desktop';
}
```

### Example Python test modules

The following examples are short complete test modules written in Python
implementing the interface described above.

#### openQA web UI sample test

Test for the openQA web UI written in Python

```python
from testapi import *


def run(self):
    assert_screen("openqa-logged-in")
    assert_and_click("openqa-search")
    type_string("shutdown.pm")
    send_key("ret")
    assert_screen("openqa-search-results")

    # import further Perl-based libraries (besides `testapi`)
    perl.require("x11utils")

    # use imported Perl-based libraries; call Perl function that would be called via "named arguments" in Perl
    # note: In Perl the call would have been: x11_start_program('flatpak run com.obsproject.Studio', target_match => 'obsproject-wizard')
    #
    # See the explanation in the "Notes on the Python API" section.
    perl.x11utils.x11_start_program("flatpak run com.obsproject.Studio", "target_match", "obsproject-wizard")


def switch_to_root_console():
    send_key("ctrl-alt-f3")


def post_fail_hook(self):
    switch_to_root_console()
    assert_script_run("openqa-cli api experimental/search q=shutdown.pm")


def test_flags(self):
    return {"fatal": 1}
```

### Example Lua test module

```lua
use("testapi")

function run(self)
    assert_screen('openqa-logged-in')
    assert_and_click('openqa-search')
    type_string('shutdown.pm')
    send_key('ret')
    …
end

function post_fail_hook(self)
    send_key('ctrl-alt-f3')
    assert_script_run('openqa-cli api experimental/search q=shutdown.pm')
end

function test_flags(self)
    return {fatal = 1}
end
```

## Variables

Test case behavior can be controlled via variables. Some basic variables like
`DISTRI`, `VERSION`, `ARCH` are always set. Others like `DESKTOP` are defined by
the 'Test suites' in the openQA web UI. Check the existing tests at
[os-autoinst-distri-opensuse
on GitHub](https://github.com/os-autoinst/os-autoinst-distri-opensuse) for examples.

Variables are accessible via the **get_var** and **check_var** functions.

## Advanced test features

<a id="changing_timeouts"></a>

### Changing timeouts

By default, tests are aborted after two hours by the worker. To change this
limit, set the test variable `MAX_JOB_TIME` to the desired number of seconds.

The download of assets, synchronization of tests and other setup tasks do
**not** count into `MAX_JOB_TIME`. However, the setup time is limited by default
to one hour. This can be changed by setting `MAX_SETUP_TIME`. Similarly, the
teardown and upload phase is limited by default to 4 hours, which can be
changed by setting `MAX_UPLOAD_TIME`. Additionally, an inactivity timeout of
by default 20 minutes applies during upload, which can be changed via
`UPLOAD_INACTIVITY_TIMEOUT`. The variable `TIMEOUT_SCALE` allows to scale
`MAX_JOB_TIME`, `MAX_UPLOAD_TIME`, `UPLOAD_INACTIVITY_TIMEOUT`, and timeouts
within the backend, for example the [test API](#api). This is supposed to be
set within the worker settings on slow worker hosts. It has no influence on the
video setting.

### Enabling UEFI with QEMU

Use `UEFI=1` to enable UEFI with the QEMU backend. If your image does not boot
due to SecureBoot, you can specify the certificate you image is signed with via
e.g. `UEFI_PFLASH_CERTS=custom.crt` (and use e.g. `ASSET_1=custom.crt` to track
the certificate as [asset](UsersGuide.md#asset-handling)). It is also possible
to disable SecureBoot completely via `UEFI_PFLASH_SECURE_BOOT=1`.

When enabling UEFI, you can set the firmware resolution using
`UEFI_PFLASH_RESOLUTION`, e.g. `UEFI_PFLASH_RESOLUTION=1024x768`. Check out the
[QEMU backend variables documentation](https://github.com/os-autoinst/os-autoinst/blob/master/doc/backend_vars.md#qemu-backend)
for further UEFI-related settings.

### Capturing kernel exceptions and/or any other exceptions from the serial console

Soft and hard failures can be triggered on demand by regular expressions when
they match the serial output which is done after the test is executed. In case
it does not make sense to continue the test run even if the current test module
does not have the fatal flag, use `fatal` as serial failure type, so all
subsequent test modules (unless marked with `always_run`) will not be executed
if such failure was detected.

To use this functionality the test developer needs to define the patterns to
look for in the serial output either in the main.pm or in the test itself. Any
pattern change done in a test it will be reflected in the next tests.

The patterns defined in `main.pm` will be valid for all the tests.

To simplify tests results review, if job fails with the same message, which is
defined for the pattern, as previous job, automatic comment carryover will work
even if test suites have failed due to different test modules.

Defining serial exception capture in the main.pm

```perl
$testapi::distri->set_expected_serial_failures([
        {type => 'soft', message  => 'known issue',  pattern => quotemeta 'Error'},
        {type => 'hard', message  => 'broken build', pattern => qr/exception/},
        {type => 'fatal', message => 'critical issue build', pattern => qr/kernel oops/},
    ]
);
```

Defining serial exception capture in the test

```perl
sub run {
    my ($self) = @_;
    $self->{serial_failures} = [
        {type => 'soft', message  => 'known issue',  pattern => quotemeta 'Error'},
        {type => 'hard', message  => 'broken build', pattern => qr/exception/},
        {type => 'fatal', message => 'critical issue build', pattern => qr/kernel oops/},
    ];
    ...
}
```

Adding serial exception capture in the test

```perl
sub run {
    my ($self) = @_;
    push @$self->{serial_failures}, {type => 'soft', message => 'known issue',  pattern => quotemeta 'Error'};
    ...
}
```

### Traceability and reproducibility of tests

openQA allows keeping track of the test environment, the version of the test
code and needles, the test configuration and what specific system was tested.

#### General remarks on tracing

The test configuration of a specific test run can be viewed in form of job
settings on the test details page. Those settings contain the specific test
configuration. The specific system that was tested is also listed there in via
the corresponding [asset variables](UsersGuide.md#asset-handling).

In addition to that, the following variables can be found in the file
`vars.json` when Git is used:

- `TEST_GIT_HASH`: The specific version of the tests that were executed.
- `NEEDLES_GIT_HASH`: The specific version of the needles that were used during
  the test run.

This file is upload when a test run has concluded and can be found under the
"Logs & Assets" tab.

There is also the "Investigation" tab on finished tests. It shows what has changed
since the last good test run.

The next section explains how to keep track of the test environment.

#### Logging package versions used for test

There are two sets of packages that can be included in test logs:

1. Packages installed on the worker itself - stored as `worker_packages.txt`.
2. Packages installed on SUT - stored as `sut_packages.txt`.

For both sets, if present, openQA will include the difference to the last good
job in the "Investigation" tab.

To enable logging of worker package versions, set `PACKAGES_CMD` in
`workers.ini`. The command should print installed packages with their version to
stdout. For RPM-based systems it can be for example `rpm -qa`.

To enable logging of SUT package versions, make the test create the file
`sut_packages.txt` in the current worker directory. If `upload_logs()` is used,
the resulting file needs to be copied/moved.

Logging SUT package versions

```perl
use Mojo::File qw(path);
sub run {
    ...
    assert_script_run("rpm -qa > sut_packages.txt");
    my $fname = upload_logs("sut_packages.txt");
    path("ulogs/$fname")->move_to("sut_packages.txt");
    ...
}
```

#### General remarks on reproducibility

Clicking the restart button on a concrete test run will create a new test job
with the same configuration. The new test will however use the latest version of
the test code and needles unless `CASEDIR`/`NEEDLES_DIR` specify a concrete
version via a Git URL. The test environment of restarted jobs might differ as
well, e.g. because the worker host has been updated or a completely different
worker host has been chosen to run the job.

To re-run a test again under the same conditions it might be useful to clone it
with a command like
`openqa-clone-job --within-instance … CASEDIR=… NEEDLES_DIR=… WORKER_CLASS=…`
instead of using the restart button. This way one can specify a concrete commit
hash for tests and/or needles (see
[Triggering … based on Git refspec …](WritingTests.md#triggering_tests_based_on_an_any_remote_git_refspec_or_open_github_pull_request)
for details) and a concrete worker host (see
[Assigning jobs to workers](WritingTests.md#assigning_jobs_to_workers)).

The `--reproduce` parameter of `openqa-clone-job` makes this easier by setting
`CASEDIR=…` and `NEEDLES_DIR=…` automatically to use the version of tests and
needles the original test ran with. This requires `vars.json` and the Git ref to
be still present.

The script
[`openqa-investigate`](https://github.com/os-autoinst/os-autoinst-scripts/blob/master/README.md#openqa-investigate---automatic-investigation-jobs-with-failure-analysis-in-openqa) helps automating retries
like this. It will also automatically create
[a comment](https://github.com/os-autoinst/os-autoinst-scripts/blob/master/README.md#more-details-and-examples-about-openqa-investigate-comments)
with the findings.

To improve reproducibility one should also avoid relying on any external
resource like online repositories because those are not controlled by openQA
test variables.

Sometimes issues are sporadic and therefore hard to reproduce. The section about
[statistical investigation](UsersGuide.md#statistical_investigation)
might be helpful in this case.

<a id="assigning_jobs_to_workers"></a>

### Assigning jobs to workers

By default, any worker can get any job with the matching architecture.

This behavior can be changed by setting the job variable `WORKER_CLASS` taking
a comma-separated list of worker class values. The values are combined from
multiple places where defined. Typically machines and test suite
configurations set the worker class. Jobs with this variable set are assigned
only to workers, which have all corresponding worker class values in their
configuration (and-combination). A [reserved worker](UsersGuide.md#reserving-workers)
with a specific class only accepts jobs explicitly requesting that class.

For example, the following configuration ensures, that jobs with
`WORKER_CLASS=desktop` can be assigned _only_ to worker instances 1 and 2. Jobs
with `WORKER_CLASS=desktop,foo` can only be assigned to worker instance 2 which
has both the values `desktop` _and_ `foo`:

workers.ini

```ini
[1]
WORKER_CLASS = desktop

[2]
WORKER_CLASS = desktop,foo,bar
BAR = this value has precedence over the one from the "class:foo" section below

[3]
# WORKER_CLASS is not set

[4-10,20-25,30]
WORKER_CLASS = yet-another-class

[4-6]
WORKER_CLASS += appended-worker-class

[class:foo]
FOO = this value is present on all instances where WORKER_CLASS contains foo
BAR = this value is would be present in the same way but is overridden by slot 2
```

It is possible to specify comma-separated lists of instance numbers and ranges.
So in the example above the instances 4 to 10 (inclusive), 20 to 25 (inclusive)
and 30 will have the `WORKER_CLASS` set to `yet-another-class`.

Values specified in additional sections override values specified in preceding
sections. One can use `+=` to append sections instead. So in this example slots
4 to 6 will have the `WORKER_CLASS` set to
`yet-another-class,appended-worker-class`. As shown it is also possible to
specify a section with the name `[class:…]` to specify `WORKER_CLASS`-specific
values. Note that values in the concrete sections for instance numbers have
precedence.

Worker class values can also be set to additionally qualify workers or worker
instances for informational purposes, for example region and location tags
based on company conventions:

workers.ini

```ini
[global]
WORKER_CLASS = planet-earth,continent-antarctica,location-my_station
```

#### Worker class parallel limits

It is possible to restrict the number of parallel jobs running across all
workers for a specific class. This can be used, for example, to control access
to a shared resource or a target testing host from multiple openQA worker
hosts/slots in parallel.

To specify a limit on a worker class, append the `:limit=n` suffix (where `n` is
an integer) to the class name in the `WORKER_CLASS` setting of your `workers.ini`:

```ini
[1]
WORKER_CLASS = qemu_x86_64,shared_host:limit=1

[2]
WORKER_CLASS = qemu_x86_64,shared_host:limit=1
```

In the example above, even though both worker slots are online, openQA will
ensure that at most 1 job is scheduled or executing at any given time across
these workers. The limits count even, if a job only requires the `qemu_x86_64`
class but the worker still has the `shared_host:limit:1` class additionally to
the `qemu_x86_64` class. If a job cannot be scheduled due to this limit,
it will show `class limit reached (shared_host limit is 1)` as the scheduling
reason in the web UI.

### Running a custom worker engine

By default the openQA workers run the "isotovideo" application from PATH on the
worker host, that is in most cases
[isotovideo](https://github.com/os-autoinst/os-autoinst/blob/master/isotovideo).

You can run the worker engine inside a rootless Podman container by setting
`OS_AUTOINST_GIT_REPO` to a Git repository URL. openQA will automatically
construct a Podman command to clone, build, and execute `os-autoinst` from
that repository.

The preferred and most flexible way to configure this is to explicitly specify
the Git repositories for your test distribution and needles using `CASEDIR`
and `NEEDLES_DIR` so that a proper git directory is supplied (especially useful
for non-legacy tests). Here is a copy-pastable snippet using `openqa-clone-job`:

```sh
openqa-clone-job --skip-chained-deps --within-instance <target_job_url> \
  OS_AUTOINST_GIT_REPO=https://github.com/<your_username>/os-autoinst.git \
  OS_AUTOINST_GIT_BRANCH=<your_test_branch> \
  OS_AUTOINST_CONTAINER_IMAGE=registry.opensuse.org/devel/openqa/containers/osado-dev-container:latest \
  OS_AUTOINST_CONTAINER_SETUP='zypper -n in <some_package>' \
  CASEDIR=https://github.com/os-autoinst/os-autoinst-distri-opensuse.git \
  NEEDLES_DIR=https://github.com/os-autoinst/os-autoinst-needles-opensuse.git
```

The variables used in this snippet configure the following:

- `OS_AUTOINST_GIT_REPO`: The repository containing the custom `os-autoinst` engine.
- `OS_AUTOINST_GIT_BRANCH`: The branch to clone (defaults to `master`).
- `OS_AUTOINST_CONTAINER_IMAGE`: A custom container image to use (defaults to
  `registry.opensuse.org/devel/openqa/containers/os-autoinst_dev:latest`).
  `OS_AUTOINST_CONTAINER_IMAGE` requires `OS_AUTOINST_GIT_REPO` to be set.
  For openSUSE test-distribution testing, you can use the `osado-dev-container`
  which pre-installs necessary dependencies like `os-autoinst-distri-opensuse-deps`.
- `OS_AUTOINST_CONTAINER_SETUP`: Custom setup command executed inside
  the container between cloning the git repository and starting the engine.
  You can use it to install additional test dependencies.
- `CASEDIR` / `NEEDLES_DIR`: Point these to your public Git repositories so the
  container can clone and locate the required test scripts and needles.

#### Testing with internal repositories

For internal or private Git repositories, cloning directly inside the container
could fail due to missing SSL certificates. To simplify this, openQA automatically
detects if standard host system CA certificate directories (such as `/etc/ssl/certs`,
`/etc/pki`, `/usr/share/pki`, and `/var/lib/ca-certificates`) exist on the host.
If present, they are automatically volume-mounted read-only into the rootless
container. This allows the container's git command to securely verify internal git
servers without requiring any manual certificate or custom `ISOTOVIDEO` commands.

Alternatively, you can rely on the built-in fallback for legacy tests: the host
openQA worker's standard `share` and `tests` directories, as well as any instance
test caches (e.g. `/var/lib/openqa/cache/<instance_domain>`), are automatically
volume-mounted read-only into the rootless container. If you omit `CASEDIR` and
`NEEDLES_DIR`, the containerized engine will seamlessly find and access the local
or cached test distributions and needles already present on the worker.

_Note_: Running `os-autoinst` in a rootless container requires that the
`_openqa-worker` user has subuid/subgid ranges assigned in `/etc/subuid`
and `/etc/subgid`. If they are missing, you can configure them by running:
`usermod --add-subuids 100000-165535 --add-subgids 100000-165535 _openqa-worker`.
Additionally, AppArmor must allow `podman` to run unconfined (e.g. `pux`).
If podman still fails with `cannot re-exec process to join the existing user
namespace` after the subuid/subgid ranges above are set, this can be caused by
a stale podman runtime directory under `$OPENQA_BASEDIR/openqa/cache/podman/run`
(`.../run/containers` is passed as `--runroot`; for example
`/var/lib/openqa/cache/podman/run` on a packaged worker) that still records the
PID of a pause process that no longer exists. Current workers remove that stale
PID file automatically at job start when the recorded pause process is gone; on
older workers, stop all worker instances on the host and delete the directory;
the next job run recreates it.

### Automatic retries of jobs

You might encounter flaky openQA tests that fail sporadically. The best way to
address flaky test code is of course to fix the test code itself. For example,
if certain steps rely on external components over network, retries within the
test modules should be applied.

However, there can still be cases where you might want openQA to automatically
retrigger jobs. This can be achieved by setting the test variable `RETRY` in the
format `[:<description>](retries)` to an integer value with the maximum number
of retries and an optional description string separated by a colon. For example
triggering an openQA job with the variable `RETRY=2:bug#42` will retrigger an
openQA test on failure up to 2 totalling to up to 3 jobs. Note that the retry
jobs are scheduled immediately and will be executed as soon as possible
depending on available worker slots. Many factors can change in retries
impacting the reproducibility, e.g. the used worker host and instance, any
network related content, etc. By default openQA tests do not retry. The
optional, additional description string is used only for reference and has no
functional impact.

See [Automatic cloning of incomplete jobs](Installing.md#automatic_cloning_incomplete_jobs)
for an additional solution intended for administrators handling known issues
causing incomplete jobs.

[Custom hook scripts on "job done" based on result](Installing.md#custom_hook_scripts_job_done)
can be used to apply more elaborate issue detection and retriggering of tests.

<a id="job_dependencies"></a>

### Job dependencies

There are different dependency **types**, most importantly _chained_ and
_parallel_ dependencies.

A dependency is always between two jobs where one of the jobs is the _parent_
and one the _child_. The concept of parent and child jobs is **orthogonal** to
the concept of types.

A job can have multiple dependencies. So in conclusion, a job can have multiple
children and multiple parents at the same time and each child/parent-relation
can be of an arbitrary type.

Additionally, dependencies can be machine-specific (see
[Inter-machine dependencies](WritingTests.md#inter_machine_dependencies)
section).

#### Declaring dependencies

Dependencies are declared by adding a job setting on the child job specifying
its parents. There is one variable for each dependency type.

When starting jobs
[based on templates](UsersGuide.md#spawning_multiple_jobs_based_on_templates_isos_post)
the relevant settings are `START_AFTER_TEST`, `START_DIRECTLY_AFTER_TEST` and
`PARALLEL_WITH`. Details are explained for the different dependency types
specifically in the subsequent sections. Generally, if declaring a dependency
does not work as expected, be sure to check the "scheduled product" for the jobs
(which is linked on the info box of the details page of any created job).

When starting a single set of new jobs, the dependencies must be declared as
explained in the
[Further examples for advanced dependency handling](UsersGuide.md#further_examples_for_advanced_dependency_handling)
section. The variables mentioned in the subsequent sections do **not** apply.

##### Chained dependencies

_Chained_ dependencies declare that one test must only run after another test
has concluded. For instance, extra tests relying on a successfully finished
installation should declare a chained dependency on the installation test.

There are also _directly-chained_ dependencies. They are similar to _chained_
dependencies but are strictly a distinct type. The difference between _chained_
and _directly-chained_ dependencies is that directly-chained means the tests
must run directly after another on the same worker slot. This can be useful to
test efficiently on bare metal SUTs and other self-provisioning environments.

Tests that are waiting for their _chained_ parents to finish are shown as
"blocked" in the web UI. Tests that are waiting for their _directly-chained_
parents to finish are shown as "assigned" in the web UI.

To declare a _chained_ dependency add the variable `START_AFTER_TEST` with the
name(s) of test suite(s) after which the selected test suite is supposed to run.
Use a comma-separated list for multiple test suite dependencies, e.g.
`START_AFTER_TEST="kde,dhcp-server"`.

To declare a _directly-chained_ dependency add the variable
`START_DIRECTLY_AFTER_TEST`. It works in the same way as for _chained_
dependencies. Mismatching worker classes between jobs to run in direct sequence
on the same worker are considered an error.

> **NOTE:**
> The set of all jobs that have direct or indirect _directly-chained_
> dependencies between each other is sometimes called a _directly-chained
> cluster_. All jobs within the cluster will be assigned to a single worker-slot
> at the same time by the scheduler.

##### Parallel dependencies

_Parallel_ dependencies declare that tests must be scheduled to run at the same
time. An example are "multi-machine tests" which usually test some kind of
server and multiple clients. In this example the client tests should declare a
parallel dependency on the server tests.

To declare a _parallel_ dependency, use the `PARALLEL_WITH` variable with the
name(s) of test suite(s) that need other test suite(s) to run at the same time.
In other words, `PARALLEL_WITH` declares "I need this test suite to be running
during my run". Use a comma separated list for multiple test suite dependencies
(e.g. `PARALLEL_WITH="web-server,dhcp-server"`).

Keep in mind that the parent job _must be running until all children finish_.
Otherwise the scheduler will cancel child jobs once parent is done.

> **NOTE:**
> The set of all jobs that have direct or indirect _parallel_ dependencies
> between each other is sometimes called a _parallel cluster_. The scheduler can
> only assign these jobs if there is a sufficient number of free worker-slots. To
> avoid a parallel cluster from starvation its priority is increased gradually and
> eventually workers can be held back for the cluster.

###### Dependency pinning

It is possible to ensure that all jobs within the same _parallel_ cluster are
executed on the same worker host. This is useful for connecting the SUTs without
having to connect the physical worker hosts. Use `PARALLEL_ONE_HOST_ONLY=1` to
enable this. This setting can be applied as a test variable during the time
of scheduling as well as in the worker configuration file `workers.ini`.

> **WARNING:**
> You need to provide enough worker slots on single worker hosts to fit
> an entire cluster. So this feature is mainly intended to workaround situations
> where establishing a physical connection between worker hosts is problematic and
> should not be used needlessly. This feature is also still subject to change as
> we explore ways to make it more flexible.

<a id="inter_machine_dependencies"></a>

#### Inter-machine dependencies

Those dependencies make it possible to create job dependencies between tests
which are supposed to run on different machines.

To use it, simply append the machine name for each dependent test suite with an
`@` sign separated. If a machine is not explicitly defined, the variable
`MACHINE` of the current job is used for the dependent test suite.

Example 1:

    START_AFTER_TEST="kde@64bit-1G,dhcp-server@64bit-8G"

Example 2:

    PARALLEL_WITH="web-server@ipmi-fly,dhcp-server@ipmi-bee,http-server"

Then, in job templates, add test suite(s) and all of its dependent test
suite(s). Keep in mind to place the machines which have been explicitly defined
in a variable for each dependent test suite. Check out the following example
sections to get a better understanding.

#### Handling of related jobs on failure / cancellation / restart

openQA tries to handle things sensibly when jobs with dependencies either fail,
or are manually cancelled or restarted:

- When a chained or parallel parent fails or is cancelled, all children will be
  cancelled.

- When a parent is restarted, all children are also restarted recursively.

- When a parallel child is restarted, the parent and siblings will also be
  restarted.

- When a **regularly** chained child is restarted, the parent is only restarted if
  it failed. This will usually be fine, but be aware that if an asset uploaded
  by the chained parent has been cleaned up, the child may fail immediately. To
  deal with this case, just restart the parent to recreate the asset.

- When a **directly** chained child is restarted, all directly chained parents are
  recursively restarted (but not directly chained siblings). Otherwise it would
  not be possible to guarantee that the jobs run directly after each other on
  the same worker.

- When a parallel **child** fails or is cancelled, the parent and all other
  children are also cancelled. This behaviour is intended for closely-related
  clusters of jobs, e.g. high availability tests, where it's sensible to assume
  the entire test is invalid if any of its components fails. A special variable
  can be used to change this behaviour. Setting a parallel parent job's
  PARALLEL_CANCEL_WHOLE_CLUSTER to a false value, i.e. 0, changes this so that,
  if one of its children fails or is cancelled but the parent has other pending
  or active children, the parent and the other children will not be cancelled.
  This behaviour makes more sense if the parent is providing services to the
  various children but the children themselves are not closely related and a
  failure of one does not imply that the tests run by the other children and the
  parent are invalid.

##### Further notes

- The API also allows to skip restarting parents via `skip_parents=1` and to skip restarting children via `skip_children=1`. It is also possible to skip
  restarting only passed and softfailed children via
  `skip_ok_result_children=1`.

- Restarting multiple directly chained children individually is not possible
  because the parent would be restarted twice which is not possible. So one
  needs to restart the parent job instead. Use the mentioned
  `skip_ok_result_children=1` to restart only jobs which are not ok

#### Handling of dependencies when cloning jobs

Be sure to have read the [job dependencies](WritingTests.md#job-dependencies)
section to have an understanding of different dependency types and the
distinction between parents and children.

When cloning a job via `openqa-clone-job`, parent jobs are cloned as well by
default, regardless of the type. Use `--skip-deps` to avoid cloning parent jobs.
Use `--skip-chained-deps` to avoid cloning parents of the types `CHAINED` and
`DIRECTLY_CHAINED`. When cloning a job via `openqa-clone-job`, child jobs of the
type `PARALLEL` are cloned by default. Use `--clone-children` to clone child
jobs of other types as well. By default, only direct children are considered
(regardless of the type). Use `--max-depth` to specify a higher depth (`0`
denotes infinity). Be aware that this affects siblings as well when cloning
parents (as explained in the previous paragraph).

As a consequence it makes a difference which job of the dependency tree is
cloned, especially with default parameters. Examples:

- Cloning a _chained child_ (e.g. an "extra" test) will clone its parents (e.g.
  an "installation" test) as well but **not** vice versa.

- To clone a parallel cluster, the _parallel parent_ should be cloned (e.g. the
  "server" test). When cloning a parallel child, only _that_ child and the parent
  will be cloned but not the siblings (e.g. the other "client" tests).

#### Examples

Assume there is a test suite `A` supposed to run on machine `64bit-8G`.
Additionally, test suite `B` supposed to run on machine `64bit-1G`.

That means test suite `B` needs the variable `START_AFTER_TEST=A@64bit-8G`. This
results in the following dependency:

```
A@64bit-8G --> B@64bit-1G
```

##### Implicitly inherit machines from parent

Assume test suite `A` is supposed to run on the machines `64bit` and `ppc`.
Additionally, test suite `B` is supposed to run on both of these machines as
well. This can be achieved by simply adding the variable `START_AFTER_TEST=A` to
test suite `B` (omitting the machine at all). openQA take the best matches. This
results in the following dependencies:

    A@64bit --> B@64bit
    A@ppc --> B@ppc

##### Conflicting machines prevent inheritance from parent

Assume test suite `A` is supposed to run on machine `64bit-8G`. Additionally,
test suite `B` is supposed to run on machine `64bit-1G`. Adding the variable
`START_AFTER_TEST=A` to test suite `B` will **not** work. That means openQA will
**not** create a job dependency and instead shows an error message. So it is
required to explicitly define the variable as `START_AFTER_TEST=A@64bit-8G` in
that case. Consider a different example: Assume test suite `A` is supposed to
run on the machines `ppc`, `64bit` and `s390x`. Additionally, there are 3
testsuites `B` on `ppc-1G`, `C` on `ppc-2G` and `D` on `ppc64le`. Adding the
variable `PARALLEL_WITH=A@ppc` to the test suites `B`, `C` and `D` will result
in the following dependencies:

                A@ppc
                  ^
               /  |  \
             /    |    \
    B@ppc-1G  C@ppc-2G  D@ppc64le

openQA will also show errors that test suite `A` is not necessary on the
machines `64bit` and `s390x`.

##### Implicitly creating a dependency on same machine

Assume the value of the variable `START_AFTER_TEST` or `PARALLEL_WITH` **only**
contains a test suite name but no machine (e.g. `START_AFTER_TEST=A,B` or
`PARALLEL_WITH=A,B`).

In this case openQA will create job dependencies that are scheduled on the same
machine if all test suites are placed on the same machine.

#### Notes regarding directly chained dependencies

Having multiple jobs with `START_DIRECTLY_AFTER_TEST` pointing to the same
parent job is possible, e.g.:

```
    / --> B --> C
A <
    \ --> D --> E
```

Of course only either `B` or `D` jobs can really be started **directly** after
`A`. However, the use of `START_DIRECTLY_AFTER_TEST` still makes sure that no
completely different job is executed in the middle and of course that all of
these jobs are executed on the same worker.

The directly chained sub-trees are executed in alphabetical order. So the above
tree would result in the following execution order: `A, B, C, D, E`. If `A`
fails, none of the other jobs are attempted to be executed. If `B` fails, `C` is
not attempted to be executed but `D` and `E` are. The assumption is that the
average error case does not leave the system in a completely broken state and
possibly required cleanup is done in the post fail hook.

Directly chained dependencies and regularly chained dependencies can be mixed.
This allows to create a dependency tree which contains multiple directly chained
sub-trees. Be aware that these sub-trees might be executed on **different**
workers and depending on the tree even be executed in parallel.

#### Worker requirements

`CHAINED` and `DIRECTLY_CHAINED` dependencies require only one worker.
`PARALLEL` dependencies on the other hand require as many free workers as jobs
are present in the parallel cluster.

##### Examples

**`CHAINED` - i.e. test basic functionality before going advanced - requires 1 worker**

```
A --> B --> C
```

Define test suite A, then define B with variable `START_AFTER_TEST=A` and then
define C with `START_AFTER_TEST=B`.

-or-

Define test suite A, B and then define C with `START_AFTER_TEST=A,B`. In this
case however the start order of A and B is not specified. But C will start only
after A and B are successfully done.

**`PARALLEL` basic High-Availability**

```
A
^
B
```

Define test suite A and then define B with variable `PARALLEL_WITH=A`. A in this
case is parent test suite to B and must be running throughout B run.

**`PARALLEL` with multiple parents - i.e. complex support requirements for one test - requires 4 workers**

```
A B C
\ | /
  ^
  D
```

Define test suites A,B,C and then define D with `PARALLEL_WITH=A,B,C`. A,B,C run
in parallel and are parent test suites for D and all must run until D finish.

**`PARALLEL` with one parent - i.e. running independent tests against one server - requires at least 2 workers**

```
   A
   ^
  /|\
 B C D
```

Define test suite A and then define B,C,D with `PARALLEL_WITH=A`. B,C,D run
sequentially (or in parallel depending on worker availability) and all must
finish before A finish. and then define B,C,D with PARALLEL_WITH=A
A is parent test suite for B, C, D (all can run in parallel).
Children B, C, D can run and finish anytime, but A must run until all B, C, D finishes.

### Writing multi-machine tests

Scenarios requiring more than one system under test (SUT), like High
Availability testing, are covered as multi-machine tests (MM tests) in this
section.

openQA approaches multi-machine testing by assigning parallel dependencies
between individual jobs (which are explained in the previous section). For MM
tests specifically, also take note of the following remarks:

- _Everything needed for MM tests must be running as a test job_ (or you are on
  your own). Even support infrastructure (custom DHCP, NFS, etc. if required),
  which in principle is not part of the actual testing, must have a defined test
  suite so a test job can be created.

- The openQA scheduler makes sure _tests are started as a group_ and in right
  order, _cancelled as a group_ if some dependencies are violated and _cloned as
  a group_ if requested (according to the specified job dependencies).

- openQA does _not_ automatically synchronize individual steps of the tests.

- openQA provides a _locking server for basic synchronization_ of tests (e.g.
  wait until services are ready for failover). The correct usage of these locks
  is the responsibility of the test writer (beware deadlocks).

In short, writing multi-machine tests adds a few more layers of complexity:

1.  Documenting the dependencies and order between individual tests
2.  Synchronization between individual tests
3.  Actual technical realization (i.e.
    [custom networking](Networking.md#networking))

### Test synchronization and locking API

openQA provides a locking API. To use it in your test files import the `lockapi`
package (_use lockapi;_). It provides the following functions: `mutex_create`,
`mutex_lock`, `mutex_unlock`, `mutex_wait`

Each of these functions takes the name of the mutex lock as first parameter. The
name must not contain the "-" character. Mutex locks are associated with the
caller's job.

`mutex_lock` tries to lock the mutex for the caller's job. The `mutex_lock` call
blocks if the mutex does not exist or has been locked by a different job.

`mutex_unlock` tries to unlock the mutex. If the mutex is locked by a different
job, `mutex_unlock` call blocks until the lock becomes available. If the mutex
does not exist the call returns immediately without doing anything.

`mutex_wait` is a combination of `mutex_lock` and `mutex_unlock`. It displays
more information about mutex state (time spent waiting, location of the lock).
Use it if you need to wait for a specific action from single place (e.g. that
Apache is running on the master node).

`mutex_create` creates a new mutex which is initially unlocked. If the mutex
already exists the call returns immediately without doing anything.

Mutexes are addressed by _their name_. Each cluster of parallel jobs (defined
via `PARALLEL_WITH` dependencies) has its own namespace. That means concurrently
running jobs in different parallel job clusters use distinct mutexes (even if
the same names are used).

The `mmapi` package provides `wait_for_children` which the parent can use to
wait for the children to complete.

```perl
use lockapi;
use mmapi;

# On parent job
sub run {
    # ftp service started automatically on boot
    assert_screen 'login', 300;

    # unlock by creating the lock
    mutex_create 'ftp_service_ready';

    # wait until all children finish
    wait_for_children;
}

# On child we wait for ftp server to be ready
sub run {
    # wait until ftp service is ready
    # performs mutex lock & unlock internally
    mutex_wait 'ftp_service_ready';

    # connect to ftp and start downloading
    script_run 'ftp parent.job.ip';
    script_run 'get random_file';
}

# Mutexes can be used also for garanting exclusive access to resource
# Example on child when only one job should access ftp at time
sub run {
    # wait until ftp service is ready
    mutex_lock 'ftp_service_ready';

    # Perform operation with exclusive access
    script_run 'ftp parent.job.ip';
    script_run 'put only_i_am_here';
    script_run 'bye';

    # Allow other jobs to connect afterwards
    mutex_unlock 'ftp_service_ready';
}
```

Sometimes it is useful to wait for a certain action from the child or sibling
job rather than the parent. In this case the child or sibling will create a
mutex and any cluster job can lock/unlock it.

The child can however die at any time. To prevent parent deadlock in this
situation, it is required to pass the mutex owner's job ID as a second parameter
to `mutex_lock` and `mutex_wait`. The mutex owner is the job that creates the
mutex. If a child job with a given ID has already finished, `mutex_lock` calls
die. The job ID is also required when unlocking such a mutex.

Wait until the child reaches given point

```perl
use lockapi;
use mmapi;

sub run {
    my $children = get_children();

    # let's suppose there is only one child
    my $child_id = (keys %$children)[0];

    # this blocks until the lock is available and then does nothing
    mutex_wait('child_reached_given_point', $child_id);

    # continue with the test
}
```

Mutexes are a way to wait for specific events from a single job. When we need
multiple jobs to reach a certain state we need to use barriers.

To create a barrier call `barrier_create` with the parameters name and count.
The name serves as an ID (same as with mutexes). The count parameter specifies
the number of jobs needed to call `barrier_wait` to unlock barrier. There is an
optional `barrier_wait` parameter called `check_dead_job`. When used it will
kill all jobs waiting in `barrier_wait` if one of the cluster jobs dies.
It prevents waiting for states that will never be reached (and eventually dies
on job timeout). It should be set only on one of the `barrier_wait` calls.

An example would be one master and three worker jobs and you want to do initial
setup in the three worker jobs before starting main actions. In such a case you
might use `check_dead_job` to avoid useless actions when one of the worker jobs
dies.

Check for dead jobs while waiting for barrier

```perl
use lockapi;

# In main.pm
barrier_create('NODES_CONFIGURED', 4);

# On master job
sub run {
    assert_screen 'login', 300;

    # Master is ready, waiting while workers are configured (check_dead_job is optional)
    barrier_wait {name => "NODES_CONFIGURED", check_dead_job => 1};

    # When 4 jobs called barrier_wait they are all unblocked
    script_run 'create_cluster';
    script_run 'test_cluster';

    # Notify all nodes that we are finished
    mutex_create 'CLUSTER_CREATED';
    wait_for_children;
}

# On 3 worker jobs
sub run {
    assert_screen 'login', 300;

    # do initial worker setup
    script_run 'zypper in HA';
    script_run 'echo IP > /etc/HA/node_setup';

    # Join the group of jobs waiting for each other
    barrier_wait 'NODES_CONFIGURED';

    # Don't finish until cluster is created & tested
    mutex_wait 'CLUSTER_CREATED';
}
```

Getting information about parents and children

Getting info about parents / children

```perl
use Mojo::Base "basetest";
use testapi;
use mmapi;

sub run {
    # returns a hash ref containing (id => state) for all children
    my $children = get_children();

    for my $job_id (keys %$children) {
      print "$job_id is cancelled\n" if $children->{$job_id} eq 'cancelled';
    }

    # returns an array with parent ids, all parents are in running state (see Job dependencies above)
    my $parents = get_parents();

    # let's suppose there is only one parent
    my $parent_id = $parents->[0];

    # any job id can be queried for details with get_job_info()
    # it returns a hash ref containing these keys:
    #   name priority state result worker_id
    #   t_started t_finished test
    #   group_id group settings
    my $parent_info = get_job_info($parent_id);

    # it is possible to query variables set by openqa frontend,
    # this does not work for variables set by backend or by the job at runtime
    my $parent_name = $parent_info->{settings}->{NAME}
    my $parent_desktop = $parent_info->{settings}->{DESKTOP}
    # !!! this does not work, VNC is set by backend !!!
    # my $parent_vnc = $parent_info->{settings}->{VNC}
}
```

### Support Server based tests

The idea is to have a dedicated "helper server" to allow advanced network based
testing.

Support server takes advantage of the basic parallel setup as described in the
previous section, with the support server being the parent test 'A' and the test
needing it being the child test 'B'. This ensures that the test 'B' always have
the support server available.

#### Preparing the supportserver

The support server image is created by calling a special test, based on the
autoyast test:

```sh
openqa-cli api -X post jobs DISTRI=opensuse VERSION=13.2 \
    ISO=openSUSE-13.2-DVD-x86_64.iso  ARCH=x86_64 FLAVOR=Server-DVD \
    TEST=supportserver_generator MACHINE=64bit DESKTOP=textmode  INSTALLONLY=1 \
    AUTOYAST=supportserver/autoyast_supportserver.xml SUPPORT_SERVER_GENERATOR=1 \
    PUBLISH_HDD_1=supportserver.qcow2
```

This produces QEMU image 'supportserver.qcow2' that contains the supportserver.
The 'autoyast_supportserver.xml' should define correct user and password, as
well as packages and the common configuration.

More specific role the supportserver should take is then selected when the
server is run in the actual test scenario.

#### Using the supportserver

In the Test suites, the supportserver is defined by setting:

```ini
HDD_1=supportserver.qcow2
SUPPORT_SERVER=1
SUPPORT_SERVER_ROLES=pxe,qemuproxy
WORKER_CLASS=server,qemu_autoyast_tap_64
```

where the `SUPPORT_SERVER_ROLES` defines the specific role (see code in
'tests/support_server/setup.pm' for available roles and their definition), and
`HDD_1` variable must be the name of the supportserver image as defined via
`PUBLISH_HDD_1` variable during supportserver generation. If the support server
is based on older SUSE versions (opensuse 11.x, SLE11SP4..) it may also be
needed to add `HDDMODEL=virtio-blk`. In case of QEMU backend, one can also use
`BOOTFROM=c`, for faster boot directly from the `HDD_1` image.

Then for the 'child' test using this supportserver, the following additional
variable must be set: `PARALLEL_WITH=supportserver-pxe-tftp` where
'supportserver-pxe-tftp' is the name given to the supportserver in the test
suites screen. Once the tests are defined, they can be added to openQA in the
usual way:

```sh
openqa-cli api -X post isos DISTRI=opensuse VERSION=13.2 \
        ISO=openSUSE-13.2-DVD-x86_64.iso ARCH=x86_64 FLAVOR=Server-DVD
```

where the `DISTRI`, `VERSION`, `FLAVOR` and `ARCH` correspond to the job group
containing the tests. Note that the networking is provided by tap devices, so
both jobs should run on machines defined by (apart from others) having
`NICTYPE=tap`, `WORKER_CLASS=qemu_autoyast_tap_64`.

a simple tftp test

Let's assume that we want to test tftp client operation. For this, we setup the
supportserver as a tftp server:

```ini
HDD_1=supportserver.qcow2
SUPPORT_SERVER=1
SUPPORT_SERVER_ROLES=dhcp,tftp
WORKER_CLASS=server,qemu_autoyast_tap_64
```

With a test-suites name `supportserver-opensuse-tftp`.

The actual test 'child' job, will then have to set
`PARALLEL_WITH=supportserver-opensuse-tftp`, and also other variables according
to the test requirements. For convenience, we have also started a dhcp server on
the supportserver, but even without it, network could be set up manually by
assigning a free ip address (e.g. 10.0.2.15) on the system of the test job.

The code in the \*.pm module doing the actual tftp test could then look
something like the example below

```perl
use Mojo::Base 'basetest';
use testapi;

sub run {
  my $script="set -e -x\n";
  $script.="echo test >test.txt\n";
  $script.="time tftp ".$server_ip." -c put test.txt test2.txt\n";
  $script.="time tftp ".$server_ip." -c get test2.txt\n";
  $script.="diff -u test.txt test2.txt\n";
  script_output($script);

}
```

assuming of course, that the tested machine was already set up with necessary
infrastructure for tftp, e.g. network was set up, tftp rpm installed and tftp
service started, etc. All of this could be conveniently achieved using the
autoyast installation, as shown in the next section.

autoyast based tftp test

Here we will use autoyast to setup the system of the test job and the
os-autoinst autoyast testing infrastructure. For supportserver, this means using
proxy to access QEMU provided data, for downloading autoyast profile and tftp
verify script:

```ini
HDD_1=supportserver.qcow2
SUPPORT_SERVER=1
SUPPORT_SERVER_ROLES=pxe,qemuproxy
WORKER_CLASS=server,qemu_autoyast_tap_64
```

The actual test 'child' job, will then be defined as:

```ini
AUTOYAST=autoyast_opensuse/opensuse_autoyast_tftp.xml
AUTOYAST_VERIFY=autoyast_opensuse/opensuse_autoyast_tftp.sh
DESKTOP=textmode
INSTALLONLY=1
PARALLEL_WITH=supportserver-opensuse-tftp
```

again assuming the support server's name being `supportserver-opensuse-tftp`.
Note that the `pxe` role already contains `tftp` and `dhcp` server role, since
they are needed for the pxe boot to work.

The tftp test defined in the `autoyast_opensuse/opensuse_autoyast_tftp.sh` file
could be something like:

```sh
set -e -x
echo test >test.txt
time tftp #SERVER_URL# -c put test.txt test2.txt
time tftp #SERVER_URL# -c get test2.txt
diff -u test.txt test2.txt && echo "AUTOYAST OK"
```

and the rest is done automatically, using already prepared test modules in
`tests/autoyast` subdirectory.

### Using text consoles and the serial terminal

Typically the OS you are testing will boot into a graphical shell e.g. The
Gnome desktop environment. This is fine if you wish to test a program with a
GUI, but in many situations you will need to enter commands into a textual
shell (e.g Bash), TTY, text terminal, command prompt, TUI etc.

openQA has two basic methods for interacting with a text shell. The first uses
the same input and output methods as when interacting with a GUI, plus a
serial port for getting raw text output from the SUT. This is primarily
implemented with VNC and so I will referrer to it as the VNC text console.

The serial port device which is used with the VNC text console is the default
virtual serial port device in QEMU (i.e. the device configured with the
`-serial` command line option). I will refer to this as the "default serial
port". openQA currently only uses this serial port for one way communication
from the SUT to the host.

The second method uses another serial port for both input and output. The SUT
attaches a TTY to the serial port which os-autoinst logs into. All
communication is therefore text based, similar to if you SSH'd into a remote
machine. This is called the serial terminal console (or the virtio console,
see implementation section for details).

The VNC text console is very slow and expensive relative to the serial
terminal console, but allows you to continue using `assert_screen` and is more
widely supported. Below is an example of how to use the VNC text console.

To access a text based console or TTY, you can do something like the

following.

```perl
use 5.018;
use Mojo::Base 'opensusebasetest';
use testapi;
use utils;

sub run {
    wait_boot;  # Utility function defined by the SUSE distribution
    select_console 'root-console';
}
```

This will select a text TTY and login as the root user (if necessary). Now
that we are on a text console it is possible to run scripts and observe their
output either as raw text or on the video feed.

Note that `root-console` is defined by the distribution, so on different
distributions or operating systems this can vary. There are also many utility
functions that wrap `select_console`, so check your distribution's utility
library before using it directly.

Using the `assert_script_run` and `script_output` commands

```perl
assert_script_run('cd /proc');
my $cpuinfo = script_output('cat cpuinfo');
if($cpuinfo =~ m/avx2/) {
    # Do something which needs avx2
}
else {
    # Do some workaround
}
```

This returns the contents of the SUT's /proc/cpuinfo file to the test script and
then searches it for the term 'avx2' using a regex.

The `script_run` and `script_output` are high level commands which use
`type_string` and `wait_serial` underneath. Sometimes you may wish to use lower
level commands which give you more control, but be warned that it may also make
your code less portable.

The command `wait_serial` watches the SUT's serial port for text output and
matches it against a regex. `type_string` sends a string to the SUT like it was
typed in by the user over VNC.

#### Using a serial terminal

> **IMPORTANT:**
> You need a QEMU version \>= 2.6.1 and to set the `VIRTIO_CONSOLE`
> variable to 1 to use this with the QEMU backend (it is enabled by default for
> [os-autoinst-distri-
> opensuse](https://github.com/os-autoinst/os-autoinst-distri-opensuse) tests). The svirt backend uses the `SERIAL_CONSOLE` variable, but only
> on s390x machines it has been confirmed to be working (failing on Hyper-V,
> VMware and XEN, see <a href="https://progress.opensuse.org/issues/55985" id="55985">poo</a>).

Usually openQA controls the system under test using VNC. This allows the use of
both graphical and text based consoles. Key presses are sent individually as VNC
commands and output is returned in the form of screen images and text output
from the SUT's default serial port.

Sending key presses over VNC is very slow, so for tests which send a lot of text
commands it is much faster to use a serial port for both sending shell commands
and received program output.

Communicating entirely using text also means that you no longer have to worry
about your needles being invalidated due to a font change or similar. It is also
much cheaper to transfer text and test it against regular expressions than
encode images from a VNC feed and test them against sample images (needles).

On the other hand you can no longer use `assert_screen` or take a screen shot
because the text is never rendered as an image. A lot of programs will also send
ANSI escape sequences which will appear as raw text to the test script instead
of being interpreted by a terminal emulator which then renders the text.

```perl
select_console('root-virtio-terminal');  # Selects a virtio based serial terminal
```

The above code will cause `type_string` and `wait_serial` to write and read from
a virtio serial port. A distribution specific call back will be made which
allows os-autoinst to log into a serial terminal session running on the SUT.
Once `select_console` returns you should be logged into a TTY as root.

> **NOTE:**
> for [os-autoinst-distri-opensuse](https://github.com/os-autoinst/os-autoinst-distri-opensuse)
> tests instead of using `select_console('root-virtio-terminal')` directly is the
> preferred way to use wrapper `select_serial_terminal()`, which handles all
> backends:

```perl
# Selects a virtio based serial terminal if available or fallback to the best suitable console
# for the current backend.
select_serial_terminal();
```

If you are struggling to visualise what is happening, imagine SSH-ing into a
remote machine as root, you can then type in commands and read the results as if
you were sat at that computer. What we are doing is much simpler than using an
SSH connection (it is more like using GNU `screen` with a serial port), but the
end result looks quite similar.

As mentioned above, changing input and output to a serial terminal has the
effect of changing where `wait_serial` reads output from. On a QEMU VM
`wait_serial` usually reads from the default serial port which is also where the
kernel log is usually output to.

When switching to a virtio based serial terminal, `wait_serial` will then read
from a virtio serial port instead. However the default serial port still exists
and can receive output. Some utility library functions are hard coded to
redirect output to the default serial port and expect that `wait_serial` will be
able to read it. Usually it is not too difficult to fix the utility function,
you just need to remove some redirection from the relevant shell command.

Another common problem is that some library or utility function tries to take a
screen shot. The hard part is finding what takes the screen shot, but then it is
just a simple case of checking `is_serial_terminal` and not taking the screen
shot if we are on a serial terminal console.

Distributions usually wrap `select_console`, so instead of using it directly,
you can use something like the following which is from the OpenSUSE test suite.

```perl
if (select_serial_terminal()) {
        # Do something which only works, or is necessary, on a serial terminal
}
```

This selects the virtio based serial terminal console if possible. If it is
available then it returns true. It is also possible to check if the current
console is a serial terminal by calling `is_serial_terminal`.

Once you have selected a serial terminal, the video feed will disappear from the
live view, however at the bottom of the live screen there is a separate text
feed. After the test has finished you can view the serial log(s) in the assets
tab. You will probably have two serial logs; `serial0.txt` which is written from
the default serial port and `serial_terminal.txt`.

Now that you are on a serial terminal console everything will start to go a lot
faster. So much faster in fact that race conditions become a big issue.
Generally these can be avoided by using the higher level functions such as
`script_run` and `script_output`.

It is rarely necessary to use the lower level functions, however it helps to
recognise problems caused by race conditions at the lower level, so please read
the following section regardless.

So if you do need to use `type_string` and `wait_serial` directly then try to
use the following pattern:

1\) Wait for the terminal prompt to appear. 2) Send your command 3) Wait for
your command text to be echoed by the shell (if applicable) 4) Send enter 5)
Wait for your command output (if applicable)

To illustrate this is a snippet from the LTP test runner which uses the lower
level commands to achieve a little bit more control. I have numbered the lines
which correspond to the steps above.

```perl
my $fin_msg    = "### TEST $test->{name} COMPLETE >>> ";
my $cmd_text   = qq($test->{command}; echo "$fin_msg\$?");
my $klog_stamp = "echo 'OpenQA::run_ltp.pm: Starting $test->{name}' > /dev/$serialdev";

# More variables and other stuff

if (is_serial_terminal) {
        script_run($klog_stamp);
        wait_serial(serial_term_prompt(), undef, 0, no_regex => 1); #Step 1
        type_string($cmd_text);                             #Step 2
        wait_serial($cmd_text, undef, 0, no_regex => 1);        #Step 3
        type_string("\n");                                  #Step 4
} else {
        # None serial terminal console code (e.g. the VNC console)
}
my $test_log = wait_serial(qr/$fin_msg\d+/, $timeout, 0, record_output => 1); #Step 5
```

The first `wait_serial` (Step 1) ensures that the shell prompt has appeared. If
we do not wait for the shell prompt then it is possible that we can send input
to whatever command was run before. In this case that command would be 'echo'
which is used by `script_run` to print a 'finished' message.

It is possible that echo was able to print the finish message, but was then
suspended by the OS before it could exit. In which case the test script is able
to race ahead and start sending input to echo which was intended for the shell.
Waiting for the shell prompt stops this from happening.

INFO: It appears that echo does not read STDIN in this case, and so the input
will stay inside STDIN's buffer and be read by the shell (Bash). Unfortunately
this results in the input being displayed twice: once by the terminal's echo
(explained later) and once by Bash. Depending on your configuration the behavior
could be completely different

The function `serial_term_prompt` is a distribution specific function which
returns the characters previously set as the shell prompt (e.g. export PS1="# ",
see the bash(1) or dash(1) man pages). If you are adapting a new distribution to
use the serial terminal console, then we recommend setting a simple shell prompt
and keeping track of it with utility functions.

The `no_regex` argument tells wait_serial to use simple string matching instead
of regular expressions, see the implementation section for more details. The
other arguments are the timeout (`undef` means we use the default) and a boolean which inverts the result of `wait_serial`. These are explained in the
`os-autoinst/testapi.pm` documentation. Then the test script enters our command with `type_string` (Step 2) and waits
for the command's text to be echoed back by the system under test. Terminals
usually echo back the characters sent to them so that the user can see what they
have typed.

However this can be disabled (see the stty(1) man page) or possibly even
unimplemented on your terminal. So this step may not be applicable, but it
provides some error checking so you should think carefully before disabling echo
deliberately.

We then consume the echo text (Step 3) before sending enter, to both check that
the correct text was received and also to separate it from the command output.
It also ensures that the text has been fully processed before sending the
newline character which will cause the shell to change state.

It is worth reminding oneself that we are sending and receiving data extremely
quickly on an interface usually limited by human typing speed. So any string
which results in a significant state change should be treated as a potential
source of race conditions.

Finally we send the newline character and wait for our custom finish message.
`record_output` is set to ensure all the output from the SUT is saved (see the
next section for more info).

What we do **not** do at this point, is wait for the shell prompt to appear. That
would consume the prompt character breaking the next call to `script_run`.

We choose to wait for the prompt just before sending a command, rather than
after it, so that Step 5 can be deferred to a later time. In theory this allows
the test script to perform some other work while the SUT is busy.

#### Sending new lines and continuation characters

The following command will timeout: `script_run("echo "1n2"")`. The reason being `script_run` will call `wait_serial("echo "1n2"")` to check that the
command was entered successfully and echoed back (see above for explanation of
serial terminal echo, note the echo shell command has not been executed yet).
However the shell will translate the newline characters into a newline character
plus '\>', so we will get something similar to the following output.

```shell
echo "1
> 2"
```

The '\>' is unexpected and will cause the match to fail. One way to fix this is
simply to do `echo -e "1\n2"`. In this case Perl will not replace n with a
newline character, instead it will be passed to echo which will do the
substitution instead (note the '-e' switch for echo).

In general you should be aware that, Perl, the guest kernel and the shell may
transform whatever character sequence you enter. Transformations can be spotted
by comparing the input string with what `wait_serial` actually finds.

#### Sending signals - ctrl-c and ctrl-d

On a VNC based console you simply use `send_key` like follows.

```perl
send_key('ctrl-c');
```

This usually (see termios(3)) has the effect of sending SIGINT to whatever
command is running. Most commands terminate upon receiving this signal (see
signal(7)).

On a serial terminal console the `send_key` command is not implemented (see
implementation section). So instead the following can be done to achieve the
same effect.

```perl
type_string('', terminate_with => 'ETX');
```

The ETX ASCII code means End of Text and usually results in SIGINT being raised.
In fact pressing `ctrl-c` may just be translated into ETX, so you might consider
this a more direct method. Also you can use 'EOT' to do the same thing as
pressing `ctrl-d`.

You also have the option of using Perl's control character escape sequences in
the first argument to `type_string`. So you can also send ETX with:

```perl
type_string("\cC");
```

The `terminate_with` parameter just exists to display intention. It is also
possible to send any character using the hex code like 'x0f' which may have the
effect of pressing the magic SysRq key if you are lucky.

#### The virtio serial terminal implementation

The os-autoinst package supports several types of 'consoles' of which the virtio
serial terminal is one. The majority of code for this console is located in
consoles/virtio_terminal.pm and consoles/serial_screen.pm (used also by the
svirt serial console). However there is also related code in backends/qemu.pm
and distribution.pm.

You may find it useful to read the documentation in virtio_terminal.pm and
serial_screen.pm if you need to perform some special action on a terminal such
as triggering a signal or simulating the SysRq key. There are also some console
specific arguments to `wait_serial` and `type_string` such as `record_output`.

The virtio 'screen' essentially reads data from a socket created by QEMU into a
ring buffer and scans it after every read with a regular expression. The ring
buffer is large enough to hold anything you are likely to want to match against,
but not too large as to cause performance issues. Usually the contents of this
ring buffer, up to the end of the match, are returned by `wait_serial`. This
means earlier output will be overwritten once the ring buffer's length is
exceeded. However you can pass `record_output` which saves the output to a
separate unlimited buffer and returns that instead.

Like `record_output`, the `no_regex` argument is a console specific argument
supported by the serial terminal console. It may or may not have some
performance benefits, but more importantly it allows you to easily match
arbitrary strings which may contain regex escape sequences. To be clear,
`no_regex` hints that `wait_serial` should just treat its input as a plain
string and use the Perl library function `index` to search for a match in the
ring buffer.

The `send_key` function is not implemented for the serial terminal console
because the openQA console implementation would need to map key actions like
`ctrl-c` to a character and then send that character. This may mislead some
people into thinking they are actually sending `ctrl-c` to the SUT and also
requires openQA to choose what character `ctrl-c` represents which varies across
terminal configurations.

Very little of the code (perhaps none) is specific to a virtio based serial
terminal and can be reused with a physical serial port, SSH socket, IPMI or some
other text based interface. It is called the virtio console because the current
implementation just uses a virtio serial device in QEMU (and it could easily be
converted to an emulated port), but it otherwise has nothing to do with the
virtio standard and so you should avoid using the name 'virtio console' unless
specifically referring to the QEMU virtio implementation.

As mentioned previously, ANSI escape sequences can be a pain. So we try to avoid
them by informing the shell that it is running on a 'dumb' terminal (see the
SUSE distribution's serial terminal utility library). However some programs
ignore this, but piping there output into `tee` is usually enough to stop them
outputting non-printable characters.

### MCP Support

The [Model Context Protocol](https://modelcontextprotocol.io/) (MCP) is a standard
that allows Large Language Models (LLMs) to interact with web services. MCP is
supported natively by openQA, but still considered experimental, and therefore
needs to be enabled manually in `openqa.ini`.

```ini
[global]
mcp_enabled = read-only
```

Once enabled the experimental MCP endpoint becomes available under the path
`/mcp`. At the moment all implemented MCP tools are read-only,
that means LLMs can review information provided by openQA, but are unable to
make changes or trigger actions. Once write operations become available
with future updates, they will have to be enabled with a different setting
in `openqa.ini` for security reasons.

Most MCP clients today support Bearer token authentication, so that is what
openQA relies on as well. More authentication mechanisms will be added as
the technology evolves.

This example configuration in the `mcp.json` format, which is commonly used
by MCP clients, shows how to include an openQA personal access token by
setting the `Authorization` HTTP header:

```json
{
  "mcpServers": {
    "openqa": {
      "url": "http://127.0.0.1:9526/mcp",
      "headers": {
        "Authorization": "Bearer USER:KEY:SECRET"
      }
    }
  }
}
```

#### 3rd Party MCP Clients

##### gemini-cli

Once you have installed and set up
[gemini-cli](https://github.com/google-gemini/gemini-cli), you can use the
`gemini mcp` command to add openQA:

```shell
gemini mcp add openqa http://127.0.0.1:9526/mcp -H 'Authorization: Bearer USER:KEY:SECRET' -t http
```

After restarting gemini-cli, it will automatically discover available openQA
tools and make use of them on its own:

    ╭────────────────────────────────────────────────────╮
    │  > give me a brief summary for openQA job 5265754  │
    ╰────────────────────────────────────────────────────╯

     ╭───────────────────────────────────────────────────────────────────╮
     │ ✔ openqa_get_job_info (openqa MCP Server) openqa_get_job_info...  │
     │                                                                   │
     │    ...                                                            │
     ╰───────────────────────────────────────────────────────────────────╯
    ✦ Job 5265754 was a passed test named opensuse-Tumbleweed-DVD-x86_64-
      Build20250825-ltp_net_features@64bit. It ran on August 26, 2025,
      and took about 21 minutes to complete. The job tested the
      ltp_net_features test suite on the x86_64 architecture. Most of the
       tests passed, with a few being skipped.

## Test Development tricks

### Trigger new tests by modifying settings from existing test runs

To trigger new tests with custom settings the command line client `openqa-cli`
can be used. To trigger new tests relying on all settings from existing tests
runs but modifying specific settings the `openqa-clone-job` script can be used.
Within the openQA repository the script is located at
`/usr/share/openqa/script/`. This tool can be used to create a new job that
adds, removes or changes settings.

This example adds or overrides `FOO` to be `bar`, removes `BAZ` and appends
`:PR-123` to `TEST`:

```sh
openqa-clone-job --from localhost --host localhost 42 FOO=bar BAZ= TEST+=:PR-123
```

> **NOTE:**
> When cloning children via `--clone-children` as well, the children are
> also affected. Parent jobs (which are cloned as well by default) are _not_
> affected unless the `--parental-inheritance` flag is used.

If you do not want a cloned job to start up in the same job group as the job you
cloned from, e.g. to not pollute build results, the job group can be
overwritten, too, using the special variable `_GROUP`. Add the quoted group
name, e.g.:

```sh
openqa-clone-job --from localhost 42 _GROUP="openSUSE Tumbleweed"
```

The special group value `0` means that the group connection will be separated
and the job will not appear as a job in any job group, e.g.:

```sh
openqa-clone-job --from localhost 42 _GROUP=0
```

### Backend variables for faster test execution

The `os-autoinst` backend offers multiple test variables which are helpful for
test development. For example:

- Set `_EXIT_AFTER_SCHEDULE=1` if you only want to evaluate the test schedule
  before the test modules are executed

<!-- -->

- Use `_SKIP_POST_FAIL_HOOKS=1` to prevent lengthy post_fail_hook execution in
  case of expected and known test fails, for examples when you need to create
  needles anyway

### Using snapshots to speed up development of tests

For lower turn-around times during test development based on virtual machines
the QEMU backend provides a feature that allows a job to start from a snapshot
which can help in this situation.

#### How snapshots work internally

Snapshots use QEMU's block device overlay mechanism. Each snapshot creates an
incremental overlay forming a chain:

    [base.qcow2] <- [hd0-overlay1] <- [hd0-overlay2] <- [hd0-overlay3] (active)
       snapshot1      snapshot2         snapshot3

- Each overlay contains only the changes (deltas) since its backing file

- The rightmost "active layer" is where QEMU writes, consuming worker disk space

- Each overlay is uniquely numbered to prevent filename conflicts

- Reading traverses the chain backward until data is found

When reverting (e.g., `SKIPTO=snapshot1`), all forward overlays are removed,
the snapshot overlay is recreated, and execution continues from that state

#### Snapshot modes

Depending on the use case, there are two options to help:

- Create and **preserve** snapshots for **every test** module run
  (`MAKETESTSNAPSHOTS`)
  - Offers more flexibility as the test can be resumed almost at any point.
    However disk space requirements are high (expect more than 30GB for one
    job).

  - This mode is useful for fixing non-fatal issues in tests and debugging SUT
    as more than just the snapshot of the last failed module is saved.

  - Creates a chain of incremental overlays, one per test module

<!-- -->

- Create a snapshot **after every successful** test module while **always
  overwriting** the existing snapshot to preserve only the latest (`TESTDEBUG`)
  - Allows to skip just before the start of the first failed test module,
    which can be limiting, but preserves disk space in comparison to
    `MAKETESTSNAPSHOTS`.

  - This mode is useful for iterative test development

  - Reuses the snapshot name (`lastgood`) while maintaining proper overlay
    chains internally

In both modes there is no need to modify tests (i.e. adding `milestone` test
flag as the behaviour is implied). In the latter mode every test module is also
considered `fatal`. This means the job is aborted after the first failed test
module (unless subsequent modules are marked with `always_run`).

<a id="snapshots-for-each-module"></a>

#### Enable snapshots for each module

- Run the worker with `--no-cleanup` parameter. This will preserve the hard
  disks after test runs. If the worker(s) are being started via the systemd
  unit, then this can be achieved by using the `openqa-worker-no-cleanup@.service`
  unit instead of `openqa-worker@.service`.

<!-- -->

- Set `MAKETESTSNAPSHOTS=1` on a job. This will make openQA save a snapshot for
  every test module run. One way to do that is by cloning an existing job and
  adding the setting:

```sh
openqa-clone-job --from https://openqa.opensuse.org  --host localhost 24 MAKETESTSNAPSHOTS=1
```

- Create a job again, this time setting the `SKIPTO` variable to the snapshot you need. Again, `openqa-clone-job` comes handy here:

```sh
openqa-clone-job --from https://openqa.opensuse.org  --host localhost 24 SKIPTO=consoletest-yast2_i
```

- Use `qemu-img snapshot -l something.img` to find out what snapshots are in the image. Snapshots are named `"test module category"-"test module name"` (e.g. `installation-start_install`).

#### Storing only the last successful snapshot

- Run the worker with `--no-cleanup` parameter. This will preserve the hard
  disks after test runs.

- Set `TESTDEBUG=1` on a job. This will make openQA save a snapshot after each
  successful test module run. Snapshots are overwritten. The snapshot is named
  `lastgood` in all cases.

```sh
openqa-clone-job --from https://openqa.opensuse.org  --host localhost 24 TESTDEBUG=1
```

- Create a job again, this time setting the `SKIPTO` variable to the snapshot
  which failed on the previous run. Make sure the new job will also have
  `TESTDEBUG=1` set. This can be ensured by the use of the `clone_job` script on
  the clone source job or by specifying the variable explicitly:

```sh
openqa-clone-job --from https://openqa.opensuse.org  --host localhost 24 TESTDEBUG=1 SKIPTO=consoletest-yast2_i
```

### Defining a custom test schedule or custom test modules

Normally the test schedule, that is which test modules should be executed and
which order, is prescribed by the `main.pm` file within the test distribution.
Additionally it is possible to exclude certain test modules from execution
using the os-autoinst test variables `INCLUDE_MODULES` and `EXCLUDE_MODULES`. A
custom schedule can be defined using the test variable `SCHEDULE`. Also test
modules can be defined and overridden on-the-fly using a downloadable asset.
For example for the common test distribution
[os-autoinst-distri-opensuse](https://github.com/os-autoinst/os-autoinst-distri-opensuse)
one could use `SCHEDULE=tests/boot/boot_to_desktop,tests/console/my_test` for
a much faster test execution that can boot an existing system and only execute
the intended test module.

<https://github.com/os-autoinst/os-autoinst/blob/master/doc/backend_vars.md>
describes in detail the mentioned test parameters and more. Please consult
this full reference as well.

#### EXCLUDE_MODULES

If a job has the following schedule:

- boot/boot_to_desktop

- console/systemd_testsuite

- console/docker

The module console/docker can be excluded with:

    openqa-clone-job --from https://openqa.opensuse.org --host https://openqa.opensuse.org 24 EXCLUDE_MODULES=docker

The schedule would be:

- boot/boot_to_desktop

- console/systemd_testsuite

> **NOTE:**
> Excluding modules that are not scheduled does not raise an error.

#### INCLUDE_MODULES

If a job has the following schedule:

- boot/boot_to_desktop

- console/systemd_testsuite

- console/docker

The module console/docker can be excluded with:

    openqa-clone-job --from https://openqa.opensuse.org --host https://openqa.opensuse.org 24 INCLUDE_MODULES=boot_to_desktop,systemd_testsuite

The schedule would be:

- boot/boot_to_desktop

- console/systemd_testsuite

> **NOTE:**
> Including modules that are not scheduled does not raise an error, but they
> are not scheduled.

#### SCHEDULE

Additionally it is possible to define a custom schedule using the test variable
`SCHEDULE`.

    openqa-clone-job --from https://openqa.opensuse.org --host https://openqa.opensuse.org 24 SCHEDULE=tests/boot/boot_to_desktop,tests/console/consoletest_setup

> **NOTE:**
> Any existing test module within **CASEDIR** can be scheduled.

#### SCHEDULE + ASSET\_\<NR\>\_URL

Test modules can be defined and overridden on-the-fly using a downloadable asset
(combining **ASSET\_\<NR\>\_URL** and **SCHEDULE**).

For example one can schedule a job on a production instance with a custom
schedule consisting of two modules from the provided test distribution plus one
test module which is defined dynamically and downloaded as an asset from an
external trusted download domain:

    openqa-clone-job --from https://openqa.opensuse.org --host https://openqa.opensuse.org 24 SCHEDULE=tests/boot/boot_to_desktop,tests/console/consoletest_setup,foo,bar ASSET_1_URL=https://example.org/my/test/bar.pm  ASSET_2_URL=https://example.org/my/test/foo.pm

> **NOTE:**
> The asset number doesn't affect the schedule order.
> The test modules foo.pm and bar.pm will be downloaded into the root of the pool
> directory where tests and assets are used by isotovideo. For this reason, to
> schedule them, no path is needed. This also holds when the worker does not
> share the web-UI's asset directory, e.g. with
> [asset caching](Installing.md#asset-caching); see
> [where assets are available on workers](UsersGuide.md#where_assets_are_available_on_workers).

A valid test module format looks like this:

```perl
use Mojo::Base 'consoletest';
use testapi;

sub run {
    select_console 'root-console';
    assert_script_run 'foo';
}

sub post_run_hook {}
```

For example this can be used in bug investigations or trying out new test
modules which are hard to test locally. The section
[Asset handling](UsersGuide.md#asset-handling) describes how downloadable assets
can be specified. It is important to note that the specified asset is only
downloaded once. New versions must be supplied as new, unambiguous download
target file names.

### Running a custom test

Common use cases for running test code quickly, without adding it to a test
distribution, are trying out test modules, checking a fix or running a
_reproducer_ provided in a bug report, that is a script or a list of commands
which trigger the problem.

Select _Create … → Custom test_ in the navigation bar or _Run custom test_
in the actions of a job's details page. The form allows entering the URL of a
script or executable which is downloaded and executed, shell commands executed
before and after, and optionally custom test module code in Perl, Python or
Lua. The
_Preview_ button shows the settings of the job to be created and the generic
test module as a starting point for custom code.

The test distribution providing the test modules and needles, the pre-installed
image to boot and further defaults are configured per instance in the
`[custom_test]` section of `openqa.ini`. Defaults point to the example test
distribution; an instance sets the values matching its product, e.g.:

    [custom_test]
    casedir = https://example.org/my-tests.git
    needles_dir = https://example.org/my-needles.git
    hdd = my-product.qcow2
    schedule = tests/boot/boot_to_desktop

Settings that the boot modules of the test distribution expect but that have no
dedicated key are configured as upper case keys, e.g. `DESKTOP = textmode` for
an image without a graphical desktop. The feature owns `SCHEDULE`, `TEST`,
`ASSET_<n>`, job group, priority, publishing, dependency and retry settings, so
those keys and keys starting with `_` in the config file are ignored. Image
settings such as `HDD_1` are reduced to the asset name like `hdd`.

A boot test module is needed for most images so that the system is up when the
custom test starts. `console` and `qemucpu` depend on the image, e.g. a
text-mode image may only provide the root shell on `root-console` and may need
`qemucpu = host` instead of the default CPU model. Instead of relying on those
defaults, a base job can be specified. Its settings and assets are inherited,
e.g. a job which booted a pre-installed image. Publishing, dependency, job
group, priority and `RETRY` settings are not inherited unless given explicitly
and job done hooks are disabled as a failure is usually the expected outcome,
so custom test jobs do not skew the results of the base job's group. Pass e.g.
`_GROUP_ID=42` to place a job in a group.

The generic test module is controlled by the following settings:

- `CUSTOM_TEST_URL`: URL of a script or executable which is downloaded with
  `curl` and executed; its output is uploaded as `custom_test.log`
- `CUSTOM_TEST_PRE_COMMANDS`: shell commands, one per line, executed before the
  test, e.g. to install packages
- `CUSTOM_TEST_POST_COMMANDS`: shell commands, one per line, executed after the
  test also when it failed, e.g. to collect logs; a tested script that times out
  aborts the test module before the commands run
- `CUSTOM_TEST_CONSOLE`: console to use, defaults to `user-console`; it needs to
  provide a Bash shell
- `CUSTOM_TEST_TIMEOUT`: timeout in seconds for each command, defaults to `300`

If any configured command or the tested script fails or times out, the job
fails and the log shows which step failed, e.g. `custom_test.log` for the
output of the script. So for a reproducer from a bug report a failed job
usually means the problem reproduces and a passed job means the fix works;
a failure to download the script is reported as such and is not a reproduced
problem. The generic test module is written in Python, so workers need Python
test module support in os-autoinst (`Inline::Python`). Alternatively a test
distribution can provide its own generic test module via the `module` setting
of the `[custom_test]` config section, e.g. `module = tests/console/custom_test`.

The same is possible via the API where additional parameters in upper case
override settings, e.g. to set a job group:

    openqa-cli api --host https://openqa.opensuse.org -X POST custom_tests \
      CUSTOM_TEST_URL=https://example.org/bsc1234/reproducer.sh \
      CUSTOM_TEST_POST_COMMANDS='journalctl -b --no-pager' _GROUP_ID=42

Use `schedule=…` to specify boot test modules, `code=…` together with
`language=perl`, `language=python` or `language=lua` for custom test module code
and `dry_run=1` to only show the resulting settings. Use `job=<id>` to base the
job on an existing job instead of the configured defaults. A generated test
module is stored as `ASSET_<NR>` of the job using the mechanism described in
the previous section, so `openqa-clone-job` can clone such jobs as well. It is
served by the instance's asset download route, so do not put credentials or
other secrets into custom test module code unless assets require
authentication. Loading the generated module requires the os-autoinst fix from
<https://github.com/os-autoinst/os-autoinst/pull/3149> (absolute path for test
modules provided as assets), so workers need a version containing it.

<a id="triggering_tests_based_on_an_any_remote_git_refspec_or_open_github_pull_request"></a>

### Triggering tests based on an any remote Git refspec or open GitHub pull request

openQA also supports to trigger tests using test code from a pull request or
any branch or Git refspec. That means that code changes that are not yet
available on a production instance of openQA can be tested safely to ensure the
code changes work as expected before merging the code into a production
repository and branch. This works by setting the `CASEDIR` parameter of
os-autoinst to a valid Git repository path including an optional branch/refspec
specifier. `NEEDLES_DIR` can be set in the same way to use custom needles. See
[the os-autoinst documentation](https://github.com/os-autoinst/os-autoinst/blob/master/doc/backend_vars.md)
for details.

> **NOTE:**
> The openQA worker initializes `CASEDIR` and `NEEDLES_DIR` to point to
> repositories provided by the openQA instance (usually under
> `/var/lib/openqa/share/tests`).
>
> When the variables `CASEDIR` and `NEEDLES_DIR` are set, the behavior is as
> follows:
>
> - If `CASEDIR` or `NEEDLES_DIR` is customized the customized location is used
>   instead of the default repository.
> - If only one of `CASEDIR` or `NEEDLES_DIR` is customized the other variable
>   will still be initialized to point to the default repository.
> - A relative `NEEDLES_DIR` is treated to be relative to the default `CASEDIR`
>   (even if `CASEDIR` is customized). To have it treated to be relative to the
>   custom `CASEDIR`, prefix the relative path with `%CASEDIR%/`. So specifying
>   e.g. `CASEDIR=https://github.com/…` and `NEEDLES_DIR=%%CASEDIR%%/the-needles`
>   will lead to `%CASEDIR%` being substituted with the path of the Git checkout
>   created for the custom `CASEDIR`. That results in needles found in
>   <https://github.com/…/tree/…/the-needles> to be used. Note that double
>   `%`-signs are to avoid variable substitution. When using `curl`, you need to
>   escape the `%`-sign as `%25` **in addition**.
>   A helper script `openqa-clone-custom-git-refspec` is available for
>   convenience that supports some combinations.

To clone one job within a remote instance based on an open github pull request
the following syntax can be used:

    openqa-clone-custom-git-refspec $GITHUB_PR_URL $OPENQA_TEST_URL

For example:

    openqa-clone-custom-git-refspec https://github.com/os-autoinst/os-autoinst-distri-opensuse/pull/6649 https://openqa.opensuse.org/tests/839191

As noted above, customizing `CASEDIR` does **not** mean needles will be loaded
from there, even if the repository specified as `CASEDIR` contains needles. To
load needles from that repository, it needs to be specified as `NEEDLES_DIR` as
described in the note above.

Keep in mind that if `PRODUCTDIR` is overwritten as well, it might not relate to
the state of the specified git refspec that is passed via the command line
parameter to `openqa-clone-custom-git-refspec` or via the `PRODUCTDIR` variable
to `openqa-clone-job`. Both can still be used when overwriting `PRODUCTDIR`, but
special care must be taken if the schedule is modified (then it is safer to
manually specify the schedule via the `SCHEDULE` variable).

## Running openQA jobs as CI checks

It is possible to run openQA jobs as CI checks of a repository, e.g. a test
distribution or an arbitrary repository containing software with openQA tests
as part of the test suite.

### Create and monitor openQA jobs from within the CI runner

The easiest approach is to create and monitor openQA jobs from within the CI
runner. To make this easier, `openqa-cli` provides the `schedule` sub-command with the `--monitor` flag. This way you still need an openQA instance to run
tests (as they are not executed within the CI runner itself) but you can also
still conveniently view the test results on the openQA web UI.

When triggering and monitoring run as separate CI jobs, pass `async=1` to
`schedule` to get the `scheduled_product_id` back without waiting, then monitor
the jobs that product creates with
`openqa-cli monitor --scheduled-product-id <ID>` in the following job.

An example using GitHub actions and the official container image we provide for
`openqa-cli` can be found in the example distributions'
[workflow](https://github.com/os-autoinst/os-autoinst-distri-example/blob/master/.github/workflows/openqa.yml).

> **NOTE:**
> This example makes use of the `SCENARIO_DEFINITIONS_YAML` variable which
> allows specifying
> [scenario definitions](https://github.com/os-autoinst/os-autoinst-distri-example/blob/master/scenario-definitions.yaml)
> in a way that is independent from openQA's normal scheduling tables. This
> feature is explained in further detail in the corresponding
> [users guide section](UsersGuide.md#defining-test-scenarios-in-yaml).

It is also possible to create a GitHub workflow that will clone and monitor an
openQA job which is mentioned in the PR description or comment. The scripts
repository contains a pre-defined GitHub action for this. Check out the
documentation of the
[openqa-clone-and-monitor-job-from-pr](https://github.com/os-autoinst/os-autoinst-scripts/blob/master/openqa-clone-and-monitor-job-from-pr)
script for further information and an example configuration.

> **NOTE:**
> These examples show how API credentials are supplied. It is important to
> note that using `on:pull_request` would only work for PRs created on the main
> repository but not for PRs created from forks. Therefore
> `on:pull_request_target` is used instead. To still run the tests on the PR
> version the variables under `github.event.pull_request.head.*` are utilized
> (instead of e.g. just `$GITHUB_REF`).

> **NOTE:**
> Due to the use of `on:pull_request_target` the scenario definitions are
> read from the main repository in this example. This is the conservative
> approach. To allow scheduling jobs based on the PR version of the scenario
> definitions file one could use e.g.
> `SCENARIO_DEFINITIONS_YAML_FILE=https://raw.githubusercontent.com/$GH_REPO/$GH_REF/.github/workflows/openqa.yml`
> instead of `- uses: actions/checkout@v3` and
> `--param-file SCENARIO_DEFINITIONS_YAML=scenario-definitions.yaml`.

### Use webhooks and status reporting APIs of GitHub

This approach is so far specific to GitHub and is a bit more effort to setup
than the approach mentioned in the previous section. For this to work, GitHub
needs to be able to inform openQA that a PR has been created or updated and
openQA needs to be able to inform GitHub about the result of the jobs it ran. So
authentication needs to be configured on both sides. On the upside, there is no
additional CI runner required and the authentication also works when a PR is
created from a fork repository branch which extra configuration.

The test scenarios for your repository need to be defined in the file
`scenario-definitions.yaml` at the root of your repository. Check out the
[scenario definitions](https://github.com/os-autoinst/os-autoinst-distri-example/blob/master/scenario-definitions.yaml)
from the example distribution for an example. You may append a parameter like
`SCENARIO_DEFINITIONS_YAML=path/of/yaml` to the query parameters of the webhook
to change the lookup path of this file.

### Run isotovideo directly in the CI runner

It is also possible to avoid using openQA at all and run the backend
`isotovideo` directly within the CI runner. This simplifies the setup as no
openQA instance is needed but of course test results cannot be examined using
a web interface as usual. Check out the
[README of the example test distribution](https://github.com/os-autoinst/os-autoinst-distri-example/blob/main/README.md#local-testing-and-ci-environment)
for more information.

#### Setup a GitHub access token for openQA

This setup is required for openQA to be able to report the status back to
GitHub.

1.  Open <https://github.com/settings/tokens/new> and create a new token. It
    needs at least the scope "repo".

2.  Add the previously created token to the
    [web UI configuration file](GettingStarted.md#webui-configuration):

[secrets]
github_token = \$token

3.  Restart the web UI services.

> **IMPORTANT:**
> The user the token has been created with needs at least "Write"
> permissions to access the repository the CI checks should appear on (for
> instance by being member of a team with that permissions). Otherwise, GitHub
> might respond with a 404 response (weirdly not necessarily 403) when submitting
> the CI check status.

#### Setup webhook on GitHub

This setup is required for GitHub to be able to inform openQA that a PR has been
created or updated.

1.  Open <https://github.com/$orga/$project/settings/hooks/new>. You need to
    substitute the placeholders `$orga` and `$project` with the corresponding
    value of the repository you want to add CI checks to.
2.  Add <https://$user:$apikey:$apisecret@$openqa_host/api/v1/webhooks/product?DISTRI=example&VERSION=0&FLAVOR=DVD&ARCH=x86_64&TEST=simple_boot>
    as "Payload URL". You need to substitute the placeholders with valid API
    credentials and hostname for your openQA instance. If you don't have
    an API key/secret then you can create one on <https://$openqa_host/api_keys>.
    Make sure the casing of the user name is correct. The scheduling
    parameters need to be adjusted to produce the wanted set of jobs from
    your scenario definitions YAML file.
3.  Select "application/json" as "Content type".
4.  Add `$user:$apikey:$apisecret` as secret replacing placeholders again.
    You need to use the same credentials as in step 2.
5.  Keep SSL enabled. (Be sure your openQA instance is reachable via HTTPS.)
6.  Select "Let me select individual events." and then "Pull requests".
7.  Ensure "Active" is checked and confirm.
8.  GitHub should now have been delivering a "ping" event. Check out whether
    it could be delivered. If you have gotten a 200 response then everything
    is setup correctly. Otherwise, check out the response of the delivery to
    investigate what is wrong.

## Integrating test results from external systems

The openQA web UI is suitable as a test management and reporting platform.
Next to the automated openQA tests one can integrate test results from
external systems or manual test results by selecting a worker class without a
worker assigned to it. The following call to `openqa-cli` creates a test job
with the name "my_manual_test" on a local openQA instance:

    id=$(openqa-cli api -X post jobs test=my_manual_test worker_class=::manual | jq -r .id)

As necessary the test can be set to an according status. To link to external
test results a comment can be added using the `$id` we have from the above
call:

    openqa-cli api -X post jobs/$id/comments text="Details on http://external.tests/$id"

After test completion an according result can be set, for example:

    openqa-cli api -X post jobs/$id/set_done result=passed

Additional information can be provided on such jobs, e.g. clickable URLs
pointing to other resources in the settings or uploaded test reports and logs.
