## Snapshot read path: namespace, file content, isolation from later writes,
## block lifetime after unlink/truncate, and persistence across a remount.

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

proc pattern(tag: Int, n: Int) -> Bytes:
    let b: Bytes = bytes(n)
    var i: Int = 0
    while i < n:
        bytes_set(b, i, (tag * 29 + i * 11) & 0xFF)
        i = i + 1
    return b

proc has_name(names: Array, wanted: String) -> Bool:
    for n in names:
        if n == wanted:
            return true
    return false

proc check_has(name: String, names: Array, wanted: String):
    check_bool(name, has_name(names, wanted))

proc check_lacks(name: String, names: Array, wanted: String):
    var found = false
    for n in names:
        if n == wanted:
            found = true
    check_bool(name, not found)

let dev: String = "/tmp/sagefs_snapshot_read.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 64, "label": "SnapRead",
                         "block_size": 4096, "segment_size": 128,
                         "force": true, "check": false})

var fs: vfs.VFS = vfs.VFS(dev)
check_bool("mount", fs.mount())

let big_a: Bytes = pattern(3, 12288)
let trunc_a: Bytes = pattern(5, 8192)

var fd: Int = fs.create_file("/keep.txt")
fs.write(fd, bytes("version one"))
fs.close(fd)
fd = fs.create_file("/big.bin")
fs.write(fd, big_a)
fs.close(fd)
fd = fs.create_file("/trunc.bin")
fs.write(fd, trunc_a)
fs.close(fd)
check_bool("mkdir", fs.mkdir("/dir"))
fd = fs.create_file("/dir/nested.txt")
fs.write(fd, bytes("nested v1"))
fs.close(fd)
check_bool("snapshot s1", fs.create_snapshot("s1"))

## Diverge the live filesystem in every way a snapshot has to survive.
fd = fs.open("/keep.txt", vfs.O_WRONLY | vfs.O_TRUNC)
fs.write(fd, bytes("version two"))
fs.close(fd)
fd = fs.open("/big.bin", vfs.O_WRONLY)
fs.write(fd, bytes("NEW!"))
fs.close(fd)
fd = fs.create_file("/new.txt")
fs.write(fd, bytes("after snapshot"))
fs.close(fd)
check_bool("unlink nested", fs.unlink("/dir/nested.txt"))
check("truncate to zero", fs.truncate("/trunc.bin", 0), true)

let r1 = fs.snapshot_reader("s1")
check_bool("reader s1 opens", r1 != nil)
let root_names: Array = r1.read_dir("/")
check_has("root lists keep.txt", root_names, "keep.txt")
check_has("root lists big.bin", root_names, "big.bin")
check_has("root lists trunc.bin", root_names, "trunc.bin")
check_has("root lists dir", root_names, "dir")
check_lacks("snapshot does not see new.txt", root_names, "new.txt")
check_has("snapshot dir still lists nested.txt", r1.read_dir("/dir"), "nested.txt")
check("inline file keeps old bytes", r1.read_file("/keep.txt"), bytes("version one"))
check_bool("block file keeps old bytes", r1.read_file("/big.bin") == big_a)
check_bool("truncated file keeps old bytes", r1.read_file("/trunc.bin") == trunc_a)
check("nested file keeps old bytes", r1.read_file("/dir/nested.txt"), bytes("nested v1"))
check("missing path is not present", r1.exists("/new.txt"), false)
check("nested path resolves", r1.resolve("/dir/nested.txt") > 1, true)
check("directory stat", r1.stat("/dir")["type"], "dir")
check("file stat size", r1.stat("/keep.txt")["size"], 11)

## The live view must have moved on, not just the snapshot stayed still.
check("live inline file is new", fs.read_inode_data(fs.resolve_path("/keep.txt")), bytes("version two"))
let big_live: Bytes = fs.read_inode_data(fs.resolve_path("/big.bin"))
check_bool("live block file starts with the edit", bytes_get(big_live, 0) == ord("N"))
check_bool("live block file keeps its tail", bytes_get(big_live, 5000) == bytes_get(big_a, 5000))
check("live nested file is gone", fs.resolve_path("/dir/nested.txt"), -1)
check("live truncated file is empty", fs.read_inode_data(fs.resolve_path("/trunc.bin")), bytes())
check("live new file exists", fs.read_inode_data(fs.resolve_path("/new.txt")), bytes("after snapshot"))

## Unlinking the live file must not hand its blocks, still named by s1, to the
## next allocation.
check_bool("unlink live big.bin", fs.unlink("/big.bin"))
check_bool("snapshot survives unlinking its file", r1.read_file("/big.bin") == big_a)

## A second snapshot describes the diverged state.
check_bool("snapshot s2", fs.create_snapshot("s2"))
fd = fs.open("/keep.txt", vfs.O_WRONLY | vfs.O_TRUNC)
fs.write(fd, bytes("version three"))
fs.close(fd)
let r2 = fs.snapshot_reader("s2")
check_bool("reader s2 opens", r2 != nil)
check("s2 keeps the middle version", r2.read_file("/keep.txt"), bytes("version two"))
check("s1 is still the first version", r1.read_file("/keep.txt"), bytes("version one"))
check("live is the third version", fs.read_inode_data(fs.resolve_path("/keep.txt")), bytes("version three"))

check_bool("unmount", fs.unmount())
let fs2: vfs.VFS = vfs.VFS(dev)
check_bool("remount", fs2.mount())
let rs1 = fs2.snapshot_reader("s1")
let rs2 = fs2.snapshot_reader("s2")
check_bool("s1 opens after remount", rs1 != nil)
check_bool("s2 opens after remount", rs2 != nil)
check_bool("s1 big file survives remount", rs1.read_file("/big.bin") == big_a)
check("s1 nested file survives remount", rs1.read_file("/dir/nested.txt"), bytes("nested v1"))
check("s2 middle version survives remount", rs2.read_file("/keep.txt"), bytes("version two"))
check("live third version survives remount", fs2.read_inode_data(fs2.resolve_path("/keep.txt")), bytes("version three"))

check_bool("delete s2", fs2.delete_snapshot("s2"))
check_bool("s1 still opens after s2 deletion", fs2.snapshot_reader("s1") != nil)
check_bool("deleted snapshot has no reader", fs2.snapshot_reader("s2") == nil)
check("missing snapshot has no reader", fs2.snapshot_reader("nope"), nil)
check_bool("delete s1", fs2.delete_snapshot("s1"))
check_bool("s1 no longer opens", fs2.snapshot_reader("s1") == nil)

## The filesystem must remain writable with the snapshot references gone.
fd = fs2.create_file("/after.txt")
check("write after snapshot deletion", fs2.write(fd, bytes("still usable")), 12)
fs2.close(fd)
check_bool("unmount after deletion", fs2.unmount())
let fs3: vfs.VFS = vfs.VFS(dev)
check_bool("third mount", fs3.mount())
check("post-deletion file persists", fs3.read_inode_data(fs3.resolve_path("/after.txt")), bytes("still usable"))
check_bool("final unmount", fs3.unmount())

print("")
print("Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed == 0:
    print("ALL TESTS PASSED")
else:
    print("SOME TESTS FAILED")
