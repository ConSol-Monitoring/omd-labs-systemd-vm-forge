# Internals: systemd, a site, and tmpfs inside a container

This document is for Linux people who look at these images and ask:
*"systemd as PID 1? A tmpfs mounted by an unprivileged site user? A site
that survives `podman rm`? How?"*

Nothing here is magic. It is a handful of ordinary Unix mechanisms put in
the right order. Three scripts do the work:

| Script | Runs as | Lifetime | Job |
|---|---|---|---|
| [`omd-labs-entry`](scripts/omd-labs-entry) | PID 1 (before systemd) | seconds, then `exec`s systemd | validate, create or restore the site, hand over to init |
| [`omd-labs-forwarder`](scripts/omd-labs-forwarder) | orphan, reparented to systemd | whole container life | keep the container log alive |
| [`omd-ready-check`](scripts/omd-ready-check) | systemd oneshot `omd-ready.service` | until ready or failed | decide "ready" or kill the container with an exit code |

All observations below were made with rootless Podman on the Rocky image
(`--privileged --systemd=always`), unless stated otherwise.

```
 podman run ... IMAGE
        |
        v
 PID 1: omd-labs-entry  ---------------------------------------------+
        | checks: root? cgroup writable? settings valid?             |
        | SITENAME set -> create / resume / recover the site         |
        | (useradd, omd create --reuse, omd config set, markers)     |
        | write /run/omd-labs.env                                    |
        | spawn omd-labs-forwarder &   (inherits fd 1 = log pipe) ---+--> podman logs
        |                                                            |
        | exec /sbin/init        (same PID 1, new program)           |
        v                                                            |
 PID 1: systemd                                                      |
        +-- sshd, crond, httpd                                       |
        +-- omd.service        (vendor unit: omd start = all sites)  |
        +-- omd-ready.service  (omd-ready-check; FailureAction=exit) |
        +-- journald  <---- journalctl -f (the forwarder) -----------+
```

---

## 1. The systemd trick

### 1.1 It really is just `exec /sbin/init`

The image's `CMD` is `/usr/local/bin/omd-labs-entry`. The container runtime
starts it as PID 1 in a fresh PID namespace. The last line of the script is:

```bash
exec /sbin/init
```

`exec` replaces the program image but keeps the process, so systemd starts
**as PID 1**. That is the only thing systemd insists on: when its PID is
1, it acts as the *system* manager (otherwise it would run as a user
manager or refuse). Inside the running container:

```
$ podman exec ix-probe ps -o pid,ppid,cmd -p 1
    PID    PPID CMD
      1       0 /sbin/init
```

There is no supervisor, no `tini`, no `dumb-init`. systemd reaps zombies,
handles signals and owns the container lifetime. When PID 1 exits, the
container stops, and its exit code is the container's exit code.

Everything the entry does *before* the `exec` happens without systemd,
without D-Bus and without journald, which is the point of section 2.

### 1.2 What systemd needs from its environment

systemd as PID 1 expects a few things that a default container does not
provide:

1. **A writable cgroup v2 hierarchy.** systemd puts every unit into its own
   cgroup (`system.slice/sshd.service`, ...) and must be able to `mkdir`
   in `/sys/fs/cgroup`. A default container gets that file system
   read-only.
2. **tmpfs on `/run`, `/run/lock` and `/tmp`.** systemd and many units
   assume `/run` is a fresh tmpfs on every boot.
3. **Capabilities**, above all `CAP_SYS_ADMIN`: units with `PrivateTmp=`,
   `ProtectSystem=` and similar settings need mount namespaces and
   mounts, and OMD's site tmpfs needs the `mount(2)` syscall (section 3).
4. **A clean way to stop.** SIGTERM to the systemd system manager does not
   shut it down; it re-executes itself. The image therefore declares
   `STOPSIGNAL SIGRTMIN+3`, which systemd maps to `halt.target`: an ordered
   stop of all units, then PID 1 exits.

systemd also detects that it runs in a container and skips everything
that makes no sense there (udev, hardware, real ttys; the image also
disables `getty@tty1.service`):

```
$ podman exec ix-probe systemd-detect-virt -c
podman
```

### 1.3 Who provides what: `--systemd=always` vs. `--privileged`

