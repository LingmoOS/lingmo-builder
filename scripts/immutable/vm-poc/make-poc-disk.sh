#!/bin/bash
#
# Phase 1 VM PoC：把不可变 ISO 的 /install 载荷部署到一个磁盘镜像。
#
# 只操作 --disk 指定的镜像文件（通过 loop 设备），不会触碰宿主分区。
# 需要 root（losetup/mount/grub-install）。
#
# 示例：
#   sudo ./make-poc-disk.sh --iso ../images/lingmoOS-5.0-immutable-amd64.iso \
#       --disk /tmp/lingmo-immutable.img --size 48G --slot a --uefi
#   sudo ./make-poc-disk.sh --iso ../images/... --disk /tmp/lingmo-immutable.img --slot b --uefi

set -euo pipefail

ISO=""
DISK=""
SIZE="48G"
SLOT="a"
ACTIVE_SLOT=""
NEXT_SLOT=""
FIRMWARE="uefi"
FORCE=""
KEEP=""
REUSE=""
TEST_SHELL=""

usage() {
    cat <<'EOF'
Usage: make-poc-disk.sh --iso <iso> --disk <disk.img> [options]

Options:
  --iso <path>      immutable ISO produced by scripts/immutable/build.sh
  --disk <path>     raw disk image (created if missing)
  --size <size>     disk size when creating (default: 48G)
  --slot a|b        slot to write (default: a)
  --active a|b      mark a slot as active in grubenv (default: written slot)
  --next a|b        set one-shot next slot with 2 tries (for A/B tests)
  --uefi            install UEFI GRUB (default)
  --bios            install legacy BIOS GRUB
  --force           overwrite an existing disk image
  --reuse           keep existing partitions and data; only write/update a slot
  --test-shell      boot the debug shell entry by default (init=/bin/sh)
  --keep            keep the temporary extraction directory
  -h, --help        show this help
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
    --iso) ISO="$2"; shift 2 ;;
    --disk) DISK="$2"; shift 2 ;;
    --size) SIZE="$2"; shift 2 ;;
    --slot) SLOT="$2"; shift 2 ;;
    --active) ACTIVE_SLOT="$2"; shift 2 ;;
    --next) NEXT_SLOT="$2"; shift 2 ;;
    --uefi) FIRMWARE="uefi"; shift ;;
    --bios) FIRMWARE="bios"; shift ;;
    --force) FORCE="1"; shift ;;
    --reuse) REUSE="1"; shift ;;
    --test-shell) TEST_SHELL="1"; shift ;;
    --keep) KEEP="1"; shift ;;
    -h | --help) usage ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 1 ;;
    esac
done

[ -n "$ISO" ] || { echo "ERROR: --iso is required" >&2; exit 1; }
[ -n "$DISK" ] || { echo "ERROR: --disk is required" >&2; exit 1; }
[ -f "$ISO" ] || { echo "ERROR: ISO not found: $ISO" >&2; exit 1; }
case "$SLOT" in a | b) ;; *) echo "ERROR: --slot must be a or b" >&2; exit 1 ;; esac
case "$ACTIVE_SLOT" in "" | a | b) ;; *) echo "ERROR: --active must be a or b" >&2; exit 1 ;; esac
case "$NEXT_SLOT" in "" | a | b) ;; *) echo "ERROR: --next must be a or b" >&2; exit 1 ;; esac

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: run as root (losetup/mount/grub-install are required)" >&2
    exit 1
fi

for tool in xorriso losetup sgdisk mkfs.vfat mkfs.ext4 blkid dd grub-install grub-editenv blockdev; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: missing command: $tool" >&2; exit 1; }
done

if [ -e "$DISK" ] && [ -z "$FORCE" ] && [ -z "$REUSE" ]; then
    echo "ERROR: $DISK already exists; pass --force to overwrite or --reuse to update a slot" >&2
    exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/lingmo-poc.XXXXXX")"
LOOP=""
BOOT_MNT="$WORK/boot"
ESP_MNT="$WORK/esp"
DATA_MNT="$WORK/data"

cleanup() {
    set +e
    for mnt in "$DATA_MNT" "$BOOT_MNT" "$ESP_MNT"; do
        mountpoint -q "$mnt" 2>/dev/null && umount "$mnt"
    done
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
    if [ -z "$KEEP" ]; then
        rm -rf "$WORK"
    else
        echo "I: kept work directory: $WORK"
    fi
}
trap cleanup EXIT

