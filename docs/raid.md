# RAID Engine
**Module:** [`src/raid.sage`](../src/raid.sage) · **Phase:** 6 (Tooling) · **Status:** ⚠️ RAID5 has I/O and online reshape; levels 0/1/6/10 are mapping only

## Purpose
`RaidEngine` computes multi-device striping geometry and parity placement for
RAID 0, 1, 5, 6 and 10. `Raid5Array` is the part with a data path: a byte-level
RAID5 over device paths or image files, including scrubbing, resync, whole-device
rebuild, and in-place grow/shrink.

## Features
- Address mapping (`map_address`) and parity placement (`parity_device`) for all
  supported levels, with rotating parity.
- RAID5 write, read, reconstruct and repair-on-read over real files.
- `scrub(repair)` — verify every complete stripe's parity, reconstruct a single
  missing block, and optionally write the reconstruction (or corrected parity)
  back. Two missing blocks in a stripe are reported unrecoverable.
- `scrub_range(start, count, repair)` — the same work for a bounded slice of
  stripes, returning `next_stripe` and `done`. This is what a driver uses to
  scan a large array without holding the caller for the whole pass.
- `resync()` — recompute parity from data and rewrite every stripe's parity
  whether or not it already matched. Data blocks are assumed authoritative;
  a missing data block fails that stripe instead of being guessed.
- `rebuild_device(device, replacement_path)` — reconstruct a whole device from
  the survivors and write it to a replacement path. Refuses to run on a second
  failure, reporting `{stripes, rebuilt, failed, complete}`.
- `add_device(path)` — grow by one member and re-stripe every block in place
  (see *Reshape*).
- `remove_device(index, force)` — shrink by one member and re-stripe the
  survivors in place. Refuses if the new capacity cannot hold the old data
  unless `force` is true, in which case the tail blocks are discarded and
  reported as `truncated_blocks`.
- `stripe_count()` — complete stripes across the array; unreadable paths are
  treated as failed devices rather than zero-length ones.

## Scrub semantics
With no per-block checksums, a full-size data block that is silently corrupt is
indistinguishable from correct parity computed over corrupt data. A parity
mismatch is therefore repaired by rewriting *parity* to match the data, which is
correct for torn parity after a crash and wrong for data bit rot. A missing or
short block is a failed device and is reconstructed from the survivors.

`resync()` is deliberately different: it trusts data unconditionally and
rewrites parity even when it matches, which is what a controller does after an
unclean shutdown.

## Reshape
`add_device` and `remove_device` implement the data-relocation pass that changing
the stripe width requires. The old stripe is read into memory in full, then each
logical block is written into the new layout:

- **Grow** (width increases) — logical offsets move down, so blocks are
  processed ascending. A write can only reach an old stripe that has already
  been read.
- **Shrink** (width decreases) — logical offsets move up, so blocks are
  processed descending, for the same reason.
- Newly exposed capacity is zero-filled, including its parity, so fresh blocks
  read as zeroes rather than stale bytes from the previous layout.
- Capacity is `min(member size) * (devices - 1)`, exactly as in mdadm. Adding an
  equally sized device grows capacity by one stripe; removing a device shrinks
  it by one stripe.

Limitations, stated rather than hidden:
- The array must be quiescent; there is no lock or in-flight I/O coordination.
- There is no on-disk reshape checkpoint. An I/O error or interruption leaves a
  mixture of both layouts (`ok=false`, clear error). Keep a backup and run
  `scrub`/`resync` after a successful reshape.
- A member must exist and be full-size before the reshape starts; a degraded
  array cannot be reshaped (use `rebuild_device` first).
- Only RAID5 has this path. RAID 0/1/6/10 remain mapping arithmetic.

## CLI
`balance_cli.sage` opens real members and drives the library:

```
balance_cli.sage info   <block_size> <dev>...
balance_cli.sage scrub  <block_size> <dev>...
balance_cli.sage resync <block_size> <dev>...
balance_cli.sage step   <block_size> <start> <count> <dev>...
balance_cli.sage add    <block_size> <dev>... <new_dev>
balance_cli.sage remove <block_size> <index> <dev>...
```

## Remaining gaps
- No autonomous background scrub thread; `scrub_range` is the incremental
  building block, but the FUSE loop has no idle hook to drive it.
- Only RAID5 has read/write I/O. RAID 0/1/6/10 are mapping arithmetic.
- No write-hole protection (no write-intent bitmap or journal).
- No RAID6 dual-parity reconstruction.

## API
- `RaidEngine.set_devices(count, blocks_per_device)`
- `RaidEngine.map_address(logical_addr) -> Dict`
- `Raid5Array.write_stripe(stripe, data) -> Bool`
- `Raid5Array.read_stripe(stripe, failed) -> Array`
- `Raid5Array.reconstruct(stripe, failed) -> Bytes`
- `Raid5Array.repair_on_read(stripe, failed) -> Int`
- `Raid5Array.scrub(repair) -> Dict`
- `Raid5Array.scrub_range(start, count, repair) -> Dict`
- `Raid5Array.resync() -> Dict`
- `Raid5Array.rebuild_device(device, replacement_path) -> Dict`
- `Raid5Array.add_device(path) -> Dict`
- `Raid5Array.remove_device(index, force) -> Dict`
- `Raid5Array.healthy(stripes) -> Bool`
- `Raid5Array.stripe_count() -> Int`

## Related
[allocator.md](allocator.md)