Two run options cover the list above. Their contributions differ, and the
difference was measured with rootless Podman:

| Run options | Result |
|---|---|
| none | the entry refuses before init: `FATAL: /sys/fs/cgroup is not writable` |
| `--systemd=always` | systemd boots, sites start, readiness passes, **but** the OMD site tmpfs fails: `mount: /opt/omd/sites/np/tmp: permission denied` |
| `--privileged --systemd=always` | everything works, including the site tmpfs |

What `--systemd=always` does in Podman:

- mounts `/sys/fs/cgroup` read-write within the container's own cgroup
  namespace (PID 1 sees itself in `0::/init.scope`);
- mounts tmpfs on `/run`, `/run/lock` and `/tmp`;
- sets `container=...` in PID 1's environment for systemd's detection.

It must be forced (`always`, not the default `true`) because Podman's
automatic detection only triggers when the command is `init` or `systemd`.
Our command is a bootstrap script that becomes init later.

What `--privileged` adds is the full capability set and no seccomp or
device restrictions. The capability masks of PID 1 show the difference:

```
--privileged:            CapEff: 000001ffffffffff   (all capabilities)
--systemd=always only:   CapEff: 00000000800405fb   (default set, no CAP_SYS_ADMIN)
```

Without `CAP_SYS_ADMIN` systemd itself copes, but the site user's `mount`
of the tmpfs is denied. With **rootless** Podman, "privileged" means *all
capabilities inside the user namespace*, not root on the host: container
root is your host UID. You can see the mapping in the mount options, e.g.
`/run tmpfs ... uid=1000` (the host user who started Podman).

**Docker** has no `--systemd` switch. There `--privileged` provides the
writable cgroup and the capabilities, and the README adds
`--tmpfs /run --tmpfs /run/lock` to supply the remaining tmpfs mounts.
(Docker was not available on the host where this document was verified.)

### 1.4 The log problem, and the orphan that solves it

The container log (`podman logs`) is whatever PID 1 writes to its
stdout/stderr. The entry's output lands there. But once systemd runs, it
points its own stdio at `/dev/null` and logs to the journal instead:

```
/proc/1/fd/1    -> /dev/null            # systemd
/proc/1268/fd/1 -> pipe:[34428312]      # the forwarder: the container log pipe
```

So before `exec /sbin/init`, the entry starts `omd-labs-forwarder` in the
background, **without redirecting its stdout**. The forwarder inherits
fd 1, the container log pipe, and is the only process that keeps a
handle to it. When the entry's program image is replaced by systemd, the
forwarder becomes a child of systemd (`PPID 1`). It waits until journald
has written a boot journal and then runs:

```bash
exec journalctl -b -f -o short-iso --no-pager --lines=all
```

That puts the entire journal into `podman logs`. `--lines=all` matters:
plain `-f` replays only the last 10 lines and would lose the boot output.

The forwarder is a pure logger. If it dies, you lose log output and
nothing else.

### 1.5 An exit code from a systemd unit

A VM boots and keeps running whether its services are healthy or not. A
container should **fail** visibly when it cannot start. That is the job
of `omd-ready.service`:

```ini
[Unit]
FailureAction=exit
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/omd-ready-check
```

`omd-ready-check` polls `systemctl show` for every unit listed in
`/etc/omd-labs/required-units` (sshd, crond, httpd, and in the OMD image
`omd.service`). Optionally (`OMD_HEALTH_STRICT=on`) it also parses
`omd status --bare`. It ends in one of three ways:

- all required units are active → exit 0, and the unit stays `active`;
  this is what `systemctl is-active omd-ready` reports to scripts;
- a unit failed, is masked or cannot be loaded → exit 1;
- the deadline (`OMD_READY_TIMEOUT`, default 120 s) expires → exit 2.

`FailureAction=exit` tells the systemd manager to **exit** when this unit
fails, and the manager propagates the unit's exit status as its own. Since
the manager is PID 1, the container stops with exit code 1 or 2. A
transient drop-in, written by the entry into
`/run/systemd/system/omd-ready.service.d/deadline.conf`, sets
`TimeoutStartSec` to the deadline plus 60 s, so even a hung check cannot
keep the container half alive.

