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

sudo install -m 0755 contrib/systemd/sagefs-tmp /usr/local/sbin/sagefs-tmp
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

## Remove

```bash
sudo systemctl disable --now sagefs-tmp.service
sudo systemctl unmask tmp.mount
sudo rm /usr/local/sbin/sagefs-tmp
sudo rm /etc/systemd/system/sagefs-tmp.service
sudo systemctl daemon-reload
```

Reboot or remount `/tmp` after removal.
