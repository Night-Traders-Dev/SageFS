## vfs.sage — SageFS Virtual Filesystem Layer
##
## Provides POSIX-like file and directory operations on top of SageFS
## on-disk structures.  This is the central orchestration layer that
## coordinates superblock, segment, allocator, NAT, inode, B+ tree,
## extent, directory, journal, cache, and async I/O modules.

import superblock
import csum
from checksum import checksum_block, CHECKSUM_NONE
import segment as seg_module
import nat as nat_module
import allocator as alloc_module
import inode as inode_module
import dir as dir_module
import extent as extent_module
import btree as btree_module
import inodetable as it_module
import imgio
import fileio
import aio as aio_module
import cache as cache_module
import transaction as txn_module
import fsgc as gc_module
import snapshot as snap_module
import checksum
import compress as compress_module
import dedup as dedup_module
import encrypt as encrypt_module
import raid as raid_module
import xattr as xattr_module
from journal import Journal

let S_IFMT: Int = 0xF000
let S_IFSOCK: Int = 0xC000
let S_IFLNK: Int = 0xA000
let S_IFREG: Int = 0x8000
let S_IFBLK: Int = 0x6000
let S_IFDIR: Int = 0x4000
let S_IFCHR: Int = 0x2000
let S_IFIFO: Int = 0x1000

let O_ACCMODE: Int = 0x0003
let O_RDONLY: Int = 0x0000
let O_WRONLY: Int = 0x0001
let O_RDWR: Int = 0x0002
let O_CREAT: Int = 0x0040
let O_EXCL: Int = 0x0080
let O_TRUNC: Int = 0x0200
let O_APPEND: Int = 0x0400

let SEEK_SET: Int = 0
let SEEK_CUR: Int = 1
let SEEK_END: Int = 2

let ROOT_INO: Int = 1
let MAX_FDS: Int = 256
let MAX_PATH: Int = 4096

let DEFAULT_BLOCK_SIZE: Int = 4096
let DEFAULT_SEGMENT_SIZE: Int = 512
let DEFAULT_TOTAL_BLOCKS: Int = 65536

## Stage writes in one reusable chunk and hand it to the image layer every
## 32 MiB. The previous 128 MiB batch allocated and zero-filled thirty-two
## fresh 4 MiB chunks per 128 MiB write, then discarded them, so half the
## staging memory traffic was zero-fill. Keeping one chunk and flushing it
## when full preserves the run-coalescing (the flush already wrote each 4 MiB
## piece separately) while zeroing 32 MiB instead of 128 MiB.
let PENDING_DATA_CHUNK: Int = 33554432
let PENDING_DATA_FLUSH: Int = 33554432

class FileDescriptor:
    proc init(self, ino: Int, flags: Int, pos: Int):
        self.ino = ino
        self.flags = flags
        self.pos = pos

