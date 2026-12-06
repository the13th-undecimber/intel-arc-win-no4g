# intel-arc-win-no4g

A large Resizable BAR for an Intel Arc card under **Windows**, on a machine
whose firmware declares no MMIO window above 4 GiB. Nothing is flashed and
nothing is stored: the window is declared in ACPI at boot, and the machine is
untouched at the next power-off.

Why any of it is necessary, and what was measured: [TECHNICAL.md](TECHNICAL.md).

---

## Does this apply to you?

From Linux, as root:

    sudo grep "PCI Bus" /proc/iomem

**A line starting at or above `100000000`** means your firmware already
publishes a window above 4 GiB, and you want
[intel-arc-win-4g](https://github.com/the13th-undecimber/intel-arc-win-4g)
instead — the same result with none of the ACPI work.

**No such line** means this repository.

Ignore the Above 4G Decoding setting in your BIOS. It does not answer this, and
on many of these machines it does not exist.

---

## What you need

- A second graphics card, with a display attached to it
- Secure Boot off
- A FAT32 USB stick with a UEFI Shell at `\EFI\BOOT\BOOTX64.EFI`
- Linux on the machine — a live USB is enough — booted with
  `modprobe.blacklist=i915,xe`
- `python3` and `iasl` (`sudo apt install acpica-tools`)

---

## 1. Build the patched table

    sudo ./gen-dsdt.py

It reads the running machine's DSDT, picks a window clear of everything in use,
adds it, checks the result by disassembly, and writes `dsdt.aml`.

It prints two things you need: **the next command, with the window's address
already filled in**, and **an OEM revision number**. Keep the number.

## 2. Build the bridge script

Run the command it printed:

    sudo ./gen-rebar-nsh.sh -b 0x1000000000

It reads the machine's PCI layout and writes `rebar.nsh`. It changes nothing.

## 3. Copy three files to the stick

`dsdt.aml`, `dsdtload.efi` and `rebar.nsh`, in the **root** of the FAT32 stick.
`dsdtload.efi` looks for `dsdt.aml` on whichever volume it was started from.

## 4. Run it

Boot the UEFI Shell from the stick and change to the stick's volume.

**Check the addressing before writing anything.** `gen-rebar-nsh.sh` printed the
exact command; it looks like

    mm 0x30000000 -pcie -w 4 -n

and it must return your card's device and vendor ID. If it returns anything
else, stop and generate the scripts again.

Then, in this order:

    rebar.nsh
    dsdtload.efi

`dsdtload.efi` starts Windows itself when it is done, which is why `rebar.nsh`
goes first.

## 5. Check

In Windows:

    reg query HKLM\HARDWARE\ACPI\DSDT /s

The last part of the key is the OEM revision from step 1. If it is anything
else, Windows did not take the patched table and nothing below it is true.

Then Intel Graphics Software, which should report Resizable BAR enabled.

---

## Every boot

Nothing is stored. Power off and the machine is exactly as it was, Resizable
BAR and all. Boot the shell and run the two files again, or put a `startup.nsh`
on the stick to do it unattended.

---

## Warnings

- **Do not clear the Arc's memory decode.** `gen-rebar-nsh.sh` does not emit
  that write unless asked with `-x`. On the card the firmware is using for its
  console it hangs the machine outright.
- **Regenerate both files after adding, removing or moving any PCIe card.** The
  bus numbers in `rebar.nsh` are true for one configuration only, and it will
  write to the old addresses without complaining.
- **Check BitLocker before turning Secure Boot off** (`manage-bde -status`).
  It is the only step here a power cycle does not undo.

A wrong address written through `mm` hangs the machine. Power-cycle and nothing
is lost — but check the address first.

---

## Verified on

HP Z230 — Xeon E3-1271 v3, stock BIOS L51 v01.63, Secure Boot off, no Above 4G
Decoding setting in the firmware and no window above 4 GiB in ACPI. **Arc A310**
in slot 2, **GT 1030** in slot 4. BAR 2 went from 256 MiB to 4 GiB at
`0x1000000000`. Intel Graphics Software reports Resizable BAR enabled, and
Blender's Cycles viewport renders on the card.

That is one machine. Everything else is untested.

---

## License

CC0 1.0. Do what you like with it, no attribution needed, no warranty.
