<a id="containerizedsetup"></a>

# Containerized Setup

The installation guide already contains simple one-liners for starting
the web UI and workers in the
[Container based setup section](Installing.md#container_setup).

This chapter describes how to deploy the containers for the openQA web UI
and the workers using `podman` or `docker-compose`.

## Get container images

The images are built from the sub-directories of `container/`:

    cd container
    podman build -t openqa_data ./openqa_data
    podman build -t openqa_webui ./webui
    podman build -t openqa_worker ./worker

The `docker-compose` setup builds its web UI and worker images itself and is
explained below, so this section can be skipped for it. The `openqa_data` image
is only needed for the podman data-container setup in the next section and for
the data container on a worker host further below; the `*.service` units in
`container/systemd` only start the containers that setup creates.

## Setup with a data container using podman

### Data storage and directory structure

Our intent was to create universal `webui` and `worker` containers and move all
data storage and configurations to a third container, called `openqa_data`.
`openqa_data` is a so called
[Data Volume Container](https://docs.docker.com/storage/volumes#creating-and-mounting-a-data-volume-container)
and is used for the database and to store results and configuration. During
development and in production, you could update `webui` and `worker` images but
as long as `openqa_data` is intact, you do not lose any data. To make
development easier and to reduce the final size of the `openqa_data`
container, this guide describes how to override `tests` and `factory`
directories with directories from your host system. This is not necessary but
recommended. This guide is written with this setup in mind.

It is also possible to use `tests` and `factory` from within the `openqa_data`
container (so you do not have any dependency on your host system) or to leave
out the `openqa_data` container altogether (so you have only `webui` and
`worker` containers and data is loaded and saved completely into your host
system). If this is what you prefer, check out the sections
[Keeping all data in the Data Volume Container](ContainerizedSetup.md#keeping-all-data-in-the-data-volume-container)
and
[Keeping all data on the host system](ContainerizedSetup.md#keeping-all-data-on-the-host-system)
respectively.

Otherwise, when you want to have the big files (isos and disk images, tests and
needles) outside of the Volume container, create this file structure from
within `container/` in your checkout, which is the `$PWD` the `podman run`
commands below mount from:

    mkdir -p data/factory/{iso,hdd} data/tests

It could be necessary to either run all containers in privileged mode or to
setup SELinux properly. If you are having problems with it, run this command:

    chcon -Rt svirt_sandbox_file_t data

### Run the data and web UI containers

    podman run -d -h openqa_data --name openqa_data -v "$PWD"/data/factory:/data/factory -v "$PWD"/data/tests:/data/tests openqa_data
    podman run -d -h openqa_webui --name openqa_webui --volumes-from openqa_data -p 80:80 -p 443:443 openqa_webui

You can change the `-p` parameters if you do not want the openQA instance to occupy ports 80 and 443, e.g. `-p 8080:80 -p 8043:443`, but this will cause
problems if you wish to set up workers on other hosts (see below). You do need
root privileges to bind ports 80 and 443 in this way.

It is now necessary to create and store the client keys for openQA. In the next
two steps, you will register the initial administrator account (using the
default `Local` authentication method), create the API keys in the openQA web
interface, and store the configuration in the Data Container.

#### Generate and configure API credentials

First register the administrator: open <https://localhost/register> and fill in
the form. The first account created on an instance without an administrator
becomes its administrator.

Then log in, go to <https://localhost/api_keys>, generate key and secret. Then
run the following command substituting `KEY` and `SECRET` with the generated
values, which writes both client.conf sections the data container ships:

    podman exec -it openqa_data sh -c 'printf "[openqa_webui]\nkey = KEY\nsecret = SECRET\n\n[localhost]\nkey = KEY\nsecret = SECRET\n" > /data/conf/client.conf'

### Run the worker container

    podman run -d -h openqa_worker_1 --name openqa_worker_1 --link openqa_webui:openqa_webui --volumes-from openqa_data --privileged openqa_worker

Check whether the worker connected in the web UI's administration interface.

To add more workers, increase the number that is used in hostname and
container name, so to add worker 2 use:

    podman run -d -h openqa_worker_2 --name openqa_worker_2 --link openqa_webui:openqa_webui --volumes-from openqa_data --privileged openqa_worker

### Enable services

Some systemd services are provided to start up the containers, so you do not
have to keep doing it manually. To install and enable them:

    sudo cp systemd/*.service /etc/systemd/system
    sudo systemctl daemon-reload
    sudo systemctl enable openqa-data.service
    sudo systemctl enable openqa-webui.service
    sudo systemctl enable openqa-worker@1.service

Of course, if you set up two workers, also do `sudo systemctl enable`
`openqa-worker@2.service`, and so on.

### Get tests and ISOs

You have to put your tests under `data/tests` and your ISOs under
`data/factory/iso`, both relative to `container/` as above. For testing
openSUSE, follow [this guide](GettingStarted.md#get-testing).

The mounted directories are owned by your user on the host. The services in the
web UI container run as `geekotest` and the worker runs its jobs as
`_openqa-worker`. Each image gives its account a private group of its own, and
both accounts are members of `nogroup`, so hand the directories to `geekotest`
with `nogroup` as the group and let the group write the directory the worker
fills with HDD images, instead of making everything world-writable:

    podman exec openqa_webui id -u geekotest
    podman exec openqa_webui getent group nogroup
    sudo chown -R <uid>:<nogroup-gid> data/tests data/factory
    sudo chmod -R g+rwX data/factory

Your user can no longer write there, so adding an ISO or editing needles on the
host needs `sudo` again. The `sudo` assumes rootful `podman`, as the port
bindings above do; with a rootless setup run both commands through
`podman unshare` as your own user instead.

If you wish to keep the tests (for example) separate from the shared directory,
for any reason (we do, in our development scenario) refer to the
[Developing tests with container setup](#developing-tests-with-container-setup)
section at the end of this document.

Populate the openQA database with the templates of your test distribution, e.g.:

    podman exec openqa_webui /var/lib/openqa/share/tests/<test-distribution>/products/<product>/templates

`<test-distribution>` is the directory name under `data/tests` and
`<product>` is a directory under its `products/` directory; the two do not have
to match.

## Setup openQA with docker-compose

All relative paths in this section are relative to a checkout of openQA's Git
repository.

### Configuration

The web UI will be available under <http://localhost> and <https://localhost>. So it
is using default HTTP(S) ports. Make sure those ports are not used by
another service yet or change ports in the **nginx section** of
`container/webui/docker-compose.yaml`.

If TLS is required, edit the certificates mentioned in the nginx section of
`container/webui/docker-compose.yaml` to point it to your certificate. By
default, a self-signed test certificate is used.

Edit `container/webui/conf/openqa.ini` to configure the web UI as needed, e.g.
change `[auth] method = Fake` or `[logging] level = debug`. If the web UI will
be exposed/accessed via a certain domain, set `base_url` in the `[global]`
section accordingly so redirections for authentication work.

Edit `container/worker/conf/workers.ini` to configure the workers as needed.
Edit `container/webui/nginx.conf` to customize the NGINX configuration.

To set the number of web UI replicas set the environment variable
`OPENQA_WEBUI_REPLICAS` to the desired number. If this is not set, then the
default value is 2. Additionally, you can edit `container/webui/.env` to set the
default value for this variable. This does not affect the websocket server,
livehandler and gru.

All the data which normally ends up under `/var/lib/openqa` in the default setup
will be stored under `container/webui/workdir/data`. The database will be stored
under `container/webui/workdir/db`.

Create those bind mount sources as your own user, otherwise `docker-compose`
creates the missing ones as `root`:

    cd container/webui
    mkdir -p workdir/data/factory/{hdd,iso,other,tmp} workdir/data/{images,testresults,tests} workdir/db

### Build images

`docker-compose` will build images automatically. However, it is also possible
to build images explicitly:

    cd container/webui
    docker-compose build       # build web UI images
    docker-compose build nginx # build a specific web UI image
    cd container/worker
    docker-compose build       # build worker images

### Run the web UI containers in HA mode

To start the containers, just run:

    cd container/webui
    docker-compose up

To rebuild the images, add `--build`. It is also possible to run it in the
background by adding `-d`. To stop it again, run:

    docker-compose down

Further useful commands:

    docker-compose top                         # show spawned containers and their status
    docker-compose logs                        # access logs
    docker-compose exec db psql openqa openqa  # open psql shell

### Generate and configure API credentials

Go to <https://localhost/api_keys> and generate a key/secret and configure it in
`container/webui/conf/client.conf` **and** `container/worker/conf/client.conf` in
all sections.

The web UI services need the credentials as well for internal API requests. So
it is required to restart the web UI containers to apply the changes:

    cd container/webui
    docker-compose restart

### Run the worker container

Configure the number of workers to start via the environment variable
`OPENQA_WORKER_REPLICAS`. By default, one worker is started.

To start a worker, just run:

    cd container/worker
    docker-compose up

The same `docker-compose` commands as shown for the web UI can be used for
further actions. The worker should also show up in the web UI's workers table.

It is also possible to use a container runtime environment directly as shown
by the script `container/worker/launch_workers_pool.sh` which allows spawning a
bunch of workers with consecutive numbers for the `--instance` parameter:

It will launch the desired number of workers in individual containers using
consecutive numbers for the `--instance` parameter:

    cd container/worker
    ./launch_workers_pool.sh --size=<number-of-workers>

### Get tests and ISOs

You have to put your tests under `container/webui/workdir/data/tests` and your
ISOs under `container/webui/workdir/data/factory/iso`, both relative to the
checkout. For testing openSUSE, follow
[this guide](GettingStarted.md#get-testing).

The test distribution might have additional dependencies which need to be
installed into the worker container before tests can run. To install those
dependencies automatically on the container startup one can add a script called
`install_deps.sh` in the root of the test distribution which would install the
dependencies, e.g. via a `zypper` call.

## Running jobs

After performing the "setup" tasks above - do not forget about tests and ISOs.

Then you can use `openqa-cli` as usual with the containerized web UI. It is also
possible to use `openqa-clone-job`, e.g.:

    cd container/webui
    docker-compose exec webui openqa-clone-job \
        --host http://localhost:9526 \
        https://openqa.opensuse.org/tests/1896520

## Further configuration options

Most of these options do **not** apply to the docker-compose setup.

### Configuring OpenID provider (deprecated)

Container setups use `Local` authentication by default. If using the deprecated
OpenID method instead, set `method = OpenID` in the `[auth]` section of
`data/conf/openqa.ini` and uncomment the `provider` line in its `[openid]`
section, replacing the example URL with yours. `podman exec -it openqa_data
/scripts/set_openid` only rewrites that line once it is uncommented; on a stock
container it leaves the file unchanged.

### Adding workers on other hosts

You may want to add workers on other hosts, so you do not need one powerful
host to run the UI and all the workers.

Let's assume you are setting up a new 'worker host' and it can see the web UI
host system with the hostname `openqa_webui`. You must somehow share the `data`
directory from the web UI host to each host on which you want to run workers.
For instance, to use sshfs on the new worker host, run:

    sshfs -o context=unconfined_u:object_r:svirt_sandbox_file_t:s0 openqa_webui:/path/to/data /path/to/data

Of course, the worker host must have an ssh key the web UI host will accept.
You can add this mount to `/etc/fstab` to make it permanent. Build the
`openqa_data` and `openqa_worker` images on the worker host first, as described
in [Get container images](#get-container-images), which needs a checkout of
openQA there. Then run the data container on the worker host:

    podman run -d -h openqa_data --name openqa_data -v /path/to/data/factory:/data/factory -v /path/to/data/tests:/data/tests openqa_data

and set up the API key with:

    podman exec -it openqa_data sh -c 'printf "[openqa_webui]\nkey = KEY\nsecret = SECRET\n\n[localhost]\nkey = KEY\nsecret = SECRET\n" > /data/conf/client.conf'

substituting `KEY` and `SECRET` with the generated values. The
`data.template/conf/workers.ini` the image ships already points `HOST` at
`openqa_webui`.

Finally create a worker container, but omit the use of `--link`. Ensure you
use a hostname which is different from all other worker instances on all other
hosts. The container name only has to be unique on this host, but it probably
makes sense to always match the hostname to the container name:

    podman run -h openqa_worker_3 --name openqa_worker_3 -d --volumes-from openqa_data --privileged openqa_worker

If the container will not be able to resolve the `openqa_webui` hostname (this depends on your network setup) you can use `--add-host` to add a line to
`/etc/hosts` when running the container:

    podman run -h openqa_worker_3 --name openqa_worker_3 -d --add-host="openqa_webui:10.0.0.1" --volumes-from openqa_data --privileged openqa_worker

Worker instances always expect to find the server as `openqa_webui`; if this will not work you must adjust the `/data/conf/client.conf` and
`/data/conf/workers.ini` files in the data container. You will also need to
adjust these files if you use non-standard ports (see above).

### Keeping all data in the Data Volume container

If you decided to keep all the data in the Volume container (`openqa_data`), the
image creates `data/factory/hdd`, `data/factory/iso` and `data/tests` writable
for the containers.

In the
[section about running the web UI and data container](ContainerizedSetup.md#run-the-data-and-web-ui-containers),
use the `openqa_data`
container like this instead:

    podman run -d -h openqa_data --name openqa_data openqa_data

The template has no `data/images` directory, which the web UI image expects, so
create it once in the running container:

    podman exec openqa_data mkdir -p /data/images

And finally, download the tests and ISOs directly into the container rather than
into the checkout paths above, e.g.:

    podman exec openqa_data git clone <test-distribution-repository> /data/tests/<test-distribution>
    podman exec openqa_data wget <iso-url> -O /data/factory/iso/<iso-name>

Those commands run as root inside the container, so hand the downloaded files,
and the `data/images` directory created above, to the web UI's user afterwards,
with the `<uid>` and `<nogroup-gid>` shown above:

    podman exec openqa_data chown -R <uid>:<nogroup-gid> /data/images /data/tests /data/factory/iso

The remaining steps are the same, except the ownership change of the host
directories above, which does not apply to this variant.

### Keeping all data on the host system

If you want to keep all the data in the host system and you prefer not to use
a Volume Container, run the following commands from within `container/`:

    cp -a openqa_data/data.template/. data
    mkdir -p data/images
    chcon -Rt svirt_sandbox_file_t data
    sudo chown -R <uid>:<nogroup-gid> data
    sudo chmod -R g+rwX data/factory data/testresults

`<uid>` is the `geekotest` UID and `<nogroup-gid>` the `nogroup` GID inside the
web UI image. If no container from that image runs yet, the image prints both:

    podman run --rm openqa_webui sh -c 'id -u geekotest; getent group nogroup'

Without that ownership change the services cannot write `data/testresults` and
`data/images`, and without the group write the worker cannot create HDD images
below `data/factory/hdd`. The template ships no `data/images`, which the web UI
image expects, so the `mkdir` creates it.

In the
[section about running the web UI and data container](ContainerizedSetup.md#run-the-data-and-web-ui-containers),
do **not** run the `openqa_data` container and run the `webui` container like
this instead:

    podman run -d -h openqa_webui -v "$PWD"/data:/data --name openqa_webui -p 443:443 -p 80:80 openqa_webui

The configuration files below `data/conf` belong to `geekotest` too, so edit
them with `sudo`. Set the provider in the `[openid]` section of
`data/conf/openqa.ini` and put the key and secret under both sections in
`data/conf/client.conf` as described above.

In the
[run worker container section](ContainerizedSetup.md#run-the-worker-container),
run the worker as:

    podman run -h openqa_worker_1 --name openqa_worker_1 -d --link openqa_webui:openqa_webui -v "$PWD"/data:/data --volumes-from openqa_webui --privileged openqa_worker

Then continue with tests and ISOs downloading as before.

### Developing tests with container setup

With this setup, the needles created from the web UI will almost certainly have
a different owner and group than your user account. As we have the tests in
Git, we still want to retain the original owner and permissions, even when we
update/create needles from openQA. To accomplish this, we can use BindFS.
An example entry in `/etc/fstab`:

    bindfs#/home/jskladan/src/os-autoinst-distri-opensuse    /home/jskladan/src/openQA/container/data/tests/opensuse    fuse    create-for-user=jskladan,create-for-group=jskladan,create-with-perms=664:a+X,perms=777    0    0

Mounts the test distribution checkout to the `container/data/tests/opensuse`
directory. Files there appear with 777 permissions, but new files are created in
the underlying checkout with the `jskladan:jskladan` user and group, and
`664:a+X` permissions.
