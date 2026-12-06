#!/usr/bin/env python3
"""Add one memory window to the PCI host bridge's _CRS in a live DSDT.

The table is edited as bytes, so the result differs from the firmware's own
table only in the descriptor that was added and in the lengths that had to
grow around it. Nothing else is re-encoded.

Growing a buffer in AML means growing every length that encloses it. Miss one
and the enclosing Device or Scope ends early, the objects after it spill out of
their parent, and the table is quietly wrong: Linux will often still start, and
Windows will refuse the table and reset the machine. Which lengths enclose a
given byte cannot be read off the bytes with certainty, so this script proposes
a set, disassembles the result, and compares it against a disassembly of the
original. The only differences allowed are the revision stamp and the lines of
the descriptor being added. Anything else means the set was wrong, and it tries
a smaller one.

CC0 1.0.
"""

import argparse
import datetime
import difflib
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

ACPI_LIVE = "/sys/firmware/acpi/tables/DSDT"
IOMEM = "/proc/iomem"
CPUINFO = "/proc/cpuinfo"

BUFFER_OP = 0x11
SCOPE_OP = 0x10
METHOD_OP = 0x14
EXT_OP = 0x5B
EXT_CONTAINERS = {0x82: "Device", 0x83: "Processor", 0x84: "PowerRes",
                  0x85: "ThermalZone"}
END_TAG = 0x79
BUS_NUMBER_TAG = 0x88
QWORD_TAG = 0x8A

# Matching what the firmware's own producer windows declare, so the new one
# does not stand out: ResourceProducer, PosDecode, MinFixed, MaxFixed,
# Cacheable, ReadWrite, AddressRangeMemory.
GENERAL_FLAGS = 0x0C
TYPE_FLAGS = 0x03


def die(msg):
    sys.stderr.write("gen-dsdt: %s\n" % msg)
    sys.exit(1)


# --- package lengths -------------------------------------------------------

def pkg_read(buf, i):
    """Return (value, width) of the PkgLength starting at i."""
    lead = buf[i]
    width = ((lead >> 6) & 3) + 1
    if width == 1:
        return lead & 0x3F, 1
    value = lead & 0x0F
    for n in range(1, width):
        value |= buf[i + n] << (4 + 8 * (n - 1))
    return value, width


def pkg_width(value):
    if value <= 0x3F:
        return 1
    if value <= 0x0FFF:
        return 2
    if value <= 0x0FFFFF:
        return 3
    return 4


def pkg_write(buf, i, value, width):
    if pkg_width(value) > width:
        die("a package length needs more bytes than it had (%d -> %d). This "
            "table needs the iasl round-trip instead of a byte edit." %
            (width, pkg_width(value)))
    if width == 1:
        buf[i] = value & 0x3F
        return
    buf[i] = ((width - 1) << 6) | (value & 0x0F)
    for n in range(1, width):
        buf[i + n] = (value >> (4 + 8 * (n - 1))) & 0xFF


# --- finding the host bridge's resource buffer -----------------------------

def read_int(buf, i):
    """Return (value, total length) of a small integer constant at i."""
    op = buf[i]
    if op == 0x00:
        return 0, 1
    if op == 0x01:
        return 1, 1
    if op == 0x0A:
        return buf[i + 1], 2
    if op == 0x0B:
        return struct.unpack_from("<H", buf, i + 1)[0], 3
    if op == 0x0C:
        return struct.unpack_from("<I", buf, i + 1)[0], 5
    return None, 0


