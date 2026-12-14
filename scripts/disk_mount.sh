#!/bin/bash
# 仅供明确指定空白设备时单独使用；安装流程不会调用此脚本。
set -euo pipefail
if [[ $# != 2 ]]; then
    echo "Usage: sudo bash disk_mount.sh /dev/<empty-disk> /data<N>" >&2
    exit 1
fi
disk=$(readlink -f "$1")
mount_dir=$2
[[ -b $disk && $(lsblk -dnro TYPE "$disk") == disk ]] || {
    echo 'Target must be a whole block disk' >&2; exit 1;
}
[[ $mount_dir =~ ^/data[0-9]+$ && ! -L $mount_dir ]] || {
    echo 'Mount point must be an explicit /data<N> directory' >&2; exit 1;
}
[[ $(lsblk -nrpo NAME "$disk" | wc -l) == 1 ]] || {
    echo 'Refusing disk with partitions or device-mapper children' >&2; exit 1;
}
[[ -z $(lsblk -nrpo MOUNTPOINT "$disk" | tr -d '[:space:]') ]] || {
    echo 'Refusing mounted disk' >&2; exit 1;
}
[[ -z $(wipefs -n "$disk") ]] || {
    echo 'Refusing disk with an existing filesystem or partition signature' >&2; exit 1;
}
if [[ -e $mount_dir ]] && [[ ! -d $mount_dir || -n $(find "$mount_dir" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
    echo 'Refusing nonempty or invalid mount point' >&2; exit 1
fi
if mountpoint -q "$mount_dir" || awk -v path="$mount_dir" '$2==path {found=1} END {exit !found}' /etc/fstab; then
    echo 'Refusing mount point already mounted or listed in fstab' >&2; exit 1
fi
echo "Initializing verified blank disk $disk at $mount_dir"
parted -s "$disk" mklabel gpt
parted -s "$disk" mkpart primary 0% 100%
partprobe "$disk"
udevadm settle
partition=$(lsblk -nrpo NAME,TYPE "$disk" | awk '$2=="part" {print $1; exit}')
[[ -n $partition && -b $partition ]] || { echo 'Partition was not created' >&2; exit 1; }
mkfs.ext4 "$partition"
mkdir -p "$mount_dir"
mount "$partition" "$mount_dir"
uuid=$(blkid -s UUID -o value "$partition")
[[ -n $uuid ]] || { echo 'Missing filesystem UUID' >&2; exit 1; }
cp -p /etc/fstab "/etc/fstab.before-starrocks-$(date +%Y%m%d%H%M%S)"
printf 'UUID=%s %s ext4 defaults 0 0\n' "$uuid" "$mount_dir" >> /etc/fstab
systemctl daemon-reload
findmnt "$mount_dir"
