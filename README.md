# VM-like containers for Podman and Docker

Run an [OMD Labs](https://omd.consol.de/docs/omd/) monitoring site, test a
plugin, or try a Linux service without setting up a virtual machine.
These images run **systemd as PID 1**, so familiar commands such as
`systemctl`, `journalctl`, and `omd` work inside a Podman or Docker container.

There are two image variants, each available for **Rocky Linux 10** and **Debian 13**:

- **Base image** — Linux with systemd, Apache, SSH, and cron, without an
  OMD package. The stable and testing repositories at `labs.consol.de` are
  already configured. Use it to test services or install your chosen OMD version.
- **OMD image** — the base image with **OMD Labs Edition** installed.
  OMD Labs is ConSol's flavor of the Open Monitoring Distribution (OMD).
  Choose a site name when you start the container; it creates and starts
  the site for you. Start here if you want to try OMD or test against a
  running monitoring site.

For OMD developers, this means a disposable place to test against a real
site. For administrators, it means a demo you can open in a browser and
keep for later. For other Linux users, the base image offers a familiar
service environment with container startup and storage.

The containers share the host kernel. They need a **Linux host with
cgroup v2** and use **privileged mode**; choose a host suitable for that.
The Rocky amd64 image also needs an **x86-64-v3 CPU** (including the CPU
model exposed by a host VM).

[Try a demo](#try-a-demo) · [Keep your site](#keep-your-site) ·
[Test your code](#test-your-code) · [Use the base image](#use-the-base-image) ·
[Configure OMD](#configure-omd) · [Manage services](#manage-services) ·
[Tmpfs](#use-ram-for-temporary-files) · [Build an image](#build-your-own-image) ·
[Internals](#internals)

## Try a demo

The examples use **Bash and Podman**, with `--privileged` and
`--systemd=always` for service containers. Keep using the same Podman user
throughout: `podman` and `sudo podman` have separate image and container stores.

**For Docker**, replace `podman` with `docker` and omit `--systemd=always` and
add `--tmpfs /run --tmpfs /run/lock`. If you use the readiness helper below,
set `CONTAINER_RUNTIME=docker` too. Docker has its own image store. The
execution records cover Podman; Docker commands have not yet been run on our
test host.

Choose an image. `stable` follows stable OMD; `testing` follows the current
testing build, with `nightly` and `latest` as aliases of `testing`. A specific
build has its own version tag, such as `5.80` or `5.81.20261126`. Replace the final `rocky` with `debian` if you
prefer Debian.

Browse the [published container images](https://github.com/ConSol-Monitoring/omd-labs-systemd-vm-forge/packages)
and select an image to see its available tags, architectures, and other metadata.

```bash
IMAGE=ghcr.io/consol-monitoring/omd-labs-systemd-vm-forge/omd-labs-systemd-vm-rocky:stable
podman pull "$IMAGE"
podman run --name omd-demo --privileged --systemd=always -d \
  -p 127.0.0.1:8443:443 \
  -e SITENAME=demo \
  "$IMAGE"
```

Give the site a moment to start, then check:

```bash
podman exec omd-demo systemctl is-active omd-ready
podman exec omd-demo omd status demo
```

Wait for the first command to print **`active`**, then expect OMD to report
**`Overall state: running`**. If it is still starting, repeat the checks
after a few seconds. If the container exits, [inspect its logs](#if-startup-fails).
For scripts, use the [bounded readiness helper](#wait-for-startup-in-scripts).

Set a web password:

```bash
podman exec -it omd-demo su - demo -c set_admin_password
```

To set the password during initial site creation instead, add
`-e OMD_ADMIN_PASSWORD='your-lab-password'` to the run command. See
[Configure OMD](#configure-omd) for details.

Open **https://127.0.0.1:8443/demo/** and log in as **`omdadmin`** with that
password. The image uses a test TLS certificate, so expect a browser
certificate warning. The port mapping makes this demo available only on
your host. To serve other machines, choose a suitable host address and
configure access and trusted TLS for your deployment.

You now have a working monitoring site. Open a shell to explore it:

```bash
podman exec -it omd-demo bash
```

When finished:

```bash
podman stop -t 30 omd-demo
podman rm omd-demo
```

This demo stores its site in the container: stopping keeps it, removing
it deletes it. The next example adds storage that survives replacement.

## Keep your site

Mount the **whole site directory**, `/omd/sites/<name>`, to keep its
configuration, monitoring data, and web password outside the container.
Here is a separate site on port 8444:

```bash
DATA_ROOT="$HOME/omd-labs-data"
mkdir -p "$DATA_ROOT/lab"
podman run --name omd-lab --privileged --systemd=always -d \
  -p 127.0.0.1:8444:443 \
  -e SITENAME=lab \
  -v "$DATA_ROOT/lab:/omd/sites/lab:z" \
  "$IMAGE"
```

Check `omd-ready` as above, set the password with
`podman exec -it omd-lab su - lab -c set_admin_password`, and visit
**https://127.0.0.1:8444/lab/**.

An empty directory becomes a new site. A complete existing site is resumed
with its stored settings and credentials. Use the same site name in
`SITENAME` and the mount path `/omd/sites/<name>`. Changing these inputs
does not rename an existing site.

The `:z` option allows access on SELinux hosts and may relabel the host
directory. Site files acquire the site's numeric ownership; preserve that
ownership in backups rather than recursively changing it to your host user.
A named volume is another option: replace the bind mount with
`-v omd-lab-data:/omd/sites/lab`.

### Restart or replace the container

A stop/start cycle keeps the same container:

```bash
podman stop -t 30 omd-lab
podman start omd-lab
```

To replace it, stop and remove the old container, then run a new one with
the **same image, site name, and data directory**:

```bash
podman stop -t 30 omd-lab
podman rm omd-lab
podman run --name omd-lab --privileged --systemd=always -d \
  -p 127.0.0.1:8444:443 \
  -e SITENAME=lab \
  -v "$DATA_ROOT/lab:/omd/sites/lab:z" \
  "$IMAGE"
```

Wait for readiness after each start. The new container restores the site
account and resumes the site from the mounted data. Never run two
containers against the same site directory at once.

Keep a separate backup of a stopped site. Replacing a container with a
different OMD version is also an **OMD upgrade**: test it on a copy first.
The bootstrap attempts migration if the site's old version is absent;
that does not guarantee every upgrade or downgrade will work. For repeatable
tests and replacements, retain the original image ID or pin its digest,
since `testing`, `nightly`, `latest`, and `stable` move.

## Test your code

A disposable OMD site lets you try a plugin or configuration change without
touching your own monitoring installation. This example creates a test
site, then copies a plugin from your current directory into it:

```bash
podman run --name omd-test --privileged --systemd=always -d \
  -e SITENAME=test \
  "$IMAGE"
# Wait for omd-ready to become active before the next commands.
podman exec omd-test systemctl is-active omd-ready
```

Repeat the check until it prints `active`, then copy and run your plugin:

```bash
podman cp ./check_example omd-test:/omd/sites/test/local/lib/monitoring-plugins/check_example
podman exec omd-test chmod 755 /omd/sites/test/local/lib/monitoring-plugins/check_example
podman exec omd-test su - test -c 'local/lib/monitoring-plugins/check_example --help'
```

Substitute your own plugin and arguments. Running it as the site user
exercises the OMD environment and permissions. No web port is needed for
this command-line test. For a test that needs the UI, add a host mapping
such as `-p 127.0.0.1:8445:443` when creating the container.

Try the same test with the Debian image, a stable release, or a testing
build. Create a separate container and data volume for each independent
site. If your code requires extra packages, install them in a derived
image so the test environment can be rebuilt.

```bash
podman stop -t 30 omd-test
podman rm omd-test
```

### Try a component: Gearman

Initial OMD settings can be passed as `OMDCFG_<KEY>` variables. For example,
this new site enables the Gearman integration and makes its listener
available to programs on your host:

```bash
podman run --name omd-gearman --privileged --systemd=always -d \
  -p 127.0.0.1:4730:4730 \
  -e SITENAME=gearman \
  -e OMDCFG_MOD_GEARMAN=on \
  -e OMDCFG_GEARMAND_PORT=0.0.0.0:4730 \
  "$IMAGE"
# After readiness:
podman exec omd-gearman runuser -u gearman -- omd config show MOD_GEARMAN
podman exec omd-gearman ss -ltn
```

Expect `on` and a listener on port 4730. This uses OMD's default
`GEARMAND=on` together with `MOD_GEARMAN=on`. Enabling a component and
publishing its port are separate choices; `EXPOSE` alone does neither.

## Use the base image

For a Linux service lab without OMD, choose the base image. Apache, SSH,
and cron are already managed by systemd; the stable and testing ConSol
repositories are configured for later package installation.

```bash
BASE_IMAGE=ghcr.io/consol-monitoring/omd-labs-systemd-vm-forge/omd-labs-systemd-vm-base-rocky:latest
podman run --name linux-lab --privileged --systemd=always -d "$BASE_IMAGE"
podman exec linux-lab systemctl is-active omd-ready
# Once active:
podman exec -it linux-lab bash
```

Inside the container, work as you would in a small Linux installation:

```bash
systemctl status httpd sshd crond
journalctl -u httpd --no-pager -n 20
dnf install -y strace
```

For Debian, use `omd-labs-systemd-vm-base-debian:latest`; its units are
`apache2`, `ssh`, and `cron`, and its package manager is `apt`.

**Omit `SITENAME` on the base image**: it has no OMD to create a site and
will refuse a site request. You can also omit `SITENAME` on the full OMD
image to start it without a site. Without one, HTTPS serves Apache's base
response (typically 403 on Rocky, 200 on Debian).

To choose an OMD version reproducibly, [build the full image](#build-your-own-image)
with the desired `OMD_VERSION`. If you instead install OMD interactively
in the base container, follow the [package integration notes](#image-layers-and-package-installation)
before creating a site manually. Those package changes remain in that
container's writable layer and are lost when it is removed.

## Configure OMD

The container creates one active site selected by `SITENAME`. Names are
1–16 characters: start with a letter or underscore, then use letters,
digits, or underscores. Choose a name that does not collide with a system
user or group.

These are the startup controls:

| Input | Use |
|---|---|
| `SITENAME` | Create or resume the named site; empty or absent starts without a site. |
| `OMDCFG_<KEY>` | Set an OMD configuration key when the site is first created. |
| `OMD_ADMIN_PASSWORD` | Set the initial `omdadmin` web password when the site is first created. |
| `/etc/omd-labs/site-settings.conf` | Supply initial OMD settings from a mounted file. |

These inputs also apply when completing an interrupted first creation.
For an unattended lab, add `-e OMD_ADMIN_PASSWORD='your-lab-password'` to
its run command. An empty value leaves OMD's generated password in place;
non-empty values are passed literally. Environment values are visible in
container inspection and host process listings; use this as a lab convenience,
not a secret store. To set or rotate a password interactively, use `set_admin_password` as in the demo;
the generated password is not reliably available in container logs.

### Put initial settings in a file

A settings file uses literal `KEY=value` lines and full-line `#` comments.
Use OMD keys without the `OMDCFG_` prefix, shell quotes, or `export`:

```bash
cat > site-settings.conf <<'SETTINGS'
# Initial settings for the custom site
ADMIN_MAIL=monitoring@example.org
SETTINGS

podman run --name omd-custom --privileged --systemd=always -d \
  -p 127.0.0.1:8446:443 \
  -e SITENAME=custom \
  -e OMDCFG_ADMIN_MAIL=lab@example.org \
  -v "$PWD/site-settings.conf:/etc/omd-labs/site-settings.conf:ro,z" \
  "$IMAGE"
```

Environment values win over file values for the same key. Here the stored
administrator address becomes `lab@example.org`. Settings are applied
before the site starts; invalid keys or values fail startup with an error.

Available keys and values depend on the installed OMD version. Inspect the
actual site's settings rather than relying on a fixed catalog:

```bash
podman exec omd-custom runuser -u custom -- omd config show
podman exec omd-custom runuser -u custom -- omd config show ADMIN_MAIL
```

### Change an existing site deliberately

**Completed sites keep their stored configuration and password.** New
`OMDCFG_*`, file settings, and `OMD_ADMIN_PASSWORD` values do not overwrite
them on restart or container replacement. Remove obsolete initialization
inputs; malformed settings-file syntax can still fail validation.

To change a stored setting, stop the site, apply it, then start it again:

```bash
podman exec omd-lab systemctl stop omd
podman exec omd-lab runuser -u lab -- omd config set ADMIN_MAIL new-address@example.org
podman exec omd-lab systemctl start omd
podman exec omd-lab runuser -u lab -- omd config show ADMIN_MAIL
podman exec omd-lab omd status lab
```

`podman restart` does not change a container's environment or mounts. To
change those, create a replacement container; to try different *initial*
site settings, use a new site directory or volume.

## Manage services

Use the same tools you would use in an OMD VM:

```bash
podman exec omd-lab systemctl status omd
podman exec omd-lab systemctl restart omd
podman exec omd-lab journalctl -u omd --no-pager -n 40
podman exec omd-lab omd status lab
```

`omd.service` is the unmodified package service. It starts all sites whose
OMD `AUTOSTART` setting is on and stops them during shutdown. Its
**`active (exited)`** state records the unit's startup, not ongoing component
health; use `omd status lab` to inspect a site. Change per-site autostart
with `omd config <site> set AUTOSTART off` while that site is stopped.
Stopping or restarting `omd.service` affects all eligible sites, including
sites other than the one named by `SITENAME`.

The system Apache is the HTTPS front end; each OMD site has its own web
backend. Rocky uses unit names `httpd`, `sshd`, and `crond`; Debian uses
`apache2`, `ssh`, and `cron`. If a service fails after startup, the container
stays up so you can inspect and restart it.

Stop the whole environment with `podman stop -t 30 NAME`. This gives systemd
time to stop the services in order. A clean halt may return container exit
code **0 or 130**; **137**
means it was killed, for example after the stop timeout.

### Add SSH access

For most tasks, `podman exec` is enough. If you want SSH, mount your
**public** key and publish port 22. This separate example starts without
a monitoring site:

```bash
# Use an existing public key, or generate a dedicated pair once:
[ -f ./omd-lab-key ] || ssh-keygen -t ed25519 -f ./omd-lab-key -N ''
podman run --name omd-ssh --privileged --systemd=always -d \
  -p 127.0.0.1:18022:22 \
  -v "$PWD/omd-lab-key.pub:/root/.ssh/omd_ssh_keys:ro,z" \
  "$IMAGE"
# After readiness:
ssh -i ./omd-lab-key -o IdentitiesOnly=yes -p 18022 root@127.0.0.1
```

Verify the host-key fingerprint on first connection. Keep the private key
on the host. The bootstrap validates the public key and copies it to
`authorized_keys`; mount the source at `omd_ssh_keys` as shown, since a
read-only mount over `authorized_keys` prevents provisioning. Without a
key, sshd runs but there is no shared default login credential.

Mounting a site directory does not preserve SSH host keys, installed
packages, or the journal. Reapply external provisioning when replacing a
container, and verify the SSH host key again if it changes.

### Wait for startup in scripts

`omd-ready` records successful startup. It checks the base services and,
when selected, the OMD site and its HTTPS endpoint. A container ID from
`run -d` does not mean these are ready yet.

<details>
<summary>Bash helper: wait for readiness, fail on exit or timeout</summary>

Define once and call after each `run` or `start`. The 360-second bound
allows for all startup phases; runtime commands must remain responsive.

```bash
CONTAINER_RUNTIME=podman  # set to docker when using Docker
wait_ready() {
    local name=$1 running state started=$SECONDS
    while (( SECONDS - started < 360 )); do
        running=$("$CONTAINER_RUNTIME" inspect -f '{{.State.Running}}' "$name") || return 1
        if [ "$running" != true ]; then
            "$CONTAINER_RUNTIME" logs --tail 40 "$name" >&2
            return 1
        fi
        state=$("$CONTAINER_RUNTIME" exec "$name" systemctl is-active omd-ready 2>/dev/null || true)
        [ "$state" != active ] || return 0
        sleep 2
    done
    echo "Timed out waiting for $name; inspect its logs" >&2
    return 1
}

wait_ready omd-lab || echo "Not ready; inspect the container logs."
```

</details>

The helper returns a nonzero status on failure; the example prints a message
and leaves your shell open.

Readiness is a startup result, not ongoing monitoring. Check live health
with `omd status <site>` and the services your test depends on. The gate
checks selected optional listeners, not every possible component; verify
additional ones yourself, as in the Gearman example.

### If startup fails

Start with the container logs and exit status:

```bash
podman logs --tail 60 omd-lab
podman inspect -f '{{.State.Status}} exit={{.State.ExitCode}}' omd-lab
```

Common causes are a missing Podman systemd flag, insufficient privileges,
an invalid site name or setting, a malformed SSH key, or an incomplete
site directory. Keep the failed container until you have collected its
diagnostics. Do not delete site data to bypass a startup error.

For a stopped container, retrieve the phase-specific error files into a
fresh directory:

```bash
DIAG=$(mktemp -d)
for file in entry-fatal fatal-reason; do
    if podman cp "omd-lab:/var/log/omd-labs/$file" "$DIAG/$file" 2>/dev/null; then
        cat "$DIAG/$file"
    fi
done
```

`entry-fatal` describes a bootstrap error; `fatal-reason` describes a
readiness failure. These files and log delivery are best effort; the
container's nonzero exit status remains the failure signal.

## Use RAM for temporary files

OMD can mount the site's `tmp/` directory as tmpfs. For a fresh site, enable
it with **`OMDCFG_TMPFS=on`**:

```bash
podman run --name omd-ram --privileged --systemd=always -d \
  -e SITENAME=ramdemo -e OMDCFG_TMPFS=on \
  -v omd-ram-data:/omd/sites/ramdemo \
  "$IMAGE"
# After readiness:
podman exec omd-ram runuser -u ramdemo -- omd config show TMPFS
podman exec omd-ram findmnt -T /omd/sites/ramdemo/tmp -o TARGET,FSTYPE,OPTIONS
```

Expect `on` and filesystem type `tmpfs`. The mount may appear under
`/opt/omd/sites/ramdemo/tmp`, because `/omd` is a symlink. Temporary files
vanish when the mount is torn down; `etc/`, `var/`, and `local/` remain on
the site volume. Keep irreplaceable files outside `tmp/`.

For an existing site, change the stored `TMPFS` setting while it is stopped,
using the [configuration procedure](#change-an-existing-site-deliberately).
A new environment variable alone will not override it.

For unrelated scratch space, add `--tmpfs /scratch:rw,size=64m,mode=1777`
to a run command. Let OMD manage its own `tmp/` rather than mounting a
runtime tmpfs there, which can interfere with site initialization. Never
mount tmpfs over the whole site if you need durable data. Tmpfs uses memory
and may use host swap; a size limit does not reserve extra RAM.

### Clean up the examples

Keep `omd-lab` if you want to return to your persistent site. To remove the
other optional examples you started:

```bash
for name in omd-gearman omd-custom omd-ssh linux-lab omd-ram; do
    if podman container inspect "$name" >/dev/null 2>&1; then
        podman stop -t 30 "$name"
        podman rm "$name"
    fi
done
```

The named volume `omd-ram-data` and the directory `$DATA_ROOT/lab` remain.
Delete them separately only when you no longer need their sites.

## Build your own image

Clone this repository and run from its root. The default Dockerfile target
builds the full OMD image:

```bash
podman build -f Dockerfile.omd-labs-systemd-vm-rocky \
  --build-arg OMD_VERSION=5.81.20261126 \
  -t local/omd-labs-systemd-vm-rocky:my-build .
podman build -f Dockerfile.omd-labs-systemd-vm-debian \
  --build-arg OMD_VERSION=5.81.20261126 \
  -t local/omd-labs-systemd-vm-debian:my-build .
```

Use the Debian Dockerfile for Debian.
`OMD_VERSION` is the exact OMD package version and is required: a stable
release such as `5.80`, or a testing build with its datestamp such as
`5.81.20261126` (the testing repository keeps only the most recent builds).
The installed package is `omd-<version>-labs-edition`. The image tag itself
does not choose a package.

Boot either image with a site to verify the build:

```bash
IMAGE=local/omd-labs-systemd-vm-rocky:my-build
NAME=omd-rocky
podman run --name "$NAME" --privileged --systemd=always -d \
  -e SITENAME=demo -p 127.0.0.1:18461:443 "$IMAGE"
podman exec "$NAME" systemctl is-active omd-ready
podman exec "$NAME" omd status demo
curl -kI https://127.0.0.1:18461/demo/
podman exec "$NAME" omd stop demo
podman stop -t 30 "$NAME"
podman rm "$NAME"
```

For Debian, set `IMAGE=local/omd-labs-systemd-vm-debian:my-build` and
`NAME=omd-debian`; use host port `18462` in place of `18461`. Wait for
`omd-ready` to become active before checking the site.

To build the base without OMD:

```bash
podman build -f Dockerfile.omd-labs-systemd-vm-rocky --target base \
  -t local/omd-labs-systemd-vm-base-rocky:testing .
```

The Makefile wraps the same build and the documented start and stop:

```bash
make -f Makefile.omd-labs-systemd-vm-rocky build RUNTIME=podman
make -f Makefile.omd-labs-systemd-vm-rocky build RUNTIME=podman FLAVOR=base
make -f Makefile.omd-labs-systemd-vm-rocky start RUNTIME=podman SITENAME=demo
make -f Makefile.omd-labs-systemd-vm-rocky stop RUNTIME=podman SITENAME=demo
```

With Docker, use `RUNTIME=docker` (the Makefile default) in the same
commands. `RUNTIME` only selects the tool: Podman and Docker build the same
image from the same Dockerfile, but each keeps its own local image store, so
build with the runtime you will run it with. `build` requires `OMD_VERSION`
for the full image. Make derives the local tag from the branch (`master` →
`testing`).
`FLAVOR=base` selects the base build. `startvol` requires an existing
absolute `VOLUME` directory and the matching `SITENAME`. Full-image Make
runs default to `SITENAME=demo`, unlike direct runs, which default to no
site. Pass the site name consistently, including to `stop`.

## Internals

This section explains how the VM-like behavior is assembled. The
[Rocky Dockerfile](Dockerfile.omd-labs-systemd-vm-rocky),
[Debian Dockerfile](Dockerfile.omd-labs-systemd-vm-debian),
[bootstrap](scripts/omd-labs-entry), and [systemd units](units/) are the
implementation references. [INTERNALS.md](INTERNALS.md) explains the
mechanisms in depth: systemd as PID 1, site creation before init, the site
tmpfs, and how the site identity survives container replacement.

### Image layers and package installation

Each Dockerfile has a `base` stage and an `omd` stage built `FROM base`.
The base owns systemd, Apache with HTTPS, SSH, cron, listener-probe tools,
the startup scripts, and both ConSol repository channels with package
signature verification. The full image adds the OMD package and restores
the intended unit setup. No monitoring site is baked into either image.

The OMD stage runs the shipped installer for package setup and unit
normalization. A custom derived image based on the OMD-less image can use the
same entry point instead of repeating those steps:

```dockerfile
FROM local/omd-labs-systemd-vm-base-rocky:testing
COPY scripts/install_omd.sh /tmp/install_omd.sh
RUN chmod +x /tmp/install_omd.sh \
    && /tmp/install_omd.sh rocky 5.81.20261126
```

For Debian, use the Debian base image and pass `debian` as the installer's
first argument. Pass the exact package version, such as `5.80` or `5.81.20261126`, as the
second argument. The installer sets up the package and unit links at build
time; do not add a duplicate normalization command.

The installer uses the repositories configured in the base image.

#### Advanced: install OMD into a running base container

The base image ships `scripts/install_omd.sh` at `/root/install_omd.sh`. Run it
as root to install OMD from the configured repositories. For example, on a
Rocky base container:

```bash
# Inside the running base container:
/root/install_omd.sh rocky latest
# Debian: /root/install_omd.sh debian latest
# Reload the already-running systemd manager after package installation.
systemctl daemon-reload
omd create manual
omd start manual
omd status manual
```

`systemctl daemon-reload` is required for a live install because systemd is
already running. The installer enables the vendor unit for the next boot. To
start all eligible sites immediately after creating them, run `systemctl start
omd.service`; the current boot's readiness decision is not rerun. On restart,
OMD starts all sites with AUTOSTART enabled. If system MariaDB was already
running during installation, it is left running; it is disabled for subsequent
boots.

### Before systemd: select, create, or restore the site

The image command is `omd-labs-entry`. It runs as PID 1 during preparation,
checks prerequisites, and validates the requested site before starting
services. A nonempty `SITENAME` requires `/usr/bin/omd`; a base-image site
request is rejected before creating a partial site directory.

For a selected site, the bootstrap classifies the directory:

- **Empty, absent, or identity-only:** allocate a site identity, register its
  account and group, prepare the directory, and run `omd create --reuse`.
- **Completed:** restore registration in the new container and resume the
  site, keeping its stored configuration and credentials.
- **Populated without markers:** refuse startup; use an empty directory or a
  volume created by this project.
- **Interrupted first creation:** use its recorded identity and creation
  state to finish creation and initial configuration.
- **Missing identity, incomplete or conflicting:** refuse startup with a reason rather than
  silently resetting the site or assigning it a foreign account.

Three files track this lifecycle: `.omd-labs-init-inprogress`,
`.omd-labs-init-complete`, and `.omd-labs-site-identity`. Leave them with
the volume. The identity record preserves numeric uid/gid across container
replacement; registration restores the account, Apache group membership,
fstab entry, and OMD web integration. If the old OMD version is absent,
registration attempts a bounded `omd update`.

For creation and recovery, settings-file values are combined with
`OMDCFG_*` overrides and applied in dependency order. Each stored value is
read back to detect rejected settings. A nonempty `OMD_ADMIN_PASSWORD` is
applied as one literal argument to the site's `set_admin_password` tool;
the success notice does not print the password. The completion marker is
written only after these steps succeed. Completed sites, including those
with a stale in-progress marker, keep their stored password and settings.

Preparation has a shared **120-second budget**, with bounded subprocess
calls. Failures record `entry-fatal` when possible and exit before init.

### Handoff to PID 1 and service ownership

The bootstrap copies validated SSH keys, writes the resolved site and
readiness settings to `/run/omd-labs.env`, starts a log forwarder, and execs
`/sbin/init`. The package's unchanged `omd.service` owns site startup and
shutdown. Apache, SSH, and cron run as separate systemd services.
Debian's default Exim listener uses IPv4 loopback because the image disables
IPv6 there; locally submitted mail and the queue runner remain available.
Customized Exim listeners are preserved. Rocky has no system mail transport
by default; configure one if notifications need it.

Podman's `--systemd=always` provides the runtime tmpfs mounts (`/run`,
`/run/lock`, `/tmp`, and `/var/lib/journal`) and writable cgroup setup for
systemd. It must be forced because the image command is a bootstrap wrapper,
which Podman's automatic detection does not recognize as init. Docker has no
`--systemd` switch; omit `--systemd=always` and add `--tmpfs /run --tmpfs
/run/lock` to the privileged invocation.

### Startup readiness and failures

`omd-ready.service` starts independently of the services it watches. It
checks SSH, cron and system Apache in both images, plus the package OMD
service in the OMD image. Readiness uses systemd states; it does not require
port or HTTPS probes. A missing, masked or failed required unit fails startup;
a disabled SSH, cron or Apache that stays inactive reaches the deadline.

By default, an active `omd.service` is sufficient even if a site component has
failed. Set `OMD_HEALTH_STRICT=on` to additionally check OMD's own status.
Each status probe has a fixed 5 s limit; installations with many sites or slow
status scripts may need to leave strict mode off. When `SITENAME` is set,
strict mode checks that site; otherwise it checks all sites with
`AUTOSTART=on`. No eligible sites is a successful empty selection. A named
site with AUTOSTART off is still checked and fails if its reported services
remain stopped. `OMD_HEALTH_STRICT` accepts `on` or `off`, defaults to `off`
when unset, and rejects an empty or invalid value in an OMD image. The base
image ignores it; a live-installed image honors it on its next boot.

For example, start a named site with strict checks and a longer deadline:

```bash
podman run --name omd-strict --privileged --systemd=always -d \
  -e SITENAME=demo -e OMD_HEALTH_STRICT=on -e OMD_READY_TIMEOUT=180 \
  "$IMAGE"
podman exec omd-strict systemctl is-active omd-ready
```

An operator may disable `omd.service` to skip OMD and site checks on the next
boot: `systemctl disable omd.service`. A masked or failed unit is an error,
not an operator-disabled service. The installer enables the unit again on
reinstallation.

`OMD_READY_TIMEOUT` sets the watchdog deadline in whole seconds from 30 to
3600, default 120, measured from watchdog start. An empty or invalid value
fails before site or volume changes. A transient systemd backstop exceeds the
deadline. A required-unit failure or persistent strict status error exits 1;
a startup or probe timeout exits 2. A hung watchdog is a separate systemd
failure. Successful readiness remains cached, so a later service failure does
not terminate the container. The probe records a fatal reason and attempts a
bounded copy to the container log before failure.
The watchdog records the fatal decision before shutdown. Other services may
still delay the container's exit while systemd stops them.

`STOPSIGNAL SIGRTMIN+3` asks systemd to stop services in order. See
[Manage services](#manage-services) for normal stop outcomes.

### How tmpfs works

The optional **OMD site tmpfs** is mounted by OMD itself. During site
registration, the bootstrap adds OMD's canonical entry to `/etc/fstab`:

```fstab
tmpfs /opt/omd/sites/<site>/tmp tmpfs noauto,user,mode=755,uid=<site>,gid=<site> 0 0
```

The real `/opt/omd` path is used because `/omd` is a symlink. `noauto`
leaves mounting to OMD; `user` and the site uid/gid allow its site-user
mounting path. With stored `TMPFS=on`, OMD mounts and populates `tmp/`
during site start. Registration recreates the fstab entry in a replacement
container, so the site's stored setting works again without repeating the
initial environment override. Only temporary data disappears; the rest of
the mounted site remains durable.

OMD normally defaults TMPFS off in containers. Privileged Podman testing
confirmed it can be enabled on these images. A separate runtime
`--tmpfs /scratch:...` mount is created by Podman/Docker instead and has no
connection to OMD's setting. Mount permissions depend on the host and user
namespace; consult the [verification records](verify/results.md) for the
executed cases.

### Publication and verification

#### How images are published

Each image is a rocky and a debian pair, built for amd64 and arm64. `master`
is the only branch. An OMD image is named by the exact package version it
contains: `X.YY` (stable) or `X.YY.YYYYMMDD` (testing, with the datestamp).

**Triggers and workflows**

```mermaid
flowchart LR
    push["push branch / pull request"] --> ci["ci.yml"]
    manual_ci["manual run"] --> ci
    ci --> nothing["nothing published<br/>(test build only)"]

    basetag["push tag base-YYYY.MM.N"] --> base["base-release.yml"]
    base --> baseimg["BASE image"]

    webhook["OMD pipeline webhook<br/>omd_version, optional os"] --> publish["publish.yml"]
    manual_pub["manual run<br/>omd_version, optional os"] --> publish
    publish --> omdimg["OMD image<br/>built from the head of master"]

    reltag["push tag vX.YY or vX.YY.YYYYMMDD<br/>on a commit of master"] --> release["release.yml"]
    manual_rel["manual run, version without v"] --> release
    release --> relimg["OMD image<br/>built from the tagged commit"]
```

**How an image is built**

```mermaid
flowchart TB
    os["Upstream OS image<br/>(always pulled fresh)"] --> basestage
    commit["git commit<br/>(head of master or the tagged commit)"] --> basestage
    basestage["Dockerfile stage 'base'<br/>OS + systemd + tools"] --> baseimg["BASE image<br/>:2026.12.1<br/>:latest (only if newest)"]
    basestage -- "same checkout,<br/>not the published base" --> omdstage
    pkg["OMD package version<br/>5.80 or 5.81.20261126"] --> omdstage
    omdstage["Dockerfile stage 'omd'<br/>base + omd-version-labs-edition"] --> omdimg["OMD image<br/>(tags: next diagram)"]
```

Every image is built once per architecture and distribution, then the two
architectures are joined into one multi-architecture tag.

**Which tags an OMD image gets**

```mermaid
flowchart LR
    t1["push tag base-2026.12.1"] --> c1["commit of the tag"] --> b1[":2026.12.1"]
    c1 --> b2[":latest<br/>only if this release is newer"]

    v1["omd_version 5.81.20261126<br/>(testing)"] --> tt[":5.81.20261126 (write-once)"]
    v1 --> tn[":testing<br/>aliases :nightly and :latest"]
    v2["omd_version 5.80<br/>(stable)"] --> ts[":5.80 (never rewritten)"]
    v2 --> tst[":stable"]
    v3["push tag v5.80 or v5.81.20261126<br/>on a commit of master"] -- "same tags as omd_version,<br/>built from the tagged commit" --> v1
    v3 -- "same tags as omd_version,<br/>built from the tagged commit" --> v2
```

Images are published to **GHCR** under
`ghcr.io/consol-monitoring/omd-labs-systemd-vm-forge/`, using
`omd-labs-systemd-vm-{rocky,debian}` and
`omd-labs-systemd-vm-base-{rocky,debian}`. Each index covers amd64 and
arm64; architecture artifacts have `-amd64` and `-arm64` suffixes.

An operator publishes a base release by pushing a tag such as
`base-2026.12.1`, typically roughly monthly or sooner when needed. The tag
must have a four-digit year, two-digit month, and positive sequence. It
publishes immutable base `:2026.12.1`; base `:latest` moves only to a
numerically newer release. Existing release artifacts are never overwritten.
The dated indexes and `:latest` are written only after all four builds
(both distros, both architectures) succeed, so one failed build holds back
both distros. To recover, use "Re-run failed jobs" on that same workflow run:
it rebuilds only the failed architecture from the same commit and then
publishes the indexes. Pushing the tag again, or re-running the whole run,
finds the already pushed architecture tags and stops as a partial release,
which needs manual registry resolution. If
existing `:latest` metadata cannot identify its release, publication stops
until an operator resolves it. Each build pulls the current upstream OS
image, so rebuilding later from the same commit is not necessarily identical.

For OMD images the OMD build pipeline calls the webhook with the exact package
version it just published, for example `5.81.20261126` (testing) or `5.80`
(stable), and optionally `os` (`rocky` or `debian`; empty builds both). That
string selects the package to install and names the image. A testing version
publishes `:5.81.20261126`, `:testing` and its aliases `:nightly` and
`:latest`; a stable version publishes `:5.80` and `:stable`. The channel tags
follow every build of their kind, whatever its version. A testing version tag
is written once: building the same version again moves `:testing` and its
aliases but keeps the dated tag. Channel words such as `master`, `latest`,
`nightly`, `testing` or `stable`, and a leading `v`, are rejected as versions.
A webhook or manual run builds from the head of the `master` branch when the
run starts. A Git tag `v<version>` on a commit of `master` (for example
`v5.80`) builds that version from the tagged commit, with the tag without the
`v` as image tag. The first publication of a version wins: a release that
already exists completely is not rebuilt and changes nothing, and a
partial one (an architecture tag without an index, or an index lacking an
architecture) fails closed and needs manual registry resolution.

All OMD publications share one queue, separate from the base queue.
GitHub allows up to 100 pending runs in the queue and cancels additional
requests. Inspect cancelled runs and dispatch them again. Running builds are
not cancelled. Record anything requiring manual resolution in the rollout
checklist.

The OMD image is built from the base stage in the same checkout; refreshing a
published base does not change existing OMD images. Branch and pull-request
builds do not publish or run the runtime verification suite.

#### Registry cleanup

Rebuilding a version, or a failed run, leaves untagged image versions behind.
The `registry-cleanup.yml` workflow deletes a version only if it is untagged,
nothing tagged or younger references it, and it is at least 7 days old. Most
untagged versions are the amd64 and arm64 images of tagged releases and stay.
It handles only the four packages named above. If anything in a package looks
unexpected (a failed request, an attestation, an incomplete index), nothing
(further) is deleted there and the run fails.

A manual run only reports; read the report in the run summary before deleting:

```bash
gh workflow run registry-cleanup.yml
```

The same run with deletion, from the `master` branch only:

```bash
gh workflow run registry-cleanup.yml -f delete=true
```

- **Pinned digests:** a superseded build can be deleted once it is 7 days old,
  even if it lost its channel tag just now. Pin a dated, release or base tag.
- **Queues:** cleanup waits for publications of the same family and they wait
  for it. A request cancelled because a queue is full must be dispatched again.
- **Do not re-tag untagged digests by hand while a cleanup deletes.** The
  registry has no conditional delete, so a reference created from outside the
  queues in that moment can end up broken until the version is restored.
- **Restore** is possible for 30 days: open the package on GitHub, then
  "Package settings", "View and manage all versions", select the "Deleted" view
  and choose "Restore". Restore a deleted index together with its two images.

See the [publication rollout checklist](verify/publication-rollout.md) for live verification.

Runtime scenarios and [runner guidance](verify/README.md) live in [verify/](verify/),
with executed results and limitations in [verify/results.md](verify/results.md). The documented
local quickstart, SSH, site tmpfs, and volume reuse have Podman execution
records; those records do not establish Docker parity or universal
all OMD version changes.
