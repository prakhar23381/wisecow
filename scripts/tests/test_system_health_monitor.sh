#!/usr/bin/env bash
# Black-box tests for system_health_monitor.sh (Linux only).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
log=$(mktemp)
fail=0

expect() {  # expect DESCRIPTION EXPECTED_CODE ACTUAL_CODE
  if [[ $2 -eq $3 ]]; then echo "PASS: $1"; else echo "FAIL: $1 (expected exit $2, got $3)"; fail=1; fi
}

./system_health_monitor.sh --cpu 100 --mem 100 --disk 100 --procs 100000 --log "$log" >/dev/null
expect "generous thresholds -> OK" 0 $?

./system_health_monitor.sh --mem 0 --log "$log" >/dev/null
expect "memory threshold 0 -> ALERT" 1 $?
if grep -q '\[ALERT\] Memory usage' "$log"; then echo "PASS: ALERT written to log"; else echo "FAIL: no ALERT in log"; fail=1; fi

./system_health_monitor.sh --bogus >/dev/null 2>&1
expect "unknown flag -> usage error" 2 $?

./system_health_monitor.sh --cpu abc >/dev/null 2>&1
expect "non-numeric threshold -> usage error" 2 $?

rm -f "$log"
exit $fail
