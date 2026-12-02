#!/bin/bash
# Print the `--tag` arguments for one distribution's multi-architecture index.
# In: KIND (stable|testing), VERSION, IMAGE (registry path without tag)
# A testing publication moves :testing and its aliases :nightly and :latest and
# adds the dated version tag only when it does not exist yet (write-once).
# A stable publication writes the version tag and moves :stable.
set -euo pipefail

case "$KIND" in
  testing)
    tags=("$IMAGE:testing" "$IMAGE:nightly" "$IMAGE:latest")
    if out=$(docker buildx imagetools inspect "$IMAGE:$VERSION" 2>&1); then
      echo "::notice::Dated tag $VERSION already exists; keeping it" >&2
    elif grep -qi 'not found' <<<"$out"; then
      tags=("$IMAGE:$VERSION" "${tags[@]}")
    else
      echo "::error::Registry check for $IMAGE:$VERSION failed: $out" >&2; exit 1
    fi ;;
  stable) tags=("$IMAGE:$VERSION" "$IMAGE:stable") ;;
  *) echo "::error::Unknown kind '$KIND'" >&2; exit 1 ;;
esac
for t in "${tags[@]}"; do printf -- '--tag %s\n' "$t"; done
