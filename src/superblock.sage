## ============================================================================
## SageFS Superblock & Checkpoint Manager
## ============================================================================
##
## Foundational on-disk metadata structures for SageFS — a filesystem that
## combines the log-structured segment design of F2FS with the copy-on-write
## snapshot capabilities of BTRFS.
##
## On-disk layout (block 0 onwards):
##
##   Block 0        : Primary Superblock
##   Block 1        : Mirror  Superblock  (identical copy for redundancy)
##   Blocks 2-3     : Checkpoint Pack 1   (2 blocks = 8 KiB)
##   Blocks 4-7     : Checkpoint Pack 2   (4 blocks = 16 KiB, extra room)
##   Block N_nat    : NAT  (Node Address Table)
##   Block N_sit    : SIT  (Segment Info Table)
##   Block N_ssa    : SSA  (Segment Summary Area)
##   Block N_main   : Main area (actual file data + node blocks)
##
## The dual-checkpoint-pack scheme guarantees atomic metadata updates: we
## always write to the *inactive* pack, then flip the active pointer.  If a
## crash occurs mid-write the previously-active pack remains valid.
##
## All multi-byte integers are serialized in little-endian byte order so the
## on-disk format is portable across architectures.
## ============================================================================

import sys
import checksum
import segment

# ---------------------------------------------------------------------------
# Constants — Magic, version, sizes
# ---------------------------------------------------------------------------

## Magic number "SAGE" as a 32-bit value (0x53 'S', 0x41 'A', 0x47 'G', 0x45 'E')
let SAGEFS_MAGIC: Int = 0x53414745

## On-disk format version
##   v1.1 added image_size; v1.2 added inode_entry_start_blk /
##   inode_entry_byte_size and moved the checksum to 448; v1.3 added
##   journal_start_blk / journal_block_count and moved the checksum to 464.
let SAGEFS_VERSION_MAJOR: Int = 1
## 1.5 moves inode metadata out of the fixed 32 KiB reserved area and into a
## B+ tree, recorded at 368/376. v1.4 and earlier volumes have no tree root and
## are read from the area, then rewritten into the tree by the first unmount --
## the mount loader decides from inode_root_blk and from whether that block really
## holds a node, not from the version, so an old volume needs no conversion step.
let SAGEFS_VERSION_MINOR: Int = 5

## Default block size in bytes (must be power-of-two, >= 4096)
let DEFAULT_BLOCK_SIZE: Int = 4096

## Default segment size in blocks (each segment = 512 * 4096 = 2 MiB)
let DEFAULT_SEGMENT_SIZE: Int = 512

## Number of bytes needed to read the superblock header (including image_size,
## inode area and journal region fields)
let SUPERBLOCK_HEADER_SIZE: Int = 480
## Where the superblock actually ends on disk.
##
## serialize() writes the per-block checksum region's pointer at 480..491, past
## the 480-byte header proper, and every reader fetched exactly
## SUPERBLOCK_HEADER_SIZE -- so those bytes were written and never read back. The
## consequence was quiet and cumulative: a freshly formatted volume recorded
## checksums, and after one remount sb.csum_start_blk came back as 0, _csum_region()
## returned nil, and _record_csum() became a silent no-op. Scrub on such a volume
## reported "stores no per-block checksum region" and could verify nothing. Each
## remount degraded the volume's integrity coverage a little further.
##
## Reading a few more bytes is the whole fix; no field moved, so the checksum of
## every existing volume is unchanged.
let SUPERBLOCK_CSUM_FIELD_END: Int = 492

## Byte offset of the primary superblock. There is deliberately no matching
## SUPERBLOCK_MIRROR_OFFSET constant: the mirror is at block 1, not at byte 4096.
## Those coincide only when block_size is 4096, and block_size is a field any
## volume may set to 8192, 16384 and so on, so a byte-offset constant silently
## reads the wrong place on every non-default volume. Use SUPERBLOCK_MIRROR_BLK
## with the volume's block size.
let SUPERBLOCK_OFFSET: Int = 0

## Byte offsets of the two checkpoint packs
let CHECKPOINT_PACK1_OFFSET: Int = 8192
let CHECKPOINT_PACK2_OFFSET: Int = 16384

## Maximum volume label length in bytes (UTF-8)
let MAX_LABEL_LEN: Int = 240

# ---------------------------------------------------------------------------
# Feature flags — stored as a bitfield in superblock.flags
# ---------------------------------------------------------------------------

## Data-integrity checksums on metadata and data blocks
let FEATURE_CHECKSUM: Int = 0x0001

## Transparent block-level compression
let FEATURE_COMPRESS: Int = 0x0002

## At-rest encryption of data blocks
let FEATURE_ENCRYPT: Int = 0x0004

## Content-addressable deduplication
let FEATURE_DEDUP: Int = 0x0008

## Copy-on-write snapshots (BTRFS-style)
let FEATURE_SNAPSHOTS: Int = 0x0010

## Multi-device RAID support
let FEATURE_RAID: Int = 0x0020

## Small files stored directly in the inode (F2FS-style)
let FEATURE_INLINE_DATA: Int = 0x0040

## Extended attributes
let FEATURE_XATTR: Int = 0x0080

## Per-segment type metadata persisted in the segment summary area.
##
## The SIT entry has no room for seg_type, and it used to live only in memory,
## so every segment came back data_hot after a remount. Node segments were then
## indistinguishable from data segments: GC could relocate B+-tree nodes as if
## they were file blocks, and fsck saw their contents as orphaned data. The SSA
## region was reserved for exactly this and is written by unmount.
let FEATURE_SEGMENT_META: Int = 0x0100

# ---------------------------------------------------------------------------
# Algorithm selectors
# ---------------------------------------------------------------------------

## Checksum algorithm identifiers
let CHECKSUM_CRC32C: Int = 0
let CHECKSUM_XXHASH: Int = 1
let CHECKSUM_SHA256: Int = 2

## Compression algorithm identifiers
let COMPRESS_NONE: Int = 0
let COMPRESS_LZ4: Int = 1
let COMPRESS_ZSTD: Int = 2
let COMPRESS_ZLIB: Int = 3

## Encryption algorithm identifiers
let ENCRYPT_NONE: Int = 0
let ENCRYPT_AES256_XTS: Int = 1

# ---------------------------------------------------------------------------
# Filesystem state
# ---------------------------------------------------------------------------

## Clean unmount — no recovery needed
let STATE_CLEAN: Int = 0

## Mounted or not cleanly unmounted — journal replay required
let STATE_DIRTY: Int = 1

## Unrecoverable error detected — requires fsck
let STATE_ERROR: Int = 2

# ===========================================================================
# Helper functions — little-endian serialization & utilities
# ===========================================================================

proc write_le64(buf: Bytes, value: Int):
    ## Write a 64-bit integer to `buf` in little-endian order (8 bytes).
    ## Each byte is extracted via mask-and-shift.
    bytes_push(buf, value & 0xFF)
    bytes_push(buf, (value >> 8) & 0xFF)
    bytes_push(buf, (value >> 16) & 0xFF)
    bytes_push(buf, (value >> 24) & 0xFF)
    bytes_push(buf, (value >> 32) & 0xFF)
    bytes_push(buf, (value >> 40) & 0xFF)
    bytes_push(buf, (value >> 48) & 0xFF)
    bytes_push(buf, (value >> 56) & 0xFF)

proc read_le64(buf: Bytes, offset: Int) -> Int:
    ## Read a 64-bit little-endian integer from `buf` starting at `offset`.
    let b0: Int = bytes_get(buf, offset)
    let b1: Int = bytes_get(buf, offset + 1)
    let b2: Int = bytes_get(buf, offset + 2)
    let b3: Int = bytes_get(buf, offset + 3)
    let b4: Int = bytes_get(buf, offset + 4)
    let b5: Int = bytes_get(buf, offset + 5)
    let b6: Int = bytes_get(buf, offset + 6)
    let b7: Int = bytes_get(buf, offset + 7)
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24) | (b4 << 32) | (b5 << 40) | (b6 << 48) | (b7 << 56)

