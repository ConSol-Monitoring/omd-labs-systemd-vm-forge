#!/bin/bash
# Report per distribution whether a stable release exists in the registry.
# In:  VERSION, OS_LIST (JSON array), GH_ACTOR, GH_TOKEN
# Out (to $GITHUB_OUTPUT): build_os (JSON array of distributions to build)
# A release is complete when its index tag exists and references both
# architectures. An architecture tag without an index, or an index lacking an
# architecture, is incomplete and fails closed for manual resolution.
set -euo pipefail

root=consol-monitoring/omd-labs-systemd-vm-forge
accept='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'

oses=$(jq -r '.[]' <<<"$OS_LIST")
scopes=()
for os in $oses; do scopes+=(--data-urlencode "scope=repository:$root/omd-labs-systemd-vm-$os:pull"); done
token=$(curl -fsS -G -u "$GH_ACTOR:$GH_TOKEN" --data-urlencode 'service=ghcr.io' "${scopes[@]}" https://ghcr.io/token | jq -er .token)

body=$(mktemp)
trap 'rm -f "$body"' EXIT
fetch() { # tag -> http code, body in $body
  curl -sS -o "$body" -w '%{http_code}' -H "Authorization: Bearer $token" -H "Accept: $accept" \
    "https://ghcr.io/v2/$root/omd-labs-systemd-vm-$os/manifests/$1"
}

build=()
for os in $oses; do
  code=$(fetch "$VERSION")
  case "$code" in
    200)
      if jq -e '[.manifests[]?.platform.architecture] | (index("amd64") != null and index("arm64") != null)' "$body" >/dev/null; then
        echo "::notice::Release $VERSION already exists for $os; nothing to build"
      else
        echo "::error::Release $VERSION for $os has an index lacking an architecture; manually resolve registry artifacts before retrying"; exit 1
      fi ;;
    404)
      for arch in amd64 arm64; do
        c=$(fetch "$VERSION-$arch")
        case "$c" in
          200) echo "::error::Release $VERSION for $os has an architecture tag but no index; manually resolve registry artifacts before retrying"; exit 1 ;;
          404) ;;
          *) echo "::error::Registry check returned HTTP $c; refusing to publish"; exit 1 ;;
        esac
      done
      build+=("$os") ;;
    *) echo "::error::Registry check returned HTTP $code; refusing to publish"; exit 1 ;;
  esac
done

printf 'build_os=%s\n' "$(printf '%s\n' "${build[@]:-}" | jq -R . | jq -sc 'map(select(length>0))')" >> "$GITHUB_OUTPUT"
