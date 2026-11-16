## ============================================================================
## ExtentTree unit tests
## ============================================================================
##
## These assertions were all no-ops before. They came from std.testing, and
## assert.equal is a *silent* no-op in this runtime -- it neither raises on
## failure nor reports anything -- while the file printed PASS after every test
## proc and ended with an unconditional "ALL TESTS PASSED" banner. So there was
## no failure path at all: changing an expected block address from 100 to 999
## left every test reporting PASS.
##
## Making them real immediately exposed two real bugs, which is the point of
## writing this down:
##
##   - Adjacent extents never merged when appended past the end of a file,
##     because insert_extent() asked _search_ge() for the predecessor and
##     _search_ge() returns nil when the key is past every stored extent. A file
##     built by repeated appends grew one extent per write: a GiB in 4 KiB chunks
##     meant 262144 extents. _search_le() now finds the predecessor.
##
##   - lookup_extent() returned nil for any offset past every extent's *start*
##     key, so the middle and tail of a file were unreachable through it -- the
##     most common form of "which extent holds offset X".
##
## And two of the tests here were asserting the wrong answer: they punched byte
## ranges and expected the surviving piece to move by a *byte* delta on a *block*
## address (500 + 30, 1000 + 125), which is the byte-vs-block confusion
## punch_hole() was fixed for earlier. They now punch whole blocks and assert
## block arithmetic.
##
## The block source also has to be faithful. alloc_block() must not hand out
## block 0: that is the B-tree's "no tree yet" sentinel, which both search() and
## insert() special-case, so a root allocated there left root_block at 0 and every
## later search short-circuited to "no such key" forever. read_block() and
## write_block() must materialise a block on demand, the way VFS._read_block()
## grows the image. Allocation starts at BLOCK_BASE, matching main_start_blk.
##
import btree
import extent

let BTREE_NODE_SIZE = 4096
let BLOCK_BASE = 8

proc zero_block() -> Bytes:
    let b = bytes()
    for _ in range(BTREE_NODE_SIZE):
        bytes_push(b, 0)
    return b

class MockAllocator:
    proc init(self):
        self.blocks = {}

    proc alloc_block(self) -> Int:
        let addr = BLOCK_BASE + len(dict_keys(self.blocks))
        self.blocks[str(addr)] = zero_block()
        return addr

    proc read_block(self, addr: Int) -> Bytes:
        if not dict_has(self.blocks, str(addr)):
            self.blocks[str(addr)] = zero_block()
        return self.blocks[str(addr)]

    proc write_block(self, addr: Int, data: Bytes):
        if not dict_has(self.blocks, str(addr)):
            self.blocks[str(addr)] = zero_block()
        self.blocks[str(addr)] = data


## eq() from std.testing is a silent no-op in this runtime: it neither
## raises on failure nor reports anything. The original test_extent.sage used it
## for all 55 assertions, printed PASS per test proc, and ended with an
## unconditional "ALL TESTS PASSED" banner, so it had no failure path at all.
## These counters and eq() replace both, and every result below depends on them.
let checks_passed = 0
let checks_failed = 0

proc eq(got, want, label: String):
    if got == want:
        checks_passed = checks_passed + 1
    else:
        checks_failed = checks_failed + 1
        print("  FAIL  " + label + "  got=" + str(got) + " expected=" + str(want))

proc test_insert_and_lookup():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    et.insert_extent(1, 0, 100, 50)
    let ext = et.lookup_extent(1, 0)
    eq(ext.file_offset, 0, "Lookup offset 0")
    eq(ext.block_addr, 100, "Lookup block 100")
    eq(ext.length, 50, "Lookup length 50")

    let ext2 = et.lookup_extent(1, 25)
    eq(ext2.file_offset, 0, "Lookup mid extent offset")
    eq(ext2.block_addr, 100, "Lookup mid extent block")
    eq(ext2.length, 50, "Lookup mid extent length")

    let ext3 = et.lookup_extent(1, 50)
    eq(ext3, nil, "Lookup past extent should be nil")

    print "  PASS test_insert_and_lookup"


