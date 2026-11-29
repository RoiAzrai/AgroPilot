#!/usr/bin/env bash
# Proves the Python audit gate's threshold with report fixtures (not packages).
# The fixtures in fixtures/uv/ were written by the real uv 0.13.6 binary (see README.md).
# Each case: fixture, uv exit code, expected gate exit code, extra gate arguments.
set -uo pipefail
cd "$(dirname "$0")"

# 127.0.0.1:9 (discard) refuses connections: a lookup that cannot reach the API.
DEAD_API="--advisory-api http://127.0.0.1:9"

LOG=$(mktemp)
trap 'rm -f "$LOG"' EXIT
failures=0
check() {
  local fixture=$1 uv_rc=$2 want=$3 extra=${4:-} got
  python3 audit_gate.py "fixtures/uv/$fixture.json" --uv-exit-code "$uv_rc" $extra > "$LOG" 2>&1
  got=$?
  if [[ $got == "$want" ]]; then
    echo "ok    $fixture (uv exit $uv_rc${extra:+, $extra}) -> gate exit $got"
  else
    echo "FAIL  $fixture (uv exit $uv_rc${extra:+, $extra}) -> gate exit $got, expected $want"
    sed 's/^/      /' "$LOG"
    failures=$((failures + 1))
  fi
}

check critical           1 1                # one critical finding (and one high): fail
check high               1 0                # worst finding is high: pass
check cve-only-critical  1 1                # no GHSA id: looked up by CVE, critical: fail
check clean              0 0                # no findings: pass
check no-lookup-id       1 2                # nothing to look up: fail closed
check critical           1 2 "$DEAD_API"    # lookup fails: fail closed
check empty              1 2                # uv error with nothing on stdout (e.g. no uv.lock)
check empty              0 2                # empty report
check malformed          0 2                # not JSON
check clean              1 2                # exit 1 without findings is a uv error
check high               0 2                # exit 0 with findings does not add up
check clean              2 2                # uv crashed

if (( failures > 0 )); then
  echo "$failures self-test case(s) failed"
  exit 1
fi
echo "all self-test cases passed"