Before it exits, the check leaves evidence: `/var/log/omd-labs/fatal-reason`
(readable with `podman cp` after the container stopped) and the last
journal lines. Because the forwarder might not flush in time, the check
also opens **the forwarder's stdout directly** and writes into it:

```python
fd = os.open("/proc/%s/fd/1" % fwd_pid, os.O_WRONLY | os.O_NONBLOCK)
```

Opening `/proc/<pid>/fd/1` gives a new file descriptor for the same pipe,
so the failure reason lands in `podman logs` even if journald and the
forwarder are slow.

Once readiness has succeeded, the result stays cached
(`RemainAfterExit=yes`). A service that fails *later* does not kill the
container; you can `podman exec` in and debug it, as on a VM.

---

## 2. Creating an OMD site before systemd exists

### 2.1 Why before init and not in a unit

The entry creates or restores the site while it is still PID 1 and
systemd does not exist yet. This has three advantages:

- **Failure is simple.** Any error is `exit 1` from PID 1: the container
  stops with a reason in the log and in `/var/log/omd-labs/entry-fatal`.
  No services were started and nothing is half running.
- **The vendor unit stays untouched.** When systemd starts, the site
  already exists. The OMD package's own `omd.service` runs `omd start`,
  which starts every site with `AUTOSTART=on`. The project does not ship
  a site-specific unit.
- **`omd config set` only works on a stopped site.** Before init, the site
  is guaranteed not to be running.

The whole preparation has a 120-second budget. Every child process runs
under `timeout -k 1 <remaining budget>`, and its output goes to a file
instead of a `$(...)` pipe. A grandchild that ignores SIGTERM and holds
the pipe open could otherwise block the command substitution forever.

### 2.2 `omd create` does not need systemd

`omd create` copies the version's `skel/` into the site directory, sets
ownership, writes Apache include files to `/omd/apache/` and stores
`etc/omd/site.conf`. All of that is plain file work. The only step that
touches a service is "restart apache", which produces a harmless warning
before init. Apache is started by systemd moments later and picks up the
new include.

### 2.3 Why `--reuse`, and what it verifies

A plain `omd create` refuses to run here:

```python
def sitename_must_be_valid(name, reuse = False):
    if not reuse and site_exists(name):      # os.path.exists(site_dir)
        bail_out("Site '%s' already existing." % name)
```

With a volume mounted at `/omd/sites/<site>`, the site directory **always
exists**: it is the mount point. `omd create --reuse` is the variant
meant for "the user and the directory already exist; populate them".
In return, OMD checks that the account is set up correctly
(`user_verify()` in `omd.py`), and the entry prepares exactly these
conditions, one step each:

| `user_verify()` requires | entry step (`create_site`) |
|---|---|
| user `<site>` exists, home = `/omd/sites/<site>` | `useradd -u UID -g <site> -G omd -d /omd/sites/<site>` |
| primary group is named `<site>` | `groupadd -g GID <site>` |
| site user is a member of `omd` | `-G omd` |
| Apache user is a member of group `<site>` | `usermod -aG <site> apache` (`www-data` on Debian) |
| home dir owned by `<site>` **and group `omd`** | `chown <site>:omd /omd/sites/<site>` |
| home dir does not contain `version` yet | an empty volume |
| (`fstab_verify`) an fstab entry for the site tmpfs | `register_site_tmpfs` (section 3) |

`omd create` also resolves `realpath(<sitedir>/../../versions)` to find
the installed OMD versions. That is why the volume must be mounted exactly
at `/omd/sites/<site>`: `../../versions` then resolves into the image's
`/opt/omd/versions`. (`/omd` is a symlink to `/opt/omd`.)

### 2.4 Settings, password, and a commit point

After `omd create --reuse`, the entry applies initial settings from
`/etc/omd-labs/site-settings.conf` and `OMDCFG_<KEY>=value` environment
variables (environment wins). It calls `omd config set` as the site user
in dependency order: `GEARMAND_PORT` after `MOD_GEARMAN`, determined from
the hooks' `depends` sections. A hook that rejects a value may still
return 0, so every `set` is followed by `omd config show` and a
comparison. `OMD_ADMIN_PASSWORD`, if set, goes to `set_admin_password`.

Only then is the creation committed:

