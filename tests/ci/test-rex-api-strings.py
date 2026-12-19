"""Read names out of a small made-up arm64 Mach-O file laid out as Go lays out Rex."""

from pathlib import Path
import struct
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
tool = root / "tools/rex_api_strings.py"
package = "go.superlogical.com/rex/internal/script"
BASE, TEXT, CONSTANTS, TABLE = 0x100000000, 0x1000, 0x8000, 0x9000
# Go's own code comes after some of C's, and the function table counts from where it starts.
GO = 0x240


def load(constants, at, text, register):
    """adrp and add for the address of `text`, and movz for its length in the next register."""
    target = BASE + CONSTANTS + constants.index(text.encode())
    pages = (target >> 12) - (at >> 12)
    return [
        0x90000000 | (pages & 3) << 29 | (pages >> 2) << 5 | register,
        0x91000000 | (target & 0xFFF) << 10 | register << 5 | register,
        0xD2800000 | len(text) << 5 | register + 1,
    ]


def binary(functions):
    """A Mach-O file with these functions, given as a name, strings, and an inline piece."""
    constants = b"".join(
        text.encode() for _, texts, _ in functions for text in texts
    )
    code, table, names = b"", [], b""
    for name, texts, piece in functions:
        table.append((len(code), len(names)))
        names += name.encode() + b"\0"
        words = [0xF9400B90]
        for text in texts:
            words += load(constants, BASE + TEXT + GO + len(code) + 4 * len(words), text, 1)
        if piece:
            low, high = struct.unpack("<HH", piece.encode())
            words += [0xD2800000 | low << 5 | 9, 0xF2A00000 | high << 5 | 9]
        words.append(0xD65F03C0)
        words += [0xD503201F] * (-len(words) % 4)
        code += struct.pack(f"<{len(words)}I", *words)
    entries = 72 + len(names) + (-len(names) % 8)
    infos = 8 * len(table) + 8
    index = b"".join(struct.pack("<II", at, infos + 8 * i) for i, (at, _) in enumerate(table))
    index += struct.pack("<II", len(code), 0)
    index += b"".join(struct.pack("<Ii", at, name) for at, name in table)
    header = struct.pack("<IHBB8Q", 0xFFFFFFF1, 0, 4, 8, len(table), 0, 0, 72, 0, 0, 0, entries)
    parts = {
        "__text": (TEXT, b"\x1f\x20\x03\xd5" * (GO // 4) + code),
        "__rodata": (CONSTANTS, constants),
        "__gopclntab": (TABLE, header + names.ljust(entries - 72, b"\0") + index),
    }
    size = TABLE + len(parts["__gopclntab"][1])
    commands = struct.pack(
        "<II16sQQQQIIII", 0x19, 72 + 80 * len(parts), b"__TEXT", BASE, size, 0, size, 5, 5, len(parts), 0
    )
    for name, (at, data) in parts.items():
        commands += struct.pack("<16s16sQQ8I", name.encode(), b"__TEXT", BASE + at, len(data), at, *[0] * 7)
    out = bytearray(size)
    out[: 32 + len(commands)] = (
        struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 1, len(commands), 0, 0) + commands
    )
    for at, data in parts.values():
        out[at : at + len(data)] = data
    return bytes(out)


def run(*arguments):
    return subprocess.run(
        [sys.executable, "-I", tool, *arguments], capture_output=True, text=True, timeout=30
    )


OTHERS = [(f"runtime.f{number}", ["word"] * (number % 5), None) for number in range(40)]
OLD = OTHERS + [
    (f"{package}.(*luaHost).block", ["rex.block", "Not a name"], None),
    (f"{package}.(*luaHost).block.func1", ["session"], None),
    (f"{package}/plugindecl.specName", ["name"], None),
    (f"{package}er.other", ["elsewhere"], None),
]
NEW = [*OLD]
NEW[41] = (f"{package}.(*luaHost).block.func2.1", ["session", "window_id"], "type")
NEW[42] = (f"{package}/plugindecl.specName", ["label"], None)

with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    lists = []
    for label, functions in (("old", OLD), ("new", NEW)):
        (work / label).write_bytes(binary(functions))
        result = run(work / label, f"rex {label}")
        assert result.returncode == 0, result.stderr
        assert f"(rex {label})" in result.stdout.splitlines()[0], result.stdout
        lists.append([line for line in result.stdout.splitlines() if not line.startswith("#")])
        (work / f"{label}.txt").write_text(result.stdout)
    assert lists[0] == ["(*luaHost).block: rex.block session", "plugindecl.specName: name"], lists[0]
    assert lists[1] == [
        "(*luaHost).block: rex.block session window_id ~type",
        "plugindecl.specName: label",
    ], lists[1]
    changes = run("--diff", work / "old.txt", work / "new.txt")
    assert changes.stdout.splitlines() == [
        "+ (*luaHost).block: window_id ~type",
        "+ plugindecl.specName: label",
        "- plugindecl.specName: name",
    ], changes.stdout
    assert run("--diff", work / "new.txt", work / "new.txt").stdout == ""

    # Nothing is written for a file it can't read, so the committed list stays.
    (work / "other").write_bytes(b"\x7fELF" + bytes(100))
    (work / "cut").write_bytes(binary(OLD)[:200])
    (work / "no-api").write_bytes(binary(OTHERS))
    for label in ("other", "cut", "no-api"):
        result = run(work / label)
        assert (result.returncode, result.stdout) == (3, ""), (label, result)
        assert "Traceback" not in result.stderr, result.stderr
