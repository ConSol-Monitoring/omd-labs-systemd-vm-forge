# Current verification results

Green-field removal run, 2026-11-26, Podman on amd64. Full and matching base
images were built from the working tree using `OMD_VERSION=master` and tag
`greenfield`. Raw reports below are local ignored files; they are not a durable
archive. Scenarios ran sequentially through `verify/run.sh`.

| Scenario | Rocky | Debian |
|---|---|---|
| S1 | PASS (11): [report](out/greenfield-s1-rocky.md) | PASS (11): [report](out/greenfield-s1-debian.md) |
| S6 | PASS (100): [report](out/greenfield-s6-rocky.md) | PASS (100): [report](out/greenfield-s6-debian.md) |
| S8 | PASS (21): [report](out/greenfield-s8-rocky.md) | PASS (21): [report](out/greenfield-s8-debian.md) |
| S11b | PASS (6): [report](out/greenfield-s11b-rocky.md) | PASS (6): [report](out/greenfield-s11b-debian.md) |
| S12 | PASS (81): [report](out/greenfield-s12-rocky.md) | PASS (81): [report](out/greenfield-s12-debian.md) |

Docker, arm64 and an explicit current-project OMD version-change run were not
verified in this run. Older-image and markerless-volume migration is unsupported.
