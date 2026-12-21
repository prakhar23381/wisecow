#!/usr/bin/env bash
# System health monitor for Linux.
# Checks CPU, memory, disk usage and process count against thresholds and
# writes OK/ALERT lines to the console and a log file.
# Exit codes: 0 = all OK, 1 = at least one ALERT, 2 = usage error.
set -euo pipefail

CPU_THRESHOLD=${CPU_THRESHOLD:-80}
MEM_THRESHOLD=${MEM_THRESHOLD:-80}
DISK_THRESHOLD=${DISK_THRESHOLD:-90}
PROC_THRESHOLD=${PROC_THRESHOLD:-500}
LOG_FILE=${LOG_FILE:-./system_health.log}
INTERVAL=0
QUIET=0

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]
  --cpu N        CPU usage % threshold        (default ${CPU_THRESHOLD}, env CPU_THRESHOLD)
  --mem N        memory usage % threshold     (default ${MEM_THRESHOLD}, env MEM_THRESHOLD)
  --disk N       disk usage % threshold/mount (default ${DISK_THRESHOLD}, env DISK_THRESHOLD)
  --procs N      running process threshold    (default ${PROC_THRESHOLD}, env PROC_THRESHOLD)
  --log FILE     log file                     (default ${LOG_FILE}, env LOG_FILE)
  --interval S   repeat every S seconds; 0 = run once (default 0)
  --quiet        print only ALERT lines to the console (log file gets everything)
  -h, --help     show this help
Exit codes: 0 all OK, 1 alert raised, 2 usage error.
USAGE
}

die_usage() { echo "error: $*" >&2; usage >&2; exit 2; }
is_number() { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; }

while [[ $# -gt 0 ]]; do
  case $1 in
    --cpu)      CPU_THRESHOLD=${2:-};  shift 2 || die_usage "--cpu needs a value" ;;
    --mem)      MEM_THRESHOLD=${2:-};  shift 2 || die_usage "--mem needs a value" ;;
    --disk)     DISK_THRESHOLD=${2:-}; shift 2 || die_usage "--disk needs a value" ;;
    --procs)    PROC_THRESHOLD=${2:-}; shift 2 || die_usage "--procs needs a value" ;;
    --log)      LOG_FILE=${2:-};       shift 2 || die_usage "--log needs a value" ;;
    --interval) INTERVAL=${2:-};       shift 2 || die_usage "--interval needs a value" ;;
    --quiet)    QUIET=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *)          die_usage "unknown option: $1" ;;
  esac
done

for v in "$CPU_THRESHOLD" "$MEM_THRESHOLD" "$DISK_THRESHOLD" "$PROC_THRESHOLD" "$INTERVAL"; do
  is_number "$v" || die_usage "not a number: '$v'"
done
[[ -r /proc/stat ]] || { echo "error: /proc not available (Linux only)" >&2; exit 2; }

log() {
  local level=$1; shift
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) [$level] $*"
  if [[ $QUIET -eq 0 || $level == ALERT ]]; then echo "$line"; fi
  echo "$line" >> "$LOG_FILE"
}

# true if $1 > $2 (handles decimals)
above() { awk -v v="$1" -v t="$2" 'BEGIN { exit !(v > t) }'; }

cpu_usage() {
  local _ u n s i w q sq st t1 i1 t2 i2
  read -r _ u n s i w q sq st _ < /proc/stat
  t1=$((u + n + s + i + w + q + sq + st)); i1=$((i + w))
  sleep 1
  read -r _ u n s i w q sq st _ < /proc/stat
  t2=$((u + n + s + i + w + q + sq + st)); i2=$((i + w))
  awk -v t=$((t2 - t1)) -v i=$((i2 - i1)) 'BEGIN { if (t <= 0) print "0.0"; else printf "%.1f", (1 - i / t) * 100 }'
}

mem_usage() {
  awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END { printf "%.1f", (t - a) / t * 100 }' /proc/meminfo
}

top_processes() {
  if command -v ps >/dev/null 2>&1; then
    ps -eo pid,comm,%cpu,%mem --sort=-%cpu | head -n 6 | while IFS= read -r l; do log INFO "  $l"; done
  fi
}

check() {  # check NAME VALUE THRESHOLD UNIT -> returns 1 on alert
  if above "$2" "$3"; then
    log ALERT "$1 $2$4 exceeds threshold $3$4"; return 1
  fi
  log OK "$1 $2$4 (threshold $3$4)"
}

run_once() {
  local alerts=0 cpu mem procs mount pct
  local -a pids

  cpu=$(cpu_usage)
  check "CPU usage" "$cpu" "$CPU_THRESHOLD" "%" || { alerts=$((alerts + 1)); top_processes; }

  mem=$(mem_usage)
  check "Memory usage" "$mem" "$MEM_THRESHOLD" "%" || { alerts=$((alerts + 1)); top_processes; }

  while read -r mount pct; do
    check "Disk usage $mount" "$pct" "$DISK_THRESHOLD" "%" || alerts=$((alerts + 1))
  done < <(df -P -x tmpfs -x devtmpfs -x squashfs 2>/dev/null | awk 'NR > 1 { sub("%", "", $5); print $6, $5 }' | sort -u)

  pids=(/proc/[0-9]*)
  procs=${#pids[@]}
  check "Running processes" "$procs" "$PROC_THRESHOLD" "" || alerts=$((alerts + 1))

  if [[ $alerts -gt 0 ]]; then log ALERT "health check finished: $alerts alert(s)"; return 1; fi
  log OK "health check finished: all metrics within thresholds"
}

if [[ $INTERVAL == 0 ]]; then
  run_once
  exit $?
fi

trap 'log INFO "monitor stopped"; exit 0' INT TERM
while true; do
  run_once || true
  sleep "$INTERVAL"
done
