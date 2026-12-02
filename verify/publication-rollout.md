# Image publication rollout

The new workflows must be merged before dispatch. Run the local checks with
`python3 -m unittest discover -s tests -p 'test_*.py'` and validate workflow
syntax with `actionlint` when available. Actionlint 1.7.12 does not yet
recognize GitHub's `concurrency.queue` key; its queue-key diagnostics were
ignored after checking the GitHub workflow syntax documentation. Live registry checks require network
access, registry credentials, runners, and a deliberately selected new base
tag; they have not been performed in this workspace.

1. Check both base `:latest` images carry a valid `org.opencontainers.image.version`
   label. If either does not, resolve its metadata manually before release.
   Select an unused `base-YYYY.MM.N` tag and push it at the intended commit.
2. Dispatch `publish.yml` with `omd_version=master` and then with
   `omd_version=latest`. Check all runs and re-dispatch cancelled requests
   after inspecting them. GitHub allows 100 pending runs per queue.
3. For each of rocky and debian, inspect the base dated and `latest` indexes,
   plus OMD `nightly`, `latest`, and `stable` indexes with
   `docker buildx imagetools inspect`. Confirm linux/amd64 and linux/arm64 are
   present and that the OMD `nightly` and `latest` digests match.
4. Pull each architecture explicitly, inspect the
   `org.opencontainers.image.revision` and base release version labels, and
   compare revisions with the commit recorded in each run. Run `cat
   /etc/os-release` inside each image. Query `rpm -qa | grep '^omd'` on Rocky
   or `dpkg -l | grep '^ii  *omd'` on Debian; verify the daily and stable
   packages match their requested channels.
5. Check every architecture and final index of any versioned OMD release
   before retrying. An incomplete release must be resolved manually; do not
   automatically replace or reconstruct its artifacts.
6. Inventory obsolete base tags. Remove a tag only if the registry operation
   preserves every retained tag and artifact; otherwise record the tag and
   resolve it manually. Verify the dated and `latest` tags remain intact.

## Results (2026-12-01)

Workflows merged at `c5c5ffb` and run live with a token carrying `read:packages`
and `delete:packages`.

- Obsolete base tags removed: `nightly`, `latest`, `v5.80` and their `-amd64` /
  `-arm64` variants, 9 versions per distro (18 total). OMD packages and
  untagged versions were left untouched.
- Base tag `base-2026.12.1` published for rocky and debian: `:2026.12.1`,
  `:latest` and both architecture tags exist.
- `publish.yml` dispatched with `master` and with `latest`; both succeeded.
  OMD `:nightly` and `:latest` share one digest per distro; `:stable` is a
  separate image.
- amd64 inspected for all four OMD images: the revision label equals `c5c5ffb`,
  OS is Rocky 10.3 / Debian 13, and the installed package matches the channel
  (daily `5.81.20261201` for nightly, `5.80` for stable).
- arm64 run on a Raspberry Pi (`aarch64`): base and OMD images, both distros.

Not checked: the `org.opencontainers.image.version` label on the base images
(the guard reads it on the next base release), and the amd64/arm64 index digests
were not compared individually.

## Base release recovery

A failed base build skips the manifest job for both distros, so no dated index
or `:latest` is written. Recover with "Re-run failed jobs" on the same run (not
a new tag push or a full re-run, which would stop at the partial-release guard).
This is expected from GitHub's re-run semantics but has not been exercised
live; confirm it the first time a base build fails.
