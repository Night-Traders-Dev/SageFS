## A directory that outgrows its inode spills to blocks and survives a remount.
##
## Directory entries used to live in the directory inode's inline data, capped at
## INLINE_DATA_MAX -- about 94 entries. Past that, set_inline_data() refused,
## changed nothing, and the listing stopped being recorded: the inodes were still
## written to the table, so the files existed and were unreachable by name.
##
## This took three attempts, and every failure was silent until a remount:
##
## 1. The spill handed _migrate_inline_to_blocks the raw hex string. That function
##    hex-decodes, and the extent read path returns block bytes undecoded, so
##    DirManager parsed hex text and the directory read back empty.
## 2. It took the payload off the inode, which is wrong for a directory: the spill
##    runs only after set_inline_data has *refused* the new listing and left the
##    old one in place, so it spilled the old listing and discarded the new.
## 3. inode_obj.size was never updated. read_inode_data() allocates from size and
##    lays extents in by file offset, and size was last written by the last
##    successful set_inline_data -- the hex length, twice the truth, frozen at the
##    inline boundary.
##
## And the one that hid all the others: the loader called set_inline_data("") on a
## spilled directory, which sets the inline bit for an empty payload. is_inline()
## was then true, read_inode_data() took the inline branch and never consulted the
## extents that were sitting there intact. Separately, mount only loaded the root's
## listing when it was inline, and _get_dir answers the root from a cached manager,
## so a spilled root was never given its listing at all.

import vfs
import mkfs
import fsck as fsck_module

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: Any, expected: Any):
    if str(got) == str(expected):
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

let dev: String = "/tmp/sagefs_bigdir.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 512, "label": "BigDir",
                         "block_size": 4096, "segment_size": 512,
                         "force": true, "check": false})
let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)

## 120 is past the ~94 entries an inline directory could hold, and modest on
## purpose: creating a file re-serialises the whole listing, so this workload is
## quadratic and the VM's loop iteration limit is closer than it looks.
let target: Int = 120
var created: Int = 0
var i = 0
while i < target:
    let fd: Int = fs.create_file("/f" + str(i) + ".txt")
    if fd < 0:
        break
    fs.write(fd, bytes("payload " + str(i)))
    fs.close(fd)
    created = created + 1
    i = i + 1
check("a directory now holds past the old inline ceiling", created, target)
check("and past 94, which is what used to be the limit", created > 94, true)
check("it actually spilled to blocks", fs.inode.get_inode(fs.resolve_path("/")).is_inline(), false)
check("unmount", fs.unmount(), true)

let fs2: vfs.VFS = vfs.VFS(dev)
check("remount", fs2.mount(), true)
## The exhaustive check: the count comes from the directory itself, read back
## through the extents. mkfs's README.txt and "." and ".." make up the other three.
let listed: Array[String] = fs2.readdir("/")
let listed_n: Int = len(listed)
check("the spilled directory lists every entry", listed_n, created + 3)
let last: Int = fs2.open("/f" + str(created - 1) + ".txt", 0)
check("its last entry is reachable", last >= 0, true)
if last >= 0:
    let c: Bytes = fs2.read(last, 64)
    fs2.close(last)
    check("with the right contents", bytes_to_string(c), "payload " + str(created - 1))
let first: Int = fs2.open("/f0.txt", 0)
check("and its first", first >= 0, true)
if first >= 0:
    fs2.close(first)

## Mount recomputes link counts by walking the tree. That walk used
## InodeManager.read_dir_entries(), which only sees an inline payload, so on a
## spilled directory every entry looked unreferenced and every file came back
## with nlink=0.
check("link counts survive the remount", fs2.stat("/f0.txt")["nlink"], 1)

## fsck's walk had the same defect, and there the consequence was worse than a
## wrong number: `--repair` deletes what the walk cannot reach, so it would have
## deleted every file here. It now reads through the VFS when one is supplied.
let checker = fsck_module.Fsck(fs2.sb, fs2.inode, fs2.nat, fs2.segment, nil, false)
checker.reader = fs2
let rep = checker.run()
check("the tree walk reaches every inode", rep.inodes_scanned, created + 2)
check("no inode is reported as an orphan", len(rep.issues), 0)
check("fsck calls the volume clean", rep.is_clean(), true)
check("unmount", fs2.unmount(), true)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  BIG DIRECTORY TESTS FAILED")
else:
    print("  ALL BIG DIRECTORY TESTS PASSED")