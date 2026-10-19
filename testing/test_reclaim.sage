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
import checksum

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

## ---- garbage collection moves live data, then frees the segment ----
##
## The collector used to refuse any segment with live blocks, because nothing
## could say which extent named a block. Relocation now walks the extent maps,
## copies each block elsewhere, rewrites the extents (splitting runs that are
## no longer physically contiguous), and keeps dedup's fingerprint and reference
## count pointing at the bytes rather than the old address.
let gc_dev: String = "/tmp/sagefs_reclaim_gc.img"
mkfs.format_device(gc_dev, {"device": gc_dev, "size_mb": 64, "label": "ReclaimGC",
                            "block_size": 4096, "segment_size": 128,
                            "force": true, "check": false})
let fgc: vfs.VFS = vfs.VFS(gc_dev)
check("gc image mounts", fgc.mount(), true)
## A freshly formatted volume has no persisted type table yet, but it also has
## no live blocks, so the default types are accurate and GC may run before the
## first unmount writes the table.
check("a fresh volume trusts its segment types", fgc.seg_meta_known, true)
let gc_last: Int = fgc.segment.get_physical_block(fgc.segment.total_segments - 1,
                                                  fgc.segment.blocks_per_segment - 1)
check("the segment map ends inside the volume", gc_last < fgc.sb.total_blocks, true)
check("and its segments use the superblock's size",
      fgc.segment.blocks_per_segment, fgc.sb.segment_size)

let a_data: Bytes = blocks_of(8192, 5)
let b_data: Bytes = blocks_of(8192, 61)
let c_data: Bytes = blocks_of(8192, 117)
let a_ino: Int = write_file(fgc, "/gc_a.bin", a_data)
let b_ino: Int = write_file(fgc, "/gc_b.bin", b_data)
let c_ino: Int = write_file(fgc, "/gc_c.bin", c_data)
let a_hash: String = checksum.sha256(a_data)
let b_hash: String = checksum.sha256(b_data)
let c_hash: String = checksum.sha256(c_data)

let a_exts: Array = fgc.extent._collect_extents(a_ino)
let victim: Int = fgc.segment.get_block_location(a_exts[0].block_addr)["segno"]
let victim_before: Int = fgc.segment.get_entry(victim).valid_blocks
check("the victim holds live blocks", victim_before > 0, true)
check("gc reclaims it", fgc.gc.do_gc(victim), true)
check("the segment is now free", fgc.segment.get_entry(victim).valid_blocks, 0)
check("and is back on the free list",
      array_contains(fgc.segment.free_segments, victim), true)
check("blocks were reported as moved", fgc.gc.blocks_moved > 0, true)
check("one segment was freed", fgc.gc.segments_freed, 1)

proc read_back(fs, path: String) -> Bytes:
    let fd: Int = fs.open(path, 0)
    let size: Int = fs.stat(path)["size"]
    let data: Bytes = fs.read(fd, size)
    fs.close(fd)
    return data

check("the first file survived relocation", checksum.sha256(read_back(fgc, "/gc_a.bin")), a_hash)
check("the second did too", checksum.sha256(read_back(fgc, "/gc_b.bin")), b_hash)
check("and the third", checksum.sha256(read_back(fgc, "/gc_c.bin")), c_hash)

## A shared block has two extent owners but only one copy. Moving it must
## repoint both, and the reference count must still say 2 or editing one file
## will write into the copy the other is reading.
write_file(fgc, "/gc_s1.bin", flat(4096, 123))
write_file(fgc, "/gc_s2.bin", flat(4096, 123))
let s1_ino: Int = fgc.resolve_path("/gc_s1.bin")
let s1_exts: Array = fgc.extent._collect_extents(s1_ino)
let shared_blk: Int = s1_exts[0].block_addr
let s_seg: Int = fgc.segment.get_block_location(shared_blk)["segno"]
let s2_exts: Array = fgc.extent._collect_extents(fgc.resolve_path("/gc_s2.bin"))
check("the pair shares a block", s2_exts[0].block_addr, shared_blk)
check("gc reclaims the shared block's segment", fgc.gc.do_gc(s_seg), true)
let new_s1: Array = fgc.extent._collect_extents(s1_ino)
let new_s2: Array = fgc.extent._collect_extents(fgc.resolve_path("/gc_s2.bin"))
check("both still name the same block", new_s2[0].block_addr, new_s1[0].block_addr)
check("which is the relocated copy, not the old address", new_s1[0].block_addr == shared_blk, false)
check("and the reference count moved with it", fgc.dedup.ref_count(new_s1[0].block_addr), 2)

