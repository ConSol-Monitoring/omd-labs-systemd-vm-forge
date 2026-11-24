# Verification

## Running scenarios

Run from the repository root on a Linux host suitable for privileged systemd
containers. Use the same Podman user that owns the local test images. Podman is
the default runtime; `RUNTIME=docker` selects Docker's separate image store.

```bash
# The third argument is always the image tag; the fourth is an optional subitem.
bash verify/run.sh s6 rocky harness-foundation d
bash verify/run.sh s12 debian harness-foundation

# Reduced parity: S1 on both distros, sequentially.
S9_SCENARIOS=s1 bash verify/run.sh s9 rocky harness-foundation
```

Replace `harness-foundation` with the tag under test. The runner selects
`local/omd-labs-systemd-vm-<distro>:<tag>`; base scenarios also require the matching
`local/omd-labs-systemd-vm-base-<distro>:<tag>`. With no tag, the current branch is
used (`master` maps to `nightly`). S6 legacy adoption additionally requires the
retained `local/omd-labs-{rocky,debian}:baseline-red` images.

S9 defaults to S1–S8 (including S3b) on both distros. Its distro argument names the
request; it always runs both Rocky and Debian. Either child's failure fails parity.
Each child uses the ordinary scenario lock and cleanup. The parent holds no
scenario lock while waiting for children. Independent invocations can wait for the
lock, but their container work must never overlap. Do not bypass the lock or delete
its file while a runner is active.

The scenario lock opens without truncation. Only its owner refreshes the timestamp
after acquiring flock. Cleanup requires suite ownership labels and a start time
strictly older than that boundary; same-second and newer containers remain alone.

## Results

Each independent invocation defaults to a unique ignored `verify/out/run-*.md`
file. An S9 parent chooses and exports one file for all its children. Whole sections
are buffered and appended under a separate, short write lock so competing runs can
share an explicit file without interleaving section bodies:

```bash
mkdir -p verify/out
RESULTS_FILE="$PWD/verify/out/parity.md" S9_SCENARIOS=s1 \
  bash verify/run.sh s9 rocky harness-foundation
```

For an override, create the destination directory first. The `.lock` sidecar belongs
to result appends, independently of scenario locking. Local ignored output is raw
evidence, not a durable archive or a passing matrix summary. Preserve identified
source/harness revisions, image IDs, platform and complete assertion outcomes when
retaining evidence. Historical tracked records remain in [results.md](results.md).

## Legacy fixture inputs

The current preflight uses these retained artifacts, described in the
[historical baseline](baseline.md):

- `local/omd-labs-rocky:baseline-red`:
  `sha256:aad817148d4765f55e56aedb0231b936f5ffa70a6f057461a5165c27fd2d0002`
- `local/omd-labs-debian:baseline-red`:
  `sha256:845d9e740a577e6c71573b144b731e9b8b620fffd3b62b583ab2c4719bb99527`

Check each tag with `podman image inspect -f '{{.Id}}' <image>`. These IDs identify
the retained historical image inputs. If they are unavailable, restore a retained
artifact or execute and verify a pinned historical reconstruction before accepting
legacy coverage.

The volume recipe is `fx_real_legacy_volume` in [fixtures.sh](fixtures.sh), recorded
at source revision `660baa59353958b39b09d871c31562998effcc30` (fixture-file SHA-256
`78ecb5402dbd747502ccc5f1507b1065d3de14704d91b79451bba47a0f48b4ad`). It runs
the retained image's OMD tools to create the site with explicit uid/gid, reset its
configuration, set the fixture web credential/admin mail and seed three persistent
sentinels. The preflight checks those values and the absence of bootstrap markers
in fresh volumes. S6 `e` and `e-inputs` then test adoption and input authority.

## Fault fixtures

Source patches must check the intended exact match count before editing. A missing
or duplicated anchor must fail the fixture build. Runtime assertions must also
prove that the injected body was reached; an exit code alone is insufficient.

- **S6 d-injected:** patches the exact `OMD_LABS_PRE_COMMIT_RECOVERY` comment.
  It asserts the recovery banner, reached sentinel, retained in-progress marker,
  absent completion marker and successful retry. It supplies no web password and
  does not require a credential-success notice.
- **S12 j/k:** patch the exact `OMD_LABS_PRE_COMMIT_FRESH` and
  `OMD_LABS_PRE_COMMIT_RECOVERY` comments. Each asserts its path banner, reached
  sentinel and successful credential notice before the injected failure, plus
  no password disclosure, no completion commit and successful retry. Keep the
  markers after the credential operation/notice and immediately before commit.
- **S12 l/m:** replace the installed version's real `set_admin_password` after
  checking that the tool exists and is executable. Durable site-home marks prove
  execution. These exercise the real credential failure and timeout handling;
  the pre-commit injections above exercise ordering and rollback.
- **S7 f1/f1b:** require exactly one `exec /sbin/init` line before inserting
  bounded children. Durable sentinels prove the early/late children were reached;
  retain the remaining-budget, fatal-reason and elapsed-time assertions.
- **S7 c/e/f2/f3/g:** replace complete executable helpers, with target-existence
  checks before replacement. The partial-start fixture records a verified live
  daemon; the real-probe taps preserve diagnostics and return codes; the hung
  dependency/probe fixtures leave durable sentinels. Keep the executable paths,
  syntax checks, real-probe observations and timeout assertions independent.
- **S7 d:** masks the distro edge unit while retaining the real readiness probe.
  Require exit 2, the probe's own deadline reason, at least 120 seconds between
  the recorded unit-start and fatal events, and container exit within 145 seconds.
  Use the original timestamps inside replayed journal lines; missing timing
  evidence fails the assertion. Boot overhead has no fixed minimum.

S7 builds from its separate fixture directory (`FIXDIR`), while S6/S12 use the
repository context. Inspect each context independently when changing ignore rules
or adding fixture inputs.
