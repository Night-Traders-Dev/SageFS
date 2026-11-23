## csum.sage — the on-disk per-block checksum region.
##
## One LE32 checksum per data block, packed at the end of the image:
##
##   entry for block b lives at byte  csum_start_blk * block_size + b * 4
##
## A zero entry means "untracked", which matches ChecksumTree.lookup()'s
## CHECKSUM_NONE sentinel -- so an unwritten block and a block whose checksum
## legitimately hashes to zero are indistinguishable. That is a real (if tiny)
## hole: CRC32C of some 4096-byte block will be zero about once in 2^32 blocks.
## It errs toward reporting a healthy block as untracked rather than the reverse,
## which is the safe direction: no false alarms, one missed detection in four
## billion.
##
## Why this exists at all: scrub used to compare every block against a checksum
## it had just derived from that same block, so it could not fail. Verifying a
## volume with no external reference requires the expected checksums to be on
## disk, and nothing was writing them.
##
## The region sits after the data rather than before it so that adding it did not
## shift nat_start/sit_start/ssa_start/main_start, every one of which is an
## absolute block number that existing volumes already have on disk.

import fileio
from checksum import checksum_block, ChecksumTree, CHECKSUM_NONE

## Bytes per entry. LE32.
let CSUM_REGION_ENTRY: Int = 4

## How many region blocks are needed to hold one entry per data block.
proc region_blocks_for(data_blocks: Int, block_size: Int) -> Int:
    if data_blocks <= 0 or block_size <= 0:
        return 0
    ## Ceiling division, without float rounding at the boundary.
    let need: Int = data_blocks * CSUM_REGION_ENTRY
    return int((need + block_size - 1) / block_size)

