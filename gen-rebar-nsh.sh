#!/bin/bash
# gen-rebar-nsh.sh - read this machine's PCI layout and write the UEFI Shell
# script that gives an Intel Arc card a large BAR under Windows.
#
#   sudo bash ./gen-rebar-nsh.sh              write rebar.nsh here
#   sudo bash ./gen-rebar-nsh.sh -o /mnt/usb  write it somewhere else
#   sudo bash ./gen-rebar-nsh.sh -d 0000:b5:00.0
#   sudo bash ./gen-rebar-nsh.sh -b 0x400000000   place it at this address
#
# Nothing is changed. This only reads.
#
# -b is for machines whose firmware publishes no MMIO window above 4 GiB. The
# address then lies outside everything ACPI describes. Linux reaches it with
# pci=nocrs. Windows does not: it puts the BAR back inside the declared window
# and reprograms the Resizable BAR to a size that fits there, measured on an
# HP Z230. Getting such a machine working under Windows means declaring the
# window in ACPI first, which is what the no-4g repository is for; pass that
# window's base here. Without -b on such a machine the script prints an address
# that would fit and stops, so that nothing is placed outside ACPI without you
# saying so.
#
# Run it on the machine you are going to use, in the configuration you are
# going to use, with the Arc drivers held back:
#
#   boot a Linux live USB with  modprobe.blacklist=i915,xe
#
# Every address it emits contains a PCI bus number. Move a card, add a card,
# remove a card, and those numbers can change. Run this again whenever the
# hardware changes; do not reuse an old rebar.nsh.

set -u

OUT=.
DEV=
MAXIDX=
DECODEOFF=0
FORCEBASE=

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT=$2; shift 2 ;;
        -d) DEV=$2; shift 2 ;;
        -m) MAXIDX=$2; shift 2 ;;
        -b) FORCEBASE=$2; shift 2 ;;
        -x) DECODEOFF=1; shift ;;
        -h|--help)
            awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"
            exit 0 ;;
        *)  echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*" >&2; }

# SYSROOT lets the test harness point this at a captured machine. Empty in use.
SYSROOT=${GEN_REBAR_SYSROOT:-}
SYS=$SYSROOT/sys/bus/pci/devices
IOMEM=$SYSROOT/proc/iomem
DEVROOT=$SYSROOT/sys/devices

[ -n "$SYSROOT" ] || [ "$(id -u)" = 0 ] || \
    die "run this with sudo (it reads /proc/iomem)"

# Extended config space, little-endian, straight out of sysfs. No setpci needed.
cfg32() {
    local v
    v=$(od -An -tx4 -j "$2" -N4 "$SYS/$1/config" 2>/dev/null | tr -d ' \n')
    [ ${#v} = 8 ] || return 1
    printf '%s\n' "$v"
}

# ------------------------------------------------------------------ device ---

# The Linux resource flag we care about.
F_PREFETCH=0x2000

# Is line N of this device's resource file a prefetchable memory BAR that holds
# an address? Prints "start size" if so.
pref_bar() {
    local line start end flags
    line=$(sed -n "${2}p" "$SYS/$1/resource" 2>/dev/null) || return 1
    set -- $line
    start=$1; end=$2; flags=$3
    [ $(( flags & F_PREFETCH )) -ne 0 ] || return 1
    [ $(( start )) -ne 0 ] || [ $(( end )) -ne 0 ] || return 1
    printf '%d %d\n' "$(( start ))" "$(( end - start + 1 ))"
}

if [ -z "$DEV" ]; then
    for d in "$SYS"/*; do
        bdf=${d##*/}
        [ -r "$d/class" ] || continue
        case "$(cat "$d/class")" in 0x03*) ;; *) continue ;; esac
        [ "$(cat "$d/vendor" 2>/dev/null)" = "0x8086" ] || continue
        [ -r "$d/resource2_resize" ] || continue
        DEV=$bdf
        break
    done
fi
[ -n "$DEV" ] || die "no Intel graphics device with a resizable BAR found"
[ -r "$SYS/$DEV/resource2_resize" ] || die "$DEV has no resizable BAR 2"

if [ -e "$SYS/$DEV/driver" ]; then
    say "WARNING: a driver is bound to $DEV."
    say "         Boot with modprobe.blacklist=i915,xe so the values read here"
    say "         are the ones the firmware left, not the ones a driver set."
    say
