#!/usr/bin/env bash
# Shrink an offline ext4 partition and create a 500 GiB NTFS partition.
# Run only from a live Linux USB, with the target ext4 filesystem unmounted.
set -Eeuo pipefail

TARGET_GIB=500
DISK="${1:-/dev/nvme0n1}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Required command missing: $1"; }

[[ $EUID -eq 0 ]] || die 'Run this script as root from a live USB.'
[[ -b $DISK ]] || die "Not a block device: $DISK"
for c in lsblk parted blockdev findmnt e2fsck resize2fs dumpe2fs awk cut tr readlink partprobe udevadm; do need "$c"; done
need mkfs.ntfs

[[ $(lsblk -dn -o TYPE "$DISK" | tr -d '[:space:]') == disk ]] || die "$DISK is not a whole disk."
[[ $(lsblk -dn -o PTTYPE "$DISK" | tr -d '[:space:]') == gpt ]] || die 'Expected a GPT partition table.'
[[ $(blockdev --getss "$DISK") == 512 ]] || die 'This script expects 512-byte logical sectors.'

ROOT_PART="${DISK}p2"
SWAP_PART="${DISK}p3"
NEW_PART="${DISK}p4"
[[ -b $ROOT_PART && -b $SWAP_PART ]] || die "Expected $ROOT_PART (ext4) and $SWAP_PART (swap)."
[[ ! -b $NEW_PART ]] || die "$NEW_PART already exists; refusing to overwrite it."

[[ $(lsblk -dn -o FSTYPE "$ROOT_PART" | tr -d '[:space:]') == ext4 ]] || die "$ROOT_PART is not ext4."
[[ $(lsblk -dn -o FSTYPE "$SWAP_PART" | tr -d '[:space:]') == swap ]] || die "$SWAP_PART is not swap."

ROOT_MOUNT="$(lsblk -dn -o MOUNTPOINTS "$ROOT_PART" | tr -d '[:space:]')"
[[ -z $ROOT_MOUNT ]] || die "$ROOT_PART is mounted ($ROOT_MOUNT). Boot the live USB and ensure it is unmounted."
ROOT_SOURCE="$(findmnt -nro SOURCE / || true)"
[[ -z $ROOT_SOURCE || $(readlink -f "$ROOT_SOURCE" 2>/dev/null || true) != "$(readlink -f "$ROOT_PART")" ]] || die 'The target partition is the running root filesystem.'

PARTS="$(parted -m -s "$DISK" unit s print)"
partition_numbers="$(awk -F: '/^[0-9]+:/ {print $1}' <<<"$PARTS")"
[[ $partition_numbers == $'1\n2\n3' ]] || die 'Expected exactly three existing partitions numbered 1, 2, and 3.'
get_row() { awk -F: -v n="$1" '$1 == n {print; found=1} END {if (!found) exit 1}' <<<"$PARTS"; }
row2="$(get_row 2)" || die 'Could not read partition 2 from the GPT table.'
row3="$(get_row 3)" || die 'Could not read partition 3 from the GPT table.'
start2="$(cut -d: -f2 <<<"$row2" | tr -d 's')"
end2="$(cut -d: -f3 <<<"$row2" | tr -d 's')"
start3="$(cut -d: -f2 <<<"$row3" | tr -d 's')"
part2_type="$(cut -d: -f5 <<<"$row2")"
part3_type="$(cut -d: -f5 <<<"$row3")"
[[ $part2_type == ext4 && $part3_type == linux-swap\(v1\) ]] || die 'Partition table types differ from the expected ext4 p2 and swap p3.'
[[ $start2 =~ ^[0-9]+$ && $end2 =~ ^[0-9]+$ && $start3 =~ ^[0-9]+$ ]] || die 'Could not parse partition boundaries.'
(( start3 > end2 + 1 )) || die 'There is no free space between p2 and p3 to create the new partition.'

# Reserve exactly 500 GiB (in 512-byte sectors) immediately before p3.
target_sectors=$(( TARGET_GIB * 1024 * 1024 * 1024 / 512 ))
new_start=$(( start3 - target_sectors ))
new_end=$(( start3 - 1 ))
target_end=$(( new_start - 1 ))
(( new_start > start2 && target_end > start2 )) || die 'The requested 500 GiB does not fit in the current layout.'

block_size="$(dumpe2fs -h "$ROOT_PART" 2>/dev/null | awk -F: '/^Block size:/ {gsub(/[[:space:]]/, "", $2); print $2; exit}')"
current_blocks="$(dumpe2fs -h "$ROOT_PART" 2>/dev/null | awk -F: '/^Block count:/ {gsub(/[[:space:]]/, "", $2); print $2; exit}')"
[[ $block_size =~ ^[0-9]+$ && $current_blocks =~ ^[0-9]+$ ]] || die 'Could not read ext4 block size/count.'
partition_bytes=$(( (target_end - start2 + 1) * 512 ))
# Leave 1 GiB inside p2 as a margin between ext4 and its new partition boundary.
target_blocks=$(( (partition_bytes - 1024 * 1024 * 1024) / block_size ))
(( target_blocks > 0 && target_blocks < current_blocks )) || die 'Calculated ext4 target size is invalid.'
minimum_blocks="$(resize2fs -P "$ROOT_PART" 2>&1 | awk '/Estimated minimum size/ {print $NF; exit}')"
[[ $minimum_blocks =~ ^[0-9]+$ ]] || die 'Could not determine ext4 minimum size.'
(( target_blocks > minimum_blocks )) || die 'Current ext4 data will not fit in the reduced partition. Free space and retry.'

printf '\nPlanned changes on %s:\n' "$DISK"
printf '  ext4: %s, end sector %s -> %s\n' "$ROOT_PART" "$end2" "$target_end"
printf '  new NTFS: %s, sectors %s-%s (500 GiB)\n' "$NEW_PART" "$new_start" "$new_end"
printf '  swap: %s remains in place; it may be temporarily disabled during the operation.\n' "$SWAP_PART"
printf '\nThis is destructive if the wrong disk is selected or power is lost. Ensure you have a backup.\n'
printf 'To proceed, type exactly: CREATE-NTFS-ON-%s\n> ' "$(basename "$DISK")"
IFS= read -r answer
[[ $answer == "CREATE-NTFS-ON-$(basename "$DISK")" ]] || die 'Confirmation did not match; no changes made.'

if awk -v d="$SWAP_PART" '$1 == d {found=1} END {exit !found}' /proc/swaps; then
  swapoff "$SWAP_PART"
fi

printf '\nChecking ext4 filesystem...\n'
e2fsck -f "$ROOT_PART"
printf '\nShrinking ext4 filesystem...\n'
resize2fs "$ROOT_PART" "$target_blocks"
e2fsck -f "$ROOT_PART"

printf '\nShrinking partition 2...\n'
parted -s "$DISK" unit s resizepart 2 "${target_end}s"
partprobe "$DISK"
udevadm settle

printf '\nCreating NTFS partition...\n'
parted -s "$DISK" unit s mkpart ntfs "${new_start}s" "${new_end}s"
partprobe "$DISK"
udevadm settle
[[ -b $NEW_PART ]] || die "Expected new partition $NEW_PART was not created. The filesystem and p2 were already resized; inspect with lsblk before continuing."
parted -s "$DISK" set 4 msftdata on
mkfs.ntfs -F -Q -L DATA "$NEW_PART"

printf '\nDone. Resulting layout:\n'
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINTS "$DISK"
printf '\nThe swap partition was left intact. Re-enable it if it was active before: swapon %s\n' "$SWAP_PART"