let sfd: Int = fgc.open("/gc_s1.bin", vfs.O_WRONLY)
fgc.write(sfd, flat(4096, 77))
fgc.close(sfd)
let s2_now: Bytes = read_back(fgc, "/gc_s2.bin")
check("editing one holder did not corrupt the other", bytes_get(s2_now, 0), 123)
check("the edited file holds the edit", bytes_get(read_back(fgc, "/gc_s1.bin"), 0), 77)

## Segment types live only in the SSA region. SIT has no room for them, and
## defaulting every entry back to data_hot on mount made a node segment look
## like file data: GC would relocate B+-tree nodes and fsck would call them
## orphaned blocks. Find a real node segment to check across the remount.
var node_seg: Int = -1
var node_type: Int = -1
var nsi: Int = 0
while nsi < fgc.segment.total_segments:
    let ne = fgc.segment.get_entry(nsi)
    if ne.valid_blocks > 0 and ne.seg_type >= 3:
        node_seg = nsi
        node_type = ne.seg_type
        break
    nsi = nsi + 1
check("a live node segment exists", node_seg >= 0, true)

check("unmount", fgc.unmount(), true)
let fgc2: vfs.VFS = vfs.VFS(gc_dev)
check("remount", fgc2.mount(), true)
check("the segment type table was restored", fgc2.segment.seg_meta_loaded, true)
check("so the volume trusts segment types", fgc2.seg_meta_known, true)
check("and the node segment keeps its type",
      fgc2.segment.get_entry(node_seg).seg_type, node_type)
check("a node segment is refused after a remount", fgc2.gc.do_gc(node_seg), false)
var data_seg: Int = -1
var dsi: Int = 0
while dsi < fgc2.segment.total_segments:
    let de = fgc2.segment.get_entry(dsi)
    if de.valid_blocks > 0 and de.seg_type <= 2:
        data_seg = dsi
        break
    dsi = dsi + 1
check("a live data segment exists", data_seg >= 0, true)
check("a data segment still relocates after a remount", fgc2.gc.do_gc(data_seg), true)
check("relocated data survives a remount",
      checksum.sha256(read_back(fgc2, "/gc_a.bin")), a_hash)
check("as does the file whose segment was reclaimed last",
      checksum.sha256(read_back(fgc2, "/gc_b.bin")), b_hash)
check("unmount", fgc2.unmount(), true)

## ---- an allocation failure runs GC instead of failing the write ----
##
## Exhaustion on a log-structured volume is not the same as having no space:
## segments with dead blocks can be reclaimed. Fill every segment through the
## segment manager (no disk writes needed), leave one dead block behind, then ask
## the allocator for a block. It must collect that segment and retry rather than
## hand the write an error.
let ex_dev: String = "/tmp/sagefs_reclaim_exhaust.img"
mkfs.format_device(ex_dev, {"device": ex_dev, "size_mb": 64, "label": "Exhaust",
                            "block_size": 4096, "segment_size": 128,
                            "force": true, "check": false})
let fex: vfs.VFS = vfs.VFS(ex_dev)
check("exhaustion image mounts", fex.mount(), true)
let keep_data: Bytes = blocks_of(8192, 211)
let keep_ino: Int = write_file(fex, "/keep.bin", keep_data)
let keep_hash: String = checksum.sha256(keep_data)

## Fill every remaining free block, rotating through segments as they fill.
var filled: Int = 0
while fex.segment.allocate_block("data_warm") != nil:
    filled = filled + 1
check("the volume is full", len(fex.segment.free_segments), 0)