fi

VENDEV=$(printf '%s%s' \
    "$(cut -c3- < "$SYS/$DEV/device")" "$(cut -c3- < "$SYS/$DEV/vendor")")
VENDEV=$(echo "$VENDEV" | tr 'a-f' 'A-F')

# ------------------------------------------------------------------- sizes ---

# resource2_resize is a bitmap: bit n means 2^n MiB is accepted.
BITMAP=$(cat "$SYS/$DEV/resource2_resize")
IDX=
i=0
while [ "$i" -lt 48 ]; do
    [ $(( (0x$BITMAP >> i) & 1 )) -eq 1 ] && IDX=$i
    i=$(( i + 1 ))
done
[ -n "$IDX" ] || die "$DEV advertises no resizable BAR sizes"
[ -n "$MAXIDX" ] && [ "$MAXIDX" -lt "$IDX" ] && IDX=$MAXIDX

BARSIZE=$(( 1 << (IDX + 20) ))

human() {
    local b=$1
    if   [ "$b" -ge $(( 1 << 30 )) ]; then echo "$(( b >> 30 )) GiB"
    elif [ "$b" -ge $(( 1 << 20 )) ]; then echo "$(( b >> 20 )) MiB"
    else echo "$b B"; fi
}

CURCTL=$(cfg32 "$DEV" 0x428) || die "cannot read $DEV config space at 0x428"
CURIDX=$(( (0x$CURCTL >> 8) & 0x3f ))

# 0x420 is where the capability has to be for 0x428 to mean what we think.
CAPID=$(cfg32 "$DEV" 0x420) || die "cannot read $DEV config space at 0x420"
[ $(( 0x$CAPID & 0xffff )) -eq $(( 0x15 )) ] || die \
"$DEV has no Resizable BAR capability at 0x420 (found id 0x$(printf %04x $(( 0x$CAPID & 0xffff )))).
       Every offset this script emits assumes it is there. Stopping."

# ------------------------------------------------------------------- chain ---

