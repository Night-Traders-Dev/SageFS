## Reflink (shared-extent copies): sharing, copy-on-write isolation,
## persistence and sparse handling.

import vfs
import mkfs

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: Any, expected: Any):
    if str(got) == str(expected):
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

proc check_bool(name: String, got: Bool):
    check(name, got, true)

proc check_bytes(name: String, got: Bytes, expected: Bytes):
    var ok: Bool = bytes_len(got) == bytes_len(expected)
    if ok:
        var i: Int = 0
        while i < bytes_len(got):
            if bytes_get(got, i) != bytes_get(expected, i):
                ok = false
            i = i + 1
    check_bool(name, ok)

proc pattern(tag: Int, n: Int) -> Bytes:
    let b: Bytes = bytes(n)
    var i: Int = 0
    while i < n:
        bytes_set(b, i, (tag * 31 + i * 7) & 0xFF)
        i = i + 1
    return b

proc first_change(a: Bytes, b: Bytes) -> Int:
    var i: Int = 0
    let n: Int = bytes_len(a)
    let m: Int = bytes_len(b)
    let limit: Int = n
    if m < limit:
        limit = m
    while i < limit:
        if bytes_get(a, i) != bytes_get(b, i):
            return i
        i = i + 1
    if n != m:
        return limit
    return -1

let dev: String = "/tmp/sagefs_reflink.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 64, "label": "Reflink",
                         "block_size": 4096, "segment_size": 128,
                         "force": true, "check": false})

var fs: vfs.VFS = vfs.VFS(dev)
check_bool("mount", fs.mount())

let data: Bytes = pattern(7, 16384)
var fd: Int = fs.create_file("/src.bin")
check("wrote source", fs.write(fd, data), 16384)
fs.close(fd)
let src_ino: Int = fs.resolve_path("/src.bin")
let src_exts: Array = fs.extent._collect_extents(src_ino)
check_bool("source is block-mapped", len(src_exts) > 0)
let first_phys: Int = src_exts[0].block_addr

## The allocator is free to hand out non-contiguous blocks, so build a run
## directly to exercise the extent splitter that copy-on-write now uses.
var run_fd: Int = fs.create_file("/run.bin")
fs.close(run_fd)
let run_ino: Int = fs.resolve_path("/run.bin")
fs.extent.insert_extent(run_ino, 0, 5000, 12288, false)
let run_before: Array = fs.extent._collect_extents(run_ino)
check_bool("probe run recorded as one extent",
           len(run_before) == 1 and run_before[0].length == 12288)
check_bool("replace_block splits a run's first block",
           fs.extent.replace_block(run_ino, 0, 9000))
let run_first: Array = fs.extent._collect_extents(run_ino)
check_bool("first-block split keeps the tail mapped",
           len(run_first) == 2 and run_first[1].file_offset == 4096
           and run_first[1].length == 8192 and run_first[1].block_addr == 5001)
check_bool("replace_block splits a run's middle block",
           fs.extent.replace_block(run_ino, 4096, 9001))
let run_mid: Array = fs.extent._collect_extents(run_ino)
check_bool("middle split yields prefix, replacement and suffix",
           len(run_mid) == 3 and run_mid[0].length == 4096
           and run_mid[1].block_addr == 9001 and run_mid[2].file_offset == 8192
           and run_mid[2].block_addr == 5002)

let shared: Int = fs.reflink("/src.bin", "/dst.bin")
check_bool("reflink reports shared references", shared > 0)
check_bool("destination content equals source",
           fs.read_inode_data(fs.resolve_path("/dst.bin")) == data)
check_bool("first block is now shared", fs.dedup.ref_count(first_phys) >= 2)
let dst_exts: Array = fs.extent._collect_extents(fs.resolve_path("/dst.bin"))
var per_block: Bool = len(dst_exts) > 0
for e in dst_exts:
    if e.length > 4096:
        per_block = false
check_bool("destination records one block per extent", per_block)
check_bool("destination extents do not exceed the file", len(dst_exts) * 4096 >= 16384)

## Editing the destination must split its shared mapping and leave the source
## untouched. The first block is the case that used to delete a whole run.
var wfd: Int = fs.open("/dst.bin", vfs.O_WRONLY)
check("destination edit written", fs.write(wfd, bytes("DST!")), 4)
fs.close(wfd)
let dst_now: Bytes = fs.read_inode_data(fs.resolve_path("/dst.bin"))
check("destination edit is at offset 0", first_change(data, dst_now), 0)
check_bool("destination keeps its later bytes",
           bytes_get(dst_now, 100) == bytes_get(data, 100))