class CsumRegion:
    ## Reads and writes the checksum region of one image.
    ##
    ## `buf` is the in-memory metadata window, not the whole image. Entries that
    ## fall inside it are stores into the same buffer the block itself went into;
    ## entries past its end go to the image file.
    ##
    ## `path` is the image the buffer came from, and `fd` is an optional
    ## already-open descriptor for it. The checksum region sits at the *end* of a
    ## volume, so on any volume whose metadata window does not reach the end it is
    ## always outside the window. File-backed entries are batched one region block
    ## at a time and flushed by the VFS at unmount.
    proc init(self, buf: Bytes, block_size: Int, start_blk: Int, region_blocks: Int,
              path: String = "", fd: Int = -1):
        self.path = path
        self.fd = fd
        self.buf = buf
        self.block_size = block_size
        self.start_blk = start_blk
        self.region_blocks = region_blocks
        ## One region block held in memory for region entries that live outside
        ## `buf`. Sequential writes touch 1024 consecutive entries per region
        ## block; without this every one of them was a separate seek+read or
        ## seek+write on the image file.
        self._cache_idx = -1
        self._cache_data = bytes()
        self._cache_dirty = false

    proc present(self) -> Bool:
        return self.start_blk > 0 and self.region_blocks > 0

    proc start_byte(self) -> Int:
        return self.start_blk * self.block_size

    ## entries_fit — Whether the region can actually hold `data_blocks` entries.
    ##
    ## Checked rather than assumed: a region sized for fewer entries than there
    ## are blocks would silently checksum only a prefix of the volume, and scrub
    ## would report full coverage over a fraction of the disk.
    proc entries_fit(self, data_blocks: Int) -> Bool:
        if not self.present():
            return false
        return region_blocks_for(data_blocks, self.block_size) <= self.region_blocks

    proc byte_offset(self, block: Int) -> Int:
        return self.start_byte() + block * CSUM_REGION_ENTRY

    ## _region_entry_fits — Whether an entry lies inside the region itself.
    ##
    ## Bounds against the buffer are not the same bounds: past the buffer the entry
    ## may still be inside the region, or past the end of the volume entirely.
    proc _region_entry_fits(self, off: Int) -> Bool:
        let end: Int = self.start_byte() + self.region_blocks * self.block_size
        return off >= self.start_byte() and off + CSUM_REGION_ENTRY <= end

    ## _in_buf — Whether an offset is inside the in-memory buffer.
    proc _in_buf(self, off: Int, length: Int) -> Bool:
        return off >= 0 and length >= 0 and off + length <= bytes_len(self.buf)

    ## _read_at — `length` bytes at `off`, from the buffer or the file.
    proc _read_at(self, off: Int, length: Int) -> Bytes:
        if self._in_buf(off, length):
            return bytes_slice(self.buf, off, off + length)
        if self.fd >= 0:
            let got = fileio.read_at_fd(self.fd, off, length)
            if bytes_len(got) == length:
                return got
        if self.path != "":
            let got = fileio.read_at(self.path, off, length)
            if bytes_len(got) == length:
                return got
        return bytes(length)

    ## _write_at — `data` at `off`, into the buffer or the file.
    proc _write_at(self, off: Int, data: Bytes):
        if self._in_buf(off, bytes_len(data)):
            bytes_copy_range(self.buf, off, data, 0, bytes_len(data))
            return
        if self.fd >= 0:
            fileio.write_at_fd(self.fd, off, data)
            return
        if self.path != "":
            fileio.write_at(self.path, off, data)

    ## flush — Write the cached region block back to the image, if dirty.
    proc flush(self):
        if not self._cache_dirty or self._cache_idx < 0:
            return
        let block_start: Int = self.start_byte() + self._cache_idx * self.block_size
        self._write_at(block_start, self._cache_data)
        self._cache_dirty = false

    ## _load_region_block — Make the region block containing `off` the cached one.
    proc _load_region_block(self, off: Int):
        let rel: Int = off - self.start_byte()
        let idx: Int = int(rel / self.block_size)
        if idx == self._cache_idx:
            return
        self.flush()
        let block_start: Int = self.start_byte() + idx * self.block_size
        let got: Bytes = self._read_at(block_start, self.block_size)
        if bytes_len(got) < self.block_size:
            bytes_resize(got, self.block_size)
        self._cache_data = got
        self._cache_idx = idx
        self._cache_dirty = false

    ## get — Expected checksum for a block, or CHECKSUM_NONE if untracked.
    proc get(self, block: Int) -> Int:
        ## Guard on present() first, not just on bounds. An absent region has
        ## start_blk == 0, so byte_offset() returns a perfectly in-range offset
        ## into the start of the image -- and set() would write an entry over the
        ## superblock. Bounds alone do not catch a region that does not exist.
        if not self.present():
            return CHECKSUM_NONE
        let off: Int = self.byte_offset(block)
        if off < 0:
            return CHECKSUM_NONE
        if self._in_buf(off, CSUM_REGION_ENTRY):
            return read_le32_at(self.buf, off)
        if self.path == "" or not self._region_entry_fits(off):
            return CHECKSUM_NONE
        self._load_region_block(off)
        let block_start: Int = self.start_byte() + self._cache_idx * self.block_size
        return read_le32_at(self._cache_data, off - block_start)

    ## set — Record a block's checksum.
    proc set(self, block: Int, checksum: Int):
        if not self.present():
            return
        let off: Int = self.byte_offset(block)
        if off < 0:
            return
        if self._in_buf(off, CSUM_REGION_ENTRY):
            write_le32_at(self.buf, off, checksum & 0xFFFFFFFF)
            return
        if self.path == "" or not self._region_entry_fits(off):
            return
        self._load_region_block(off)
        let block_start: Int = self.start_byte() + self._cache_idx * self.block_size
        write_le32_at(self._cache_data, off - block_start, checksum & 0xFFFFFFFF)
        self._cache_dirty = true

    ## set_many — Record checksums for a batch of blocks.
    ##
    ## The write path has the CRCs for a whole pending batch in an array, and
    ## calling set() once per 4 KiB meant a method dispatch, several field
    ## lookups and a region-block bounds check per block. The expensive part,
    ## loading and flushing region blocks, is already batched by the cache; do
    ## the rest in one traversal with the region geometry hoisted out of the
    ## loop. Negative entries are skipped, matching set()'s use of -1 as
    ## "checksum not computed".
    proc set_many(self, blocks: Array, checksums: Array):
        if not self.present():
            return
        let start_blk: Int = self.start_blk
        let bs: Int = self.block_size
        let start_byte: Int = start_blk * bs
        let region_end: Int = start_byte + self.region_blocks * bs
        let buf: Bytes = self.buf
        let buf_len: Int = bytes_len(buf)
        let use_file: Bool = self.path != ""
        var cache_data: Bytes = self._cache_data
        var cache_idx: Int = self._cache_idx
        var i: Int = 0
        while i < len(blocks):
            let block: Int = blocks[i]
            let crc: Int = checksums[i]
            if crc >= 0 and block >= 0 and block < start_blk:
                let off: Int = start_byte + block * CSUM_REGION_ENTRY
                if off + CSUM_REGION_ENTRY <= buf_len:
                    write_le32_at(buf, off, crc & 0xFFFFFFFF)
                elif use_file and off >= start_byte and off + CSUM_REGION_ENTRY <= region_end:
                    let rel: Int = off - start_byte
                    let idx: Int = int(rel / bs)
                    if idx != cache_idx:
                        self.flush()
                        let block_start: Int = start_byte + idx * bs
                        let got: Bytes = self._read_at(block_start, bs)
                        if bytes_len(got) < bs:
                            bytes_resize(got, bs)
                        cache_data = got
                        cache_idx = idx
                        self._cache_data = got
                        self._cache_idx = idx
                        self._cache_dirty = false
                    write_le32_at(cache_data, rel % bs, crc & 0xFFFFFFFF)
                    self._cache_dirty = true
            i = i + 1

    ## record — Compute and store the checksum of a block already written to buf.
    ##
    ## `block_data` lets a caller that just assembled the full block pass it in,
    ## so a large image does not read the block back from disk only to hash it.
    proc record(self, block: Int, algo: Int, block_data: Bytes = bytes()):
        if not self.present():
            return
        let bs: Int = self.block_size
        let off: Int = block * bs
        if off < 0:
            return
        var block_bytes: Bytes = block_data
        if bytes_len(block_bytes) != bs:
            if not self._in_buf(off, bs) and self.path == "":
                return
            block_bytes = self._read_at(off, bs)
        if bytes_len(block_bytes) < bs:
            return
        self.set(block, checksum_block(block_bytes, algo))

    ## verify — Compare a block's contents against its recorded checksum.
    ## Returns "ok", "mismatch", or "untracked".
    proc verify(self, block: Int, algo: Int) -> String:
        if not self.present():
            return "untracked"
        let expected: Int = self.get(block)
        if expected == CHECKSUM_NONE:
            return "untracked"
        let bs: Int = self.block_size
        let off: Int = block * bs
        if off < 0 or off + bs > bytes_len(self.buf):
            return "unreadable"
        if checksum_block(csum_slice(self.buf, off, off + bs), algo) == expected:
            return "ok"
        return "mismatch"

    ## load_tree — Materialise the region into a ChecksumTree.
    ## Used by fsck, which already speaks in trees.
    proc load_tree(self, data_blocks: Int, algo: Int) -> ChecksumTree:
        let t = ChecksumTree(algo)
        if not self.present():
            return t
        var b: Int = 0
        while b < data_blocks:
            let v: Int = self.get(b)
            if v != CHECKSUM_NONE:
                t.record_value(b, v)
            b = b + 1
        return t

    ## stats — Summary for tools and tests.
    proc stats(self, data_blocks: Int) -> Dict:
        var tracked: Int = 0
        var b: Int = 0
        while b < data_blocks:
            if self.get(b) != CHECKSUM_NONE:
                tracked = tracked + 1
            b = b + 1
        return {
            "present": self.present(),
            "start_blk": self.start_blk,
            "region_blocks": self.region_blocks,
            "data_blocks": data_blocks,
            "tracked": tracked,
            "fits": self.entries_fit(data_blocks)
        }

