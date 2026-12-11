"""A closed log pipe must stop the parallel runner and clean up its workers."""

import os
import signal
import subprocess
import tempfile
from pathlib import Path


runner = Path(__file__).resolve().parents[1] / "run.sh"
with tempfile.TemporaryDirectory() as tmp:
    case = Path(tmp) / "pass.sh"
    case.write_text("exit 0\n")
    reader, writer = os.pipe()
    os.close(reader)
    with os.fdopen(writer, "wb") as log:
        proc = subprocess.Popen(
            [runner, "-j2", "/bin/sh", case, case],
            env={**os.environ, "TMPDIR": tmp},
            stderr=log,
            start_new_session=True,
        )
    try:
        assert proc.wait(timeout=5) != 0, "runner reported success after losing its log"
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        raise AssertionError("workers hung after the output pipe closed") from None
    assert not list(Path(tmp).glob("clutch-run.*")), "runner left its work directory behind"
