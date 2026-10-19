## create_file() must not hand back a descriptor for a file whose name was refused.
##
## DirManager.add_entry() returns false when a directory is full — 200 entries.
## create_file() ignored that return value, so past the limit it created an inode,
## returned a working descriptor, and dropped the name on the floor. The file
## existed, wrote and read back through that descriptor, and was then unreachable
## by name and absent from the listing after a remount. Accepted, never lost, and
## never findable — which is the worst of the three outcomes.
##
## _dir_has_room() was supposed to catch this first, but it only compared the
## listing against INLINE_DATA_MAX and never against MAX_INLINE_DENTRIES, so the
## two limits disagreed and the second one won silently.
##
## mkdir() had the same ignored return and additionally reported success for a
## directory that was never linked.

import vfs
import mkfs
import dir as dir_module

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: Any, expected: Any):
    if str(got) == str(expected):
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

let dev: String = "/tmp/sagefs_dircap.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 512, "label": "DirCap",
                         "block_size": 4096, "segment_size": 512,
                         "force": true, "check": false})
let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)

## add_entry() refuses at the cap -- checked directly, which is cheap and is the
## unit the bug was in.
let probe = dir_module.DirManager()
var n = 0
while n < dir_module.MAX_INLINE_DENTRIES:
    probe.add_entry("e" + str(n), n + 1, 1)
    n = n + 1
check("add_entry accepts up to the cap", len(probe.read_dir()), dir_module.MAX_INLINE_DENTRIES)
check("and refuses one past it", probe.add_entry("overflow", 999, 1), false)
check("leaving the count where it was", len(probe.read_dir()), dir_module.MAX_INLINE_DENTRIES)

## Fill a real directory past its cap. Creating a file re-serialises the whole
## listing each time, so this is quadratic; keep the file checks to a sample rather
## than statting every one of 200 entries.
## Fill a real directory until it refuses.
##
## Which limit stops it first depends on storage: MAX_INLINE_DENTRIES is 200, but
## an inline directory hits INLINE_DATA_MAX first and tops out near 113. So the
## count asserted here is "however many it takes", and the properties that matter
## are checked around it rather than the exact number.
var accepted: Int = 0
var i = 0
while i < 400:
    let fd: Int = fs.create_file("/f" + str(i) + ".txt")
    if fd < 0:
        break
    fs.close(fd)
    accepted = accepted + 1
    i = i + 1
check("the directory filled up", accepted > 0, true)
check("stopped at a real ceiling rather than running away", accepted < 400, true)
check("nothing past the ceiling was created",
      fs.stat("/f" + str(accepted) + ".txt")["exists"], false)
check("and the last accepted one was",
      fs.stat("/f" + str(accepted - 1) + ".txt")["exists"], true)

## The refused creates must not have left orphan inodes behind: an inode nothing
## points at is written to the inode table on every unmount and never reclaimed, so
## a caller retrying on failure would grow the table forever.
let before: Int = len(fs.inode.inodes)
var refused_again: Int = 0
var r = 0
while r < 5:
    let fd: Int = fs.create_file("/f" + str(accepted + r) + ".txt")
    if fd < 0:
        refused_again = refused_again + 1
    r = r + 1
check("a full directory keeps refusing", refused_again, 5)
check("and leaves no orphan inodes behind", len(fs.inode.inodes), before)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  DIRECTORY CAPACITY TESTS FAILED")
else:
    print("  ALL DIRECTORY CAPACITY TESTS PASSED")