class VFS:
    proc init(self, image_path: String,
              seg_mgr: Any = nil, allocator: Any = nil,
              nat_table: Any = nil, inode_mgr: Any = nil,
              btree_eng: Any = nil, extent_tree: Any = nil,
              dir_mgr: Any = nil,
              aio_eng: Any = nil, cache_mgr: Any = nil,
              journal_eng: Any = nil, txn_mgr: Any = nil,
              gc_eng: Any = nil, snapshot_eng: Any = nil,
              compress_eng: Any = nil, dedup_eng: Any = nil,
              encrypt_layer: Any = nil, raid_eng: Any = nil,
              xattr_mgr: Any = nil):
        self.image_path = image_path
        ## Persistent descriptor for the image file. Data blocks and checksum
        ## entries fall outside the metadata window on any volume whose region
        ## does not fit in image_buf, and open/seek/read/write/close per block
        ## dominated those accesses. -1 means "not opened yet"; block devices
        ## keep using the per-call helpers.
        self.image_fd = -1
        ## Directory state is authoritative in memory and only its encoded form
        ## reaches the inode at persistence points. Rebuilding the whole listing
        ## (and hex-encoding it) on every create made directory updates O(n^2).
        self.dir_cache = {}
        self.dirty_dirs = {}
        self.mounted = false
        self.sb = nil
        ## Lazily built; nil means the volume has no checksum region.
        self.csum_region_cache = nil
        ## Read-path integrity checking. Off by default because it hashes every
        ## block read, which is the point of a filesystem without hardware
        ## checksumming but is still not free.
        self.verify_on_read = false
        self.csum_errors = 0
        self.csum_last_bad = -1
        self.csum_last_reported = -1
        self.fds = []
        self.next_fd = 0
        self.image_buf = bytes()
        self.blocks_growable = false
        self._pending_chunks = []
        self._pending_chunk = nil
        self._pending_chunk_used = 0
        self._pending_addrs = []
        self._pending_crcs = []
        self._pending_used = 0
        self.ino_path_cache = {}
        ## Last content-cache key. _invalidate_content() runs on every write,
        ## and str(ino) allocates; sequential writes reuse the same inode.
        self._content_key_ino = -1
        self._content_key = ""

        self.segment = seg_mgr
        self.allocator = allocator
        self.nat = nat_table
        self.inode = inode_mgr
        self.btree = btree_eng
        self.extent = extent_tree
        self.dir = dir_mgr
        self.aio = aio_eng
        ## Set while foreground GC runs from an allocation failure, so the
        ## retry cannot start a second collection.
        self._gc_retrying = false
        self.cache = cache_mgr
        self.journal = journal_eng
        ## Set while a metadata transaction is open, so write_block() stages.
        self.journal_stage = false
        ## Recovery must not run twice within one mount.
        self.journal_recovered = false
        self.txmgr = txn_mgr
        self.gc = gc_eng
        self.snapshot = snapshot_eng
        self.compress = compress_eng
        self.dedup = dedup_eng
        self.encrypt = encrypt_layer
        self.raid = raid_eng
        self.xattr = xattr_mgr
        ## Whether the on-disk segment information table has been read into the
        ## segment manager this mount, and how many entries came back.
        self.sit_loaded = false
        self.sit_entries_loaded = 0
        ## Whether the segment type table was restored this mount. GC and fsck
        ## must not guess ownership when it was not: without the table every
        ## segment defaults to data_hot after a remount, including node segments,
        ## whose B+-tree nodes are addressed by physical pointer.
        self.seg_meta_known = false
        ## Whether the "directory no longer fits inline" warning has been printed,
        ## so a large directory reports once rather than on every save.
        self.dir_overflow_reported = false
        ## Inode metadata index (format v1.5). A separate B+ tree from the
        ## extent map, with its own root and generation, so writing an inode
        ## does not copy the extent map along with it.
        self.itable = nil
        ## True when this volume was read out of the pre-v1.5 fixed inode area
        ## and has not yet been rewritten into the tree. Set at mount, cleared by
        ## the first _persist_all() that gets far enough to write the tree.
        self.inode_area_migration = false
        ## Whether snapshot records were read from the SSA this mount, and
        ## whether we have already warned that they could not be written back.
        self.snapshot_loaded = false
        self.snapshot_save_warned = false
        ## Subvolume the live volume is mapped to. A snapshot of the live tree
        ## is recorded under this name.
        self.snapshot_subvolume_name = "default"

    proc _init_block_size(self) -> Int:
        if self.sb.block_size > 0:
            return self.sb.block_size
        return DEFAULT_BLOCK_SIZE

    proc _init_total_blocks(self) -> Int:
        if self.sb.total_blocks > 0:
            return self.sb.total_blocks
        return DEFAULT_TOTAL_BLOCKS

    proc _init_segment_size(self) -> Int:
        if self.sb.segment_size > 0:
            return self.sb.segment_size
        return DEFAULT_SEGMENT_SIZE

    proc _ensure_image_size(self, needed_bytes: Int):
        ## One resize instead of a bytes_push per byte. Growing the image buffer
        ## this way made every write O(size), so a volume that needed to grow at
        ## all paid for the whole buffer in interpreted calls -- and it grew one
        ## byte at a time, which is also what made it quadratic over repeated
        ## growth.
        if needed_bytes > bytes_len(self.image_buf):
            bytes_resize(self.image_buf, needed_bytes)

    ## _window_holds — Whether a byte range is inside the in-memory window.
    proc _window_holds(self, offset: Int, length: Int) -> Bool:
        return offset >= 0 and length >= 0 and offset + length <= bytes_len(self.image_buf)

    ## _image_file_fd — Descriptor used for ranged image I/O, or -1.
    proc _image_file_fd(self) -> Int:
        if self.image_fd >= 0:
            return self.image_fd
        if imgio._is_block_device(self.image_path):
            return -1
        self.image_fd = fileio.open_rdw(self.image_path)
        return self.image_fd

    ## _read_file_at — Ranged read from the image, reusing the open descriptor.
    proc _read_file_at(self, offset: Int, size: Int) -> Bytes:
        let fd: Int = self._image_file_fd()
        if fd >= 0:
            return fileio.read_at_fd(fd, offset, size)
        return fileio.read_at(self.image_path, offset, size)

    ## _write_file_at — Ranged write to the image, reusing the open descriptor.
    proc _write_file_at(self, offset: Int, data: Bytes) -> Int:
        let fd: Int = self._image_file_fd()
        if fd >= 0:
            return fileio.write_at_fd(fd, offset, data)
        return fileio.write_at(self.image_path, offset, data)

    proc _close_image_fd(self):
        if self.image_fd >= 0:
            fileio.close(self.image_fd)
            self.image_fd = -1

    ## _read_block_from_file — One block off disk, for a block the window lacks.
    proc _read_block_from_file(self, blk_addr: Int) -> Bytes:
        let bs = self._init_block_size()
        let got = self._read_file_at(blk_addr * bs, bs)
        if bytes_len(got) == bs:
            return got
        return bytes(bs)

    ## Buffer one full data block for write-back. Sequential writes produce a
    ## contiguous physical run, so flush can write the whole run in one call.
    proc _stage_data_block(self, blk_addr: Int, data: Bytes, off_in_block: Int, crc: Int) -> Bool:
        let bs: Int = self._init_block_size()
        if off_in_block != 0 or bytes_len(data) != bs:
            self._flush_pending_data()
            self._write_block(blk_addr, data, off_in_block, crc)
            return true
        let need: Int = self._pending_used + bs
        var chunk = self._pending_chunk
        if chunk == nil:
            if len(self._pending_chunks) > 0:
                chunk = self._pending_chunks[0]
            else:
                chunk = bytes(PENDING_DATA_CHUNK)
                push(self._pending_chunks, chunk)
            self._pending_chunk = chunk
            self._pending_chunk_used = 0
        elif self._pending_chunk_used + bs > bytes_len(chunk):
            ## The retained chunk is full. Flush it and reuse the same buffer:
            ## flush keeps the chunk in _pending_chunks and resets the cursor.
            self._flush_pending_data()
            chunk = self._pending_chunk
        bytes_copy_range(chunk, self._pending_chunk_used, data, 0, bs)
        self._pending_chunk_used = self._pending_chunk_used + bs
        push(self._pending_addrs, blk_addr)
        push(self._pending_crcs, crc)
        self._pending_used = need
        if self._pending_used >= PENDING_DATA_FLUSH:
            self._flush_pending_data()
        return true

    proc _flush_pending_data(self):
        if self._pending_used <= 0:
            return
        let addrs = self._pending_addrs
        let chunks = self._pending_chunks
        let bs: Int = self._init_block_size()
        if self.block_cache != nil and len(dict_keys(self.block_cache)) > 0:
            if len(addrs) >= 256:
                self.block_cache = {}
            else:
                var ci: Int = 0
                while ci < len(addrs):
                    dict_delete(self.block_cache, str(addrs[ci]))
                    ci = ci + 1
        let crcs = self._pending_crcs
        let blocks_per_chunk: Int = PENDING_DATA_CHUNK / bs
        var i: Int = 0
        while i < len(addrs):
            let run_start: Int = addrs[i]
            var run_blocks: Int = 1
            while i + run_blocks < len(addrs) and addrs[i + run_blocks] == run_start + run_blocks:
                run_blocks = run_blocks + 1
            var done: Int = 0
            while done < run_blocks:
                let gi: Int = i + done
                let chunk_idx: Int = int(gi / blocks_per_chunk)
                let chunk_off: Int = (gi % blocks_per_chunk) * bs
                var sub: Int = run_blocks - done
                let room: Int = int((PENDING_DATA_CHUNK - chunk_off) / bs)
                if sub > room:
                    sub = room
                let chunk = chunks[chunk_idx]
                let chunk_end: Int = chunk_off + sub * bs
                if chunk_off == 0 and chunk_end == bytes_len(chunk):
                    self._write_file_at((run_start + done) * bs, chunk)
                else:
                    self._write_file_at((run_start + done) * bs, bytes_slice(chunk, chunk_off, chunk_end))
                done = done + sub
            i = i + run_blocks
        let dedup_engine = self.dedup
        ## Whole-batch checksum entries can be recorded without a method call
        ## and several field lookups per 4 KiB. Only valid when the batch CRC
        ## is the same CRC32C the region stores; other algorithms still need
        ## record() to hash the bytes.
        var csum_bulk: Bool = false
        if self.sb != nil and self.sb.checksum_algo == checksum.CHECKSUM_CRC32C:
            let csum_region = self._csum_region()
            if csum_region != nil:
                csum_region.set_many(addrs, crcs)
                csum_bulk = true
        i = 0
        while i < len(addrs):
            let crc: Int = crcs[i]
            if crc >= 0:
                if not csum_bulk:
                    self._record_csum(addrs[i], bytes(), crc)
                if dedup_engine != nil and dedup_engine.fingerprint_algo == dedup_module.DEDUP_FP_FAST:
                    dedup_engine.add_crc(crc, addrs[i])
            else:
                let chunk_idx: Int = int(i / blocks_per_chunk)
                let chunk_off: Int = (i % blocks_per_chunk) * bs
                let chunk = chunks[chunk_idx]
                self._record_csum(addrs[i], bytes_slice(chunk, chunk_off, chunk_off + bs), -1)
            i = i + 1
        ## Keep the chunk for reuse. Zeroing a fresh 32 MiB buffer on every
        ## flush was the largest memset in a sequential write; the previous
        ## data has already been copied to the image at this point.
        self._pending_chunk_used = 0
        self._pending_addrs = []
        self._pending_crcs = []
        self._pending_used = 0
        if len(chunks) > 0:
            self._pending_chunk = chunks[0]
        else:
            self._pending_chunk = nil

    ## Read a contiguous span of image data in one operation. Bulk extent reads
    ## used to allocate and copy one 4 KiB Bytes per block, even though extents
    ## describe a contiguous physical run.
    proc _read_span(self, blk_addr: Int, length: Int) -> Bytes:
        self._flush_pending_data()
        if length <= 0:
            return bytes()
        let bs = self._init_block_size()
        let offset = blk_addr * bs
        if self._window_holds(offset, length):
            let got: Bytes = bytes(length)
            bytes_copy_range(got, 0, self.image_buf, offset, length)
            return got
        let got = self._read_file_at(offset, length)
        if bytes_len(got) < length:
            bytes_resize(got, length)
        return got

    ## _write_block_to_file — Write one block straight to disk.
    proc _write_block_to_file(self, blk_addr: Int, data: Bytes):
        let bs = self._init_block_size()
        var n = bytes_len(data)
        if n > bs:
            n = bs
        if n > 0:
            self._write_file_at(blk_addr * bs, bytes_slice(data, 0, n))

    ## _is_shared — Whether a logical block's content is held by more than one file.
    proc _is_shared(self, blk_addr: Int) -> Bool:
        return self.dedup.ref_count(blk_addr) > 1

    ## _cow_block — Copy a shared block to a fresh one before modifying it.
    ##
    ## Returns the block the caller should write to, or -1 if the copy could not be
    ## allocated. When the block is not shared that is the block itself.
    ##
    ## This is the whole point of the reference count. Writing into a shared block in
    ## place is silent data loss: the file being edited and every other file reading
    ## the same content all see the new bytes, with no error anywhere. The copy is
    ## made before any byte is written, so the other holders keep the original.
    ##
    proc _cow_block(self, blk_addr: Int) -> Int:
        if not self._is_shared(blk_addr):
            return blk_addr
        let contents = self._read_block(blk_addr)
        let fresh = self._alloc_data_block("warm")
        if fresh < 0:
            ## Could not allocate. Returning the shared block would corrupt every
            ## other holder, so refuse the write instead.
            return -1
        self._write_block(fresh, contents)
        ## This file now owns the copy alone. The original's count drops by one --
        ## this file's reference to it -- and stays as it is for the other holders.
        ## When it drops to zero nothing maps the old block any more, and leaving
        ## it allocated leaked one block per copy-on-write.
        let remaining: Int = self.dedup.dec_ref(blk_addr)
        if remaining <= 0:
            ## The old block is about to disappear. Drop its fingerprint and
            ## CRC-cache entry first, or a later write of the same content would
            ## dedup onto a freed block.
            self.dedup.remove_block(blk_addr)
            if self.allocator != nil:
                self.allocator.free_physical_block(blk_addr)
        self.dedup.add_fingerprint(contents, fresh)
        return fresh

    ## Cache a verified block. B-tree nodes and file data are read far more
    ## often than they are written, and verify-on-read recomputes a CRC32C over
    ## the whole 4 KiB every time -- the single most expensive operation in the
    ## interpreter. A verified block cannot change without _write_block(), which
    ## invalidates it, so repeating that work on every traversal buys nothing.
    proc _cache_block(self, blk_addr: Int, data: Bytes):
        if self.block_cache == nil:
            return
        let key: String = str(blk_addr)
        if not dict_has(self.block_cache, key):
            if len(dict_keys(self.block_cache)) >= 512:
                dict_delete(self.block_cache, dict_keys(self.block_cache)[0])
        self.block_cache[key] = data

    proc _read_block(self, blk_addr: Int, cache: Bool = true, flush_pending: Bool = true) -> Bytes:
        ## Metadata tree reads pass flush_pending=false: B-tree nodes live in
        ## node segments and can never alias a staged data block, so flushing
        ## the data write-back buffer for every tree descent only turns one
        ## 4 KiB write into a disk write plus a fresh 4 MiB chunk allocation.
        if flush_pending:
            self._flush_pending_data()
        if cache and self.block_cache != nil and len(dict_keys(self.block_cache)) > 0:
            let key: String = str(blk_addr)
            if dict_has(self.block_cache, key):
                return self.block_cache[key]
        let bs = self._init_block_size()
        let offset = blk_addr * bs
        var result: Bytes = bytes()
        if not self._window_holds(offset, bs):
            result = self._read_block_from_file(blk_addr)
            if cache:
                self._cache_block(blk_addr, result)
            return result
        let needed = offset + bs
        self._ensure_image_size(needed)
        ## One slice, not bs pairs of bytes_get/bytes_push. A block read is the
        ## single most frequent operation in the filesystem, and the loop made it
        ## 4096 interpreted calls per block: 200 block writes plus one read took
        ## 2.9s, about 280 KiB/s. bytes_slice() is a single memcpy.
        ## One memmove into a fresh buffer, not bytes_slice(). bytes_slice() returns
        ## a view that aliases the source buffer, and image_buf is reallocated
        ## whenever the volume grows, so a slice handed to a caller can be left
        ## pointing at freed memory -- which is what segfaulted the compiled dedup
        ## path, where _cow_block() holds a block across a write that grows the
        ## image. Copying into a buffer we own costs one memcpy and cannot dangle.
        result = bytes(bs)
        bytes_copy_range(result, 0, self.image_buf, offset, bs)
        ## Verify on the way out, so a corrupt block is caught by the read that
        ## hits it rather than only by a later scrub.
        ##
        ## Silent here would be the worst outcome: the caller receives damaged
        ## bytes with no indication, and the damage propagates into whatever it
        ## was used for. The check is one block hash against an entry that was
        ## written next to it, and it is skipped entirely for untracked blocks
        ## and for volumes with no region, so it costs nothing where there is
        ## nothing to check.
        if not self.verify_on_read:
            if cache:
                self._cache_block(blk_addr, result)
            return result
        let r = self._csum_region()
        if r == nil:
            if cache:
                self._cache_block(blk_addr, result)
            return result
        if blk_addr >= self.sb.csum_start_blk:
            ## Never verify the region against its own entries.
            if cache:
                self._cache_block(blk_addr, result)
            return result
        let expected: Int = r.get(blk_addr)
        if expected == 0:
            ## Untracked: nothing to compare against. Not an error.
            if cache:
                self._cache_block(blk_addr, result)
            return result
        let actual: Int = checksum_block(result, self.sb.checksum_algo)
        if actual != expected:
            self.csum_errors = self.csum_errors + 1
            self.csum_last_bad = blk_addr
            ## Report once per bad block. A hot loop re-reading a damaged block
            ## would otherwise flood stderr with the same message.
            if self.csum_errors == 1 or blk_addr != self.csum_last_reported:
                self.csum_last_reported = blk_addr
                let msg: String = "VFS: checksum mismatch reading block " + str(blk_addr) + " (computed=" + str(actual) + " expected=" + str(expected) + ")"
                print msg
        if cache:
            self._cache_block(blk_addr, result)
        return result

    ## csum_error_count — Number of blocks that failed verification this mount.
    proc csum_error_count(self) -> Int:
        return self.csum_errors

    proc _recache_block(self, blk_addr: Int):
        ## Refresh a cached block from the authoritative image after it is
        ## written. Only blocks that were already cached are refreshed: those
        ## are the ones about to be read again (B-tree nodes), and adding
        ## every data block would evict them. Copying the block prevents the
        ## cache from aliasing a caller-owned buffer.
        if self.block_cache == nil:
            return
        let bs = self._init_block_size()
        let off = blk_addr * bs
        if off + bs <= bytes_len(self.image_buf):
            let copy: Bytes = bytes(bs)
            bytes_copy_range(copy, 0, self.image_buf, off, bs)
            self._cache_block(blk_addr, copy)
        else:
            self._cache_block(blk_addr, self._read_block_from_file(blk_addr))

    proc _write_block(self, blk_addr: Int, data: Bytes, off_in_block: Int = 0, crc: Int = -1):
        self._flush_pending_data()
        var was_cached: Bool = false
        var cache_key: String = ""
        if self.block_cache != nil and len(dict_keys(self.block_cache)) > 0:
            cache_key = str(blk_addr)
            was_cached = dict_has(self.block_cache, cache_key)
            if was_cached:
                dict_delete(self.block_cache, cache_key)
        ## Write `data` into a block, starting `off_in_block` bytes into it.
        ##
        ## The offset matters for any partial write landing mid-block. A 16-byte patch
        ## at file offset 5000 belongs to bytes 904..919 of that block, not 0..15 --
        ## and writing it at 0 overwrote the start of the block instead. Nothing
        ## reported an error: the file kept its length and read back plausible data
        ## with its first 16 bytes clobbered and the patch nowhere in it. Found while
        ## testing dedup's copy-on-write, which needs this because it copies a block
        ## and then writes into the middle of the copy.
        let bs = self._init_block_size()
        let block_off = blk_addr * bs
        let offset = block_off + off_in_block
        if not self._window_holds(offset, bytes_len(data)):
            var n = bytes_len(data)
            if off_in_block + n > bs:
                n = bs - off_in_block
            if n > 0:
                var piece = data
                if off_in_block > 0:
                    let merged: Bytes = bytes(bs)
                    bytes_copy_range(merged, 0, self._read_block_from_file(blk_addr), 0, bs)
                    bytes_copy_range(merged, off_in_block, data, 0, n)
                    piece = merged
                self._write_block_to_file(blk_addr, piece)
            ## A full block is already assembled in `piece`; hashing it here
            ## avoids reading the block back from the image just to checksum it.
            if bytes_len(piece) == bs and off_in_block == 0:
                self._record_csum(blk_addr, piece, crc)
            else:
                self._record_csum(blk_addr, bytes(), crc)
            if was_cached:
                ## This path bypassed image_buf, which may still hold the old
                ## block, so take the refreshed copy from the file itself.
                self._cache_block(blk_addr, self._read_block_from_file(blk_addr))
            return
        self._ensure_image_size(offset + bytes_len(data))
        ## One memmove instead of a per-byte set loop, for the same reason as the
        ## read path. The `off_in_block + i < bs` cap the loop carried is kept as
        ## an explicit clamp: a write that would run past the end of the block was
        ## silently truncated, and bytes_copy_range() is bounds-checked, so passing
        ## the clamped length preserves that behaviour exactly.
        var n = bytes_len(data)
        if off_in_block + n > bs:
            n = bs - off_in_block
        if n > 0:
            bytes_copy_range(self.image_buf, offset, data, 0, n)
        ## Record the checksum after the bytes are in place, from the buffer
        ## rather than from `data`.
        ##
        ## `data` may be shorter than a block (a tail write) or longer than the
        ## region covers, so hashing it would describe a block the volume does
        ## not actually hold -- and scrub would then report a mismatch on a
        ## block that was never wrong. Reading back what was really written
        ## costs one block copy and cannot disagree with the disk.
        self._record_csum(blk_addr, bytes(), crc)
        if was_cached:
            self._recache_block(blk_addr)

    ## _csum_region — The checksum region for this volume, or nil if it has none.
    ## Built once and cached; a volume formatted before the region existed has
    ## csum_start_blk == 0 and never gets one.
    proc _csum_region(self):
        if self.csum_region_cache != nil:
            return self.csum_region_cache
        if self.sb == nil:
            return nil
        if self.sb.csum_start_blk <= 0 or self.sb.csum_block_count <= 0:
            return nil
        self.csum_region_cache = csum.CsumRegion(self.image_buf,
                                                 self._init_block_size(),
                                                 self.sb.csum_start_blk,
                                                 self.sb.csum_block_count,
                                                 self.image_path,
                                                 self._image_file_fd())
        return self.csum_region_cache

    ## _record_csum — Store the checksum of one block. Silent no-op without a region.
    proc _record_csum(self, blk_addr: Int, block_data: Bytes = bytes(), crc: Int = -1):
        let r = self._csum_region()
        if r == nil:
            return
        ## Never checksum the region itself: writing an entry changes the block
        ## that holds it, so its own recorded checksum would be stale the moment
        ## it was stored, and every scrub would flag the region as corrupt.
        if blk_addr >= self.sb.csum_start_blk:
            return
        ## The dedup fingerprint is CRC32C of exactly this block. Reusing it
        ## avoids hashing every full data block a second time just to record it.
        if crc >= 0 and self.sb.checksum_algo == checksum.CHECKSUM_CRC32C:
            r.set(blk_addr, crc)
            return
        r.record(blk_addr, self.sb.checksum_algo, block_data)

    ## Allocate a file-data block. Extents record physical addresses, so data
    ## blocks do not need a NAT entry; avoid allocating one per 4 KiB write.
    proc _alloc_data_block(self, temperature: String) -> Int:
        var blk: Int = self.allocator.allocate_data_physical(temperature)
        if blk < 0 and self.gc != nil and not self._gc_retrying:
            self._gc_retrying = true
            self._flush_pending_data()
            let reclaimed: Bool = self.gc.run_foreground()
            self._gc_retrying = false
            if reclaimed:
                blk = self.allocator.allocate_data_physical(temperature)
        return blk

    proc _alloc_node_block_addr(self, temperature: String) -> Dict:
        let result = self.allocator.allocate_node_block(temperature)
        if not result.is_success():
            return nil
        let info = {}
        info["nid"] = result.nid
        info["physical_blk"] = result.physical_blk
        info["segno"] = result.segno
        info["block_offset"] = result.block_offset
        return info

    ## Read one copy of the superblock, from block 0 or the mirror at block 1.
    ##
    ## The block size here is the default, not _init_block_size(): this runs
    ## before there is a superblock to ask. The mirror sits at block 1 by
    ## definition -- that is the contract -- so its offset is the default block
    ## size regardless of what the volume eventually turns out to use.
    ## Read one superblock copy at block `blk`.
    ##
    ## The block size has to be passed in rather than assumed, because the mirror
    ## lives at block 1 and a volume is free to use a block size other than
    ## DEFAULT_BLOCK_SIZE. Assuming 4096 meant the mirror was looked for at the
    ## wrong offset on every non-default volume -- a mirror written at 8192-byte
    ## boundaries and read at 4096-byte boundaries, which lands inside block 0 and
    ## reads as damage. Nothing caught it because every test volume used 4096.
    proc _read_superblock_copy(self, blk: Int, block_size: Int) -> Bytes:
        let bs: Int = superblock.sanitize_block_size(block_size)
        return imgio.read_image_at(self.image_path, blk * bs,
                                   superblock.SUPERBLOCK_CSUM_FIELD_END)

    ## Every block size a formatted volume may use, most likely first.
    ##
    ## The mirror is at block 1, so its byte offset is the block size -- but
    ## block_size is a field *inside* the superblock, and the only copy of it
    ## available before the mirror is read is the primary. The primary is exactly
    ## the copy that may be the damaged one.
    ##
    ## Bootstrapping the stride from it therefore fails exactly when it is
    ## needed. Zeroing the primary destroys its magic, its fields and its
    ## block_size together, and the fallback then guesses 4096 and looks for the
    ## mirror at byte 4096 on a volume whose mirror is at 8192 -- so the mirror,
    ## which is sitting there intact, is never found. That is not a theoretical
    ## path; it is the path a torn primary takes.
    ##
    ## The set of legal strides is bounded and small: sanitize_block_size() admits
    ## only powers of two in [4096, 65536], which is six values. So instead of
    ## guessing, the recovery path tries each one and accepts a copy that
    ## verifies. A wrong guess costs a 492-byte read and a magic comparison; a
    ## wrong *assumption* costs the volume.
    proc _mirror_block_sizes(self, primary: Bytes) -> Array:
        ## Ascending, all six. No attempt to order by the primary's own claim:
        ## the scan only runs once the primary has already been ruled out, so
        ## preferring its idea of the block size buys nothing and would reintroduce
        ## the bootstrap this exists to avoid.
        var candidates: Array = []
        var bs: Int = 4096
        while bs <= 65536:
            candidates = candidates + [bs]
            bs = bs * 2
        return candidates

    ## Read the superblock, falling back to the mirror at block 1.
    ##
    ## A superblock is accepted only if its magic is right *and* its checksum
    ## verifies -- magic alone is not enough, because a torn write very often
    ## leaves the first four bytes intact and ruins the fields after them, which
    ## is exactly the case a mirror exists for. An unmount that crashed midway
    ## through writing block 0 leaves a plausible-looking superblock that points
    ## at the wrong inode root, and reading that is worse than not mounting.
    ##
    ## Order is primary then mirror, so a volume where both are good uses block 0.
    ## Recovery is reported rather than silent: a mount that quietly came up on
    ## the mirror is a volume that is one block from being unreadable, and whoever
    ## owns it needs to know to replace the image.
    proc _load_superblock(self) -> Bytes:
        ## Prefer a copy that verifies. Fall back to one that merely has the
        ## right magic, loudly -- and that fallback is load-bearing, not leniency.
        ##
        ## Every volume mkfs wrote before the fractional-segment fix has a
        ## checksum that cannot verify, because it was computed over
        ## 127.875 while the block holds 127. Requiring a verifying superblock
        ## would refuse to mount every existing image. So a magic-only copy is
        ## still accepted, after both copies have been tried in the stronger
        ## order and after saying so: the volume is mountable but unverified, and
        ## its owner needs to know the integrity guarantee is not in force.
        let primary: Bytes = self._read_superblock_copy(0, DEFAULT_BLOCK_SIZE)
        if bytes_len(primary) >= 428:
            let sb = superblock.deserialize_superblock(primary)
            if self._superblock_ok(sb):
                return primary

        ## Try each legal stride until one of them yields a copy that verifies.
        ## The stride that works is the volume's real block size, so the winning
        ## copy is the one the mount goes on to use -- no guess survives into the
        ## rest of the recovery path.
        var best_magic_only: Bytes = bytes()
        var best_magic_only_bs: Int = DEFAULT_BLOCK_SIZE
        for cand in self._mirror_block_sizes(primary):
            let mirror: Bytes = self._read_superblock_copy(
                superblock.SUPERBLOCK_MIRROR_BLK, cand)
            if bytes_len(mirror) < 428:
                continue
            let sb = superblock.deserialize_superblock(mirror)
            if self._superblock_ok(sb):
                print("VFS: superblock at block 0 is unusable; mounted from the mirror at block "
                      + str(superblock.SUPERBLOCK_MIRROR_BLK) + ".")
                return mirror
            ## Remember the first magic-only copy, but keep looking for a
            ## verifying one: a magic match at the wrong stride is a coincidence
            ## in unrelated data, while the correct stride is the only one that
            ## can produce a real superblock.
            if bytes_len(best_magic_only) == 0 and sb.magic == superblock.SAGEFS_MAGIC:
                best_magic_only = mirror
                best_magic_only_bs = cand

        ## Neither verifies. Take whichever has the right magic, and say plainly
        ## that it was taken on trust.
        if bytes_len(primary) >= 428:
            let sb = superblock.deserialize_superblock(primary)
            if sb.magic == superblock.SAGEFS_MAGIC:
                print("VFS: superblock checksum does not verify and neither does its mirror; "
                      + "mounted on the magic alone. This volume predates checksummed "
                      + "superblocks, or it is damaged.")
                return primary
        if bytes_len(best_magic_only) > 0:
            print("VFS: mounted from the mirror at block "
                  + str(superblock.SUPERBLOCK_MIRROR_BLK) + " on its magic alone; its "
                  + "checksum does not verify.")
            return best_magic_only
        return primary

    proc _superblock_ok(self, sb) -> Bool:
        if sb.magic != superblock.SAGEFS_MAGIC:
            return false
        return sb.verify_checksum()

    proc mount(self) -> Bool:
        var raw: Bytes = bytes()

        if imgio._is_block_device(self.image_path):
            let header = self._load_superblock()
            if bytes_len(header) < 428:
                print("VFS: image too small (" + str(bytes_len(header)) + " bytes)")
                return false
            self.sb = superblock.deserialize_superblock(header)
            if self.sb.magic != superblock.SAGEFS_MAGIC:
                print("VFS: neither the superblock nor its mirror at block "
                      + str(superblock.SUPERBLOCK_MIRROR_BLK) + " is readable.")
                return false
            let needed = self.sb.image_size
            let bs = self._init_block_size()
            let area_end = self.sb.inode_entry_start_blk * bs + self.sb.inode_entry_byte_size
            if area_end > needed:
                needed = area_end
            if needed < superblock.SUPERBLOCK_HEADER_SIZE:
                needed = superblock.SUPERBLOCK_HEADER_SIZE
            raw = imgio.read_image_exact(self.image_path, needed)
        else:
            ## Read the metadata area, not the whole image.
            ##
            ## A whole-file read returns nil past 100 MiB, with no error, so a
            ## full-volume image opens as length 0 and the mount reports a bad
            ## superblock magic on a perfectly good volume. The metadata area is
            ## the superblock plus the reserved inode-entry region, which is what
            ## everything below indexes into -- so read that much, as a range, and
            ## leave the data blocks alone.
            ##
            ## The superblock has to be parsed off the header before the size is
            ## known, so that read comes first and the rest is sized from it.
            let header = self._load_superblock()
            if bytes_len(header) < 428:
                print("VFS: image too small (" + str(bytes_len(header)) + " bytes)")
                return false
            self.sb = superblock.deserialize_superblock(header)
            if self.sb.magic != superblock.SAGEFS_MAGIC:
                print("VFS: neither the superblock nor its mirror at block "
                      + str(superblock.SUPERBLOCK_MIRROR_BLK) + " is readable.")
                return false
            let rneeded = self.sb.inode_entry_start_blk * self.sb.block_size + self.sb.inode_entry_byte_size
            ## The window is the metadata region only; data blocks are read from and
            ## written to the file on demand.
            if rneeded < superblock.SUPERBLOCK_HEADER_SIZE:
                rneeded = superblock.SUPERBLOCK_HEADER_SIZE
            raw = imgio.read_image_range(self.image_path, 0, rneeded)

        if bytes_len(raw) < 428:
            print("VFS: image too small (" + str(bytes_len(raw)) + " bytes)")
            return false
        ## Do not re-derive the superblock from the metadata region here.
        ##
        ## `raw` starts at offset 0, so this undid the mirror: a volume whose
        ## block 0 was torn had already loaded its superblock from block 1 and
        ## was about to replace it with the torn copy read back out of the
        ## region. The superblock decided above -- primary or mirror -- is the
        ## one that governs where everything else lives, so it is the one to keep.
        ## The region's own header is checked, but only to report a volume that
        ## is damaged in a way the mirror cannot explain.
        let region_sb = superblock.deserialize_superblock(raw)
        if region_sb.magic != superblock.SAGEFS_MAGIC and self.sb.magic == superblock.SAGEFS_MAGIC:
            print("VFS: the metadata region does not start with a superblock; block 0 is "
                  + "damaged and the superblock was taken from its mirror.")

        self.image_buf = raw
        self.blocks_growable = true

        let bs = self._init_block_size()
        let total_blks = self._init_total_blocks()
        let seg_sz_raw = self._init_segment_size()
        let main_start = self.sb.main_start_blk
        let nat_start = self.sb.nat_start_blk
        let sit_start = self.sb.sit_start_blk
        ## A volume's segment_size is what both the segment count and the
        ## SIT bitmap have to agree on. They did not: the manager was built
        ## with the fixed 512-block shape while this division used the
        ## superblock value, so a 128-block-segment volume got four times the
        ## real number of segments and handed out blocks past the end of the
        ## volume.
        var seg_sz = seg_sz_raw
        if seg_sz <= 0:
            seg_sz = 512
        if seg_sz > 512:
            print("SageFS: segment_size " + str(seg_sz) + " exceeds the SIT bitmap; using 512")
            seg_sz = 512
        ## Segment numbers are relative to the main area. The count has to be
        ## the number of segments that fit *after* main_start, not total_blocks
        ## divided on its own: the difference is the metadata area, and ignoring
        ## it made the last few segments cover blocks that are past the end of
        ## the volume.
        let total_segs = int((total_blks - main_start) / seg_sz)
        ## The NAT occupies everything between nat_start and sit_start. Mount
        ## used to hardcode 64 blocks, so a volume whose layout reserved more
        ## could only ever allocate 64 * 256 nids -- a 512 MiB image exhausted
        ## the NAT about a quarter of the way through a unique-data write and
        ## then failed to persist the inode updates on unmount.
        var nat_blocks: Int = 64
        if nat_start > 0 and sit_start > nat_start:
            nat_blocks = sit_start - nat_start
        let total_nat_blocks_val = nat_blocks

        if self.segment == nil:
            let main_start_blk_val = main_start
            if main_start_blk_val <= 0:
                main_start_blk_val = 8
            self.segment = seg_module.SegmentManager(total_segs, bs, main_start_blk_val, seg_sz)

        if self.nat == nil:
            let nat_start_blk_val = nat_start
            if nat_start_blk_val <= 0:
                nat_start_blk_val = 2
            self.nat = nat_module.NodeAddressTable(nat_start_blk_val, total_nat_blocks_val)

        if self.allocator == nil:
            self.allocator = alloc_module.BlockAllocator(self.segment, self.nat, bs, total_blks)

        ## Load the segment information table before anything can allocate.
        ##
        ## The segment manager keeps a per-block validity bitmap and
        ## allocate_block() maintains it correctly, but nothing wrote it out, so
        ## every segment came back with an empty bitmap on the next mount and the
        ## first allocation after a remount could return a block the previous
        ## session was still using for live data. The overwrite is silent -- the
        ## file's extents and inode entry are untouched, so it keeps its length
        ## and reads back whatever now occupies its blocks. Without this the
        ## inode table's per-mount CoW allocates enough to hit that collision, and
        ## a file loses its contents while still reporting the right size.
        if not self.sit_loaded:
            self.sit_loaded = true
            self.sit_entries_loaded = self.segment.load_sit(self.image_buf, self.sb.sit_start_blk, bs, self.image_path)
            ## Allocation accounting lives in `allocated_blocks`, which starts at
            ## zero on every mount -- so stats reported an empty disk after a
            ## remount no matter how much was stored. The SIT is the source of
            ## truth for which blocks are live, so seed the counter from it.
            var used: Int = 0
            var seg: Int = 0
            while seg < len(self.segment.sit_entries):
                used = used + self.segment.sit_entries[seg].valid_blocks
                seg = seg + 1
            self.allocator.allocated_blocks = used

        ## Restore per-segment types. Without this every entry came back at its
        ## default data_hot, so node segments were indistinguishable from file
        ## data after a remount: GC would relocate B+-tree nodes as though the
        ## parent pointers could be rewritten, and fsck counted their blocks as
        ## orphaned file data.
        if self.sb.has_feature(superblock.FEATURE_SEGMENT_META) and self.segment != nil:
            let ssa_start_meta = self.sb.ssa_start_blk
            let ssa_region_meta = self.sb.main_start_blk - ssa_start_meta
            var meta_ok = self.segment.load_seg_meta(self.image_buf, ssa_start_meta,
                                                     ssa_region_meta, bs, self.image_path)
            if not meta_ok and self.allocator.allocated_blocks == 0:
                ## Freshly formatted volume: the marker is written by the first
                ## unmount. With no live blocks every segment really is free, and
                ## whatever gets allocated this session is typed in memory as it
                ## happens, so in-session GC is safe.
                meta_ok = true
                self.segment.seg_meta_loaded = true
            self.seg_meta_known = meta_ok

        if self.inode == nil:
            self.inode = inode_module.InodeManager(self.nat)
            let root_inode_val = self.inode.create_root()
            if root_inode_val != nil:
                let rkey = inode_module.INODE_FLAG_INLINE_DENTRY
                root_inode_val.set_flag(rkey)

        if self.btree == nil:
            ## Use the root recorded at unmount. This used to be hardcoded to
            ## BTreeEngine(self, 0, 1) -- root block 0, which the tree itself
            ## treats as "empty" -- so every remount began with an empty extent
            ## map and every block-mapped file read back as zero bytes. The root
            ## is written back in unmount() below.
            self.btree = btree_module.BTreeEngine(self, self.sb.extent_root_blk,
                                                  self.sb.extent_generation + 1)

        if self.extent == nil:
            self.extent = extent_module.ExtentTree(self.btree, self._init_block_size())

        if self.itable == nil:
            ## Separate root and generation from the extent map -- see the note on
            ## self.itable in init(). Generation is advanced on every mount, the
            ## same way the extent tree's is, so that a mount never mutates nodes
            ## a previous generation may still be referenced by. Inode
            ## availability at mount is decided by reading the tree, not by
            ## trusting the recorded root: a volume whose root block reads back
            ## as a valid node is read from the tree, and anything else falls
            ## back to the legacy area.
            ## Opened at the recorded generation, not recorded + 1: the table
            ## advances its own CoW generation when it is first written, so a
            ## mount that changes nothing allocates nothing. See
            ## InodeTable.ensure_writable().
            let inode_engine = btree_module.BTreeEngine(self, self.sb.inode_root_blk,
                                                       self.sb.inode_root_generation)
            self.itable = it_module.InodeTable(inode_engine)

        if self.dir == nil:
            self.dir = dir_module.DirManager()

        if self.aio == nil:
            self.aio = aio_module.AsyncIOEngine()

        if self.cache == nil:
            self.cache = cache_module.CacheManager(1024, 1024, 512)

        if self.journal == nil:
            ## Use the region the layout reserved, not blocks 0-15. Those are the
            ## superblock, its mirror, both checkpoint packs and the whole
            ## inode-entry area, and Journal.sync() rewrites its buffer from
            ## start_blk -- so every commit after a non-inline write stamped the
            ## journal's magic over the superblock. It went unnoticed because
            ## unmount() re-serialises the superblock afterwards; a crash in
            ## between left an unreadable volume. A volume with no reserved
            ## region (written before format v1.3) gets a disabled journal.
            self.journal = Journal(self, self.sb.journal_start_blk,
                                   self.sb.journal_block_count, bs)

        if self.txmgr == nil:
            self.txmgr = txn_module.TransactionManager(self.journal, self)

        ## Replay before anything reads the inode tree. Replayed afterwards, the
        ## blocks were restored on disk while the in-memory table still described
        ## the damaged state, and the unmount at the end of that mount wrote the
        ## stale table back over the recovery.
        if self.journal.enabled() and not self.journal_recovered:
            self.journal_recovered = true
            let replayed: Int = self.journal.replay()
            if replayed > 0:
                print("SageFS: journal recovery replayed " + str(replayed) + " block(s).")

        if self.gc == nil:
            self.gc = gc_module.GarbageCollector(self.segment, self.allocator, self)

        if self.snapshot == nil:
            self.snapshot = snap_module.SnapshotEngine()

        ## Snapshot records live in the SSA past the segment type table. An
        ## absent marker just means the volume has none; a caller-injected
        ## snapshot engine is left alone.
        if not self.snapshot_loaded:
            let ssa_start_snap = self.sb.ssa_start_blk
            let ssa_region_snap = self.sb.main_start_blk - ssa_start_snap
            self.snapshot_loaded = self.snapshot.load(self.image_buf, ssa_start_snap,
                                                      ssa_region_snap, bs, self.image_path)

        if self.compress == nil:
            self.compress = compress_module.CompressionEngine()

        if self.dedup == nil:
            self.dedup = dedup_module.DedupEngine()

        ## Deliberately no implicit encryption layer.
        ##
        ## This used to construct EncryptionLayer("") -- an empty master key --
        ## so that self.encrypt was never nil. Nothing ever called it, so files
        ## were stored in the clear, but the object sitting there with a key
        ## field made the volume look encrypted to anyone reading the mount path,
        ## and a future caller reaching for self.encrypt would have got a
        ## repeating-key XOR stream that produces no confidentiality at all while
        ## reporting that it had encrypted something.
        ##
        ## Leaving it nil makes the real state visible. A caller that wants
        ## encryption passes a layer with a real key to VFS(), which encrypt.sage
        ## will refuse to pretend about if it is a repeating-key cipher with an
        ## empty key.

        if self.raid == nil:
            self.raid = raid_module.RaidEngine(0)

        if self.xattr == nil:
            self.xattr = xattr_module.XAttrManager()

        self.nat.prefill_free_nids(128)

        ## Inode metadata (format v1.5).
        ##
        ## Read the tree when it has a root that really holds a node. A volume
        ## formatted before v1.5 has inode_root_blk == 0 and its metadata in the
        ## fixed area, so it is read from there and rewritten into the tree by the
        ## first _persist_all(). A volume with a non-zero root whose block is not
        ## a node has lost its metadata index; that is reported rather than
        ## silently mounting empty, and the area is tried as a last resort.
        let area_start = self.sb.inode_entry_start_blk * bs
        let area_size = self.sb.inode_entry_byte_size
        ## Grow the image so the reserved area is actually present before reading
        ## it. mkfs pads the image out to image_size, but a caller can hand us a
        ## bare superblock, and the area then starts past the end of the buffer.
        ## bytes_get() answers an out-of-range index with nil rather than
        ## failing, so that surfaced much later as "number + nil" from inside
        ## read_inode_entries_from_area() with nothing pointing at the real
        ## cause. A short image should read as an empty reserved area.
        self._ensure_image_size(area_start + area_size)

        var use_tree = self.itable.is_readable()
        var named_entries: Array = []
        var inline_entries: Array = []
        if use_tree:
            let tree_entries = self.itable.scan()
            ## A readable root with no entries means the index was damaged after
            ## all -- a node with the right magic is always the result of at least
            ## one insert, so an empty walk is not a legitimate state. Fall back
            ## to the area rather than coming up with no inodes at all.
            if len(tree_entries) == 0:
                print("SageFS: inode tree at block " + str(self.itable.root_block()) +
                      " is readable but empty; falling back to the legacy inode area.")
                use_tree = false
            else:
                var ti = 0
                while ti < len(tree_entries):
                    let te = tree_entries[ti]
                    push(inline_entries, te)
                    push(named_entries, te)
                    ti = ti + 1
        else:
            if self.itable.root_block() != 0:
                print("SageFS: inode tree root at block " + str(self.itable.root_block()) +
                      " does not hold a B-tree node; inode metadata is damaged.")
            if area_size > 0:
                let legacy_entries = imgio.read_inode_entries_from_area(self.image_buf, area_start, area_size)
                var li = 0
                while li < len(legacy_entries):
                    let le = legacy_entries[li]
                    ## Name-carrying entries are directory records rather than
                    ## inode metadata; the two passes below kept them apart, and
                    ## the tree only ever stores the nameless ones.
                    if len(le["name"]) == 0:
                        push(inline_entries, le)
                    else:
                        push(named_entries, le)
                    li = li + 1
                ## Everything read out of the area has to be rewritten into the
                ## tree, so mark the whole in-memory set dirty rather than relying
                ## on the loader below to have noted each one. A partial migration
                ## would leave a volume whose superblock advertises a tree that is
                ## missing inodes, with nothing to indicate which.
                self.inode_area_migration = true
                self.inode.mark_all_dirty()

        var i = 0
        while i < len(inline_entries):
            let le = inline_entries[i]
            let l_name: String = le["name"]
            let l_ino: Int = le["ino"]
            let l_mode: Int = le["mode"]
            let l_size: Int = le["size"]
            let l_data: String = le["data"]
            let l_flags: Int = le["flags"]
            if len(l_name) == 0:
                let target = self.inode.get_inode(l_ino)
                if target == nil:
                    self._ensure_stub_inode(l_ino, l_mode, l_data, l_size, l_flags)
                else:
                    ## Loading persisted state is not a modification, so the inode
                    ## is deliberately left clean. Marking it dirty here made every
                    ## inode in the table dirty on every mount, which defeated the
                    ## whole point of the tree: unmount has to write only what
                    ## changed, and with the whole table dirty it wrote the whole
                    ## table -- exactly what the fixed area always did. The area
                    ## path gets its dirty set separately, via mark_all_dirty().
                    ## Load the payload and the feature bits from disk together.
                    ##
                    ## Not with set_inline_data(): that sets the inline-data bit
                    ## unconditionally and assigns size = len(data), which is the
                    ## hex length -- twice the truth. A spilled directory has an
                    ## *empty* payload, and calling set_inline_data("") on it marked
                    ## the inode inline, so is_inline() was true, read_inode_data
                    ## took the inline branch, returned nothing, and never consulted
                    ## the extents that were sitting there intact. The listing came
                    ## back as just "." and ".." after a remount.
                    ##
                    ## So the disk flags are authoritative and the inline bit is
                    ## derived from whether a payload is actually present -- which
                    ## is exactly the invariant the writer maintains, so the two
                    ## agree. Any other bit (compressed, encrypted, dentry) comes
                    ## straight off disk.
                    target.inline_data = l_data
                    target.flags = l_flags
                    if len(l_data) > 0:
                        target.set_flag(inode_module.INODE_FLAG_INLINE_DATA)
                    else:
                        target.clear_flag(inode_module.INODE_FLAG_INLINE_DATA)
                    target.size = l_size
            i = i + 1

        i = 0
        while i < len(named_entries):
            let le = named_entries[i]
            let l_name: String = le["name"]
            let l_ino: Int = le["ino"]
            let l_mode: Int = le["mode"]
            let l_size: Int = le["size"]
            let l_data: String = le["data"]
            if len(l_name) > 0:
                if self.dir.lookup(l_name) == -1:
                    self.dir.add_entry(l_name, l_ino, dir_module.DT_REG)
                if self.inode.get_inode(l_ino) == nil:
                    self._ensure_stub_inode(l_ino, l_mode, l_data, l_size)
            i = i + 1

        let root_inode = self.inode.get_inode(ROOT_INO)
        ## Not gated on inline data.
        ##
        ## _get_dir() answers the root from the cached self.dir, so this is what
        ## populates it after a mount. The old gate skipped any root whose listing
        ## was not inline -- which is every root that spilled -- leaving self.dir
        ## at its default of "." and "..". The root then listed two entries and
        ## every subsequent create went into a manager that was never the one on
        ## disk. The stored listing was intact and read_inode_data() returned it
        ## correctly; nothing here ever asked.
        if root_inode != nil:
            let loaded_dir = self._decode_dir_data(root_inode.ino)
            let dir_entries = loaded_dir.read_dir()
            for de in dir_entries:
                if self.dir.lookup(de.name) == -1:
                    let ftype: Int = dir_module.DT_DIR
                    if de.file_type == dir_module.DT_REG or de.file_type == dir_module.DT_DIR:
                        ftype = de.file_type
                    self.dir.add_entry(de.name, de.ino, ftype)

        ## A volume from the legacy area format keeps directory names in the
        ## area's named records rather than in the directory inode's payload. The
        ## migration below copies inode metadata into the tree, and the area is
        ## never read again once the tree exists -- so without this the root's
        ## listing was left behind and a mount/unmount cycle with no changes lost
        ## every name in it.
        if self.inode_area_migration and self.dir != nil:
            self._save_dir(ROOT_INO, self.dir)

        ## Rebuild link counts from the directory tree.
        self._recompute_link_counts()
        self._rebuild_dedup_refcounts()

        ## Everything now in memory came off stable storage, so nothing is dirty.
        ##
        ## The in-memory table starts empty on every mount, so the loader has to
        ## create an inode for each entry it reads -- through _ensure_stub_inode,
        ## which correctly marks what it creates as dirty. But reading the table
        ## is not modifying it, and leaving the whole table dirty meant unmount
        ## rewrote every inode on every mount: the one property the inode table
        ## exists to provide. Migration does not depend on this -- it writes the
        ## full in-memory set, not the dirty set, and sets its own flag above.
        self.inode.checkpoint()

        self.mounted = true
        self.ino_path_cache = {}
        self.cache_ino_path(ROOT_INO, "/")
        ## Inode content cache, keyed by inode number.
        ##
        ## read_inode_data() used to borrow CacheManager.get_node()/put_node(),
        ## which is a *block address* cache -- so file content was filed under an
        ## inode number in the same map that invalidate_node() treats as block
        ## addresses. Worse, nothing ever invalidated it, so a read after a write
        ## returned the content from before that write. Verified: rewriting a file
        ## and reading it back still returned the original bytes.
        ##
        ## Keeping it separate removes the stale read and the conflated key space.
        ## Every path that changes an inode's content must call
        ## _invalidate_content(). The map is created on the first read: a
        ## write-only stream never needs it, and allocating it up front put a
        ## dictionary probe in the invalidation path of every 4 KiB write.
        self.content_cache = nil
        ## Block cache: verified block content, invalidated by _write_block().
        ## 512 blocks is 2 MiB, enough for the metadata nodes a traversal touches
        ## and the data blocks of a small working set.
        self.block_cache = {}
        return true

    ## ino_path_cache — reverse map ino → cached path for FUSE operations

    proc cache_ino_path(self, ino: Int, path: String):
        self.ino_path_cache[str(ino)] = path

    proc resolve_ino(self, ino: Int) -> String:
        let key: String = str(ino)
        if dict_has(self.ino_path_cache, key):
            return self.ino_path_cache[key]
        return ""

    proc _ensure_stub_inode(self, ino: Int, mode: Int, inline_data: String, size: Int, flags: Int = 0):
        if self.inode.get_inode(ino) != nil:
            return
        let nid: Int = self.inode.nat_table.allocate_nid()
        let stub = inode_module.SageFSInode(ino, nid, mode)
        stub.uid = 0
        stub.gid = 0
        let S_IFDIR_VAL: Int = 0x4000
        let S_IFMT_VAL: Int = 0xF000
        if (mode & S_IFMT_VAL) == S_IFDIR_VAL:
            stub.nlink = 2
            stub.set_flag(inode_module.INODE_FLAG_INLINE_DENTRY)
        ## Same reasoning as the non-stub path: assign the payload and the flags
        ## together, and derive the inline bit from whether a payload is present,
        ## rather than letting set_inline_data() set it for an empty payload.
        stub.inline_data = inline_data
        stub.flags = flags
        if len(inline_data) > 0:
            stub.set_flag(inode_module.INODE_FLAG_INLINE_DATA)
        else:
            stub.clear_flag(inode_module.INODE_FLAG_INLINE_DATA)
        ## Size must be restored whether or not there is inline data. A
        ## block-mapped file has an empty inline payload and a non-zero size, so
        ## gating this on the payload left every such file reporting size 0
        ## after a remount even though the correct size was sitting in the
        ## inode-entry area on disk.
        stub.size = size
        self.inode.inodes[ino] = stub
        self.inode.dirty_inodes[ino] = true
        ## Keep the allocator ahead of the inode we just restored.
        self.inode.note_inode(ino)

    proc _recompute_link_counts(self):
        ## Recompute every inode's nlink from the directory tree.
        ##
        ## nlink is not on disk. The on-disk inode entry is a 16-byte header of
        ## ino/mode/size/name_len/data_len followed by the name and the payload,
        ## so there is nowhere to store a link count -- write_inode_entry_at()
        ## takes no nlink argument and the reader has nothing to restore it from.
        ## A remount therefore reset every count to whatever the loader defaults
        ## to, and a directory's count never came back.
        ##
        ## Rather than widen the entry format for a value that is entirely
        ## derivable, mount() recomputes it: a file's count is the number of
        ## directory entries naming it, and a directory's is 2 ("." plus its
        ## parent's entry) plus its subdirectory count. This is the same rule
        ## fsck checks, so the two agree by construction rather than by luck.
        let refs: Dict[String, Int] = {}
        let subdirs: Dict[String, Int] = {}
        let visited: Dict[String, Bool] = {}
        self._walk_link_counts(ROOT_INO, refs, subdirs, visited)

        let all_inos: Array = self.inode.list_inodes()
        for ino in all_inos:
            let inode_obj = self.inode.get_inode(ino)
            if inode_obj == nil:
                continue
            var want: Int = 0
            let ino_key: String = str(ino)
            if inode_obj.is_dir():
                want = 2
                if dict_has(subdirs, ino_key):
                    want = want + subdirs[ino_key]
            elif dict_has(refs, ino_key):
                want = refs[ino_key]
            if inode_obj.nlink != want:
                inode_obj.nlink = want
                ## Deliberately not marked dirty. A link count is derived from
                ## the directory tree, and the on-disk inode entry has no field
                ## for it -- encode_inode_entry() stores ino, mode, size and data
                ## and nothing else. So there is no nlink on disk to bring up to
                ## date, and writing the inode because the derived value changed
                ## would dirty every inode on every mount: recomputation always
                ## differs from the default a freshly loaded inode carries, so
                ## the whole table looked modified and unmount rewrote all of it.
                ## That is precisely the cost the inode table exists to remove.

    proc _walk_link_counts(self, ino: Int, refs: Dict[String, Int], subdirs: Dict[String, Int],
                           visited: Dict[String, Bool]):
        let ino_key: String = str(ino)
        if dict_has(visited, ino_key):
            return
        visited[ino_key] = true
        subdirs[ino_key] = 0
        let inode_obj = self.inode.get_inode(ino)
        if inode_obj == nil or not inode_obj.is_dir():
            return
        ## Through the VFS, not the inode manager: a directory that spilled to
        ## blocks has no inline payload, and reading only that made every entry
        ## in it look unreferenced, so mount recomputed their link counts to 0.
        ##
        ## The root is a special case on a volume that predates the inode tree:
        ## its listing lives in the legacy area's named records rather than in
        ## its own payload, and the loader has already merged those into
        ## self.dir. Reading the payload alone there yields nothing, which made
        ## every restored inode look unreferenced -- and with deletions reaped at
        ## unmount, an inode with no other links was then deleted outright.
        var children: Array = []
        if ino == ROOT_INO and self.dir != nil:
            children = self.dir.read_dir()
        else:
            children = self.read_dir_entries(ino)
        for entry in children:
            let entry_key: String = str(entry.ino)
            if dict_has(refs, entry_key):
                refs[entry_key] = refs[entry_key] + 1
            else:
                refs[entry_key] = 1
            if entry.file_type == dir_module.DT_DIR:
                subdirs[ino_key] = subdirs[ino_key] + 1
            self._walk_link_counts(entry.ino, refs, subdirs, visited)

    proc _persist_all(self):
        ## Directory payloads live in their inodes, so fold the deferred
        ## listings into those inodes before the tree walk below reads them.
        self._flush_dirty_dirs()
        ## Write dirty inode metadata into the inode B+ tree (format v1.5).
        ##
        ## This replaces the fixed-area writer, which packed every inode's
        ## metadata as hex text into 32 KiB of reserved blocks and dropped
        ## whatever did not fit -- reporting how many it dropped on stdout, which
        ## is not something a filesystem should do silently or at all. The ceiling
        ## was architectural rather than a matter of tuning: it could not be
        ## raised without another on-disk format change, and a volume with
        ## metadata past 32 KiB simply could not be represented.
        ##
        ## Only dirty inodes are written, which is what makes the tree worth
        ## having: mount does not have to rewrite the whole table to change one
        ## file, so unmount cost tracks what changed rather than how much exists.
        if self.itable == nil:
            return
        ## Migrating from the area: the tree has to end up holding every inode, not
        ## just the ones that happen to be dirty, or the next mount reads a
        ## complete-looking tree that is quietly missing the rest.
        let full_set = self.inode_area_migration
        let candidates = self.inode.list_inodes()

        ## Inodes that exist in memory right now. Used to find tree entries whose
        ## inode has been deleted.
        ##
        ## Deletions have to be found by diffing, not by iterating the in-memory
        ## set: a deleted inode is *absent* from list_inodes(), so a loop over it
        ## never visits the number and the stale entry stays in the tree. The area
        ## writer did not have this problem only because it rewrote the whole
        ## area and zeroed the remainder, so absence was implicit.
        let live: Dict = {}
        for ino in candidates:
            live[str(ino)] = true

        var removed = 0
        if not full_set:
            ## Read the tree's keys and drop any that no longer have an inode.
            ## A scan, not a write, so it costs far less than the fixed area
            ## writer did -- but it is still O(inodes) at unmount, and the honest
            ## way to avoid even that is for the deletion paths to remove from the
            ## table as they unlink, which is not wired up yet.
            let existing = self.itable.scan()
            for e in existing:
                let eino: Int = e["ino"]
                if not dict_has(live, str(eino)):
                    self.itable.remove(eino)
                    removed = removed + 1

        ## What to write. Normally only the dirty set, which is the whole reason
        ## the tree is worth having: the fixed area had to rewrite every inode on
        ## every unmount because there was nowhere else to put them. During a
        ## migration from the area the set has to be the whole table, since the
        ## tree starts empty and a partial copy would look like a complete one.
        ##
        ## Both lists are inode objects. list_inodes() returns inode *numbers*,
        ## so a migration cannot reuse it directly -- doing so fed integers into a
        ## loop that calls get_inline_data() on each element.
        let to_write: Array = self.inode.get_dirty_inodes()
        if full_set:
            to_write = []
            for ino in candidates:
                let obj = self.inode.get_inode(ino)
                if obj != nil:
                    push(to_write, obj)

        ## The inode tree is written as one journaled transaction: each block's
        ## redo image reaches the journal before the block is applied.
        ##
        ## This is the write the journal exists for. The tree is where metadata
        ## lives and it was rewritten block by block with nothing staged, so a
        ## crash part-way left a root pointing at half-updated nodes -- and the
        ## next mount read that as authoritative, the unreached inodes simply
        ## gone, with no record that they had ever existed.
        var written = 0
        ## Only open a transaction when there is something to record.
        ##
        ## sync() rewrites the region from its start with whatever this mount
        ## staged, so committing an empty transaction replaces the previous
        ## commit's redo images with a bare COMMIT and nothing to replay. A mount
        ## that changes nothing -- the common case, and the one that happens
        ## between a crash and the repair -- would then throw away the redo set
        ## that could have restored the previous commit's tree. Leaving the
        ## journal alone keeps it.
        let have_work = len(to_write) > 0 or removed > 0
        let journalled = have_work and self.txmgr != nil and self.journal != nil and self.journal.enabled()
        if journalled:
            self.txmgr.begin()
            self.journal_stage = true
        for inode_obj in to_write:
            if inode_obj == nil:
                continue
            self.itable.put(inode_obj.ino, inode_obj.mode, inode_obj.size, "",
                            inode_obj.get_inline_data(), inode_obj.flags)
            written = written + 1
        if journalled:
            self.journal_stage = false
            if not self.txmgr.commit():
                ## The journal could not hold this transaction -- a tree larger
                ## than the 32-block region. Unmount must not die here: writing
                ## without journalling is the state this volume has been in all
                ## along, self-consistent and merely not crash-safe. Say so,
                ## because that is a real loss of a guarantee.
                print("SageFS: inode tree too large for the journal region; wrote it " +
                      "without crash protection.")
                self.journal.reset()
                for inode_obj in to_write:
                    if inode_obj == nil:
                        continue
                    self.itable.put(inode_obj.ino, inode_obj.mode, inode_obj.size, "",
                                    inode_obj.get_inline_data(), inode_obj.flags)
        if full_set:
            self.inode_area_migration = false
        self.inode.checkpoint()
        self.inode_entries_written = written
        self.inodes_removed = removed

    ## -----------------------------------------------------------------
    ## Snapshots
    ## -----------------------------------------------------------------

    ## Per-inode manifest a snapshot diff compares against: size, mode and a
    ## CRC32C of the file's decoded content. Reading every file makes snapshot
    ## creation O(bytes on disk); that is the price of a content-sensitive diff
    ## because the persisted inode entries do not carry timestamps.
    proc _snapshot_manifest(self) -> Dict:
        var manifest: Dict = {}
        if self.inode == nil:
            return manifest
        for ino in self.inode.list_inodes():
            let obj = self.inode.get_inode(ino)
            if obj == nil:
                continue
            var crc: Int = 0
            let data: Bytes = self.read_inode_data(ino)
            if bytes_len(data) > 0:
                crc = checksum.crc32c(data)
            manifest[str(ino)] = str(obj.size) + ":" + str(obj.mode) + ":" + str(crc)
        return manifest

    proc _save_snapshot_manifest(self):
        if self.snapshot == nil:
            return
        ## Nothing to persist until a snapshot has been taken or records were
        ## loaded from disk; an ordinary mount should not write the slot.
        if not self.snapshot_loaded and not self.snapshot.has_snapshots():
            return
        let bs = self._init_block_size()
        let ssa_start = self.sb.ssa_start_blk
        let region = self.sb.main_start_blk - ssa_start
        let wrote = self.snapshot.save(self.image_buf, ssa_start, region, bs, self.image_path)
        if wrote == 0 and self.snapshot.has_snapshots() and not self.snapshot_save_warned:
            self.snapshot_save_warned = true
            print("SageFS: snapshot records do not fit the reserved area; " +
                  "they exist only for this mount.")

    proc create_snapshot_at(self, name: String, when: Int) -> Bool:
        if self.snapshot == nil or name == "":
            return false
        ## Flush dirty inode metadata first: the recorded root has to describe
        ## the tree as it is now, not as it was at the last unmount.
        if self.extent != nil:
            self.extent.flush()
        self._persist_all()
        var inode_root: Int = 0
        if self.itable != nil:
            inode_root = self.itable.root_block()
        var extent_root: Int = 0
        if self.extent != nil and self.extent.btree != nil:
            extent_root = self.extent.btree.root_block
        let manifest = self._snapshot_manifest()
        self.snapshot.ensure_subvolume(self.snapshot_subvolume_name, inode_root, inode_root, extent_root)
        let snap = self.snapshot.create_snapshot_full(self.snapshot_subvolume_name, name, when,
                                                      inode_root, extent_root, manifest)
        if snap == nil:
            return false
        self._save_snapshot_manifest()
        ## Advance both trees past the roots just recorded. A tree engine only
        ## copies a node whose generation differs from its current one, and the
        ## current generation is fixed for the mount. Without this the next write
        ## in this session would modify the very nodes the snapshot points at in
        ## place, and the snapshot would read the new bytes.
        self._advance_snapshot_epochs()
        ## Snapshot data blocks are shared with the live extent map but are not
        ## named by any live inode. Count them so the next write copies instead of
        ## modifying the snapshot's view.
        self._rebuild_refcounts_exact()
        return true

    proc create_snapshot(self, name: String) -> Bool:
        return self.create_snapshot_at(name, clock())

    ## Move both CoW trees to a fresh generation after a snapshot has captured
    ## their roots. The inode table tracks its own lazy bump, so it needs the
    ## explicit advance rather than writing the field directly.
    proc _advance_snapshot_epochs(self):
        if self.extent != nil and self.extent.btree != nil:
            let next_gen: Int = self.extent.btree.current_generation + 1
            self.extent.btree.current_generation = next_gen
        if self.itable != nil:
            self.itable.advance_generation()

    proc list_snapshots(self) -> Array:
        if self.snapshot == nil:
            return []
        return self.snapshot.list_snapshots(self.snapshot_subvolume_name)

    proc delete_snapshot(self, name: String) -> Bool:
        if self.snapshot == nil:
            return false
        let ok = self.snapshot.delete_snapshot(self.snapshot_subvolume_name, name)
        if ok:
            self._save_snapshot_manifest()
            ## Rotation may have dropped several snapshots inside the engine, so
            ## recompute instead of decrementing this one snapshot's references.
            self._rebuild_refcounts_exact()
        return ok

    proc diff_snapshots(self, snap1: String, snap2: String) -> Dict:
        if self.snapshot == nil:
            return {}
        return self.snapshot.diff_snapshots(self.snapshot_subvolume_name, snap1, snap2)

    ## Open a read-only view rooted at a snapshot's inode and extent trees.
    ## Returns nil when the snapshot is missing or its recorded roots cannot be
    ## read (a record from the pre-manifest engine).
    proc snapshot_reader(self, name: String):
        if self.snapshot == nil or not self.mounted:
            return nil
        let subvol = self.snapshot.get_subvolume(self.snapshot_subvolume_name)
        if subvol == nil:
            return nil
        let snap = subvol.get_snapshot(name)
        if snap == nil:
            return nil
        let reader = snap_module.SnapshotReader(self, snap)
        if not reader.valid:
            return nil
        return reader

    proc snapshot_count(self) -> Int:
        if self.snapshot == nil:
            return 0
        return self.snapshot.snapshot_count()

    ## Delete inodes whose last link is gone and which nothing has open.
    ##
    ## unlink() does this immediately unless a descriptor is open, because a
    ## descriptor needs the inode to survive. Once the descriptor is closed --
    ## or the process exits without closing it -- nothing will ever revisit the
    ## inode, and left alone it stays in the table with its blocks allocated
    ## forever. Unmount is the last point at which that can be noticed.
    proc _reap_unlinked(self):
        if self.inode == nil:
            return
        var doomed: Array = []
        for ino in self.inode.list_inodes():
            let obj = self.inode.get_inode(ino)
            if obj == nil or obj.is_dir() or obj.nlink > 0:
                continue
            if self._inode_is_open(ino):
                continue
            push(doomed, ino)
        for ino in doomed:
            if self.extent != nil:
                let candidates: Dict = self._block_set_in(ino, 0, 0x7FFFFFFF)
                if len(dict_keys(candidates)) > 0:
                    self.extent._delete_extents(ino)
                    let keep: Dict = self._block_set_excluding(ino)
                    self._free_unused(candidates, keep)
            self.inode.delete_inode(ino)

    ## _flush_metadata — Flush data and metadata into the image window.
    ##
    ## This is the part unmount and fsync share. It deliberately does not write
    ## the window back to the backing file or fsync it: unmount wants the same
    ## sequence, and fsync has to be able to report a failure before claiming
    ## the data is durable. `reap` is false for fsync because a mounted volume
    ## may still gain a link to an unlinked inode through an open descriptor.
    proc _flush_metadata(self, reap: Bool = false) -> Bool:
        if self.sb == nil:
            return false
        self._flush_pending_data()
        if self.extent != nil:
            self.extent.flush()
        if reap:
            self._reap_unlinked()
        self._persist_all()
        if self.sb.image_size <= 0:
            self.sb.image_size = bytes_len(self.image_buf)

        ## Record where the extent tree lives, so the next mount can find it.
        ## Done before serialize() below, since that is what lands on disk.
        if self.extent != nil and self.extent.btree != nil:
            self.sb.extent_root_blk = self.extent.btree.root_block
            self.sb.extent_generation = self.extent.btree.current_generation

        ## Same for the inode tree, which has its own root and generation and is
        ## written independently of the extent map.
        ##
        ## A volume that has an inode tree is a v1.5 volume, so the version is
        ## recorded as one. It has to be written here rather than left at whatever
        ## was read: deserialize gates the root fields on version_minor >= 5, so a
        ## volume migrated from the area but still stamped 1.4 would have its root
        ## zeroed again on the next mount, hiding the tree it had just built and
        ## sending it back to the area -- which by then no longer holds the file
        ## that had been migrated out of it.
        if self.itable != nil:
            self.itable.save_root(self.sb)
            if self.itable.root_block() != 0:
                self.sb.version_minor = superblock.SAGEFS_VERSION_MINOR

        ## Write the segment validity bitmap back out, after all allocation has
        ## finished. The next mount reads it in mount() and will not hand these
        ## blocks to anything else. A bitmap that cannot be written leaves the
        ## previous one in place, which is stale rather than correct -- so say so
        ## rather than failing over it.
        if self.sit_loaded and self.segment != nil:
            let bs_u = self._init_block_size()
            let sit_written = self.segment.save_sit(self.image_buf, self.sb.sit_start_blk, bs_u, self.image_path)
            if sit_written == 0:
                print("SageFS: segment validity table could not be written; the next mount may " +
                      "reuse blocks this session allocated.")

            ## Segment types go next to the validity bitmap. They are what lets
            ## the next mount tell a node segment from a data segment; without
            ## them GC would relocate tree nodes and fsck would report them as
            ## orphaned blocks.
            if self.sb.has_feature(superblock.FEATURE_SEGMENT_META) and self.seg_meta_known:
                let ssa_start_meta = self.sb.ssa_start_blk
                let ssa_region_meta = self.sb.main_start_blk - ssa_start_meta
                let meta_written = self.segment.save_seg_meta(self.image_buf, ssa_start_meta,
                                                              ssa_region_meta, bs_u,
                                                              self.image_path)
                if meta_written == 0:
                    print("SageFS: segment type table could not be written; the next mount " +
                          "will refuse to relocate segments or check for orphaned blocks.")

        self._save_snapshot_manifest()

        let sb_bytes = self.sb.serialize()
        let bs = self._init_block_size()
        var i = 0
        while i < bytes_len(sb_bytes) and i < bs:
            bytes_set(self.image_buf, i, bytes_get(sb_bytes, i))
            i = i + 1
        ## Stamp the mirror as well. Primary first, then the mirror: a crash
        ## between the two leaves the mirror holding the *previous* complete
        ## superblock, which is still mountable, whereas the other order would
        ## leave the mirror holding a half-written one and the primary intact --
        ## also fine, but then the primary is the one that can be torn by the very
        ## next crash and the mirror is stale. Writing primary first keeps the
        ## mirror one commit behind, which is what a mirror is for.
        ##
        ## This used to write only block 0 while the README claimed dual
        ## mirroring, so a crash during the superblock write -- the one write that
        ## decides where everything else lives -- left nothing to fall back to.
        let mirror_off: Int = superblock.SUPERBLOCK_MIRROR_BLK * bs
        i = 0
        while i < bytes_len(sb_bytes) and i < bs:
            bytes_set(self.image_buf, mirror_off + i, bytes_get(sb_bytes, i))
            i = i + 1
        ## Region entries live outside the metadata window and are cached in
        ## memory; this is where that cache reaches the image window.
        if self.csum_region_cache != nil:
            self.csum_region_cache.flush()
        return true

    ## _flush_image — Write the image window and fsync the backing file.
    proc _flush_image(self) -> Bool:
        ## write_image() truncates to the length it is given, which with a bounded
        ## window would delete every data block past the metadata region on every
        ## unmount. write_at() leaves the file length alone.
        if not imgio._is_block_device(self.image_path):
            let put: Int = self._write_file_at(0, self.image_buf)
            if put != bytes_len(self.image_buf):
                return false
        else:
            if not imgio.write_image(self.image_path, self.image_buf):
                return false

        var fd: Int = self._image_file_fd()
        if fd < 0:
            ## Block devices have no persistent ranged descriptor in the VFS.
            ## fsync still needs an fd open for writing on some kernels, so open
            ## one just for the flush and close it again.
            fd = fileio.open_rdw(self.image_path)
            if fd < 0:
                return false
            let ok: Bool = fileio.fsync(fd)
            fileio.close(fd)
            return ok
        return fileio.fsync(fd)

    ## sync — Flush deferred data, metadata and the backing store.
    proc sync(self) -> Bool:
        if not self.mounted:
            return false
        if not self._flush_metadata(false):
            return false
        return self._flush_image()

    ## fsync — Flush one open descriptor's filesystem state.
    ##
    ## SageFS commits metadata at filesystem granularity, so fsync(fd) is the
    ## same durability operation as sync(); the descriptor is still validated so
    ## a closed fd cannot claim success.
    proc fsync(self, fd: Int) -> Bool:
        if fd < 0 or fd >= len(self.fds) or self.fds[fd] == nil:
            return false
        return self.sync()

    proc unmount(self) -> Bool:
        if not self.mounted:
            return false
        var ok: Bool = self._flush_metadata(true)
        self.mounted = false
        self.fds = []
        self.next_fd = 0
        if ok:
            ok = self._flush_image()
        self._close_image_fd()
        return ok

    proc _bytes_to_hex(self, buf: Bytes) -> String:
        let n = bytes_len(buf)
        let out = bytes(n * 2)
        let hex_chars: String = "0123456789abcdef"
        var i = 0
        while i < n:
            let b: Int = bytes_get(buf, i)
            bytes_set(out, i * 2, ord(hex_chars[(b >> 4) & 0xF]))
            bytes_set(out, i * 2 + 1, ord(hex_chars[b & 0xF]))
            i = i + 1
        return bytes_to_string(out)

    proc _hex_to_bytes(self, hex: String) -> Bytes:
        let result: Bytes = bytes()
        var i: Int = 0
        let hlen: Int = len(hex)
        while i + 1 < hlen:
            var hi: Int = 0
            var lo: Int = 0
            let c1: Int = ord(hex[i])
            if c1 >= 48 and c1 <= 57:
                hi = c1 - 48
            elif c1 >= 97 and c1 <= 102:
                hi = c1 - 97 + 10
            let c2: Int = ord(hex[i + 1])
            if c2 >= 48 and c2 <= 57:
                lo = c2 - 48
            elif c2 >= 97 and c2 <= 102:
                lo = c2 - 97 + 10
            bytes_push(result, (hi << 4) | lo)
            i = i + 2
        return result

    proc _decode_dir_data(self, ino: Int) -> Any:
        ## Decoding now lives in DirManager.deserialize(), next to the format
        ## definition, rather than being inlined here. This loop also used to
        ## guard with `off + 8 <= bytes_len` against a 7-byte header, so it
        ## silently dropped a final zero-name entry instead of reporting damage.
        ## Through read_inode_data(), which knows both storage classes. Reading
        ## get_inline_data() directly worked only while every directory fitted in
        ## its inode; once one spilled, its listing came back empty and the whole
        ## directory appeared to vanish.
        let dir_mgr = dir_module.DirManager()
        dir_mgr.deserialize(self.read_inode_data(ino))
        return dir_mgr

    proc _get_dir(self, ino: Int) -> Any:
        if ino == ROOT_INO:
            return self.dir
        let key: String = str(ino)
        if dict_has(self.dir_cache, key):
            return self.dir_cache[key]
        let inode_obj = self.inode.get_inode(ino)
        if inode_obj == nil:
            return nil
        if not inode_obj.is_dir():
            return nil
        let decoded = self._decode_dir_data(inode_obj.ino)
        self.dir_cache[key] = decoded
        return decoded

    proc _dir_has_room(self, parent_ino: Int, name: String) -> Bool:
        ## Whether one more entry of this size can still be recorded in a directory.
        ##
        ## A directory is stored as one hex blob in its own inode, capped by
        ## INLINE_DATA_MAX, and _save_dir() cannot record anything past that --
        ## set_inline_data() refuses and changes nothing, so the directory stops
        ## being saved altogether. That made this a lie: create_file() would
        ## accept the 95th name, hand back a working descriptor, write to it, and
        ## then lose the name on unmount, leaving a file in the inode table that
        ## nothing could reach.
        ##
        ## Checking before the entry is added turns that into an early, visible
        ## refusal. It does not lift the ceiling -- directory entries need their
        ## own index for that -- but a caller that is told "no" still has its
        ## file, whereas one that is told "yes" and loses the name does not.
        let parent_dir = self._get_dir(parent_ino)
        if parent_dir == nil:
            return false
        ## Same 2-byte header and per-entry encoding _save_dir() writes:
        ## 4 bytes of ino, 2 of name length, 1 of file type, then the name.
        ## count() avoids materialising the whole listing for every create;
        ## read_dir() allocated one array entry per existing file each time.
        let need = 2 + parent_dir.count() * (7 + len(name)) + 2
        let hex_len = 2 * need
        if hex_len <= inode_module.INLINE_DATA_MAX:
            return true
        ## Spilling: the listing lives in blocks, so the entry has to land inside
        ## the final one. Refuse rather than silently truncate.
        let bs = self._init_block_size()
        var existing: Int = 0
        if self.extent != nil:
            let existing_extents: Array = self.extent._collect_extents(parent_ino)
            if len(existing_extents) > 0:
                existing = existing_extents[len(existing_extents) - 1].end_offset()
        let grown: Int = existing + need + 2
        return grown <= ((grown + bs - 1) / bs) * bs

    proc _save_dir(self, ino: Int, dir_mgr: Any):
        ## Keep the live listing in memory and mark it for encoding at the next
        ## persistence point (unmount, FUSE flush, or snapshot). The inode tree
        ## is not written until then either, so encoding on every create only
        ## produced work that the next create immediately redid.
        let key: String = str(ino)
        self.dir_cache[key] = dir_mgr
        self.dirty_dirs[key] = true
        self.inode.update_inode(ino)

    proc _flush_dirty_dirs(self):
        if len(dict_keys(self.dirty_dirs)) == 0:
            return
        let keys = dict_keys(self.dirty_dirs)
        self.dirty_dirs = {}
        for key in keys:
            if dict_has(self.dir_cache, key):
                self._write_dir(int(key), self.dir_cache[key])

    proc _write_dir(self, ino: Int, dir_mgr: Any):
        let inode_obj = self.inode.get_inode(ino)
        if inode_obj == nil:
            return
        let entries = dir_mgr.read_dir()
        let data_bytes = bytes()
        let entry_count = len(entries)
        bytes_push(data_bytes, entry_count & 0xFF)
        bytes_push(data_bytes, (entry_count >> 8) & 0xFF)
        for entry in entries:
            let name_bytes = bytes(entry.name)
            let name_len = bytes_len(name_bytes)
            bytes_push(data_bytes, entry.ino & 0xFF)
            bytes_push(data_bytes, (entry.ino >> 8) & 0xFF)
            bytes_push(data_bytes, (entry.ino >> 16) & 0xFF)
            bytes_push(data_bytes, (entry.ino >> 24) & 0xFF)
            bytes_push(data_bytes, name_len & 0xFF)
            bytes_push(data_bytes, (name_len >> 8) & 0xFF)
            bytes_push(data_bytes, entry.file_type & 0xFF)
            bytes_extend(data_bytes, name_bytes)
        let hex_data: String = self._bytes_to_hex(data_bytes)
        ## A directory that no longer fits inline must not be dropped in silence.
        ##
        ## set_inline_data() refuses anything over INLINE_DATA_MAX (3400) and
        ## returns false having changed nothing, so the inode kept whatever it
        ## already had and the directory stopped being recorded at all. The
        ## inodes were still written to the inode table, so the files existed and
        ## were unreachable by name: a "fileNNN.txt" entry costs 36 hex
        ## characters, so 3400 / 36 puts the ceiling at 94 entries in one
        ## directory. Anything past that was accepted, handed a file descriptor,
        ## and then lost on unmount with no error anywhere.
        ## A directory that outgrew its inode spills to blocks, the way a file does.
        ## A directory is content that happens to be interpreted as a listing, and
        ## read_inode_data() already knows both storage classes.
        ##
        ## Before this the listing was dropped: the inodes were still written to
        ## the table, so the files existed and were unreachable by name. That is
        ## what capped a directory at about 94 entries, and it is why a directory
        ## needed its own index to stop scaling at a fixed size.
        var spilled: Bool = false
        if not inode_obj.set_inline_data(hex_data):
            self._invalidate_content(ino)
            spilled = self._migrate_inline_to_blocks(ino, inode_obj, self._hex_to_bytes(hex_data))
            if not self.dir_overflow_reported:
                self.dir_overflow_reported = true
                if spilled:
                    print("SageFS: directory for inode " + str(ino) + " outgrew its inode (" +
                          str(len(hex_data)) + " > " + str(inode_module.INLINE_DATA_MAX) +
                          " chars of hex) and now spills to blocks.")
                else:
                    print("SageFS: directory for inode " + str(ino) + " could not be spilled to " +
                          "blocks. Its entries are NOT being saved, and files created in it will " +
                          "not survive a remount.")
        self.inode.update_inode(ino)
        ## No direct write to the image here.
        ##
        ## This used to write the entry at the fixed offset inode_entry_start_blk,
        ## ignoring `ino`, so every directory saved over the same first slot --
        ## and with no bounds check in write_inode_entry_at, a large listing would
        ## have run off the end of the reserved area. It was also redundant:
        ## set_inline_data() puts the listing on the inode, and _persist_all()
        ## writes every inode's inline data sequentially at unmount. Nested
        ## directories persisted correctly throughout, which is why removing the
        ## write changes no behaviour -- the stray write was being overwritten
        ## moments later regardless.

    proc split_path(self, path: String) -> Array[String]:
        var result: Array[String] = []
        var i: Int = 0
        var seg: String = ""
        while i < len(path):
            if path[i] == "/":
                if len(seg) > 0:
                    push(result, seg)
                    seg = ""
            else:
                seg = seg + path[i]
            i = i + 1
        if len(seg) > 0:
            push(result, seg)
        return result

    proc resolve_path(self, path: String) -> Int:
        if not self.mounted:
            return -1
        if path == "/" or path == "":
            return ROOT_INO
        let parts = self.split_path(path)
        var current_ino = ROOT_INO
        var current_dir = self.dir
        for part in parts:
            if current_dir == nil:
                return -1
            let entry_ino = current_dir.lookup(part)
            if entry_ino == -1:
                return -1
            current_ino = entry_ino
            let entry_inode = self.inode.get_inode(current_ino)
            if entry_inode != nil and entry_inode.is_dir():
                current_dir = self._get_dir(current_ino)
            else:
                current_dir = nil
        return current_ino

    proc _lookup_in_parent(self, path: String) -> Dict:
        let result = {}
        result["parent_ino"] = ROOT_INO
        result["name"] = path
        let parts = self.split_path(path)
        if len(parts) == 0:
            result["parent_ino"] = ROOT_INO
            result["name"] = ""
            return result
        let name = parts[len(parts) - 1]
        result["name"] = name
        if len(parts) == 1:
            result["parent_ino"] = ROOT_INO
        else:
            var parent_path = ""
            var i = 0
            while i < len(parts) - 1:
                parent_path = parent_path + "/" + parts[i]
                i = i + 1
            if parent_path == "":
                parent_path = "/"
            result["parent_ino"] = self.resolve_path(parent_path)
        return result

    proc open(self, path: String, flags: Int) -> Int:
        if not self.mounted:
            return -1
        let ino: Int = self.resolve_path(path)
        if ino == -1:
            if (flags & O_CREAT) != 0:
                return self.create_file(path, flags)
            return -1
        if self.next_fd >= MAX_FDS:
            return -1
        ## O_TRUNC is only honoured for a descriptor that may write.
        ##
        ## Linux ignores O_TRUNC on a read-only descriptor, and so should we.
        ## This is not a theoretical guard: a caller that references an O_*
        ## constant off an instance (`fs.O_RDONLY`) rather than off the module
        ## (`vfs.O_RDONLY`) ends up passing unusable flags, and those satisfied
        ## `(flags & O_TRUNC) != 0` while still looking read-only. That truncated
        ## a file to zero bytes on a read-only open, and _persist_all() then
        ## skipped the inode for having no size, so the file's entry was dropped
        ## from the superblock entirely. Requiring write access first means a
        ## read-only open can never destroy data.
        if (flags & O_TRUNC) != 0 and (flags & O_ACCMODE) != O_RDONLY:
            let inode_obj = self.inode.get_inode(ino)
            if inode_obj != nil:
                inode_obj.size = 0
                self.inode.update_inode(ino)
        ## O_APPEND positions at end-of-file.
        ##
        ## This was defined and never consulted: every descriptor started at pos 0
        ## regardless, so opening a file with O_APPEND and writing to it overwrote
        ## from the beginning and silently dropped everything past the end of what
        ## was written. The file came back the length of the last write, with a
        ## plausible-looking prefix. Appends are not a rare request, so this was
        ## reachable from ordinary use.
        var start_pos: Int = 0
        if (flags & O_APPEND) != 0:
            let append_inode = self.inode.get_inode(ino)
            if append_inode != nil:
                start_pos = append_inode.size
        ## Reuse a freed slot in place, or append.
        ##
        ## push() appends, so the descriptor index and `fd` only agree while the
        ## table never shrinks -- which is why close() used to leave next_fd
        ## climbing and let the array grow forever. Simply walking next_fd back
        ## would be worse: the descriptor would be appended at the end while `fd`
        ## named an earlier index, so every read and write through that fd would
        ## hit whatever was in the wrong slot. Reusing the slot by index keeps the
        ## two in step.
        let fd: Int = self.next_fd
        if fd < len(self.fds):
            self.fds[fd] = FileDescriptor(ino, flags, start_pos)
        else:
            push(self.fds, FileDescriptor(ino, flags, start_pos))
        self.next_fd = fd + 1
        return fd

    proc close(self, fd: Int) -> Bool:
        if fd < 0 or fd >= len(self.fds) or self.fds[fd] == nil:
            return false
        if self.extent != nil:
            self.extent.flush()
        ## Opportunistic background collection. There is no worker thread or
        ## idle loop, so "background" means "after a write stream has finished,
        ## not on the allocation failure path". Checking the threshold on every
        ## 4 KiB write cost a method call and a free-segment scan per block while
        ## the volume was well above the watermark; a descriptor close is the
        ## natural point to tick the collector instead. Allocation failure still
        ## runs foreground GC immediately.
        self._maybe_run_background_gc()
        self.fds[fd] = nil
        ## Return the freed slot to the allocator.
        ##
        ## Neither happened, and the descriptor table only ever grew. close()
        ## cleared the slot, but next_fd is a monotonically increasing counter that
        ## nothing ever decremented, so MAX_FDS was a budget of 256 *file creations
        ## per mount* rather than 256 concurrently open files. A session that
        ## created and closed 256 files in a row -- which any loop does, and which
        ## this suite's own directory tests do -- ended with a volume that would
        ## accept no further files, with no free slot to reuse.
        ##
        ## The refusal says nothing about descriptors. It arrives as -1 from
        ## create_file(), the same as a full directory or a full volume, so the
        ## cause was invisible from the call site and the only symptom was that
        ## SageFS stopped accepting files partway through a session.
        if fd < self.next_fd:
            self.next_fd = fd
        return true

    proc read(self, fd: Int, size: Int) -> Bytes:
        if fd < 0 or fd >= len(self.fds) or self.fds[fd] == nil:
            return bytes()
        let f: FileDescriptor = self.fds[fd]
        if (f.flags & O_ACCMODE) == O_WRONLY:
            return bytes()
        let data: Bytes = self.read_inode_data(f.ino)
        let n: Int = bytes_len(data)
        if f.pos >= n:
            return bytes()
        let avail: Int = n - f.pos
        let to_read: Int = size
        if to_read > avail:
            to_read = avail
        let result: Bytes = bytes_slice(data, f.pos, f.pos + to_read)
        f.pos = f.pos + to_read
        return result

    ## Move an inline file's contents into data blocks.
    ##
    ## Called when a file stored inline outgrows INLINE_DATA_MAX. Bytes written
    ## while inline live in the inode, not in any block, so falling straight
    ## through to the block path would strand them and the file would read back
    ## with a hole at the front.
    ##
    ## Deliberately does not open a transaction: the block path in write() opens
    ## one immediately afterwards, and nesting them is not something I have
    ## verified. A failure part-way leaves the blocks already written with their
    ## extents recorded, so the file stays self-consistent and shorter than
    ## intended rather than corrupt; the caller turns it into -1.
    proc _migrate_inline_to_blocks(self, ino: Int, inode_obj, content: Bytes) -> Bool:
        ## Move an inode's inline payload into blocks. `content` is the payload
        ## already hex-decoded -- the same bytes the inline path returns from
        ## read_inode_data(), so both storage classes agree on what a stored
        ## payload means. Blocks hold raw bytes and the extent read path returns
        ## them undecoded, so storing the hex string itself makes callers parse
        ## hex and the directory comes back empty after a remount.
        ##
        ## The payload cannot be taken off the inode either. A directory reaches
        ## this only after set_inline_data() has *refused* the new listing and
        ## left the previous one in place, so migrating what is on the inode would
        ## spill the old listing and discard the one just computed.
        ## A compressed inline payload is stored encoded. Blocks hold plain bytes
        ## and the extent read path does not decompress, so decode it here and
        ## drop the flag. Without this the encoded stream is copied into blocks
        ## verbatim and the file reads back as garbage of very nearly the right
        ## length, still flagged compressed, so nothing looks wrong until the
        ## bytes are compared.
        if inode_obj.has_flag(inode_module.INODE_FLAG_COMPRESSED):
            content = self._decode_inline_payload(inode_obj, content)
            inode_obj.clear_flag(inode_module.INODE_FLAG_COMPRESSED)
        inode_obj.clear_inline_data()
        self._invalidate_content(ino)
        ## Size must be what the blocks now hold. read_inode_data() allocates its
        ## result from inode_obj.size and lays extents in at their file offsets,
        ## and size was last written by the last *successful* set_inline_data() --
        ## the hex length, twice the truth, frozen at whatever the directory's size
        ## was when it crossed the inline boundary. clear_inline_data() leaves size
        ## alone, and the block write path that would correct it is not one a
        ## directory goes through.
        inode_obj.size = bytes_len(content)
        ## Drop stale extents: this rewrites the inode's whole content from offset
        ## 0, so what it held before is stale. A directory that spills and keeps
        ## growing re-spills on every save, and without this it accumulated a
        ## second set at the same offsets, which wins because the read path lays
        ## results out by file offset. A no-op for a file, which has none yet.
        ##
        ## The old blocks are collected before the map is deleted and released
        ## after the new map exists. Deleting the records alone left every
        ## previous version of the listing marked valid in the SIT, which is
        ## invisible until something audits the segment bitmaps.
        var old_blocks: Dict = {}
        if self.extent != nil:
            old_blocks = self._block_set_in(ino, 0, 0x7FFFFFFF)
            self.extent._delete_extents(ino)
        let total: Int = bytes_len(content)
        let bs = self._init_block_size()
        var placed: Int = 0
        var ok: Bool = true
        while placed < total:
            var chunk_len: Int = bs
            if total - placed < bs:
                chunk_len = total - placed
            let phys_blk: Int = self._alloc_data_block("warm")
            if phys_blk < 0:
                ok = false
                break
            var chunk: Bytes = bytes(chunk_len)
            var c: Int = 0
            while c < chunk_len:
                bytes_set(chunk, c, bytes_get(content, placed + c))
                c = c + 1
            self._write_block(phys_blk, chunk)
            self.extent.insert_extent(ino, placed, phys_blk, chunk_len)
            placed = placed + chunk_len
        if self.extent != nil:
            let keep: Dict = self._block_set_in(ino, 0, 0x7FFFFFFF)
            let others: Dict = self._block_set_excluding(ino)
            for key in dict_keys(others):
                keep[key] = true
            self._free_unused(old_blocks, keep)
        return ok

    proc write(self, fd: Int, data: Bytes) -> Int:
        if fd < 0 or fd >= len(self.fds) or self.fds[fd] == nil:
            return -1
        let f: FileDescriptor = self.fds[fd]
        if (f.flags & O_ACCMODE) == O_RDONLY:
            return -1
        let fd_ino: Int = f.ino
        var fd_pos: Int = f.pos
        let bs: Int = self._init_block_size()
        ## Cache the hot collaborators as locals. Every attribute access in
        ## this loop is a dictionary lookup in the compiled runtime, and the
        ## sequential-write path touches these many times per 4 KiB block.
        let dedup_engine = self.dedup
        let extent_tree = self.extent
        let inode_mgr = self.inode
        let allocator = self.allocator
        let inode_obj = inode_mgr.get_inode(fd_ino)
        if inode_obj == nil:
            return -1
        let inode_key: Int = inode_mgr._last_key
        let original_size: Int = inode_obj.size
        let written: Int = bytes_len(data)
        if written == 0:
            return 0
        ## O_APPEND means "write at the current end", not "write where the
        ## descriptor happens to be sitting", so re-seek before each write. Doing
        ## this only at open() would still overwrite if anything else grew the file
        ## in between.
        if (f.flags & O_APPEND) != 0:
            let append_inode = inode_mgr.get_inode(fd_ino)
            if append_inode != nil:
                fd_pos = append_inode.size
        let new_size = fd_pos + written
        ## Storage class is decided by the file's current state, not by the size of
        ## this particular write.
        ##
        ## The test used to be `is_inline() or new_size <= INLINE_DATA_MAX`, so a
        ## 16-byte write at offset 0 of an 8192-byte block-mapped file took the
        ## inline path: the file was rewritten as inline data and its size was
        ## set to len(new_data) == 16. The other 8178 bytes were gone, and
        ## read_inode_data() afterwards returned 16 bytes. Any small edit to a
        ## large file destroyed it.
        ##
        ## A file that already has extents stays block-mapped; a file with no
        ## extents yet may still become inline if it is small.
        ## Inline payloads are hex, so N bytes occupy 2N characters and
        ## INLINE_DATA_MAX bounds N at half that. Testing the byte count instead
        ## meant set_inline_data() refused anything past 3400 bytes -- and its
        ## return value was ignored here. Writing 3000 bytes and then 1000 more
        ## reported 3000 and 1000 written, then read back 3000. A file that
        ## outgrew the inline limit lost everything past it, silently.
        ## Hex doubles the stored payload, so the limit is on the *encoded* length.
        ## Compression only shrinks it, so sizing on the plain length is the
        ## conservative choice: a file that fits uncompressed still fits compressed.
        let fits_inline: Bool = (new_size * 2) <= inode_module.INLINE_DATA_MAX
        ## has_extents() only matters when the inline/block decision can go
        ## either way. A write too large to be inline on a file that is already
        ## block-mapped cannot take the inline path, so skip the lookup entirely
        ## on the large sequential-write path.
        var has_extents = false
        if extent_tree != nil and (fits_inline or inode_obj.is_inline()):
            has_extents = extent_tree.has_extents(fd_ino)
        ## A file that already has extents stays block-mapped: its bytes live in
        ## blocks, and routing it through the inline path would mean reassembling
        ## the whole file only to re-encode it.
        if fits_inline and not has_extents:
            var current: Bytes = self._hex_to_bytes(inode_obj.get_inline_data())
            ## Decode first, then merge.
            ##
            ## `current` is whatever is stored, so for a compressed file it is the
            ## *encoded* stream. Merging into that splices encoded and plain bytes
            ## together and the file reads back as garbage of roughly the right
            ## length. This has to happen before the loop below, which consumes
            ## `current`.
            if inode_obj.has_flag(inode_module.INODE_FLAG_COMPRESSED):
                current = self._decode_inline_payload(inode_obj, current)
            ## Merge in bytes, not characters.
            ##
            ## This built the payload with `new_data + chr(byte)`. chr(0) is an
            ## empty String because Strings are NUL-terminated, so a zero byte in
            ## the written data vanished, and size was then set from the truncated
            ## string. Writing [65,0,66,67] reported 4 written and read back 3.
            var merged: Bytes = bytes(new_size)
            var i = 0
            while i < fd_pos and i < bytes_len(current):
                bytes_set(merged, i, bytes_get(current, i))
                i = i + 1
            ## Bytes beyond the old end stay zero, which is what the chr(0) padding
            ## loop was trying to express.
            i = 0
            while i < written:
                bytes_set(merged, fd_pos + i, bytes_get(data, i))
                i = i + 1
            ## Compress before storing. `merged` is the plain byte content.
            let stored: Bytes = self._maybe_compress_inline(inode_obj, merged)
            let hex_data: String = self._bytes_to_hex(stored)
            if not inode_obj.set_inline_data(hex_data):
                ## fits_inline makes this unreachable, but a silent refusal would
                ## drop the write entirely, so fail loudly instead.
                return -1
            ## size is a byte count. set_inline_data() assigns len(data), which is
            ## twice the truth for hex.
            inode_obj.size = new_size
            self._invalidate_content(fd_ino)
        else:
            if inode_obj.is_inline() and not has_extents:
                if not self._migrate_inline_to_blocks(
                        fd_ino, inode_obj, self._hex_to_bytes(inode_obj.get_inline_data())):
                    return -1
            ## Spread the write across as many blocks as it needs.
            ##
            ## This used to allocate a single block, hand the whole buffer to
            ## _write_block() -- which copies at most one block's worth -- and
            ## record an extent of length 1. So a write larger than the block
            ## size kept only its first 4 KiB and still reported the full byte
            ## count as written, and the inode's size was set to the full length.
            ## Nothing reported an error: the data was simply gone, and a
            ## subsequent read returned a short file.
            var placed = 0
            var failed = false
            while placed < written:
                let chunk_len = bs
                if written - placed < bs:
                    chunk_len = written - placed
                ## Overwrite in place when the target offset is already mapped.
                ##
                ## This loop used to allocate a fresh block for every chunk of
                ## every write, including writes wholly inside existing data. A
                ## 16-byte edit at offset 0 of an 8192-byte file therefore
                ## allocated a new block, wrote 16 bytes into it, and recorded an
                ## extent of 16 -- orphaning the block that held the other 8178
                ## bytes, which were then gone. Any in-place modification of a
                ## block-mapped file silently destroyed the rest of it.
                ##
                ## Now the extent covering this offset is consulted first, and the
                ## chunk is written into the block that already holds those bytes.
                ## A block is only allocated when the write extends past the last
                ## mapped byte.
                let target_off = fd_pos + placed
                var phys_blk = -1
                var allocated_new = false
                ## The nid behind phys_blk, so an allocation that turns out to be
                ## unnecessary -- dedup found the content already stored -- can be
                ## handed back instead of leaked.
                ## Set when phys_blk moved to a different block than the extent
                ## named, which is what makes the extent need rewriting.
                var wrote_cow = false
                var dedup_hit = false
                ## A dedup hit on a block this file did not have mapped yet (an
                ## append or a hole) needs a new extent record, not a replacement.
                var mapped_dedup_new = false
                ## An offset at or past the current end cannot be covered by an
                ## extent: extents end at the size that produced them. Skipping
                ## the tree walk here removes one full B-tree traversal from
                ## every append, which is the sequential-write case.
                var existing = nil
                if target_off < original_size:
                    existing = extent_tree.lookup_extent(fd_ino, target_off)
                if existing != nil:
                    ## Which block inside that extent does this offset land in?
                    let off_in_ext = target_off - existing.file_offset
                    phys_blk = existing.block_addr + int(off_in_ext / bs)
                    ## Only the first `bs - (off_in_ext % bs)` bytes of that block
                    ## belong to the extent, so cap the chunk there.
                    let room = bs - (off_in_ext % bs)
                    if room < chunk_len:
                        chunk_len = room
                ## Where in the block this chunk belongs, not always the start.
                var chunk_off: Int = 0
                if existing != nil:
                    chunk_off = (target_off - existing.file_offset) % bs

                ## A full block being appended has no old extent to copy and no
                ## COW step, so dedup can be checked before allocating. A hit
                ## then avoids both the allocation and the write of bytes that
                ## are already in that block.
                var dedup_fp: String = ""
                var dedup_checked = false
                ## CRC32C of a full chunk, when the dedup check just computed it.
                ## The checksum region stores this same digest for CRC32C volumes.
                var chunk_crc: Int = -1
                ## The source used for the dedup hash. For the common single-
                ## block write this is the caller's buffer, so no 4 KiB copy is
                ## made just to fingerprint bytes that a dedup hit never writes.
                var fingerprint_src = nil
                var chunk_is_direct = false
                if existing == nil and chunk_len == bs:
                    if placed == 0 and written == chunk_len:
                        fingerprint_src = data
                        chunk_is_direct = true
                    else:
                        fingerprint_src = bytes_slice(data, placed, placed + chunk_len)
                    ## A repeated block can be confirmed from the CRC cache
                    ## without building a fingerprint String or touching the
                    ## bloom filter. If the cache misses, fall back to the
                    ## exact table (the cache is direct-mapped and evicts).
                    var existing_addr: Int = dedup_engine.check_block(fingerprint_src)
                    if existing_addr < 0 and dedup_engine.fingerprint_algo != dedup_module.DEDUP_FP_FAST:
                        dedup_fp = dedup_engine.compute_fingerprint(fingerprint_src)
                        existing_addr = dedup_engine.check_fp(dedup_fp)
                    dedup_checked = true
                    if chunk_len == bs and dedup_engine.fingerprint_algo == dedup_module.DEDUP_FP_FAST:
                        chunk_crc = dedup_engine.last_crc
                    if existing_addr >= 0:
                        phys_blk = existing_addr
                        mapped_dedup_new = true
                        allocated_new = false
                        dedup_hit = true
                        dedup_engine.inc_ref(existing_addr, true)

                if phys_blk < 0:
                    phys_blk = allocator.allocate_data_warm_physical()
                    if phys_blk < 0:
                        phys_blk = self._alloc_data_block("warm")
                    if phys_blk < 0:
                        failed = true
                        break
                    allocated_new = true
                    if dedup_checked:
                        if dedup_engine.fingerprint_algo == dedup_module.DEDUP_FP_FAST:
                            dedup_engine.note_crc(chunk_crc, phys_blk)
                        else:
                            dedup_engine.add_fp(dedup_fp, phys_blk)

                ## Copy-on-write, before anything is written and before any
                ## sharing decision, because both of the steps below assume the
                ## block is private to this file.
                ##
                ## phys_blk may be a block other files are also reading, because
                ## dedup let them share its content. Writing into it directly hands
                ## this file's edit to every other holder, with no error reported
                ## anywhere -- the edited file reads back fine and the other files
                ## are silently wrong.
                ##
                ## This applies to partial writes too. A 16-byte edit into a shared
                ## block corrupts every other holder exactly as a whole-block write
                ## would, and gating this on a full-block write is how that case
                ## slips through.
                ##
                ## Only when the block is already mapped to this file. A freshly
                ## allocated block is private by construction, and asking about it
                ## would report it as shared the moment a second file deduplicated
                ## onto the same content.
                if existing != nil:
                    let private_blk = self._cow_block(phys_blk)
                    if private_blk < 0:
                        failed = true
                        break
                    if private_blk != phys_blk:
                        phys_blk = private_blk
                        wrote_cow = true
                        allocated_new = true

                ## Materialise the chunk only when it is actually needed. A
                ## full-block append uses the caller's buffer directly (the
                ## fingerprint above already read it), and a dedup hit never
                ## writes it at all. Previously every block allocated and copied
                ## a 4 KiB buffer before dedup ran, which churned the GC on
                ## exactly the append path this optimises.
                var chunk = nil
                if not dedup_hit:
                    if chunk_is_direct:
                        chunk = data
                    elif fingerprint_src != nil and bytes_len(fingerprint_src) == chunk_len:
                        chunk = fingerprint_src
                    else:
                        chunk = bytes(chunk_len)
                        bytes_copy_range(chunk, 0, data, placed, chunk_len)

                ## A whole block of new content can share the block that already
                ## holds these bytes instead of being written twice. Only worth
                ## considering for a complete block: a partial block matches no
                ## fingerprint meaningfully, and registering one would pin the
                ## block as the canonical home for content that is really a prefix
                ## of something longer.
                if not dedup_checked and chunk_len == bs and chunk_off == 0:
                    ## Hash once: the check and the registration below both need
                    ## the same fingerprint, and hashing a block walks all 4096
                    ## bytes in the interpreter.
                    var chunk_fp: String = ""
                    var existing_addr: Int = -1
                    if dedup_engine.fingerprint_algo == dedup_module.DEDUP_FP_FAST:
                        existing_addr = dedup_engine.check_block(chunk)
                        chunk_crc = dedup_engine.last_crc
                    else:
                        chunk_fp = dedup_engine.compute_fingerprint(chunk)
                        existing_addr = dedup_engine.check_fp(chunk_fp)
                    if existing_addr >= 0 and existing_addr != phys_blk:
                        ## This allocation was made to hold content that turns out
                        ## to exist already, so hand it back rather than writing to
                        ## it and leaving the space stranded.
                        if allocated_new:
                            self.allocator.free_physical_block(phys_blk)
                        phys_blk = existing_addr
                        ## The extent below has to name the shared block, not the
                        ## one this file was going to use.
                        if existing != nil:
                            wrote_cow = true
                        else:
                            mapped_dedup_new = true
                        allocated_new = false
                        dedup_engine.inc_ref(existing_addr, true)
                        dedup_hit = true
                    else:
                        if dedup_engine.fingerprint_algo == dedup_module.DEDUP_FP_FAST:
                            dedup_engine.note_crc(chunk_crc, phys_blk)
                        else:
                            dedup_engine.add_fp(chunk_fp, phys_blk)

                if not dedup_hit:
                    if chunk_off == 0 and bytes_len(chunk) == bs:
                        ## Inline the common full-block staging case. Calling
                        ## _stage_data_block() added a method dispatch and a
                        ## repeated _init_block_size() lookup to every 4 KiB.
                        var stage_chunk = self._pending_chunk
                        if stage_chunk == nil:
                            if len(self._pending_chunks) > 0:
                                stage_chunk = self._pending_chunks[0]
                            else:
                                stage_chunk = bytes(PENDING_DATA_CHUNK)
                                push(self._pending_chunks, stage_chunk)
                            self._pending_chunk = stage_chunk
                            self._pending_chunk_used = 0
                        elif self._pending_chunk_used + bs > bytes_len(stage_chunk):
                            self._flush_pending_data()
                            stage_chunk = self._pending_chunk
                        bytes_copy_range(stage_chunk, self._pending_chunk_used, chunk, 0, bs)
                        self._pending_chunk_used = self._pending_chunk_used + bs
                        push(self._pending_addrs, phys_blk)
                        push(self._pending_crcs, chunk_crc)
                        self._pending_used = self._pending_used + bs
                        if self._pending_used >= PENDING_DATA_FLUSH:
                            self._flush_pending_data()
                    else:
                        self._stage_data_block(phys_blk, chunk, chunk_off, chunk_crc)
                ## Copy-on-write first, and this ordering is load-bearing. A
                ## copy-on-write is also a fresh allocation, so testing allocated_new
                ## first recorded the extent with this chunk's length: a 64-byte
                ## partial edit produced a 64-byte extent over a 4096-byte block,
                ## leaving the other 4032 bytes unmapped. The read path pads those
                ## with zeroes, so the file came back as the patch followed by 4032
                ## zero bytes -- the edit looked applied and the rest of the block
                ## looked empty, with nothing reporting a problem.
                if wrote_cow:
                    ## Split the extent before re-pointing this block. A first-block
                    ## copy-on-write over a multi-block run has to keep the rest of
                    ## the run mapped; insert_extent() would delete the run record.
                    extent_tree.replace_block(fd_ino, fd_pos + placed - chunk_off, phys_blk)
                elif mapped_dedup_new:
                    extent_tree.insert_extent(fd_ino, fd_pos + placed, phys_blk, chunk_len)
                elif allocated_new:
                    ## Length is in bytes, not blocks: end_offset() is
                    ## file_offset + length, so passing 1 described every extent
                    ## covering a single byte. An 8192-byte file came out as two
                    ## extents of length 1 rather than one of 8192, which left the
                    ## extent map -- the authoritative description of a file's
                    ## block layout -- wrong for every block-mapped file.
                    extent_tree.insert_extent(fd_ino, fd_pos + placed, phys_blk, chunk_len)
                placed = placed + chunk_len

            if failed:
                return -1
            ## A write can only extend a file, never shrink it. `new_size` is
            ## f.pos + written, so assigning it directly truncated the file
            ## whenever a write was wholly inside existing data -- a 16-byte edit
            ## at offset 0 of an 8192-byte file left it 16 bytes long even though
            ## the underlying blocks still held the other 8178.
            if new_size > inode_obj.size:
                inode_obj.size = new_size
        ## Capture the key at get_inode() time; the manager's cache is shared
        ## with other lookups and may have moved on by the end of the loop.
        inode_mgr.dirty_inodes[inode_key] = true
        ## The cached copy of this inode's content is now wrong.
        let content_cache = self.content_cache
        if content_cache != nil:
            var content_key: String = self._content_key
            if self._content_key_ino != fd_ino:
                self._content_key_ino = fd_ino
                content_key = str(fd_ino)
                self._content_key = content_key
            dict_delete(content_cache, content_key)
        f.pos = fd_pos + written
        return written

    ## Run one cost-benefit collection step if the free-segment level is below
    ## the background threshold. Public so a caller with an idle moment can tick
    ## the collector; close() calls it after a write stream ends.
    proc run_background_gc(self) -> Bool:
        if self.gc == nil or self._gc_retrying:
            return false
        self._flush_pending_data()
        return self.gc.run_background()

    proc _maybe_run_background_gc(self):
        if self.gc == nil or self._gc_retrying:
            return
        if not self.gc.needs_gc():
            return
        self.run_background_gc()

    proc lseek(self, fd: Int, offset: Int, whence: Int) -> Int:
        if fd < 0 or fd >= len(self.fds) or self.fds[fd] == nil:
            return -1
        let f: FileDescriptor = self.fds[fd]
        if whence == SEEK_SET:
            f.pos = offset
        elif whence == SEEK_CUR:
            f.pos = f.pos + offset
        elif whence == SEEK_END:
            let data: Bytes = self.read_inode_data(f.ino)
            f.pos = bytes_len(data) + offset
        if f.pos < 0:
            f.pos = 0
        return f.pos

    proc stat(self, path: String) -> Dict:
        let info: Dict = {}
        let ino: Int = self.resolve_path(path)
        if ino == -1:
            info["exists"] = false
            return info
        info["exists"] = true
        info["ino"] = ino
        if ino == ROOT_INO:
            info["mode"] = S_IFDIR | 0x1ED
            info["size"] = 4096
            info["isdir"] = true
            info["blocks"] = 0
            info["nlink"] = 2
        else:
            let inode_obj = self.inode.get_inode(ino)
            if inode_obj != nil:
                info["mode"] = inode_obj.mode
                info["size"] = inode_obj.size
                info["isdir"] = inode_obj.is_dir()
                info["blocks"] = inode_obj.blocks
                info["nlink"] = inode_obj.nlink
                info["uid"] = inode_obj.uid
                info["gid"] = inode_obj.gid
                info["atime"] = inode_obj.atime
                info["mtime"] = inode_obj.mtime
                info["ctime"] = inode_obj.ctime
            else:
                info["mode"] = S_IFREG | 0x1A4
                let data: Bytes = self.read_inode_data(ino)
                info["size"] = bytes_len(data)
                info["isdir"] = false
                info["blocks"] = 0
                info["nlink"] = 1
        return info

    proc read_dir_entries(self, ino: Int) -> Array:
        ## Directory entries through the inode's actual storage class.
        ##
        ## Fsck walks with this rather than InodeManager.read_dir_entries(),
        ## which can only see an inline payload. On a directory that spilled to
        ## blocks that returned nothing, so every entry looked unreferenced --
        ## and because `fsck --repair` deletes anything it cannot reach, a
        ## repair run would have deleted every file in the directory.
        let inode_obj = self.inode.get_inode(ino)
        if inode_obj == nil or not inode_obj.is_dir():
            return []
        return self._decode_dir_data(ino).read_dir()

    proc readdir(self, path: String) -> Array[String]:
        var entries: Array[String] = []
        push(entries, ".")
        push(entries, "..")
        let ino = self.resolve_path(path)
        if ino == -1:
            return entries
        let dir_mgr = self._get_dir(ino)
        if dir_mgr == nil:
            return entries
        let dentries = dir_mgr.read_dir()
        for d in dentries:
            push(entries, d.name)
        return entries

    proc mkdir(self, path: String, mode: Int = 493) -> Bool:
        ## 493 == 0o755, the mode create_root() uses for the root directory.
        let pinfo = self._lookup_in_parent(path)
        let parent_ino = pinfo["parent_ino"]
        let name = pinfo["name"]
        if parent_ino == -1 or len(name) == 0:
            return false
        let parent_dir = self._get_dir(parent_ino)
        if parent_dir == nil:
            return false
        if parent_dir.lookup(name) != -1:
            return false
        ## Guard the mode explicitly. With no default this runtime passes nil for
        ## a missing argument instead of raising, so mkdir("/dir") built an inode
        ## with mode = nil: is_dir() was false, _get_dir() returned nil, and
        ## everything downstream failed obscurely -- mkdir("/dir/nested") simply
        ## returned false, and fsck reported a healthy-looking tree as broken.
        if mode == nil:
            mode = 493
        ## Before the inode exists, so a refusal does not leak one.
        if not self._dir_has_room(parent_ino, name):
            return false
        let new_inode = self.inode.create_inode(S_IFDIR | (mode & 0xFFF), 0, 0)
        if new_inode == nil:
            return false
        ## As in create_file(): a refused add_entry must not leave an inode behind
        ## and must not report success for a directory that was never linked.
        if not parent_dir.add_entry(name, new_inode.ino, dir_module.DT_DIR):
            self.inode.delete_inode(new_inode.ino)
            return false
        ## A directory's link count is 2 ("." plus its parent's entry) plus one
        ## per subdirectory. create_inode() sets the new directory's own nlink
        ## to 2, but nothing ever raised the *parent's* count, so every directory
        ## carried a stale nlink and `fsck` flagged the link count as an error on
        ## a perfectly healthy filesystem.
        let parent_inode = self.inode.get_inode(parent_ino)
        if parent_inode != nil:
            parent_inode.nlink = parent_inode.nlink + 1
            ## Mutating an inode in place does not mark it dirty. Without this the
            ## new count lives only in memory: unmount persists the dirty set, so
            ## the change was silently lost and the count reverted on remount.
            self.inode.update_inode(parent_ino)
        self._save_dir(parent_ino, parent_dir)
        return true

    proc create_file(self, path: String, flags: Int = 577) -> Int:
        ## 577 == O_WRONLY|O_CREAT|O_TRUNC, the mode a caller opening a new file
        ## for writing would use.
        ##
        ## flags had no default, and this runtime passes nil for a missing
        ## argument rather than raising, so create_file("/x") stored a nil flags
        ## on the FileDescriptor. Every later flag test on that descriptor then
        ## compared against nil.
        let pinfo = self._lookup_in_parent(path)
        let parent_ino = pinfo["parent_ino"]
        let name = pinfo["name"]
        if parent_ino == -1 or len(name) == 0:
            return -1
        let parent_dir = self._get_dir(parent_ino)
        if parent_dir == nil:
            return -1
        if parent_dir.lookup(name) != -1:
            return -1
        ## Check before the inode is created, not after. Refusing once the inode
        ## exists leaves an inode in the table that nothing points at: it is
        ## written to the inode tree on unmount and nothing ever removes it, so a
        ## caller that keeps retrying would grow the table forever.
        if not self._dir_has_room(parent_ino, name):
            return -1
        ## Check for a free descriptor *before* creating anything. This used to
        ## run after the inode was created and the directory entry was saved, so
        ## a full descriptor table returned -1 having already made the file: the
        ## caller saw a failure and retried, and got a second file on the retry
        ## because the first was already there.
        if self.next_fd >= MAX_FDS:
            return -1
        let file_inode = self.inode.create_inode(S_IFREG | 0x1A4, 0, 0)
        if file_inode == nil:
            return -1
        ## Honour add_entry()'s refusal.
        ##
        ## Its return value was ignored, so once a directory reached
        ## MAX_INLINE_DENTRIES (200) every further create made an inode, handed
        ## back a working descriptor, and dropped the name on the floor. The file
        ## existed, wrote and read back through that descriptor, and was then
        ## unreachable by name and absent from the listing after a remount --
        ## accepted, never lost, and never findable.
        ##
        ## The inode is released rather than left behind: an orphan written to the
        ## inode table on every unmount with nothing pointing at it is exactly what
        ## the _dir_has_room() check above exists to prevent, and refusing here
        ## after creating one would reintroduce it.
        if not parent_dir.add_entry(name, file_inode.ino, dir_module.DT_REG):
            self.inode.delete_inode(file_inode.ino)
            if not self.dir_overflow_reported:
                self.dir_overflow_reported = true
                print("SageFS: directory for inode " + str(parent_ino) + " is full (" +
                      str(dir_module.MAX_INLINE_DENTRIES) + " entries); the file was not created.")
            return -1
        self._save_dir(parent_ino, parent_dir)
        ## Slot reuse, for the same reason as in open(): the descriptor index and
        ## the returned fd must name the same slot, so a freed slot is refilled in
        ## place rather than appended to.
        let fd: Int = self.next_fd
        if fd < len(self.fds):
            self.fds[fd] = FileDescriptor(file_inode.ino, flags, 0)
        else:
            push(self.fds, FileDescriptor(file_inode.ino, flags, 0))
        self.next_fd = fd + 1
        return fd

    ## Truncate a file to `size` bytes, updating both the extent map and the
    ## inode. ExtentTree.truncate() fixes the block map; on its own the inode size
    ## still claimed the old length, so stat() and the read path disagreed with
    ## the data actually on disk.
    proc truncate(self, path: String, size: Int) -> Bool:
        let ino: Int = self.resolve_path(path)
        if ino == -1:
            return false
        if size < 0:
            return false
        let inode_obj = self.inode.get_inode(ino)
        if inode_obj == nil:
            return false
        if size > inode_obj.size:
            ## Growing is not supported: there is no block to grow into, and
            ## silently zero-filling would hand the caller data that was never
            ## written. Refuse rather than pretend.
            return false
        let old_size: Int = inode_obj.size
        if self.extent != nil:
            ## The block containing the new end stays: it still holds bytes below
            ## the cut, and extents cannot represent a partial-block free.
            let bs = self._init_block_size()
            var first_free: Int = old_size
            if bs > 0:
                first_free = int((size + bs - 1) / bs) * bs
            var candidates: Dict = {}
            if first_free < old_size:
                candidates = self._block_set_in(ino, first_free, old_size)
            self.extent.truncate(ino, size)
            if len(dict_keys(candidates)) > 0:
                let keep: Dict = self._block_set_in(ino, 0, 0x7FFFFFFF)
                let others: Dict = self._block_set_excluding(ino)
                for key in dict_keys(others):
                    keep[key] = true
                self._free_unused(candidates, keep)
        inode_obj.size = size
        self.inode.update_inode(ino)
        self._invalidate_content(ino)
        return true

    ## Release the blocks backing a byte range, so a sparse region stops
    ## occupying storage. ExtentTree.punch_hole() already did the block-map half;
    ## nothing on the filesystem API reached it, so blocks could not be freed
    ## through the VFS at all.
    ##
    ## Extents are block-granular, so the range is snapped outward to block
    ## boundaries: a caller asking to release bytes 100..200 cannot keep
    ## block 0 allocated without keeping the bytes 100..200 alive, so a partial
    ## block is freed whole and reads through the hole return zeroes.
    proc punch_hole(self, path: String, offset: Int, length: Int) -> Bool:
        if offset < 0 or length <= 0:
            return false
        let ino: Int = self.resolve_path(path)
        if ino == -1:
            return false
        let inode_obj = self.inode.get_inode(ino)
        if inode_obj == nil:
            return false
        if inode_obj.is_dir():
            return false
        if self.extent == nil:
            return false
        if offset >= inode_obj.size:
            ## Entirely past end of file: nothing is allocated there to release.
            return true
        let bs = self._init_block_size()
        if bs <= 0:
            return false
        ## Do not punch past end of file; the request is clamped, not rejected.
        var end = offset + length
        if end > inode_obj.size:
            end = inode_obj.size
        let hole_start: Int = int(offset / bs) * bs
        let hole_end: Int = int((end - 1) / bs) * bs + bs
        ## Collect what the punch is about to unmap. Doing this after the map is
        ## rewritten yields nothing, which is how the first version of this fix
        ## managed to free no blocks at all.
        let candidates: Dict = self._block_set_in(ino, hole_start, hole_end)
        self.extent.punch_hole(ino, hole_start, hole_end - hole_start)
        ## The mapping is gone; the blocks it named were not, so the segment
        ## bitmap kept calling them live and they were never reusable.
        let keep: Dict = self._block_set_in(ino, 0, 0x7FFFFFFF)
        let others: Dict = self._block_set_excluding(ino)
        for key in dict_keys(others):
            keep[key] = true
        self._free_unused(candidates, keep)
        ## The inode's size is unchanged -- punching a hole leaves a sparse file,
        ## not a shorter one -- but the blocks behind the range are now gone, so
        ## anything cached for this inode is stale.
        self._invalidate_content(ino)
        return true

    ## Flags a reflink destination may inherit. Storage-describing bits are
    ## deliberately absent: inline-ness is decided by how the destination's bytes
    ## were stored, and a compressed source is decoded before an inline copy.
    ## Immutable and append-only are access policies of the original inode, not
    ## properties of its bytes, so a new file does not take them on.
    proc _reflink_inherited_flags(self, src_obj, dst_obj) -> Int:
        let inherited: Int = inode_module.INODE_FLAG_ENCRYPTED | inode_module.INODE_FLAG_NODUMP | inode_module.INODE_FLAG_NOATIME
        var base: Int = dst_obj.flags & inode_module.INODE_FLAG_INLINE_DATA
        return base | (src_obj.flags & inherited)

    ## reflink — Create `dst_path` sharing every data block of `src_path`.
    ##
    ## The destination gets its own inode and directory entry, but its extent
    ## records name the source's physical blocks, so the copy costs no data I/O.
    ## Every shared block's dedup reference count is raised, which is what makes
    ## the existing copy-on-write path split the mapping before an edit rather
    ## than corrupting the other file.
    ##
    ## Inline files cannot share storage -- their bytes live in the inode entry --
    ## so they are copied. A fully sparse source stays sparse. Returns the number
    ## of block references shared, or -1 on error (missing source, existing
    ## destination, source is not a regular file).
    ##
    ## Records are inserted one block at a time. A run would be correct on disk,
    ## but the first block of a shared run is exactly the case copy-on-write has
    ## to split, and per-block records make the ownership of each block explicit.
    proc reflink(self, src_path: String, dst_path: String) -> Int:
        if not self.mounted or self.extent == nil or self.inode == nil:
            return -1
        let src_ino: Int = self.resolve_path(src_path)
        if src_ino == -1:
            return -1
        let src_obj = self.inode.get_inode(src_ino)
        if src_obj == nil or not src_obj.is_file():
            return -1
        if src_path == dst_path or self.resolve_path(dst_path) != -1:
            return -1
        let fd: Int = self.create_file(dst_path)
        if fd < 0:
            return -1
        let dst_ino: Int = self.fds[fd].ino
        let dst_obj = self.inode.get_inode(dst_ino)
        if dst_obj == nil:
            self.close(fd)
            return -1

        if src_obj.is_inline():
            ## Inline payloads are the inode entry, not blocks; a copy is the
            ## closest honest equivalent. read_inode_data decodes compression, so
            ## the destination stores plain bytes and must not inherit that flag.
            let content: Bytes = self.read_inode_data(src_ino)
            var written: Int = 0
            if bytes_len(content) > 0:
                written = self.write(fd, content)
            self.close(fd)
            if written != bytes_len(content):
                self.unlink(dst_path)
                return -1
            let copy_obj = self.inode.get_inode(dst_ino)
            if copy_obj != nil:
                copy_obj.mode = src_obj.mode
                copy_obj.flags = self._reflink_inherited_flags(src_obj, copy_obj)
                self.inode.update_inode(dst_ino)
            self._invalidate_content(dst_ino)
            return 0

        let exts: Array = self.extent._collect_extents(src_ino)
        if len(exts) == 0:
            ## All holes: preserve sparseness instead of writing zero blocks.
            dst_obj.size = src_obj.size
            dst_obj.mode = src_obj.mode
            dst_obj.flags = self._reflink_inherited_flags(src_obj, dst_obj)
            self.inode.update_inode(dst_ino)
            self.close(fd)
            return 0

        let bs: Int = self._init_block_size()
        var shared: Int = 0
        for ext in exts:
            var idx: Int = 0
            while idx < ext.length:
                var take: Int = bs
                if ext.length - idx < take:
                    take = ext.length - idx
                let phys: Int = ext.block_addr + int(idx / bs)
                self.extent.insert_extent(dst_ino, ext.file_offset + idx, phys, take, false)
                shared = shared + 1
                idx = idx + bs
        ## Rebuild the counts from the extent maps. An in-session count can be
        ## missing a block that was only ever written partially, and a reflink of
        ## such a block still has to look shared to copy-on-write.
        self._rebuild_refcounts_exact()
        dst_obj.size = src_obj.size
        dst_obj.mode = src_obj.mode
        dst_obj.flags = self._reflink_inherited_flags(src_obj, dst_obj)
        self.inode.update_inode(dst_ino)
        self._invalidate_content(dst_ino)
        self.close(fd)
        return shared

    proc unlink(self, path: String) -> Bool:
        let pinfo = self._lookup_in_parent(path)
        let parent_ino = pinfo["parent_ino"]
        let name = pinfo["name"]
        if parent_ino == -1 or len(name) == 0:
            return false
        let parent_dir = self._get_dir(parent_ino)
        if parent_dir == nil:
            return false
        let target_ino = parent_dir.lookup(name)
        if target_ino == -1:
            return false
        if not parent_dir.remove_entry(name):
            return false
        ## Removing a subdirectory lowers its parent's count too, for the same
        ## reason mkdir raises it.
        let target_obj = self.inode.get_inode(target_ino)
        let was_dir: Bool = target_obj != nil and target_obj.is_dir()
        ## A file is deleted when its last link goes and no descriptor is open.
        ## InodeManager.unlink() only deletes the zero-size case, so a file with
        ## data stayed in the table forever, its extents and blocks unreclaimed.
        ## Retention exists for open files, so check for one explicitly.
        let last_link: Bool = target_obj != nil and target_obj.nlink <= 1
        let deletable: Bool = last_link and not was_dir and not self._inode_is_open(target_ino)
        self.inode.unlink(target_ino)
        if deletable:
            if self.extent != nil:
                let candidates: Dict = self._block_set_in(target_ino, 0, 0x7FFFFFFF)
                ## Empty files have nothing to free, and _block_set_excluding()
                ## walks every inode's extent map plus every snapshot. Unlinking
                ## a directory full of empty files paid that full scan per file.
                if len(dict_keys(candidates)) > 0:
                    self.extent._delete_extents(target_ino)
                    let keep: Dict = self._block_set_excluding(target_ino)
                    self._free_unused(candidates, keep)
            if self.inode.get_inode(target_ino) != nil:
                self.inode.delete_inode(target_ino)
        if was_dir:
            let parent_inode = self.inode.get_inode(parent_ino)
            if parent_inode != nil and parent_inode.nlink > 2:
                parent_inode.nlink = parent_inode.nlink - 1
                self.inode.update_inode(parent_ino)
        ## The inode is gone; any cached content for it must not survive, and the
        ## number can be reused for a new file.
        self._invalidate_content(target_ino)
        self._save_dir(parent_ino, parent_dir)
        return true

    proc rmdir(self, path: String) -> Bool:
        let ino = self.resolve_path(path)
        if ino == -1:
            return false
        let dir_mgr = self._get_dir(ino)
        if dir_mgr == nil:
            return false
        if not dir_mgr.is_empty():
            return false
        return self.unlink(path)

    proc rename(self, oldpath: String, newpath: String) -> Bool:
        let old_pinfo = self._lookup_in_parent(oldpath)
        let new_pinfo = self._lookup_in_parent(newpath)
        let old_parent = old_pinfo["parent_ino"]
        let new_parent = new_pinfo["parent_ino"]
        let old_name = old_pinfo["name"]
        let new_name = new_pinfo["name"]
        if old_parent == -1 or new_parent == -1 or len(old_name) == 0 or len(new_name) == 0:
            return false
        let old_dir = self._get_dir(old_parent)
        if old_dir == nil:
            return false
        let target_ino: Int = old_dir.lookup(old_name)
        if target_ino == -1:
            return false

        ## Preserve the entry's type. This hardcoded DT_REG, so renaming a
        ## directory re-inserted it as a regular file: is_dir() went false, its
        ## dentries became unreachable, and fsck reported the subtree below it as
        ## orphans. Resolve the type from the inode itself.
        var entry_type: Int = dir_module.DT_REG
        let target_obj = self.inode.get_inode(target_ino)
        if target_obj != nil and target_obj.is_dir():
            entry_type = dir_module.DT_DIR

        ## Same-parent rename, handled without a second directory object.
        ##
        ## _get_dir() decodes a *fresh* DirManager from the inode's inline data on
        ## every call, so the original code -- which called it once for the source
        ## parent and once for the destination -- held two independent copies of
        ## the same directory whenever the parents matched. The removal went to one
        ## copy and the insertion to the other, and the save wrote whichever copy
        ## had only had the removal applied, so a rename within a directory lost
        ## the file.
        if old_parent == new_parent:
            if not old_dir.remove_entry(old_name):
                return false
            ## Same ceiling as create_file() and mkdir(): a rename that would push
            ## the destination directory past what _save_dir() can record has to
            ## be refused for the same reason, or it moves a file into a directory
            ## that has silently stopped being saved.
            if not self._dir_has_room(old_parent, new_name):
                return false
            old_dir.add_entry(new_name, target_ino, entry_type)
            self._save_dir(old_parent, old_dir)
            return true

        let new_dir = self._get_dir(new_parent)
        if new_dir == nil:
            return false
        if not old_dir.remove_entry(old_name):
            return false
        if new_dir.lookup(new_name) != -1:
            new_dir.remove_entry(new_name)
        if not self._dir_has_room(new_parent, new_name):
            return false
        new_dir.add_entry(new_name, target_ino, entry_type)
        self._save_dir(old_parent, old_dir)
        if old_parent != new_parent:
            self._save_dir(new_parent, new_dir)
        return true

    ## Drop a cached copy of an inode's content. Called by every path that
    ## changes what read_inode_data() would return.
    proc _invalidate_content(self, ino: Int):
        if self.content_cache == nil:
            return
        if self._content_key_ino != ino:
            self._content_key_ino = ino
            self._content_key = str(ino)
        let key: String = self._content_key
        ## dict_delete() is a no-op when the key is absent, so this needs one
        ## lookup instead of has-then-delete.
        dict_delete(self.content_cache, key)

    ## Decode an inline payload that may be stored compressed.
    ##
    ## The compressed flag is persisted in the inode entry (see
    ## imgio.encode_inode_entry), which is the whole reason this is correct
    ## across a remount. Returning the raw bytes here when the flag is set would
    ## hand the caller the *encoded* stream, which is not the file -- so this
    ## falls back to returning the raw bytes only if decompression fails, and
    ## says so, because silently handing back the encoded form is the failure
    ## this wiring exists to prevent.
    proc _decode_inline_payload(self, inode_obj, raw: Bytes) -> Bytes:
        if not inode_obj.has_flag(inode_module.INODE_FLAG_COMPRESSED):
            return raw
        if self.compress == nil:
            return raw
        let out: Bytes = self.compress.decompress(raw)
        if bytes_len(out) == 0 and bytes_len(raw) > 0:
            print("SageFS: inline payload is marked compressed but did not decode; "
                  + "returning the stored bytes.")
            return raw
        return out

    ## Compress an inline payload if that actually saves space.
    ##
    ## Returns the bytes to store and sets the compressed flag on the inode when
    ## compression won. Incompressible data is stored verbatim with the flag
    ## clear, so a file is never larger on disk than it was on the way in, and a
    ## later decompress cannot be attempted on data that was never encoded.
    proc _maybe_compress_inline(self, inode_obj, plain: Bytes) -> Bytes:
        inode_obj.clear_flag(inode_module.INODE_FLAG_COMPRESSED)
        if self.compress == nil:
            return plain
        if bytes_len(plain) == 0:
            return plain
        let packed: Bytes = self.compress.compress(plain, compress_module.COMPRESS_RLE)
        if bytes_len(packed) >= bytes_len(plain):
            return plain
        inode_obj.set_flag(inode_module.INODE_FLAG_COMPRESSED)
        return packed

    ## Materialise a block-mapped file from `ext_tree`. Shared by the live read
    ## path and SnapshotReader, whose files live in an older extent tree.
    proc _read_extent_data(self, ext_tree, ino: Int, size: Int) -> Bytes:
        let extents = ext_tree._collect_extents(ino)
        if len(extents) == 0:
            return bytes()
        let bs = self._init_block_size()
        ## Lay the result out by file offset, not by arrival order.
        ##
        ## The old loop appended each extent's bytes to the end of the buffer and
        ## ignored ext.file_offset entirely. That is only correct when the extents
        ## happen to be contiguous and sorted, which a file's first hole breaks.
        ## Punching block 0 out of a 12288-byte file left two extents at 4096 and
        ## 8192; their data was concatenated into offsets 0 and 4096, so a read at
        ## offset 0 returned what should have been at 4096, and a read at 8192 fell
        ## off the end of an 8192-byte buffer and returned nothing at all. The
        ## surviving data was not merely misplaced, it was unreachable.
        ##
        ## Sparse regions read as zeroes, which is what a hole means.
        ## One extent covering the whole file from offset zero needs no
        ## assembly at all. Returning the span directly avoids allocating and
        ## zeroing a second size-byte buffer only to copy the first one into it.
        if not self.verify_on_read and size > 0 and extents[0].file_offset == 0:
            ## A file whose extents tile a contiguous physical run needs no
            ## assembly. This covers the sequential case even when the extent
            ## cap split it into 1 MiB records: the slope down from the first
            ## extent's block address to its file offset stays constant across
            ## every record. Returning the span directly avoids allocating and
            ## zeroing a size-byte result only to copy the span into it.
            let base_block: Int = extents[0].block_addr
            let base_slope: Int = base_block * bs
            var logical: Int = 0
            var contiguous: Bool = true
            for ext in extents:
                if ext.file_offset != logical or ext.block_addr * bs - ext.file_offset != base_slope:
                    contiguous = false
                    break
                logical = logical + ext.length
            if contiguous and logical >= size:
                return self._read_span(base_block, size)
        let result: Bytes = bytes(size)
        ## A file written in 4 KiB random order still lives in a compact
        ## physical range: the allocator hands out blocks in allocation order,
        ## not file order. Reading each extent's block separately called into
        ## the image once per 4 KiB, which made materialising a 16 MiB file
        ## with 4096 extents take longer than reading 128 MiB in one span.
        ## When all the extents fit in a bounded physical window, read that
        ## window once and place each extent from it.
        if not self.verify_on_read and len(extents) > 8:
            var min_blk: Int = extents[0].block_addr
            var max_end: Int = min_blk
            for ext in extents:
                let ext_end: Int = ext.block_addr + int((ext.length + bs - 1) / bs)
                if ext.block_addr < min_blk:
                    min_blk = ext.block_addr
                if ext_end > max_end:
                    max_end = ext_end
            let span_bytes: Int = (max_end - min_blk) * bs
            ## Do not turn a sparse or widely fragmented file into one giant
            ## physical read. The window has to be comparable to the file
            ## itself to be worth it.
            if span_bytes > 0 and span_bytes <= size * 2 + 1048576 and span_bytes <= 268435456:
                let phys: Bytes = self._read_span(min_blk, span_bytes)
                for ext in extents:
                    var remaining: Int = ext.length
                    var dst: Int = ext.file_offset
                    var src: Int = (ext.block_addr - min_blk) * bs
                    while remaining > 0:
                        if dst >= size:
                            break
                        var take: Int = remaining
                        if dst + take > size:
                            take = size - dst
                        var copy_len: Int = take
                        if src + copy_len > bytes_len(phys):
                            copy_len = bytes_len(phys) - src
                        if copy_len <= 0:
                            break
                        bytes_copy_range(result, dst, phys, src, copy_len)
                        remaining = remaining - take
                        dst = dst + take
                        src = src + take
                return result
        for ext in extents:
            ## ext.length is a byte count, not a block count. This loop used to
            ## iterate ext.length times and step the *block number* by one each
            ## time, so an extent of 4096 bytes read 4096 consecutive blocks --
            ## straight off the end of the volume. _read_block() materialises the
            ## whole prefix for any address, so the image buffer grew to cover
            ## block 4096 (one past total_blocks) and ran on past it, reaching
            ## 17 MB. unmount() then persisted that length, and the next mount
            ## read the oversized file back and the VM died copying it.
            var remaining = ext.length
            var blk = ext.block_addr
            var dst: Int = ext.file_offset
            if self.verify_on_read:
                ## Verification is per block: keep the block walk when it is on.
                while remaining > 0:
                    if dst >= size:
                        break
                    var take = bs
                    if remaining < take:
                        take = remaining
                    ## Never write past the inode's size.
                    if dst + take > size:
                        take = size - dst
                    let blk_data = self._read_block(blk, false)
                    var copy_len: Int = take
                    if copy_len > bytes_len(blk_data):
                        copy_len = bytes_len(blk_data)
                    if copy_len > 0:
                        bytes_copy_range(result, dst, blk_data, 0, copy_len)
                    remaining = remaining - take
                    dst = dst + take
                    blk = blk + 1
            else:
                ## An extent names a contiguous physical run. Read and copy it
                ## in one span instead of allocating a Bytes per 4 KiB block.
                while remaining > 0:
                    if dst >= size:
                        break
                    var chunk_len: Int = remaining
                    if dst + chunk_len > size:
                        chunk_len = size - dst
                    if chunk_len <= 0:
                        break
                    let span: Bytes = self._read_span(blk, chunk_len)
                    var copy_len: Int = chunk_len
                    if copy_len > bytes_len(span):
                        copy_len = bytes_len(span)
                    if copy_len > 0:
                        bytes_copy_range(result, dst, span, 0, copy_len)
                    remaining = remaining - chunk_len
                    dst = dst + chunk_len
        return result

    proc read_inode_data(self, ino: Int) -> Bytes:
        ## Cached content is authoritative: every path that changes an inode's
        ## content invalidates this entry. Checking it before the inode lookup
        ## and inline test keeps the common repeated-read case to one dictionary
        ## probe, and reusing the cached key avoids allocating str(ino) twice on
        ## every 4 KiB read.
        var content_key: String = self._content_key
        if self._content_key_ino != ino:
            self._content_key_ino = ino
            content_key = str(ino)
            self._content_key = content_key
        if self.content_cache != nil:
            let hit = self.content_cache[content_key]
            if hit != nil and bytes_len(hit) > 0:
                return hit
        let inode_obj = self.inode.get_inode(ino)
        if inode_obj == nil:
            return bytes()
        if inode_obj.is_inline():
            ## Inline payloads are hex. Directories always were (_save_dir /
            ## _decode_dir_data); regular files were not, and chr(0) is an empty
            ## String, so a zero byte in a small file was dropped on the way in and
            ## the file came back short. One persisted field, two conventions.
            let raw: Bytes = self._hex_to_bytes(inode_obj.get_inline_data())
            return self._decode_inline_payload(inode_obj, raw)
        let result: Bytes = self._read_extent_data(self.extent, ino, inode_obj.size)
        if self.content_cache == nil:
            self.content_cache = {}
        ## Bound it, so a workload touching many inodes cannot grow it without
        ## limit. Evicting the oldest key is crude but correct: correctness
        ## does not depend on what stays cached, only on _invalidate_content()
        ## being called on every write.
        if len(dict_keys(self.content_cache)) >= 256:
            dict_delete(self.content_cache, dict_keys(self.content_cache)[0])
        self.content_cache[content_key] = result
        return result

    ## Map every block an inode's extents name whose file offset falls in
    ## [from_off, to_off) to true. Duplicates are kept as one entry, which is
    ## what callers want: a block is free or it is not.
    proc _block_set_in(self, ino: Int, from_off: Int, to_off: Int) -> Dict:
        let blocks: Dict = {}
        if self.extent == nil:
            return blocks
        let bs = self._init_block_size()
        if bs <= 0:
            return blocks
        for ext in self.extent._collect_extents(ino):
            var idx: Int = 0
            while idx < ext.length:
                let file_off: Int = ext.file_offset + idx
                if file_off >= from_off and file_off < to_off:
                    let phys: Int = ext.block_addr + int(idx / bs)
                    blocks[str(phys)] = true
                idx = idx + bs
        return blocks

    ## Every block named by every inode except `exclude_ino`.
    ##
    ## Deleting or truncating cannot just free what its own map used to name:
    ## dedup lets two files share a physical block, and the in-memory reference
    ## counts do not survive a remount. Asking what the rest of the filesystem
    ## still maps is the authoritative answer, and it is one walk per delete.
    proc _block_set_excluding(self, exclude_ino: Int) -> Dict:
        let blocks: Dict = {}
        if self.extent == nil or self.inode == nil:
            return blocks
        for ino in self.inode.list_inodes():
            if ino == exclude_ino:
                continue
            for ext in self.extent._collect_extents(ino):
                let bs = self._init_block_size()
                if bs <= 0:
                    continue
                var idx: Int = 0
                while idx < ext.length:
                    blocks[str(ext.block_addr + int(idx / bs))] = true
                    idx = idx + bs
        let snapshot_blocks: Dict = self._snapshot_block_set()
        for key in dict_keys(snapshot_blocks):
            blocks[key] = true
        return blocks

    ## Every block a snapshot root still needs: both B+-tree node blocks and the
    ## data blocks named by the snapshot's extent records.
    ##
    ## Snapshot roots are unowned: no inode names their nodes and no extent names
    ## the nodes of their extent tree. Without this set, unlink() and truncate()
    ## see only the live inodes' blocks as `keep` and hand a snapshot's metadata
    ## or file data to the next allocation.
    proc _snapshot_block_set(self) -> Dict:
        let blocks: Dict = {}
        if self.snapshot == nil or self.extent == nil:
            return blocks
        let bs = self._init_block_size()
        if bs <= 0:
            return blocks
        for snap in self.list_snapshots():
            ## Roots recorded by the pre-manifest engine were the same speculative
            ## block for both trees, not a real pair of roots. There is no way to
            ## tell what they point at, so they are not walked.
            if not snap.manifest_known:
                continue
            if snap.inode_root != 0:
                let inode_engine = btree_module.BTreeEngine(self, snap.inode_root, snap.generation)
                for b in inode_engine.all_node_blocks():
                    blocks[str(b)] = true
            if snap.extent_root != 0:
                let extent_engine = btree_module.BTreeEngine(self, snap.extent_root, snap.generation)
                for b in extent_engine.all_node_blocks():
                    blocks[str(b)] = true
                for pair in extent_engine.scan():
                    let ext = extent_module.extent_from_bytes(pair["data"])
                    var idx = 0
                    while idx < ext.length:
                        blocks[str(ext.block_addr + int(idx / bs))] = true
                        idx = idx + bs
        return blocks

    ## Raise one dedup reference per block a snapshot's extent records name.
    ##
    ## This is what makes a write to a block shared with a snapshot copy it. The
    ## snapshot's extent tree is a separate index and is never consulted by the
    ## live write path, so without these references the write would land in the
    ## snapshot's data in place.
    proc _count_snapshot_extent_refs(self):
        if self.snapshot == nil or self.extent == nil or self.dedup == nil:
            return
        let bs = self._init_block_size()
        if bs <= 0:
            return
        for snap in self.list_snapshots():
            if not snap.manifest_known or snap.extent_root == 0:
                continue
            let extent_engine = btree_module.BTreeEngine(self, snap.extent_root, snap.generation)
            for pair in extent_engine.scan():
                let ext = extent_module.extent_from_bytes(pair["data"])
                var idx = 0
                while idx < ext.length:
                    self.dedup.inc_ref(ext.block_addr + int(idx / bs))
                    idx = idx + bs

    ## Free the candidate blocks that nothing still maps, and drop their dedup
    ## references. `keep` is the post-change block set.
    proc _free_unused(self, candidates: Dict, keep: Dict) -> Int:
        if self.allocator == nil:
            return 0
        self._flush_pending_data()
        var freed: Int = 0
        for key in dict_keys(candidates):
            if dict_has(keep, key):
                continue
            let phys: Int = tonumber(key)
            if self.dedup != nil:
                let remaining: Int = self.dedup.dec_ref(phys)
                if remaining <= 0:
                    ## Nothing maps this block any more. Forget its fingerprint
                    ## and CRC-cache entry before the block can be reused.
                    self.dedup.remove_block(phys)
            if self.allocator.free_physical_block(phys):
                freed = freed + 1
        return freed

    ## Rebuild dedup's reference counts from the extent maps.
    ##
    ## Reference counts lived only in memory, so after a remount every shared
    ## block looked singly-referenced: _cow_block() returned the block itself and
    ## the write landed in the copy another file was still reading. Counting the
    ## extent references restores the counts, and for this purpose a reference is
    ## exactly an extent block -- the same unit add_fingerprint()/inc_ref() count.
    proc _rebuild_dedup_refcounts(self):
        if self.dedup == nil or self.extent == nil or self.inode == nil:
            return
        let bs = self._init_block_size()
        if bs <= 0:
            return
        for ino in self.inode.list_inodes():
            for ext in self.extent._collect_extents(ino):
                var idx: Int = 0
                while idx < ext.length:
                    self.dedup.inc_ref(ext.block_addr + int(idx / bs))
                    idx = idx + bs
        self._count_snapshot_extent_refs()

    ## Recompute every reference count from the live and snapshot extent maps.
    ## Used after taking or dropping a snapshot, where incrementing or
    ## decrementing in place would have to know exactly which references the
    ## snapshot added or removed -- and rotation can remove several at once.
    proc _rebuild_refcounts_exact(self):
        if self.dedup == nil:
            return
        self.dedup.reference_counts = {}
        self._rebuild_dedup_refcounts()

    ## relocate_data_segment — Move every live block out of a data segment.
    ##
    ## Returns the number of blocks moved, or -1 if the segment could not be
    ## emptied. The caller (GarbageCollector.do_gc) frees the segment only on
    ## success.
    ##
    ## Only data segments are eligible. Node-segment blocks hold B+-tree nodes,
    ## and children are addressed by physical block number in their parent's
    ## pointers; moving one means rewriting every ancestor, which is the
    ## wandering-tree problem the NAT exists to avoid and is not something this
    ## walk can do. A data block, by contrast, is named by exactly one extent
    ## (or by several when dedup shares it), and those records are rewritten
    ## here.
    ##
    ## Free blocks in the victim are marked valid before anything is allocated,
    ## which stops the allocator from handing the segment back out as the
    ## destination and turning relocation into a no-op loop. They are invalidated
    ## again if the move fails.
    proc relocate_data_segment(self, segno: Int) -> Int:
        if self.segment == nil or self.allocator == nil or self.extent == nil or self.inode == nil:
            return -1
        if segno < 0 or segno >= self.segment.total_segments:
            return -1
        let entry = self.segment.sit_entries[segno]
        if entry == nil:
            return -1
        if entry.seg_type < 0 or entry.seg_type > 2:
            ## Not a data segment; see the note above.
            return -1
        let bs = self._init_block_size()
        if bs <= 0:
            return -1
        let bps = self.segment.blocks_per_segment
        let seg_start = self.segment.get_physical_block(segno, 0)
        let seg_end = seg_start + bps

        ## The blocks that must be moved, before any of them is touched.
        var live = []
        var off = 0
        while off < bps:
            if entry.is_valid(off):
                push(live, seg_start + off)
            off = off + 1
        if len(live) == 0:
            return 0

        ## Who maps each live block. Expanding every extent to blocks costs one
        ## walk of the extent tree, which GC can afford; the alternative is an
        ## index that would have to be maintained by every write path.
        var owners = {}
        for ino in self.inode.list_inodes():
            for ext in self.extent._collect_extents(ino):
                var remaining: Int = ext.length
                var fo: Int = ext.file_offset
                var k: Int = 0
                let blocks_needed: Int = int((ext.length + bs - 1) / bs)
                while k < blocks_needed:
                    let blk: Int = ext.block_addr + k
                    if blk >= seg_start and blk < seg_end:
                        let key = str(blk)
                        if not dict_has(owners, key):
                            owners[key] = []
                        push(owners[key], {"ino": ino, "file_offset": fo})
                    fo = fo + bs
                    remaining = remaining - bs
                    k = k + 1

        var reserved = []
        off = 0
        while off < bps:
            if not entry.is_valid(off):
                entry.mark_valid(off)
                push(reserved, off)
            off = off + 1

        var moved = {}
        var moved_count: Int = 0
        var failed: Bool = false
        var li: Int = 0
        while li < len(live):
            let old_blk: Int = live[li]
            let key = str(old_blk)
            if not dict_has(owners, key):
                ## Valid in the SIT but no extent names it. Either a stale bit
                ## left by an older delete or a block reserved for preallocation
                ## that was never claimed. Drop any cache entry that still holds
                ## it, then release it.
                self._drop_preallocated(old_blk)
                self.allocator.free_physical_block(old_blk)
                li = li + 1
                continue

            ## Allocate outside the victim. The reservation above should make
            ## this succeed first time; the loop is a guard for a cached block
            ## that was reserved before the victim was chosen.
            ##
            ## Relocated file data is addressed by extents, so it needs only a
            ## physical block. Allocating a NAT nid here left a mapping that
            ## nothing would ever look up or free.
            var dest: Int = -1
            var tries: Int = 0
            while tries < 32:
                let candidate: Int = self.allocator.allocate_data_physical("cold")
                if candidate < 0:
                    break
                if candidate >= seg_start and candidate < seg_end:
                    self.allocator.free_physical_block(candidate)
                    tries = tries + 1
                    continue
                dest = candidate
                break
            if dest < 0:
                failed = true
                break

            let contents: Bytes = self._read_block(old_blk)
            self._write_block(dest, contents)

            ## Keep dedup's view of the block: the fingerprint must follow the
            ## bytes, and the reference count is the number of extent records
            ## that will name the new block.
            let refs: Int = self.dedup.ref_count(old_blk)
            if refs > 0:
                self.dedup.remove_block(old_blk)
                self.dedup.add_fingerprint(contents, dest)
                var extra: Int = 1
                while extra < refs:
                    self.dedup.inc_ref(dest)
                    extra = extra + 1

            ## This also invalidates the old SIT bit and keeps the allocated
            ## count level (the destination added one).
            self.allocator.free_physical_block(old_blk)
            moved[key] = dest
            moved_count = moved_count + 1
            li = li + 1

        if failed:
            ## The blocks already moved are consistent and the extents below
            ## still have to be rewritten; do that, then leave the segment
            ## allocated with its remaining live blocks. Freeing it would discard
            ## them.
            pass

        ## Rewrite the extent maps that name a moved block. Runs containing one
        ## are split per block, because the moved block is no longer physically
        ## adjacent to its neighbours. Extents that contain none are left alone.
        var affected = {}
        for key in dict_keys(moved):
            let list = owners[key]
            var oi: Int = 0
            while oi < len(list):
                let ino: Int = list[oi]["ino"]
                affected[str(ino)] = ino
                oi = oi + 1

        for ikey in dict_keys(affected):
            let ino: Int = affected[ikey]
            let exts: Array = self.extent._collect_extents(ino)
            var rebuilt = []
            var changed: Bool = false
            for ext in exts:
                let blocks_needed: Int = int((ext.length + bs - 1) / bs)
                var hits: Bool = false
                var k: Int = 0
                while k < blocks_needed:
                    if dict_has(moved, str(ext.block_addr + k)):
                        hits = true
                    k = k + 1
                if not hits:
                    push(rebuilt, {"fo": ext.file_offset, "blk": ext.block_addr, "len": ext.length})
                    continue
                changed = true
                var remaining: Int = ext.length
                var fo: Int = ext.file_offset
                k = 0
                while k < blocks_needed:
                    let old_blk: Int = ext.block_addr + k
                    var new_blk: Int = old_blk
                    if dict_has(moved, str(old_blk)):
                        new_blk = moved[str(old_blk)]
                    var chunk: Int = bs
                    if remaining < bs:
                        chunk = remaining
                    push(rebuilt, {"fo": fo, "blk": new_blk, "len": chunk})
                    fo = fo + chunk
                    remaining = remaining - chunk
                    k = k + 1
            if changed:
                self.extent._delete_extents(ino)
                for r in rebuilt:
                    self.extent.insert_extent(ino, r["fo"], r["blk"], r["len"], false)

        if failed:
            ## Return the free blocks this call reserved; the segment stays in
            ## service with the blocks it still holds.
            var ri: Int = 0
            while ri < len(reserved):
                entry.mark_invalid(reserved[ri])
                ri = ri + 1
            return -1

        return moved_count

    ## Drop any preallocated block with this address, so a reservation for a
    ## future write is not handed out after GC reclaimed it.
    proc _drop_preallocated(self, physical_blk: Int):
        if self.allocator == nil:
            return
        let keys = dict_keys(self.allocator.prealloc_cache)
        for key in keys:
            let cache = self.allocator.prealloc_cache[key]
            var kept = []
            var changed: Bool = false
            var i: Int = 0
            while i < len(cache):
                if cache[i]["physical_blk"] == physical_blk:
                    changed = true
                else:
                    push(kept, cache[i])
                i = i + 1
            if changed:
                self.allocator.prealloc_cache[key] = kept

    proc _inode_is_open(self, ino: Int) -> Bool:
        for f in self.fds:
            if f != nil and f.ino == ino:
                return true
        return false

    proc write_block(self, blk: Int, data: Bytes):
        ## Stage for the journal only while a metadata transaction is open.
        ##
        ## write_block() is the device every path goes through, including
        ## ordinary data writes inside the transaction write() opens, and a redo
        ## image per 4 KiB of file data would fill the 32-block region. What needs
        ## the guarantee is the metadata: the inode tree, where a torn write loses
        ## inodes outright.
        if self.journal_stage and self.txmgr != nil and self.txmgr.current != nil:
            self.txmgr.stage_update(blk, data)
        self._write_block(blk, data)

    proc read_block(self, blk: Int) -> Bytes:
        ## BTreeEngine's only entry point for node reads. Pending file data is
        ## still flushed by the data read paths that need it, not here.
        return self._read_block(blk, true, false)

    proc alloc_block(self) -> Int:
        let alloc = self.allocator.allocate_node_block("warm")
        if alloc == nil or not alloc.is_success():
            return 0
        return alloc.physical_blk