# /sys/devices/pci0000:b2/0000:b2:00.0/0000:b3:00.0/0000:b4:01.0/0000:b5:00.0
# First component is the host bridge, last is the card, the rest are bridges
# whose windows all have to move.
PATHS=$(readlink -f "$SYS/$DEV") || die "cannot resolve $DEV in sysfs"
PATHS=${PATHS#"$DEVROOT"/}
HOSTBR=${PATHS%%/*}
ROOTBUS=${HOSTBR#pci}

BRIDGES=
rest=${PATHS#*/}
while [ "$rest" != "${rest#*/}" ]; do
    BRIDGES="$BRIDGES ${rest%%/*}"
    rest=${rest#*/}
done
BRIDGES=${BRIDGES# }
[ -n "$BRIDGES" ] || die "$DEV sits directly on the root bus; nothing to do here"

NBR=$(set -- $BRIDGES; echo $#)

# ------------------------------------------------------------------ window ---

# Top-level /proc/iomem entries are host bridge windows. Take the one belonging
# to this card's host bridge that lives above 4 GiB.
WSTART=; WEND=
while IFS= read -r line; do
    case "$line" in
        [0-9a-f]*": PCI Bus $ROOTBUS") ;;
        *) continue ;;
    esac
    r=${line%% :*}
    s=0x${r%%-*}; e=0x${r##*-}
    [ $(( s )) -ge $(( 1 << 32 )) ] || continue
    if [ -z "$WSTART" ] || [ $(( e - s )) -gt $(( WEND - WSTART )) ]; then
        WSTART=$(( s )); WEND=$(( e ))
    fi
done < "$IOMEM"

# How far the processor can address at all. Nothing may be placed beyond this,
# published or not: the hardware simply does not decode it.
PABITS=$(awk '/^address sizes/ {print $4; exit}' "$SYSROOT/proc/cpuinfo" \
         2>/dev/null) || PABITS=
case "$PABITS" in ''|*[!0-9]*) PABITS=39 ;; esac
PALIMIT=$(( (1 << PABITS) - 1 ))

OUTSIDE=0
if [ -z "$WSTART" ]; then
    # No window above 4 GiB anywhere in this host bridge's ACPI description.
    # Anything we place up there is outside what the firmware declared.
    OUTSIDE=1
    WSTART=$(( 1 << 32 ))
    WEND=$PALIMIT
fi

# ------------------------------------------------------------------ layout ---

# Each bridge forwards a window starting at the same base. The deepest one only
# has to cover the card's BAR; every bridge above it also has to contain the
# BARs of the bridge below, which by definition sit outside that bridge's own
# window. So the windows grow as you go up, and each bridge's own BAR is placed
# immediately above the window of the bridge beneath it.
MIB=$(( 1 << 20 ))
roundup() { echo $(( ( ($1) + $2 - 1 ) / $2 * $2 )); }

# Bridge windows only have to be 1 MiB aligned, but every window this has been
# run against on real hardware was a power of two, naturally aligned. Address
# space above 4 GiB costs nothing here, so stay on the tested shape.
pow2() {
    local n=$MIB
    while [ "$n" -lt "$1" ]; do n=$(( n << 1 )); done
    echo "$n"
}

set -- $BRIDGES
i=$NBR
SIZES=; OWNAT=; OWNSZ=
need=$BARSIZE
while [ "$i" -ge 1 ]; do
    eval "br=\${$i}"
    need=$(pow2 "$need")
    SIZES="$need $SIZES"

    own=0
    if [ "$i" -gt 1 ]; then
        for n in 1 2 3 4 5 6; do
            if out=$(pref_bar "$br" "$n"); then
                own=${out##* }
                break
            fi
        done
    fi
    OWNSZ="$own $OWNSZ"
    if [ "$own" -gt 0 ]; then
        OWNAT="$need $OWNAT"
        need=$(( need + $(roundup "$own" "$MIB") ))
    else
        OWNAT="0 $OWNAT"
    fi
    i=$(( i - 1 ))
done
TOTAL=$(pow2 "$need")

# What we are about to move is not an obstacle to itself: the card's present
# BAR, every bridge window along the chain, and the own-BAR of every bridge
# below the root port all get rewritten. The root port's own BAR does not —
# nothing here writes its 0x10 — so it stays an obstacle like any other device.
# Anything else inside the window belongs to hardware we are not touching.
OURS=" $DEV "
set -- $BRIDGES
i=1
for br in $BRIDGES; do
    [ "$i" -gt 1 ] && OURS="$OURS $br "
    sec=$(cat "$SYS/$br/secondary_bus_number" 2>/dev/null) && \
        OURS="$OURS PCI Bus $(printf '%s:%02x' "${DEV%%:*}" "$sec") "
    i=$(( i + 1 ))
done

# Place the whole block at the lowest BAR-aligned address inside the window
# that nothing else is using.
BASE=$(roundup "$WSTART" "$TOTAL")
OCCUPIED=
while :; do
    [ $(( BASE + TOTAL - 1 )) -le "$WEND" ] || die \
"no room: need $(human $TOTAL) inside the window for host bridge $ROOTBUS"
    clash=0
    while IFS= read -r line; do
        case "$line" in *" : "*) ;; *) continue ;; esac
        r=${line%% :*}
        r=${r#"${r%%[![:space:]]*}"}        # /proc/iomem indents its children
        case "$r" in *[!0-9a-f-]*|'') continue ;; esac
        s=$(( 0x${r%%-*} )); e=$(( 0x${r##*-} ))
        [ "$s" -ge "$WSTART" ] && [ "$e" -le "$WEND" ] || continue
        [ "$s" = "$WSTART" ] && [ "$e" = "$WEND" ] && continue
        lbl=${line##*: }
        case "$OURS" in *" $lbl "*) continue ;; esac
        case " $OCCUPIED " in *" $lbl "*) ;; *) OCCUPIED="$OCCUPIED $lbl" ;; esac
        if [ "$s" -le $(( BASE + TOTAL - 1 )) ] && [ "$e" -ge "$BASE" ]; then
            clash=1; BASE=$(roundup $(( e + 1 )) "$TOTAL"); break
        fi
    done < "$IOMEM"
    [ "$clash" = 0 ] && break
done

# Outside the firmware's description, nothing is chosen on the script's own
# authority. It says where the block would fit and stops until told.
if [ "$OUTSIDE" = 1 ]; then
    if [ -z "$FORCEBASE" ]; then
        say "$DEV needs $(human $TOTAL), and host bridge $ROOTBUS publishes no"
        say "MMIO window above 4 GiB. Any address up there is outside ACPI."
        say
        say "This processor addresses $PABITS bits (up to 0x$(printf %X $PALIMIT))."
        say "Nothing else occupies 0x$(printf %X $BASE)-0x$(printf %X $(( BASE + TOTAL - 1 )))."
        [ -n "$OCCUPIED" ] && say "Stepped over:$OCCUPIED"
        say
        say "If that is where you want it:"
        say "  $0 -b 0x$(printf %X $BASE)"
        say
        say "Linux reaches such addresses with pci=nocrs. Windows does not:"
        say "it puts the BAR back inside the declared window and reprograms"
        say "the Resizable BAR to a size that fits there. For Windows, declare"
        say "the window in ACPI first (see the no-4g repository) and pass that"
        say "window's base here instead."
        say
        say "Either way, check the value with setpci from Linux first; a power"
        say "cycle undoes it."
        exit 3
    fi
    case "$FORCEBASE" in
        0x*|0X*) case "${FORCEBASE#0[xX]}" in *[!0-9a-fA-F]*|'')
                     die "-b: not a hex number: $FORCEBASE" ;; esac ;;
        *[!0-9]*|'') die "-b: not a number: $FORCEBASE" ;;
    esac
    want=$(( FORCEBASE ))
    [ $(( want % TOTAL )) -eq 0 ] || die \
