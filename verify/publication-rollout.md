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

Pending live work: dispatches, registry digest and package inspection, and
obsolete base tag inventory and removal. The sandbox could not resolve GitHub; outside it, GitHub authentication succeeded
but package inventory returned HTTP 403 because the token lacks `read:packages`.
No registry deletion has been attempted. The new workflows also must be merged
before dispatch, so live verification has not yet been run.
