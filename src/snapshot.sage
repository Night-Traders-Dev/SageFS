## snapshot.sage — SageFS Snapshot & Subvolume Engine
##
## Copy-on-write snapshot metadata: each snapshot records the inode-tree and
## extent-tree roots it was taken at, plus a per-inode manifest used for diff.
## The trees themselves are CoW (btree.sage copies every node on the path to a
## write), so an old root stays readable after the live tree moves on.
##
## SnapshotReader (below) provides a read-only path through those roots, and the
## VFS counts snapshot extent references so a write to a shared block copies it.
## Snapshot metadata blocks are kept out of the free pool by the VFS block-set
## walk. Deleted snapshots leave their blocks for GC; there is no per-snapshot
## node refcount. See docs/snapshot.md for the remaining limits.
##
## Records and manifests are persisted in the reserved segment summary area
## (after the segment type table), so they survive a remount.

import fileio
import btree as btree_module
import dir as dir_module
import extent as extent_module
import inode as inode_module
import inodetable as it_module

## Root inode number. ROOT_INO lives in vfs.sage, which imports this module, so
## it cannot be imported here without a cycle; the value is part of the on-disk
## inode table, not of the VFS.
let SNAP_ROOT_INO: Int = 1

## Marker written at the start of the snapshot manifest slot in the SSA.
let SNAP_MAGIC: String = "SZSNAP02"
let SNAP_HEADER_BYTES: Int = 16
## The segment type table starts at the first SSA block and grows with the
## segment count. Snapshot records start 16 blocks in, which is past the type
## table for every geometry mkfs accepts and still inside the smallest SSA
## region (64 blocks when segment_size is 1).
let SNAP_REGION_OFFSET_BLOCKS: Int = 16
## A larger manifest would make unmount writes unbounded; refuse and keep the
## in-memory records rather than writing a partial file.
let SNAP_MAX_BYTES: Int = 32768

proc _bytes_to_hex(buf: Bytes) -> String:
    let chars: String = "0123456789abcdef"
    var out: String = ""
    var i: Int = 0
    while i < bytes_len(buf):
        let b: Int = bytes_get(buf, i)
        out = out + chars[(b >> 4) & 0xF]
        out = out + chars[b & 0xF]
        i = i + 1
    return out

proc _hex_to_bytes(hex: String) -> Bytes:
    var out: Bytes = bytes()
    var i: Int = 0
    while i + 1 < len(hex):
        var hi: Int = 0
        var lo: Int = 0
        let c1: Int = ord(slice(hex, i, i + 1))
        if c1 >= 48 and c1 <= 57:
            hi = c1 - 48
        elif c1 >= 97 and c1 <= 102:
            hi = c1 - 97 + 10
        let c2: Int = ord(slice(hex, i + 1, i + 2))
        if c2 >= 48 and c2 <= 57:
            lo = c2 - 48
        elif c2 >= 97 and c2 <= 102:
            lo = c2 - 97 + 10
        bytes_push(out, (hi << 4) | lo)
        i = i + 2
    return out

proc _hex_name(s: String) -> String:
    return _bytes_to_hex(bytes(s))

proc _unhex_name(h: String) -> String:
    ## bytes_to_string handles UTF-8; chr() only covers ASCII and returns nil
    ## for the upper half, which would silently corrupt a non-ASCII name.
    return bytes_to_string(_hex_to_bytes(h))

proc _parse_bool(s: String) -> Bool:
    return s == "true" or s == "1"

class Snapshot:
    proc init(self, name: String, root_block: Int, subvol_id: Int, creation_time: Int, gen: Int):
        self.name = name
        self.root_block = root_block
        self.subvol_id = subvol_id
        self.creation_time = creation_time
        self.generation = gen
        self.deleted = false
        ## Roots captured by VFS when the snapshot was taken. A snapshot made
        ## by the old engine has only root_block and no manifest; diff reports
        ## that it can compare roots but not files.
        self.inode_root = root_block
        self.extent_root = root_block
        self.writable = false
        self.manifest_known = false
        self.manifest = {}

    ## Record the tree roots and per-inode manifest captured at creation time.
    proc capture(self, inode_root: Int, extent_root: Int, manifest: Dict):
        self.inode_root = inode_root
        self.extent_root = extent_root
        self.manifest = manifest
        self.manifest_known = true

    proc set_writable(self, flag: Bool):
        self.writable = flag

    proc is_read_only(self) -> Bool:
        return not self.writable

    proc manifest_size(self) -> Int:
        return len(dict_keys(self.manifest))

    proc to_dict(self) -> Dict:
        return {
            "name": self.name,
            "root_block": self.root_block,
            "subvol_id": self.subvol_id,
            "creation_time": self.creation_time,
            "generation": self.generation,
            "inode_root": self.inode_root,
            "extent_root": self.extent_root,
            "writable": self.writable,
            "manifest_known": self.manifest_known,
            "manifest_size": self.manifest_size()
        }

