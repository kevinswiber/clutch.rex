#!/bin/sh
# Run from the repository root. Keep BusyBox's tools in place so the real
# filesystem tests exercise the layout that exposed issue #23.
set -eu

exec docker run --rm -v "$PWD:/src:ro" -w /src alpine:3.24 sh -ec '
  apk add --no-cache luajit lua5.4
  test ! -e /bin/test
  /usr/bin/test -d /
  for runtime in luajit lua5.4; do
    "$runtime" -v
    "$runtime" tests/process_which_spec.lua
    "$runtime" tests/fs_mkdir_spec.lua
  done
'