def find_crs_buffer(table):
    """Locate the buffer that holds a PCI host bridge's _CRS.

    A host bridge's resource template is the one that opens with a bus number
    range, which no other kind of device declares.
    """
    found = []
    for i in range(36, len(table) - 8):
        if table[i] != BUFFER_OP:
            continue
        try:
            pkglen, pkgw = pkg_read(table, i + 1)
        except IndexError:
            continue
        size, sizew = read_int(table, i + 1 + pkgw)
        if size is None or size < 8:
            continue
        data = i + 1 + pkgw + sizew
        if data + size != i + 1 + pkglen:
            continue                      # declared size and package disagree
        if table[data] != BUS_NUMBER_TAG:
            continue
        if table[data + size - 2] != END_TAG:
            continue
        found.append({"op": i, "pkg_at": i + 1, "pkg": pkglen, "pkg_w": pkgw,
                      "size_at": i + 1 + pkgw, "size": size, "size_w": sizew,
                      "data": data, "end_tag": data + size - 2})
    if not found:
        die("no PCI host bridge resource template found in this table")
    if len(found) > 1:
        die("found %d host bridge resource templates at %s; this script "
            "handles one" % (len(found), ", ".join(hex(f["op"]) for f in found)))
    return found[0]


def enclosing_chain(table, target):
    """Package lengths that plausibly enclose `target`, outermost first.

    Every candidate here is a guess. The verification step decides which of
    them are real.
    """
    cands = []
    for i in range(target - 1, 35, -1):
        if table[i] == EXT_OP and table[i + 1] in EXT_CONTAINERS:
            at = i + 2
            kind = EXT_CONTAINERS[table[i + 1]]
        elif table[i] in (SCOPE_OP, METHOD_OP):
            at = i + 1
            kind = "Scope" if table[i] == SCOPE_OP else "Method"
        else:
            continue
        try:
            value, width = pkg_read(table, at)
        except IndexError:
            continue
        end = at + value
        if not (at + width < target < end) or end > len(table):
            continue
        cands.append({"kind": kind, "op": i, "at": at,
                      "value": value, "width": width, "end": end})
    cands.sort(key=lambda c: c["op"])

    chain = []
    for c in cands:
        if chain and not (c["op"] > chain[-1]["at"] + chain[-1]["width"]
                          and c["end"] <= chain[-1]["end"]):
            continue                      # does not nest inside the last one
        chain.append(c)
    return chain


# --- building the descriptor ----------------------------------------------

def qword_memory(base, size):
    body = struct.pack("<QQQQQ", 0, base, base + size - 1, 0, size)
    return bytes([QWORD_TAG]) + struct.pack("<H", 3 + len(body)) + \
        bytes([0x00, GENERAL_FLAGS, TYPE_FLAGS]) + body


def build(table, crs, chain, descriptor, revision):
    grow = len(descriptor)
    out = bytearray(table[:crs["end_tag"]]) + descriptor + \
        bytearray(table[crs["end_tag"]:])
    pkg_write(out, crs["pkg_at"], crs["pkg"] + grow, crs["pkg_w"])
    if crs["size_w"] == 2:
        out[crs["size_at"] + 1] = crs["size"] + grow
    elif crs["size_w"] == 3:
        struct.pack_into("<H", out, crs["size_at"] + 1, crs["size"] + grow)
    elif crs["size_w"] == 5:
        struct.pack_into("<I", out, crs["size_at"] + 1, crs["size"] + grow)
    else:
        die("the resource buffer declares its size in a form this script "
            "cannot grow")
    for c in chain:
        pkg_write(out, c["at"], c["value"] + grow, c["width"])
    struct.pack_into("<I", out, 4, len(out))
    struct.pack_into("<I", out, 24, revision)
    out[9] = 0
    out[9] = (0x100 - (sum(out) & 0xFF)) & 0xFF
    return bytes(out)


# --- verification ----------------------------------------------------------