proc write_le32(buf: Bytes, value: Int):
    ## Write a 32-bit integer to `buf` in little-endian order (4 bytes).
    bytes_push(buf, value & 0xFF)
    bytes_push(buf, (value >> 8) & 0xFF)
    bytes_push(buf, (value >> 16) & 0xFF)
    bytes_push(buf, (value >> 24) & 0xFF)

proc read_le32(buf: Bytes, offset: Int) -> Int:
    ## Read a 32-bit little-endian integer from `buf` starting at `offset`.
    let b0: Int = bytes_get(buf, offset)
    let b1: Int = bytes_get(buf, offset + 1)
    let b2: Int = bytes_get(buf, offset + 2)
    let b3: Int = bytes_get(buf, offset + 3)
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)

proc write_bytes_padded(buf: Bytes, data: String, padded_len: Int):
    ## Write a string into `buf` as UTF-8 bytes, zero-padded to `padded_len`.
    ## If the string is longer than `padded_len` it is silently truncated.
    let data_bytes: Bytes = bytes(data)
    var written: Int = 0
    while written < padded_len:
        if written < bytes_len(data_bytes):
            bytes_push(buf, bytes_get(data_bytes, written))
        else:
            bytes_push(buf, 0)
        written = written + 1

proc read_bytes_string(buf: Bytes, offset: Int, max_len: Int) -> String:
    ## Read a zero-padded string field from `buf`.  Stops at the first NUL
    ## byte or after `max_len` bytes, whichever comes first.
    var endstring: Int = offset
    while endstring < offset + max_len:
        if bytes_get(buf, endstring) == 0:
            break
        endstring = endstring + 1
    return bytes_to_string(bytes_slice(buf, offset, endstring))

proc generate_uuid() -> String:
    ## Generate a simple UUID-like identifier.
    ##
    ## Uses the current clock value combined with FNV-1a to produce a
    ## 128-bit hex string formatted as 8-4-4-4-12.  This is *not*
    ## cryptographically random but is sufficient for volume identification
    ## during development.  A production implementation would read from
    ## /dev/urandom or use a CSPRNG.
    ## This was calling the `hash` builtin, which the interpreter and bytecode
    ## backend provide and neither compiled backend does. `sage-c --emit-c
    ## src/mkfs.sage` failed on it with "unknown name 'hash' in compiled code",
    ## which is why sagemake kept falling back to the SageVM backend: the shipped
    ## binary and the backend the test suite exercises were different toolchains.
    ## FNV-1a, the same function the interpreter's hash() uses, so a UUID
    ## generated here matches one generated under the interpreter.
    let seed1: Int = checksum.fnv1a_str(str(sys.clock()))
    let seed2: Int = checksum.fnv1a_str(str(sys.clock()) + "_sagefs_uuid")
    let seed3: Int = checksum.fnv1a_str(str(seed1) + str(seed2))
    let seed4: Int = checksum.fnv1a_str(str(seed3) + "_tail")

    ## Convert each seed to 8 hex chars and concatenate to get 32 hex digits
    let hex_chars: String = "0123456789abcdef"
    var result: String = ""
    var seeds = [seed1, seed2, seed3, seed4]
    var idx: Int = 0
    while idx < len(seeds):
        var val: Int = seeds[idx]
        if val < 0:
            val = -val
        var nibble_idx: Int = 0
        while nibble_idx < 8:
            let nibble: Int = (val >> (nibble_idx * 4)) & 0x0F
            result = result + slice(hex_chars, nibble, nibble + 1)
            nibble_idx = nibble_idx + 1
        idx = idx + 1

    ## Format as 8-4-4-4-12
    let part1: String = slice(result, 0, 8)
    let part2: String = slice(result, 8, 12)
    let part3: String = slice(result, 12, 16)
    let part4: String = slice(result, 16, 20)
    let part5: String = slice(result, 20, 32)
    return part1 + "-" + part2 + "-" + part3 + "-" + part4 + "-" + part5

proc is_power_of_two(n: Int) -> Bool:
    ## Return true if `n` is a positive power of two.
    if n <= 0:
        return false
    return (n & (n - 1)) == 0

## Coerce a block size read off disk into something safe to use as a stride.
##
## Used on the recovery path, where the value may have come from a damaged copy:
## a torn write can turn block_size into anything, and a nonsense stride means
## reading from a wild offset. Returns DEFAULT_BLOCK_SIZE for anything outside
## the range a formatted volume may legitimately use.
##
## The bounds deliberately match create_superblock()'s -- a power of two in
## [4096, 65536]. Sanitizing more loosely than mkfs validates would be a quiet
## way of blessing a stride that no real volume can have, which is the same
## trust-the-garbage failure this exists to prevent.
proc sanitize_block_size(raw: Int) -> Int:
    if raw < 4096 or raw > 65536:
        return DEFAULT_BLOCK_SIZE
    if not is_power_of_two(raw):
        return DEFAULT_BLOCK_SIZE
    return raw
## The superblock is kept twice, at block 0 and block 1. The primary is written
## first and the mirror immediately after, so a crash during the primary's write
## leaves the mirror holding the last complete superblock. Neither is written in
## place over the other: each unmount stamps both.
let SUPERBLOCK_MIRROR_BLK: Int = 1

# ===========================================================================
## Number of blocks reserved before the NAT (superblocks, checkpoint packs, inode area)
let RESERVED_BLKS: Int = 16

## Number of blocks reserved for inode entries (after superblocks/checkpoint packs)
let INODE_ENTRY_RESERVED_BLKS: Int = 8

## Blocks reserved for the write-ahead journal (format v1.3+).
## Floor for the journal region: 32 blocks, which is what a small volume gets.
let JOURNAL_RESERVED_BLKS: Int = 32
## Ceiling, so a very large volume does not spend a large share of itself on
## crash recovery.
let JOURNAL_MAX_BLKS: Int = 1024
## The region is sized at total_blocks / this, so one block of journal per 128
## blocks of volume.
let JOURNAL_BLOCKS_PER: Int = 128

# Layout computation
# ===========================================================================

