# SageFS Kernel Driver (Phase 9)

`sagefs.c` is a Linux VFS kernel module that registers the `sagefs` filesystem
type. The current implementation is an in-memory nodev filesystem backed by the
VFS inode and page caches; it does not read the on-disk SageFS format.

## Build

```bash
cd src/kernel
make CC=clang LD=ld.lld
sudo insmod sagefs.ko
```

## Test

```bash
sudo mount -t sagefs none /mnt/sagefs
echo hello > /mnt/sagefs/a.txt
cat /mnt/sagefs/a.txt
mkdir /mnt/sagefs/dir
ln -s a.txt /mnt/sagefs/link
mv /mnt/sagefs/a.txt /mnt/sagefs/b.txt
rm /mnt/sagefs/b.txt
sudo umount /mnt/sagefs
```

## Dependencies

- Linux kernel headers 7.1.x (Debian Sid)
- clang + ld.lld (or gcc)
- kernel module build system (kbuild)

## Current Status

- Nodev mount works; basic create/read/write/mmap/truncate, mkdir, symlink,
  hardlink, rename, unlink, and rmdir pass an isolated-mount smoke test.
- Module loads and unloads cleanly; `rcu_barrier()` is used before the inode
  cache is destroyed.
- Data is held in the VFS page cache. Pages are marked unevictable and there is
  no size limit or usage accounting, so this is not suitable as a production
  `/tmp` replacement.
- `statfs` reports no size (`df` shows 0), and there is no swap support.
- Block-device support (`get_tree_bdev`), on-disk superblock/inode parsing,
  xattrs/ACLs, `O_TMPFILE`, and `fallocate` are not implemented.
- The in-memory driver is useful for VFS testing only; the on-disk SageFS
  implementation remains the authoritative filesystem format.