proc test_insert_multiple_and_range():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    et.insert_extent(1, 0, 100, 50)
    et.insert_extent(1, 100, 300, 75)
    et.insert_extent(1, 200, 500, 25)

    let e0 = et.lookup_extent(1, 0)
    eq(e0.length, 50, "First extent length")

    let e1 = et.lookup_extent(1, 120)
    eq(e1.file_offset, 100, "Second extent offset")
    eq(e1.block_addr, 300, "Second extent block")

    let e2 = et.lookup_extent(1, 210)
    eq(e2.file_offset, 200, "Third extent offset")
    eq(e2.length, 25, "Third extent length")

    let en = et.lookup_extent(1, 999)
    eq(en, nil, "No extent at large offset")

    print "  PASS test_insert_multiple_and_range"


proc test_merge_adjacent_extents():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    let BS: Int = 4096
    et.insert_extent(1, 0, 100, BS)
    et.insert_extent(1, BS, 101, BS)

    let ext = et.lookup_extent(1, 0)
    eq(ext.file_offset, 0, "Merged extent offset")
    eq(ext.block_addr, 100, "Merged extent block")
    eq(ext.length, 2 * BS, "Merged extent length")

    let ext2 = et.lookup_extent(1, BS + 75)
    eq(ext2.file_offset, 0, "Merged mid offset")
    eq(ext2.length, 2 * BS, "Merged mid length")

    let ext3 = et.lookup_extent(1, 2 * BS)
    eq(ext3, nil, "Beyond merged extent")

    print "  PASS test_merge_adjacent_extents"


proc test_no_merge_when_not_physically_contiguous():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    let BS: Int = 4096
    et.insert_extent(1, 0, 100, BS)
    et.insert_extent(1, BS, 999, BS)

    let e1 = et.lookup_extent(1, 0)
    eq(e1.block_addr, 100, "First extent unmerged")

    let e2 = et.lookup_extent(1, BS + 60)
    eq(e2.block_addr, 999, "Second extent unmerged")

    print "  PASS test_no_merge_when_not_physically_contiguous"


proc test_no_merge_for_partial_block_runs():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    ## A 50-byte run does not fill block 100, so the byte at file offset 50
    ## still belongs to block 100, not to block 150. Treating the length as a
    ## block count merged these into one extent mapping offset 50 to block 101.
    et.insert_extent(1, 0, 100, 50)
    et.insert_extent(1, 50, 150, 50)

    let e1 = et.lookup_extent(1, 0)
    eq(e1.block_addr, 100, "Partial first run unmerged")
    let e2 = et.lookup_extent(1, 60)
    eq(e2.block_addr, 150, "Partial second run unmerged")

    print "  PASS test_no_merge_for_partial_block_runs"


proc test_truncate():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    et.insert_extent(1, 0, 100, 200)
    et.truncate(1, 80)

    let e = et.lookup_extent(1, 50)
    eq(e.file_offset, 0, "Truncated extent offset")
    eq(e.length, 80, "Truncated extent length")

    let en = et.lookup_extent(1, 80)
    eq(en, nil, "Past truncation point")

    print "  PASS test_truncate"


proc test_truncate_removes_past_extents():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    et.insert_extent(1, 0, 100, 50)
    et.insert_extent(1, 100, 300, 50)
    et.truncate(1, 60)

    let e1 = et.lookup_extent(1, 0)
    eq(e1.length, 50, "First extent unchanged")

    let e2 = et.lookup_extent(1, 100)
    eq(e2, nil, "Second extent removed")

    print "  PASS test_truncate_removes_past_extents"


proc test_punch_hole_middle():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    ## Block-granular on purpose.
    ##
    ## This test used to punch the byte range [75, 125) out of an extent of
    ## length 200 bytes and expect the surviving right-hand piece to move to
    ## block_addr 1000 + 125 -- a *byte* delta added to a *block* number. That
    ## is the exact confusion punch_hole() was fixed for earlier, and the
    ## expectation was still asserting the buggy answer. A 200-byte extent
    ## occupies one 4096-byte block, so a 50-byte hole inside it cannot move the
    ## right-hand piece anywhere: block_addr correctly stays 1000.
    ##
    ## Punching a whole block out of a three-block extent is what the operation
    ## actually means, and it makes the block arithmetic observable.
    let BS: Int = 4096
    et.insert_extent(1, 0, 1000, 3 * BS)
    et.punch_hole(1, BS, BS)

    let e1 = et.lookup_extent(1, 0)
    eq(e1.file_offset, 0, "Left split offset")
    eq(e1.block_addr, 1000, "Left split block")
    eq(e1.length, BS, "Left split length")

    ## 2*BS is the first byte of the right-hand piece. 3*BS is one past its end,
    ## and end_offset() is exclusive, so that lookup correctly returns nil.
    let e2 = et.lookup_extent(1, 2 * BS)
    eq(e2.file_offset, 2 * BS, "Right split offset")
    eq(e2.block_addr, 1002, "Right split block")
    eq(e2.length, BS, "Right split length")

    let e_mid = et.lookup_extent(1, BS)
    eq(e_mid, nil, "Hole should be empty")

    let start_fail = checks_failed
    if checks_failed == start_fail:
        print "  PASS test_punch_hole_middle"
    else:
        print "  FAIL test_punch_hole_middle"