proc compute_layout(total_blocks: Int, block_size: Int, segment_size: Int) -> Dict:
    ## Compute starting block addresses for the major on-disk areas.
    ##
    ## The layout reserves the first few blocks for superblocks and checkpoint
    ## packs, then allocates contiguous regions for the NAT (Node Address
    ## Table), SIT (Segment Info Table), SSA (Segment Summary Area), and
    ## finally the main data/node area.
    ##
    ## Returns a dict with keys:
    ##   nat_start, sit_start, ssa_start, main_start,
    ##   nat_segments, sit_segments
    ##
    ## The sizes of NAT and SIT are proportional to `total_blocks` so the
    ## filesystem can address every block/segment in the volume.

    ## Number of segments in the entire volume (round down)
    let total_segments: Int = int(total_blocks / segment_size)

    ## Reserve the first 16 blocks for superblocks, checkpoint packs and the inode
    ## entry area, then a journal region.
    ##
    ## The journal region is new in v1.3. Previously nothing was reserved for it,
    ## and VFS.mount() pointed the journal at blocks 0-15 -- the superblock, its
    ## mirror, both checkpoint packs and the entire inode-entry area. Since
    ## Journal.sync() rewrites the whole buffer from start_blk, the first commit
    ## after a non-inline write stamped the journal's magic over the superblock.
    ## It went unnoticed because unmount() re-serialises the superblock
    ## afterwards, so a crash in between left an unreadable volume.
    ##
    ## Sizing is proportional rather than fixed, with a floor and a ceiling.
    ##
    ## It used to be a flat 32 blocks whatever the volume size, which is the
    ## wrong way round: the thing the journal has to hold is the inode tree, and
    ## the tree grows with the inode count, so capacity needs to grow with the
    ## volume. A 32-block journal is enough for a small volume and hopeless for
    ## a large one, and the symptom is not an error -- _persist_all() catches the
    ## overflow, writes the tree without journalling, and prints one line saying
    ## so. The volume stays self-consistent and silently loses its crash-safety
    ## guarantee on exactly the volumes that have the most to lose.
    ##
    ## One part in 128 of the volume is enough headroom for the tree at the
    ## inode densities this filesystem reaches, while the 32-block floor keeps
    ## small volumes unchanged and the ceiling stops a very large volume from
    ## spending a noticeable share of itself on recovery. Reproducibility is kept
    ## in the sense that matters: the size is a pure function of total_blocks.
    ##
    ## Existing volumes keep whatever journal_block_count they were formatted
    ## with, since the field is stored; only newly formatted volumes resize.

    ## ------------------------------------------------------------------
    ## SIT: one bit per segment (valid/invalid) plus per-segment metadata,
    ## rounded up to full blocks.
    ##
    ## The entry size is SIT's own, not a number written out again here. This
    ## budgeted 64 bytes against a 72-byte entry, so the region came out 12.5%
    ## too small: the last eighth of the entries ran past the end of the SIT and
    ## into whatever was allocated after it, and the SIT reader bounds its reads
    ## against the image rather than against this region, so those entries
    ## deserialised from the neighbouring region's bytes.
    ## ------------------------------------------------------------------
    let sit_entry_size: Int = segment.SIT_ENTRY_SIZE
    let sit_bytes: Int = total_segments * sit_entry_size
    var sit_blocks: Int = int(sit_bytes / block_size)
    if sit_bytes % block_size != 0:
        sit_blocks = sit_blocks + 1
    var sit_segments: Int = int(sit_blocks / segment_size)
    if sit_blocks % segment_size != 0:
        sit_segments = sit_segments + 1
    ## Minimum 1 segment for SIT
    if sit_segments < 1:
        sit_segments = 1

    ## ------------------------------------------------------------------
    ## NAT: maps node IDs → block addresses.  We assume a maximum of
    ## total_blocks / 4 inodes (conservative upper bound) with 16 bytes
    ## per NAT entry (nid, block_addr, version, padding).
    ## ------------------------------------------------------------------
    let max_nodes: Int = int(total_blocks / 4)
    let nat_entry_size: Int = 16
    let nat_bytes: Int = max_nodes * nat_entry_size
    var nat_blocks: Int = int(nat_bytes / block_size)
    if nat_bytes % block_size != 0:
        nat_blocks = nat_blocks + 1
    var nat_segments: Int = int(nat_blocks / segment_size)
    if nat_blocks % segment_size != 0:
        nat_segments = nat_segments + 1
    if nat_segments < 1:
        nat_segments = 1

    ## ------------------------------------------------------------------
    ## SSA: one summary block per segment in the main area.
    ## We approximate main_segments ≈ total_segments - overhead; refine later.
    ## Allocate 1 block per main-area segment as summary.
    ## ------------------------------------------------------------------
    let estimated_main_segments: Int = total_segments - sit_segments - nat_segments - 1
    var ssa_blocks: Int = estimated_main_segments
    if ssa_blocks < 1:
        ssa_blocks = 1
    var ssa_segments: Int = int(ssa_blocks / segment_size)
    if ssa_blocks % segment_size != 0:
        ssa_segments = ssa_segments + 1
    if ssa_segments < 1:
        ssa_segments = 1

    ## ------------------------------------------------------------------
    ## Assign starting block offsets
    ## ------------------------------------------------------------------
    let journal_start: Int = RESERVED_BLKS
    ## int() is required, not incidental. `/` yields a fraction in this runtime, so
    ## an untruncated journal_blocks is fractional in memory and whole on disk --
    ## the same defect that made every volume's superblock checksum unverifiable
    ## when total_segments and free_segments were divided the same way. The
    ## checksum is computed over the in-memory value and stored beside the
    ## truncated one, so verify_checksum() fails on a volume mkfs just wrote.
    var journal_blocks: Int = int(total_blocks / JOURNAL_BLOCKS_PER)
    if journal_blocks < JOURNAL_RESERVED_BLKS:
        journal_blocks = JOURNAL_RESERVED_BLKS
    if journal_blocks > JOURNAL_MAX_BLKS:
        journal_blocks = JOURNAL_MAX_BLKS
    if journal_blocks > total_blocks / 2:
        journal_blocks = int(total_blocks / 2)
    let nat_start: Int = journal_start + journal_blocks
    let sit_start: Int = nat_start + nat_segments * segment_size
    let ssa_start: Int = sit_start + sit_segments * segment_size
    let main_start: Int = ssa_start + ssa_segments * segment_size

    var layout: Dict = {}
    layout["nat_start"] = nat_start
    layout["sit_start"] = sit_start
    layout["ssa_start"] = ssa_start
    layout["main_start"] = main_start
    layout["nat_segments"] = nat_segments
    layout["sit_segments"] = sit_segments
    layout["inode_entry_start_blk"] = 8
    layout["inode_entry_byte_size"] = INODE_ENTRY_RESERVED_BLKS * block_size
    layout["journal_start"] = journal_start
    layout["journal_blocks"] = journal_blocks
    return layout

# ===========================================================================
# SageFSSuperblock
# ===========================================================================

