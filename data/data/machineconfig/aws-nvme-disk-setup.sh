#!/bin/bash
# Discovers an EBS volume on an AWS Nitro instance by its block device mapping
# name, then partitions and formats it. Nitro instances expose EBS volumes as
# NVMe devices with non-deterministic naming; the traditional /dev/sd* symlinks
# are not available during early boot, so the script reads the vendor-specific
# data via "nvme amzn id-ctrl" to match the intended device.
#
# The service running this script starts on every boot, so the script never
# wipes a disk. A volume created from the instance's block device mapping is
# blank on first boot; a disk that is not blank is either already set up or
# holds data that must not be touched:
#   - partition 1 is labelled <label> and carries the expected filesystem or
#     swap signature: already set up, exit 0
#   - the disk carries no signature at all: partition and format it
#   - anything else: refuse and exit 1, leaving the disk untouched
# Both checks read the disk itself (sfdisk, wipefs, blkid -p) rather than the
# udev database, so they do not depend on udev having processed the device.
#
# Usage: aws-nvme-disk-setup.sh <bdev> <label> <disk-type>
#   bdev      - block device mapping name without /dev/ prefix (e.g. "sdb")
#   label     - partition label (e.g. "etcd")
#   disk-type - one of: etcd, swap, userDefined

set -euo pipefail

TARGET_BDEV="$1"
LABEL="$2"
DISK_TYPE="$3"

# Seconds to wait for the volume's NVMe device, and then for its partition, to appear.
DEVICE_TIMEOUT=120
PARTITION_TIMEOUT=30

case "$DISK_TYPE" in
  swap) FS_TYPE=swap ;;
  *) FS_TYPE=xfs ;;
esac

# find_device prints the NVMe device whose block device mapping name, which AWS
# stores in the controller's vendor-specific data, is $TARGET_BDEV.
find_device() {
  local dev bdev
  for dev in /dev/nvme*n1; do
    [ -b "$dev" ] || continue
    bdev=$(nvme amzn id-ctrl "$dev" 2>/dev/null | awk '/^bdev/{print $3}') || continue
    # Volumes attached after launch store the name with a /dev/ prefix.
    if [ "${bdev#/dev/}" = "$TARGET_BDEV" ]; then
      echo "$dev"
      return 0
    fi
  done
  return 1
}

DEVICE=""
for _ in $(seq "$DEVICE_TIMEOUT"); do
  if DEVICE=$(find_device); then
    break
  fi
  sleep 1
done
if [ -z "$DEVICE" ]; then
  echo "ERROR: no NVMe device found with bdev=$TARGET_BDEV after ${DEVICE_TIMEOUT}s" >&2
  exit 1
fi
PART="${DEVICE}p1"

if [ "$(sfdisk --part-label "$DEVICE" 1 2>/dev/null)" = "$LABEL" ] &&
  [ "$(blkid -p -s TYPE -o value "$PART" 2>/dev/null)" = "$FS_TYPE" ]; then
  echo "$DEVICE (bdev=$TARGET_BDEV) is already set up as $LABEL, nothing to do"
  exit 0
fi

if [ -n "$(wipefs --no-act "$DEVICE")" ]; then
  echo "ERROR: $DEVICE (bdev=$TARGET_BDEV) is not blank and is not set up as $LABEL ($FS_TYPE on partition 1); refusing to touch it" >&2
  echo "Signatures found on $DEVICE:" >&2
  wipefs --no-act "$DEVICE" >&2
  echo "If this disk is meant to be set up from scratch, wipe it with 'wipefs -a $DEVICE' and restart this service" >&2
  exit 1
fi

echo "Setting up blank $DEVICE (bdev=$TARGET_BDEV) as $LABEL ($DISK_TYPE)"

case "$DISK_TYPE" in
  swap)
    echo "start=2048, type=0657FD6D-A4AB-43C4-84E5-0933C84B4F4F, name=$LABEL" | sfdisk --label gpt "$DEVICE"
    ;;
  *)
    echo "start=2048, name=$LABEL" | sfdisk --label gpt "$DEVICE"
    ;;
esac

for _ in $(seq "$PARTITION_TIMEOUT"); do
  [ -b "$PART" ] && break
  sleep 1
done
if [ ! -b "$PART" ]; then
  echo "ERROR: partition $PART did not appear after ${PARTITION_TIMEOUT}s" >&2
  exit 1
fi

# Format the partition just created on this disk rather than going through
# /dev/disk/by-partlabel, which could resolve to another disk with the same label.
case "$DISK_TYPE" in
  swap)
    mkswap -L "$LABEL" "$PART"
    ;;
  *)
    mkfs.xfs -L "$LABEL" "$PART"
    ;;
esac

# Let udev create /dev/disk/by-partlabel/$LABEL before the mount or swap unit starts.
udevadm settle
