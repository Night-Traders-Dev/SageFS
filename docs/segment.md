# Segment Manager & Segment Information Table (SIT)

**Module:** [`src/segment.sage`](../src/segment.sage) · **Phase:** 1 (Foundation) · **Status:** ✅ Implemented

## Purpose

SageFS's storage layer is log-structured, inspired by F2FS. Physical space is divided into **segments** whose size comes from the superblock (default 512 blocks = 2 MiB; the SIT bitmap cannot describe more than 512). The Segment Manager tracks per-segment valid-block bitmaps and implements **multi-head logging** with 6 concurrent log zones, separating hot/warm/cold data and node blocks to minimize garbage-collection overhead.

## Constants

| Constant | Value | Meaning |
|----------|-------|---------|
| `BLOCKS_PER_SEGMENT` | `512` | Maximum segment size, and the default when a volume does not say (2 MiB @ 4K blocks) |
| `blocks_per_segment` | instance | The volume's actual segment size, read from the superblock |
| `SIT_ENTRY_SIZE` | `72` | On-disk SIT entry size (bytes) |
| `MAX_SIT_ENTRIES` | `65536` | Maximum segments tracked |
| `SEG_META_HEADER` | `8` | Marker bytes before the SSA segment-type table |

## Multi-Head Logging Zones

Six log heads separate data by temperature and node type:

- **Data:** hot, warm, cold
- **Node:** hot, warm, cold

Cold segments accumulate few invalidations, so GC relocates fewer valid blocks — reducing write amplification and extending SSD lifespan.

## Key Structures

### `SITEntry` (72 bytes on disk)

Per-segment metadata: segment number, valid block count, and the 64-byte
validity bitmap. Uses a bitmap array (not packed bits) for O(1) per-block
operations. The 72 bytes are full, so `seg_type`, mtime and age are not stored
here.

### Segment type table (SSA)

`seg_type` decides which log head allocates in a segment and whether GC may
relocate it. It is in-memory on a live segment and persisted separately from the
SIT, at `ssa_start_blk` in the segment summary area: 8 marker bytes
(`SZSEGTYP`) followed by one type byte per segment.

| Method | Description |
|--------|-------------|
| `save_seg_meta(image, ssa_start, region_blocks, block_size, path)` | Write marker + type bytes (unmount) |
| `load_seg_meta(image, ssa_start, region_blocks, block_size, path)` | Restore types; false when the marker is absent |
| `seg_meta_loaded` | Whether the table was restored this mount |

An absent marker means the volume predates the table. Callers must treat types
as unknown rather than edit them, because every entry would otherwise default to
`data_hot`; GC refuses live-segment relocation and fsck skips its orphan-block
scan on such volumes. `mkfs` sets `FEATURE_SEGMENT_META`; the first unmount
writes the table. The SSA reservation is at least one block per main-area
segment, so the table fits.

| Method | Description |
|--------|-------------|
| `mark_valid(block_offset)` / `mark_invalid(block_offset)` | Update the valid bitmap |
| `is_valid(block_offset) -> Bool` | Test a block |
| `is_full() -> Bool` / `is_empty() -> Bool` | Segment occupancy checks |
| `utilization() -> Int` | Valid-block percentage |
| `find_free_block() -> Int` | Next free block offset, or -1 |
| `serialize() -> Bytes` / `to_dict() -> Dict` | Encoding & introspection |

### `SegmentManager`

Owns all SIT entries and the active log heads.

| Method | Description |
|--------|-------------|
| `get_entry(segno) -> SITEntry` | Fetch a segment's SIT entry |
| `allocate_segment(seg_type_str) -> Int` | Reserve a fresh segment for a type |
| `allocate_block(seg_type_str) -> Dict` | Allocate the next log-tail block |
| `free_segment(segno)` | Release an empty segment |
| `invalidate_block(segno, block_offset)` | Mark a block dead (CoW/overwrite) |
| `get_physical_block(segno, block_offset) -> Int` | Segment-relative → absolute block |
| `free_segment_count() -> Int` / `dirty_segment_count() -> Int` | Space accounting |
| `get_victim_greedy() -> Int` | GC victim by fewest valid blocks |
| `get_victim_cost_benefit() -> Int` | GC victim by cost-benefit (age-aware) |
| `get_segments_by_type(seg_type_str) -> Array` | Filter segments by type |
| `summary() -> Dict` | Aggregate stats |

## Helper Functions

- `seg_type_to_int(type_str) -> Int` / `seg_type_to_string(type_int) -> String` — bidirectional segment-type mapping.

## GC Victim Selection

Two policies are provided:

- **Greedy** — pick the segment with the fewest valid blocks (cheapest to clean).
- **Cost-benefit** — weigh cleaning cost against how long the segment has been stable (age), preferring to clean cold segments that won't soon be rewritten.

## Related

[allocator.md](allocator.md) · [nat.md](nat.md) · [superblock.md](superblock.md)