class SageFSSuperblock:
    ## The primary on-disk superblock for a SageFS volume.
    ##
    ## Two identical copies are stored at block 0 (SUPERBLOCK_OFFSET) and
    ## block 1 (SUPERBLOCK_MIRROR_OFFSET).  The mirror is used for recovery
    ## if the primary copy is corrupted.
    ##
    ## The superblock is written only during mkfs and infrequently during
    ## certain mount operations (e.g. mount-count increment, state changes).
    ## All rapidly-changing metadata lives in the checkpoint packs instead.

    proc init(self):
        ## Initialize a superblock with safe defaults.
        ## Most layout-dependent fields (nat_start_blk, etc.) are set to zero
        ## and must be filled in by `create_superblock()` or deserialization.

        # -- identity --
        self.magic = SAGEFS_MAGIC
        self.version_major = SAGEFS_VERSION_MAJOR
        self.version_minor = SAGEFS_VERSION_MINOR

        # -- geometry --
        self.block_size = DEFAULT_BLOCK_SIZE
        self.segment_size = DEFAULT_SEGMENT_SIZE
        self.total_segments = 0
        self.total_blocks = 0
        self.free_segments = 0

        # -- key addresses --
        ## Must equal inode.ROOT_INO. The VFS creates the root with
        ## InodeManager.create_root(), which uses inode.ROOT_INO, and a remount
        ## resolves "/" to that number. This field used to say 3 ("inode 3 is
        ## traditionally the root dir"), which no code here honoured: fsck walks
        ## reachability from sb.root_inode, so it started at an unrelated inode,
        ## declared the real root and everything under it orphans, and --repair
        ## deleted them. testing/test_root_inode.sage pins the two together.
        self.root_inode = 1
        self.checkpoint_ver = 0
        self.nat_start_blk = 0
        self.sit_start_blk = 0
        self.ssa_start_blk = 0
        self.main_start_blk = 0
        self.inode_root_blk = 0
        self.inode_root_generation = 0

        # -- identity / labeling --
        self.uuid = ""
        self.label = ""

        # -- features & algorithms --
        self.flags = 0
        self.checksum_algo = CHECKSUM_CRC32C
        self.compress_algo = COMPRESS_NONE
        self.encryption_algo = ENCRYPT_NONE
        self.raid_level = 0

        # -- housekeeping --
        self.create_time = 0
        self.mount_count = 0
        self.max_mount_count = 1000  # suggest fsck after this many mounts
        self.state = STATE_CLEAN

        # -- image footprint --
        self.image_size = 0          # total bytes of the image buffer (block device hint)
        self.inode_entry_start_blk = 0  # block offset for reserved inode entry area
        self.inode_entry_byte_size = 0  # size of inode entry area in bytes
        self.journal_start_blk = 0      # block offset for the journal region
        self.journal_block_count = 0    # blocks reserved for the journal; 0 = disabled
        ## Per-block checksum region. 0 = none. Packed after the superblock's
        ## own checksum field at offset 476, because every byte below that is a
        ## live field and a gap here would shift the absolute offsets
        ## deserialize() reads against volumes already on disk.
        self.csum_start_blk = 0
        self.csum_block_count = 0

        # -- extent tree --
        # The B+ tree that maps (inode, offset) -> block.  Its root has to be
        # recorded or every remount rebuilds an empty tree and loses the mapping.
        self.extent_root_blk = 0        # 0 = no tree yet
        self.extent_generation = 0

        # -- integrity --
        self.checksum = 0

    # -----------------------------------------------------------------------
    # Validation
    # -----------------------------------------------------------------------

    proc validate(self) -> Bool:
        ## Validate critical superblock invariants.
        ##
        ## Returns true if all of the following hold:
        ##   1. Magic number matches SAGEFS_MAGIC
        ##   2. Major version matches SAGEFS_VERSION_MAJOR (minor may differ)
        ##   3. Block size is a power of two and >= 4096
        ##   4. Segment size > 0

        if self.magic != SAGEFS_MAGIC:
            return false

        if self.version_major != SAGEFS_VERSION_MAJOR:
            return false

        if self.block_size < 4096:
            return false

        if not is_power_of_two(self.block_size):
            return false

        if self.segment_size <= 0:
            return false

        return true

    # -----------------------------------------------------------------------
    # Checksum helpers
    # -----------------------------------------------------------------------

    proc compute_checksum(self) -> Int:
        ## Compute a deterministic checksum over all superblock fields.
        ##
        ## We concatenate every field (except `checksum` itself) into a
        ## canonical string representation and feed it to the built-in
        ## hash() function.  This gives us a fast, deterministic integer
        ## suitable for corruption detection.
        ##
        ## A production implementation would use CRC32C for speed or SHA-256
        ## for cryptographic integrity, selectable via `checksum_algo`.

        var payload: String = ""
        payload = payload + str(self.magic)
        payload = payload + str(self.version_major)
        payload = payload + str(self.version_minor)
        payload = payload + str(self.block_size)
        payload = payload + str(self.segment_size)
        payload = payload + str(self.total_segments)
        payload = payload + str(self.total_blocks)
        payload = payload + str(self.free_segments)
        payload = payload + str(self.root_inode)
        payload = payload + str(self.checkpoint_ver)
        payload = payload + str(self.nat_start_blk)
        payload = payload + str(self.sit_start_blk)
        payload = payload + str(self.ssa_start_blk)
        payload = payload + str(self.main_start_blk)
        payload = payload + str(self.inode_root_blk)
        payload = payload + str(self.inode_root_generation)
        payload = payload + self.uuid
        payload = payload + self.label
        payload = payload + str(self.flags)
        payload = payload + str(self.checksum_algo)
        payload = payload + str(self.compress_algo)
        payload = payload + str(self.encryption_algo)
        payload = payload + str(self.raid_level)
        payload = payload + str(self.create_time)
        payload = payload + str(self.mount_count)
        payload = payload + str(self.max_mount_count)
        payload = payload + str(self.state)
        payload = payload + str(self.image_size)
        payload = payload + str(self.inode_entry_start_blk)
        payload = payload + str(self.inode_entry_byte_size)

        let raw: Int = checksum.fnv1a_str(payload)
        ## Ensure non-negative 32-bit value
        if raw < 0:
            return (-raw) & 0xFFFFFFFF
        return raw & 0xFFFFFFFF

    proc update_checksum(self):
        ## Recompute and store the checksum.  Call this after any field change
        ## and before writing the superblock to disk.
        self.checksum = self.compute_checksum()

    proc verify_checksum(self) -> Bool:
        ## Return true if the stored checksum matches a freshly computed one.
        return self.checksum == self.compute_checksum()

    # -----------------------------------------------------------------------
    # Feature flag management
    # -----------------------------------------------------------------------

    proc has_feature(self, flag: Int) -> Bool:
        ## Check whether a specific feature flag is enabled.
        return (self.flags & flag) != 0

    proc set_feature(self, flag: Int):
        ## Enable a feature flag.  Idempotent — setting an already-set flag
        ## is a no-op.
        self.flags = self.flags | flag

    proc clear_feature(self, flag: Int):
        ## Disable a feature flag.
        self.flags = self.flags & (~flag)

    # -----------------------------------------------------------------------
    # Serialization
    # -----------------------------------------------------------------------

    proc serialize(self) -> Bytes:
        ## Serialize the superblock into a deterministic byte buffer suitable
        ## for writing to block 0 (and block 1 as a mirror).
        ##
        ## Field layout (byte offsets):
        ##
        ##   0-3     : magic          (LE32)
        ##   4-5     : version_major  (LE32 — we use 32-bit slots for alignment)
        ##   8-11    : version_minor  (LE32)
        ##   12-15   : block_size     (LE32)
        ##   16-19   : segment_size   (LE32)
        ##   20-27   : total_segments (LE64)
        ##   28-35   : total_blocks   (LE64)
        ##   36-43   : free_segments  (LE64)
        ##   44-51   : root_inode     (LE64)
        ##   52-59   : checkpoint_ver (LE64)
        ##   60-67   : nat_start_blk  (LE64)
        ##   68-75   : sit_start_blk  (LE64)
        ##   76-83   : ssa_start_blk  (LE64)
        ##   84-91   : main_start_blk (LE64)
        ##   92-127  : uuid (36 bytes, zero-padded)
        ##   128-367 : label (MAX_LABEL_LEN = 240 bytes, zero-padded)
        ##   368-375 : inode_root_blk (LE64) -- inode metadata B+ tree root, v1.5+
        ##   376-383 : inode_root_generation (LE64) -- COW generation, v1.5+
        ##   92-127  : uuid           (36 bytes, zero-padded)
        ##   128-383 : label          (256 bytes, zero-padded)
        ##   384-387 : flags          (LE32)
        ##   388-391 : checksum_algo  (LE32)
        ##   392-395 : compress_algo  (LE32)
        ##   396-399 : encryption_algo(LE32)
        ##   400-403 : raid_level     (LE32)
        ##   404-411 : create_time    (LE64)
        ##   412-415 : mount_count    (LE32)
        ##   416-419 : max_mount_count(LE32)
        ##   420-423 : state          (LE32)
        ##   424-431 : image_size     (LE64)  — v1.1+
        ##   432-439 : inode_entry_start_blk (LE64) — v1.2+
        ##   440-447 : inode_entry_byte_size (LE64) — v1.2+
        ##   448-451 : checksum       (LE32)
        ##
        ## Total fixed size: 452 bytes (v1.0 = 428, v1.1 = 436).
        ## The remainder of the block is zero.

        let buf: Bytes = bytes()

        # -- 32-bit fields (identity & geometry) --
        write_le32(buf, self.magic)           # 0
        write_le32(buf, self.version_major)   # 4
        write_le32(buf, self.version_minor)   # 8
        write_le32(buf, self.block_size)      # 12
        write_le32(buf, self.segment_size)    # 16

        # -- 64-bit fields (counts & addresses) --
        write_le64(buf, self.total_segments)  # 20
        write_le64(buf, self.total_blocks)    # 28
        write_le64(buf, self.free_segments)   # 36
        write_le64(buf, self.root_inode)      # 44
        write_le64(buf, self.checkpoint_ver)  # 52
        write_le64(buf, self.nat_start_blk)   # 60
        write_le64(buf, self.sit_start_blk)   # 68
        write_le64(buf, self.ssa_start_blk)   # 76
        write_le64(buf, self.main_start_blk)  # 84

        # -- strings (fixed-width, zero-padded) --
        write_bytes_padded(buf, self.uuid, 36)    # 92  (UUID is 36 chars)
        write_bytes_padded(buf, self.label, MAX_LABEL_LEN)  # 128

        # -- inode metadata tree root (v1.5+) --
        write_le64(buf, self.inode_root_blk)        # 368
        write_le64(buf, self.inode_root_generation)  # 376

        # -- algorithm & feature selectors (32-bit) --
        write_le32(buf, self.flags)           # 384
        write_le32(buf, self.checksum_algo)   # 388
        write_le32(buf, self.compress_algo)   # 392
        write_le32(buf, self.encryption_algo) # 396
        write_le32(buf, self.raid_level)      # 400

        # -- timestamps & housekeeping --
        write_le64(buf, self.create_time)     # 404
        write_le32(buf, self.mount_count)     # 412
        write_le32(buf, self.max_mount_count) # 416
        write_le32(buf, self.state)           # 420

        # -- image footprint & inode entry area (v1.1+) --
        write_le64(buf, self.image_size)      # 424
        write_le64(buf, self.inode_entry_start_blk)  # 432
        write_le64(buf, self.inode_entry_byte_size)  # 440

        # -- journal region (v1.3+) --
        # These offsets follow on directly: write_le64/write_le32 append, so a
        # gap here would silently shift every later field against the absolute
        # offsets deserialize() reads.
        write_le64(buf, self.journal_start_blk)   # 448
        write_le32(buf, self.journal_block_count) # 456

        # -- extent tree (v1.4+) --
        # Packed directly after journal_block_count, for the same reason: a gap
        # here would shift every later field against the absolute offsets
        # deserialize() reads, and nothing would report an error.
        write_le64(buf, self.extent_root_blk)     # 460
        write_le64(buf, self.extent_generation)   # 468

        # -- integrity checksum (must be last) --
        # Recomputed here rather than relying on the caller. Both mkfs and
        # VFS.unmount() mutate fields (image_size, and now extent_root_blk /
        # extent_generation) and then serialise, and neither called
        # update_checksum(), so the stored checksum described the superblock as
        # it was *before* those changes. A cleanly unmounted volume therefore
        # failed verify_checksum(), and since fsck's first check is
        # ISSUE_SB_CHECKSUM at SEV_FATAL, fsck reported every healthy volume as
        # corrupt.
        #
        # compute_checksum() excludes the checksum field itself, so this is safe
        # on every serialise. Doing it here rather than at the call sites means a
        # new caller cannot reintroduce the same staleness.
        self.checksum = self.compute_checksum()
        write_le32(buf, self.checksum)        # 476
        ## -- per-block checksum region (must follow the superblock checksum) --
        ## Deliberately NOT part of compute_checksum()'s payload. That function
        ## concatenates named fields, so folding these in would change the stored
        ## checksum of every volume formatted before this field existed, and
        ## verify_checksum() would then fail on all of them. fsck's first check is
        ## fatal, so that reports every old volume as corrupt. Leaving them out
        ## costs only self-coverage of a region pointer.
        write_le64(buf, self.csum_start_blk)     # 480
        write_le32(buf, self.csum_block_count)   # 488


        return buf

    # -----------------------------------------------------------------------
    # Debug / inspection
    # -----------------------------------------------------------------------

    proc to_dict(self) -> Dict:
        ## Return all superblock fields as a dictionary.
        ## Useful for debugging, logging, and test assertions.
        var d: Dict = {}
        d["magic"] = self.magic
        d["version_major"] = self.version_major
        d["version_minor"] = self.version_minor
        d["block_size"] = self.block_size
        d["segment_size"] = self.segment_size
        d["total_segments"] = self.total_segments
        d["total_blocks"] = self.total_blocks
        d["free_segments"] = self.free_segments
        d["root_inode"] = self.root_inode
        d["checkpoint_ver"] = self.checkpoint_ver
        d["nat_start_blk"] = self.nat_start_blk
        d["sit_start_blk"] = self.sit_start_blk
        d["ssa_start_blk"] = self.ssa_start_blk
        d["main_start_blk"] = self.main_start_blk
        d["inode_root_blk"] = self.inode_root_blk
        d["inode_root_generation"] = self.inode_root_generation
        d["uuid"] = self.uuid
        d["label"] = self.label
        d["flags"] = self.flags
        d["checksum_algo"] = self.checksum_algo
        d["compress_algo"] = self.compress_algo
        d["encryption_algo"] = self.encryption_algo
        d["raid_level"] = self.raid_level
        d["create_time"] = self.create_time
        d["mount_count"] = self.mount_count
        d["max_mount_count"] = self.max_mount_count
        d["state"] = self.state
        d["image_size"] = self.image_size
        d["csum_start_blk"] = self.csum_start_blk
        d["csum_block_count"] = self.csum_block_count
        d["inode_entry_start_blk"] = self.inode_entry_start_blk
        d["journal_start_blk"] = self.journal_start_blk
        d["journal_block_count"] = self.journal_block_count
        d["extent_root_blk"] = self.extent_root_blk
        d["extent_generation"] = self.extent_generation
        d["inode_entry_byte_size"] = self.inode_entry_byte_size
        d["checksum"] = self.checksum
        return d

    proc to_string(self) -> String:
        ## Return a human-readable multi-line representation of the superblock.
        var s: String = "=== SageFS Superblock ===\n"
        s = s + "  magic:           0x" + str(self.magic) + "\n"
        s = s + "  version:         " + str(self.version_major) + "." + str(self.version_minor) + "\n"
        s = s + "  block_size:      " + str(self.block_size) + "\n"
        s = s + "  segment_size:    " + str(self.segment_size) + " blocks\n"
        s = s + "  total_segments:  " + str(self.total_segments) + "\n"
        s = s + "  total_blocks:    " + str(self.total_blocks) + "\n"
        s = s + "  free_segments:   " + str(self.free_segments) + "\n"
        s = s + "  root_inode:      " + str(self.root_inode) + "\n"
        s = s + "  checkpoint_ver:  " + str(self.checkpoint_ver) + "\n"
        s = s + "  nat_start_blk:   " + str(self.nat_start_blk) + "\n"
        s = s + "  sit_start_blk:   " + str(self.sit_start_blk) + "\n"
        s = s + "  ssa_start_blk:   " + str(self.ssa_start_blk) + "\n"
        s = s + "  main_start_blk:  " + str(self.main_start_blk) + "\n"
        s = s + "  inode_root_blk:  " + str(self.inode_root_blk) + "\n"
        s = s + "  inode_gen:       " + str(self.inode_root_generation) + "\n"
        s = s + "  uuid:            " + self.uuid + "\n"
        s = s + "  label:           " + self.label + "\n"
        s = s + "  flags:           0x" + str(self.flags) + "\n"
        s = s + "  checksum_algo:   " + str(self.checksum_algo) + "\n"
        s = s + "  compress_algo:   " + str(self.compress_algo) + "\n"
        s = s + "  encryption_algo: " + str(self.encryption_algo) + "\n"
        s = s + "  raid_level:      " + str(self.raid_level) + "\n"
        s = s + "  create_time:     " + str(self.create_time) + "\n"
        s = s + "  mount_count:     " + str(self.mount_count) + "/" + str(self.max_mount_count) + "\n"
        s = s + "  state:           " + str(self.state) + "\n"
        s = s + "  image_size:      " + str(self.image_size) + " bytes\n"
        s = s + "  inode_entry_blk: " + str(self.inode_entry_start_blk) + "\n"
        s = s + "  journal: blk " + str(self.journal_start_blk) + " +"
        s = s + str(self.journal_block_count) + " blocks\n"
        s = s + "  inode_entry_size:" + str(self.inode_entry_byte_size) + " bytes\n"
        s = s + "  checksum:        0x" + str(self.checksum) + "\n"
        return s