class Subvolume:
    proc init(self, id: Int, name: String, root_block: Int, gen: Int):
        self.id = id
        self.name = name
        self.root_block = root_block
        ## Tree roots the subvolume currently points at. Until a caller records
        ## them, the legacy root_block is all there is.
        self.root_inode = root_block
        self.root_extent = root_block
        self.generation = gen
        self.writable = true
        self.snapshots = {}

    proc set_roots(self, inode_root: Int, extent_root: Int):
        self.root_inode = inode_root
        self.root_extent = extent_root

    proc create_snapshot(self, snap_name: String, current_time: Int) -> Snapshot:
        let snap = Snapshot(snap_name, self.root_block, self.id, current_time, self.generation)
        self.snapshots[snap_name] = snap
        return snap

    ## Snapshot with the live tree roots and inode manifest supplied by the
    ## caller. This is what makes diff meaningful; create_snapshot() remains
    ## for callers that only track a root number.
    proc create_snapshot_full(self, snap_name: String, current_time: Int,
                              inode_root: Int, extent_root: Int, manifest: Dict) -> Snapshot:
        let snap = Snapshot(snap_name, inode_root, self.id, current_time, self.generation)
        snap.capture(inode_root, extent_root, manifest)
        self.snapshots[snap_name] = snap
        return snap

    proc get_snapshot(self, snap_name: String) -> Snapshot:
        if dict_has(self.snapshots, snap_name):
            return self.snapshots[snap_name]
        return nil

    proc delete_snapshot(self, snap_name: String) -> Bool:
        if dict_has(self.snapshots, snap_name):
            let snap = self.snapshots[snap_name]
            snap.deleted = true
            dict_delete(self.snapshots, snap_name)
            return true
        return false

    proc snapshot_count(self) -> Int:
        return len(dict_keys(self.snapshots))

    ## Delete the oldest snapshot(s) beyond `keep`. Ties on creation_time are
    ## broken by dictionary order; the policy is time-based, not name-based.
    proc rotate(self, keep: Int) -> Int:
        var dropped: Int = 0
        if keep < 0:
            return 0
        while self.snapshot_count() > keep:
            var names = dict_keys(self.snapshots)
            if len(names) == 0:
                break
            var oldest: String = names[0]
            var oldest_time: Int = self.snapshots[oldest].creation_time
            for n in names:
                if self.snapshots[n].creation_time < oldest_time:
                    oldest = n
                    oldest_time = self.snapshots[n].creation_time
            let snap = self.snapshots[oldest]
            snap.deleted = true
            dict_delete(self.snapshots, oldest)
            dropped = dropped + 1
        return dropped

    proc to_dict(self) -> Dict:
        var snap_dicts = {}
        for snap_name in dict_keys(self.snapshots):
            snap_dicts[snap_name] = self.snapshots[snap_name].to_dict()
        return {
            "id": self.id,
            "name": self.name,
            "root_block": self.root_block,
            "root_inode": self.root_inode,
            "root_extent": self.root_extent,
            "generation": self.generation,
            "writable": self.writable,
            "snapshot_count": self.snapshot_count(),
            "snapshots": snap_dicts
        }