echo "I: extracting /install from $ISO"
mkdir -p "$WORK/install"
# xorriso 可能对可容忍问题返回 SORRY，因此以实际提取出的载荷文件为准。
xorriso -osirrox on -return_with SORRY 0 -indev "$ISO" -extract /install "$WORK/install" \
    >/dev/null 2>&1 || true
[ -f "$WORK/install/rootfs.squashfs" ] || { echo "ERROR: ISO has no /install/rootfs.squashfs" >&2; exit 1; }

if [ -n "$REUSE" ]; then
    [ -e "$DISK" ] || { echo "ERROR: --reuse requires an existing disk" >&2; exit 1; }
else
    if [ ! -e "$DISK" ]; then
        echo "I: creating $DISK ($SIZE)"
        truncate -s "$SIZE" "$DISK"
    fi

    echo "I: partitioning $DISK"
    sgdisk -Z "$DISK" >/dev/null
    sgdisk -n 1:0:+512M -t 1:ef00 -c 1:ESP "$DISK" >/dev/null
    sgdisk -n 2:0:+2G   -t 2:8300 -c 2:boot "$DISK" >/dev/null
    sgdisk -n 3:0:+14G  -t 3:8300 -c 3:slotA "$DISK" >/dev/null
    sgdisk -n 4:0:+14G  -t 4:8300 -c 4:slotB "$DISK" >/dev/null
    sgdisk -n 5:0:0     -t 5:8300 -c 5:data "$DISK" >/dev/null
fi

LOOP="$(losetup -Pf --show "$DISK")"
command -v udevadm >/dev/null 2>&1 && udevadm settle || sleep 1

P1="${LOOP}p1"
P2="${LOOP}p2"
P3="${LOOP}p3"
P4="${LOOP}p4"
P5="${LOOP}p5"

if [ -z "$REUSE" ]; then
    echo "I: formatting boot/data/ESP"
    mkfs.vfat -F32 -n ESP "$P1" >/dev/null
    mkfs.ext4 -F -L boot "$P2" >/dev/null
    mkfs.ext4 -F -L data "$P5" >/dev/null
fi

mkdir -p "$ESP_MNT" "$BOOT_MNT" "$DATA_MNT"
mount "$P1" "$ESP_MNT"
mount "$P2" "$BOOT_MNT"
mount "$P5" "$DATA_MNT"

if [ -z "$REUSE" ]; then
    # 初始化数据分区的 /var、/home 与 overlay 目录。
    mkdir -p "$DATA_MNT/var" "$DATA_MNT/home" \
        "$DATA_MNT/overlay/upper" "$DATA_MNT/overlay/work" "$DATA_MNT/staging"
    mkdir -p "$WORK/lower"
    mount -o loop,ro "$WORK/install/rootfs.squashfs" "$WORK/lower"
    cp -a "$WORK/lower/var/." "$DATA_MNT/var/"
    umount "$WORK/lower"

    # Phase 1 由 systemd 依据 fstab 绑定 /var 与 /home；数据分区本身由
    # initramfs 挂载在 /run/lingmo/data 并 bind 到 /data。
    mkdir -p "$DATA_MNT/overlay/upper/etc"
    cat >"$DATA_MNT/overlay/upper/etc/fstab" <<EOF
/data/var /var none bind 0 0
/data/home /home none bind 0 0
EOF
fi

TARGET_SLOT_DEV="$P3"
[ "$SLOT" = "b" ] && TARGET_SLOT_DEV="$P4"

payload_size="$(stat -c%s "$WORK/install/rootfs.squashfs")"
slot_size="$(blockdev --getsize64 "$TARGET_SLOT_DEV")"
if [ "$payload_size" -gt "$slot_size" ]; then
    echo "ERROR: payload ($payload_size) is larger than slot $SLOT ($slot_size)" >&2
    exit 1
fi

echo "I: writing rootfs.squashfs to slot $SLOT"
dd if="$WORK/install/rootfs.squashfs" of="$TARGET_SLOT_DEV" bs=4M conv=fsync status=none

cp -f "$WORK/install/vmlinuz" "$BOOT_MNT/vmlinuz-$SLOT"
cp -f "$WORK/install/initrd.img" "$BOOT_MNT/initrd.img-$SLOT"