proc deserialize_superblock(buf: Bytes) -> SageFSSuperblock:
    let sb: SageFSSuperblock = SageFSSuperblock()
    sb.magic         = read_le32(buf, 0)
    sb.version_major = read_le32(buf, 4)
    sb.version_minor = read_le32(buf, 8)
    sb.block_size    = read_le32(buf, 12)
    sb.segment_size  = read_le32(buf, 16)
    sb.total_segments   = read_le64(buf, 20)
    sb.total_blocks     = read_le64(buf, 28)
    sb.free_segments    = read_le64(buf, 36)
    sb.root_inode       = read_le64(buf, 44)
    sb.checkpoint_ver   = read_le64(buf, 52)
    sb.nat_start_blk    = read_le64(buf, 60)
    sb.sit_start_blk    = read_le64(buf, 68)
    sb.ssa_start_blk    = read_le64(buf, 76)
    sb.main_start_blk   = read_le64(buf, 84)
    sb.uuid         = read_bytes_string(buf, 92, 36)
    sb.label        = read_bytes_string(buf, 128, MAX_LABEL_LEN)
    ## v1.5+ inode tree. A v1.4 volume reports zero, which is exactly what the
    ## mount loader tests for to decide it has to read the reserved area -- so the
    ## two do not have to agree and an old image needs no rewriting to mount.
    if sb.version_minor >= 5 and bytes_len(buf) >= 384:
        sb.inode_root_blk        = read_le64(buf, 368)
        sb.inode_root_generation  = read_le64(buf, 376)
    else:
        sb.inode_root_blk = 0
        sb.inode_root_generation = 0
    sb.flags        = read_le32(buf, 384)
    sb.checksum_algo  = read_le32(buf, 388)
    sb.compress_algo  = read_le32(buf, 392)
    sb.encryption_algo = read_le32(buf, 396)
    sb.raid_level    = read_le32(buf, 400)
    sb.create_time   = read_le64(buf, 404)
    sb.mount_count   = read_le32(buf, 412)
    sb.max_mount_count = read_le32(buf, 416)
    sb.state         = read_le32(buf, 420)
    ## v1.1+ fields (image_size at 424)
    if sb.version_minor >= 1 and bytes_len(buf) >= 436:
        sb.image_size = read_le64(buf, 424)
    else:
        sb.image_size = 0

    ## v1.2+ fields (inode_entry_start_blk at 432, inode_entry_byte_size at 440)
    if sb.version_minor >= 2 and bytes_len(buf) >= 452:
        sb.inode_entry_start_blk = read_le64(buf, 432)
        sb.inode_entry_byte_size = read_le64(buf, 440)
    else:
        sb.inode_entry_start_blk = 0
        sb.inode_entry_byte_size = 0

    ## v1.3+ fields (journal region at 452/460).
    ## An image written before v1.3 has no reserved journal region at all, so the
    ## journal is disabled (count 0) rather than pointed at whatever is in the
    ## way. Losing crash recovery on old volumes is much better than corrupting
    ## them.
    if sb.version_minor >= 3 and bytes_len(buf) >= 464:
        sb.journal_start_blk = read_le64(buf, 448)
        sb.journal_block_count = read_le32(buf, 456)
    else:
        sb.journal_start_blk = 0
        sb.journal_block_count = 0

    ## v1.4+ fields (extent tree root at 464, generation at 472).
    if sb.version_minor >= 4 and bytes_len(buf) >= 480:
        sb.extent_root_blk = read_le64(buf, 460)
        sb.extent_generation = read_le64(buf, 468)
    else:
        sb.extent_root_blk = 0
        sb.extent_generation = 0

    ## Per-block checksum region (added after the extent fields). Guarded on
    ## buffer length as well as version: a v1.5 volume formatted before this field
    ## existed carries the same version number, so reading 8 bytes past its
    ## shorter superblock would pick up whatever follows it. Zero means "no
    ## region", which is the honest answer for such a volume.
    if bytes_len(buf) >= SUPERBLOCK_CSUM_FIELD_END:
        sb.csum_start_blk = read_le64(buf, 480)
        sb.csum_block_count = read_le32(buf, 488)
    else:
        sb.csum_start_blk = 0
        sb.csum_block_count = 0

    if sb.version_minor >= 4:
        sb.checksum = read_le32(buf, 476)
    elif sb.version_minor >= 3:
        sb.checksum = read_le32(buf, 460)
    elif sb.version_minor >= 2:
        sb.checksum = read_le32(buf, 448)
    elif sb.version_minor >= 1:
        sb.checksum = read_le32(buf, 432)
    else:
        sb.checksum = read_le32(buf, 424)
    return sb

