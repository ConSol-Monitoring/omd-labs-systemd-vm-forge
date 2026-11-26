# Installer repository refresh verification

Run 2026-11-24 with Podman 6.2.0 on x86_64. The older fixtures are pinned by
image ID, not mutable tag:

| Distro | Older base fixture | Fresh base candidate |
|---|---|---|
| Rocky 10 | `b5bd50b66ddbea4e4a0d428af95dbfe70bf900587bafc9fa33b7da0208ffac8a` | `cf140c0529bf98ae24f9f8aed8cb743b365c0a94e164444bede451db246b81a3` |
| Debian 13 | `2e553965a96d25477cf772260bb7d7a374313f3a04cf1cf9974ce7f82d315347` | `c152e547a4e3128fe39adfee02c28e955b55c14936d85d32030139d363c3cca4` |

On each image, controlled fixtures corrupted the selected channel before
calling the shipped installer. Rocky changed the active `.repo` base URL and
`gpgkey` URL; Debian changed the selected source list and replaced the
year-stamped key file with invalid content. Package-manager wrappers checked
that the repo definition/key had been refreshed before the first update call,
then checked the package name at the install call and stopped before package
resolution. All six selector cases passed for each distro and each base age:

| Selector | Channel | Package |
|---|---|---|
| `latest` | stable | `omd-labs-edition` |
| `master` | testing | `omd-labs-edition-daily` |
| `5.80` | stable | `omd-5.80-labs-edition` |

Rocky's repo RPM marks the `.repo` file `%config(noreplace)`. Reinstalling the
same RPM preserves local edits, so the installer now downloads the selected
repo RPM first, removes only that channel's active definition, and reinstalls
the RPM before `yum -y update` and `yum -y install`. Debian continues to
download the existing year-stamped key and rewrite only the selected list using
the base image's matching `[signed-by=<key path>]` form. On Rocky, the refreshed
`gpgkey` is a URL reference; this does not claim to rotate arbitrary imported
RPM keys.

Claude independently reproduced the Rocky `%config(noreplace)` behavior and
reviewed the fix in
[`debate/2026-11-24-installer-refresh/01-claude-rocky-refresh-review.md`](../debate/2026-11-24-installer-refresh/01-claude-rocky-refresh-review.md).
These controlled checks verify refresh ordering and selector mapping; they do
not replace full package installation tests recorded elsewhere.

## Post-install unit normalization

The observations in this section and the following packaging and README
sections describe the historical single-site baseline, not the current
vendor-service contract. Current service requirements are documented in
[units/README-units.md](../units/README-units.md).

The installer now removes the package-created all-sites enablement, enables
the `omd-site`/ready and distro base units, and verifies that the active
`/etc/systemd/system/omd.service` alias resolves to
`/usr/lib/systemd/system/omd-site.service`. It leaves the package-owned vendor
unit file untouched. The Dockerfile base stages retain their independent
no-OMD alias setup. S11b checks the site alias and the absence of the vendor
all-sites target link independently after running the installer.

Podman 6.2.0 validation on the fresh `simplify-2-2` base candidates passed:

| Check | Rocky | Debian |
|---|---:|---:|
| S11b derived installer build, site readiness/UI/status, clean stop | 6/6 | 6/6 |
| S8 unit-state and no-site lifecycle | 21/21 | 21/21 |
| S11a OMD-less base smoke | 9/9 | 9/9 |

S11b derived image IDs: Rocky
`3e9bc18e618d5302afb773d57d84f9ab641e843bd5e9b9c5a69403c0b2f3d4a3`, Debian
`989362fa390e797b6164186f81dcb5a3dafc029476c27887dd0a1652c0af3d6`. The raw
sections are in ignored local files under `verify/out/` for this run. S8
observed `omd.service` as an alias whose canonical fragment is `omd-site`;
the vendor all-sites enablement is absent while the vendor file remains
package-owned.

## Unit-file packaging

Both Dockerfiles now copy `units/*.service`; both full-image builds completed
from filtered context `/tmp/task3-3-context.TEzT96` (49 files, exactly two
unit service files, no README in the context). The resulting full OMD image
IDs are Rocky `b853cccd27e8a8854693ba4bb4e4e5437123979dabcc67f4208c4b7292c4a2cd`
and Debian `317124b7eb7f5f9d55376108a53213cb640eeb52699e346c1eadadfefb5d58dd`.
The paired base-stage IDs are Rocky
`d0edb539a0957279d8044b31af42d192a5551f52dba879dfc673807076348f3b` and Debian
`39ac9c14e90e1887271236b31ec55450fbdb9322cfde3ebb4f44512a9a6c8d5c`.

In both full images, `omd-site.service` and `omd-ready.service` are present,
`README-units.md` is absent, the `omd.service` alias resolves to the canonical
site unit, and the `omd-site` wants link exists with no vendor `omd.service`
wants link. S8 passed 21/21 on each full image; S11a passed 9/9 on each paired
base image. The full-image Env, Cmd, StopSignal, exposed ports and platform
match the phase-1 baseline values exactly. Raw scenario sections remain in
ignored local `verify/out/` files.

## README installer examples

README's full-image build commands use both current Dockerfiles with
`OMD_VERSION=master`; both produced the `task3-3` images above. S8 then booted
a named site on each image, verified readiness, UI and OMD status, and stopped
cleanly (21/21 assertions per distro). The custom derived-image example runs
the same `install_omd.sh` entry point used by S11b; that build-and-boot flow
passed on both fresh bases earlier in this task. The live-base instructions
now call `/root/install_omd.sh`, explicitly reload the already-running
systemd manager, then manually create/start/stop the site. Daemon reload stays
outside the installer.

## Build-context audit

The root `.dockerignore` now excludes `.aws/`, `*.private-key.pem`,
`GitHubApp.txt`, `omd-qs-data/`, `site/`, repository/agent planning output and
`verify/out/`. A synthetic context containing dummy marker files for each
pattern built successfully and its `COPY`/`RUN` assertions confirmed none of
the markers entered the image; no real credential contents were opened.

Both Rocky and Debian full-image builds completed from the repository root
after the ignore change (`task3-5`, OMD_VERSION=master); their image IDs match
the task 3.3 builds because the filtered files do not affect the image. Both
S11b derived installer builds passed 6/6, including the `ADD
./scripts/install_omd.sh` input. S6 d-injected and S12 completed on both
distros, including their nested root-context builds.

S7 uses a separate context rooted under `$FIXDIR`, where the root
`.dockerignore` cannot apply. `injection_build` now creates a private temporary
context for each case, copies only the Dockerfile and basenames named by its
`ADD` directives, and checks the names-only context manifest before building.
The Rocky S7 run passed 43/43. Debian S7 reached and completed its injected
build cases, so each separate-context manifest and build succeeded; the run
was red for runtime assertions (including an intermittent f3 log observation
and a g/baseline container that did not exit before the harness bound). The
raw run is `verify/out/run-20261124T132657Z-E5Dccp.md`; Claude's read-only
analysis is in
[`debate/2026-11-24-s7-followup/01-claude-s7-followup-review.md`](../debate/2026-11-24-s7-followup/01-claude-s7-followup-review.md).
