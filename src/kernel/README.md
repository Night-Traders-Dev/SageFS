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

# Optional resource limits
sudo mount -t sagefs -o size=64M,nr_inodes=4096 none /mnt/sagefs
sudo umount /mnt/sagefs
```

## Dependencies

- Linux kernel headers 7.1.x (Debian Sid)
- clang + ld.lld (or gcc)
- kernel module build system (kbuild)

## Current Status

- Nodev mount works; create/read/write/mmap/truncate, mkdir, symlink, hardlink,
  rename, unlink, and rmdir pass isolated-mount smoke tests.
- Module loads and unloads cleanly; `rcu_barrier()` is used before the inode
  cache is destroyed.
- Data is held in the VFS page cache. Pages are marked unevictable and there is
  no swap or reclaim support.
- `size=` limits allocated page-cache data and `nr_inodes=` limits inode
  allocation. Defaults are half of RAM for both; `nr_inodes=0` means unlimited.
  `statfs`/`df` and `show_options` report the configured limits and usage.
- Failed page allocations at the size limit are removed from the page cache, so
  sparse reads and writes cannot bypass `size=` accounting.
- Replacing an isolated tmpfs mount with SageFS passes (`size=`/`nr_inodes=`,
  multi-file 16 MiB I/O, checksum verification, and restoration of the original
  tmpfs contents after unmount).
- This is still not suitable as a production `/tmp` replacement: there is no
  swap/reclaim, and block-device support (`get_tree_bdev`), on-disk
  superblock/inode parsing, xattrs/ACLs, `O_TMPFILE`, and `fallocate` are not
  implemented.
- The in-memory driver is useful for VFS testing and isolated tmpfs experiments;
  the on-disk SageFS implementation remains the authoritative filesystem format.
