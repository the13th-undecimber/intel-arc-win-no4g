# Why it is like this

Notes behind [README.md](README.md). Mostly a record of what had to be true
before any of it worked, and of three mistakes that each looked like a
different problem.

---

## The wall

Windows takes the memory windows a PCI host bridge declares in its ACPI `_CRS`
as the complete list of places a BAR may go. It will not put one anywhere else,
and if a Resizable BAR is too large to fit, it reprograms the capability to a
size that does fit rather than leaving it alone.

So on a machine whose firmware declares nothing above 4 GiB, writing a large
BAR from a UEFI Shell is wasted work. Measured on an HP Z230: with BAR 2 set to
4 GiB at `0x1000000000` from the shell, Windows came up with BAR 2 at 256 MiB
at `0xD0000000`, back inside the declared window, with the Resizable BAR
control register back at its default. Linux on the same machine, same shell
session, kept both.

Firmware that already declares a large window needs none of this. A Lenovo
P520 publishes 256 GiB per host bridge, so the shell method alone is enough
there. The question of whether your machine needs this repo is one `grep` of
`/proc/iomem`.

## The approach

The window has to exist in ACPI before Windows reads it, and the firmware is
not going to be modified. That leaves patching the table in memory, after the
firmware has published it and before the OS loader consumes it.

`dsdtload.efi` does that:

1. Walks every RSDP in the EFI configuration table, and sweeps the EBDA and
   `0xE0000`–`0xFFFFF` as well, in case the firmware left another root pointer
   there.
2. Collects every FADT reachable from any of them, through both RSDT and XSDT.
   A firmware can publish more than one; this machine publishes two.
3. Loads `dsdt.aml` from its own volume into `EfiACPIReclaimMemory`.
4. Points every FADT's `DSDT` and `X_DSDT` field at it, re-checksums each FADT,
   and **reads the fields back** to confirm the writes took.
5. Starts `\EFI\Microsoft\Boot\bootmgfw.efi`.

Nothing is written to flash or to NVRAM. Power off and the machine is as it was.

## Where the window goes

`gen-dsdt.py` picks the address rather than asking, because the three things
that constrain it are all readable.

It takes the highest address in `/proc/iomem` — the top of everything the
kernel knows about, RAM and MMIO together — and puts the window on the first
naturally aligned boundary above it. The size is the largest of 64, 16 or 4 GiB
that still fits under the processor's physical address limit, read from
`/proc/cpuinfo`.

Generous on purpose. Address space above the top of RAM is not a resource
anyone is competing for, and alignment keeps the bridge window arithmetic
further down the line simple. On the verified machine this lands on
`0x1000000000` with 64 GiB, of which 4 GiB is used.

`--base` and `--size` override it, together.

## Changing the firmware's output, not its input

There is a published route for the Dell Precision 5820 that reaches the same
place from the other side: it changes an NVRAM setting so the firmware builds a
larger window itself, and ACPI then describes it correctly for free. That is the
better answer where the setting exists. On older platforms it does not —
there is no such variable on a Haswell C226 board — so the only remaining move
is to patch what the firmware produced.

It is worth being clear that this is the uglier half of the fork, and that it is
uglier for a reason: everything below is what "patch the output" costs.

## What the OS will and will not take

Before trusting any result it was worth establishing what a pre-boot ACPI edit
can do at all. Two deliberately minimal programs answered that, each checked by
stamping a distinctive OEM revision and then reading
`HKLM\HARDWARE\ACPI\DSDT` from the booted OS.

| what was done | result |
| --- | --- |
| change four bytes of the firmware's DSDT where it lies, move nothing | OS reports the stamp |
| copy the firmware's DSDT verbatim elsewhere, repoint the FADTs | OS reports the stamp |
| append an inert object to the end of the table, +6 bytes | OS reports the stamp |
| the same, with the window added | depends on everything below |

So the OS will accept a relocated table, and will accept a modified one. When a
patched table was refused, the fault was in the table.

A refusal is not quiet. The machine resets, POST runs again, the firmware's own
tables come back, and Windows boots from them as if nothing had happened — in
one case after an automatic repair screen. From the OS side this is
indistinguishable from the patch never having been applied, which is why the
stamp matters: without it, a refusal and a failure to apply look the same.

## Mistake 1: the DSDT came out of the BIOS image

The first patched table was built from a DSDT extracted from the firmware image.
It has the right length, the right signature, a valid checksum, and the right
OEM fields. Linux accepts it and publishes the new window. Windows refuses it.

Comparing it against `/sys/firmware/acpi/tables/DSDT` from the same machine, 104
bytes differ, and they are the ones POST fills in:

```
live: 1840F6AE   image: EFBEEFBE      <- 0xBEEFBEEF, a placeholder
live: 182CE9A2   image: 0000FFFF      <- an ACPI NVS address
live: 46080000   image: FFFFFFFF      <- seventeen of these
live: 5F ('_')   image: 58 ('X')      <- names still XXXX
```

