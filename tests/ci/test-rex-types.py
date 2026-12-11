"""Check the documented Lua calls and their expected diagnostics with the CI checker."""

import collections
import json
import shutil
import subprocess
import tempfile
from pathlib import Path


root = Path(__file__).resolve().parents[2]
fixture = (root / "tests/fixtures/rex_types.lua.in").read_text()
expected = collections.Counter(
    (number, line.partition("-- expect: ")[2])
    for number, line in enumerate(fixture.splitlines(), 1)
    if "-- expect: " in line
)
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    shutil.copytree(root / "meta", work / "meta")
    shutil.copy(root / ".luarc.json", work)
    (work / "calls.lua").write_text(fixture)
    report = work / "diagnostics.json"
    check = subprocess.run(
        [
            "lua-language-server",
            "--check=.",
            "--checklevel=Warning",
            "--check_format=json",
            f"--check_out_path={report}",
        ],
        cwd=work,
    )
    if check.returncode != 1 or not report.is_file():
        raise SystemExit(f"Expected a LuaLS diagnostic report and exit 1, got {check.returncode}")
    diagnostics = json.loads(report.read_text())
    for path in diagnostics:
        if not path.endswith("/calls.lua"):
            raise SystemExit(f"Unexpected diagnostics in {path}: {diagnostics[path]}")
    actual = collections.Counter(
        (entry["range"]["start"]["line"] + 1, entry["code"])
        for entries in diagnostics.values()
        for entry in entries
    )
    if actual != expected:
        raise SystemExit(f"Missing {expected - actual}\nUnexpected {actual - expected}\n{diagnostics}")