"-b 0x$(printf %X $want) is not aligned to $(human $TOTAL). Use 0x$(printf %X "$(roundup "$want" "$TOTAL")")."
    [ "$want" -ge $(( 1 << 32 )) ] || die "-b must be at or above 4 GiB"
    [ $(( want + TOTAL - 1 )) -le "$PALIMIT" ] || die \
"-b 0x$(printf %X $want) plus $(human $TOTAL) runs past this processor's
       $PABITS-bit limit of 0x$(printf %X $PALIMIT). The hardware cannot decode it."
    BASE=$want
fi

# --------------------------------------------------------------------- out ---

# mm addresses in PCIE mode: (bus << 28) | (dev << 20) | (func << 12) | reg
mmaddr() {
    local bdf=$1 reg=$2 b d f
    bdf=${bdf#*:}
    b=0x${bdf%%:*}; bdf=${bdf#*:}
    d=0x${bdf%%.*}; f=0x${bdf##*.}
    printf '0x%X\n' $(( (b << 28) | (d << 20) | (f << 12) | reg ))
}

# Prefetchable base/limit pair, packed into one 32-bit write at 0x24.
baselimit() {
    local base=$1 size=$2 last=$(( $1 + $2 - 1 ))
    printf '0x%08X\n' $(( ((( last >> 20) & 0xFFF) << 20) \
                        | (1 << 16) \
                        | (((base >> 20) & 0xFFF) << 4) | 1 ))
}

OUTFILE=$OUT/rebar.nsh
exec 3>"$OUTFILE" || die "cannot write $OUTFILE"

{
printf '# generated by gen-rebar-nsh.sh for one specific machine\n'
printf '# %s : BAR 2 %s -> %s at 0x%X\n' \
    "$DEV" "$(human $(( 1 << (CURIDX + 20) )))" "$(human $BARSIZE)" "$BASE"
if [ "$OUTSIDE" = 1 ]; then
printf '# host bridge %s publishes NO window above 4 GiB. This address is\n' "$ROOTBUS"
printf '# outside everything ACPI describes, chosen by hand with -b.\n'
printf '# Windows will not use it unless a patched DSDT declares a window\n'
printf '# that contains it (see the no-4g repository).\n'
else
printf '# host bridge %s window 0x%X-0x%X\n' "$ROOTBUS" "$WSTART" "$WEND"
fi
printf '#\n'
printf '# check first, by hand, that this returns %s:\n' "$VENDEV"
printf '#     mm %s -pcie -w 4 -n\n' "$(mmaddr "$DEV" 0)"
printf '#\n'
printf '# the bus numbers below are this configuration only. move any PCIe\n'
printf '# card and they can change. generate this again when that happens.\n'
printf 'echo -off\n'

# Clearing the card's memory decode first is what the specification asks for
# before a BAR is resized. On two machines it hangs the firmware instead: the
# card is still one of its console devices, and disconnecting its GOP does not
# change that. Two other machines were fine without it. So it is off unless
# asked for.
if [ "$DECODEOFF" = 1 ]; then
printf 'mm %s 0x0000     -pcie -w 2\n' "$(mmaddr "$DEV" 0x04)"
fi
printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$DEV" 0x428)" \
    $(( (0x$CURCTL & ~0x3f00) | (IDX << 8) ))
# The low half of a 64-bit BAR carries bits 31:4 of the address. That is zero
# only while the base is 4 GiB aligned, which it always is when the BAR itself
# is that large, and not otherwise. The bottom four bits are read-only.
printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$DEV" 0x18)" $(( BASE & 0xFFFFFFF0 ))
printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$DEV" 0x1C)" $(( BASE >> 32 ))

set -- $BRIDGES
i=1
for sz in $SIZES; do
    eval "br=\${$i}"
    at=$(echo $OWNAT | cut -d' ' -f$i)
    if [ "$at" != 0 ]; then
        printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$br" 0x10)" \
            $(( (BASE + at) & 0xFFFFFFF0 ))
        printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$br" 0x14)" \
            $(( (BASE + at) >> 32 ))
    fi
    i=$(( i + 1 ))
done

set -- $BRIDGES
i=1
for sz in $SIZES; do
    eval "br=\${$i}"
    # The upper halves go first. 0x24 carries bits 31:20 of both base and
    # limit, so writing it while 0x28/0x2C still hold the firmware's values
    # makes the bridge claim 0x00000000-0xFFFFFFFF for an instant — the whole
    # 32-bit MMIO space, including the console and the disk controller. That
    # hangs the machine. In this order the window only ever points somewhere
    # harmless until the last write completes it.
    printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$br" 0x28)" $(( BASE >> 32 ))
    printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$br" 0x2C)" \
        $(( (BASE + sz - 1) >> 32 ))
    printf 'mm %s %s -pcie -w 4\n' "$(mmaddr "$br" 0x24)" \
        "$(baselimit "$BASE" "$sz")"
    i=$(( i + 1 ))
done
} >&3
exec 3>&-

# ------------------------------------------------------------------ report ---

say "device        $DEV  ($VENDEV)"
say "BAR 2         $(human $(( 1 << (CURIDX + 20) ))) -> $(human $BARSIZE)"
if [ "$OUTSIDE" = 1 ]; then
    say "host bridge   $ROOTBUS, NO window above 4 GiB ($PABITS-bit processor)"
    say "placement     OUTSIDE ACPI, by hand (-b)"
else
    say "host bridge   $ROOTBUS, window 0x$(printf %X $WSTART)-0x$(printf %X $WEND)"
fi
say "bridges       $BRIDGES"
set -- $BRIDGES
i=1
for sz in $SIZES; do
    eval "br=\${$i}"
    at=$(echo $OWNAT | cut -d' ' -f$i)
    extra=
    [ "$at" != 0 ] && extra="  (own BAR at 0x$(printf %X $(( BASE + at ))))"
    say "              $br  0x$(printf %X $BASE)-0x$(printf %X $(( BASE + sz - 1 )))  $(human $sz)$extra"
    i=$(( i + 1 ))
done
say "BAR 2 goes to 0x$(printf %X $BASE)"
[ -n "$OCCUPIED" ] && say "stepped over  $OCCUPIED"
say
say "written to    $OUTFILE"
say
say "Check the arithmetic from Linux first. Writing it with setpci and reading it"
say "back costs nothing and a power cycle undoes it:"
set -- $BRIDGES
i=1
for sz in $SIZES; do
    eval "br=\${$i}"
    say "  sudo setpci -s ${br#*:} 24.l=$(baselimit "$BASE" "$sz") 28.l=$(printf '%08X' $(( BASE >> 32 ))) 2c.l=$(printf '%08X' $(( (BASE + sz - 1) >> 32 )))"
    i=$(( i + 1 ))
done
say
say "Then in the shell, before running anything, check the addressing by hand:"
say "  mm $(mmaddr "$DEV" 0) -pcie -w 4 -n     must return $VENDEV"
say
say "If it returns anything else, the bus numbers have moved. Generate again."
