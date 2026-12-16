"""Run the Windows Rex suite, or named files, with one private server per worker.

Use native Python so Git Bash cannot rewrite paths, pipe addresses or arguments.
Config loads, bootstrap and promotion run first and alone. Tests use relative
paths with forward slashes because Lua headers use /tests/ to locate the repo.
"""

import argparse
from collections import deque
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
TESTS = ROOT / "tests"

# These run only under standalone Lua or explicitly skip Windows.
OTHER_RUNTIMES = {"action_timeout", "bootstrap", "fs_mkdir", "hold_handshake"}


def suite(files):
    specs = {p.name: p for p in TESTS.glob("*_spec.lua")}
    if files:
        names = {Path(f).name for f in files}
    else:
        excluded = {name + "_spec.lua" for name in OTHER_RUNTIMES}
        stale = excluded - specs.keys()
        if stale:
            raise SystemExit(f"Stale Windows exclusions: {sorted(stale)}")
        names = specs.keys() - excluded
    if not names or names - specs.keys():
        raise SystemExit(f"Empty selection or unknown tests: {sorted(names - specs.keys())}")
    cases = []
    for name in names:
        config = any(line.startswith("-- clutch-test: config-load")
                     for line in specs[name].read_text(encoding="utf-8").splitlines())
        cases.append(("config" if config else "do", "tests/" + name))
    return sorted(cases, key=lambda case: (not serial(case), case))


def serial(case):
    mode, path = case
    # Bootstrap runs nested config checks. Git for Windows can render the same
    # junction target as /tmp/... or /c/... when workers have different TEMP
    # directories, breaking the promotion test's before/after comparison.
    return mode == "config" or path in {"tests/win_bootstrap_spec.lua", "tests/promote_spec.lua"}


def environment(base, cli):
    env = os.environ.copy()
    for key in ("REX_SESSION", "REX_BLOCK", "REX_CLIENT", "REX_CONFIG"):
        env.pop(key, None)
    env["REX_SERVER"] = "npipe:////./pipe/clutch-" + uuid.uuid4().hex
    env["REX_BIN_DIR"] = str(cli.parent)
    env["PATH"] = str(cli.parent) + os.pathsep + env.get("PATH", "")
    for key, folder in {
        "HOME": "home", "USERPROFILE": "home", "APPDATA": "roaming",
        "LOCALAPPDATA": "local", "TEMP": "tmp", "TMP": "tmp",
        "XDG_CONFIG_HOME": "config", "XDG_DATA_HOME": "data", "XDG_STATE_HOME": "state",
    }.items():
        path = base / folder
        path.mkdir(exist_ok=True)
        env[key] = str(path)
    return env


def worker(cases, cli, base, console):
    env = environment(base, cli)
    config = base / "config" / "rex" / "init.lua"
    config.parent.mkdir()
    config.write_text("return\n", encoding="utf-8")
    pipe = env["REX_SERVER"]

    def api(method):
        return subprocess.run(
            [cli, "--autostart=false", "api", "call", method], env=env, cwd=ROOT,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10,
        ).returncode

    failed = []
    log = base / "server.log"
    with log.open("wb") as output:
        server = subprocess.Popen(
            [cli, "server", "run", "--listen", pipe, "--state-dir", base / "server-state",
             "--restore=false", "--config", config],
            # Ctrl-C belongs to the runner. The server shuts down via its pipe.
            creationflags=getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0),
            env=env, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
        )
    try:
        deadline = time.monotonic() + 20
        while server.poll() is None and time.monotonic() < deadline:
            if api("server.status") == 0:
                break
            time.sleep(0.1)
        else:
            raise RuntimeError(f"Scratch server failed to start: {log.read_text(errors='replace')}")
        for mode, path in cases:
            if server.poll() is not None:
                raise RuntimeError("Scratch server exited during suite")
            args = ["config", "check"] if mode == "config" else ["--autostart=false", "do"]
            with console:
                print(f"==> rex {mode} {path}", flush=True)
            start = time.monotonic()
            # A grandchild can inherit a pipe and hold it open after the CLI times out.
            # A file also keeps partial output available if the test hangs.
            output_path = base / (Path(path).stem + ".log")
            try:
                with output_path.open("wb") as output:
                    result = subprocess.run([cli, *args, path], cwd=ROOT, env=env,
                                            stdout=output, stderr=subprocess.STDOUT, timeout=300)
            except subprocess.TimeoutExpired:
                outcome = "timed out"
                failed.append(path)
            else:
                outcome = f"exit {result.returncode}"
                if result.returncode:
                    failed.append(path)
            elapsed = time.monotonic() - start
            with console:
                if path in failed or mode == "do":
                    print(output_path.read_text(encoding="utf-8", errors="replace"), flush=True)
                print(f"<== {outcome}  {elapsed:.2f}s  {path}", flush=True)
    finally:
        # Only address the unique pipe owned by this invocation, even on failure.
        try:
            if server.poll() is None:
                api("server.stop")
        finally:
            try:
                status = server.wait(timeout=15)
            except subprocess.TimeoutExpired as exc:
                # Only the child handle returned by Popen, never a name or a PID lookup.
                server.kill()
                server.wait()
                raise RuntimeError(f"Scratch server did not stop on {pipe}, forced exit") from exc
            if status:
                raise RuntimeError(f"Scratch server failed: {log.read_text(errors='replace')}")
    return failed


def run(cases, cli, base, jobs=1):
    console = threading.Lock()
    scripts = [case for case in cases if not serial(case)]
    jobs = min(jobs, len(scripts))
    if jobs <= 1:
        failed = worker(cases, cli, base, console)
    else:
        first = [case for case in cases if serial(case)]
        failed = worker(first, cli, base, console) if first else []

        # Claim one file at a time so long Git fixtures don't stall one worker.
        pending = deque(scripts)
        claim = threading.Lock()

        def remaining():
            while True:
                with claim:
                    if not pending:
                        return
                    case = pending.popleft()
                yield case

        with ThreadPoolExecutor(max_workers=jobs) as pool:
            try:
                futures = []
                for i in range(jobs):
                    folder = base / str(i)
                    folder.mkdir()
                    futures.append(pool.submit(worker, remaining(), cli, folder, console))
                for future in as_completed(futures):
                    failed.extend(future.result())
            finally:
                # On interrupt or server failure let in-flight files finish and
                # each worker shut down its own server before leaving the pool.
                with claim:
                    pending.clear()
    failed.sort()
    print(f"Rex: {len(cases)} files, {len(failed)} failed", *failed, sep="\n")
    return int(bool(failed))


def main():
    sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="show the selected files without running Rex")
    parser.add_argument("-j", "--jobs", type=int, choices=(1, 2, 3), default=1,
                        help="parallel script workers after serial tests (default: 1)")
    parser.add_argument("files", nargs="*", help="spec files to run instead of the default selection")
    args = parser.parse_args()
    cases = suite(args.files)
    if args.list:
        for mode, path in cases:
            print(mode, path)
        return 0
    if os.name != "nt":
        parser.error("use tests/run.sh outside Windows")
    cli = shutil.which(os.environ.get("CLUTCH_TEST_REX") or "rex.exe")
    if not cli:
        parser.error("rex.exe not found")
    base = Path(tempfile.mkdtemp(prefix="cr-"))
    try:
        status = run(cases, Path(cli).resolve(), base, args.jobs)
    except BaseException:
        print(f"Kept server log and fixtures in {base}")
        raise
    if status:
        print(f"Kept failed fixtures in {base}")
    else:
        shutil.rmtree(base)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
