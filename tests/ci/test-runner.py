"""The parallel runner: a closed log pipe must release both the workers and the scratch Rex
server, and each file must run once."""

import contextlib
import os
import shutil
import signal
import stat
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

# Each file runs once, whatever `mkdir` answers. The one in uutils coreutils (Ubuntu since
# 25.10) exits 0 when another process creates the directory at the same moment, so a worker
# can't take a file by creating a directory. This `mkdir` exits 0 for every worker.
with tempfile.TemporaryDirectory() as tmp:
    bin_dir = Path(tmp) / "bin"
    bin_dir.mkdir()
    mkdir = bin_dir / "mkdir"
    mkdir.write_text(f'#!/bin/sh\nexec {shutil.which("mkdir")} -p "$@"\n')
    mkdir.chmod(mkdir.stat().st_mode | stat.S_IXUSR)
    ran = Path(tmp) / "ran"
    cases = []
    for n in range(4):
        case = Path(tmp) / f"case{n}.sh"
        case.write_text('echo "$0" >> "$RAN"\n')
        cases.append(str(case))
    proc = subprocess.run(
        [runner, "-j4", "/bin/sh", *cases],
        env={
            **os.environ,
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "TMPDIR": tmp,
            "RAN": str(ran),
        },
        stderr=subprocess.PIPE,
        text=True,
        timeout=60,
    )
    assert sorted(ran.read_text().split()) == cases, f"a file ran more than once:\n{proc.stderr}"
    assert proc.returncode == 0, f"runner exited {proc.returncode}:\n{proc.stderr}"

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