class SnapshotEngine:
    proc init(self):
        self.subvolumes = {}
        self.next_subvol_id = 1
        self.next_generation = 1
        ## Zero means unlimited. Set by VFS from its configuration.
        self.snapshot_limit = 0

    proc create_subvolume(self, name: String, root_block: Int) -> Subvolume:
        let gen = self.next_generation
        self.next_generation = self.next_generation + 1
        let subvol = Subvolume(self.next_subvol_id, name, root_block, gen)
        self.subvolumes[name] = subvol
        self.next_subvol_id = self.next_subvol_id + 1
        return subvol

    ## Return the named subvolume, creating it at the supplied roots if it does
    ## not exist yet. The live volume's default subvolume goes through here.
    proc ensure_subvolume(self, name: String, root_block: Int,
                          inode_root: Int, extent_root: Int) -> Subvolume:
        let existing = self.get_subvolume(name)
        if existing != nil:
            existing.set_roots(inode_root, extent_root)
            existing.root_block = inode_root
            return existing
        let subvol = self.create_subvolume(name, inode_root)
        subvol.set_roots(inode_root, extent_root)
        return subvol

    proc get_subvolume(self, name: String) -> Subvolume:
        if dict_has(self.subvolumes, name):
            return self.subvolumes[name]
        return nil

    proc delete_subvolume(self, name: String) -> Bool:
        if dict_has(self.subvolumes, name):
            dict_delete(self.subvolumes, name)
            return true
        return false

    proc create_snapshot(self, subvol_name: String, snap_name: String, current_time: Int) -> Snapshot:
        let subvol = self.get_subvolume(subvol_name)
        if subvol == nil:
            return nil
        let snap = subvol.create_snapshot(snap_name, current_time)
        if self.snapshot_limit > 0:
            subvol.rotate(self.snapshot_limit)
        return snap

    proc create_snapshot_full(self, subvol_name: String, snap_name: String, current_time: Int,
                              inode_root: Int, extent_root: Int, manifest: Dict) -> Snapshot:
        let subvol = self.get_subvolume(subvol_name)
        if subvol == nil:
            return nil
        let snap = subvol.create_snapshot_full(snap_name, current_time, inode_root, extent_root, manifest)
        if self.snapshot_limit > 0:
            subvol.rotate(self.snapshot_limit)
        return snap

    proc delete_snapshot(self, subvol_name: String, snap_name: String) -> Bool:
        let subvol = self.get_subvolume(subvol_name)
        if subvol == nil:
            return false
        return subvol.delete_snapshot(snap_name)

    proc list_snapshots(self, subvol_name: String) -> Array:
        let subvol = self.get_subvolume(subvol_name)
        if subvol == nil:
            return []
        var result = []
        for snap_name in dict_keys(subvol.snapshots):
            push(result, subvol.snapshots[snap_name])
        return result

    proc list_subvolumes(self) -> Array:
        var result = []
        for name in dict_keys(self.subvolumes):
            push(result, self.subvolumes[name])
        return result

    proc snapshot_count(self) -> Int:
        var total: Int = 0
        for name in dict_keys(self.subvolumes):
            total = total + self.subvolumes[name].snapshot_count()
        return total

    proc has_snapshots(self) -> Bool:
        return self.snapshot_count() > 0

    ## Clone a snapshot into an independent writable subvolume. In engine terms
    ## this is the "writable snapshot": the new subvolume starts at the same
    ## roots but has its own id and generation, so later snapshots of it do not
    ## move the original.
    proc create_subvolume_from_snapshot(self, subvol_name: String, snap_name: String,
                                        new_name: String) -> Subvolume:
        let subvol = self.get_subvolume(subvol_name)
        if subvol == nil:
            return nil
        let snap = subvol.get_snapshot(snap_name)
        if snap == nil:
            return nil
        let clone = Subvolume(self.next_subvol_id, new_name, snap.inode_root, self.next_generation)
        clone.set_roots(snap.inode_root, snap.extent_root)
        clone.writable = true
        self.subvolumes[new_name] = clone
        self.next_subvol_id = self.next_subvol_id + 1
        self.next_generation = self.next_generation + 1
        return clone

    proc diff_snapshots(self, subvol_name: String, snap1_name: String, snap2_name: String) -> Dict:
        let subvol = self.get_subvolume(subvol_name)
        if subvol == nil:
            return {}
        let snap1 = subvol.get_snapshot(snap1_name)
        let snap2 = subvol.get_snapshot(snap2_name)
        if snap1 == nil or snap2 == nil:
            return {}
        var diff = {}
        diff["subvolume"] = subvol_name
        diff["snap1"] = snap1_name
        diff["snap2"] = snap2_name
        diff["snap1_root"] = snap1.root_block
        diff["snap2_root"] = snap2.root_block
        diff["snap1_gen"] = snap1.generation
        diff["snap2_gen"] = snap2.generation
        diff["snap1_inode_root"] = snap1.inode_root
        diff["snap2_inode_root"] = snap2.inode_root
        diff["snap1_extent_root"] = snap1.extent_root
        diff["snap2_extent_root"] = snap2.extent_root

        var added: Array = []
        var removed: Array = []
        var modified: Array = []
        if not snap1.manifest_known or not snap2.manifest_known:
            ## Roots still answer "did anything change?" but not what.
            diff["changed"] = snap1.inode_root != snap2.inode_root or snap1.extent_root != snap2.extent_root or snap1.generation != snap2.generation
            diff["detail"] = "roots-only"
            diff["added"] = added
            diff["removed"] = removed
            diff["modified"] = modified
            return diff

        let keys1 = dict_keys(snap1.manifest)
        let keys2 = dict_keys(snap2.manifest)
        for k in keys2:
            if not dict_has(snap1.manifest, k):
                push(added, tonumber(k))
            elif snap1.manifest[k] != snap2.manifest[k]:
                push(modified, tonumber(k))
        for k in keys1:
            if not dict_has(snap2.manifest, k):
                push(removed, tonumber(k))
        diff["added"] = added
        diff["removed"] = removed
        diff["modified"] = modified
        diff["changed"] = len(added) > 0 or len(removed) > 0 or len(modified) > 0
        diff["detail"] = "manifest"
        return diff

    proc get_generation(self) -> Int:
        let gen = self.next_generation
        self.next_generation = self.next_generation + 1
        return gen

    ## ------------------------------------------------------------------
    ## Persistence
    ## ------------------------------------------------------------------

    proc serialize(self) -> String:
        var out: String = SNAP_MAGIC + "\n"
        for name in dict_keys(self.subvolumes):
            let sv = self.subvolumes[name]
            out = out + "V " + _hex_name(name) + " " + str(sv.id) + " " + str(sv.generation) + " "
            out = out + str(sv.root_block) + " " + str(sv.root_inode) + " " + str(sv.root_extent) + "\n"
            for snap_name in dict_keys(sv.snapshots):
                let sn = sv.snapshots[snap_name]
                out = out + "S " + _hex_name(name) + " " + _hex_name(snap_name) + " "
                out = out + str(sn.root_block) + " " + str(sn.inode_root) + " " + str(sn.extent_root) + " "
                out = out + str(sn.creation_time) + " " + str(sn.generation) + " "
                out = out + str(sn.writable) + " " + str(sn.manifest_known) + "\n"
                if sn.manifest_known:
                    for ino_key in dict_keys(sn.manifest):
                        out = out + "M " + str(ino_key) + " " + sn.manifest[ino_key] + "\n"
                    out = out + "E\n"
        return out

    ## Replace this engine's contents with a serialized manifest. Malformed
    ## lines are skipped rather than failing the mount: a torn tail should cost
    ## the records it damaged, not the whole volume.
    proc load_text(self, text: String) -> Bool:
        let lines = split(text, "\n")
        if len(lines) == 0 or lines[0] != SNAP_MAGIC:
            return false
        var subvols = {}
        var current = nil
        for line in lines:
            if len(line) == 0:
                continue
            let parts = split(line, " ")
            if parts[0] == "V" and len(parts) >= 7:
                let name = _unhex_name(parts[1])
                let sv = Subvolume(tonumber(parts[2]), name, tonumber(parts[4]), tonumber(parts[3]))
                sv.root_inode = tonumber(parts[5])
                sv.root_extent = tonumber(parts[6])
                subvols[name] = sv
                current = nil
            elif parts[0] == "S" and len(parts) >= 10:
                let sv_name = _unhex_name(parts[1])
                if not dict_has(subvols, sv_name):
                    subvols[sv_name] = Subvolume(0, sv_name, 0, 1)
                let sv = subvols[sv_name]
                let snap_name = _unhex_name(parts[2])
                let sn = Snapshot(snap_name, tonumber(parts[3]), sv.id, tonumber(parts[6]), tonumber(parts[7]))
                sn.inode_root = tonumber(parts[4])
                sn.extent_root = tonumber(parts[5])
                sn.writable = _parse_bool(parts[8])
                sn.manifest_known = _parse_bool(parts[9])
                sv.snapshots[snap_name] = sn
                if sn.manifest_known:
                    current = sn
                else:
                    current = nil
            elif parts[0] == "M" and len(parts) >= 3 and current != nil:
                current.manifest[parts[1]] = parts[2]
            elif parts[0] == "E":
                current = nil

        self.subvolumes = subvols
        ## Recompute the counters so a loaded engine does not reuse an id or a
        ## generation that the manifest already spent.
        self.next_subvol_id = 1
        self.next_generation = 1
        for name in dict_keys(self.subvolumes):
            let sv = self.subvolumes[name]
            if sv.id >= self.next_subvol_id:
                self.next_subvol_id = sv.id + 1
            if sv.generation >= self.next_generation:
                self.next_generation = sv.generation + 1
            for snap_name in dict_keys(sv.snapshots):
                let sn = sv.snapshots[snap_name]
                if sn.generation >= self.next_generation:
                    self.next_generation = sn.generation + 1
        return true

    ## Write the manifest into the reserved SSA slot. Returns the payload byte
    ## count, or 0 when it does not fit / the slot does not exist.
    proc save(self, image: Bytes, ssa_start_blk: Int, region_blocks: Int,
              block_size: Int, path: String = "") -> Int:
        if ssa_start_blk <= 0 or region_blocks <= SNAP_REGION_OFFSET_BLOCKS or block_size <= 0:
            return 0
        let text = self.serialize()
        let payload = bytes(text)
        let capacity = (region_blocks - SNAP_REGION_OFFSET_BLOCKS) * block_size
        if bytes_len(payload) > SNAP_MAX_BYTES or SNAP_HEADER_BYTES + bytes_len(payload) > capacity:
            return 0
        let base = (ssa_start_blk + SNAP_REGION_OFFSET_BLOCKS) * block_size
        let magic = [83, 90, 83, 78, 65, 80, 48, 50]
        var header: Bytes = bytes(SNAP_HEADER_BYTES)
        var i = 0
        while i < 8:
            bytes_set(header, i, magic[i])
            i = i + 1
        var n = bytes_len(payload)
        i = 0
        while i < 4:
            bytes_set(header, 8 + i, n & 0xFF)
            n = n >> 8
            i = i + 1
        if base + SNAP_HEADER_BYTES + bytes_len(payload) <= bytes_len(image):
            bytes_copy_range(image, base, header, 0, SNAP_HEADER_BYTES)
            bytes_copy_range(image, base + SNAP_HEADER_BYTES, payload, 0, bytes_len(payload))
        elif path != "":
            fileio.write_at(path, base, header)
            fileio.write_at(path, base + SNAP_HEADER_BYTES, payload)
        else:
            return 0
        return bytes_len(payload)

    ## Load a manifest written by save(). Returns false when the marker is
    ## absent (a volume that never held snapshots) or the slot is unusable.
    proc load(self, image: Bytes, ssa_start_blk: Int, region_blocks: Int,
              block_size: Int, path: String = "") -> Bool:
        if ssa_start_blk <= 0 or region_blocks <= SNAP_REGION_OFFSET_BLOCKS or block_size <= 0:
            return false
        let base = (ssa_start_blk + SNAP_REGION_OFFSET_BLOCKS) * block_size
        var header: Bytes = bytes(SNAP_HEADER_BYTES)
        var payload: Bytes = bytes()
        let capacity = (region_blocks - SNAP_REGION_OFFSET_BLOCKS) * block_size
        if base + SNAP_HEADER_BYTES <= bytes_len(image):
            bytes_copy_range(header, 0, image, base, SNAP_HEADER_BYTES)
        elif path != "":
            header = fileio.read_at(path, base, SNAP_HEADER_BYTES)
            if bytes_len(header) < SNAP_HEADER_BYTES:
                return false
        else:
            return false
        let magic = [83, 90, 83, 78, 65, 80, 48, 50]
        var i = 0
        while i < 8:
            if int(bytes_get(header, i)) != magic[i]:
                return false
            i = i + 1
        var n: Int = 0
        var shift: Int = 0
        i = 0
        while i < 4:
            n = n | (int(bytes_get(header, 8 + i)) << shift)
            shift = shift + 8
            i = i + 1
        if n <= 0 or n > SNAP_MAX_BYTES or SNAP_HEADER_BYTES + n > capacity:
            return false
        if base + SNAP_HEADER_BYTES + n <= bytes_len(image):
            payload = fileio.slice_bytes(image, base + SNAP_HEADER_BYTES, base + SNAP_HEADER_BYTES + n)
        elif path != "":
            payload = fileio.read_at(path, base + SNAP_HEADER_BYTES, n)
        if bytes_len(payload) != n:
            return false
        return self.load_text(bytes_to_string(payload))

