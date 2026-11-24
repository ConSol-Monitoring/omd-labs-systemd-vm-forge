# Current verification baseline

This is the coherent post-1.1–1.6 baseline for OpenSpec change
`simplify-project-artifacts`. It records the working-tree implementation under
test; the source tree was not committed.

## Source and runtime identity

- Git revision: `660baa59353958b39b09d871c31562998effcc30` (`master`).
- Working-tree source/harness patch SHA-256:
  `80aa5b4c1e252aa9d992599bbf62076659de908362fee6c6a3de547a16d19707`.
- Runtime: Podman 6.2.0; host `x86_64`; image platform `linux/amd64`.
- OMD candidates:
  - Rocky: `local/omd-labs-systemd-vm-rocky:harness-foundation`, ID
    `e672d73d062056ccad0f5c667d08221c1bd5c62d7bd679a708e6e7497cd30f2c`.
  - Debian: `local/omd-labs-systemd-vm-debian:harness-foundation`, ID
    `3fd53ec20e52ff5d5bcb7b21ee2d72763d92da39be9a7e2c1e18b7dd6e8c97db`.
- Base candidates:
  - Rocky: `local/omd-labs-systemd-vm-base-rocky:nightly`, ID
    `b5bd50b66ddbea4e4a0d428af95dbfe70bf900587bafc9fa33b7da0208ffac8a`.
  - Debian: `local/omd-labs-systemd-vm-base-debian:nightly`, ID
    `2e553965a96d25477cf772260bb7d7a374313f3a04cf1cf9974ce7f82d315347`.
- Both base candidates' five runtime-helper hashes match current source except
  `omd-labs-entry`, which differs only by the two intended pre-commit marker
  comments. See `base-image-helper-check.txt` in the evidence directory.
- S11b derived images:
  - Rocky: ID `84cf9befb678bede56f945fa19796f3327fafd2f2943f6d64ad6d9da60ef0a88`.
  - Debian: ID `0677406868d55a13d6ae1da498b0bdf85a2060829441f7315db33b2dbc3f3f26`.

## Outcomes and assertion coverage

All recorded assertions passed; no scenario sections failed.

| Scenario | Rocky | Debian | Coverage |
|---|---:|---:|---|
| S1 | 11/11 | 11/11 | no-site boot, readiness, service control, SSH and clean stop |
| S2 | 16/16 | 16/16 | named-site creation, resume, volume and configuration |
| S3 | 8/8 | 8/8 | supplied site configuration and startup |
| S3b | 15/15 | 15/15 | fixture-key public-key login; malformed, empty and comment-only key rejection; no-key SSH refusal |
| S4 | 17/17 | 17/17 | five stop/restart cycles, persistence, ownership, replacement container |
| S5 | 11/11 | 11/11 | configuration file and site settings |
| S6 | 135/135 | 135/135 | a/b/c, d (including injected and recovery shapes), f, g1–g10, e and e-inputs |
| S7 | 43/43 | 43/43 | startup/readiness/shutdown fault cases, measured 120-second gate and full-pipe handling |
| S8 | 21/21 | 21/21 | units, aliases, enabled state and service lifecycle |
| S9 parity | 9/9 | 9/9 | each of S1–S8 had identical Rocky/Debian exit status |
| S10 | 16/16 | 16/16 | real Make start/startvol/stop plus bounded unprivileged failure |
| S11a | 9/9 | 9/9 | OMD-less base boot, services, repositories and alias |
| S11a-failfast | 5/5 | 5/5 | named OMD-missing failure, exit 1, no partial site |
| S11b | 6/6 | 6/6 | derived image install, site readiness/UI/status and clean stop |
| S12 | 87/87 | 87/87 | fresh/verbatim/empty credentials, stored-value precedence, recovery/adoption, pre-commit injections, real setter failure/timeout and retry |

S9 produced 18 child sections plus its parent section: **563 PASS assertions,
0 FAIL assertions**. Adding S10, S11a, S11a-failfast, S11b and S12 gives **809
PASS assertions, 0 FAIL assertions** across this baseline.

## Evidence

Full console logs, Markdown result sections, exit codes, image/runtime metadata,
source hashes and the exact source/harness patch are retained locally under
`/tmp/simplify-baseline-v2/`. Main records:

- S9 full matrix: `full-s9.log`, `full-s9-results.md`.
- S10: `s10-{rocky,debian}-{console.log,results.md,exit.txt}` and
  `s10-summary.md`.
- S11a and fail-fast: `base-results.md`, per-distro console and exit files.
- S11b: `s11b-results.md`, per-distro console and exit files.
- S12: `s12-results.md`, per-distro console and exit files.
- Runtime/base provenance: `runtime.txt`, `image-ids.txt`,
  `base-image-helper-check.txt`, `source-revision.txt`, `source-sha256.txt`,
  `source-and-harness.patch`.
- S11b and S12 were rerun from `safe-worktree`, a filtered copy that excluded
  local credential and runtime-data paths. Its relevant source hashes are in
  `safe-context-sha256.txt`.

The exact earlier S4 transient abort was not reproduced. The harness now
captures stop and inspect failures in the cycle assertion and removes only
stale suite-labeled containers, including stopped ones; focused controls and
both full S4 runs passed. The `statfs` message from wiping a not-yet-created
volume was harmless and did not affect test results.