## The current segment is full and contains only fill blocks. Make a block dead
## in a *different* full segment: doing it in the current one would simply hand
## the next allocation that free block, with no reason to collect anything.
let full_seg: Int = fex.segment.current_segments["data_warm"]
let dead_seg: Int = full_seg - 1
let keep_seg: Int = fex.segment.get_block_location(
    fex.extent._collect_extents(keep_ino)[0].block_addr)["segno"]
check("the segment chosen to collect is not the file's", dead_seg == keep_seg, false)
check("the full segment has no free blocks",
      fex.segment.get_entry(dead_seg).valid_blocks,
      fex.segment.blocks_per_segment)
fex.segment.invalidate_block(dead_seg, 0)
check("and now has exactly one", fex.segment.get_entry(dead_seg).valid_blocks,
      fex.segment.blocks_per_segment - 1)

let alloc: Dict = fex._alloc_block_addr("warm")
check("the write gets a block", alloc != nil, true)
check("foreground GC ran once", fex.gc.foreground_runs, 1)
check("and freed the dead segment", fex.gc.segments_freed, 1)
check("the file that was already there is intact",
      checksum.sha256(read_back(fex, "/keep.bin")), keep_hash)
check("unmount", fex.unmount(), true)

## ---- a completed write ticks background GC once space is low ----
##
## There is no GC thread in this runtime, so the collector is driven from the
## write path after the write has completed: not in the allocation failure path,
## which is foreground relief, and only below the background free-space
## threshold.
let bg_dev: String = "/tmp/sagefs_reclaim_bg.img"
mkfs.format_device(bg_dev, {"device": bg_dev, "size_mb": 64, "label": "BackgroundGC",
                            "block_size": 4096, "segment_size": 128,
                            "force": true, "check": false})
let fbg: vfs.VFS = vfs.VFS(bg_dev)
check("background image mounts", fbg.mount(), true)
let bg_keep: Bytes = blocks_of(8192, 301)
let bg_keep_ino: Int = write_file(fbg, "/bg_keep.bin", bg_keep)
check("background GC stays quiet above its threshold",
      fbg.gc.get_stats()["background_runs"], 0)

## Fill through the segment manager until free space is below 20%. The fill
## blocks are valid in the SIT and owned by no extent, so a collection can
## reclaim those segments without touching the file.
while fbg.segment.free_segment_percent() >= 20:
    if fbg.segment.allocate_block("data_warm") == nil:
        break
check("free space is below the background threshold",
      fbg.segment.free_segment_percent() < 20, true)
## Victim selection skips current log heads, so make a reusable candidate: a
## full data segment that is not the active one, with one block released.
let bg_head: Int = fbg.segment.current_segments["data_warm"]
var bg_dirty: Int = -1
var bgi: Int = 0
while bgi < fbg.segment.total_segments:
    let bge = fbg.segment.get_entry(bgi)
    if bgi != bg_head and bge.seg_type <= 2 and bge.valid_blocks == fbg.segment.blocks_per_segment:
        bg_dirty = bgi
        break
    bgi = bgi + 1
check("a full data segment can be dirtied", bg_dirty >= 0, true)
fbg.segment.invalidate_block(bg_dirty, 0)
let bg_new: Bytes = blocks_of(8192, 302)
let bg_new_ino: Int = write_file(fbg, "/bg_new.bin", bg_new)
check("the write completed", bg_new_ino > 0, true)
check("a write below the threshold ran background GC",
      fbg.gc.get_stats()["background_runs"], 1)
check("and it reclaimed a segment", fbg.gc.get_stats()["segments_freed"] >= 1, true)
check("the chosen victim is free", fbg.segment.get_entry(bg_dirty).valid_blocks, 0)
check("and back on the free list",
      array_contains(fbg.segment.free_segments, bg_dirty), true)
check("the file that was there is intact",
      checksum.sha256(read_back(fbg, "/bg_keep.bin")), checksum.sha256(bg_keep))
check("and the new file reads back",
      checksum.sha256(read_back(fbg, "/bg_new.bin")), checksum.sha256(bg_new))
check("unmount", fbg.unmount(), true)


print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  RECLAIM TESTS FAILED")
else:
    print("  ALL RECLAIM TESTS PASSED")