#!/bin/bash
# Validate an OMD publication request and derive what to build.
# In:  VERSION  exact package version: X.YY (stable) or X.YY.YYYYMMDD (testing)
#      OS       optional: rocky or debian; empty means both
# Out (to $GITHUB_OUTPUT): version, kind (stable|testing), os_list (JSON array)
set -euo pipefail

version=${VERSION:-}
os=${OS:-}

if [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]]; then
  kind=stable
elif [[ "$version" =~ ^[0-9]+\.[0-9]+\.([0-9]{4})([0-9]{2})([0-9]{2})$ ]]; then
  kind=testing
  date="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}"
  if [ "$(date -u -d "$date" +%F 2>/dev/null || true)" != "$date" ]; then
    echo "::error::Invalid OMD version '$version': $date is not a calendar date"; exit 1
  fi
else
  echo "::error::Invalid OMD version '$version'; expected X.YY (stable) or X.YY.YYYYMMDD (testing), digits and dots only"; exit 1
fi

case "$os" in
  '')     os_list='["rocky","debian"]' ;;
  rocky)  os_list='["rocky"]' ;;
  debian) os_list='["debian"]' ;;
  *) echo "::error::Invalid os '$os'; expected rocky, debian or empty"; exit 1 ;;
esac

{
  echo "version=$version"
  echo "kind=$kind"
  echo "os_list=$os_list"
} >> "$GITHUB_OUTPUT"
