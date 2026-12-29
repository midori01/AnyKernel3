### AnyKernel3 Ramdisk Mod Script
## osm0sis @ xda-developers

### AnyKernel setup
# global properties
properties() { '
kernel.string=Midori Kernel
do.devicecheck=1
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=rango
device.name2=
device.name3=
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

### AnyKernel install
## boot shell variables
BLOCK=boot
IS_SLOT_DEVICE=1
RAMDISK_COMPRESSION=auto
PATCH_VBMETA_FLAG=auto
NO_MAGISK_CHECK=1

# import functions/variables and setup patching - see for reference (DO NOT REMOVE)
. tools/ak3-core.sh

BYNAME=/dev/block/by-name
MAPPER=/dev/block/mapper
SYSTEM=/system/bin
STAGE=$AKHOME/stage
DRIVERS="vendor_dlkm system_dlkm vendor_kernel_boot dtbo"
STATE=prepare
WRITTEN=
RELEASED=
ALIASES=

# Everything is prepared and checked before the first write. The previous
# contents are kept, so a failed write is undone.
abort() {
    local part failed
    trap - EXIT
    trap '' HUP INT TERM PIPE
    if [ $STATE == write ]; then
        for part in $WRITTEN; do
            matches $part "$STAGE/$part.old" && continue
            if ! write_part $part "$STAGE/$part.old"; then
                failed="$failed $part"
                STATE=broken
            fi
        done
    fi
    drop_aliases
    ui_print " " "$@"
    [ -z "$failed" ] || ui_print "Restoring failed:$failed"
    if [ $STATE == broken ]; then
        ui_print "DO NOT REBOOT TO ANDROID. Restore the stock partitions from the bootloader."
    else
        ui_print "All partitions have their previous contents."
        [ -z "$RELEASED" ] || ui_print "Reboot before trying again."
    fi
    exit 1
}
trap 'abort "The installer stopped unexpectedly."' EXIT
trap 'abort "The installer was interrupted."' HUP INT TERM
trap '' PIPE

# block_of <partition>
block_of() {
    case $1 in
        *_dlkm)
            case " $ALIASES " in
                *" $1 "*) $SYSTEM/dmctl getpath ak3_$1 ;;
                *) echo $MAPPER/$1$SLOT ;;
            esac
            ;;
        *) echo $BYNAME/$1$SLOT ;;
    esac
}

drop_aliases() {
    local part
    for part in $ALIASES; do
        $SYSTEM/dmctl delete ak3_$part >&2
    done
    ALIASES=
}

read_part() { dd if=$(block_of $1) bs=1048576 iflag=direct 2>/dev/null; }

size_of() { blockdev --getsize64 $(block_of $1); }

# matches <partition> <image>: compares the whole partition, not the page cache
matches() {
    local size
    size=$(size_of $1) || return 1
    [ "$size" -gt 0 ] && [ "$(wc -c < "$2")" == "$size" ] || return 1
    read_part $1 | cmp -s - "$2"
}

write_part() {
    local block
    block=$(block_of $1)
    [ -e "$block" ] && blockdev --setrw $block || return 1
    dd if="$2" of=$block bs=1048576 conv=notrunc,fsync 2>/dev/null || return 1
    matches $1 "$2"
}

read_driver() { grep "^$1 " "$AKHOME/drivers" | cut -d' ' -f$2; }

# release_part <partition>: stop using a mounted driver partition and map it writable
release_part() {
    local name capacity table start end type device offset next holders
    name=$1
    capacity=$(size_of $name) || return 1
    table=$($SYSTEM/dmctl table $name$SLOT) || return 1
    table=$(echo "$table" | sed -E '1d; s/^([0-9]+)-([0-9]+): /\1 \2 /; s/,//')
    set --
    next=0
    while read start end type device offset; do
        [ "$start" == $next ] && [ "$type" == linear ] && [ "$offset" ] || return 1
        set -- "$@" linear $start $((end - start)) $device $offset
        next=$end
    done <<EOF
$table
EOF
    [ $((next * 512)) == "$capacity" ] || return 1

    RELEASED=1
    grep -q " / / " /proc/1/mountinfo || return 1
    if grep -q " /$name " /proc/1/mountinfo; then
        $SYSTEM/nsenter -t 1 -m $SYSTEM/umount /$name >&2 || return 1
    fi
    if [ -e $MAPPER/$name-verity ]; then
        $SYSTEM/dmctl delete $name-verity >&2 || return 1
    fi
    holders=$(ls /sys/block/$(basename $(readlink -f $MAPPER/$name$SLOT))/holders) && [ -z "$holders" ] || return 1

    ALIASES="$ALIASES $name"
    $SYSTEM/dmctl create ak3_$name "$@" >&2 || return 1
    for next in 1 2 3 4 5; do
        [ -e "$(block_of $name)" ] && break
        sleep 1
    done
    [ "$(size_of $name)" == "$capacity" ] && matches $name "$STAGE/$name.old"
}

ui_print "Flashing Midori Kernel..."

