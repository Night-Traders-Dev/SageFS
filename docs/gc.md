# Garbage Collector
**Module:** [`src/fsgc.sage`](../src/fsgc.sage) · **Phase:** 5 (Performance) · **Status:** ✅ Implemented

## Purpose
Maintains free segment availability in SageFS's log-structured layout.

## Mechanics
- **Foreground GC:** Runs from the data-allocation failure path: `VFS._alloc_block_addr()` calls `run_foreground()` once and retries the allocation. Uses a **Greedy** victim selection policy (picks segment with fewest valid blocks).
- **Background GC:** Uses a **Cost-Benefit** policy (considers segment age, hotness, and valid block count). There is no GC thread or idle callback in this runtime, so `VFS.write()` ticks the collector after a write has completed, and only while free segments are below 20%. It is therefore opportunistic rather than asynchronous: it never runs inside the allocation-failure path (that is foreground relief) and a workload that never writes does not drive it. `VFS.run_background_gc()` is public for a caller that has an idle moment.
- Victim selection in a mounted filesystem considers only **data** segments. A node segment is not relocatable, so returning one as a victim would stop the collector on a candidate it must refuse; the type filter lets it find the next data segment instead.
- `do_gc(seg_id)`: a segment with no live blocks is freed. A segment with
  live **data** blocks is relocated (see below) and then freed. A **node**
  segment with live blocks is refused: node blocks are B+-tree nodes addressed
  by physical pointer from their parent, so moving one means rewriting the path
  to it, which is the wandering-tree problem the NAT was meant to avoid.
  A collector that declines to run is a bug; one that deletes live data is a
  catastrophe.

  The refusal depends on `seg_type`, which is persisted in the SSA type table
  (see [segment.md](segment.md)) rather than in the full SIT entry. If a mount
  cannot restore that table -- a volume written before the table existed -- then
  every segment would default to `data_hot`; `do_gc` refuses live segments in
  that state instead of relocating what may be a node segment.

### Relocation

`VFS.relocate_data_segment()` does the work:

1. Walk every inode's extents and build a block -> extent-record map for the
   victim's live blocks. (Expanding runs to blocks costs one walk of the extent
   tree, which GC can afford; the alternative is an index every write would have
   to maintain.)
2. Mark the victim's free blocks valid. This stops the allocator from choosing
   the victim as its destination and making relocation a no-op loop. They are
   invalidated again if the move fails.
3. For each live block with an owner: allocate outside the victim, copy the
   bytes, move dedup's fingerprint and reference count to the new address, and
   free the old SIT bit and nid.
4. Rewrite the affected extent maps. An extent whose blocks are no longer
   physically contiguous -- because one of them moved -- is split into per-block
   records. Extents that contain none of the moved blocks are left as they are.
5. A valid block with no extent owner is a stale SIT bit or a preallocation that
   was never claimed; it is released, and any preallocation cache entry naming it
   is dropped.

Only after all of that does the collector call `free_segment()`.

The extent tree *is* persisted (superblock `extent_root_blk`), so an earlier
version of this note claiming it was not was wrong. What did not exist was a
block -> nid index; `NodeAddressTable.lookup_nid()` now keeps one, which also
lets deletion return the nid to its pool.

A consequence worth knowing: `needs_gc()` can report true while nothing can be
reclaimed if every candidate is a node segment. That is the honest state, and
preferable to reporting progress that is not being made.

## API
- `run_foreground() -> Bool`
- `run_background() -> Bool`
- `select_victim(policy) -> Int`
- `do_gc(seg_id) -> Bool`

## Related
[segment.md](segment.md) · [allocator.md](allocator.md)
