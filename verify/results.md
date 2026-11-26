# Current verification results

2026-11-26, Podman on amd64; base and OMD images built with `OMD_VERSION=master`, tag `simplify-finish`. Scenarios ran sequentially. Raw reports are local ignored files, not a durable archive.

| Scenario | Rocky | Debian |
|---|---|---|
| S1 | [PASS](out/simplify-finish-s1-rocky.md) | [PASS](out/simplify-finish-s1-debian.md) |
| S2 | [PASS](out/simplify-finish-s2-rocky.md) | [PASS](out/simplify-finish-s2-debian.md) |
| S3 | [PASS](out/simplify-finish-s3-rocky.md) | [PASS](out/simplify-finish-s3-debian.md) |
| S3B | [PASS](out/simplify-finish-s3b-rocky.md) | [PASS](out/simplify-finish-s3b-debian.md) |
| S4 | [PASS](out/simplify-finish-s4-rocky.md) | [PASS](out/simplify-finish-s4-debian.md) |
| S5 | [PASS](out/simplify-finish-s5-rocky.md) | [PASS](out/simplify-finish-s5-debian.md) |
| S6 | [PASS](out/simplify-finish-s6-rocky.md) | [PASS](out/simplify-finish-s6-debian.md) |
| S7 | [PASS](out/simplify-finish-s7-rocky.md) | [PASS](out/simplify-finish-s7-debian.md) |
| S8 | [PASS](out/simplify-finish-s8-rocky.md) | [PASS](out/simplify-finish-s8-debian.md) |
| S10 | [PASS](out/simplify-finish-s10-rocky.md) | [PASS](out/simplify-finish-s10-debian.md) |
| S11A | [PASS](out/simplify-finish-s11a-rocky.md) | [PASS](out/simplify-finish-s11a-debian.md) |
| S11A-FAILFAST | [PASS](out/simplify-finish-s11a-failfast-rocky.md) | [PASS](out/simplify-finish-s11a-failfast-debian.md) |
| S11B | [PASS](out/simplify-finish-s11b-rocky.md) | [PASS](out/simplify-finish-s11b-debian.md) |
| S12 | [PASS](out/simplify-finish-s12-rocky.md) | [PASS](out/simplify-finish-s12-debian.md) |
| S9 parity | [PASS (both distros)](out/simplify-finish-s9.md) | [PASS (both distros)](out/simplify-finish-s9.md) |

Live install, restart, persistence, UI and credential checks passed on both distros. Docker, arm64 and an explicit current-project OMD version-change run remain unverified.
