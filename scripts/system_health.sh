#!/usr/bin/env bash
#
# system_health.sh - Linux system health monitor
# AccuKnox DevOps assignment, Problem Statement 2, objective 1.
#
# Checks CPU usage, memory usage, disk space and running processes against
# thresholds. Every result goes to the console and to a log file; anything over
# a threshold is reported as an ALERT.
#
# Exit codes: 0 = all checks passed, 1 = at least one alert, 2 = usage or environment error.

set -uo pipefail

# Defaults; environment variables override them, and command-line flags override both
CPU_THRESHOLD="${CPU_THRESHOLD:-80}"      # % of CPU time busy
MEM_THRESHOLD="${MEM_THRESHOLD:-80}"      # % of memory used
DISK_THRESHOLD="${DISK_THRESHOLD:-80}"    # % used, per path
PROC_THRESHOLD="${PROC_THRESHOLD:-500}"   # max number of running processes
DISK_PATHS="${DISK_PATHS:-/}"             # comma-separated paths to check
REQUIRED_PROCS="${REQUIRED_PROCS:-}"      # comma-separated process names that must be running
LOG_FILE="${LOG_FILE:-./system_health.log}"
INTERVAL="${INTERVAL:-0}"                 # 0 = run once; N = repeat every N seconds

ALERTS=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

  -c PCT    CPU usage threshold in %            (default: $CPU_THRESHOLD)
  -m PCT    memory usage threshold in %         (default: $MEM_THRESHOLD)
  -d PCT    disk usage threshold in %, per path (default: $DISK_THRESHOLD)
  -p N      maximum number of running processes (default: $PROC_THRESHOLD)
  -D LIST   comma-separated paths to check disk space for (default: "$DISK_PATHS")
  -r LIST   comma-separated process names that must be running, e.g. "sshd,cron"
  -l FILE   log file                            (default: $LOG_FILE)
  -i SECS   repeat every SECS seconds until stopped (default: run once)
  -h        show this help

The same settings can be given as environment variables:
CPU_THRESHOLD, MEM_THRESHOLD, DISK_THRESHOLD, PROC_THRESHOLD, DISK_PATHS,
REQUIRED_PROCS, LOG_FILE, INTERVAL.

Exit codes: 0 = all OK, 1 = alert(s) raised, 2 = usage or environment error.
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 2
}

is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }

# Colour only when writing to a terminal, never in the log file
if [[ -t 1 ]]; then
  RED=$'\e[31m'; GREEN=$'\e[32m'; BLUE=$'\e[34m'; RESET=$'\e[0m'
else
  RED=""; GREEN=""; BLUE=""; RESET=""
fi

# log LEVEL MESSAGE...   LEVEL is OK, ALERT or INFO
log() {
  local level="$1"; shift
  local ts colour
  ts="$(date '+%Y-%m-%d %H:%M:%S %Z')"
  case "$level" in
    ALERT) colour="$RED" ;;
    OK)    colour="$GREEN" ;;
    *)     colour="$BLUE" ;;
  esac
  printf '%s %s[%-5s]%s %s\n' "$ts" "$colour" "$level" "$RESET" "$*"
  printf '%s [%-5s] %s\n' "$ts" "$level" "$*" >> "$LOG_FILE"
}

# compare LABEL VALUE THRESHOLD UNIT
compare() {
  local label="$1" value="$2" threshold="$3" unit="$4"
  if (( value > threshold )); then
    log ALERT "$label: ${value}${unit} (threshold ${threshold}${unit})"
    ALERTS=$((ALERTS + 1))
  else
    log OK "$label: ${value}${unit} (threshold ${threshold}${unit})"
  fi
}

# --- CPU: two samples of /proc/stat one second apart --------------------------
read_cpu() {
  # First line of /proc/stat: cpu user nice system idle iowait irq softirq steal ...
  local _cpu user nice system idle iowait irq softirq steal _rest
  read -r _cpu user nice system idle iowait irq softirq steal _rest < /proc/stat
  echo "$((idle + iowait)) $((user + nice + system + idle + iowait + irq + softirq + steal))"
}

check_cpu() {
  local idle1 total1 idle2 total2 d_idle d_total usage
  read -r idle1 total1 < <(read_cpu)
  sleep 1
  read -r idle2 total2 < <(read_cpu)
  d_idle=$((idle2 - idle1))
  d_total=$((total2 - total1))
  (( d_total > 0 )) || d_total=1
  usage=$(( 100 * (d_total - d_idle) / d_total ))
  compare "CPU usage" "$usage" "$CPU_THRESHOLD" "%"
}

