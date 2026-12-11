#!/bin/sh
# Run test files under one runtime and report every failure at the end.
#
#   tests/run.sh [-j N] rex [FILE...]      Rex's GopherLua (see below)
#   tests/run.sh [-j N] luajit [FILE...]   any other interpreter on PATH, e.g. lua5.4
#
# FILE defaults to every tests/*_spec.lua except bootstrap_spec.lua, which runs only under a
# standalone interpreter (CI runs it on its own; inside Rex it refuses to run).
#
# Files run N at a time: -j N, else CLUTCH_TEST_JOBS, else the number of CPUs (at most 8).
# Each file builds its fixtures in a temp directory of its own, so files don't share state.
# Config-load files under `rex` (below) always run one at a time, before the rest, so that no
# other file loads the machine while Rex times them. With N > 1 a file's output is printed in
# one piece when the file finishes; with -j 1 every file runs in order and prints as it goes.
# Measure a file's time (the budgets in AGENTS.md) with -j 1.
#
# Ctrl-C, TERM, and HUP stop the run: with N > 1 each running file is stopped together with the
# commands it started (see `run_in_session`), then the scratch server, and the temp files go.
# A file that runs on its own (-j 1, and the config-load files) is in the foreground: Ctrl-C
# reaches it directly, and TERM or HUP takes effect when it finishes.
#
# Under `rex`, a file whose header has a line starting `-- clutch-test: config-load` runs with
# `rex config check`, as a config load: Rex stops it after 5 seconds, so these files keep the
# 2-second budget (see AGENTS.md). Every other file runs as a `rex do` script, which has no time
# limit, against one scratch Rex server that this script starts (temp socket, state, HOME, and
# XDG dirs) and stops when it exits. Set CLUTCH_TEST_REX to pick the rex binary.
#
# Prints each file's mode, time, and result; exits 1 if any file failed.

set -u

usage() {
  echo "usage: tests/run.sh [-j N] rex|luajit|lua5.4|... [FILE...]" >&2
  exit 2
}

jobs=${CLUTCH_TEST_JOBS:-}
while [ $# -gt 0 ]; do
  case $1 in
    -j)
      [ $# -ge 2 ] || usage
      jobs=$2
      shift 2
      ;;
    -j*)
      jobs=${1#-j}
      shift
      ;;
    *) break ;;
  esac
done
[ $# -ge 1 ] || usage
runtime=$1
shift

if [ -z "$jobs" ]; then
  jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || jobs=2
  case $jobs in '' | *[!0-9]*) jobs=2 ;; esac
  [ "$jobs" -le 8 ] || jobs=8
fi
case $jobs in
  '' | *[!0-9]* | 0) usage ;;
esac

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
work=
workers=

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

# Stop the workers; each stops the file it is running (see `worker`).
stop_workers() {
  [ -n "$workers" ] || return 0
  : > "$work/stop"
  for pid in $workers; do
    kill "$pid" 2>/dev/null
  done
  for pid in $workers; do
    wait "$pid" 2>/dev/null
  done
  workers=
}