version="$(sed -n 's/.*"version": "\([^"]*\)".*/\1/p' "$WORK/install/manifest.json" | head -n1)"
version="${version:-unknown}"

partuuid() {
    blkid -s PARTUUID -o value "$1"
}

A_UUID="$(partuuid "$P3")"
B_UUID="$(partuuid "$P4")"
DATA_UUID="$(partuuid "$P5")"
[ -n "$A_UUID" ] && [ -n "$B_UUID" ] && [ -n "$DATA_UUID" ] || {
    echo "ERROR: cannot read PARTUUIDs" >&2
    exit 1
}

SLOT_ENV="$BOOT_MNT/lingmo/slots.env"
mkdir -p "$BOOT_MNT/lingmo"
if [ -f "$SLOT_ENV" ]; then
    # shellcheck disable=SC1090
    . "$SLOT_ENV"
fi

LINGMO_DATA_PARTUUID="$DATA_UUID"
if [ "$SLOT" = "a" ]; then
    LINGMO_A_VERSION="$version"
    LINGMO_A_KERNEL="vmlinuz-a"
    LINGMO_A_INITRD="initrd.img-a"
    LINGMO_A_PARTUUID="$A_UUID"
else
    LINGMO_B_VERSION="$version"
    LINGMO_B_KERNEL="vmlinuz-b"
    LINGMO_B_INITRD="initrd.img-b"
    LINGMO_B_PARTUUID="$B_UUID"
fi
LINGMO_ACTIVE="${ACTIVE_SLOT:-${LINGMO_ACTIVE:-$SLOT}}"

{
    printf 'LINGMO_ACTIVE=%s\n' "${LINGMO_ACTIVE:-$SLOT}"
    printf 'LINGMO_DATA_PARTUUID=%s\n' "$LINGMO_DATA_PARTUUID"
    printf 'LINGMO_A_VERSION=%s\n' "${LINGMO_A_VERSION:-}"
    printf 'LINGMO_A_KERNEL=%s\n' "${LINGMO_A_KERNEL:-}"
    printf 'LINGMO_A_INITRD=%s\n' "${LINGMO_A_INITRD:-}"
    printf 'LINGMO_A_PARTUUID=%s\n' "${LINGMO_A_PARTUUID:-}"
    printf 'LINGMO_B_VERSION=%s\n' "${LINGMO_B_VERSION:-}"
    printf 'LINGMO_B_KERNEL=%s\n' "${LINGMO_B_KERNEL:-}"
    printf 'LINGMO_B_INITRD=%s\n' "${LINGMO_B_INITRD:-}"
    printf 'LINGMO_B_PARTUUID=%s\n' "${LINGMO_B_PARTUUID:-}"
} >"$SLOT_ENV"

cat >"$BOOT_MNT/lingmo/slots.json" <<EOF
{
  "active": "${LINGMO_ACTIVE:-$SLOT}",
  "slots": {
    "a": {"version": "${LINGMO_A_VERSION:-}", "kernel": "${LINGMO_A_KERNEL:-}", "initrd": "${LINGMO_A_INITRD:-}", "partuuid": "${LINGMO_A_PARTUUID:-}"},
    "b": {"version": "${LINGMO_B_VERSION:-}", "kernel": "${LINGMO_B_KERNEL:-}", "initrd": "${LINGMO_B_INITRD:-}", "partuuid": "${LINGMO_B_PARTUUID:-}"}
  }
}
EOF

if [ "$FIRMWARE" = "uefi" ]; then
    echo "I: installing UEFI GRUB (removable)"
    grub-install --target=x86_64-efi --efi-directory="$ESP_MNT" \
        --boot-directory="$BOOT_MNT" --removable --no-nvram
else
    echo "I: installing BIOS GRUB"
    grub-install --target=i386-pc --boot-directory="$BOOT_MNT" "$LOOP"
fi

mkdir -p "$BOOT_MNT/grub"

GRUBENV="$BOOT_MNT/grub/grubenv"
rm -f "$GRUBENV"
grub-editenv "$GRUBENV" create
grub-editenv "$GRUBENV" set lingmo_active="$LINGMO_ACTIVE"
if [ -n "$NEXT_SLOT" ]; then
    grub-editenv "$GRUBENV" set lingmo_next="$NEXT_SLOT"
    grub-editenv "$GRUBENV" set lingmo_tries_left=2
else
    grub-editenv "$GRUBENV" unset lingmo_next 2>/dev/null || true
    grub-editenv "$GRUBENV" unset lingmo_tries_left 2>/dev/null || true
fi
if [ -n "$TEST_SHELL" ]; then
    grub-editenv "$GRUBENV" set lingmo_test_shell=1
else
    grub-editenv "$GRUBENV" unset lingmo_test_shell 2>/dev/null || true
fi

# PoC 直接生成 grub.cfg，不依赖 grub-mkconfig（Phase 2 才走安装器）。
# 默认项与尝试次数逻辑与 /etc/grub.d/10_lingmo_slots 一致，便于测试回退。
cat >"$BOOT_MNT/grub/grub.cfg" <<'GRUB'
set timeout=5

serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console

insmod loadenv
if [ -f "${prefix}/grubenv" ]; then
  load_env
fi
if [ -z "${lingmo_active}" ]; then
  set lingmo_active=a
fi
set lingmo_default=lingmo-${lingmo_active}
if [ -n "${lingmo_next}" ]; then
  if [ "${lingmo_next}" != "${lingmo_active}" ]; then
    if [ -n "${lingmo_tries_left}" ]; then
      if [ "${lingmo_tries_left}" = "2" ]; then
        set lingmo_tries_left=1
        save_env lingmo_tries_left
        set lingmo_default=lingmo-${lingmo_next}
      else
        if [ "${lingmo_tries_left}" = "1" ]; then
          set lingmo_tries_left=0
          save_env lingmo_tries_left
          set lingmo_default=lingmo-${lingmo_next}
        fi
      fi
    fi
  fi
fi
set default=${lingmo_default}
GRUB

{
    printf 'menuentry "Lingmo OS (A) %s" --id lingmo-a {\n' "${LINGMO_A_VERSION:-}"
    printf '  linux /vmlinuz-a root=PARTUUID=%s rootfstype=squashfs ro lingmo.slot=a lingmo.data=PARTUUID=%s quiet splash console=ttyS0,115200 panic=5\n' "$A_UUID" "$DATA_UUID"
    printf '  initrd /initrd.img-a\n}\n\n'

    if [ -n "${LINGMO_B_PARTUUID:-}" ] && [ -f "$BOOT_MNT/vmlinuz-b" ]; then
        printf 'menuentry "Lingmo OS (B) %s" --id lingmo-b {\n' "${LINGMO_B_VERSION:-}"
        printf '  linux /vmlinuz-b root=PARTUUID=%s rootfstype=squashfs ro lingmo.slot=b lingmo.data=PARTUUID=%s quiet splash console=ttyS0,115200 panic=5\n' "$B_UUID" "$DATA_UUID"
        printf '  initrd /initrd.img-b\n}\n\n'
    fi

    printf 'menuentry "Lingmo OS (A) 调试 Shell" --id lingmo-a-shell {\n'
    printf '  linux /vmlinuz-a root=PARTUUID=%s rootfstype=squashfs ro lingmo.slot=a lingmo.data=PARTUUID=%s console=ttyS0,115200 panic=5 init=/bin/sh\n' "$A_UUID" "$DATA_UUID"
    printf '  initrd /initrd.img-a\n}\n\n'

    if [ -n "${LINGMO_B_PARTUUID:-}" ] && [ -f "$BOOT_MNT/vmlinuz-b" ]; then
        printf 'menuentry "Lingmo OS (B) 调试 Shell" --id lingmo-b-shell {\n'
        printf '  linux /vmlinuz-b root=PARTUUID=%s rootfstype=squashfs ro lingmo.slot=b lingmo.data=PARTUUID=%s console=ttyS0,115200 panic=5 init=/bin/sh\n' "$B_UUID" "$DATA_UUID"
        printf '  initrd /initrd.img-b\n}\n\n'
    fi

    printf 'menuentry "Lingmo OS 恢复模式" --id lingmo-recovery {\n'
    printf '  linux /vmlinuz-a root=PARTUUID=%s rootfstype=squashfs ro lingmo.slot=a lingmo.data=PARTUUID=%s lingmo.overlay=0 single console=ttyS0,115200 panic=5\n' "$A_UUID" "$DATA_UUID"
    printf '  initrd /initrd.img-a\n}\n'
} >>"$BOOT_MNT/grub/grub.cfg"

# --test-shell 直接覆盖默认项；不依赖 grubenv 的 load_env 实现差异。
if [ -n "$TEST_SHELL" ]; then
    printf 'set default="lingmo-%s-shell"\n' "$LINGMO_ACTIVE" >>"$BOOT_MNT/grub/grub.cfg"
fi

echo "I: PoC disk ready: $DISK (slot $SLOT, active ${LINGMO_ACTIVE:-$SLOT})"
cat <<EOF

Boot with QEMU (UEFI, Debian 13 OVMF paths):
  cp /usr/share/OVMF/OVMF_VARS_4M.fd /tmp/lingmo-vars.fd
  qemu-system-x86_64 -enable-kvm -m 4096 -nographic \\
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \\
    -drive if=pflash,format=raw,file=/tmp/lingmo-vars.fd \\
    -drive file=$DISK,format=raw,if=virtio

Then check inside the VM:
  findmnt -no FSTYPE,SOURCE /
  mount | grep -E 'overlay|squashfs'
  cat /boot/lingmo/slots.env
EOF
