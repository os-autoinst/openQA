# Contributing

## Introduction

openQA is an automated test tool that makes it possible to test the whole
installation process of an operating system. It's free software released
under the [GPLv2 license](http://www.gnu.org/licenses/gpl-2.0.html). The
source code and documentation are hosted in the
[os-autoinst organization on GitHub](https://github.com/os-autoinst).

This document provides the information needed to start contributing to the
openQA development improving the tool, fixing bugs and implementing new
features. For information about writing or improving openQA tests, refer to the
Tests Developer Guide. In both documents it's assumed that the reader is already
familiar with openQA and has already read the Starter Guide. All those documents
are available at the
[official repository](https://github.com/os-autoinst/openQA).

## Development guidelines

As mentioned, the central point of development is the
[os-autoinst organization on GitHub](https://github.com/os-autoinst) where several
repositories can be found.

### Repository URLs

- os-autoinst: <https://github.com/os-autoinst/os-autoinst>
  - the "backend" (thing that executes tests and starts/controls the SUT e.g. using QEMU)
- openQA: <https://github.com/os-autoinst/openQA>
  - mainly the web UI and accompanying daemons like the scheduler
  - the worker (thing that starts the backend and uploads results to the web UI)
  - documentation
  - miscellaneous support scripts
- test distribution: e.g. <https://github.com/os-autoinst/os-autoinst-distri-opensuse> for openSUSE
  - the actual tests, in case of `os-autoinst-distri-opensuse` conducted on <http://openqa.opensuse.org>
- needles: e.g. <https://github.com/os-autoinst/os-autoinst-needles-opensuse> for openSUSE
  - reference images if not already included in the test distribution
- empty example test distribution: <https://github.com/os-autoinst/os-autoinst-distri-example>
  - meant to be used to start writing tests (and creating the corresponding needles) from scratch for a new operating system

As in most projects hosted on GitHub, pull request are always welcome and
are the right way to contribute improvements and fixes.

### Rules for commits

- Every commit is checked in [CI](https://circleci.com/dashboard) as soon as
  you create a pull request, but you **should** run the tidy scripts locally, i.e.
  before every commit call:
  ```sh
  make tidy
  ```
  This ensures your Perl, JavaScript and Python code changes are consistent with
  the style rules (see [JavaScript and CSS](Contributing.md#javascript-and-css)
  for installing Node.js tooling like `prettier`).
- All tests are passed. This is ensured by a CI system. You can also run local
  tests in your development environment to verify everything works as
  expected, see [Conducting tests](Contributing.md#conducting-tests))
- For git commit messages use the rules stated on
  [How to Write a Git Commit Message](http://chris.beams.io/posts/git-commit/)
  as a reference. One especially useful make target for developers is `make`
  `setup-hooks` which installs git pre-commit hooks to check commit styles.
- Every pull request is reviewed in a peer review to give feedback on possible
  implications and how we can help each other to improve

If this is too much hassle for you feel free to provide incomplete pull
requests for consideration or create an issue with a code change proposal.

### Code style suggestions

- In Perl files:
  - Sort the use statements in this order from top to bottom:
    - `strict`, `warnings` or other modules that provide static checks
    - All external modules and from "lib" folder
    - `use FindBin; use lib "$FindBin/lib";` or similar to resolve internal modules
    - Internal test modules which provide early checks before other modules
    - Other internal test modules
  - When using [signatures](https://perldoc.perl.org/perlsub#Signatures) try to follow these rules:
    - Activate the feature with modules we already use if possible, e.g. `use Mojo Base 'Something', -signatures;`
    - Use positional parameters whenever possible, e.g. `sub foo ($first, $second) {`
    - Use default values when appropriate, e.g. `sub foo ($first, $second = 'some value') {`
    - Use slurpy parameters when appropriate (hash and array), e.g. `sub foo ($first, @more) {`
    - Use nameless parameters when appropriate (very uncommon), e.g. `sub foo ($first, $, $third) {`
    - Do **not** get too creative with computational default values, e.g. `sub foo ($first, $second = rand($first)) {`
    - Do **not** combine sub attributes with signatures (requires Perl 5.28+), e.g. `sub foo :lvalue ($first) {`

## Getting involved into development

Developers willing to get really involved into the development of openQA or
people interested in following the always-changing roadmap should take a look
at the [openQAv3 project](https://progress.opensuse.org/projects/openqav3) in
openSUSE's project management tool. This Redmine instance is used to coordinate
the main development effort organizing the existing issues (bugs and desired
features) into 'target versions'.

[Future improvements](https://progress.opensuse.org/versions/490) groups
features that are in the developers' and users' wish list but that have little
chances to be addressed in the short term, normally because they are out of
the current scope of the development. Developers looking for a place to start
contributing are encouraged to simply go to that list and assign any open
issue to themselves.

openQA and os-autoinst repositories also include test suites aimed at preventing
bugs and regressions in the software. [codecov](https://codecov.io/) is
configured in the repositories to encourage contributors to raise the tests
coverage with every commit and pull request. New features and bug fixes are
expected to be backed with the corresponding tests.

For an architecture overview the AI generated openQA deepwiki can provide a good overview
about the complete project but without a guarantee for correctness:
<https://deepwiki.com/os-autoinst/openQA>

The surrounding tools, public instances, learning resources, and community
channels are listed in the [Ecosystem guide](Ecosystem.md#ecosystem), which is
also the place to add your own instance, tool, blog, or video.

## Technologies

Most in openQA, from `os-autoinst` to the web frontend and from the tests to
the support scripts is written in Perl in combination with other languages. So
having some basic knowledge in those is desirable in order to understand and
develop openQA. Of course, in addition to bare Perl, several libraries and
additional tools are required. The easiest way to install all needed
dependencies is using the available os-autoinst and openQA packages, as
described in the Installation Guide.

In the case of [os-autoinst](https://github.com/os-autoinst/os-autoinst), some
[CPAN](http://www.cpan.org/) modules are required. Additionally, several external
tools are needed including [QEMU](http://wiki.qemu.org/Main_Page),
[Tesseract](https://code.google.com/p/tesseract-ocr/) and
[OptiPNG](http://optipng.sourceforge.net/). Last but not least, the
[OpenCV](http://opencv.org/) library is the core of the openQA image matching
mechanism, so it must be available on the system.

The openQA package is built on top of Mojolicious, an excellent Perl framework
for web development that will be extremely familiar to developers coming from
other modern web frameworks like Sinatra and that have nice and comprehensive
documentation available at its [home page](https://mojolicious.org/).

In addition to Mojolicious and its dependencies, several other CPAN modules are
required by the openQA package. See
[Dependencies](Contributing.md#dependencies) below.

openQA relies on PostgreSQL to store the information. It used to support SQLite,
but that is no longer possible.

As stated in the previous section, every feature implemented in both packages
should be backed by proper tests.
[Test::Most](http://perldoc.perl.org/Test/Most.html) is used to implement those
tests. As usual, tests are located under the `t/` directory.

## Folder structure

Meaning and purpose of the most important folders within openQA are:

- `public`: Static assets published to users over the web UI or API
- `t`: Self-tests of openQA
- `assets`: 3rd party JavaScript and CSS files
- `docs`: Documentation, including this document
- `etc`: Configuration files including template branding specializations
- `lib`: Main perl module library folder
- `script`: Main applications and startup files
- `.circleci`: CircleCI definitions
- `dbicdh`: Database schema startup and migration files
- `container`: Container definitions
- `profiles`: Apparmor profiles
- `systemd`: systemd service definitions
- `templates`: HTML templates delivered by web UI
- `tools`: Development tools

## Dependencies

Here we differentiate between these types of dependencies:

- Runtime: run openQA
- Test: run the test suite of openQA itself
- For developers: style checks, code coverage etc.

You can get those dependencies in several ways:

- Packaged in openSUSE and other distributions
- Manually install from source
- Perl modules via CPAN client
- Use a prebuilt container

We manage our dependencies via a central `dependencies.yaml` file per repository. We generate the `.spec` files for `rpm` as well as a `cpanfile`
for quicker installation of all Perl modules.

### Runtime Dependencies

For openSUSE you need the packages `openQA` and `os-autoinst`.
That should be everything necessary to run an openQA instance. For more
details check [Installation](Installing.md#installation).

If you have to manually install packages, look into the `dependencies.yaml`
file or the spec file, e.g. `dist/rpm/openQA.spec` (or `dist/rpm/*.spec` in general). You can leave out sections starting with `test_requires` for example.

A CPAN client will by default also leave out modules for testing and
development.

As alternative you can try out the
[Single-Instance Container](Installing.md#single-instance-container) as
a minimal runtime environment.

### Development Dependencies

For openSUSE:

```sh
zypper install openQA-devel
```

For distributions without those packages, look into `dependencies.yaml` or
`dist/rpm/openQA.spec` like above. The `devel_*requires` sections/definitions
list dependencies for tests and development.

If you just want to run the test suite to see if it passes on your platform,
you would not need the developer's dependencies, like `Perl::Tidy` and
`Devel::Cover`. They are recommended as soon as you plan a contribution. For the UI tests you need `perl-Selenium-Remote-Driver` as well as
`chromedriver` and either `chrome` or `chromium`.

See [Run tests in a container](Contributing.md#run-tests-within-a-container)
for a container with all dependencies.

## Development setup

The following explains in detail what is necessary to develop openQA code.

For a setup with containers you can check out the
[Quick container development setup](#quick-container-development-setup)
below with a complete list of instructions.

Otherwise follow the detailed steps below. This setup is applicable to a
container environment as well as without.

For developing openQA and os-autoinst itself it makes sense to check out the
[Git repositories](Contributing.md#repository-urls) and either execute
existing tests or start the daemons manually.

Install the necessary
[Development Dependencies](Contributing.md#development-dependencies)
first.

### Conducting tests

To execute all existing checks and tests simply call:

```sh
make test
```

for style checks, unit and integration tests.

To execute single tests call `make` with the selected tests in the `TESTS`
variable specified as a white-space separated list, for example:

```sh
make test TESTS=t/config.t
```

or

```sh
make test TESTS="t/foo.t t/bar.t"
```

To run only unit tests without other tests (perltidy or database tests):

```sh
make test-unit-and-integration TESTS=t/foo.t
```

Or use `prove` after pointing to a local test database in the environment variable `TEST_PG`. Also, If you set a custom base directory, be sure to unset
it when running tests. Example:

```sh
TEST_PG='DBI:Pg:dbname=openqa_test;host=/dev/shm/tpg' OPENQA_BASEDIR= LC_ALL=C.utf8 LANGUAGE= prove -v t/14-grutasks.t
```

In the case of wanting to tweak the tests as above, to speed up the test
initialization, start PostgreSQL using `t/test_postgresql` instead of using
the system service. E.g.

```sh
t/test_postgresql
```

To check the coverage by individual test files easily call e.g.

```sh
make coverage TESTS=t/24-worker-engine.t
```

and take a look into the generated coverage HTML report in
`cover_db/coverage.html`.

We use annotations in some places to mark "uncoverable" code such as this:

    # uncoverable subroutine

See the docs for details <https://metacpan.org/pod/Devel>
Cover

We use `tools/prove_wrapper` to run the tests. This wrapper is a simple script that will run `prove` and fail the test if there is unhandled output. This is
useful to avoid having unhandled output in tests. To run tests directly with
`prove`, set the `PROVE` variable when invoking `make`, e.g.:

```sh
PROVE=prove make test TESTS=t/foo.t
```

There are some ways to save some time when executing local tests:

- One option is selecting individual tests to run as explained above

- Set the make variable `KEEP_DB=1` to keep the test database process spawned for tests for faster re-runs or run tests with `prove` manually after the
  test database has been created.

- Run `tools/tidyall --git` to tidy up modified code before committing in git \* Set the environment variable `DIE_ON_FAIL=1` from `Test Most` for faster
  aborts from failed tests.

  For easier debugging of t/full-stack.t one can set the environment variable
  `OPENQA_FULLSTACK_TEMP_DIR` to a clean directory (relative or absolute path)
  to be used for saving temporary data from the test, for example the log files
  from individual test job runs within the full stack test.

### Customize base directory

It is possible to customize the openQA base directory (which is for instance
used to store test results) by setting the environment variable
`OPENQA_BASEDIR`. The default value is `/var/lib`. For a development setup, set
`OPENQA_BASEDIR` to a directory the user you are going to start openQA with has
write access to. Additionally, take into account that the test results and
assets can need a big amount of disk space.

> **WARNING:**
> Be sure to **clear** that variable when running unit tests locally.

### openqa-run

For convenience you can use the `openqa-run` wrapper to call openQA services with
`OPENQA_BASEDIR` set to your local development environment. It uses an exported
`OPENQA_BASEDIR` if set and `t/data` from your working copy otherwise, so started
services write their state there. Pass `--basedir` to keep that state outside the
checkout. Be aware that this may cause unwanted changes in the `t/data` directory.

For example to start the openQA GRU service call:

```sh
tools/openqa-run openqa-gru
```

You can also run against the local test database by passing `--test-db`, which starts
`t/test_postgresql` if needed:

```sh
tools/openqa-run --test-db openqa-webui-daemon
```

See `tools/openqa-run --help` for more options. Pass `--` before the service and its
arguments when they collide with the wrapper's own options, e.g.
`tools/openqa-run -- openqa-gru --help`.

### Customize configuration directory

When running openQA from a Git checkout it will find configuration files from
that checkout under `etc/openqa` and not use any system provided config files
under e.g. `/etc/openqa`.

It can be necessary during development to change the configuration.
For example you have to edit `etc/openqa/database.ini` to use another database.
It can also be useful to set the authentication method to `Fake` and increase
the log level `etc/openqa/openqa.ini`.

To avoid these changes getting in your Git workflow, copy them to a new
directory and set the environment variable `OPENQA_CONFIG`:

```sh
cp -ar etc/openqa etc/mine
export OPENQA_CONFIG=$PWD/etc/mine
```

> **NOTE:**
> `OPENQA_CONFIG` needs to point to the **directory** containing `openqa.ini`,
> `database.ini`, `client.conf` and `workers.ini` (and **not** a specific file).

### Setting up the PostgreSQL database

Setting up a PostgreSQL database for openQA takes the following steps:

1.  Install PostgreSQL - under openSUSE the following package are required:
    `postgresql-server postgresql-init`
2.  Start the server: `systemctl start postgresql`
3.  The next two steps need to be done as the user **postgres**:
    `sudo su - postgres`
4.  Create user: `createuser your_username` where `your_username` must be
    the same as the UNIX user you start your local openQA instance with. For a
    development instance that is normally your regular user.
5.  Create database: `createdb -O your_username openqa-local` where
    `openqa-local` is the name you want to use for the database
6.  Configure openQA to use PostgreSQL as described in the section
    [Database](Installing.md#database) of the installation guide.
    User name and password are not required. Of course you need to change the
    `database.ini` file under your custom config directory (as you have probably
    done that in the previous section).
7.  openQA will default-initialize the new database on the next startup.

The script `openqa-setup-db` can be used to conduct step 4 and 5. You must still
specify the user and database name and run it as user `postgres`:

```sh
sudo sudo -u postgres openqa-setup-db your_username openqa-local
```

> **NOTE:**
> To remove the database again, you can use e.g. `dropdb openqa-local` as
> your regular user.

#### Importing production data

Assuming you have already followed steps 1. to 4. above:

1.  Create a separate database: `createdb -O your_username openqa-o3` where
    `openqa-o3` is the name you want to use for the database
2.  The next steps must be run as the user you start your local openQA
    instance with, i.e. the `your_username` user.
3.  Import dump: `pg_restore -c -d openqa-o3 path/to/dump`
    Note that errors of the form `ERROR: role "geekotest" does not exist` are
    due to the users in the production setup and can safely be ignored.
    Everything will be owned by `your_username`.
4.  Configure openQA to use that database as in step 7. above.

#### Validating cleanup changes against a database dump

Cleanup code decides what data is deleted, so changes to it must be validated
against real data before they are rolled out. The validation runs against a
restored dump, never against the instance the dump was taken from:

1.  Create an empty database for the dump: `createdb -O your_username openqa-dump`.
    Restoring into `openqa-local` collides with the development rows created
    above, so the comparison would run against a mix of development and
    production data.
2.  Restore the schema and the tables the cleanup queries read: `jobs` plus the
    job group and comment tables holding the retention settings and the
    important-build tags. Skipping the multi-gigabyte tables such as
    `screenshots` and `screenshot_links` shortens the restore from hours to
    minutes:

    ```sh
    tables='users|job_group_parents|job_groups|jobs|comments|dbix_class_deploymenthandler_versions'
    pg_restore -d openqa-dump --schema-only path/to/dump
    pg_restore -l path/to/dump | grep -E "TABLE DATA public ($tables) |SEQUENCE SET public ($tables)_id_seq " > whitelist.lst
    pg_restore -d openqa-dump --data-only -L whitelist.lst path/to/dump
    ```

    Without `screenshot_links` records no job reaches the exclusive-screenshot
    deletion in `delete_results`, so this restore validates the candidate filters
    and the results and logs accounting only and `screenshots_bytes` stays 0. A
    change touching screenshot accounting needs a restore that includes
    `screenshots` and `screenshot_links`.

3.  Run the candidate queries of the old and the new revision against that
    database and compare the job IDs they return per job group. Use
    `OPENQA_DATABASE=test`, `TEST_PG` pointing at the restored database and an
    empty `OPENQA_BASEDIR`. Run both revisions back-to-back: jobs crossing their
    retention period between the two runs show up as spurious differences.
4.  Verify that no job with `result_size > 0` is dropped by a candidate filter
    and that jobs with `result_size IS NULL` are still considered.
5.  Compare the statements a cleanup run issues per job group. Wrap the run in a
    transaction and roll it back so the restored data stays untouched:

    ```perl
    $schema->txn_begin;
    my $stats = $job_group->limit_results_and_logs(undef, 1);    # 1 = dry run
    $schema->txn_rollback;
    ```

    A dry run must not issue any `INSERT`, `UPDATE` or `DELETE` statements (count
    them via `pg_stat_statements`) and must report the same candidate counts and
    byte totals as a regular run.

### Manual daemon setup

This section should give you a general idea how to start daemons manually for
development after you setup a PostgreSQL database as mentioned in the previous
section.

You have to install/update web-related dependencies first, using
`make node_modules`. To start the web server for development, use
`scripts/openqa daemon`. The other daemons (mentioned in the
[architecture diagram](images/architecture.svg)) are started in the same way,
e.g. `script/openqa-scheduler daemon`.

You can also have a look at the systemd unit files. Although it likely makes
not much sense to use them directly you can have a look at them to see how the
different daemons are started. They are found in the `systemd` directory of the
openQA repository. You can substitute `/usr/share/openqa/` with the path
of your openQA Git checkout.

Of course you can ignore the user specified in these unit files and instead
start everything as your regular user as mentioned above. However, you need to
ensure that your user has the permission to the "openQA base directory". That
is not the case by default so it makes sense to
[customize it](Contributing.md#customize-base-directory).

You do **not** need to setup an additional web server because the daemons
already provide one. The port under which a service is available is logged on
startup (the main web UI port is 9625 by default). Local workers need to be
configured to connect to the main web UI port (add
`HOST = http://localhost:9526` to `workers.ini`).

Note that you can also start services using a temporary database using the unit
test database setup and data directory:

```sh
t/test_postgresql
TEST_PG='DBI:Pg:dbname=openqa_test;host=/dev/shm/tpg' OPENQA_DATABASE=test OPENQA_BASEDIR=t/data script/openqa daemon
```

This creates an empty temporary database and starts the web application using
that specific database (ignoring the configuration from `database.ini`). Be aware that this may cause unwanted changes in the `t/data` directory.

Also find more details in
[Run tests without Container](Contributing.md#run-tests-without-container).

#### Local web UI with mock data

To start a local web UI pre-loaded with mock fixtures and mock assets
without needing to manually set up and populate a database, run:

```sh
make run-webui-mock-env
```

This starts the web UI daemon listening at <http://localhost:9526>.

You can customize the fixtures loaded by setting `FIXTURES_GLOB` (e.g.
`FIXTURES_GLOB='01-jobs.pl 03-users.pl' make run-webui-mock-env`) or preserve
an existing schema between runs with `RESET_SCHEMA=0`.

#### Further tips

- It is also useful to start openQA with morbo which allows applying changes
  without restarting the server:
  `morbo -m development -w assets -w lib -w templates -l http://localhost:9526 script/openqa daemon`
- In case you have problems with broken rendering of the web page it can help
  to delete the asset cache and let the webserver regenerate it on first
  startup. For this delete the subdirectories `.sass-cache/`, `assets/cache/`
  and `assets/assetpack.db`. Make sure to look for error messages on startup
  of the webserver and to force the refresh of the web page in your browser.
- If you get errors like "ERROR: Failed to build gem native extension." make
  sure you have all listed dependencies including the "sass" application
  installed.
- For a concrete example some developers use under openSUSE Tumbleweed have a
  look at the
  [openQA-helper repository](https://github.com/Martchus/openQA-helper).

<a id="quick-container-development-setup"></a>

### Quick container development setup

#### Requirements

In these examples we use the following tools which are all in openSUSE Leap:

- [`podman`](https://podman.io/) - [`distrobox`](https://en.opensuse.org/Distrobox) You can use similar tools like `docker`, `toolbox` etc. to achieve the same.

#### Intro

These instructions are ready to use without any changes. You only might want to
change the `OPENQA_BASEDIR` location.

You will run two containers:

- A separate postgres container (so you don't have to deal with the database
  when updating your dev container)

- The openQA environment in an openSUSE Leap or Tumbleweed container, which
  both can use the same postgres container.
  In this example we will be setting up and using the Leap container.

`distrobox`, for example, can be used to take care of network, home directory,
permissions, and graphical environment.

Some common settings we are using here:

- `OPENQA_BASEDIR=$HOME/openqadev.leap`

- Database name: `openqa-local`

- Database user: `geekotest`

- Database container name: `postgres-openqa`

#### Environment Variables

Create a file that you can `source` whenever you want to work in this
environment:

File: `~/localopenqa.leap.sh`:

```sh
#!/bin/bash

# The directory where openQA operates in and creates everything in:
# * git repos
# * openQA assets, pool directory, testresults
# * configuration

export OPENQA_BASEDIR=$HOME/openqadev.leap

# The rest of the variables can likely stay like this

# If you want to import database dumps from elsewhere
#export SQL_DUMP_DIR=$HOME/sqldumps

export OPENQA_CONFIG=$OPENQA_BASEDIR/config
export OPENQA_REPOS="$OPENQA_BASEDIR/git"
PATH=$OPENQA_REPOS/openQA/script:$PATH

# ----------- CPAN ------------
# Whenever necessary, you can install additional modules from CPAN like:
# cpanm -l $OPENQA_BASEDIR/perl5 Some::Module@1.23
export PERL5LIB=$OPENQA_BASEDIR/perl5/lib/perl5
PATH=$OPENQA_BASEDIR/perl5/bin:$PATH

export OPENQA_KEY=1234567890ABCDEF
export OPENQA_SECRET=1234567890ABCDEF
```

#### Postgres Container

To be able to reuse the database later when stopping the container, we create a
named volume.
We are using a Debian postgres container here, but it doesn't matter what
you use.

```sh
### host ###
podman volume create mypostgres
podman run -it --rm --name postgres-openqa \
    -v mypostgres:/var/lib/postgresql \
    -p 5432:5432 \
    -e POSTGRES_PASSWORD="x" \
    -d \
    docker.io/library/postgres

# Optionally add this to mount a directory for sql dumps to import
#    -v "$SQL_DUMP_DIR:/sqldumps" \
```

For the next step you need to execute commands in the container:

```sh
# Create the role and database
podman exec -it postgres-openqa su - postgres

### postgres container ###
createuser --no-createdb --pwprompt geekotest
# enter password ('x' in this example)
createdb -O geekotest openqa-local
```

#### Distrobox

You can use a Leap container and install the requirements, but you can also
build your own container with the requirements already installed.

```sh
### host ###
distrobox create -i registry.opensuse.org/opensuse/leap:16.1 -n box-openqadev-leap
distrobox enter box-openqadev-leap
# Tumbleweed:
#distrobox create -i registry.opensuse.org/opensuse/tumbleweed:latest -n box-openqadev-tw

### distrobox container ###

# Leap 16.1
zypper addrepo -G -p 95 https://download.opensuse.org/repositories/devel:/openQA/16.1 devel-openqa \
    && zypper addrepo -G -p 95 https://download.opensuse.org/repositories/devel:/openQA:/Leap:/16.1/16.1/ devel-openqa-leap

# Tumbleweed
#zypper addrepo -G -p 95 https://download.opensuse.org/repositories/devel:/openQA/openSUSE_Tumbleweed devel-openqa

zypper -n ref && zypper -n install \
        os-autoinst-devel openQA-devel \
        os-autoinst-scripts-deps \
        os-autoinst-scripts-deps-devel \
        crudini
# plus your favourite dev tools, e.g. tmux
```

Note: [`crudini`](https://github.com/pixelb/crudini) is a tool for manipulating
values in ini files.

#### Git

```sh
### distrobox container ###
# Remember to source this file
source ~/localopenqa.leap.sh
mkdir $OPENQA_BASEDIR
mkdir $OPENQA_REPOS
mkdir $OPENQA_BASEDIR/openqa $OPENQA_CONFIG $OPENQA_BASEDIR/perl5 $OPENQA_BASEDIR/openqa/db

git clone git@github.com:os-autoinst/openQA $OPENQA_REPOS/openQA
git clone git@github.com:os-autoinst/os-autoinst $OPENQA_REPOS/os-autoinst
git clone git@github.com:os-autoinst/os-autoinst-scripts $OPENQA_REPOS/scripts
```

#### Config Files

```sh
### distrobox container ###
cat >> $OPENQA_CONFIG/client.conf << EOM
[localhost]
key = 1234567890ABCDEF
secret = 1234567890ABCDEF
EOM

cat  >> $OPENQA_CONFIG/database.ini << EOM
[production]
dsn = dbi:Pg:dbname=openqa-local;host=127.0.0.1;port=5432
user = geekotest
password = x
EOM

cp $OPENQA_REPOS/openQA/etc/openqa/workers.ini $OPENQA_CONFIG/workers.ini
crudini --set $OPENQA_CONFIG/workers.ini global HOST http://localhost:9526
crudini --set $OPENQA_CONFIG/workers.ini global WORKER_HOSTNAME 127.0.0.1

cp $OPENQA_REPOS/openQA/etc/openqa/openqa.ini $OPENQA_CONFIG/openqa.ini
crudini --set $OPENQA_CONFIG/openqa.ini auth method Fake
```

#### Build openQA

```sh
### distrobox container ###
# Build steps
cd $OPENQA_REPOS/os-autoinst
make
cd $OPENQA_REPOS/openQA
make node_modules

# Optionally check if you can access the database
#psql -U geekotest -h 127.0.0.1 -p 5432 openqa-local

# Initialize the database schema. This is using the database.ini you
# created above.
$OPENQA_REPOS/openQA/script/initdb --init_database
```

#### Run openQA

Ready!

For playing with the web UI, you just need to run the `openqa-webui-daemon`.
For running openQA jobs, you need all daemons.

```sh
### distrobox container ###
# Main web UI (required for web interface and web API)
openqa-webui-daemon

# Websockets (for workers to connect so they can receive job assignments)
openqa-websockets daemon

# Scheduler (assigns jobs to workers)
openqa-scheduler daemon

# Gru (for running background tasks as Minion jobs)
openqa gru run

# Livehandler (for the developer mode on the web UI)
openqa-livehandler daemon

# Worker
worker --isotovideo "$OPENQA_REPOS/os-autoinst/isotovideo" --instance 1 --verbose --apikey $OPENQA_KEY --apisecret $OPENQA_SECRET
```

For running unit tests, see [Conducting tests](Contributing.md#conducting-tests).

## Handling of dependencies

### JavaScript and CSS

Install third-party JavaScript and CSS files via their corresponding npm
packages and add the paths of those files to `assets/assetpack.def`.

If a dependency is not available on npm you may consider adding those files
under `assets/3rdparty`. Additionally, add the license(s) for the newly added
third-party code to the root directory of the repository. Do **not** duplicate
common/existing licenses; extend the `Files:`-section at the beginning of those
files instead.

Development tooling such as `prettier`, `eslint`, and `stylelint` is defined in
`devDependencies` in `package.json`. While `make node_modules` only installs
runtime dependencies (omitting development dependencies), you can install the
development tooling locally with:

```sh
make prepare-node-env
```

### Perl and other packages

In openQA, there is a `dependencies.yaml` file including a list of
dependencies, separated in groups. For example the openQA client does not need
all modules required to run openQA. Edit this file to add or change a dependency
and run `make update-deps`. This will generate the `cpanfile` and
`dist/rpm/openQA.spec` files. The same applies to `os-autoinst` where `make update-deps` will generate the
`cpanfile`, `os-autoinst.spec` and `container/os-autoinst_dev/Dockerfile`.

If changing any package dependencies make sure packages and updated packages
are available in openSUSE Factory and whatever current Leap version is in
development. New package dependencies can be submitted. Before merging the
according change into the main openQA repo the dependency should be published
as part of openSUSE Tumbleweed.

### Remarks regarding CI

- The CI of os-autoinst and openQA uses the container made using
  `container/devel:openQA:ci/base/Dockerfile` and further dependencies listed in `tools/ci/ci-packages.txt` (see
  [CircleCI documentation](Contributing.md#run-tests-using-the-circleci-tool)).

- There is an additional check running using OBS to check builds of packages
  against openSUSE Tumbleweed and openSUSE Leap.

## Managing the database

During the development process there are cases in which the database schema
needs to be changed.
there are some steps that have to be followed so that new database instances
and upgrades include those changes.

### When is it required to update the database schema?

After modifying files in `lib/OpenQA/Schema/Result`. However, not all changes
require to update the schema. Adding just another method or altering/adding
functions like `has_many` doesn't require an update. However, adding new
columns, modifying or removing existing ones requires to follow the steps
mentioned above. In doubt, just follow the instructions below. If an empty
migration has been emitted (SQL file produced in step 3. does not contain
any statements) you can just drop the migration again.

### How to update the database schema

1.  First, you need to increase the database version number in the `$VERSION`
    variable in the `lib/OpenQA/Schema.pm` file.
    Note that it is recommended to notify the other developers before doing so,
    to synchronize in case there are more developers wanting to increase the
    version number at the same time.
2.  Then you need to generate the deployment files for new installations,
    this is done by running `./script/initdb --prepare_init`.
3.  Afterwards you need to generate the deployment files for existing installations,
    this is done by running `./script/upgradedb --prepare_upgrade`. After doing so, the directories `dbicdh/$ENGINE/deploy/<new version>` and `dbicdh/$ENGINE/upgrade/<prev version>-<new version>` for PostgreSQL
    should have been created with some SQL files inside containing the statements to
    initialize the schema and to upgrade from one version
    to the next in the corresponding database engine.
4.  Custom migration scripts to upgrade from previous versions can be added under
    `dbicdh/_common/upgrade`. Create a `<prev_version>-<new_version>` directory and
    put some files there with DBIx commands for the migration. For examples just
    have a look at the migrations which are already there.
    The custom migration scripts are executed in addition to the automatically
    generated ones. If the name of the custom migration script comes before
    `001-auto.sql` in alphabetical order it will be executed **before** the
    automatically created migration script. That is most of the times **not** desired.

The above steps are only for preparing the required SQL statements for the migration.

The migration itself (which alters your database!) is done **automatically** the first
time the web UI is (re)started. So be sure **to backup your database** before restarting
to be able to downgrade again if something goes wrong or you just need to continue
working on another branch. To do so, the following command can be used to create a copy:

```sh
createdb -O ownername -T originaldb newdb
```

To initialize or update the database manually before restarting the web UI you can run
either `./script/initdb --init_database` or `./script/upgradedb --upgrade_database`.

Migrations that affect possibly big tables should be tested against a local import of
a production database to see how much time they need. Check out the
[Importing production data](Contributing.md#importing-production-data) section
for details.

A migration can cause the analyser to regress so it produces worse query plans leading
to impaired performance. Check out the
[Working on database-related performance problems](Installing.md#working-on-database-related-performance-problems)
section for how to tackle this problem.

### How to add fixtures to the database

Note: This section is not about the fixtures for the testsuite. Those are located
under t/fixtures.

Note: This section might not be relevant anymore. At least there are currently
none of the mentioned directories with files containing SQL statements present.

Fixtures (initial data stored in tables at installation time) are stored
in files into the `dbicdh/_common/deploy/_any/<version>` and
`dbicdh/_common/upgrade/<prev_version>-<next_version>` directories.

You can create as many files as you want in each directory. These files contain
SQL statements that will be executed when initializing or upgrading a database.
Note that those files (and directories) have to be created manually.

Executed SQL statements can be traced by setting the `DBIC_TRACE` environment
variable.

```sh
export DBIC_TRACE=1
```

## Adding new authentication module

openQA provides authentication modules for `Local` (default), `OAuth2`, `OpenID`,
`Fake` (for development), and `None` (see
[User authentication](Installing.md#authentication)).

All authentication modules reside in `lib/OpenQA/WebAPI/Auth` directory. During openQA start, the `[auth]/method` section of
[the web UI configuration](GettingStarted.md#webui-configuration) is read and
according to its value (or default Local) openQA tries to require
`OpenQA::WebAPI::Auth::$method`. If successful, the module for the given method
is imported or openQA ends with error.

Each authentication module is expected to export `auth_login` and `auth_logout` functions. In case of request-response mechanism (as in OpenID), `auth_response` is imported on demand.

Authentication module is expected to return HASH:

```perl

%res = (
    # error = 1 signals auth error
    error => 0|1
    # where to redirect the user
    redirect => ''
);
```

Authentication module is expected to create or update user entry in openQA database
after user validation. See included modules for inspiration.

## Running tests of openQA itself

Beside simply running the testsuite, it is also possible to use containers. Using containers,
tests are executed in the same environment as on CircleCI. This allows to reproduce issues
specific to that environment.

### Run tests without container

Be sure to install all required dependencies. The package `openQA-devel` will
provide them.

For more information look into
[Development Dependencies](Contributing.md#development-dependencies).

To execute the testsuite use `make test`. This will also initialize a
temporary PostgreSQL database used for testing. To do this step manually run
`t/test_postgresql` to initialize a temporary PostgreSQL database.
It is also possible to run a particular test, for example
`prove t/api/01-workers.t`. When using `prove` directly, make sure an English locale is set (e.g. `export LC_ALL=C.utf8 LANGUAGE=` before initializing the database and running `prove`). To keep the test database running after executing tests with the `Makefile`, add
`KEEP_DB=1` to the make arguments. To access the test database, use
`psql --host=/dev/shm/tpg openqa_test`. To watch the execution of the UI tests, set the environment variable `NOT_HEADLESS`.

### Run tests within a container

The container used in this section of the documentation is not identical with the container used
within the CI. To run tests within the CI environment locally, check out the
[CircleCI documentation](Contributing.md#circleci-local-container) below.

To run tests in a container please be sure that a container runtime
environment, for example podman, is installed.
To launch the test suite first it is required to pull the container image:

    podman pull registry.opensuse.org/devel/openqa/containers/opensuse/openqa_devel:latest

This container image is provided by the OBS repository <https://build.opensuse.org/package/show/devel:openQA/openQA-devel-container>
and based on the `Dockerfile` within the `container/devel` sub directory of the openQA repository.

Run tests by spawning a container manually, e.g.:

    podman run --rm -v OPENQA_LOCAL_CODE:/opt/openqa -e VAR1=1 -e VAR2=1 openqa_devel:latest make run-tests-within-container

Replace `OPENQA_LOCAL_CODE` with the location where you have the openQA code.

> **NOTE:**
> `run-tests-within-container` runs with CONTAINER_TEST enabled by default.
> It is used to run scripts which are not meant to run inside **openqa_devel** and
> the image itself does not contain any container engine. Consider disabling it
> to run any tests in a container.

The command line to run tests manually reveals that the Makefile target
`run-tests-within-container` is used to run the tests **inside** the container.
It does some preparations to be able to run the full stack test within a
container and considers a few environment variables defining our test matrix:

| CHECKSTYLE=1   |           |
| -------------- | --------- |
| FULLSTACK=0    | UITESTS=0 |
| FULLSTACK=0    | UITESTS=1 |
| FULLSTACK=1    |           |
| HEAVY=1        |           |
| GH_PUBLISH=tru |           |

So by replacing VAR1 and VAR2 with those values one can trigger the different tests of the matrix.

Of course it is also possible to run (specific) tests directly via `prove` instead of using the Makefile targets.

#### Tips

Running UI tests in non-headless mode is also possible, eg.:

    xhost +local:root
    podman run --rm -ti --name openqa-testsuite -v /tmp/.X11-unix:/tmp/.X11-unix:rw -e DISPLAY="$DISPLAY" -e NOT_HEADLESS=1 openqa_devel:latest prove -v t/ui/14-dashboard.t
    xhost -local:root

It is also possible to use a custom os-autoinst checkout using the following arguments:

    podman run … -e CUSTOM_OS_AUTOINST=1 -v /path/to/your/os-autoinst:/opt/os-autoinst make run-tests-within-container

By default, `configure` and `make` are still executed (so a clean checkout is expected). If your checkout is already prepared to use, set `CUSTOM_OS_AUTOINST_SKIP_BUILD` to prevent this. Be aware that the build produced outside of the container might not work inside the
container if both environments provide different, incompatible library versions (eg. OpenCV).

In general, if starting the tests via a container seems to hang, it is a good idea to inspect the process tree to see which command is currently
executed.

### Logging behavior

Logs are redirected to a logfile when running tests within the CI. The output
can therefore not be asserted using `Test::Output`. This can be worked around by temporarily assigning a different `Mojo::Log` object to the application. To
test locally under the same condition set the environment variable
`OPENQA_LOGFILE`.

Note that redirecting the logs to a logfile only works for tests which run
`OpenQA::Log::setup_log`. In other tests the log is just printed to the standard output. This makes use of `Test::Output` simple but it should be
taken care that the test output is not cluttered by log messages which can be
quite irritating.

### Test runtime limits

The test modules use `OpenQA

Test
TimeLimit`to introduce a test module
specific timeout. The timeout is automatically scaled up based on environment
variables, e.g.`CI` for continuous integration environments, as well as when
executing while test coverage data is collected as longer runtimes should be
expected in these cases. Consider lowering the timeout value based on usual
local execution times whenever a test module is optimized in runtime. If the
timeout is hit the test module normally aborts with a corresponding message.

To disable the timeout globably set the environment variable
`OPENQA_TEST_TIMEOUT_DISABLE=1`.

Please be aware of the exception when the timeout triggers after the actual
test part of a test module has finished but not all involved processes have
finished or END blocks are processed. In this case the output can look like

    t/my_test.t .. All 1 subtests passed

    Test Summary Report
    -------------------
    t/my_test.t (Wstat: 14 Tests: 1 Failed: 0)
      Non-zero wait status: 14
    Files=1, Tests=1,  2 wallclock secs ( 0.03 usr  0.00 sys +  0.09 cusr  0.00 csys =  0.12 CPU)
    Result: FAIL

where "Wstat: 14" and "Non-zero wait status: 14" mean that the test process
received the "ALRM" signal (signal number 14).

In case of problems with timeouts look into `OpenQA::Test::TimeLimit` to find
environment variables that can tweaked to disable or change timeout values or
timeout scale factors. If you want to disable the timeout for indefinite
manual debugging, set the environment variable `OPENQA_TEST_TIMEOUT_DISABLE=1`. The option `OPENQA_TEST_TIMEOUT_SCALE_CI` is only effective if the environment variable `CI` is set, which e.g. it is in
circleCI and OBS but not in local development environments. When running with
coverage analysis enabled the scaling factor of `OPENQA_TEST_TIMEOUT_SCALE_COVER` is applied to account for the runtime
overhead.

In case of Selenium based UI tests timing out trying to find a local
chromedriver instance the variable `OPENQA_SELENIUM_TEST_STARTUP_TIMEOUT` can
be set to a higher value. See
<https://metacpan.org/pod/Selenium>::Chrome#startup_timeout for details.

The variable `OPENQA_SELENIUM_SCRIPT_TIMEOUT_MS` (default 2000) sets how long a script executed via
`execute_script` may run before chromedriver reports it as stuck. It is scaled by the same factor as the
TimeLimit budgets. Note that chromedriver treats 0 as a zero budget rather than as "no timeout", which
makes every `execute_script` fail.

<a id="circleci-local-container"></a>

### Run tests using the circleci tool

After installing the `circleci` tool the following commands will be available.
They will build the container and use committed changes from current local branch.

    circleci local execute --job test1
    circleci local execute --job testui
    circleci local execute --job testfullstack
    circleci local execute --job testdeveloperfullstack

### Changing config.cnf

Command to verify the YAML with the `circleci` tool:

```sh
circleci config process .circleci/config.yml
```

## Building plugins

Not all code needs to be included in openQA itself. openQA also supports the use
of 3rd party plugins that follow the standards for plugins used by the
[Mojolicious](https://mojolicious.org) web framework. These can be distributed as
normal CPAN modules and installed as such alongside openQA.

Plugins are a good choice especially for extensions to the UI and HTTP API, but
also for notification systems listening to various events inside the web server.

If your plugin was named `OpenQA

WebAPI

Plugin
Hello`, you would install it
in one of the include directories of the Perl used to run openQA, and then
configure it in `openqa.ini`. The `plugins`setting in the`global` section will
tell openQA what plugins to load.

```ini
# Tell openQA to load the plugin
[global]
plugins = Hello

# Plugin specific configuration (optional)
[hello_plugin]
some = value
```

The plugin specific configuration is optional, but if defined would be available
in `$app->config->{hello_plugin}`.

To extend the UI or HTTP API there are various named routes already defined that
will take care of authentication for your plugin. You just attach the plugin
routes to them and only authenticated requests will get through.

```perl
package OpenQA::WebAPI::Plugin::Hello;
use Mojo::Base 'Mojolicious::Plugin';

sub register {
    my ($self, $app, $config) = @_;

    # Only operators may use our plugin
    my $ensure_operator = $app->routes->find('ensure_operator');
    my $plugin_prefix = $ensure_operator->any('/hello_plugin');

    # Plain text response (under "/admin/hello_plugin/")
    $plugin_prefix->get('/' => sub {
      my $c = shift;
      $c->render(text => 'Hello openQA!');
    })->name('hello_plugin_index');

    # Add a link to the UI menu
    $app->config->{plugin_links}{operator}{'Hello'} = 'hello_plugin_index';
}

1;
```

The `plugin_links` configuration setting can be modified by plugins to add links to the `operator` and `admin` sections of the openQA UI menu. Route names or
fully qualified URLs can be used as link targets. If your plugin uses templates,
you should reuse the `bootstrap` layout provided by openQA. This will ensure a
consistent look, and make the UI menu available everywhere.

```perl
% layout 'bootstrap';
% title 'Hello openQA!';

  <h2>Hello openQA!</h2>

```

For UI plugins there are two named authentication routes defined:

1. `ensure_operator`: under `/admin/`, only allows logged in users with `operator` privileges
2. `ensure_admin`: under `/admin/`, only allows logged in users with `admin` privileges

And for HTTP API plugins there are four named authentication routes defined:

1. `api_public`: under `/api/v1/`, allows access to everyone
2. `api_ensure_user`: under `/api/v1/`, only allows authenticated users
3. `api_ensure_operator`: under `/api/v1/`, only allows authenticated users with `operator` privileges
4. `api_ensure_admin`: under `/api/v1/`, only allows authenticated nusers with `admin` privileges

To generate a minimal installable plugin with a CPAN distribution directory
structure you can use the Mojolicious tools. It can be packaged just like any
other Perl module from CPAN.

```sh
$ mojo generate plugin -f OpenQA::WebAPI::Plugin::Hello
...
$ cd OpenQA-WebAPI-Plugin-Hello/
$ perl Makefile.PL
...
$ make test
...
```

And if you need code examples, there are some plugins
[included with openQA](https://github.com/os-autoinst/openQA/tree/master/lib/OpenQA/WebAPI/Plugin).

## Checking and formatting JavaScript, CSS and Markdown

After installing development dependencies (see
[JavaScript and CSS](Contributing.md#javascript-and-css)), you can check
JavaScript, stylesheets, and Markdown documentation for errors and style
violations:

```sh
npm run lint
```

Or run individual tools directly using `npx`:

```sh
npx prettier --check "docs/**/*.md"
npx eslint "assets/javascripts/**/*.js"
```

To automatically fix formatting issues, run:

```sh
make tidy-js
# or:
npm run fix
```

One can also use the tool `jshint` to check for problems within JavaScript code. It can be installed easily via `npm`.

```sh
npm install --no-save --ignore-scripts jshint
node_modules/jshint/bin/jshint path/to/javascript.js
```

## Profiling the web UI

1.  Install NYTProf, under openSUSE Tumbleweed: `zypper in perl-Devel-NYTProf perl-Mojolicious-Plugin-NYTProf`
2.  Put `profiling_enabled = 1` in `openqa.ini`.
3.  Optionally import production data like described in the official contributors documentation.
4.  Restart the web UI, browse some pages. Profiling is done in the background.
5.  Access profiling data via `/nytprof` route.

### Note

Profiling data is extensive. Remove it if you do not need it anymore and disable the `profiling_enabled`
configuration again if not needed anymore.

## Making documentation changes

Markdown documentation files in `docs/` are formatted and checked using `prettier`
(see [JavaScript and CSS](Contributing.md#javascript-and-css)). You can check or
format them using `npx prettier --check "docs/**/*.md"` or `make tidy-js`.

After changing documentation, consider generating documentation locally to
verify it is rendered correctly using `tools/generate-docs`. It is possible to
do that inside the provided development container by invoking:

    podman run --rm -v OPENQA_LOCAL_CODE:/opt/openqa registry.opensuse.org/devel/openqa/containers/opensuse/openqa_devel:latest make generate-docs

Replace `OPENQA_LOCAL_CODE` with the location where you have the openQA code. The documentation will be built inside the container and put into `docs/build/`
subfolder.

You can also utilize the `make serve-docs` target which will additionally spawn a
simple Python HTTP server inside the target folder, so you can just point your
browser to port 8000 to view the documentation. That could be handy for example
in situations where you do not have the filesystem directly accessible (i.e.
remote development). The magic line in this case would be:

    podman run --rm -it -p 8000:8000 -v .:/opt/openqa openqa_devel:latest make serve-docs