# =============================================================================
# Read-only snapshot view
# =============================================================================

## A read-only namespace rooted at a snapshot's recorded inode and extent trees.
##
## The live VFS keeps its inodes in memory and its extents in the current tree;
## neither describes the snapshot. This class rebuilds the inode map from the
## snapshot's inode root and reads file data through the snapshot's extent root,
## so the same path syntax works without mutating anything.
class SnapshotReader:
    proc init(self, fs, snap):
        self.fs = fs
        self.snap = snap
        self.valid = false
        self.inodes = {}
        self.dirs = {}
        self.extent = nil
        self.itable = nil
        if fs == nil or snap == nil or not snap.manifest_known:
            return
        if snap.inode_root == 0:
            return
        let inode_engine = btree_module.BTreeEngine(fs, snap.inode_root, snap.generation)
        if not inode_engine.root_is_readable():
            return
        self.itable = it_module.InodeTable(inode_engine)
        let entries = self.itable.scan()
        var i = 0
        while i < len(entries):
            let e = entries[i]
            let obj = inode_module.SageFSInode(e["ino"], 0, e["mode"])
            obj.inline_data = e["data"]
            obj.flags = e["flags"]
            if len(e["data"]) > 0:
                obj.set_flag(inode_module.INODE_FLAG_INLINE_DATA)
            else:
                obj.clear_flag(inode_module.INODE_FLAG_INLINE_DATA)
            obj.size = e["size"]
            self.inodes[str(e["ino"])] = obj
            i = i + 1
        if not dict_has(self.inodes, str(SNAP_ROOT_INO)):
            return
        let extent_engine = btree_module.BTreeEngine(fs, snap.extent_root, snap.generation)
        self.extent = extent_module.ExtentTree(extent_engine, fs._init_block_size())
        ## Normalise the root listing once. Directories are decoded on demand
        ## below, but the root was the one case the VFS loader special-cased, and
        ## getting it wrong made an otherwise intact snapshot look empty.
        let root_dir = self._get_dir(SNAP_ROOT_INO)
        if root_dir == nil:
            return
        self.valid = true

    proc _inode(self, ino: Int):
        if not dict_has(self.inodes, str(ino)):
            return nil
        return self.inodes[str(ino)]

    proc read_inode_data(self, ino: Int) -> Bytes:
        let obj = self._inode(ino)
        if obj == nil:
            return bytes()
        if obj.is_inline():
            let raw: Bytes = self.fs._hex_to_bytes(obj.get_inline_data())
            return self.fs._decode_inline_payload(obj, raw)
        return self.fs._read_extent_data(self.extent, ino, obj.size)

    proc _get_dir(self, ino: Int):
        if dict_has(self.dirs, str(ino)):
            return self.dirs[str(ino)]
        let obj = self._inode(ino)
        if obj == nil or not obj.is_dir():
            return nil
        let dm = dir_module.DirManager()
        if not dm.deserialize(self.read_inode_data(ino)):
            return nil
        self.dirs[str(ino)] = dm
        return dm

    proc resolve(self, path: String) -> Int:
        if not self.valid:
            return -1
        if path == "/" or path == "":
            return SNAP_ROOT_INO
        let parts: Array = self.fs.split_path(path)
        var current: Int = SNAP_ROOT_INO
        for part in parts:
            let dm = self._get_dir(current)
            if dm == nil:
                return -1
            let next_ino: Int = dm.lookup(part)
            if next_ino == -1:
                return -1
            current = next_ino
        return current

    proc exists(self, path: String) -> Bool:
        return self.resolve(path) != -1

    proc read_dir(self, path: String) -> Array:
        var out: Array = []
        let ino: Int = self.resolve(path)
        if ino == -1:
            return out
        let dm = self._get_dir(ino)
        if dm == nil:
            return out
        push(out, ".")
        push(out, "..")
        for d in dm.read_dir():
            push(out, d.name)
        return out

    proc read_file(self, path: String) -> Bytes:
        let ino: Int = self.resolve(path)
        if ino == -1:
            return bytes()
        let obj = self._inode(ino)
        if obj == nil or obj.is_dir():
            return bytes()
        return self.read_inode_data(ino)

    proc stat(self, path: String) -> Dict:
        let ino: Int = self.resolve(path)
        if ino == -1:
            return {}
        let obj = self._inode(ino)
        if obj == nil:
            return {}
        var kind = "file"
        if obj.is_dir():
            kind = "dir"
        return {"ino": ino, "size": obj.size, "mode": obj.mode, "type": kind}

    proc snapshot_name(self) -> String:
        return self.snap.name

    proc generation(self) -> Int:
        return self.snap.generation

    proc inode_root(self) -> Int:
        return self.snap.inode_root

    proc extent_root(self) -> Int:
        return self.snap.extent_root
