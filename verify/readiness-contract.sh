#!/usr/bin/env bash
# Fast isolated regression for strict status classification at the deadline.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d /tmp/omd-readiness-contract.XXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
mkdir "$tmp/bin"
printf 'ssh.service\nomd.service\n' > "$tmp/units"
printf 'OMD_READY_TIMEOUT=4\nOMD_HEALTH_STRICT=on\nSITE_NAME=""\n' > "$tmp/env"
cat > "$tmp/bin/systemctl" <<'STUB'
#!/bin/sh
sleep 0.6
printf 'LoadState=loaded\nActiveState=active\nUnitFileState=enabled\n'
STUB
cat > "$tmp/bin/omd" <<'STUB'
#!/bin/sh
printf 'malformed\n'
exit 1
STUB
chmod 755 "$tmp/bin/systemctl" "$tmp/bin/omd"
TASK_TMP="$tmp" TASK_ROOT="$root" python3 - <<'PY'
import os
from pathlib import Path
p = Path(os.environ['TASK_TMP'])
s = (Path(os.environ['TASK_ROOT']) / 'scripts/omd-ready-check').read_text()
s = s.replace('/run/omd-labs.env', str(p / 'env')).replace('/etc/omd-labs/required-units', str(p / 'units'))
a = s.index('fatal() {')
b = s.index('# Parse the package', a)
s = s[:a] + 'fatal() { echo "FATAL $1 $2"; exit "$1"; }\n\n' + s[b:]
(p / 'check').write_text(s)
PY
rc=0
PATH="$tmp/bin:$PATH" bash "$tmp/check" > "$tmp/result" 2>&1 || rc=$?
cat "$tmp/result"
if [ "$rc" != 1 ] || ! grep -Fq 'FATAL 1 OMD status error: malformed OMD status' "$tmp/result"; then
    echo "FAIL: latest completed malformed status must remain exit 1 (got $rc)" >&2
    exit 1
fi
printf 'PASS: deadline preserves the latest completed status error\n'

# Exercise the watchdog's observable outcomes for representative bare reports.
cat > "$tmp/bin/systemctl" <<'STUB'
#!/bin/sh
printf 'LoadState=loaded\nActiveState=active\nUnitFileState=enabled\n'
STUB
cat > "$tmp/bin/omd" <<'STUB'
#!/bin/sh
case "$TEST_CASE" in
  healthy) printf '[alpha]\nnaemon 0\nOVERALL 0\n';;
  warning) printf 'warning on stderr\n' >&2; printf '[alpha]\nnaemon 0\nOVERALL 0\n';;
  unused) printf '[alpha]\nOVERALL 0\n';;
  zero) :;;
  empty_error) exit 1;;
  failed) printf '[alpha]\nnaemon 1\nOVERALL 0\n'; exit 2;;
  malformed) printf '[alpha]\nnaemon broken\n';;
  timed_out) exec sleep 10;;
  transient_error|transient_timeout)
    if [ ! -e "$COUNTER" ]; then
      : > "$COUNTER"
      if [ "$TEST_CASE" = transient_timeout ]; then exec sleep 10; fi
      echo malformed
      exit 1
    fi
    printf '[alpha]\nnaemon 0\nOVERALL 0\n';;
  *) exit 99;;
esac
STUB
chmod 755 "$tmp/bin/systemctl" "$tmp/bin/omd"
printf 'OMD_READY_TIMEOUT=2\nOMD_HEALTH_STRICT=on\nSITE_NAME=""\n' > "$tmp/env"
for test_case in healthy warning unused zero empty_error failed malformed timed_out; do
    rc=0
    TEST_CASE="$test_case" PATH="$tmp/bin:$PATH" bash "$tmp/check" > "$tmp/result" 2>&1 || rc=$?
    case "$test_case" in
        healthy|warning|unused|zero) expected=0;;
        empty_error|failed|malformed) expected=1;;
        timed_out) expected=2;;
    esac
    if [ "$rc" != "$expected" ]; then
        cat "$tmp/result" >&2
        printf 'FAIL: %s expected %s, got %s\n' "$test_case" "$expected" "$rc" >&2
        exit 1
    fi
    case "$test_case" in
        zero) grep -Fq 'checked zero sites' "$tmp/result" ;;
        failed) grep -Fq '[alpha]:naemon=1' "$tmp/result" ;;
        warning) grep -Fq 'warning on stderr' "$tmp/result" ;;
    esac
    printf 'PASS: %s exits %s\n' "$test_case" "$rc"
done
printf 'OMD_READY_TIMEOUT=12\nOMD_HEALTH_STRICT=on\nSITE_NAME=""\n' > "$tmp/env"
for test_case in transient_error transient_timeout; do
    rm -f "$tmp/counter"
    rc=0
    TEST_CASE="$test_case" COUNTER="$tmp/counter" PATH="$tmp/bin:$PATH" bash "$tmp/check" > "$tmp/result" 2>&1 || rc=$?
    if [ "$rc" != 0 ] || [ ! -e "$tmp/counter" ]; then
        cat "$tmp/result" >&2
        printf 'FAIL: %s did not recover (exit %s)\n' "$test_case" "$rc" >&2
        exit 1
    fi
    printf 'PASS: %s recovers after retry\n' "$test_case"
done
