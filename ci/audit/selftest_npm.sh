#!/usr/bin/env bash
# Proves the frontend audit gate, `npm audit --audit-level=critical`, with report fixtures
# (not packages): npm runs unchanged, but its registry is fake_npm_registry.py, which
# answers the advisory request with a fixture. Run after `npm ci`.
#   ci/audit/selftest_npm.sh services/frontend
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$1"

LOG=$(mktemp)
SERVER_LOG=$(mktemp)
trap 'rm -f "$LOG" "$SERVER_LOG"' EXIT
failures=0

audit_with() {   # audit_with <registry-url>: the frontend's audit command, other registry
  npm audit --audit-level=critical --registry="$1" > "$LOG" 2>&1
}

check() {   # check <fixture> <expected: zero|nonzero> <text npm must print>
  local fixture=$1 want=$2 text=$3 port pid got
  coproc SERVER { python3 "$HERE/fake_npm_registry.py" "$HERE/fixtures/npm/$fixture.json" 2> "$SERVER_LOG"; }
  pid=$SERVER_PID
  read -r -t 10 port <&"${SERVER[0]}"
  audit_with "http://127.0.0.1:$port/"
  got=$?
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  report "$fixture" "$want" "$got" "$text"
}

report() {   # the exit code AND the reason must match, so an error never passes as "critical"
  local name=$1 want=$2 got=$3 text=$4
  if [[ ($want == zero && $got == 0) || ($want == nonzero && $got != 0) ]] && grep -q "$text" "$LOG"; then
    echo "ok    $name -> npm audit exit $got"
  else
    echo "FAIL  $name -> npm audit exit $got, expected $want and output with: $text"
    sed 's/^/      /' "$LOG"
    failures=$((failures + 1))
  fi
}

check critical  nonzero "Severity: critical"                 # one critical (and one high): fail
check high      zero    "Severity: high"                     # worst advisory is high: pass
check malformed nonzero "audit endpoint returned an error"   # broken report: fail closed
check empty     nonzero "audit endpoint returned an error"   # empty answer: fail closed

# The registry is down: npm cannot get a report, fail closed.
audit_with "http://127.0.0.1:9/"
report "registry unreachable" nonzero $? "audit endpoint returned an error"

if (( failures > 0 )); then
  echo "$failures self-test case(s) failed"
  exit 1
fi
echo "all self-test cases passed"