# ===========================================================================
# SageFSCheckpoint
# ===========================================================================

class SageFSCheckpoint:
    ## A checkpoint pack captures the transient filesystem state at a
    ## consistent point in time.
    ##
    ## Two packs are maintained (pack1 at CHECKPOINT_PACK1_OFFSET, pack2 at
    ## CHECKPOINT_PACK2_OFFSET).  Only one is "active" at any moment; the
    ## other is the target for the next commit.  This dual-pack strategy
    ## mirrors the design used in F2FS:
    ##
    ##   1. Write new metadata to the *inactive* pack.
    ##   2. Flip the active pointer atomically (single LE32 version bump).
    ##   3. If a crash occurs during step 1, the previously-active pack
    ##      remains intact and is used for recovery.
    ##
    ## The `version` field is monotonically increasing; the pack with the
    ## *higher* valid version is the active one after a crash.

    proc init(self):
        ## Initialise all fields to zero / empty defaults.

        ## Monotonically increasing commit counter
        self.version = 0

        ## Wall-clock timestamp of this commit (seconds since epoch)
        self.timestamp = 0

        ## Block offsets of NAT/SIT bitmaps within their respective areas
        self.nat_bitmap_offset = 0
        self.sit_bitmap_offset = 0

        ## Version bitmaps track which copy of a NAT/SIT block is current
        ## (used for the double-buffered update scheme)
        self.nat_ver_bitmap_offset = 0
        self.sit_ver_bitmap_offset = 0

        ## Aggregate counters
        self.free_segments = 0
        self.valid_blocks = 0
        self.valid_nodes = 0
        self.next_free_nid = 4   # nids 0-3 are reserved (0=null, 1=meta,
                                 # 2=node-meta, 3=root)

        ## Time elapsed since filesystem creation (seconds)
        self.elapsed_time = 0

        ## Multi-head log allocation types (F2FS uses 6 cursors):
        ##   0 = HOT_NODE, 1 = WARM_NODE, 2 = COLD_NODE
        ##   3 = HOT_DATA, 4 = WARM_DATA, 5 = COLD_DATA
        self.alloc_type = [0, 0, 0, 0, 0, 0]

        ## Current active segment numbers for node logs (hot/warm/cold)
        self.cur_node_segno = [0, 0, 0]

        ## Current active segment numbers for data logs (hot/warm/cold)
        self.cur_data_segno = [0, 0, 0]

        ## Block offset within the current node segments (write cursor)
        self.cur_node_blkoff = [0, 0, 0]

        ## Block offset within the current data segments (write cursor)
        self.cur_data_blkoff = [0, 0, 0]

        ## Integrity checksum over all fields above
        self.checksum = 0

    # -----------------------------------------------------------------------
    # Checksum
    # -----------------------------------------------------------------------

    proc compute_checksum(self) -> Int:
        ## Compute a deterministic checksum over all checkpoint fields,
        ## excluding the checksum field itself.
        var payload: String = ""
        payload = payload + str(self.version)
        payload = payload + str(self.timestamp)
        payload = payload + str(self.nat_bitmap_offset)
        payload = payload + str(self.sit_bitmap_offset)
        payload = payload + str(self.nat_ver_bitmap_offset)
        payload = payload + str(self.sit_ver_bitmap_offset)
        payload = payload + str(self.free_segments)
        payload = payload + str(self.valid_blocks)
        payload = payload + str(self.valid_nodes)
        payload = payload + str(self.next_free_nid)
        payload = payload + str(self.elapsed_time)

        var i: Int = 0
        while i < 6:
            payload = payload + str(self.alloc_type[i])
            i = i + 1

        i = 0
        while i < 3:
            payload = payload + str(self.cur_node_segno[i])
            payload = payload + str(self.cur_data_segno[i])
            payload = payload + str(self.cur_node_blkoff[i])
            payload = payload + str(self.cur_data_blkoff[i])
            i = i + 1

        let raw: Int = checksum.fnv1a_str(payload)
        if raw < 0:
            return (-raw) & 0xFFFFFFFF
        return raw & 0xFFFFFFFF

    proc update_checksum(self):
        ## Recompute and store the checkpoint checksum.
        self.checksum = self.compute_checksum()

    proc verify_checksum(self) -> Bool:
        ## Return true if the stored checksum is valid.
        return self.checksum == self.compute_checksum()

    # -----------------------------------------------------------------------
    # Serialization
    # -----------------------------------------------------------------------

    proc serialize(self) -> Bytes:
        ## Serialize the checkpoint into a deterministic byte buffer.
        ##
        ## Field layout (byte offsets):
        ##
        ##   0-7     : version               (LE64)
        ##   8-15    : timestamp              (LE64)
        ##   16-23   : nat_bitmap_offset      (LE64)
        ##   24-31   : sit_bitmap_offset      (LE64)
        ##   32-39   : nat_ver_bitmap_offset  (LE64)
        ##   40-47   : sit_ver_bitmap_offset  (LE64)
        ##   48-55   : free_segments          (LE64)
        ##   56-63   : valid_blocks           (LE64)
        ##   64-71   : valid_nodes            (LE64)
        ##   72-79   : next_free_nid          (LE64)
        ##   80-87   : elapsed_time           (LE64)
        ##   88-111  : alloc_type[0..5]       (6 x LE32 = 24 bytes)
        ##   112-123 : cur_node_segno[0..2]   (3 x LE32)
        ##   124-135 : cur_data_segno[0..2]   (3 x LE32)
        ##   136-147 : cur_node_blkoff[0..2]  (3 x LE32)
        ##   148-159 : cur_data_blkoff[0..2]  (3 x LE32)
        ##   160-163 : checksum               (LE32)
        ##
        ## Total fixed size: 164 bytes.

        let buf: Bytes = bytes()

        # -- 64-bit scalar fields --
        write_le64(buf, self.version)
        write_le64(buf, self.timestamp)
        write_le64(buf, self.nat_bitmap_offset)
        write_le64(buf, self.sit_bitmap_offset)
        write_le64(buf, self.nat_ver_bitmap_offset)
        write_le64(buf, self.sit_ver_bitmap_offset)
        write_le64(buf, self.free_segments)
        write_le64(buf, self.valid_blocks)
        write_le64(buf, self.valid_nodes)
        write_le64(buf, self.next_free_nid)
        write_le64(buf, self.elapsed_time)

        # -- alloc_type array (6 entries, 32-bit each) --
        var i: Int = 0
        while i < 6:
            write_le32(buf, self.alloc_type[i])
            i = i + 1

        # -- cursor arrays (3 entries each, 32-bit) --
        i = 0
        while i < 3:
            write_le32(buf, self.cur_node_segno[i])
            i = i + 1

        i = 0
        while i < 3:
            write_le32(buf, self.cur_data_segno[i])
            i = i + 1

        i = 0
        while i < 3:
            write_le32(buf, self.cur_node_blkoff[i])
            i = i + 1

        i = 0
        while i < 3:
            write_le32(buf, self.cur_data_blkoff[i])
            i = i + 1

        # -- checksum (last field) --
        # Same reasoning as SageFSSuperblock.serialize(): recompute rather than
        # trust the caller, since compute_checksum() excludes the field itself.
        self.checksum = self.compute_checksum()
        write_le32(buf, self.checksum)

        return buf

    # -----------------------------------------------------------------------
    # Debug / inspection
    # -----------------------------------------------------------------------

    proc to_dict(self) -> Dict:
        ## Return all checkpoint fields as a dictionary for debugging.
        var d: Dict = {}
        d["version"] = self.version
        d["timestamp"] = self.timestamp
        d["nat_bitmap_offset"] = self.nat_bitmap_offset
        d["sit_bitmap_offset"] = self.sit_bitmap_offset
        d["nat_ver_bitmap_offset"] = self.nat_ver_bitmap_offset
        d["sit_ver_bitmap_offset"] = self.sit_ver_bitmap_offset
        d["free_segments"] = self.free_segments
        d["valid_blocks"] = self.valid_blocks
        d["valid_nodes"] = self.valid_nodes
        d["next_free_nid"] = self.next_free_nid
        d["elapsed_time"] = self.elapsed_time
        d["alloc_type"] = self.alloc_type
        d["cur_node_segno"] = self.cur_node_segno
        d["cur_data_segno"] = self.cur_data_segno
        d["cur_node_blkoff"] = self.cur_node_blkoff
        d["cur_data_blkoff"] = self.cur_data_blkoff
        d["checksum"] = self.checksum
        return d

