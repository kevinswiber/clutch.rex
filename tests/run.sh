#!/bin/sh
# Run test files under one runtime and report every failure at the end.
#
#   tests/run.sh rex [FILE...]      Rex's GopherLua (see below)
#   tests/run.sh luajit [FILE...]   any other interpreter on PATH, e.g. lua5.4
#
# FILE defaults to every tests/*_spec.lua except bootstrap_spec.lua, which runs only under a
# standalone interpreter (CI runs it on its own; inside Rex it refuses to run).
#
# Under `rex`, a file whose header has a line starting `-- clutch-test: config-load` runs with
# `rex config check`, as a config load: Rex stops it after 5 seconds, so these files keep the
# 2-second budget (see AGENTS.md). Every other file runs as a `rex do` script, which has no time
# limit, against one scratch Rex server that this script starts (temp socket, state, HOME, and
# XDG dirs) and stops when it exits. Set CLUTCH_TEST_REX to pick the rex binary.
#
# Prints each file's mode, time, and result; exits 1 if any file failed.

set -u

if [ $# -lt 1 ]; then
  echo "usage: tests/run.sh rex|luajit|lua5.4|... [FILE...]" >&2
  exit 2
fi
runtime=$1
shift

root=$(cd "$(dirname "$0")/.." && pwd)
if [ $# -eq 0 ]; then
  for f in "$root"/tests/*_spec.lua; do
    case $f in */bootstrap_spec.lua) continue ;; esac
    set -- "$@" "$f"
  done
fi

now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }
elapsed() { perl -e "printf '%.2f', $2 - $1"; }

rex_bin=${CLUTCH_TEST_REX:-rex}
base=
server_pid=
report=

stop_server() {
  [ -n "$server_pid" ] || return 0
  "$rex_bin" --autostart=false api call server.stop >/dev/null 2>&1
  i=0
  while kill -0 "$server_pid" 2>/dev/null && [ $i -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$server_pid" 2>/dev/null; then
    echo "scratch Rex server did not stop; killing it" >&2
    kill "$server_pid" 2>/dev/null
    sleep 0.5
    kill -9 "$server_pid" 2>/dev/null
  fi
  wait "$server_pid" 2>/dev/null
  server_pid=
}

cleanup() {
  stop_server
  if [ -n "$base" ]; then
    rm -rf "$base"
  fi
  if [ -n "$report" ]; then
    rm -f "$report"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Starts the scratch server and points REX_SERVER at it. The server gets its own HOME and XDG
# dirs and keeps no sessions; the tests themselves keep the caller's environment, as under
# `rex config check`. A Unix socket path must fit in about 100 bytes (104 on macOS).
start_server() {
  tmp=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
  base=$(mktemp -d "${tmp%/}/clutch-rex.XXXXXX") || return 1
  if [ ${#base} -gt 80 ]; then
    rm -rf "$base"
    base=$(mktemp -d /tmp/clutch-rex.XXXXXX) || return 1
  fi
  mkdir -p "$base/home" "$base/xdg/config" "$base/xdg/data" "$base/xdg/state"
  echo "return" > "$base/init.lua"
  REX_SERVER="unix://$base/rex.sock"
  export REX_SERVER
  t0=$(now)
  HOME="$base/home" XDG_CONFIG_HOME="$base/xdg/config" XDG_DATA_HOME="$base/xdg/data" \
    XDG_STATE_HOME="$base/xdg/state" \
    "$rex_bin" server run --listen "$REX_SERVER" --state-dir "$base/state" --restore=false \
    --config "$base/init.lua" > "$base/server.log" 2>&1 < /dev/null &
  server_pid=$!
  i=0
  while [ $i -lt 200 ]; do
    if "$rex_bin" --autostart=false api call server.status >/dev/null 2>&1; then
      echo "scratch Rex server up in $(elapsed "$t0" "$(now)")s at $REX_SERVER" >&2
      return 0
    fi
    if ! kill -0 "$server_pid" 2>/dev/null; then
      break
    fi
    sleep 0.05
    i=$((i + 1))
  done
  echo "scratch Rex server did not start; its log:" >&2
  cat "$base/server.log" >&2
  return 1
}

is_config_load() {
  grep -q '^-- clutch-test: config-load' "$1"
}

# `rex config check` prints a report of the config on stdout; show it only when the file fails.
run_file() {
  case $1 in
    "rex config check")
      "$rex_bin" config check "$2" > "$report" 2>&1
      rc=$?
      if [ $rc -ne 0 ]; then
        cat "$report" >&2
      fi
      return $rc
      ;;
    "rex do") "$rex_bin" --autostart=false do "$2" ;;
    *) "$1" "$2" ;;
  esac
}

if [ "$runtime" = rex ]; then
  # Never act on the caller's own Rex session, block, or client.
  unset REX_BLOCK REX_SESSION REX_CLIENT REX_CONFIG
  report=$(mktemp "${TMPDIR:-/tmp}/clutch-rex-report.XXXXXX") || exit 1
  for f in "$@"; do
    if ! is_config_load "$f"; then
      start_server || exit 1
      break
    fi
  done
fi

failed=
count=$#
total_t0=$(now)
for f in "$@"; do
  if [ "$runtime" != rex ]; then
    mode=$runtime
  elif is_config_load "$f"; then
    mode="rex config check"
  else
    mode="rex do"
  fi
  name=${f#"$root"/}
  echo "==> $mode $name" >&2
  t0=$(now)
  run_file "$mode" "$f"
  rc=$?
  t=$(elapsed "$t0" "$(now)")
  # Ctrl-C: the file was interrupted, not failed; stop here.
  if [ $rc -eq 130 ]; then
    echo "<== interrupted  $mode $name" >&2
    exit 130
  fi
  if [ $rc -eq 0 ]; then
    echo "<== ok    ${t}s  $mode $name" >&2
  else
    echo "<== FAIL  ${t}s  $mode $name (exit $rc)" >&2
    failed="$failed $name"
  fi
done

echo "" >&2
echo "$runtime: $count file(s) in $(elapsed "$total_t0" "$(now)")s" >&2
if [ -n "$failed" ]; then
  echo "Failed under $runtime:" >&2
  for f in $failed; do
    echo "  $f" >&2
  done
  exit 1
fi
