# Immutable image pipeline

This directory builds the L2 immutable OS image (A/B read-only squashfs slots
plus a writable overlay). It is **independent** of the default Live pipeline:

- It has its own `build.sh`, `auto/config`, `auto/clean`, chroot, cache and
  `images/` output.
- It never reads `scripts/.getopt.sh` and never writes to
  `scripts/config`, `scripts/chroot`, `scripts/binary` or
  `scripts/lingmo-config`.
- At build time `auto/config` copies `../lingmo-config/common` and the selected
  `variant-*` into this directory's `config/`, then overlays `overlay/`.
  The default pipeline remains the source of the base package lists and
  boot parameters; `tests/check-parity.sh` fails if the `lb config` arguments
  drift.

## Build

```sh
cd lingmo-builder/scripts/immutable
sudo ./build.sh --variant everything
```

Output:

```
scripts/immutable/images/lingmoOS-<system-version>-immutable-<arch>.iso
```

The ISO contains an extra `/install/` directory:

```
/install/
├── rootfs.squashfs
├── vmlinuz
├── initrd.img
├── manifest.json
└── SHA256SUMS
```

The Live environment inside the ISO is unchanged (`core.lm/*.img` with
`module=core`).

## Isolation check

```sh
cd lingmo-builder
git diff --name-only | grep -E '^(scripts/build\.sh|scripts/auto/|scripts/lingmo-config/|\.getopt\.sh|\.github/workflows/build\.yml)$'
```

This command must produce no output.

## Phase 1 scope

Phase 1 delivers the build payload and a VM proof of concept. It does **not**
change the installer. See `vm-poc/README.md`.

Known limitations:

- Only amd64 is exercised by the VM PoC.
- The payload is not signed; SHA-256 only. dm-verity/signature is L3.
- `rootfs.squashfs` must stay at or below 12 GiB; the hook fails otherwise.
- `slots.env` is derived from `slots.json` for GRUB. GRUB does not parse JSON.

## Installer integration

The Calamares modules for the immutable layout live in the
`lingmo-installer-config` repository (`immutable-ci` branch) under
`calamares-modules/`. The installer mounts the overlay directly on the target
root: moving a mount that lives under a shared mountpoint (`/tmp`) is rejected
by the kernel during a Calamares run.

