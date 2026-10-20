# Snapshot & Subvolume Engine
**Module:** [`src/snapshot.sage`](../src/snapshot.sage) · **Phase:** 4 (Advanced) · **Status:** ✅ Implemented (metadata, read-only view, shared-block protection)

## Purpose
Provides BTRFS-style copy-on-write subvolumes and snapshots. Creating a
snapshot stores the inode-table root and extent-tree root of a subvolume
together with a per-inode manifest (size, mode and a content checksum), so
snapshots support real diffs, rotation, writable cloning and a read-only
namespace view, and survive remounts.

`SnapshotReader` resolves paths and reads file data through a snapshot's own
trees. The VFS reference-counts the data blocks a snapshot maps and keeps all
of its tree nodes out of the free pool, so a live write to a shared block is
copied rather than landing in the snapshot.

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
degrade to a roots-only comparison and report `detail = "roots-only"`. Those
records also have no trustworthy pair of tree roots, so `SnapshotReader`
refuses them.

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

### `SnapshotReader`
A read-only namespace rooted at one snapshot.
- `resolve(path) -> Int` — inode number or -1
- `exists(path) -> Bool`
- `read_dir(path) -> Array[String]` — includes `.` and `..`, like `VFS.readdir()`
- `read_file(path) -> Bytes` — empty bytes for a missing path or a directory
- `stat(path) -> Dict` — `{ino, size, mode, type}` where `type` is `"file"` or `"dir"`
- `snapshot_name()`, `generation()`, `inode_root()`, `extent_root()`

The reader rebuilds its inode map from the snapshot's inode tree, decodes
inline payloads with the same rules as the live VFS, and reads block-mapped
files through the snapshot's extent tree. It never calls a mutating engine
method. `VFS.snapshot_reader(name)` returns nil for a missing name, an
unreadable root, or an old record with no manifest.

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
- **Epoch bump.** Both B+-tree engines fix their CoW generation for the mount.
  After capturing the roots, `create_snapshot_at()` advances the extent tree's
  generation and calls `InodeTable.advance_generation()`. A later write then
  copies every node on its path instead of modifying a node the snapshot still
  points at in place.
- **Data references.** `_rebuild_refcounts_exact()` recomputes every dedup
  reference from the live extent maps plus each snapshot's extent tree, after a
  snapshot is taken or deleted. This is what routes a write to a shared block
  through `_cow_block()` and `ExtentTree.replace_block()`.
- **Metadata lifetime.** `_snapshot_block_set()` walks each snapshot's inode
  and extent trees and collects every node block plus every data block its
  extent records name. `_block_set_excluding()` merges that set, so `unlink()`,
  `truncate()` and hole punching do not free a block a snapshot still needs.
- `VFS.create_snapshot(name)` uses `clock()`.
- `VFS.list_snapshots()`, `VFS.delete_snapshot(name)`,
  `VFS.snapshot_count()`, `VFS.diff_snapshots(a, b)` and
  `VFS.snapshot_reader(name)` are the user-facing wrappers;
  `snapshot_cli.sage <image> <cmd>` performs them through a real mount,
  including `ls`, `cat` and `stat` through a snapshot.
- Garbage collection still refuses to run while any snapshot exists
  (`fsgc.sage` checks `vfs.snapshot.has_snapshots()`). Snapshot blocks are
  protected, but the collector does not know which valid blocks are reachable
  only from snapshots, so running it would have to preserve them all.

## Limitations
- **Not mountable.** There is no FUSE mount option that roots a mount at a
  snapshot. Reads go through `SnapshotReader` / `snapshot_cli`, not `open(2)`.
- **No per-snapshot node refcount.** Deleting a snapshot removes the record and
  recomputes data references, but the old tree blocks stay marked valid in the
  SIT. GC cannot reclaim them, so delete-heavy snapshot churn leaks metadata
  blocks until the volume is reformatted (or a future orphan walk invalidates
  them).
- **Snapshots protect data blocks only through refcounts.** A block is copied
  on the first write after the snapshot because its dedup count includes the
  snapshot's reference. If the count is lost (for example by editing internal
  state), the snapshot would read the new bytes.
- **Manifest cost.** Snapshot creation reads every inode's data to compute
  CRCs, and the 32 KiB cap silently rejects very large trees (save returns 0).
- Rotation is by creation time and only runs on creation; deleting a
  subvolume does not consult its snapshots.

## Related
[btree.md](btree.md) · [nat.md](nat.md) · [vfs.md](vfs.md) · [extent.md](extent.md)
