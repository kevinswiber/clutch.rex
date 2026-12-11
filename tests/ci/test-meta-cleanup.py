"""Closing the generator's log pipe must still stop its scratch server."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    shutil.copytree(root / "tools", work / "tools")
    (work / "lua").symlink_to(root / "lua", target_is_directory=True)
    (work / "meta").mkdir()
    rex = work / "rex"
    rex.write_text(
        """#!/bin/sh
case "$*" in
    "server run "*) exit 0 ;;
    "--autostart=false api call server.status") echo "$REX_SERVER" > "$PROBE/started" ;;
    "--autostart=false api call server.stop") echo "$REX_SERVER" > "$PROBE/stopped" ;;
    "--autostart=false api list --json") echo '{"methods":[]}' ;;
    "--autostart=false version") echo 'rex test' ;;
    *) exit 1 ;;
esac
"""
    )
    rex.chmod(0o755)
    reader, writer = os.pipe()
    os.close(reader)
    with os.fdopen(writer, "wb") as log:
        result = subprocess.run(
            [shutil.which("dash") or "/bin/sh", work / "tools/update-rex-meta.sh"],
            env={**os.environ, "CLUTCH_TEST_REX": str(rex), "PROBE": tmp},
            stderr=log,
            timeout=15,
        )
    address = (work / "started").read_text().strip()
    scratch = Path(address.removeprefix("unix://")).parent
    assert scratch.parent == Path("/tmp") and scratch.name.startswith("clutch-meta.")
    try:
        assert (work / "meta/rex_methods.lua").stat().st_size > 0
        assert result.returncode == 141, f"unexpected exit status {result.returncode}"
        assert (work / "stopped").read_text().strip() == address
        assert not scratch.exists(), "scratch server directory survived SIGPIPE"
    finally:
        if scratch.exists():
            shutil.rmtree(scratch)
