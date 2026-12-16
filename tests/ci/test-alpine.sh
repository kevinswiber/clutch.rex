#!/bin/sh
# Run from the repository root. Let Docker's init reap orphaned lock helpers.
# Only package installation and user setup need root. Run both phases
# as tester, keeping the standalone checks free of Rex and Perl.
set -eu

exec docker run --rm --init -v "$PWD:/src:ro" -w /src alpine:3.24 sh -ec '
  apk add --no-cache git luajit lua5.4
  adduser -D tester
  su -s /bin/sh tester -c "$1"

  # The installer needs Bash, curl and Python. The test runner uses Perl.
  apk add --no-cache bash curl python3 perl
  exec su -s /bin/sh tester -c "$2"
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
' '
  set -eu
  test "$(id -u)" -ne 0
  REX_LIBC=musl tests/ci/install-rex.sh "$HOME/.local/bin"
  export PATH="$HOME/.local/bin:$PATH"
  rex version
  tests/run.sh rex
  for runtime in luajit lua5.4; do
    CLUTCH_BOOTSTRAP_REQUIRE_REX=1 "$runtime" tests/bootstrap_spec.lua
  done
'