cleanup() {
  # A second signal must not cut the cleanup short.
  trap '' INT TERM HUP PIPE
  stop_workers
  stop_server
  if [ -n "$work" ]; then
    rm -rf "$work"
  fi
  if [ -n "$base" ]; then
    rm -rf "$base"
  fi
  if [ -n "$report" ]; then
    rm -f "$report"
  fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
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

# Files that run one at a time (see the top of this file).
is_serial() {
  [ "$runtime" = rex ] && is_config_load "$1"
}

mode_of() {
  if [ "$runtime" != rex ]; then
    echo "$runtime"
  elif is_config_load "$1"; then
    echo "rex config check"
  else
    echo "rex do"
  fi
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
    "rex do") "$rex_bin" --autostart=false 'do' "$2" ;;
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

# Run one file in the foreground, printing as it goes.
run_serial() {
  f=$1
  mode=$(mode_of "$f")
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
}

# Runs a file (perl): `perl -e "$run_in_session" COMMAND ARG...`. The file gets a session of
# its own, so that it and every command it started form one process group and can be stopped
# together. On TERM or HUP this signals that group, waits until nothing is left of it, kills
# what remains after 5 seconds, and exits 143. Otherwise it exits as the file did (128 + N when
# signal N ended it). A session of its own has no terminal, so Ctrl-C reaches only this script,
# which then stops the workers. The shell starts a background command with SIGINT and SIGQUIT
# ignored, and the file's processes would inherit that; they get the defaults back.
# shellcheck disable=SC2016 # perl code, not shell
run_in_session='
use POSIX qw(setsid WNOHANG _exit);
my $pid = fork();
defined $pid or die "fork: $!\n";
if (!$pid) {
  setsid();
  $SIG{INT} = $SIG{QUIT} = "DEFAULT";
  exec { $ARGV[0] } @ARGV;
  print STDERR "$ARGV[0]: $!\n";
  _exit(127);
}
$SIG{INT} = "IGNORE";
$SIG{TERM} = $SIG{HUP} = sub {
  $SIG{TERM} = $SIG{HUP} = "IGNORE";
  # No group yet when the file has not reached setsid.
  kill("TERM", -$pid) or kill("TERM", $pid);
  my $reaped = 0;
  for my $i (1 .. 60) {
    $reaped ||= waitpid($pid, WNOHANG) != 0;
    last if $reaped && !kill(0, -$pid);
    if ($i == 50) {
      kill("KILL", -$pid);
      kill("KILL", $pid) unless $reaped;
    }
    select(undef, undef, undef, 0.1);
  }
  exit 143;
};
1 while waitpid($pid, 0) == -1 && $!{EINTR};
exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
'

# Claims file number $1 for the calling worker: true for exactly one worker. The shell creates
# the claim file itself: under `set -C` it opens the file with O_EXCL, which fails when the file
# is already there. The subshell is needed because a failed redirection on `:` ends a POSIX
# shell. `mkdir` is not a claim: the one in uutils coreutils (Ubuntu since 25.10) exits 0 when
# another process creates the directory at the same moment, and every worker starts with the
# first file.
claim() {
  (set -C && : > "$work/claim.$1") 2>/dev/null
}

# One of the `jobs` workers: takes the next file nobody has claimed (see `claim`),
# runs it under `run_in_session`, and publishes its complete log for the parent to print.
# On TERM (from `stop_workers`) or HUP the worker stops the file it is
# running and waits until the file and its commands are gone.
worker() {
  child=
  stopping=
  # Later signals are ignored: one would cut short the wait for the file to be gone.
  trap 'stopping=1; trap "" TERM HUP; [ -z "$child" ] || kill "$child" 2>/dev/null' TERM HUP
  i=0
  for f in "$@"; do
    i=$((i + 1))
    if is_serial "$f"; then
      continue
    fi
    [ -z "$stopping" ] || exit 143
    [ ! -e "$work/stop" ] || break
    claim "$i" || continue
    mode=$(mode_of "$f")
    name=${f#"$root"/}
    t0=$(now)
    echo "==> $mode $name" > "$work/out.$i" || exit 1
    case $mode in
      "rex do") perl -e "$run_in_session" "$rex_bin" --autostart=false 'do' "$f" >> "$work/out.$i" 2>&1 & ;;
      *) perl -e "$run_in_session" "$mode" "$f" >> "$work/out.$i" 2>&1 & ;;
    esac
    child=$!
    # TERM may have arrived before `child` was set.
    [ -z "$stopping" ] || kill "$child" 2>/dev/null
    wait "$child"
    rc=$?
    if [ -n "$stopping" ]; then
      # `wait` returns as soon as the signal arrives; this one waits for the file to be gone.
      wait "$child" 2>/dev/null
      exit 143
    fi
    child=
    t=$(elapsed "$t0" "$(now)")
    if [ $rc -eq 130 ]; then
      : > "$work/stop"
      line="<== interrupted  $mode $name"
    elif [ $rc -eq 0 ]; then
      line="<== ok    ${t}s  $mode $name"
    else
      line="<== FAIL  ${t}s  $mode $name (exit $rc)"
    fi
    echo "$line" >> "$work/out.$i" || exit 1
    mv "$work/out.$i" "$work/ready/$i" || exit 1
    echo "$rc" > "$work/rc.$i" || exit 1
  done
}

# Only the parent writes to the caller's log. A broken pipe takes the normal
# cleanup path, even if other workers are still running.
print_ready() {
  for log in "$work/ready/"*; do
    [ -f "$log" ] || continue
    cat "$log" >&2 || exit 1
    rm "$log" || exit 1
  done
}

if [ "$jobs" -eq 1 ]; then
  for f in "$@"; do
    run_serial "$f"
  done
else
  rest=0
  for f in "$@"; do
    if is_serial "$f"; then
      run_serial "$f"
    else
      rest=$((rest + 1))
    fi
  done
  [ "$rest" -ge "$jobs" ] || jobs=$rest
  work=$(mktemp -d "${TMPDIR:-/tmp}/clutch-run.XXXXXX") || exit 1
  mkdir "$work/ready" || exit 1
  n=0
  while [ $n -lt "$jobs" ]; do
    worker "$@" &
    workers="$workers $!"
    n=$((n + 1))
  done
  while [ -n "$workers" ]; do
    print_ready
    running=
    for pid in $workers; do
      if kill -0 "$pid" 2>/dev/null; then
        running="$running $pid"
      else
        wait "$pid" || exit 1
      fi
    done
    workers=$running
    [ -z "$workers" ] || sleep 0.05
  done
  print_ready
  i=0
  for f in "$@"; do
    i=$((i + 1))
    if is_serial "$f"; then
      continue
    fi
    rc=$(cat "$work/rc.$i" 2>/dev/null) || rc=
    case $rc in
      0) ;;
      130 | '')
        echo "interrupted" >&2
        exit 130
        ;;
      *) failed="$failed ${f#"$root"/}" ;;
    esac
  done
fi

echo "" >&2
if [ "$jobs" -le 1 ]; then
  echo "$runtime: $count file(s) in $(elapsed "$total_t0" "$(now)")s" >&2
else
  echo "$runtime: $count file(s) in $(elapsed "$total_t0" "$(now)")s ($jobs at a time)" >&2
fi
if [ -n "$failed" ]; then
  echo "Failed under $runtime:" >&2
  for f in $failed; do
    echo "  $f" >&2
  done
  exit 1
fi
