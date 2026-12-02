#!/bin/bash
# Print the newest OMD testing version (X.YY.YYYYMMDD) that the labs.consol.de
# testing repository offers for one distribution and architecture.
# In: OS (rocky|debian), ARCH (amd64|arm64)
# The repository paths follow the OS versions of the Dockerfiles (rhel10,
# trixie); update them together with those.
set -euo pipefail

base=${REPO_BASE:-https://labs.consol.de/repo/testing}
case "$OS/$ARCH" in
  rocky/amd64)  url=$base/rhel10/x86_64/ ;;
  rocky/arm64)  url=$base/rhel10/aarch64/ ;;
  debian/amd64) url=$base/debian/dists/trixie/main/binary-amd64/Packages ;;
  debian/arm64) url=$base/debian/dists/trixie/main/binary-arm64/Packages ;;
  *) echo "::error::Unsupported OS/ARCH '$OS/$ARCH'" >&2; exit 1 ;;
esac

listing=$(curl -fsS --retry 3 --max-time 60 "$url")
version=$({ grep -oE 'omd-[0-9]+\.[0-9]+\.[0-9]{8}-labs-edition' <<<"$listing" || true; } \
  | sed -E 's/^omd-//; s/-labs-edition$//' | sort -uV | tail -n 1)
if [ -z "$version" ]; then
  echo "::error::No testing version found at $url" >&2
  exit 1
fi
echo "$version"
