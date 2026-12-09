# Phase 1 VM PoC

This script deploys the immutable ISO payload onto a raw VM disk so the boot
chain can be tested **without** the Lingmo installer.

It only operates on the `--disk` image file through a loop device. It does not
touch host partitions.

## Prerequisites

Host tools:

```sh
sudo apt-get install -y xorriso util-linux gdisk dosfstools e2fsprogs \
    grub-pc-bin grub-efi-amd64-bin qemu-system-x86 ovmf
```

Build the immutable ISO first:

```sh
cd lingmo-builder/scripts/immutable
sudo ./build.sh --variant everything
```

## Create slot A

```sh
cd lingmo-builder/scripts/immutable/vm-poc
sudo ./make-poc-disk.sh \
    --iso ../images/lingmoOS-5.0-immutable-amd64.iso \
    --disk /tmp/lingmo-immutable.img \
    --size 48G --slot a --uefi
```

## Boot

```sh
cp /usr/share/OVMF/OVMF_VARS_4M.fd /tmp/lingmo-vars.fd
qemu-system-x86_64 -enable-kvm -m 4096 -nographic \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file=/tmp/lingmo-vars.fd \
    -drive file=/tmp/lingmo-immutable.img,format=raw,if=virtio
```

GRUB is configured for `ttyS0` 115200, so the menu is visible on the serial
console. Select `Lingmo OS (A) 调试 Shell` for the checks below, or pass
`--test-shell` when creating the disk to make that entry the default.

Inside the debug shell:

```sh
mount -t proc proc /proc
findmnt -no FSTYPE,SOURCE /
mount | grep -E 'overlay|squashfs'
cat /proc/cmdline
cat /boot/lingmo/slots.env
cat /boot/lingmo/slots.json
```

Expected: `/` is `overlay`, the lower is the read-only squashfs slot,
`lingmo.slot=a` is on the kernel command line, and `/data` is mounted from the
data partition.

## Test writable state

In the debug shell, bind the data directories the same way systemd does on a
normal boot, then write markers:

```sh
mount --bind /data/var /var
mount --bind /data/home /home
echo test > /etc/lingmo-poc-test
echo test > /home/lingmo-poc-home
sync
reboot -f
```

After reboot, select the debug shell again and verify both files still exist.
On a normal (non-`init=/bin/sh`) boot, `/var` and `/home` are bind-mounted by
the fstab entries written into the overlay upper by the PoC script.

## Add slot B

```sh
sudo ./make-poc-disk.sh \
    --iso ../images/lingmoOS-5.0-immutable-amd64.iso \
    --disk /tmp/lingmo-immutable.img --slot b --reuse --uefi
```

`--reuse` keeps the existing partitions and data partition; the script only
writes the B slot and updates `slots.env`/`slots.json`/`grub.cfg`. It keeps
`lingmo_active=a`. Select `Lingmo OS (B)` in the GRUB menu to boot it.

## Rollback check

Create B as the one-shot next slot with two tries:

```sh
sudo ./make-poc-disk.sh \
    --iso ../images/lingmoOS-5.0-immutable-amd64.iso \
    --disk /tmp/lingmo-immutable.img --slot b --reuse --next b --uefi
```

Then corrupt the B slot before boot:

```sh
# Replace <slotB> with the actual loop partition, see `losetup -l`.
sudo dd if=/dev/zero of=/dev/loopXp4 bs=1M count=8 conv=fsync
```

Boot with `-nographic`. The B kernel panics, `panic=5` reboots, GRUB
decrements `lingmo_tries_left`, and after the tries are exhausted the default
falls back to `lingmo-a`. Check the serial output and:

```sh
sudo grub-editenv /mnt/boot/grub/grubenv list
```

Phase 1 only verifies the GRUB tries/fallback path; the systemd health-check
commit is Phase 3.