# --- Memory: MemAvailable is what can be used without swapping -----------------
check_memory() {
  local total avail usage
  total=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  avail=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
  if [[ -z "$total" || -z "$avail" || "$total" -eq 0 ]]; then
    log ALERT "Memory: could not read /proc/meminfo"
    ALERTS=$((ALERTS + 1))
    return
  fi
  usage=$(( 100 * (total - avail) / total ))
  compare "Memory usage" "$usage" "$MEM_THRESHOLD" "%"
}

# --- Disk: df -P gives one line per filesystem, even with long device names ----
check_disk() {
  local path usage
  local -a paths
  IFS=',' read -ra paths <<< "$DISK_PATHS"
  for path in "${paths[@]}"; do
    if [[ ! -e "$path" ]]; then
      log ALERT "Disk usage on $path: path does not exist"
      ALERTS=$((ALERTS + 1))
      continue
    fi
    usage=$(df -P "$path" | awk 'NR == 2 { sub("%", "", $5); print $5 }')
    compare "Disk usage on $path" "$usage" "$DISK_THRESHOLD" "%"
  done
}

# --- Processes: total count, top consumers, required processes ----------------
check_processes() {
  local count name
  local -a required
  count=$(ps -e --no-headers | wc -l)
  compare "Running processes" "$count" "$PROC_THRESHOLD" ""

  log INFO "Top 5 processes by CPU:"
  ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu | head -n 6 | while IFS= read -r line; do
    log INFO "  $line"
  done

  if [[ -n "$REQUIRED_PROCS" ]]; then
    IFS=',' read -ra required <<< "$REQUIRED_PROCS"
    for name in "${required[@]}"; do
      if pgrep -x "$name" > /dev/null; then
        log OK "Process '$name' is running"
      else
        log ALERT "Process '$name' is NOT running"
        ALERTS=$((ALERTS + 1))
      fi
    done
  fi
}

run_checks() {
  ALERTS=0
  log INFO "=== Health check on $(uname -n) ==="
  check_cpu
  check_memory
  check_disk
  check_processes
  if (( ALERTS > 0 )); then
    log ALERT "Summary: $ALERTS alert(s) raised"
  else
    log OK "Summary: all checks passed"
  fi
}

# --- Main ---------------------------------------------------------------------
while getopts ":c:m:d:p:D:r:l:i:h" opt; do
  case "$opt" in
    c) CPU_THRESHOLD="$OPTARG" ;;
    m) MEM_THRESHOLD="$OPTARG" ;;
    d) DISK_THRESHOLD="$OPTARG" ;;
    p) PROC_THRESHOLD="$OPTARG" ;;
    D) DISK_PATHS="$OPTARG" ;;
    r) REQUIRED_PROCS="$OPTARG" ;;
    l) LOG_FILE="$OPTARG" ;;
    i) INTERVAL="$OPTARG" ;;
    h) usage; exit 0 ;;
    :) die "option -$OPTARG needs a value (see -h)" ;;
    *) die "unknown option -$OPTARG (see -h)" ;;
  esac
done

for pair in "CPU threshold:$CPU_THRESHOLD" "memory threshold:$MEM_THRESHOLD" \
            "disk threshold:$DISK_THRESHOLD" "process threshold:$PROC_THRESHOLD" \
            "interval:$INTERVAL"; do
  is_int "${pair#*:}" || die "${pair%%:*} must be a whole number, got '${pair#*:}'"
done

[[ -r /proc/stat && -r /proc/meminfo ]] || die "this script needs Linux (/proc not found)"
for cmd in awk df ps pgrep; do
  command -v "$cmd" > /dev/null || die "required command '$cmd' not found (install procps)"
done
touch "$LOG_FILE" 2> /dev/null || die "cannot write to log file $LOG_FILE"

if (( INTERVAL > 0 )); then
  trap 'kill "$!" 2> /dev/null; log INFO "Stopped by signal"; exit 0' INT TERM
  while true; do
    run_checks
    # sleep in the background and wait: 'wait' returns as soon as a signal arrives,
    # so the trap runs at once instead of after the sleep finishes
    sleep "$INTERVAL" &
    wait $!
  done
fi

run_checks
(( ALERTS == 0 )) && exit 0 || exit 1