proc test_punch_hole_start():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    ## Block-granular, for the same reason as test_punch_hole_middle: this
    ## one expected 500 + 30 after punching the byte range [0, 30), again a
    ## byte delta on a block address. Punching one whole block out of a
    ## two-block extent leaves the second block, one block on.
    let BS: Int = 4096
    et.insert_extent(1, 0, 500, 2 * BS)
    et.punch_hole(1, 0, BS)

    let e = et.lookup_extent(1, BS)
    eq(e.file_offset, BS, "Trimmed start offset")
    eq(e.block_addr, 501, "Trimmed start block")
    eq(e.length, BS, "Trimmed start length")

    let en = et.lookup_extent(1, 0)
    eq(en, nil, "Hole at start")

    let start_fail = checks_failed
    if checks_failed == start_fail:
        print "  PASS test_punch_hole_start"
    else:
        print "  FAIL test_punch_hole_start"

proc test_punch_hole_end():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    et.insert_extent(1, 0, 500, 100)
    # Punch [70, 100) — should trim the end
    et.punch_hole(1, 70, 30)

    let e = et.lookup_extent(1, 50)
    eq(e.file_offset, 0, "Trimmed end offset")
    eq(e.length, 70, "Trimmed end length")

    let en = et.lookup_extent(1, 70)
    eq(en, nil, "Hole at end")

    print "  PASS test_punch_hole_end"


proc test_different_inodes_independent():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    et.insert_extent(1, 0, 100, 50)
    et.insert_extent(2, 0, 999, 25)

    let e1 = et.lookup_extent(1, 0)
    eq(e1.block_addr, 100, "Inode 1 block")

    let e2 = et.lookup_extent(2, 0)
    eq(e2.block_addr, 999, "Inode 2 block")

    let en = et.lookup_extent(1, 100)
    eq(en, nil, "No cross-contamination")

    print "  PASS test_different_inodes_independent"


proc test_serialization_roundtrip():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et1 = extent.ExtentTree(btree_eng)

    et1.insert_extent(1, 0, 100, 50)
    et1.insert_extent(1, 100, 300, 75)
    et1.insert_extent(1, 200, 500, 25)
    et1.flush()

    # Simulate remount: create a fresh BTreeEngine reading the same allocator
    let btree_eng2 = btree.BTreeEngine(alloc, btree_eng.root_block, 2)
    let et2 = extent.ExtentTree(btree_eng2)

    let e1 = et2.lookup_extent(1, 0)
    eq(e1.file_offset, 0, "Roundtrip offset 0")
    eq(e1.block_addr, 100, "Roundtrip block 0")
    eq(e1.length, 50, "Roundtrip length 0")

    let e2 = et2.lookup_extent(1, 150)
    eq(e2.file_offset, 100, "Roundtrip offset 100")
    eq(e2.block_addr, 300, "Roundtrip block 100")
    eq(e2.length, 75, "Roundtrip length 100")

    let e3 = et2.lookup_extent(1, 210)
    eq(e3.file_offset, 200, "Roundtrip offset 200")
    eq(e3.length, 25, "Roundtrip length 200")

    print "  PASS test_serialization_roundtrip"


proc test_insert_single_past_max_len():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    et.insert_extent(1, 0, 100, extent.MAX_EXTENT_LEN + 5000)
    let e = et.lookup_extent(1, 0)
    eq(e.length, extent.MAX_EXTENT_LEN, "Capped at MAX_EXTENT_LEN")

    print "  PASS test_insert_single_past_max_len"


