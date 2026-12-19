#!/bin/sh
# Regenerate meta/rex_methods.lua from the server API of the `rex` on PATH, and compare
# meta/rex_api.lua, which is written by hand, with the rest of its Lua API.
#
#   tools/update-rex-meta.sh
#
# Starts a scratch Rex server (temp socket, state, HOME, and XDG dirs), asks it to describe its
# API (`rex api list --json`), runs tools/rex_meta.lua on the answer, runs tools/rex_api_probe.lua
# in that Rex and tools/rex_api_check.lua on what it found, and stops the server. It also updates
# meta/rex_api_strings.txt, the names that each function of the Lua API uses, and lists what
# changed there (tools/rex_api_strings.py, which needs python3 and Rex for macOS on Apple silicon). It never talks to
# your own Rex server, so the result depends only on the Rex version. Set CLUTCH_TEST_REX to pick
# the rex binary and LUA to pick the interpreter (default luajit).
#
# Exits with 1 when meta/rex_api.lua differs, after listing what to change in it. By then
# meta/rex_methods.lua is already written.

set -u

root=$(cd "$(dirname "$0")/.." && pwd)
rex_bin=${CLUTCH_TEST_REX:-rex}
lua=${LUA:-luajit}
base=
server_pid=

cleanup() {
  trap '' INT TERM HUP PIPE
  if [ -n "$server_pid" ]; then
    "$rex_bin" --autostart=false api call server.stop >/dev/null 2>&1
    i=0
    while kill -0 "$server_pid" 2>/dev/null && [ $i -lt 50 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    kill "$server_pid" 2>/dev/null
    wait "$server_pid" 2>/dev/null
  fi
  if [ -n "$base" ]; then
    rm -rf "$base"
  fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
trap 'exit 143' TERM

# Never act on the caller's own Rex session, block, or client.
unset REX_BLOCK REX_SESSION REX_CLIENT REX_CONFIG

# A Unix socket path must fit in about 100 bytes, so not under a long TMPDIR.
base=$(mktemp -d /tmp/clutch-meta.XXXXXX) || exit 1
mkdir -p "$base/home" "$base/xdg/config" "$base/xdg/data" "$base/xdg/state"
echo "return" > "$base/init.lua"
REX_SERVER="unix://$base/rex.sock"
export REX_SERVER
HOME="$base/home" XDG_CONFIG_HOME="$base/xdg/config" XDG_DATA_HOME="$base/xdg/data" \
  XDG_STATE_HOME="$base/xdg/state" \
  "$rex_bin" server run --listen "$REX_SERVER" --state-dir "$base/state" --restore=false \
  --config "$base/init.lua" > "$base/server.log" 2>&1 < /dev/null &
server_pid=$!
i=0
until "$rex_bin" --autostart=false api call server.status >/dev/null 2>&1; do
  if [ $i -ge 200 ] || ! kill -0 "$server_pid" 2>/dev/null; then
    echo "scratch Rex server did not start; its log:" >&2
    cat "$base/server.log" >&2
    exit 1
  fi
  sleep 0.05
  i=$((i + 1))
done

if ! "$rex_bin" --autostart=false api list --json > "$base/list.json"; then
  echo "rex api list --json failed" >&2
  exit 1
fi
version=$("$rex_bin" --autostart=false version 2>/dev/null | head -n 1)
"$lua" "$root/tools/rex_meta.lua" "$base/list.json" "$version" > "$base/rex_methods.lua" || exit 1
cp "$base/rex_methods.lua" "$root/meta/rex_methods.lua" || exit 1
echo "wrote meta/rex_methods.lua from $version" >&2

# Where to look for what the check below can't see, such as a new positional argument.
strings="$root/meta/rex_api_strings.txt"
if python3 -I "$root/tools/rex_api_strings.py" "$(command -v "$rex_bin")" "$version" > "$base/strings"; then
  [ -f "$strings" ] || : > "$strings"
  python3 -I "$root/tools/rex_api_strings.py" --diff "$strings" "$base/strings" > "$base/changes" || exit 1
  cp "$base/strings" "$strings" || exit 1
  if [ -s "$base/changes" ]; then
    echo "names that functions of the Lua API gained (+) or lost (-); try each gain in Rex:" >&2
    cat "$base/changes" >&2
  else
    echo "the functions of the Lua API use the same names as before" >&2
  fi
else
  echo "left meta/rex_api_strings.txt as it was" >&2
fi

# The probe asks one thing per config load, which starts nothing and needs no server.
CLUTCH_WORDS="$base/words"
export CLUTCH_WORDS
probe="$root/tools/rex_api_probe.lua"
stubs="$root/meta/rex_api.lua"
"$lua" "$root/tools/rex_api_check.lua" words "$(command -v "$rex_bin")" "$stubs" > "$CLUTCH_WORDS" || exit 1
if ! "$rex_bin" --autostart=false do "$probe" > "$base/probe"; then
  echo "could not run tools/rex_api_probe.lua" >&2
  exit 1
fi
sed -n 's/^probe //p' "$base/probe" > "$base/units" || exit 1
while read -r unit; do
  echo "unit $unit"
  CLUTCH_PROBE="$unit" "$rex_bin" config check "$probe" 2>&1 < /dev/null
done < "$base/units" >> "$base/probe"
"$lua" "$root/tools/rex_api_check.lua" report "$CLUTCH_WORDS" "$base/probe" "$stubs" "$version" || exit 1
