#!/bin/bash
# Refuse a release whose tag v<VERSION> is missing or not on the master branch.
# In: VERSION (bare, e.g. 5.80). Run inside a checkout that has fetched the
# tags and origin/master (fetch-depth: 0).
set -euo pipefail

tag="v${VERSION}"
if ! commit=$(git rev-parse --verify --quiet "refs/tags/${tag}^{commit}"); then
  echo "::error::Git tag ${tag} does not exist; a release is built from that tag" >&2
  exit 1
fi
if ! git rev-parse --verify --quiet refs/remotes/origin/master >/dev/null; then
  echo "::error::origin/master is not available; cannot check the tag source" >&2
  exit 1
fi
if ! git merge-base --is-ancestor "$commit" refs/remotes/origin/master; then
  echo "::error::Tag ${tag} (${commit:0:12}) is not on the master branch; refusing to publish" >&2
  exit 1
fi
echo "commit=$commit" >> "${GITHUB_OUTPUT:-/dev/null}"
