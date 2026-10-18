## A torn inode-tree write must be recoverable, and recovering must not be the
## only thing that matters.
##
## The journal was structurally present and semantically empty: `stage_update`
## was called from nowhere, so every transaction committed zero updates and the
## log held nothing but a COMMIT marker. `TransactionManager` was complete --
## stage, log redo, COMMIT + sync, apply in place -- with no path reaching it.
##
## Wiring it found three defects, each of which alone would have made the
## journal worse than not having one:
##
## 1. `commit()` applied the updates with the transaction still current, so each
##    applied write looked like a new staged update to the transaction being
##    iterated.
##
## 2. An empty transaction still committed, and `sync()` rewrites the region from
##    its start with whatever this mount staged. So a mount that changed nothing
##    replaced the previous commit's redo images with a bare COMMIT. The mount
##    between a crash and the repair is exactly such a mount, and it threw away
##    the redo set that could have done the repairing.
##
## 3. Recovery has to run before the tree is read. Replayed afterwards, the
##    blocks were restored while the in-memory table still described the damage,
##    and the unmount at the end of that mount wrote the stale table back over
##    the recovery.
##
## The tests below drive a real volume, tear a real block, and check the file
## comes back -- plus the case where there is nothing to recover from, which is
## the behaviour the pre-journal suite asserted and which is still correct for a
## volume written before the region existed.

import vfs
import mkfs
import imgio
import superblock
import fileio

let BS: Int = 4096

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: Bool, expected: Bool):
    if got == expected:
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

proc fill(fs, path: String, ch: String, n: Int):
    let fd: Int = fs.create_file(path)
    if fd < 0:
        return
    var payload: Bytes = bytes()
    var i: Int = 0
    while i < n:
        bytes_push(payload, ord(ch))
        i = i + 1
    fs.write(fd, payload)
    fs.close(fd)

proc read_all(fs, path: String) -> Bytes:
    let fd: Int = fs.open(path, 0)
    if fd < 0:
        return bytes()
    let data: Bytes = fs.read(fd, 262144)
    fs.close(fd)
    return data

proc all_same(data: Bytes, ch: String) -> Bool:
    var i: Int = 0
    while i < bytes_len(data):
        if bytes_get(data, i) != ord(ch):
            return false
        i = i + 1
    return bytes_len(data) > 0

## ---- the journal actually holds redo images ----
let dev: String = "/tmp/sagefs_journal_crash.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 256, "label": "JournalCrash",
                         "block_size": BS, "segment_size": 512,
                         "force": true, "check": false})

let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)
check("the journal is enabled", fs.journal.enabled(), true)
## A freshly formatted volume has nothing committed yet, so there is nothing to
## replay. Recovery that finds records here is recovering something else.
check("a fresh volume has no redo set", len(fs.journal.recover()) == 0, true)

fs.mkdir("/d")
fill(fs, "/d/a.bin", "A", 8192)
fill(fs, "/d/b.bin", "B", 8192)
check("unmount", fs.unmount(), true)

## ---- the commit reached the journal ----
## Read the committed set in the mount that saw it. An unmount with nothing dirty
## commits a bare COMMIT with no updates, and recover() returns only UPDATE
## records, so an extra unmount here would legitimately empty the redo set.
let probe: vfs.VFS = vfs.VFS(dev)
check("remount", probe.mount(), true)
let redo: Array = probe.journal.recover()
check("the unmount left redo images in the journal", len(redo) > 0, true)
check("a redo image carries a whole block", bytes_len(redo[0].payload) == BS, true)
let torn_blk: Int = redo[0].target_blk
check("a root block was journalled", torn_blk > 0, true)

## ---- tear that block, then let the next mount recover it ----
var zeros: Bytes = bytes()
var i: Int = 0
while i < BS:
    bytes_push(zeros, 0)
    i = i + 1
fileio.write_at(dev, torn_blk * BS, zeros)
probe.unmount()

let healed: vfs.VFS = vfs.VFS(dev)
check("mount over the torn block", healed.mount(), true)
check("the tree is readable after recovery", healed.itable.is_readable(), true)
check("the tree has entries again", healed.itable.count() > 0, true)
check("a nested file survived the torn write", all_same(read_all(healed, "/d/a.bin"), "A"), true)
check("the other file survived too", all_same(read_all(healed, "/d/b.bin"), "B"), true)
check("the directory still lists its entries", len(healed.readdir("/d")) > 0, true)
check("unmount", healed.unmount(), true)

## ---- and with nothing to recover from, the damage is still reported ----
## A volume written before the journal region existed has no redo set. That is
## the case the old suite asserted, and it is still the right answer: mount must
## not come up empty over a populated filesystem and call it a day.
let bare: String = "/tmp/sagefs_journal_bare.img"
mkfs.format_device(bare, {"device": bare, "size_mb": 256, "label": "Bare",
                          "block_size": BS, "segment_size": 512,
                          "force": true, "check": false})
let fsb: vfs.VFS = vfs.VFS(bare)
fsb.mount()
fsb.mkdir("/d")
fill(fsb, "/d/a.bin", "A", 8192)
fsb.unmount()

let buf: Bytes = imgio.read_image(bare)
let sb = superblock.deserialize_superblock(buf)
let root: Int = sb.inode_root_blk
## Remove both the tree root and the journal region that could repair it.
## Zero the journal region one block-sized slice at a time.
##
## This used to be a byte-at-a-time `while z < BS` inner loop, which cost
## journal_block_count * block_size iterations -- a quarter of a million for a
## 512-block region once the region scaled with the volume, and enough to run the
## whole test over the VM's loop iteration limit. Zeroing a whole block in one
## step makes the cost proportional to the block count rather than to the bytes.
var k: Int = 0
while k < 128:
    bytes_set(buf, root * BS + k, 0)
    k = k + 1
check("write the image with nothing to recover from", imgio.write_image(bare, buf), true)

## Zero the journal region on disk, one block at a time.
##
## This was a byte-at-a-time loop over an in-memory copy: journal_block_count *
## block_size iterations, which was 128 KiB of zeroes when the region was a flat
## 32 blocks and is megabytes once it scales with the volume -- enough to run the
## test over the VM's loop iteration limit. write_at() costs one call per block
## instead of one per byte. The test is about recovering from a torn write, not
## about how big the region is, so it should not care which.
var zero_blk: Bytes = bytes()
var zb: Int = 0
while zb < BS:
    bytes_push(zero_blk, 0)
    zb = zb + 1
var jb: Int = sb.journal_start_blk
while jb < sb.journal_start_blk + sb.journal_block_count:
    fileio.write_at(bare, jb * BS, zero_blk)
    jb = jb + 1

let fsb2: vfs.VFS = vfs.VFS(bare)
check("a volume with no journal still mounts", fsb2.mount(), true)
check("an unrepairable root is reported as unreadable", fsb2.itable.is_readable(), false)
check("a lookup against an unrepairable root returns nothing", fsb2.itable.count() == 0, true)
check("readdir on an unrepairable volume does not crash", len(fsb2.readdir("/")) >= 0, true)
check("unmount", fsb2.unmount(), true)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  JOURNAL CRASH RECOVERY TESTS FAILED")
else:
    print("  ALL JOURNAL CRASH RECOVERY TESTS PASSED")