## slice — A Bytes covering buf[start, end).
##
## Hand-rolled rather than using csum_slice(), which returns an array of numbers here:
## the result indexes correctly but bytes_len() on it is 0, so checksum_block()
## would hash an empty block and every entry would agree with nothing.
proc csum_slice(buf: Bytes, start: Int, end: Int) -> Bytes:
    let n: Int = bytes_len(buf)
    var a: Int = start
    var b: Int = end
    if a < 0:
        a = 0
    if b > n:
        b = n
    if b <= a:
        return bytes()
    var out: Bytes = bytes(b - a)
    var i: Int = 0
    while i < b - a:
        out[i] = buf[a + i]
        i = i + 1
    return out

proc le32_bytes(v: Int) -> Bytes:
    let b: Bytes = bytes(4)
    bytes_set(b, 0, v & 0xFF)
    bytes_set(b, 1, (v >> 8) & 0xFF)
    bytes_set(b, 2, (v >> 16) & 0xFF)
    bytes_set(b, 3, (v >> 24) & 0xFF)
    return b

proc read_le32_at(buf: Bytes, off: Int) -> Int:
    return bytes_get(buf, off) | (bytes_get(buf, off + 1) << 8) | (bytes_get(buf, off + 2) << 16) | (bytes_get(buf, off + 3) << 24)

proc write_le32_at(buf: Bytes, off: Int, v: Int):
    bytes_set(buf, off, v & 0xFF)
    bytes_set(buf, off + 1, (v >> 8) & 0xFF)
    bytes_set(buf, off + 2, (v >> 16) & 0xFF)
    bytes_set(buf, off + 3, (v >> 24) & 0xFF)
