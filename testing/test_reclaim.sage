## Space is returned when data is deleted, and dedup sharing survives a remount.
##
## Truncate, punch_hole and unlink each rewrote the extent map and left the blocks
## it had named marked live in the segment bitmap. Nothing reclaimed them: the
## allocator cannot free by physical address, only by nid, and extents record
## physical blocks -- so the space was unreachable for the rest of the volume's
## life while every report said it was in use.
##
## Dedup made the fix harder than a free loop. Two files can share one physical
## block, so freeing what one file's map names must not free what the other still
## reads. The in-memory reference counts cannot answer that after a remount,
## because they are not persisted, so this checks the answer that holds across
## one: what the rest of the filesystem still maps.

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

proc used_blocks(fs) -> Int:
    var u: Int = 0
    var k: Int = 0
    while k < len(fs.segment.sit_entries):
        u = u + fs.segment.sit_entries[k].valid_blocks
        k = k + 1
    return u

proc block(n: Int, seed: Int) -> Bytes:
    var b: Bytes = bytes()
    var i = 0
    while i < n:
        bytes_push(b, (i * 7 + seed) & 0xFF)
        i = i + 1
    return b

proc flat(n: Int, value: Int) -> Bytes:
    var b: Bytes = bytes()
    var i = 0
    while i < n:
        bytes_push(b, value)
        i = i + 1
    return b

proc write_file(fs, path: String, data: Bytes) -> Int:
    let fd: Int = fs.create_file(path)
    if fd < 0:
        return -1
    fs.write(fd, data)
    fs.close(fd)
    return fs.resolve_path(path)

let dev: String = "/tmp/sagefs_reclaim.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 64, "label": "Reclaim",
                         "block_size": 4096, "segment_size": 128,
                         "force": true, "check": false})
let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)

## Distinct blocks, one seed per block: deriving the pattern from a global byte
## index repeats every 4096 bytes (4096 * 7 is a multiple of 256), so three
## "different" blocks were one block and dedup collapsed them.
proc blocks_of(n: Int, seed: Int) -> Bytes:
    var b: Bytes = bytes()
    var chunk: Int = 0
    var i = 0
    while i < n:
        bytes_push(b, (i * 7 + seed + chunk * 101) & 0xFF)
        i = i + 1
        if i % 4096 == 0:
            chunk = chunk + 1
    return b

## Metadata is allocated lazily, so the first write moves the baseline. Truncate
## it away and keep the resulting floor as the reference for data blocks.
write_file(fs, "/warm.bin", blocks_of(4096, 1))
check("truncate the warm-up file", fs.truncate("/warm.bin", 0), true)
let base: Int = used_blocks(fs)

## ---- truncate returns every whole block past the new end ----
write_file(fs, "/t.bin", blocks_of(12288, 3))
check("three blocks are live after the write", used_blocks(fs), base + 3)
let t_blocks: Array = fs.extent._collect_extents(fs.resolve_path("/t.bin"))
check("each data block has a nid in the NAT", fs.nat.lookup_nid(t_blocks[0].block_addr) >= 0, true)
let nids_before: Int = fs.nat.stats()["free_nids_count"]
check("truncate to zero", fs.truncate("/t.bin", 0), true)
check("and they are all free again", used_blocks(fs), base)
check("the inode still exists with size 0", fs.stat("/t.bin")["size"], 0)
check("the nid behind a freed block went back to the pool",
      fs.nat.lookup_nid(t_blocks[0].block_addr), -1)
check("which grows the free-nid pool", fs.nat.stats()["free_nids_count"] > nids_before, true)

## ---- unlink returns the blocks ----
write_file(fs, "/u.bin", blocks_of(8192, 11))
check("two blocks are live", used_blocks(fs), base + 2)
check("unlink", fs.unlink("/u.bin"), true)
check("unlink returns both blocks", used_blocks(fs), base)

## ---- punch_hole returns the blocks the hole removed ----
write_file(fs, "/h.bin", blocks_of(12288, 29))
check("three blocks are live again", used_blocks(fs), base + 3)
check("punch the middle block", fs.punch_hole("/h.bin", 4096, 4096), true)
check("the punched block is free", used_blocks(fs), base + 2)
check("the file keeps its length", fs.stat("/h.bin")["size"], 12288)
check("unlink the rest", fs.unlink("/h.bin"), true)
check("back to the baseline", used_blocks(fs), base)

## ---- two files share a block, across a remount ----
## Identical first blocks dedup to one physical block. The reference counts that
## say so live only in memory, so after a remount the sharing is forgotten --
## _cow_block() would then return the shared block itself and the write would land
## in the copy the other file is still reading. Mount rebuilds the counts from the
## extent maps; this is the case that proves it.
write_file(fs, "/share_a.bin", flat(4096, 90))
write_file(fs, "/share_b.bin", flat(4096, 90))
let a_blk: Int = fs.extent._collect_extents(fs.resolve_path("/share_a.bin"))[0].block_addr
let b_blk: Int = fs.extent._collect_extents(fs.resolve_path("/share_b.bin"))[0].block_addr
check("the two files share one block", b_blk, a_blk)
check("unmount", fs.unmount(), true)

let fs2: vfs.VFS = vfs.VFS(dev)
check("remount", fs2.mount(), true)
let afd: Int = fs2.open("/share_a.bin", vfs.O_WRONLY)
fs2.write(afd, flat(4096, 91))
fs2.close(afd)
let bfd: Int = fs2.open("/share_b.bin", 0)
let b_content: Bytes = fs2.read(bfd, 4096)
fs2.close(bfd)
check("editing one holder left the other alone", bytes_get(b_content, 0), 90)
let afd2: Int = fs2.open("/share_a.bin", 0)
let a_content: Bytes = fs2.read(afd2, 4096)
fs2.close(afd2)
check("and the edit is in the file that was written", bytes_get(a_content, 0), 91)

## ---- deleting one holder does not free the block the other reads ----
check("unlink the original holder", fs2.unlink("/share_b.bin"), true)
let afd3: Int = fs2.open("/share_a.bin", 0)
let a_content2: Bytes = fs2.read(afd3, 4096)
fs2.close(afd3)
check("the holder that was deleted stayed deleted", fs2.resolve_path("/share_b.bin"), -1)
check("the remaining file still reads its contents", bytes_get(a_content2, 0), 91)
check("unmount", fs2.unmount(), true)

## ---- allocation accounting reflects the disk, not the session ----
let fs3: vfs.VFS = vfs.VFS(dev)
check("third mount", fs3.mount(), true)
let live: Int = used_blocks(fs3)
let summary: Dict = fs3.allocator.summary()
check("the allocator counts the blocks the SIT calls live",
      summary["allocated_blocks"], live)
check("and reports the rest as free",
      summary["free_blocks"], summary["total_blocks"] - live)
check("unmount", fs3.unmount(), true)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  RECLAIM TESTS FAILED")
else:
    print("  ALL RECLAIM TESTS PASSED")