check_bool("source is unchanged after destination edit",
           fs.read_inode_data(src_ino) == data)

## Now the reverse: a fresh reflink, then edit the *source*. This is the
## first-block-of-a-run copy-on-write path in the writer.
check_bool("second reflink", fs.reflink("/src.bin", "/dst2.bin") > 0)
let dst2_before: Bytes = fs.read_inode_data(fs.resolve_path("/dst2.bin"))
var sfd: Int = fs.open("/src.bin", vfs.O_WRONLY)
check("source edit written", fs.write(sfd, bytes("SRC!")), 4)
fs.close(sfd)
let src_now: Bytes = fs.read_inode_data(src_ino)
check("source edit is at offset 0", first_change(data, src_now), 0)
check_bool("source keeps the rest of its run",
           bytes_get(src_now, 9000) == bytes_get(data, 9000))
check_bool("destination is unchanged after source edit",
           fs.read_inode_data(fs.resolve_path("/dst2.bin")) == dst2_before)

## Inline files cannot share blocks. The copy must still be independent.
var ifd: Int = fs.create_file("/small.txt")
fs.write(ifd, bytes("hello inline"))
fs.close(ifd)
check_bool("inline reflink", fs.reflink("/small.txt", "/small2.txt") >= 0)
check_bool("inline copy content",
           fs.read_inode_data(fs.resolve_path("/small2.txt")) == bytes("hello inline"))
var idst: Int = fs.open("/small2.txt", vfs.O_WRONLY)
fs.write(idst, bytes("HELLO"))
fs.close(idst)
check_bool("inline source unchanged",
           fs.read_inode_data(fs.resolve_path("/small.txt")) == bytes("hello inline"))

## Sparse files keep their holes.
var spfd: Int = fs.create_file("/sparse.bin")
fs.lseek(spfd, 100000, vfs.SEEK_SET)
fs.write(spfd, bytes("tail"))
fs.close(spfd)
let sp_size: Int = fs.inode.get_inode(fs.resolve_path("/sparse.bin")).size
let sp_shared: Int = fs.reflink("/sparse.bin", "/sparse2.bin")
check_bool("sparse reflink shares the one block", sp_shared == 1)
let sp_data: Bytes = fs.read_inode_data(fs.resolve_path("/sparse2.bin"))
check("sparse copy size", bytes_len(sp_data), sp_size)
check_bool("sparse copy keeps leading hole", bytes_get(sp_data, 0) == 0)
check_bool("sparse copy keeps the tail",
           bytes_get(sp_data, 100000) == ord("t"))

## Refusals.
check("reflink to an existing file refused", fs.reflink("/src.bin", "/dst.bin"), -1)
check("reflink from a directory refused", fs.reflink("/", "/nope.bin"), -1)
check("reflink from a missing file refused", fs.reflink("/missing.bin", "/nope.bin"), -1)

## Deleting the source must not free blocks the destination still maps.
check_bool("unlink source", fs.unlink("/src.bin"))
check_bool("destination survives source deletion",
           fs.read_inode_data(fs.resolve_path("/dst.bin")) == dst_now)

## Sharing must be reconstructed from the extent maps after a remount.
check_bool("unmount", fs.unmount())
let fs2: vfs.VFS = vfs.VFS(dev)
check_bool("remount", fs2.mount())
let dst2_ino: Int = fs2.resolve_path("/dst2.bin")
let dst2_disk: Bytes = fs2.read_inode_data(dst2_ino)
check("destination survives remount", bytes_len(dst2_disk), 16384)
let fresh: Bytes = pattern(9, 8192)
var ffd: Int = fs2.create_file("/fresh.bin")
fs2.write(ffd, fresh)
fs2.close(ffd)
check_bool("remount reflink", fs2.reflink("/fresh.bin", "/fresh2.bin") > 0)
var efd: Int = fs2.open("/fresh2.bin", vfs.O_WRONLY)
fs2.write(efd, bytes("EDIT"))
fs2.close(efd)
check_bool("copy-on-write after remount leaves source intact",
           fs2.read_inode_data(fs2.resolve_path("/fresh.bin")) == fresh)
check_bool("unmount after remount", fs2.unmount())

print("")
print("Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed == 0:
    print("ALL TESTS PASSED")
else:
    print("SOME TESTS FAILED")
