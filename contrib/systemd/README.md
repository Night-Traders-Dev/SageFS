# SageFS `/tmp` systemd example

This directory contains an **optional, experimental** early-boot setup that
mounts `/tmp` with SageFS and falls back to tmpfs if the module or mount fails.
Test it in a disposable VM before enabling it on a host.

## Install

```bash
# Build and install the module first
(cd src/kernel && make CC=clang LD=ld.lld)
sudo make -C src/kernel modules_install
sudo depmod -a

sudo install -m 0755 contrib/systemd/sagefs-tmp /usr/sbin/sagefs-tmp
sudo install -m 0644 contrib/systemd/sagefs-tmp.service /etc/systemd/system/
sudo systemctl mask tmp.mount
sudo systemctl daemon-reload
sudo systemctl enable --now sagefs-tmp.service
```

`tmp.mount` is masked because two units must not try to mount `/tmp`.

## Configure

Override the defaults with a drop-in:

```ini
# /etc/systemd/system/sagefs-tmp.service.d/override.conf
[Service]
Environment=SAGEFS_TMP_SIZE=1G
Environment=SAGEFS_TMP_INODES=1M
Environment=SAGEFS_TMP_MODE=1777
```

The script always applies `nosuid,nodev,noexec` and uses `mode=1777` by
default. Do not use `size=0` on a production host.

## Verify

```bash
findmnt /tmp
grep ' /tmp ' /proc/mounts
```

If SageFS cannot load or mount, the script logs a warning and mounts tmpfs with
the same limits. The fallback keeps the host bootable but means `/tmp` is no
longer running SageFS.

## Real systemd boot/fallback test

`test-systemd-vm.sh` boots a disposable Ubuntu cloud image under the host
kernel in QEMU/KVM, installs the module and unit, and verifies both paths across
real systemd reboots:

1. Reboot with the module available and require `/tmp` to be `sagefs`.
2. Reboot with the module disabled and require `/tmp` to be `tmpfs`, the unit
to succeed, and the fallback warning to appear in the journal.

The script downloads/caches a cloud image under `~/.cache/sagefs-test`, builds a
host-kernel dracut initramfs, and feeds cloud-init a NoCloud seed over a local
HTTP server. It also removes the cloud image's `/boot/efi` mount from the raw
backing disk before the first boot, because that mount does not exist when the
image is booted with the host kernel. It does not touch the host's `/tmp` or
installed modules.

```bash
# Requires qemu-system-x86_64, qemu-img, dracut, python3, ssh, debugfs,
# sfdisk, and /dev/kvm.
contrib/systemd/test-systemd-vm.sh
```

Set `SAGEFS_VM_CACHE` to change the cache directory. A retry of the first
cloud-image boot is built into the harness as a precaution; the `/boot/efi`
fstab fix lets recent runs boot on the first try.

Set `SAGEFS_VM_USE_PACKAGES=1` to build the Debian packages and install them in
the VM instead of copying the module and unit manually. That mode also needs
`dpkg-buildpackage` and `dpkg-parsechangelog`; it verifies the package payload
and unit path, then copies the host-built module into the guest because the
guest does not have headers for the host kernel. The guest's apt must be able
to install the `dkms` dependency. It also removes the packages at the end to
check that the unit and DKMS source are cleaned up:

```bash
SAGEFS_VM_USE_PACKAGES=1 contrib/systemd/test-systemd-vm.sh
```

## Remove

```bash
sudo systemctl disable --now sagefs-tmp.service
sudo systemctl unmask tmp.mount
sudo rm /usr/sbin/sagefs-tmp
sudo rm /etc/systemd/system/sagefs-tmp.service
sudo systemctl daemon-reload
```

Reboot or remount `/tmp` after removal.