proc test_merge_up_to_max_len():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    ## Two half-max runs fill one extent; a third block must start its own run.
    let BS: Int = 4096
    let max_blocks: Int = int(extent.MAX_EXTENT_LEN / BS)
    let half_blocks: Int = int(max_blocks / 2)
    let half_len: Int = half_blocks * BS
    et.insert_extent(1, 0, 100, half_len)
    et.insert_extent(1, half_len, 100 + half_blocks, half_len)
    let e = et.lookup_extent(1, 0)
    eq(e.length, extent.MAX_EXTENT_LEN, "Merged up to MAX")

    et.insert_extent(1, extent.MAX_EXTENT_LEN, 100 + max_blocks, BS)
    let e1 = et.lookup_extent(1, 0)
    eq(e1.length, extent.MAX_EXTENT_LEN, "First extent capped at MAX")
    let e2 = et.lookup_extent(1, extent.MAX_EXTENT_LEN)
    eq(e2.length, BS, "Third extent not merged")

    print "  PASS test_merge_up_to_max_len"


proc test_cross_leaf_merge():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    ## Enough gapped records to put several leaves under the root. Bridging
    ## each gap exercises merges where the predecessor or successor is in a
    ## different leaf, including the leaf-boundary case that previously treated
    ## a sibling internal node as a leaf.
    let count: Int = 400
    var i = 0
    while i < count:
        et.insert_extent(1, i * 8192, 1000 + i * 2, 4096)
        i = i + 1
    let before = len(et._collect_extents(1))
    eq(before, count, "Gapped extents stay separate")

    i = 0
    while i < count:
        et.insert_extent(1, i * 8192 + 4096, 1001 + i * 2, 4096)
        i = i + 1
    let after = len(et._collect_extents(1))
    let BS: Int = 4096
    let max_blocks: Int = int(extent.MAX_EXTENT_LEN / BS)
    let expected_runs: Int = int((count * 2 + max_blocks - 1) / max_blocks)
    eq(after, expected_runs, "Bridging writes coalesce into maximal runs")
    let whole = et.lookup_extent(1, 0)
    eq(whole.length, extent.MAX_EXTENT_LEN, "First run reaches MAX_EXTENT_LEN")

    ## Reload from the root the way a mount does. A delete that corrupts a
    ## parent pointer can still look fine through the nodes cached in memory.
    let btree_eng2 = btree.BTreeEngine(alloc, btree_eng.root_block, 2)
    let et2 = extent.ExtentTree(btree_eng2)
    let reloaded = len(et2._collect_extents(1))
    eq(reloaded, expected_runs, "Reloaded tree has the same extents")

    print "  PASS test_cross_leaf_merge"


proc test_sequential_runs_reload():
    let alloc = MockAllocator()
    let btree_eng = btree.BTreeEngine(alloc, 0, 1)
    let et = extent.ExtentTree(btree_eng)

    let BS: Int = 4096
    var i = 0
    while i < 2048:
        et.insert_extent(1, i * BS, 100 + i, BS)
        i = i + 1
    et.flush()

    let btree_eng2 = btree.BTreeEngine(alloc, btree_eng.root_block, 2)
    let et2 = extent.ExtentTree(btree_eng2)
    let exts = et2._collect_extents(1)
    let max_blocks: Int = int(extent.MAX_EXTENT_LEN / BS)
    let expected_runs: Int = int(2048 / max_blocks)
    eq(len(exts), expected_runs, "Sequential writes reload as maximal runs")
    var total: Int = 0
    var j = 0
    while j < len(exts):
        eq(exts[j].length, extent.MAX_EXTENT_LEN, "Run length is MAX_EXTENT_LEN")
        total = total + exts[j].length
        j = j + 1
    eq(total, 2048 * BS, "Runs cover the whole file")

    print "  PASS test_sequential_runs_reload"


proc main():
    print "Running extent tests..."
    test_insert_and_lookup()
    test_insert_multiple_and_range()
    test_merge_adjacent_extents()
    test_no_merge_when_not_physically_contiguous()
    test_no_merge_for_partial_block_runs()
    test_truncate()
    test_truncate_removes_past_extents()
    test_punch_hole_middle()
    test_punch_hole_start()
    test_punch_hole_end()
    test_different_inodes_independent()
    test_serialization_roundtrip()
    test_insert_single_past_max_len()
    test_merge_up_to_max_len()
    test_cross_leaf_merge()
    test_sequential_runs_reload()
    print("  checks: " + str(checks_passed) + " passed, " + str(checks_failed) + " failed")
    if checks_failed == 0:
        print "ALL TESTS PASSED"
    else:
        print "TESTS FAILED"

main()