```
.omd-labs-site-identity      written first:  uid=1000 gid=1000
.omd-labs-init-inprogress    touched before the first account change
.omd-labs-init-complete      touched last; then inprogress is removed
```

If the container dies in between (OOM, `podman kill`, host crash), the
next start finds `inprogress` without `complete` and **recovers**: each
step is repeated idempotently, using the identity that was already
recorded. If `version` exists, the create had finished and `omd enable`
re-registers the site; otherwise `omd create --reuse` runs again.

---

## 3. How the OMD tmpfs works in a container

OMD can put the site's `tmp/` on a tmpfs (`TMPFS=on`), which saves disk
I/O for status files, spool and check results. It is mounted by OMD
itself, by the site user, through the classic Unix "user mount":

```fstab
tmpfs  /opt/omd/sites/ix/tmp tmpfs noauto,user,mode=755,uid=ix,gid=ix 0 0
```

```python
# omd.py prepare_and_populate_tmpfs(), during `omd start` as the site user
if g_site_conf["TMPFS"] == "on":
    os.system("mount '%s'" % tmp)
```

- `mount` is setuid root. Called by a non-root user with only a path, it
  looks the path up in `/etc/fstab` and mounts it only if the entry carries
  the **`user`** option. That's why the entry must write this line.
- **`noauto`** keeps the entry out of boot: `mount -a` and systemd's
  fstab generator ignore it. Only OMD mounts it, at site start, and only
  when the site's `TMPFS` setting is on. A `mount -a` therefore does
  nothing.
- The path is the **real** path `/opt/omd/...`, because `/proc/mounts`
  shows physical paths and OMD compares against them.
- The setuid binary still needs the `mount(2)` syscall to succeed, which
  requires `CAP_SYS_ADMIN` in the container. Without `--privileged`, it
  fails with `permission denied` (table in 1.3).

OMD's own `TMPFS` hook explains why the setting is off by default here:

```bash
# mounts won't work inside containers, so disable by default
if /usr/bin/systemd-detect-virt --container >/dev/null 2>&1; then
    DEFAULT="off"
fi
```

In this image, mounts *do* work, so you can enable it: at creation time
with `-e OMDCFG_TMPFS=on`, or later with
`omd stop <site>; omd config <site> set TMPFS on; omd start <site>`.

```
$ podman exec ix-probe findmnt -no TARGET,FSTYPE,OPTIONS -M /opt/omd/sites/ix/tmp
/opt/omd/sites/ix/tmp tmpfs rw,nosuid,nodev,noexec,relatime,seclabel,mode=755,uid=525287,gid=525287,inode64
```

