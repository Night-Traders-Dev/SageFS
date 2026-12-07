# SageFS Kernel Driver (Phase 9)

`sagefs.c` is a Linux VFS kernel module that registers the `sagefs` filesystem
type. The current implementation is an in-memory nodev filesystem: VFS metadata
and directory entries are held in kernel memory, and regular-file data is
backed by a private tmpfs mount through shmem. It does not read the on-disk
SageFS format.

## Build

```bash
cd src/kernel
make CC=clang LD=ld.lld
sudo insmod sagefs.ko

# Install for modprobe/systemd use
sudo make modules_install
sudo depmod -a
```

For DKMS-managed installs, see [`contrib/dkms/`](../../contrib/dkms/README.md).

## Test

```bash
sudo mount -t sagefs none /mnt/sagefs
echo hello > /mnt/sagefs/a.txt
cat /mnt/sagefs/a.txt
mkdir /mnt/sagefs/dir
ln -s a.txt /mnt/sagefs/link
mv /mnt/sagefs/a.txt /mnt/sagefs/b.txt
rm /mnt/sagefs/b.txt

# xattrs and fallocate
echo hello > /mnt/sagefs/a.txt
setfattr -n user.test -v value /mnt/sagefs/a.txt
fallocate -l 8M /mnt/sagefs/a.txt

# POSIX ACLs
setfacl -m u:1000:r /mnt/sagefs/a.txt
getfacl /mnt/sagefs/a.txt
mkdir /mnt/sagefs/dir
setfacl -d -m u:1000:r /mnt/sagefs/dir
getfacl /mnt/sagefs/dir

# tmpfs-style /tmp mount: sticky world-writable root, size limit
sudo mount -t sagefs -o size=512M,nr_inodes=1M,mode=1777 none /mnt/sagefs
sudo umount /mnt/sagefs
```

Kernel VFS regression tests live in `tests/`; build them with
`make -C tests` and run them in the QEMU initramfs described in
`tests/README.md`.

## Dependencies

- Linux kernel headers 7.1.x (Debian Sid)
- clang + ld.lld (or gcc)
- kernel module build system (kbuild)

## Current Status

- Nodev mount works; create/read/write/mmap/truncate, mkdir, symlink, hardlink,
  rename, unlink, rmdir, and `O_TMPFILE` pass isolated-mount smoke tests.
- Module loads and unloads cleanly; `rcu_barrier()` is used before the inode
  cache is destroyed.
- Regular-file data is backed by a private tmpfs mount created with
  `vfs_kern_mount()` and `shmem_file_setup_with_mnt()`. Page cache is therefore
  reclaimable and swappable instead of being pinned unevictable memory.
- Mounting fails with `-ENODEV` if `CONFIG_SHMEM` or the private tmpfs
  backing is unavailable. There is no unevictable page-cache fallback, so a
  successful mount always has reclaimable/swappable regular-file data.
- Mount options follow tmpfs semantics: `size=` accepts bytes or `%` and `0`
  for unlimited; `nr_blocks=` is in pages; `nr_inodes=` defaults to half of
  RAM and `0` means unlimited; `mode=` defaults to `1777` (sticky), and
  `uid=`/`gid=` set the root owner. `noswap` is forwarded to the private
  tmpfs backing. `size=` and `nr_inodes=` can be changed with
  `mount -o remount`, including switching between a finite limit and `0`
  (unlimited) when current usage fits; root `mode=`/`uid=`/`gid=` cannot be
  changed on remount, and `noswap` can only be enabled at mount time.
  `statfs`/`df` and `show_options` report the configured values.
- A hidden one-page reserve file is allocated in the backing tmpfs. It is
  excluded from `statfs`/accounting but prevents the previous off-by-one when
  non-backed metadata and regular-file data both reach `size=`.
- Extended attributes support the `user.*`, `trusted.*`, and `security.*`
  namespaces. In-memory xattr storage is charged against `size=`, including
  replacement deltas and unlink/eviction cleanup. POSIX access and default
  ACLs are supported in memory, including
  permission checks, `getfacl`/`setfacl`, ACL inheritance, `listxattr`, and
  chmod mask updates. ACL storage is also charged against `size=` and freed
  when replaced or evicted.
- New inodes call `security_inode_init_security()` and persist the returned
  `security.*` xattrs for `mknod`, `symlink`, and `O_TMPFILE`. A guest booted
  with `lsm=apparmor` reported `capability,apparmor` in
  `/sys/kernel/security/lsm` and passed the ACL, VFS, and VFS2 tests; SELinux
  label initialization remains untested.
- `fallocate` supports allocation, `PUNCH_HOLE`, `ZERO_RANGE`, and
  `KEEP_SIZE`; zero-length ranges are rejected with `-EINVAL`, and
  `UNSHARE_RANGE` is a no-op. `COLLAPSE_RANGE`, `INSERT_RANGE`, and
  `WRITE_ZEROES` are unsupported.
