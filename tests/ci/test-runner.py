"""A closed log pipe must release both the workers and the scratch Rex server."""

import contextlib
import os
import shutil
import signal
import subprocess
import tempfile
from pathlib import Path


def run_with_closed_log(argv, tmp, **env):
    reader, writer = os.pipe()
    os.close(reader)
    with os.fdopen(writer, "wb") as log:
        proc = subprocess.Popen(
            argv,
            env={**os.environ, "TMPDIR": tmp, "RUNNER_TEMP": tmp, **env},
            stderr=log,
            start_new_session=True,
        )
    try:
        code = proc.wait(timeout=10)
        try:
            os.killpg(proc.pid, 0)
        except ProcessLookupError:
            return code
        raise AssertionError("runner exited with processes still running")
    except BaseException:
        # Stop our own process group if a regression strands the server.
        with contextlib.suppress(ProcessLookupError):
            os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        raise


runner = Path(__file__).resolve().parents[1] / "run.sh"
with tempfile.TemporaryDirectory() as tmp:
    case = Path(tmp) / "pass.sh"
    case.write_text("exit 0\n")
    assert run_with_closed_log([runner, "-j2", "/bin/sh", case, case], tmp) != 0
    assert not list(Path(tmp).glob("clutch-run.*")), "runner left its work directory behind"

rex = os.environ.get("CLUTCH_TEST_REX") or shutil.which("rex")
if rex:
    # The first write after server.status succeeds is a shell builtin. Dash
    # ordinarily dies on SIGPIPE there without calling its EXIT trap.
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
        script = runner.parent / "rex_meta_spec.lua"
        shell = shutil.which("dash") or "/bin/sh"
        code = run_with_closed_log([shell, runner, "rex", script], tmp, CLUTCH_TEST_REX=rex)
        assert code == 141, f"expected the runner to handle SIGPIPE, got {code}"
        assert not list(Path(tmp).iterdir()), "runner left scratch server state behind"
else:
    print("SKIP scratch server cleanup: set CLUTCH_TEST_REX to a Rex binary")
