#!/usr/bin/env python3
"""List the names that each function of Rex's Lua API uses, read out of the Rex binary.

    python3 tools/rex_api_strings.py REX_BINARY [VERSION] > meta/rex_api_strings.txt
    python3 tools/rex_api_strings.py --diff OLD NEW

The stub check (tools/rex_api_check.lua) can't see positional arguments, results, or the fields of
some tables. A new one usually brings a new name, such as an option, so comparing two versions'
lists says which function to look at. A name here is a lead, not proof: it can be a Lua field, a
server method's argument, or a word of a log message. Try the function before changing the stubs.

Rex is a Go program. Its function table (pclntab) names every function, and the code of a function
loads a string constant as an address and a length, in two registers next to each other. A short
string can be compared without its constant, four or eight letters at a time; such a piece is
listed as `~piece`. Only arm64 Mach-O binaries (Rex for macOS on Apple silicon) are read; for any other file
this exits with 3 and writes nothing to standard output.
"""

import re
import struct
import sys

PACKAGE = "go.superlogical.com/rex/internal/script"
NAME = re.compile(rb"[a-z][a-z0-9]*(?:[_.-][a-z0-9]+)*")
# The start of a Go function that checks its stack: ldr x16, [x28, #16]
STACK_CHECK = struct.pack("<I", 0xF9400B90)


class Unsupported(Exception):
    """The file isn't a binary this can read."""


class Binary:
    """The parts of an arm64 Mach-O file that hold code, constants, and the function table."""

    def __init__(self, data):
        if data[:8] != struct.pack("<II", 0xFEEDFACF, 0x0100000C):
            raise Unsupported("not an arm64 Mach-O file")
        self.data = data
        self.segments = []
        self.sections = {}
        offset = 32
        for _ in range(struct.unpack_from("<I", data, 16)[0]):
            command, size = struct.unpack_from("<II", data, offset)
            if command == 0x19:  # LC_SEGMENT_64
                address, _, start, length = struct.unpack_from("<QQQQ", data, offset + 24)
                self.segments.append((address, length, start))
                for index in range(struct.unpack_from("<I", data, offset + 64)[0]):
                    entry = offset + 72 + 80 * index
                    name = data[entry : entry + 16].rstrip(b"\0").decode()
                    self.sections[name] = struct.unpack_from("<QQI", data, entry + 32)
            offset += size

    def read(self, address, length):
        for start, size, offset in self.segments:
            if start <= address and address + length <= start + size:
                return self.data[offset + address - start : offset + address - start + length]
        return b""

    def section(self, name):
        if name not in self.sections:
            raise Unsupported(f"no {name} section")
        address, size, offset = self.sections[name]
        return address, self.data[offset : offset + size]


def function_table(table):
    """Each function's offset in the code and its name, in order."""
    if len(table) < 72 or struct.unpack_from("<I", table)[0] not in (0xFFFFFFF0, 0xFFFFFFF1):
        raise Unsupported("unknown function table")
    count = struct.unpack_from("<Q", table, 8)[0]
    names, entries = struct.unpack_from("<Q", table, 32)[0], struct.unpack_from("<Q", table, 64)[0]
    functions = []
    for index in range(count):
        start, info = struct.unpack_from("<II", table, entries + 8 * index)
        name = names + struct.unpack_from("<i", table, entries + info + 4)[0]
        functions.append((start, table[name : table.index(b"\0", name)].decode()))
    end = struct.unpack_from("<I", table, entries + 8 * count)[0]
    return functions, end