The copy in the flash is a template. The firmware finishes it during POST.
Handing the OS the unfinished version means handing it a table full of addresses
that point nowhere.

Linux tolerating it is not a good sign — it reads the host bridge's resources
early and had not yet reached anything that mattered. **Read the table off the
running machine.**

## Mistake 2: the lengths that enclose the edit

Adding a descriptor to a resource template means inserting bytes into a buffer
in the middle of the table, and in AML a buffer is inside a `Name`, inside a
`Device`, inside a `Scope`, each of which encodes its own length in bytes. Grow
the buffer and every one of those has to grow by the same amount.

Updating only the buffer's own length produces a table that still has a valid
header checksum and still disassembles. What it does not have is a `Device` that
reaches its own end: it finishes 46 bytes early, and the objects that followed
it spill out of their parent. On this machine a `Device (B0D4)` ended up one
level too high.

Windows refuses it. Linux, again, did not care enough to say so.

This is the mistake that cost the most, because every symptom of it pointed
elsewhere — it survives a checksum, it survives a size change, it survives
disassembly, and it fails identically no matter what the added window says.
Five different windows were tried, from 64 GiB down to 1 MiB and then a
32-bit one, before the cause turned out to be a field nowhere near any of them.

## Mistake 3: the order of the bridge writes

A PCI bridge's prefetchable window is three registers: `0x24` holds the low half
of base and limit, `0x28` the upper 32 bits of the base, `0x2C` the upper 32
bits of the limit. Writing `0x24` first, while the upper words are still zero,
opens a window from somewhere under 4 GiB to `0xFFFFFFFF` for as long as it
takes to write the next register — over the top of RAM and everything else.

Some machines survive it. A Lenovo P520 does. The Z230 hangs.

Write `0x28`, then `0x2C`, then `0x24`.

## How `gen-dsdt.py` knows it got it right

Which lengths enclose a given byte cannot be read off the bytes. An opcode-shaped
byte with a plausible length field is common, and a wrong guess is invisible in
anything cheap to check. On this table a backward scan proposes three candidates
and only two of them are real.

`iasl -d` alone does not help: it disassembles the broken table as happily as
the sound one.

What does work is comparing the two disassemblies. The script builds a candidate,
disassembles it and the firmware's own table, and requires the difference to be
nothing but the revision stamp and the lines of the descriptor it meant to add.
A missed length shows up immediately as braces moving and objects changing
parents. It starts with every candidate, drops the innermost on failure, and
stops at the first set that comes back clean — or refuses to write a file.

For the Z230 that selects `Scope` and `Device` and rejects the third candidate,
and the file it writes is byte-for-byte the one that was confirmed working on
the machine.

## What is actually verified

One machine: HP Z230, Xeon E3-1271 v3, BIOS L51 v01.63, an Arc A310 in slot 2
and a GT 1030 in slot 4 driving the display. BAR 2 went from 256 MiB to 4 GiB at
`0x1000000000` under Windows.

Everything else here is reasoning from that one machine. In particular:

- Whether other firmware accepts a patched DSDT the same way is unknown.
- Whether a window larger than the BAR needs to be is a good idea is untested;
  64 GiB was declared and 4 GiB used.
- The host bridge resource template is located by looking for the one that
  starts with a bus number range. A machine with more than one host bridge will
  need a way to choose between them.

## Two notes that cost time and are not in the procedure

**The firmware decides which card is the console, and will not be argued
with.** The setup utility offers a primary VGA choice per slot; it was pointed
at the other card and disregarded. The console stayed with the card in the
lower-numbered slot, which here was the Arc, and unplugging that card's monitor
did not move it either. Whether swapping the two cards between slots would move
it was not tried.

That turned out not to matter. With the memory-decode write left out, the Arc
being the console is survivable: it went dark the moment the script ran, the
second card carried on uninterrupted, and the Arc came back by itself and was
Windows' primary display afterwards. What the firmware did in between is not
known. So the second card is not there to take the console away from the Arc —
it is there so that something is still on screen while the Arc is not.

**Windows redraws the manufacturer logo itself**, from the BGRT table, on every
normal boot. It is not evidence that POST ran again. Several hours went into
chasing a platform reset that the logo appeared to prove and that was not
happening.

## Building `dsdtload.efi`

A prebuilt binary is in the repository. To build it yourself, from clang and
lld, with no EDK2 and no gnu-efi:

```sh
clang -target x86_64-unknown-windows -ffreestanding -fshort-wchar \
      -mno-red-zone -fno-stack-protector -Wall -Wextra -O2 \
      -c dsdtload.c -o dsdtload.o
lld-link -subsystem:efi_application -entry:efi_main -nodefaultlib \
      dsdtload.o -out:dsdtload.efi
```

Windows Defender flags unsigned EFI binaries that rewrite firmware tables, and
will refuse to let you download or copy one. It has no bearing on whether the
table is accepted at boot: Defender starts long after ACPI has been read.