- QEMU/KVM validation with 256 MiB and 512 MiB guests and 512 MiB swap:
  - In the 256 MiB guest, a 160 MiB file survived memory pressure while
    `Shmem` dropped from about 166 MiB to under 6 MiB; checksums were unchanged
    under pressure and after the attempted `swapoff`, but `swapoff` itself was
    OOM-killed at that memory size.
  - In the 512 MiB guest, `swapoff` completed cleanly and checksums matched;
    that less-tight run did not force `Shmem` reclaim.
  - `size=8M` stopped writes at 8 MiB, and `nr_inodes=8` stopped the eighth
    file after the root inode.
  - `test_tmpfs` passed default `1777` sticky-root permission checks as a
    non-root user, custom `mode=`/`uid=`/`gid=`, `size=`/`nr_blocks=`/
    `nr_inodes=`, `size=0` unlimited, percentage sizes, `noswap`,
    `show_options` reporting, remount size/inode updates including rejection
    below current block or inode usage, symlink page accounting against
    `size=`, combined
    symlink/data limit enforcement including 64 iterations of concurrent
    symlink/data allocation racing against the same limit, xattr
    replacement/unlink accounting, a
    maximum decimal `size=` that does not wrap to unlimited, hardened
    `nosuid,nodev,noexec` enforcement,
    and a real `/tmp` mount exercised as a non-root user with
    `mkstemp`/rename/unlink.
  - xattr, fallocate (including unaligned punch/zero ranges and extension),
    mmap, truncate, splice in both directions, sendfile,
    `copy_file_range`, `SEEK_DATA`/`SEEK_HOLE`, `O_TMPFILE` plus
    `linkat(AT_EMPTY_PATH)`, ACL set/get/list/remove, ACL permission
    enforcement and block accounting, chmod mask updates, default-ACL
    inheritance, zero-length fallocate rejection, and rejection of module
    removal while mounted passed.
  - VFS stress passed with concurrent writes, reads, truncate, fallocate,
    xattr/ACL updates, stat/lseek, link/unlink, mkdir/rmdir, file
    create/rename/unlink churn, and symlink churn, plus mmap-beyond-EOF SIGBUS
    and partial-page truncate checks.
  - A 180-second stress soak passed after explicitly initializing the per-inode
    backing pointer; an earlier 60-second run exposed a stale-pointer GPF in
    `fput()` during unlink.
  - xfstests `fsstress` ran for 180 seconds with 4 processes against a 64 MiB
    SageFS mount (filling it and forcing cleanup) and `fsx` completed 5000
    operations; both passed, including concurrent metadata/data churn.
  - A guest booted with `lsm=apparmor` reported `capability,apparmor` and
    passed the ACL, VFS, and VFS2 suites with SageFS mounted.
  - A disposable systemd VM booted with the module and unit installed and
    mounted SageFS at `/tmp`; after disabling the module and rebooting, the same
    unit fell back to tmpfs and the VM booted normally.
- An optional systemd early-boot example with a tmpfs fallback lives in
  [`contrib/systemd/`](../../contrib/systemd/README.md).
- The nodev driver now supports tmpfs-style `/tmp` mount options, sticky
  directory semantics, remount updates for finite/unlimited size and inode
  limits, combined metadata/data limit accounting, and LSM label
  initialization. It is still not a production `/tmp` replacement: ACLs and
  xattrs are in-memory only, remount cannot change root mode/ownership,
  block-device support (`get_tree_bdev`), on-disk superblock/inode parsing,
  and on-disk fsck are not implemented. Backing-tmpfs allocations,
  non-backed metadata charges, and inode charges are serialized by a
  per-superblock rw semaphore, and a concurrent symlink/data limit regression
  test covers the combined `size=` path. The in-memory driver is useful for
  VFS testing and isolated tmpfs experiments; the on-disk SageFS implementation
  remains the authoritative filesystem format.

## Production Readiness

SageFS is not yet a drop-in production `/tmp` replacement. The nodev driver
has passed the standalone VFS suite, a 180-second stress soak, 180 seconds of
`fsstress`, 5000 `fsx` operations, memory-pressure/swap checks, and an active
AppArmor boot, but it has not had a full `xfstests` qualification or SELinux
policy testing. Before using it on a host:

- Set explicit `size=` and `nr_inodes=` limits; never use `size=0`.
- Mount with `nosuid,nodev,noexec` and keep the default `mode=1777`.
- Test the systemd fallback in a disposable VM and confirm the host still
  boots if `sagefs.ko` is missing or the mount fails.
- Run the long soak with memory pressure and swap again on the target kernel.
  The current suite includes a 180-second `test_stress` run, a 180-second
  `fsstress` run, and 5000 `fsx` operations, but not a full `xfstests`
  qualification.
- Treat all contents as volatile: this driver has no on-disk format, fsck, or
  crash recovery. Reboots and module unloads lose data.
- Pin the module to the exact kernel build and monitor `dmesg` for `ENOSPC`,
  allocation failures, or warnings.
- The combined `size=` path serializes backing-tmpfs allocations against
  non-backed metadata charges, inode-limit changes serialize with inode
  allocation, and a concurrent limit regression test covers the combined
  `size=` path, but still validate the exact behavior on the target kernel.
  `ENOSPC` and `SIGBUS`-style failures near the limit remain expected.
