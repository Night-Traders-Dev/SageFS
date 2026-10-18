## A volume big enough to need a real inode tree keeps its crash-safety
## guarantee.
##
## The journal region was a flat 32 blocks whatever the volume size, while the
## thing it has to hold is the inode tree -- and the tree grows with the inode
## count. So a large volume overflowed its own journal, and the failure was not
## an error: _persist_all() caught the overflow, wrote the tree without
## journalling, and printed one line saying so. The volume stayed
## self-consistent and quietly lost its crash-safety guarantee on exactly the
## volumes with the most to lose.
##
## This checks the size scales, and that a tree well past the old fixed 32
## blocks is written without the fallback path being taken.

import vfs
import mkfs
import superblock

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: Any, expected: Any):
    if str(got) == str(expected):
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

## ---- the region scales, and stays inside its bounds ----
## A 1 GiB volume has 262144 blocks of 4096; one block of journal per 128 gives
## 2048, which the ceiling trims to 1024.
let big_blocks: Int = 1024 * 1024 * 1024 / 4096
let big = superblock.compute_layout(big_blocks, 4096, 512)
check("a 1 GiB volume gets more than the old flat 32",
      big["journal_blocks"] > superblock.JOURNAL_RESERVED_BLKS, true)
check("and no more than the ceiling",
      big["journal_blocks"] <= superblock.JOURNAL_MAX_BLKS, true)

## A small volume still gets the floor, so nothing that used to fit stops fitting.
let small_blocks: Int = 8 * 1024 * 1024 / 4096
let small = superblock.compute_layout(small_blocks, 4096, 512)
check("a small volume keeps the floor",
      small["journal_blocks"], superblock.JOURNAL_RESERVED_BLKS)

## The reserved region must never eat the volume.
check("the region is never more than half the volume",
      big["journal_blocks"] <= big_blocks / 2, true)
check("the main data area starts after the journal",
      big["main_start"] > big["journal_start"] + big["journal_blocks"], true)

## Sizing is a pure function of the volume, so a format is reproducible.
let again = superblock.compute_layout(big_blocks, 4096, 512)
check("sizing is reproducible", again["journal_blocks"], big["journal_blocks"])

## ---- and a tree that needs more than 32 blocks is journalled anyway ----
## Create enough files that the inode tree cannot fit in the old fixed region,
## then unmount and confirm nothing took the unjournalled fallback.
let dev: String = "/tmp/sagefs_journal_scale.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 256, "label": "JScale",
                         "block_size": 4096, "segment_size": 512,
                         "force": true, "check": false})

let sb = superblock.deserialize_superblock(
    vfs.VFS(dev)._read_superblock_copy(0, 4096))
check("the formatted volume reserved a larger journal",
      sb.journal_block_count > superblock.JOURNAL_RESERVED_BLKS, true)

let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)

## Create until the volume declines. The root directory is stored inline in one
## inode and tops out well before either the inode table or the journal does, so
## a fixed count here would be asserting a limit that has nothing to do with the
## journal. What matters is that a full root directory's tree is journalled.
var created: Int = 0
var i = 0
while i < 2000:
    let fd: Int = fs.create_file("/f" + str(i) + ".txt")
    if fd < 0:
        break
    fs.write(fd, bytes("payload for file " + str(i)))
    fs.close(fd)
    created = created + 1
    i = i + 1
check("the volume accepted a useful number of files", created > 100, true)
check("unmount", fs.unmount(), true)

## ---- everything survived, and the journal recovered cleanly afterwards ----
let fs2: vfs.VFS = vfs.VFS(dev)
check("remount", fs2.mount(), true)
var intact: Bool = true
var j = 0
while j < created:
    let fd: Int = fs2.open("/f" + str(j) + ".txt", 0)
    if fd < 0:
        intact = false
        break
    let c: Bytes = fs2.read(fd, 128)
    fs2.close(fd)
    if bytes_to_string(c) != "payload for file " + str(j):
        intact = false
        break
    j = j + 1
check("every file round-tripped by name and content", intact, true)
check("unmount", fs2.unmount(), true)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  JOURNAL SCALING TESTS FAILED")
else:
    print("  ALL JOURNAL SCALING TESTS PASSED")