# RAID Engine
**Module:** [`src/raid.sage`](../src/raid.sage) · **Phase:** 6 (Tooling) · **Status:** ⚠️ RAID5 has I/O; levels 0/1/6/10 are mapping only

## Purpose
`RaidEngine` computes multi-device striping geometry and parity placement for
RAID 0, 1, 5, 6 and 10. `Raid5Array` is the part with a data path: a byte-level
RAID5 over device paths or image files.

## Features
- Address mapping (`map_address`) and parity placement (`parity_device`) for all
  supported levels, with rotating parity.
- RAID5 write, read, reconstruct and repair-on-read over real files.
- `scrub(repair)` — verify every complete stripe's parity, reconstruct a single
  missing block, and optionally write the reconstruction (or corrected parity)
  back. Two missing blocks in a stripe are reported unrecoverable.
- `rebuild_device(device, replacement_path)` — reconstruct a whole device from
  the survivors and write it to a replacement path. Refuses to run on a second
  failure, reporting `{stripes, rebuilt, failed, complete}`.
- `stripe_count()` — complete stripes across the array; unreadable paths are
  treated as failed devices rather than zero-length ones.

## Scrub semantics
With no per-block checksums, a full-size data block that is silently corrupt is
indistinguishable from correct parity computed over corrupt data. A parity
mismatch is therefore repaired by rewriting *parity* to match the data, which is
correct for torn parity after a crash and wrong for data bit rot. A missing or
short block is a failed device and is reconstructed from the survivors.

## Remaining gaps
- No `add_device`/`remove_device`/reshape: changing the device count changes the
  stripe mapping, so online expansion needs a data-relocation pass.
- No background scrub or resync thread; `scrub()` must be called explicitly.
- Only RAID5 has read/write I/O. RAID 0/1/6/10 are mapping arithmetic.
- No write-hole protection (no write-intent bitmap or journal).
- `balance_cli.sage` prints geometry and explicitly moves nothing.

## API
- `RaidEngine.set_devices(count, blocks_per_device)`
- `RaidEngine.map_address(logical_addr) -> Dict`
- `Raid5Array.write_stripe(stripe, data) -> Bool`
- `Raid5Array.read_stripe(stripe, failed) -> Array`
- `Raid5Array.reconstruct(stripe, failed) -> Bytes`
- `Raid5Array.repair_on_read(stripe, failed) -> Int`
- `Raid5Array.scrub(repair) -> Dict`
- `Raid5Array.rebuild_device(device, replacement_path) -> Dict`
- `Raid5Array.stripe_count() -> Int`

## Related
[allocator.md](allocator.md)
