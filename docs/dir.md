# Directory & Namespace Manager

**Module:** [`src/dir.sage`](../src/dir.sage) · **Phase:** 2 (Trees & Namespace) · **Status:** ✅ Implemented

## Purpose

Implements the POSIX namespace on top of [inodes](inode.md) and the [CoW B+ tree](btree.md). A directory's listing is serialised by `DirManager` and stored in the directory's own inode: inline while it fits, and spilled to extents once it does not. There is no separate on-disk directory index -- lookups decode the listing and scan it.

## Constants

| Constant | Value | Meaning |
|----------|-------|---------|
| `MAX_NAME_LEN` | `255` | Max filename length |
| `DIR_ENTRY_SIZE` | `16` | Fixed portion of a dentry (hash 4 + ino 4 + len 2 + type 1 + pad 5) |
| `MAX_INLINE_DENTRIES` | `200` | Entries accepted before the directory refuses new names |

### Directory Entry Types (`type` field)

`DT_UNKNOWN=0`, `DT_FIFO=1`, `DT_CHR=2`, `DT_DIR=4`, `DT_BLK=6`, `DT_REG=8`, `DT_LNK=10`, `DT_SOCK=12`.

## Structures

### `DirEntry`

A single directory entry (name hash, target inode, name length, type, name).

| Method | Description |
|--------|-------------|
| `serialize() -> Bytes` / `deserialize(data)` | On-disk encoding |

### `DirManager`

| Method | Description |
|--------|-------------|
| `hash_filename(name) -> Int` | Compute the entry hash for fast lookup |
| `add_entry(dir_ino, name, ino, type) -> Bool` | Add a name → inode mapping |
| `remove_entry(dir_ino, name) -> Bool` | Remove an entry |
| `lookup(dir_ino, name) -> Int` | Resolve a name to an inode number |
| `read_dir(dir_ino) -> Array[DirEntry]` | List a directory |
| `is_empty(dir_ino) -> Bool` | Emptiness check (for rmdir) |
| `rename(old_dir, old_name, new_dir, new_name) -> Bool` | Atomic rename/move |
| `make_dir(parent_ino, name, uid, gid) -> Int` | Create a subdirectory |

## Inline → Block Spill

A directory starts with its listing in the inode's inline data. `INLINE_DATA_MAX`
(3400 bytes, and the listing is hex-encoded, so roughly 94 `fileNNN.txt` entries)
is the point at which `set_inline_data()` refuses. `VFS._save_dir()` then spills
the decoded listing to extents through `_migrate_inline_to_blocks()`, and reads it
back through `read_inode_data()` -- the same path as any other block-mapped file.
A spilled inode has no inline payload, so `is_inline()` is false and the extents
are authoritative.

`MAX_INLINE_DENTRIES` (200) is the ceiling `DirManager.add_entry()` enforces.
Past it the directory refuses the name rather than accepting one it cannot
record; `create_file()` and `mkdir()` propagate that refusal. The previous
documentation described a hashed B+ tree promotion that was never written, and
the ceiling was not enforced, so names were accepted and silently dropped.

Reading the listing must go through the inode's storage class. Both the mount-time
link-count recomputation (`VFS._walk_link_counts`) and fsck's tree walk originally
called `InodeManager.read_dir_entries()`, which only sees inline data; on a spilled
directory that made every entry look unreferenced, zeroed every link count, and
would have made `fsck --repair` delete the whole directory.

## Related

[inode.md](inode.md) · [btree.md](btree.md)