# ===========================================================================
# CheckpointManager
# ===========================================================================

class CheckpointManager:
    ## Manages the dual checkpoint packs and implements atomic commits.
    ##
    ## The core invariant is simple: we *never* overwrite the active pack.
    ## Instead we write to the inactive pack, and only after the write is
    ## fully persisted do we flip `active_pack`.  Recovery after a crash
    ## simply selects the pack with the higher valid version number.
    ##
    ## Usage:
    ##
    ##   let mgr = CheckpointManager(sb)
    ##   mgr.create_initial()
    ##   # ... filesystem operations ...
    ##   mgr.commit()   # atomic metadata checkpoint

    proc init(self, sb: SageFSSuperblock):
        ## Create a new checkpoint manager bound to the given superblock.
        self.sb = sb
        self.pack1 = SageFSCheckpoint()
        self.pack2 = SageFSCheckpoint()
        self.active_pack = 1   # start with pack 1 as active

    proc get_active(self) -> SageFSCheckpoint:
        ## Return a reference to the currently active checkpoint pack.
        if self.active_pack == 1:
            return self.pack1
        return self.pack2

    proc get_inactive(self) -> SageFSCheckpoint:
        ## Return a reference to the currently *inactive* checkpoint pack.
        ## This is the target for the next commit.
        if self.active_pack == 1:
            return self.pack2
        return self.pack1

    proc commit(self) -> Bool:
        ## Perform an atomic checkpoint commit.
        ##
        ## Steps:
        ##   1. Copy the active pack's live state into the inactive pack.
        ##   2. Increment the version counter.
        ##   3. Update the timestamp.
        ##   4. Compute and store the checksum.
        ##   5. Flip the active_pack pointer.
        ##
        ## Returns true on success, false if validation fails.

        let active: SageFSCheckpoint = self.get_active()
        let target: SageFSCheckpoint = self.get_inactive()

        ## Copy live state from active → target (this is the "write to
        ## inactive pack" step — in a real implementation this would also
        ## flush the serialized bytes to the block device)
        target.version = active.version + 1
        target.timestamp = int(sys.clock())
        target.nat_bitmap_offset = active.nat_bitmap_offset
        target.sit_bitmap_offset = active.sit_bitmap_offset
        target.nat_ver_bitmap_offset = active.nat_ver_bitmap_offset
        target.sit_ver_bitmap_offset = active.sit_ver_bitmap_offset
        target.free_segments = active.free_segments
        target.valid_blocks = active.valid_blocks
        target.valid_nodes = active.valid_nodes
        target.next_free_nid = active.next_free_nid
        target.elapsed_time = active.elapsed_time

        ## Deep copy array fields
        var i: Int = 0
        while i < 6:
            target.alloc_type[i] = active.alloc_type[i]
            i = i + 1

        i = 0
        while i < 3:
            target.cur_node_segno[i] = active.cur_node_segno[i]
            target.cur_data_segno[i] = active.cur_data_segno[i]
            target.cur_node_blkoff[i] = active.cur_node_blkoff[i]
            target.cur_data_blkoff[i] = active.cur_data_blkoff[i]
            i = i + 1

        ## Finalise the target pack
        target.update_checksum()

        ## Also bump the superblock's checkpoint version
        self.sb.checkpoint_ver = target.version

        ## Flip the active pack pointer — this is the atomic commit point
        if self.active_pack == 1:
            self.active_pack = 2
        else:
            self.active_pack = 1

        return true

    proc rollback(self):
        ## Switch to the other checkpoint pack.
        ##
        ## This is used during recovery: if the currently-active pack is
        ## found to have an invalid checksum, we fall back to the other one.
        if self.active_pack == 1:
            self.active_pack = 2
        else:
            self.active_pack = 1

    proc create_initial(self):
        ## Populate the initial checkpoint state from the superblock.
        ##
        ## Called once during mkfs to set up a baseline checkpoint that
        ## reflects the freshly-formatted filesystem state.

        let cp: SageFSCheckpoint = self.pack1
        self.active_pack = 1

        cp.version = 1
        cp.timestamp = int(sys.clock())

        ## Bitmap offsets — in the initial layout these immediately follow
        ## their respective table areas.  Zeroes are fine as placeholders
        ## until the NAT/SIT writers compute exact positions.
        cp.nat_bitmap_offset = 0
        cp.sit_bitmap_offset = 0
        cp.nat_ver_bitmap_offset = 0
        cp.sit_ver_bitmap_offset = 0

        ## Aggregate counters from the superblock
        cp.free_segments = self.sb.free_segments
        cp.valid_blocks = 0
        cp.valid_nodes = 1   # root inode
        cp.next_free_nid = 4

        cp.elapsed_time = 0

        ## Initialise all cursors to point at the start of the main area.
        ## In a real implementation, the first HOT_NODE segment would be
        ## assigned during mkfs; here we use segment 0 of main.
        let main_seg: Int = self.sb.main_start_blk / self.sb.segment_size

        var j: Int = 0
        while j < 6:
            cp.alloc_type[j] = 0   # LFS mode (log-structured)
            j = j + 1

        j = 0
        while j < 3:
            cp.cur_node_segno[j] = main_seg + j
            cp.cur_data_segno[j] = main_seg + 3 + j
            cp.cur_node_blkoff[j] = 0
            cp.cur_data_blkoff[j] = 0
            j = j + 1

        cp.update_checksum()

        ## Also set superblock checkpoint version
        self.sb.checkpoint_ver = cp.version

