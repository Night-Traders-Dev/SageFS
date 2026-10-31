# SageFS Kernel Driver (Phase 9)

`sagefs.c` is a Linux VFS kernel module that registers the `sagefs` filesystem type,
enabling `mount -t sagefs /dev/sdb /mnt/sagefs` directly through the kernel block layer.

## Build

```bash
cd src/kernel
make CC=clang LD=ld.lld
sudo insmod sagefs.ko
```

## Test

```bash
# nodev mount (no block device required)
sudo mount -t sagefs none /mnt/sagefs
stat /mnt/sagefs
sudo umount /mnt/sagefs

# block device mount
# sudo mount -t sagefs /dev/sdb /mnt/sagefs
```

## Dependencies

- Linux kernel headers 7.1.x (Debian Sid)
- clang + ld.lld (or gcc)
- kernel module build system (kbuild)

## Current Status

- Module loads and unloads cleanly
- `mount -t sagefs none /mnt` works, `stat` and `ls` on the root succeed
- `umount` works; the superblock is released with `kill_anon_super`
- Inode cache uses `alloc_inode_sb` and an `inode_init_once` constructor, which
  fixed the i_lru/kernel 7.1 OOM crash on `ls` and `umount`
- Directory iteration tracks `ctx->pos` correctly, so `ls` no longer loops
- Block device path (`get_tree_bdev`) is not implemented yet; the driver is
  nodev-only and does not parse the on-disk superblock or inode table