# Resolving occasional file system I/O latency issues which may cause binary execution exceptions
sync
sleep 0.5
chmod -R 755 $AKHOME/tools
if ls $MAPPER | grep -q ak3_; then
    STATE=broken
    abort "An earlier installation did not finish, the partitions may be incomplete."
fi
rm -rf "$STAGE"
mkdir "$STAGE" "$STAGE/boot" || abort "Creating the work directory failed."

[ "$(read_driver Image 3)" ] && [ "$(sha256sum "$AKHOME/Image" | cut -d' ' -f1)" == "$(read_driver Image 3)" ] || abort "The package is incomplete."
version=$(grep -aoE 'Linux version [0-9]+\.[0-9]+\.[0-9]+' "$AKHOME/Image" | head -1 | cut -d' ' -f3)
[ "$version" ] || abort "Image is not a kernel."
ui_print "Current kernel: $(uname -r | cut -d- -f1)"
ui_print "Package kernel: $version"
ui_print "Package drivers: GrapheneOS $(read_driver release 2)"

[ "$SLOT" ] && [ "$SLOT" == "$(getprop ro.boot.slot_suffix)" ] || abort "Only the active slot is supported."
devices=$(ls $MAPPER) && snapshots=$(ls /metadata/ota/snapshots) || abort "Reading the update state failed."
[ -z "$snapshots" ] && [ ! -s /metadata/ota/state ] || abort "A system update is pending. Reboot and let it finish first."
case $devices in
    *-cow*) abort "A system update is pending. Reboot and let it finish first." ;;
esac

# Driver partitions, taken from the device if the package does not have them
ui_print "Preparing the images..."
for part in $DRIVERS; do
    size=$(read_driver $part 2)
    new="$STAGE/$part.new"
    if [ -f "$AKHOME/$part.img" ]; then
        mv "$AKHOME/$part.img" "$new" || abort "Preparing $part failed."
        error="$part.img is corrupted."
    else
        read_part $part | head -c $size > "$new"
        error="$part does not match this kernel. Flash the package with driver partitions."
    fi
    [ "$(wc -c < "$new")" == "$size" ] && [ "$(sha256sum "$new" | cut -d' ' -f1)" == "$(read_driver $part 3)" ] || abort "$error"
done

# Describe the new driver partitions in copies of the vbmeta partitions
[ "$(httools_static disable-flags)" == enabled ] || abort "Verity is not enabled."
for part in vendor_dlkm:vbmeta system_dlkm:vbmeta_system; do
    avb=${part#*:}
    part=${part%:*}
    [ "$(httools_static avb $part)" == $avb ] || abort "Finding the vbmeta of $part failed."
    read_part $avb > "$STAGE/$avb.new"
    matches $avb "$STAGE/$avb.new" || abort "Reading $avb failed."
    (cd $BIN && httools_static patch $part "$STAGE/$part.new" "$STAGE/$avb.new" >&2) || abort "Updating $avb failed."
done

# Fill the partitions, init prefers an old AVB footer at the end over vbmeta
for part in $DRIVERS; do
    size=$(size_of $part) && [ "$(wc -c < "$STAGE/$part.new")" -le "$size" ] || abort "The new $part is too large."
    truncate -s $size "$STAGE/$part.new" || abort "Preparing $part failed."
done

# Boot image with the new kernel, unpacked again to check it
read_part boot > "$STAGE/boot.old"
matches boot "$STAGE/boot.old" || abort "Reading boot failed."
(
    cd "$STAGE/boot" && magiskboot unpack ../boot.old && [ -s kernel ] || exit 1
    cp "$AKHOME/Image" kernel && magiskboot repack ../boot.old ../boot.new || exit 1
    rm -f ./* && magiskboot unpack ../boot.new && cmp kernel "$AKHOME/Image"
) >&2 2>&1 || abort "Building the boot image failed."

CHANGED=
for part in $DRIVERS vbmeta vbmeta_system boot; do
    matches $part "$STAGE/$part.new" && continue
    [ "$(wc -c < "$STAGE/$part.new")" == "$(size_of $part)" ] || abort "The new $part has the wrong size."
    read_part $part > "$STAGE/$part.old"
    matches $part "$STAGE/$part.old" || abort "Saving the previous $part failed."
    CHANGED="$CHANGED $part"
done

for part in $CHANGED; do
    case $part in
        *_dlkm) release_part $part || abort "$part is in use and cannot be replaced while Android is running." ;;
    esac
done

# No output while writing, a stalled reader would block the restore
[ -z "$CHANGED" ] || ui_print "Writing$CHANGED..."
STATE=write
for part in $CHANGED; do
    WRITTEN="$WRITTEN $part"
    write_part $part "$STAGE/$part.new" || abort "Writing $part failed."
done
trap '' HUP INT TERM
trap - EXIT
drop_aliases

if [ "$CHANGED" ]; then
    ui_print "Everything was written and verified. Reboot now."
else
    ui_print "This package is already installed."
fi
