#!/bin/bash
# Fail closed on partial OMD releases; no-op on complete ones.
set -euo pipefail
if [[ "$TAG" != v* ]]; then echo 'publish=true' >> "$GITHUB_OUTPUT"; exit 0; fi
token=$(curl -fsS -G -u "$GH_ACTOR:$GH_TOKEN" --data-urlencode 'service=ghcr.io' \
  --data-urlencode 'scope=repository:consol-monitoring/omd-labs-systemd-vm-forge/omd-labs-systemd-vm-rocky:pull' \
  --data-urlencode 'scope=repository:consol-monitoring/omd-labs-systemd-vm-forge/omd-labs-systemd-vm-debian:pull' https://ghcr.io/token | jq -er .token)
present=0
for os in rocky debian; do
  for suffix in -amd64 -arm64 ''; do
    code=$(curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" \
      -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json' \
      "https://ghcr.io/v2/consol-monitoring/omd-labs-systemd-vm-forge/omd-labs-systemd-vm-$os/manifests/$TAG$suffix")
    case "$code" in 200) present=$((present+1));; 404) ;; *) echo "::error::Registry check returned HTTP $code; refusing to publish"; exit 1;; esac
  done
done
if [ "$present" -eq 6 ]; then
  echo 'publish=false' >> "$GITHUB_OUTPUT"
  echo "::notice::Release $TAG already exists; no changes made"
elif [ "$present" -eq 0 ]; then
  echo 'publish=true' >> "$GITHUB_OUTPUT"
else
  echo "::error::Release $TAG is partial ($present of 6 artifacts exist); manually resolve registry artifacts before retrying"
  exit 1
fi