(The odd `uid=525287` is the site UID 1000 as the host kernel sees it
through rootless Podman's user namespace mapping.)

---

## 4. Persistence: the volume and the identity

### 4.1 What lives where

A site is not only its home directory. `omd create` also writes into the
system:

| Item | Location | Survives `podman rm` + new container? |
|---|---|---|
| site config, RRDs, logs, credentials, `version` symlink | `/omd/sites/<site>` (the **volume**) | yes |
| identity and lifecycle markers | `/omd/sites/<site>/.omd-labs-*` (the volume) | yes |
| user and group `<site>` | `/etc/passwd`, `/etc/group` (container layer) | **no** |
| Apache membership in group `<site>` | `/etc/group` (container layer) | **no** |
| tmpfs line | `/etc/fstab` (container layer) | **no** |
| Apache integration | `/omd/apache/<site>.conf`, `<site>.include` (container layer) | **no** |
| OMD versions | `/opt/omd/versions` (image) | replaced by the new image's |

`podman stop` + `podman start` keeps the container layer, so everything
is still there. `podman rm` + `podman run` (an image update, for example)
starts from a pristine image: the volume is intact, but the system knows
nothing about the site. A new container has to restore everything in the
"no" rows.

### 4.2 Why there is an identity file

All files in the volume are owned by a **numeric** UID/GID. The new
container must create the account with exactly those numbers, or the site
user cannot read its own files.

Why not take them from `stat` of the home directory? Because OMD itself
makes the home directory's group **`omd`**, not the site group:

```
$ stat -c '%U:%G %u:%g' /omd/sites/ix
ix:omd 1000:996
$ id ix
uid=1000(ix) gid=1000(ix) groups=1000(ix),996(omd)
```

The UID could be guessed from the directory, but the site's primary GID
can't. You'd have to sample files in the tree and hope. Instead the
entry writes the identity explicitly when it creates the site, before
anything else:

```
$ cat /omd/sites/ix/.omd-labs-site-identity
uid=1000 gid=1000
```

### 4.3 So how does `omd create` know which uid/gid to use?

It doesn't. **The entry decides, and `--reuse` makes OMD accept it.**

- **New site:** `alloc_identity` takes the first free UID and the first
  free GID in 1000..1005 (normally 1000/1000; the image has no other users
  there). The entry records the pair in the identity file, creates group
  and user with these numbers, and lets `omd create --reuse` adopt the
  existing account. Without `--reuse`, OMD would call `useradd` itself and
  let Linux choose a number.
- **Replaced container:** the entry reads the identity file, validates it
  (digits only, at most 60000, not taken by a different account or group),
  and recreates the same group, user, Apache membership, home ownership
  and fstab line. Then it runs **`omd enable <site>`**, which regenerates
  `/omd/apache/<site>.*`. The site's data is never rewritten.
- **Same container restarted:** the account is still in `/etc/passwd`. The
  entry only checks that its UID, primary GID and home match the identity
  file. A mismatch is fatal; the entry never re-labels the data to fit an
  account.

Restoring a site after container replacement (verified log):

```
omd-labs-entry: restoring registration from recorded identity (uid=1000 gid=1000)
omd-labs-entry: step: omd enable ix (bounded: 90s)
omd-labs-entry: registration restored for ix (uid=1000 gid=1000)
omd-labs-entry: resumed existing site ix
```

The site was created with `OMDCFG_TMPFS=on`; the replacement container
was started **without** it. The tmpfs was mounted again anyway: `TMPFS=on`
is stored in the site's own `site.conf` in the volume, and the restored
fstab line makes the user mount possible again.

### 4.4 Upgrades come free, almost

`/omd/sites/<site>/version` is a symlink to `../../versions/<X>`. If a new
image ships a different OMD version, that link dangles. Before
`omd enable`, the entry detects this and runs `yes | omd update <site>`,
OMD's own migration, which re-targets the link and merges the new
skeleton into the site. Container replacement with a newer image is
therefore an OMD upgrade. Test it on a copy first.

### 4.5 The volume state machine

Each start classifies `/omd/sites/<site>` before changing anything:

```
                     .omd-labs-init-complete?
                      yes |            | no
                          v            v
          +----------------+    .omd-labs-init-inprogress?
          | PERSISTED:     |     yes |          | no
          | restore account|         v          v
          | (or verify it),|  +-------------+  empty (identity file allowed)?
          | omd update if  |  | RECOVER:    |   yes |          | no
          | needed,        |  | redo steps  |       v          v
          | omd enable,    |  | idempotently|  +---------+  +-----------------+
          | stored config  |  | with stored |  | CREATE  |  | REFUSE: populated|
          | wins; inputs   |  | identity    |  | (sec. 2)|  | without markers  |
          | are ignored    |  +-------------+  +---------+  +-----------------+
          +----------------+

 A marker without an identity file  -> REFUSE (restore it from backup)
```

Settings and identity are validated **before** the first write on every
path, so a fatal start never leaves a modified volume behind. Only the
create path keeps a rollback list, and it removes only what this boot
created (fstab line, Apache registration, account), never data.

---

## 5. Where to look when something is off

| Question | Command |
|---|---|
| Why did the container exit before systemd? | `podman cp <ctr>:/var/log/omd-labs/entry-fatal -` |
| Why did readiness fail? | `podman cp <ctr>:/var/log/omd-labs/fatal-reason -` |
| What did the entry decide? | `podman logs <ctr> \| grep omd-labs-entry` |
| Values handed from the entry to systemd | `cat /run/omd-labs.env` |
| Is the container ready? | `systemctl is-active omd-ready` |
| Which units are required? | `cat /etc/omd-labs/required-units` |
| Is the site tmpfs mounted? | `findmnt -T /opt/omd/sites/<site>/tmp` |
| Which identity does the volume claim? | `cat /omd/sites/<site>/.omd-labs-site-identity` |