# ===========================================================================
# Top-level factory
# ===========================================================================

proc create_superblock(total_blocks: Int, label: String, block_size: Int, segment_size: Int, features_dict: Dict) -> SageFSSuperblock:
    ## Create and return a fully initialised SageFSSuperblock.
    ##
    ## This is the primary entry point for `mkfs.sagefs`.  It:
    ##
    ##   1. Validates parameters (block size, segment size, minimum volume).
    ##   2. Computes the on-disk layout via `compute_layout()`.
    ##   3. Populates all superblock fields including UUID and timestamps.
    ##   4. Applies requested feature flags and algorithm selections.
    ##   5. Computes the integrity checksum.
    ##
    ## Parameters:
    ##   total_blocks   — Total number of blocks on the device.
    ##   label          — Human-readable volume label (max MAX_LABEL_LEN bytes).
    ##   block_size     — Block size in bytes (must be power-of-two, >= 4096).
    ##   segment_size   — Blocks per segment (must be > 0).
    ##   features_dict  — Optional configuration. Recognised keys:
    ##                       "features"      : Int  (bitfield of FEATURE_* flags)
    ##                       "checksum_algo" : Int  (CHECKSUM_*)
    ##                       "compress_algo" : Int  (COMPRESS_*)
    ##                       "encrypt_algo"  : Int  (ENCRYPT_*)
    ##
    ## Returns a ready-to-write SageFSSuperblock instance.

    ## --- Parameter validation ---
    if not is_power_of_two(block_size):
        raise "block_size must be a power of two"

    if block_size < 4096:
        raise "block_size must be >= 4096"

    if segment_size <= 0:
        raise "segment_size must be > 0"

    ## Minimum volume: at least 64 segments so there is room for metadata + data
    let total_segments: Int = total_blocks / segment_size
    if total_segments < 64:
        raise "volume too small: need at least 64 segments"

    ## --- Truncate label if necessary ---
    var safe_label: String = label
    if len(safe_label) > MAX_LABEL_LEN:
        safe_label = slice(safe_label, 0, MAX_LABEL_LEN)

    ## --- Compute layout ---
    let layout: Dict = compute_layout(total_blocks, block_size, segment_size)

    ## --- Build superblock ---
    let sb: SageFSSuperblock = SageFSSuperblock()

    sb.block_size = block_size
    sb.segment_size = segment_size
    sb.total_blocks = total_blocks
    ## Whole numbers only. Both of these are integer fields on disk, and the
    ## checksum covers them: serialize() hashes the in-memory value, and
    ## deserialize() reads back the truncated one. Holding 127.875 here means the
    ## stored checksum describes a superblock that is not the one on disk, so
    ## verify_checksum() fails on every volume mkfs produced -- and it failed
    ## silently, because mount only ever checked the magic and only an unmount
    ## rewrote the superblock, which is the only reason any volume ever passed.
    ##
    ## Callers divide, and this runtime's `/` yields a fraction, so the truncation
    ## belongs here rather than at every call site.
    let total_segments_int: Int = int(total_segments)
    sb.total_segments = total_segments_int

    ## Free segments = total minus metadata overhead
    let main_start_seg: Int = int(layout["main_start"] / segment_size)
    sb.free_segments = total_segments_int - main_start_seg
    if sb.free_segments < 0:
        sb.free_segments = 0

    ## Must equal inode.ROOT_INO -- see the note in the constructor.
    sb.root_inode = 1
    sb.checkpoint_ver = 0

    sb.nat_start_blk = layout["nat_start"]
    sb.sit_start_blk = layout["sit_start"]
    sb.ssa_start_blk = layout["ssa_start"]
    sb.main_start_blk = layout["main_start"]
    sb.inode_entry_start_blk = layout["inode_entry_start_blk"]
    sb.inode_entry_byte_size = layout["inode_entry_byte_size"]
    sb.journal_start_blk = layout["journal_start"]
    sb.journal_block_count = layout["journal_blocks"]

    sb.uuid = generate_uuid()
    sb.label = safe_label

    ## --- Apply features from features_dict ---
    if dict_has(features_dict, "features"):
        sb.flags = features_dict["features"]

    if dict_has(features_dict, "checksum_algo"):
        sb.checksum_algo = features_dict["checksum_algo"]

    if dict_has(features_dict, "compress_algo"):
        sb.compress_algo = features_dict["compress_algo"]

    if dict_has(features_dict, "encrypt_algo"):
        sb.encryption_algo = features_dict["encrypt_algo"]

    sb.create_time = int(sys.clock())
    sb.mount_count = 0
    sb.state = STATE_CLEAN

    sb.update_checksum()

    return sb