def code_start(functions, address, text):
    """The address that the function table counts from, which it doesn't say.

    It is the one at which the most functions start with a stack check.
    """
    checks = set()
    at = text.find(STACK_CHECK)
    while at >= 0:
        if at % 4 == 0:
            checks.add(at)
        at = text.find(STACK_CHECK, at + 1)
    step = max(1, len(functions) // 400)
    sample = [start for start, _ in functions[::step]]
    best, hits = 0, 0
    for anchor in sample[:: max(1, len(sample) // 8)]:
        for check in checks:
            shift = check - anchor
            if sum(start + shift in checks for start in sample[:12]) >= 4:
                found = sum(start + shift in checks for start in sample)
                if found > hits:
                    best, hits = shift, found
    if hits * 2 < len(sample):
        raise Unsupported("can't tell where its functions start")
    return address + best


def moved_constant(word):
    """The register and value of an instruction that sets a register to a small number."""
    if word & 0xFFE00000 in (0xD2800000, 0x52800000):  # movz
        return word & 31, word >> 5 & 0xFFFF
    if word & 0x7F8003E0 == 0x320003E0:  # orr with the zero register
        wide, rotate, ones = word >> 22 & 1, word >> 16 & 63, (word >> 10 & 63) + 1
        if (wide or word >> 31 == 0) and ones < 64:
            size = 64 if wide else 32
            value = (1 << ones) - 1
            value = (value >> rotate | value << (size - rotate)) & ((1 << size) - 1)
            return word & 31, value
    return None


def names_in(binary, address, end):
    """The names that the code from `address` to `end` uses."""
    code = binary.read(address, end - address)
    words = struct.unpack(f"<{len(code) // 4}I", code)
    constants = [moved_constant(word) for word in words]
    found, pages, pieces = set(), {}, {}
    for index, word in enumerate(words):
        register = word & 31
        if word & 0x9F000000 == 0x90000000:  # adrp
            page = (word >> 5 & 0x7FFFF) << 2 | word >> 29 & 3
            page -= (page >> 20) << 21
            pages[register] = (address + 4 * index & ~0xFFF) + (page << 12)
        elif word & 0xFFC00000 == 0x91000000 and word >> 5 & 31 in pages:  # add
            pointer = pages[word >> 5 & 31] + (word >> 10 & 0xFFF)
            near = constants[index + 1 : index + 7] + constants[max(0, index - 6) : index][::-1]
            length = next((value for to, value in filter(None, near) if to == register + 1), 0)
            text = binary.read(pointer, length) if 2 <= length <= 60 else b""
            if NAME.fullmatch(text):
                found.add(text.decode())
        elif word & 0xFF800000 in (0xD2800000, 0xF2800000):  # movz, then movk for the rest
            value = (word >> 5 & 0xFFFF) << 16 * (word >> 21 & 3)
            pieces[register] = value | (pieces.get(register, 0) if word & 0x20000000 else 0)
            text = pieces[register].to_bytes(8, "little").rstrip(b"\0")
            if len(text) in (4, 8) and re.fullmatch(rb"[a-z_]+", text):
                found.add("~" + text.decode())
    return found


def function_name(name):
    """The name without its package path, and a closure's as the function it is in."""
    name = name.removeprefix(PACKAGE).lstrip("./")
    return re.sub(r"(?:\.func\d+|\.gowrap\d+|\.deferwrap\d+|-range\d+|-fm|\.\d+)+$", "", name)


def list_names(data):
    binary = Binary(data)
    functions, end = function_table(binary.section("__gopclntab")[1])
    start = code_start(functions, *binary.section("__text"))
    names = {}
    ends = [offset for offset, _ in functions[1:]] + [end]
    for (offset, name), stop in zip(functions, ends):
        if re.match(re.escape(PACKAGE) + r"[./]", name):
            names.setdefault(function_name(name), set()).update(
                names_in(binary, start + offset, start + stop)
            )
    if not any(names.values()):
        raise Unsupported(f"no names in {PACKAGE}")
    return names


def parse(text):
    """The function and name pairs of a list this wrote."""
    pairs = set()
    for line in text.splitlines():
        function, _, names = line.partition(": ")
        if not line.startswith("#"):
            pairs.update((function, name) for name in names.split())
    return pairs


def diff(old, new):
    """What a list has that another doesn't, a line for each function."""
    lines = []
    for sign, pairs in (("+", parse(new) - parse(old)), ("-", parse(old) - parse(new))):
        for function in sorted({function for function, _ in pairs}):
            names = sorted(name for other, name in pairs if other == function)
            lines.append(f"{sign} {function}: {' '.join(names)}")
    return lines


def main(arguments):
    if len(arguments) == 3 and arguments[0] == "--diff":
        texts = [open(path, encoding="utf-8").read() for path in arguments[1:]]
        print("".join(line + "\n" for line in diff(*texts)), end="")
        return 0
    if not 1 <= len(arguments) <= 2 or arguments[0].startswith("-"):
        print(__doc__, file=sys.stderr)
        return 2
    try:
        with open(arguments[0], "rb") as file:
            names = list_names(file.read())
    except (Unsupported, struct.error, ValueError) as error:
        print(f"{arguments[0]}: {error}", file=sys.stderr)
        return 3
    version = f" ({arguments[1]})" if len(arguments) == 2 else ""
    print(f"# Generated by tools/rex_api_strings.py from the Rex binary{version}.")
    print("# Do not edit: run tools/update-rex-meta.sh instead.")
    for function in sorted(names):
        if names[function]:
            print(f"{function}: {' '.join(sorted(names[function]))}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
