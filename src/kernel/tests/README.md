# SageFS Kernel VFS Tests

These static userspace tests exercise the mounted `sagefs` filesystem under
`/mnt`. They are intended to run inside a minimal QEMU guest with the freshly
built `sagefs.ko`.

## Build

```bash
cd src/kernel/tests
make
```

The resulting binaries are statically linked. `test_stress` uses pthreads and
accepts an optional duration in seconds (default 8; the QEMU init uses 20).
Run at least one 180-second soak, plus the 180-second `fsstress` and 5000
operation `fsx` runs, before release.

## Coverage

- `test_acl`: access/default ACL set/get/list/remove, mode updates, permission
  enforcement, chmod mask updates, default-ACL inheritance, and ACL block
  accounting against `size=`.
- `test_tmpfs`: default 1777 sticky root, sticky-bit deletion rules,
  `mode=`/`uid=`/`gid=`, `size=` (including percentages and `0`),
  `nr_blocks=`/`nr_inodes=`, `noswap`, `show_options` reporting, remount
  size/inode updates with block/inode usage checks, finite/unlimited remount
  transitions,
  rejected root mode/ownership remounts, symlink page accounting against the
  size limit, combined symlink/data limit enforcement including 64 iterations
  of concurrent symlink/data allocation against the same limit, xattr block
  accounting including replacement and unlink, rejected overflow in
  percentage sizes, a maximum decimal size that does not wrap to unlimited,
  hardened `nosuid,nodev,noexec` mount flags, module removal rejection while
  mounted, and a non-root `/tmp` workload.
- `test_vfs`: splice in both directions, sendfile, `copy_file_range`,
  `SEEK_DATA`/`SEEK_HOLE`, mmap beyond EOF, partial-page truncate, file and
  directory rename, hardlinks, symlinks, and `rmdir` behavior.
- `test_vfs2`: offset copies/splice/sendfile, open-unlink, rename-while-open,
  `MAP_PRIVATE`, sync/fadvise, `RENAME_EXCHANGE`, zero-length fallocate
  rejection, unaligned punch-hole/zero-range operations, `O_TMPFILE` plus
  `linkat(AT_EMPTY_PATH)`, and xattr/ACL preservation across rename.
- `test_stress`: concurrent writes, reads, truncate, fallocate, xattr/ACL
  updates, stat/lseek, link/unlink, mkdir/rmdir, file create/rename/unlink
  churn, and symlink churn.

## QEMU Initramfs

The `init` script expects `sagefs.ko`, the test binaries, and a static busybox
at `/bin/busybox` in the initramfs. Create it with:

```bash
cd src/kernel
make CC=clang LD=ld.lld

rm -rf /tmp/sagefs-tests
mkdir -p /tmp/sagefs-tests/{bin,dev,proc,sys,mnt}
cp sagefs.ko /tmp/sagefs-tests/
cp tests/test_acl tests/test_tmpfs tests/test_vfs tests/test_vfs2 tests/test_stress /tmp/sagefs-tests/
cp tests/init /tmp/sagefs-tests/init
cp /path/to/static/busybox /tmp/sagefs-tests/bin/busybox
for app in sh mount umount insmod rmmod poweroff; do
	ln -sf busybox /tmp/sagefs-tests/bin/$app
done
chmod +x /tmp/sagefs-tests/init

cd /tmp/sagefs-tests
find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -9 \
	> /tmp/sagefs-tests.cpio.gz

qemu-system-x86_64 -enable-kvm -cpu host -m 512M \
	-kernel /boot/vmlinuz-7.1.5-x64v2-xanmod1 \
	-initrd /tmp/sagefs-tests.cpio.gz \
	-append 'console=ttyS0 rdinit=/init panic=-1 loglevel=4' \
	-nographic -no-reboot
```

A successful run ends with `=== all tests done ===`, `=== unmounted ===`,
`=== rmmod ok ===`, and `reboot: Power down`. The init mounts securityfs and
prints the active LSM list when available; add `lsm=apparmor` to the kernel
command line to exercise the active-LSM path.

## fsstress and fsx

The driver has also been exercised with `fsstress` and `fsx` from xfstests in
the same QEMU initramfs. Build static copies, add them to the initramfs, mount
SageFS, and run for example:

```bash
fsstress -d /mnt/fsstress --duration=180 -p 4 -s 7 \
	-f bulkstat=0 -f bulkstat1=0 -f resvsp=0 -f unresvsp=0 \
	-f exchangerange=0 -f snapshot=0 -f subvol_create=0 -f subvol_delete=0
rm -rf /mnt/fsstress
fsx -N 5000 -l 1048576 -F -H -z -Y -C -I -J -B /mnt/fsxfile
```

Disable XFS-only and unsupported range operations in the harness. The 180-second
`fsstress` run filled the 64 MiB test mount, so clean the filesystem between
runs. `fsx` completed 5000 operations successfully after cleanup. A 180-second
`test_stress` run is the release soak.
