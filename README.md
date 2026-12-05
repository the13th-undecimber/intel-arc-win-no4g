# intel-arc-win-no4g

Enable a large Resizable BAR for an Intel Arc card under Windows on a machine
whose firmware publishes **no MMIO window above 4 GiB**.

No firmware modification. No flashing. No hidden-setting editor. The change is
volatile: it is applied from a UEFI Shell before Windows starts, and it is gone
at the next power-off.

If your firmware already publishes a window above 4 GiB, you do not need any of
this. Use [intel-arc-win-4g](https://github.com/the13th-undecimber/intel-arc-win-4g) instead — it is the
same idea without the ACPI work.

---

## What the problem is

Windows will not place a BAR outside the memory windows the firmware declares in
ACPI, and it will shrink a Resizable BAR it cannot fit. On a machine with no
window above 4 GiB there is nowhere to put a multi-gigabyte BAR, so writing one
by hand from the shell achieves nothing: Windows puts it back below 4 GiB.

This procedure hands Windows a DSDT with one extra memory window declared in the
PCI host bridge's `_CRS`, then writes the BAR into that window. The patched
table lives in memory only; the firmware is untouched.

## What you need

- A second graphics card driving the display. **The Arc card must not be the
  one showing the picture.** Its memory decode has to stay on and its BAR has to
  move, and you cannot do either to the card the firmware is drawing on.
- Secure Boot off.
- A FAT32 USB stick with a UEFI Shell on it.
- Linux on the machine, to read the live ACPI table and survey the PCI layout.
  A live USB is enough.
- `python3`, and `iasl` (`sudo apt install acpica-tools`) for the check in
  step 2.

## Step 1 — read the live DSDT

```sh
sudo cat /sys/firmware/acpi/tables/DSDT > dsdt_live.aml
```

**Read it from the running machine.** Do not extract a DSDT from a BIOS image:
the firmware fills in addresses, handles and names during POST, and the copy in
the flash still has the placeholders. Windows refuses a table full of them.

## Step 2 — build the patched DSDT

Pick a base address above the top of your RAM and inside what the processor can
address. `0x1000000000` (64 GiB) suits any machine with less than 64 GiB of RAM
and at least 37 physical address bits; check with:

```sh
lscpu | grep 'Address sizes'
```

```sh
./gen-dsdt.py -i dsdt_live.aml -o dsdt.aml --base 0x1000000000 --size 64G
```

The script appends one `QWordMemory` descriptor to the host bridge's `_CRS`,
fixes every enclosing length, re-checksums the table, and stamps a distinctive
OEM revision so you can confirm later which table Windows loaded. It prints that
revision. Write it down.

It refuses to write the file if `iasl` cannot disassemble the result.

## Step 3 — build the bridge script

```sh
sudo ./gen-rebar-nsh.sh -b 0x1000000000
```

Use the same base address as step 2. The script only reads; it writes
`rebar.nsh` into the current directory (`-o` takes a directory, not a file
name).

Run it on the machine you are going to use, with the cards in the slots you are
going to leave them in, and with the Arc driver held back so the values it reads
are the ones the firmware left:

```
modprobe.blacklist=i915,xe
```

Read the generated file before running it.

## Step 4 — copy to the stick

Put `dsdt.aml`, `dsdtload.efi` and `rebar.nsh` in the **root** of the FAT32
stick. `dsdtload.efi` reads `dsdt.aml` from the volume it was started from.

## Step 5 — run it

Boot the UEFI Shell from the stick, change to the stick's volume, and **check
before writing anything**:

```
mm 0x30000000 -pcie -w 4 -n
```

Substitute your card's own address. It must return your card's device and vendor
ID. If it does not, the bus numbers have moved — stop, and generate the scripts
again. Writing to the wrong place hangs the machine.

Then, in this order:

```
rebar.nsh
dsdtload.efi
```

The order matters. `dsdtload.efi` starts the Windows boot manager when it is
done, so `rebar.nsh` has to run first.

## Step 6 — check

In Windows, confirm which DSDT was loaded:

```
reg query HKLM\HARDWARE\ACPI\DSDT /s
```

The last part of the key is the OEM revision. It should be the value `gen-dsdt.py`
printed. If it is not, Windows did not take the patched table and nothing else
below will be true.

Then check the BAR: Intel Graphics Software reports Resizable BAR, or look at the
card's memory range in Device Manager.

## Every boot

Nothing is stored. Power off and the machine is exactly as it was. To use the
card again, boot the shell and run the two files again. A `startup.nsh` on the
stick can do it unattended.

## Warnings

- **Do not do this to the card driving your display.**
- Regenerate both scripts after adding, removing or moving any PCIe card. The
  bus numbers in `rebar.nsh` are true for one configuration only.
- Check BitLocker before turning Secure Boot off.
- A wrong address written through `mm` hangs the machine. Power-cycle and
  nothing is lost, but check every address first.

## Verified on

HP Z230 (Xeon E3-1271 v3, BIOS L51 v01.63), Intel Arc A310 in slot 2, GeForce
GT 1030 in slot 4 driving the display, Windows. BAR 2 went from 256 MiB to
4 GiB at `0x1000000000`.

That is one machine. Everything else is untested.

## Background

[TECHNICAL.md](TECHNICAL.md) covers why each step is the way it is, and the
three mistakes that cost the most time getting here.

## License

CC0 1.0. Do what you like with it, no attribution needed, no warranty.
