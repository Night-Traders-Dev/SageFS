# Snapshot & Subvolume Engine
**Module:** [`src/snapshot.sage`](../src/snapshot.sage) · **Phase:** 4 (Advanced) · **Status:** ✅ Implemented (metadata records; not a mountable read view)

## Purpose
Provides BTRFS-style copy-on-write subvolumes and snapshots at the record
level. Creating a snapshot stores the inode-table root and extent-tree root of
a subvolume together with a per-inode manifest (size, mode and a content
checksum), so snapshots support real diffs, rotation and writable cloning, and
survive remounts. It is **not** a read path: no code resolves a path through a
snapshot's tree, and shared blocks are not reference-counted.

## Structures
### `Snapshot`
Represents a point-in-time record of a subvolume.
- `name: String`, `root_block: Int`, `subvol_id: Int`, `creation_time: Int`,
  `generation: Int`
- `inode_root: Int`, `extent_root: Int` — the two tree roots at capture time
- `writable: Bool` — snapshots are read-only by default; clone volumes are
  marked writable
- `manifest: Dict` (inode number → `"size:mode:crc32c"`), `manifest_known: Bool`
- `capture(inode_root, extent_root, manifest)`, `set_writable(flag)`,
  `is_read_only()`, `manifest_size()`, `to_dict()`

A snapshot without a manifest (loaded from older code) still works; diffs
degrade to a roots-only comparison and report `detail = "roots-only"`.

### `Subvolume`
An independent namespace that can have its own snapshots.
- `id: Int`, `name: String`, `root_block: Int`, `generation: Int`
- `root_inode: Int`, `root_extent: Int` — current inode/extent tree roots
- `set_roots(inode_root, extent_root)`, `create_snapshot(name, time)`,
  `create_snapshot_full(name, time, inode_root, extent_root, manifest)`,
  `get_snapshot(name)`, `delete_snapshot(name)`, `snapshot_count()`,
  `rotate(keep)`

### `SnapshotEngine`
Manages all subvolumes and coordinates snapshot lifecycle.
- `snapshot_limit: Int` — rotation policy; 0 means unlimited. When set,
  every new snapshot drops the oldest snapshots (by persisted creation time)
  until the limit holds.
- `create_subvolume(name, root_block)`, `ensure_subvolume(...)`,
  `get_subvolume(name)`, `list_subvolumes()`
- `create_snapshot(subvol, snap, time)` / `create_snapshot_full(...)` — take
  a snapshot and apply the rotation policy
- `create_subvolume_from_snapshot(subvol, snap, new_name)` — writable clone:
  a new, independent subvolume rooted at the snapshot's roots
- `diff_snapshots(subvol, a, b) -> Dict` — manifest-based comparison;
  returns `added`, `removed`, `modified` (arrays of inode numbers),
  `changed: Bool`, both snapshots' roots and generations, and
  `detail: "manifest" | "roots-only"`
- `snapshot_count()`, `has_snapshots()`

## Persistence
Records are serialized as line-oriented text under magic `SZSNAP02` and stored
in the reserved **SSA slot**: `VFS.mount()` loads them from
`(ssa_start_block + 16) * block_size` (16 blocks past the segment type table,
which lives at the start of the SSA region) and `VFS.unmount()` writes them
back before the superblock is serialized. Payload is capped at
`SNAP_MAX_BYTES` (32 KiB); the SSA region is at least 64 blocks on every mkfs
geometry, so the slot always fits.

Format lines:
- `V <name> <id> <generation> <root_block> <inode_root> <extent_root>`
- `S <subvol> <snap> <root_block> <inode_root> <extent_root> <time> <generation> <writable> <manifest_known>`
- `M <ino> <size:mode:crc32c>`
- `E` — end marker

Names are hex-encoded so arbitrary bytes survive the text format.
`load_text()` rejects any input that does not begin with the magic; a missing
or invalid slot simply yields an empty engine.

## VFS Integration
- `VFS.create_snapshot_at(name, time)` persists all pending inodes, then
  records `itable.root_block()` and `extent.btree.root_block` and captures a
  manifest built from `read_inode_data()` (`crc32c` per inode). Manifest
  capture is O(bytes on disk), since persisted inode entries carry no mtime.
- `VFS.create_snapshot(name)` uses `clock()`.
- `VFS.list_snapshots()`, `VFS.delete_snapshot(name)`,
  `VFS.snapshot_count()` and `VFS.diff_snapshots(a, b)` are the user-facing
  wrappers; `snapshot_cli.sage <image> <cmd>` performs them through a real
  mount.
- Garbage collection refuses to run while any snapshot exists
  (`fsgc.sage` checks `vfs.snapshot.has_snapshots()`), because block ownership
  is not reference-counted.

## Limitations
- **No read path.** A snapshot cannot be mounted and path resolution never
  goes through a snapshot's tree. The roots and manifest are records, not a
  frozen view.
- **No reference counting.** `fsgc` being paused prevents collector-induced
  reuse, but `unlink` can still free inline data or extents that a snapshot
  points at. Treat snapshots as history metadata, not backups.
- **Manifest cost.** Snapshot creation reads every inode's data to compute
  CRCs, and the 32 KiB cap silently rejects very large trees (save returns 0).
- Rotation is by creation time and only runs on creation; deleting a
  subvolume does not consult its snapshots.

## Related
[btree.md](btree.md) · [nat.md](nat.md) · [vfs.md](vfs.md)
