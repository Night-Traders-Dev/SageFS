## Snapshot records through a real mount: create, diff, rotate, persist, delete.
##
## The engine tests in test_snapshot.sage cover the data structures. This file
## checks the part that only a mounted volume can: that VFS captures the tree
## roots and inode manifest, that the records survive unmount/remount through
## the reserved SSA slot, and that rotation uses the persisted creation times.

import vfs
import mkfs

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: Any, expected: Any):
    if str(got) == str(expected):
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

proc check_bool(name: String, got: Bool):
    check(name, got, true)

proc has_ino(arr: Array, v: Int) -> Bool:
    for x in arr:
        if x == v:
            return true
    return false

proc has_snap(snaps: Array, name: String) -> Bool:
    for s in snaps:
        if s.name == name:
            return true
    return false

let dev: String = "/tmp/sagefs_snapshot_io.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 64, "label": "SnapIO",
                         "block_size": 4096, "segment_size": 128,
                         "force": true, "check": false})

var fs: vfs.VFS = vfs.VFS(dev)
check_bool("mount", fs.mount())

var afd: Int = fs.create_file("/a.txt")
fs.write(afd, bytes("one"))
fs.close(afd)
var gfd: Int = fs.create_file("/gone.txt")
fs.write(gfd, bytes("temporary"))
fs.close(gfd)
let a_ino: Int = fs.resolve_path("/a.txt")
let gone_ino: Int = fs.resolve_path("/gone.txt")
check_bool("snapshot s1", fs.create_snapshot_at("s1", 100))
check("snapshot count", fs.snapshot_count(), 1)

## GC must refuse while a snapshot exists, even for a fully free segment:
## snapshot blocks are not reference-counted, so collecting could reuse them.
var gate_victim: Int = -1
var gs: Int = 1
while gs < fs.segment.total_segments and gate_victim < 0:
    let ge = fs.segment.get_entry(gs)
    var glive: Int = 0
    var b: Int = 0
    while b < fs.segment.blocks_per_segment:
        if ge.is_valid(b):
            glive = glive + 1
        b = b + 1
    if glive == 0:
        gate_victim = gs
    gs = gs + 1
check_bool("found a free segment for the GC gate", gate_victim > 0)
if gate_victim > 0:
    let refused_before: Int = fs.gc.segments_refused
    check_bool("GC refuses while a snapshot exists", not fs.gc.do_gc(gate_victim))
    check("refusal is counted", fs.gc.segments_refused, refused_before + 1)

## Change three ways: edit a file, add one, delete one.
let afd2: Int = fs.open("/a.txt", vfs.O_WRONLY | vfs.O_APPEND)
fs.write(afd2, bytes("two"))
fs.close(afd2)
let bfd: Int = fs.create_file("/b.txt")
fs.write(bfd, bytes("brand new"))
fs.close(bfd)
let b_ino: Int = fs.resolve_path("/b.txt")
fs.unlink("/gone.txt")
check_bool("snapshot s2", fs.create_snapshot_at("s2", 200))

let d = fs.diff_snapshots("s1", "s2")
check("diff uses manifests", d["detail"], "manifest")
check("one added", len(d["added"]), 1)
check_bool("added is the new file", has_ino(d["added"], b_ino))
check("one removed", len(d["removed"]), 1)
check_bool("removed is the deleted file", has_ino(d["removed"], gone_ino))
check_bool("edited file is modified", has_ino(d["modified"], a_ino))
check_bool("diff reports changes", d["changed"])
check_bool("unmount", fs.unmount())

let fs2: vfs.VFS = vfs.VFS(dev)
check_bool("remount", fs2.mount())
check("snapshots survive remount", fs2.snapshot_count(), 2)
let d2 = fs2.diff_snapshots("s1", "s2")
check("diff survives remount", d2["detail"], "manifest")
check_bool("added list survives remount", has_ino(d2["added"], b_ino))
check_bool("removed list survives remount", has_ino(d2["removed"], gone_ino))

## Rotation: two is the limit, so taking a third drops the oldest by time.
fs2.snapshot.snapshot_limit = 2
check_bool("snapshot s3", fs2.create_snapshot_at("s3", 300))
check("rotation enforces the limit", fs2.snapshot_count(), 2)
let snaps = fs2.list_snapshots()
check_bool("s1 rotated out", not has_snap(snaps, "s1"))
check_bool("s2 kept", has_snap(snaps, "s2"))
check_bool("s3 kept", has_snap(snaps, "s3"))
check_bool("unmount after rotation", fs2.unmount())

let fs3: vfs.VFS = vfs.VFS(dev)
check_bool("mount after rotation", fs3.mount())
check("rotated set survives remount", fs3.snapshot_count(), 2)
check_bool("s1 still gone", not has_snap(fs3.list_snapshots(), "s1"))

check_bool("delete s2", fs3.delete_snapshot("s2"))
check("count after delete", fs3.snapshot_count(), 1)
check_bool("delete s2 again fails", not fs3.delete_snapshot("s2"))
check_bool("anonymous snapshot refused", not fs3.create_snapshot(""))
check("diff of missing snapshots is empty",
      len(dict_keys(fs3.diff_snapshots("s1", "s9"))), 0)
check_bool("unmount after delete", fs3.unmount())

let fs4: vfs.VFS = vfs.VFS(dev)
check_bool("final mount", fs4.mount())
check("deletion survives remount", fs4.snapshot_count(), 1)
check_bool("s2 still gone", not has_snap(fs4.list_snapshots(), "s2"))
check_bool("s3 still present", has_snap(fs4.list_snapshots(), "s3"))
check_bool("final unmount", fs4.unmount())

print("")
print("Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed == 0:
    print("ALL TESTS PASSED")
else:
    print("SOME TESTS FAILED")
