#!/bin/sh
# Run from the repository root. Let Docker's init reap orphaned lock helpers.
# Only package installation and user setup need root. Pass the test script as
# one argument to su so a failed command fails the whole job.
set -eu

exec docker run --rm --init -v "$PWD:/src:ro" -w /src alpine:3.24 sh -ec '
  apk add --no-cache git luajit lua5.4
  adduser -D tester
  exec su -s /bin/sh tester -c "$1"
' sh '
  set -eu
  test "$(id -u)" -ne 0
  # Preserve the layout from #23 and ensure the BusyBox lock tests cannot skip.
  test ! -e /bin/test
  /usr/bin/test -d /
  for tool in /usr/bin/test /bin/mkdir /usr/bin/flock /usr/bin/find /bin/ps /usr/bin/sha256sum; do
    if [ "$(readlink -f "$tool")" != /bin/busybox ]; then
      echo "Expected $tool to use BusyBox" >&2
      exit 1
    fi
  done

  for runtime in luajit lua5.4; do
    "$runtime" -v
    for spec in process_which fs_mkdir job oplock_helpers hold_handshake name_case promote shell_hooks update bootstrap; do
      echo "==> $runtime tests/${spec}_spec.lua"
      "$runtime" "/src/tests/${spec}_spec.lua"
    done
  done
'
