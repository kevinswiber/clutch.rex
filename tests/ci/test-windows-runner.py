"""Check Windows suite selection, failure propagation and pipe isolation without starting Rex."""

import io
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import threading
import unittest
from unittest.mock import Mock, call, patch

runner = runpy.run_path(str(Path(__file__).resolve().parents[1] / "run-windows.py"))


class WindowsRunnerTest(unittest.TestCase):
    def test_selection(self):
        cases = runner["suite"]([])
        self.assertEqual(len(cases), len(set(cases)))
        configs = sorted(case for case in cases if case[0] == "config")
        alone = [("do", "tests/promote_spec.lua"), ("do", "tests/win_bootstrap_spec.lua")]
        scripts = sorted(case for case in cases if case[0] == "do" and case not in alone)
        self.assertEqual(cases, configs + alone + scripts)
        for name in ("strict_load", "strict_load_files", "strict_load_status",
                     "strict_read", "strict_read_active", "strict_read_lazy", "strict_read_nested",
                     "strict_read_plugin", "build_load", "build_auto", "install_missing"):
            self.assertIn(("config", f"tests/{name}_spec.lua"), cases)
        specs = {p.name for p in runner["TESTS"].glob("*_spec.lua")}
        self.assertEqual(specs - {Path(path).name for _, path in cases}, {
            "action_timeout_spec.lua", "bootstrap_spec.lua", "fs_mkdir_spec.lua", "hold_handshake_spec.lua",
        })
        self.assertIn(("do", "tests/script_spec.lua"), cases)
        self.assertIn(("do", "tests/win_fs_spec.lua"), cases)
        self.assertIn(("do", "tests/shell_hooks_spec.lua"), cases)
        self.assertEqual(runner["suite"](["shell_review_spec.lua"]),
                         [("do", "tests/shell_review_spec.lua")])
        with self.assertRaises(SystemExit):
            runner["suite"](["missing_spec.lua"])

    def test_server(self):
        for interrupted in (False, True):
            with self.subTest(interrupted=interrupted), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp)
                cli = base / "rex.exe"
                calls = []

                def invoke(argv, **kwargs):
                    calls.append(argv[1:])
                    self.assertEqual(kwargs["env"]["REX_SERVER"], pipe)
                    if interrupted and argv[1] == "config":
                        raise KeyboardInterrupt
                    return subprocess.CompletedProcess(argv, int(argv[1] == "config"), b"")

                with patch("builtins.print"), patch.dict(os.environ, REX_SERVER="live", REX_SESSION="live"), \
                        patch("subprocess.CREATE_NEW_PROCESS_GROUP", 512, create=True), \
                        patch("subprocess.Popen") as start, patch("subprocess.run", side_effect=invoke):
                    server = start.return_value
                    server.poll.return_value = None
                    server.wait.return_value = 0

                    def launch(argv, **kwargs):
                        nonlocal pipe
                        self.assertEqual(kwargs["creationflags"], 512)
                        pipe = kwargs["env"]["REX_SERVER"]
                        self.assertTrue(pipe.startswith("npipe:////./pipe/clutch-"))
                        self.assertEqual(argv[argv.index("--listen") + 1], pipe)
                        self.assertNotIn("REX_SESSION", kwargs["env"])
                        self.assertTrue(Path(kwargs["env"]["TEMP"]).is_relative_to(base))
                        return server

                    pipe = None
                    start.side_effect = launch
                    cases = runner["suite"](["win_fs_spec.lua", "strict_load_spec.lua"])
                    if interrupted:
                        with self.assertRaises(KeyboardInterrupt):
                            runner["run"](cases, cli, base)
                    else:
                        self.assertEqual(runner["run"](cases, cli, base), 1)
                    api = ["--autostart=false", "api", "call"]
                    expected = [api + ["server.status"], ["config", "check", "tests/strict_load_spec.lua"]]
                    if not interrupted:
                        expected.append(["--autostart=false", "do", "tests/win_fs_spec.lua"])
                    self.assertEqual(calls, expected + [api + ["server.stop"]])
                    server.wait.assert_called_once_with(timeout=15)
                    server.kill.assert_not_called()
                    self.assertEqual(os.environ["REX_SERVER"], "live")

    def test_parallel_workers(self):
        cases = runner["suite"](["strict_load_spec.lua", "win_bootstrap_spec.lua", "build_spec.lua",
                                 "git_spec.lua", "job_spec.lua", "win_fs_spec.lua", "win_spec.lua"])
        servers = {}
        events = []
        barrier = threading.Barrier(3, timeout=10)

        def launch(argv, **kwargs):
            env = kwargs["env"]
            pipe = env["REX_SERVER"]
            self.assertEqual(argv[argv.index("--listen") + 1], pipe)
            server = Mock()
            server.poll.return_value = None
            server.wait.return_value = 0
            servers[pipe] = (server, env)
            return server

        def invoke(argv, **kwargs):
            env = kwargs["env"]
            pipe = env["REX_SERVER"]
            self.assertEqual(env, servers[pipe][1])
            name = argv[-1]
            events.append((name, pipe))
            # All three must be active at once. The last two files need no barrier.
            if name in [path for _, path in cases[2:5]]:
                barrier.wait()
            if name == "tests/git_spec.lua":
                kwargs["stdout"].write(b"partial git log")
                raise subprocess.TimeoutExpired(argv, 300)
            return subprocess.CompletedProcess(argv, int(name in (cases[0][1], "tests/win_spec.lua")))

        with tempfile.TemporaryDirectory() as tmp, patch("subprocess.Popen", side_effect=launch), \
                patch("subprocess.run", side_effect=invoke), patch("sys.stdout", new_callable=io.StringIO) as out:
            self.assertEqual(runner["run"](cases, Path(tmp) / "rex.exe", Path(tmp), jobs=3), 1)
            self.assertEqual(len(servers), 4)
            for key in ("HOME", "TEMP", "XDG_STATE_HOME"):
                self.assertEqual(len({env[key] for _, env in servers.values()}), 4)
            first = events[0][1]
            self.assertEqual(events[:4], [(name, first) for name in
                                          ("server.status", cases[0][1], cases[1][1], "server.stop")])
            self.assertCountEqual([name for name, _ in events if name.endswith(".lua")],
                                  [path for _, path in cases])
            for pipe, (server, _) in servers.items():
                calls = [name for name, address in events if address == pipe]
                self.assertEqual(calls[0], "server.status")
                self.assertEqual(calls[-1], "server.stop")
                self.assertEqual(calls.count("server.stop"), 1)
                server.wait.assert_called_once_with(timeout=15)
            self.assertIn("partial git log", out.getvalue())
            self.assertIn("7 files, 3 failed\ntests/git_spec.lua\ntests/strict_load_spec.lua\ntests/win_spec.lua",
                          out.getvalue())

    def test_parallel_server_failure(self):
        cases = runner["suite"](["win_fs_spec.lua", "win_spec.lua"])
        barrier = threading.Barrier(2, timeout=10)
        stopped = []

        def invoke(argv, **kwargs):
            if argv[-1] == "server.status":
                barrier.wait()
            elif argv[-1] == "server.stop":
                stopped.append(kwargs["env"]["REX_SERVER"])
                raise subprocess.TimeoutExpired(argv, 10)
            return subprocess.CompletedProcess(argv, 0)

        with tempfile.TemporaryDirectory() as tmp, patch("subprocess.Popen") as start, \
                patch("subprocess.run", side_effect=invoke), patch("builtins.print"):
            start.return_value.poll.return_value = None
            start.return_value.wait.return_value = 0
            with self.assertRaises(subprocess.TimeoutExpired):
                runner["run"](cases, Path(tmp) / "rex.exe", Path(tmp), jobs=3)
            self.assertEqual(len(set(stopped)), 2)
            self.assertEqual(start.return_value.wait.call_count, 2)

    def test_legacy_stdout(self):
        data = io.BytesIO()
        with io.TextIOWrapper(data, encoding="ascii") as stream, patch("sys.stdout", stream), \
                patch("sys.argv", ["run-windows.py", "--list"]), \
                patch.dict(runner["main"].__globals__, suite=lambda _: [("do", "✓")]):
            self.assertEqual(runner["main"](), 0)
            stream.flush()
            self.assertEqual(data.getvalue().decode("utf-8").strip(), "do ✓")

    def test_file_timeout_reports_partial_log_and_continues(self):
        with tempfile.TemporaryDirectory() as tmp, patch("subprocess.Popen") as start, \
                patch("sys.stdout", new_callable=io.StringIO) as console:
            server = start.return_value
            server.poll.return_value = None
            server.wait.return_value = 0
            cases = [("config", "tests/strict_load_spec.lua"), ("do", "tests/win_spec.lua")]

            def invoke(argv, **kwargs):
                if argv[-1] == cases[0][1]:
                    self.assertEqual(kwargs["timeout"], 300)
                    kwargs["stdout"].write(b"last checkpoint")
                    raise subprocess.TimeoutExpired(argv, 300)
                return subprocess.CompletedProcess(argv, 0)

            with patch("subprocess.run", side_effect=invoke) as run:
                self.assertEqual(runner["run"](cases, Path(tmp) / "rex.exe", Path(tmp)), 1)
            self.assertEqual([c.args[0][-1] for c in run.call_args_list],
                             ["server.status", cases[0][1], cases[1][1], "server.stop"])
            output = console.getvalue()
            self.assertIn("last checkpoint", output)
            self.assertIn("<== timed out", output)
            self.assertIn("2 files, 1 failed\ntests/strict_load_spec.lua", output)

    def test_server_timeouts(self):
        for timeout in ("server.status", "server.stop", "wait", "stop and wait"):
            with self.subTest(timeout=timeout), tempfile.TemporaryDirectory() as tmp, \
                    patch("builtins.print"), patch("subprocess.Popen") as start:
                base = Path(tmp)
                server = start.return_value
                server.poll.return_value = None
                stuck = timeout in ("wait", "stop and wait")
                server.wait.side_effect = [subprocess.TimeoutExpired("rex", 15), 1] if stuck else [0]
                calls = []

                def invoke(argv, **kwargs):
                    calls.append(argv[-1])
                    self.assertEqual(kwargs["env"]["REX_SERVER"], start.call_args.kwargs["env"]["REX_SERVER"])
                    self.assertEqual(kwargs["timeout"], 300 if argv[-1].endswith(".lua") else 10)
                    if argv[-1] == timeout or (timeout == "stop and wait" and argv[-1] == "server.stop"):
                        raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
                    return subprocess.CompletedProcess(argv, 0)

                with patch("subprocess.run", side_effect=invoke), \
                        self.assertRaises(RuntimeError if stuck else subprocess.TimeoutExpired):
                    runner["run"]([("do", "tests/win_spec.lua")], base / "rex.exe", base)
                self.assertEqual(calls[-1], "server.stop")
                expected = [call.wait(timeout=15)]
                if stuck:
                    expected.extend([call.kill(), call.wait()])
                self.assertEqual([c for c in server.method_calls if c[0] != "poll"], expected)


if __name__ == "__main__":
    unittest.main()