def disassemble(blob, workdir, stem):
    path = os.path.join(workdir, stem + ".aml")
    with open(path, "wb") as fh:
        fh.write(blob)
    # iasl overwrites its input when it writes the compiled form, so give it a
    # copy it is welcome to destroy.
    subprocess.run(["iasl", "-d", path], cwd=workdir,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    dsl = os.path.join(workdir, stem + ".dsl")
    if not os.path.exists(dsl):
        return None
    with open(dsl, "r", errors="replace") as fh:
        lines = fh.readlines()
    # iasl opens its output with a comment block naming the input file and
    # repeating the header fields, all of which differ by design.
    for n, line in enumerate(lines):
        if DEFBLOCK.match(line.strip()):
            return lines[n:]
    return lines


DEFBLOCK = re.compile(r'^DefinitionBlock\s*\(')

# The lines iasl emits for the descriptor being added, and nothing else.
ADDED_OK = re.compile(
    r'^(QWordMemory \('
    r'|0x[0-9A-F]{16},\s*//\s*'
    r'(Granularity|Range Minimum|Range Maximum|Translation Offset|Length)'
    r'|,,\s*,\s*AddressRangeMemory, TypeStatic\))')


def unexpected_changes(before, after):
    """Lines that changed for reasons other than the edit we intended."""
    before = [l.rstrip("\n") for l in before]
    after = [l.rstrip("\n") for l in after]
    noise = []
    for line in difflib.unified_diff(before, after, n=0, lineterm=""):
        if line.startswith(("---", "+++", "@@")):
            continue
        body = line[1:].strip()
        if not body or DEFBLOCK.match(body):
            continue
        if line.startswith("+") and ADDED_OK.match(body):
            continue
        noise.append(line)
    return noise


# --- choosing the window ---------------------------------------------------

def physical_address_bits():
    try:
        with open(CPUINFO) as fh:
            for line in fh:
                if line.startswith("address sizes"):
                    return int(line.split(":")[1].split()[0])
    except (OSError, ValueError, IndexError):
        pass
    return 39


def highest_address_in_use(path=IOMEM):
    """The top of everything the kernel knows about: RAM, MMIO, all of it."""
    top = 0
    try:
        with open(path) as fh:
            for line in fh:
                span = line.split(":")[0].strip()
                if "-" not in span:
                    continue
                try:
                    top = max(top, int(span.split("-")[1], 16))
                except ValueError:
                    continue
    except OSError:
        return None
    return top


def choose_window(top, bits):
    """First naturally aligned window clear of everything, largest that fits.

    Being generous costs nothing: address space above the top of RAM is not a
    resource anyone else wants. Being aligned keeps the bridge arithmetic
    simple further down the line.
    """
    limit = (1 << bits) - 1
    for size in (64 << 30, 16 << 30, 4 << 30):
        base = (top + size) // size * size
        if base + size - 1 <= limit:
            return base, size
    return None, None


# --- main ------------------------------------------------------------------

def parse_size(text):
    text = text.strip().upper()
    mult = 1
    if text.endswith("G"):
        mult, text = 1 << 30, text[:-1]
    elif text.endswith("M"):
        mult, text = 1 << 20, text[:-1]
    elif text.endswith("K"):
        mult, text = 1 << 10, text[:-1]
    return int(text, 0) * mult


def main():
    today = int(datetime.date.today().strftime("%Y%m%d"), 16)
    ap = argparse.ArgumentParser(
        description="Add a memory window above 4 GiB to a live DSDT.")
    ap.add_argument("-i", "--input", default=ACPI_LIVE,
                    help="DSDT to patch (default: the running machine's)")
    ap.add_argument("-o", "--output", default="dsdt.aml")
    ap.add_argument("--base", help="window base, e.g. 0x1000000000. Chosen "
                                   "for you if left out")
    ap.add_argument("--size", help="window size, e.g. 64G. Chosen for you if "
                                   "left out")
    ap.add_argument("--rev", default=hex(today),
                    help="OEM revision to stamp, for checking afterwards "
                         "which table the OS loaded (default: today's date)")
    ap.add_argument("--no-check", action="store_true",
                    help="skip the disassembly check. Do not.")
    args = ap.parse_args()

    revision = int(args.rev, 0)
    if bool(args.base) != bool(args.size):
        die("--base and --size go together; give both or neither")

    if args.base:
        base, size = int(args.base, 0), parse_size(args.size)
    else:
        top = highest_address_in_use()
        if top is None:
            die("cannot read %s, so a window cannot be chosen. Run this with "
                "sudo, or pass --base and --size." % IOMEM)
        if top == 0:
            die("%s reads as empty, which is what an unprivileged read looks "
                "like. Run this with sudo." % IOMEM)
        bits = physical_address_bits()
        base, size = choose_window(top, bits)
        if base is None:
            die("this processor addresses %d bits and everything up to "
                "0x%X is already spoken for; no window fits. Pass --base and "
                "--size if you know better." % (bits, top))
        print("everything in use ends at 0x%X, processor addresses %d bits"
              % (top, bits))
        print("chose a %d GiB window at 0x%X" % (size >> 30, base))

    if base < (1 << 32):
        die("the point of this is a window above 4 GiB; --base is below it")
    if size & (size - 1):
        die("--size must be a power of two")
    if base % size:
        die("--base must be a multiple of --size")

    try:
        with open(args.input, "rb") as fh:
            table = fh.read()
    except OSError as exc:
        die("cannot read %s: %s" % (args.input, exc))
    if table[:4] != b"DSDT":
        die("%s is not a DSDT" % args.input)
    if struct.unpack_from("<I", table, 4)[0] != len(table):
        die("the table's length field disagrees with the file")
    if sum(table) & 0xFF:
        die("the table's checksum is wrong")
    if args.input == ACPI_LIVE:
        print("read the running machine's DSDT, %d bytes" % len(table))
    else:
        print("read %s, %d bytes" % (args.input, len(table)))
        print("  if this came out of a BIOS image rather than off a running")
        print("  machine, it still holds unfilled placeholders and no OS will")
        print("  accept it. Read /sys/firmware/acpi/tables/DSDT instead.")

    crs = find_crs_buffer(table)
    print("host bridge resources at 0x%X, %d bytes, end tag at 0x%X"
          % (crs["op"], crs["size"], crs["end_tag"]))

    descriptor = qword_memory(base, size)
    chain = enclosing_chain(table, crs["op"])
    print("lengths that may enclose it: %s"
          % ", ".join("%s@0x%X" % (c["kind"], c["op"]) for c in chain))

    if args.no_check:
        blob = build(table, crs, chain, descriptor, revision)
        with open(args.output, "wb") as fh:
            fh.write(blob)
        print("wrote %s unchecked. You have been warned." % args.output)
        return

    if not shutil.which("iasl"):
        die("iasl is not installed, and without it the result cannot be "
            "checked. Debian and Ubuntu call the package acpica-tools.")

    with tempfile.TemporaryDirectory() as work:
        original = disassemble(table, work, "original")
        if original is None:
            die("iasl could not disassemble the firmware's own table, so "
                "there is nothing to compare against")
        for take in range(len(chain), -1, -1):
            blob = build(table, crs, chain[:take], descriptor, revision)
            after = disassemble(blob, work, "candidate%d" % take)
            if after is None:
                continue
            noise = unexpected_changes(original, after)
            if not noise:
                with open(args.output, "wb") as fh:
                    fh.write(blob)
                used = chain[:take]
                print("grew %d enclosing length%s: %s"
                      % (len(used), "" if len(used) == 1 else "s",
                         ", ".join("%s@0x%X" % (c["kind"], c["op"])
                                   for c in used) or "none"))
                print("the disassembly differs from the original only by the "
                      "window that was added")
                print("wrote %s, %d bytes" % (args.output, len(blob)))
                print()
                print("window  0x%X - 0x%X" % (base, base + size - 1))
                print("stamped OEM revision %08X" % revision)
                print()
                print("next, with the same base:")
                print("    sudo ./gen-rebar-nsh.sh -b 0x%X" % base)
                print()
                print("after booting, confirm the OS took this table:")
                print("    reg query HKLM\\HARDWARE\\ACPI\\DSDT /s")
                print("  the last part of the key should be %08X" % revision)
                return
        die("no set of enclosing lengths produced a sound table. This DSDT "
            "needs the iasl round-trip instead of a byte edit.")


if __name__ == "__main__":
    main()
