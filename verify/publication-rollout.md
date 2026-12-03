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

## Version-addressed publication rollout

The OMD pipeline must send the exact package version, not a channel word, and
may send `os`. Merge the workflows first, then dispatch `publish.yml` manually:

1. `omd_version=<newest testing version, e.g. 5.81.20261202>`, `os` empty. Expect
   for rocky and debian: `:5.81.20261202`, `:testing`, `:nightly`, `:latest` with
   one digest; both architectures in the index; the label
   `org.opencontainers.image.version` equals the version and
   `org.opencontainers.image.revision` the head of `master` at run start.
2. The same version again with `os=rocky`: `:testing` and its aliases move to a
   new rocky image while `:5.81.20261202` keeps its first digest; debian is
   unchanged.
3. A stable `omd_version` such as `5.80`: `:5.80` and `:stable` share a digest,
   `:testing` and its aliases are unchanged. Repeating it builds nothing.
4. `omd_version=master`, `latest`, `nightly`, `testing`, `stable`, `v5.80` and an
   invalid date must all fail before any build.
5. Push a Git tag `v<version>` on a commit of `master` for an unused version and
   confirm the image is tagged without the `v` and built from the tagged commit.
6. Check `docker run --rm <image> cat /etc/os-release` and the installed
   `omd-<version>-labs-edition` package per distribution and architecture.

Results of the live run on 2026-12-02 (registry emptied beforehand):

- Base release `base-2026.12.1` by tag: `:2026.12.1`, `:latest` and the
  architecture tags for both distributions.
- Step 5 (tag `v5.80` on the head of `master`): after adding the missing
  `docker/setup-buildx-action` (the first run failed with "push-by-digest is
  currently not implemented for docker driver"), `:5.80` and `:stable` share one
  digest per distribution, no `:v5.80` exists, both architectures are in the
  index and the label revision is the tagged commit.
- Step 1, split by `os`: the webhook with `os=rocky` and then `os=debian` for
  `5.81.20261202` wrote `:5.81.20261202`, `:testing`, `:nightly` and `:latest`
  with one digest per distribution; `:stable` and `:5.80` stayed; each image's
  revision is the head of `master` when its run started.
- Steps 2 and 3 in effect: a repeated `publish.yml` dispatch of
  `5.81.20261202` without `os` built both distributions in one run;
  `:5.81.20261202` kept its first digest while `:testing`, `:nightly` and
  `:latest` moved to the new one. Repeating the complete release `5.80`
  through `release.yml` skipped build and manifest.
- Queue: a `release.yml` run dispatched while a `publish.yml` run was active
  stayed pending and ran afterwards.
- Step 6: `omd-5.81.20261202-labs-edition` is installed in the amd64 image of
  both distributions (`rpm -qa` on rocky, `dpkg -l` on debian) and the image
  label equals the version.

- Release source guard: pushing tag `v5.98` on a commit outside `master` failed
  the `meta` job at "Check that the tag is on master" with "Tag v5.98 is not on
  the master branch; refusing to publish"; `release` was skipped and no
  `5.98` image exists. The tag was deleted afterwards.

- arm64 on a Raspberry Pi (podman 5.4.2): `:testing` of both distributions
  pulls the arm64 child, `uname -m` is `aarch64`,
  `omd-5.81.20261202-labs-edition` is installed for arm64, and the labels give
  version `5.81.20261202`, revision `692223f`.

Not run live yet: step 4 (rejected selector words and invalid dates through the
workflow; covered by unit tests).

## Registry cleanup rollout

1. Dispatch `registry-cleanup.yml` without `delete`. Both jobs must succeed;
   review the candidates and the protected versions in the run summary.
2. Dispatch it while a publication runs: the job of that family stays pending
   until the publication ends.
3. When candidates are eligible, record the tags (below), pull them all (below),
   then dispatch with `delete=true`. The deleted versions must be the reviewed
   ones.
4. Record and pull again. Both records must be identical and every pull must
   succeed. A second `delete=true` run must succeed.
5. In the GitHub web UI restore one deleted index and its two images (package
   settings, "View and manage all versions", "Deleted", "Restore") and pull the
   index by digest for both architectures.
6. Add the weekly schedule. GitHub disables schedules in public repositories
   after 60 days without repository activity; re-enable the workflow in the
   Actions tab.

Record every tag with its digest and child digests (anonymous, read-only):

```bash
(
  root=consol-monitoring/omd-labs-systemd-vm-forge
  accept='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
  for p in rocky debian base-rocky base-debian; do
    repo=$root/omd-labs-systemd-vm-$p
    token=$(curl -fsS "https://ghcr.io/token?service=ghcr.io&scope=repository:$repo:pull" | jq -er .token) || { echo "FAIL token $p"; continue; }
    tags=$(curl -fsS -H "Authorization: Bearer $token" "https://ghcr.io/v2/$repo/tags/list?n=1000" | jq -er '.tags[]' | sort) || { echo "FAIL tags $p"; continue; }
    for t in $tags; do
      body=$(mktemp)
      if curl -fsS -o "$body" -H "Authorization: Bearer $token" -H "Accept: $accept" "https://ghcr.io/v2/$repo/manifests/$t"; then
        echo "$p:$t sha256:$(sha256sum "$body" | cut -d' ' -f1) $(jq -r '[.manifests[]? | "\(.platform.architecture)=\(.digest)"] | join(" ")' "$body")"
      else
        echo "FAIL $p:$t"
      fi
      rm -f "$body"
    done
  done
)
```

Pull every tag for its architectures into empty temporary Podman storage; the
last line must be `failed=0`:

```bash
(
  root=consol-monitoring/omd-labs-systemd-vm-forge
  store=$(mktemp -d /var/tmp/pull.XXXXXX) || exit
  failed=0
  for p in rocky debian base-rocky base-debian; do
    repo=$root/omd-labs-systemd-vm-$p
    tags=$(curl -fsS "https://ghcr.io/token?service=ghcr.io&scope=repository:$repo:pull" | jq -er .token |
      { read -r token; curl -fsS -H "Authorization: Bearer $token" "https://ghcr.io/v2/$repo/tags/list?n=1000"; } |
      jq -er '.tags[]') || { echo "FAIL listing $p"; failed=1; continue; }
    for t in $tags; do
      case $t in *-amd64) arches=amd64 ;; *-arm64) arches=arm64 ;; *) arches='amd64 arm64' ;; esac
      for a in $arches; do
        if podman --root "$store/root" --runroot "$store/run" pull -q --arch "$a" "ghcr.io/$repo:$t" >/dev/null; then
          echo "ok $p:$t $a"
        else
          echo "FAIL $p:$t $a"; failed=1
        fi
      done
    done
  done
  podman unshare rm -rf "$store"
  echo "failed=$failed"
)
```
