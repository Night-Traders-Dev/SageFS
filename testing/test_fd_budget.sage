## The descriptor table must be a budget of concurrently open files, not of file
## creations per mount.
##
## close() cleared its slot but next_fd is a monotonically increasing counter that
## nothing decremented, so MAX_FDS (256) was a budget of 256 *creations* per mount
## rather than 256 open files. A session that created and closed 256 files in a row
## -- which any loop does -- ended with a volume that would accept no further
## files, and no free slot to reuse.
##
## The symptom was invisible from the call site: the refusal arrives as -1 from
## create_file(), the same as a full directory or a full volume, so the only
## observable was that the filesystem stopped accepting files partway through.
##
## The obvious fix is wrong on its own. push() appends, so a descriptor's index
## and the fd handed back only agree while the table never shrinks; simply walking
## next_fd back would leave the descriptor appended at the end while `fd` named an
## earlier index, and every read and write through it would hit the wrong slot. The
## test below opens several descriptors and reads them after others have been
## closed and their slots reused, which is what catches that.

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

let dev: String = "/tmp/sagefs_fdbudget.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 512, "label": "FdBudget",
                         "block_size": 4096, "segment_size": 512,
                         "force": true, "check": false})
let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)

## Well past MAX_FDS. Spread over subdirectories because a single directory has its
## own, separate capacity limit and refusing for that reason would look identical
## to refusing for want of a descriptor.
let per_dir: Int = 60
let dirs: Int = 8
var created: Int = 0
var d = 0
while d < dirs:
    check("mkdir /d" + str(d), fs.mkdir("/d" + str(d)), true)
    var i = 0
    while i < per_dir:
        let fd: Int = fs.create_file("/d" + str(d) + "/f" + str(i) + ".txt")
        if fd < 0:
            break
        fs.write(fd, bytes("payload " + str(d) + "/" + str(i)))
        fs.close(fd)
        created = created + 1
        i = i + 1
    d = d + 1
check("created well past MAX_FDS in total", created, dirs * per_dir)
check("and in fact past the old per-mount creation budget", created > 256, true)

## ---- reuse must not alias a live descriptor ----
let a: Int = fs.open("/d0/f0.txt", 0)
let b: Int = fs.open("/d0/f1.txt", 0)
let ca: Bytes = fs.read(a, 64)
let cb: Bytes = fs.read(b, 64)
check("two descriptors read different files", bytes_to_string(ca), "payload 0/0")
check("and the second is its own", bytes_to_string(cb), "payload 0/1")

## Close one, then take a fresh descriptor. That must reuse the freed slot and must
## not disturb the one still open.
fs.close(b)
let c: Int = fs.open("/d0/f2.txt", 0)
check("the new descriptor took the freed slot", c, b)
let cc: Bytes = fs.read(c, 64)
check("and reads its own file", bytes_to_string(cc), "payload 0/2")

## Re-reading `a` needs a rewind: read() advances the offset, so a second read
## from EOF legitimately returns nothing. That is the point -- if it returned the
## new file's contents, the slots would be aliased.
check("the still-open descriptor did not get clobbered", fs.lseek(a, 0, 0), 0)
let ca2: Bytes = fs.read(a, 64)
check("it still reads its own file", bytes_to_string(ca2), "payload 0/0")
fs.close(a)
fs.close(c)

## ---- and a single mount can hold many files open at once ----
var held: Array = []
var expect: Array[String] = []
var d = 0
while d < dirs and len(held) < 200:
    var i = 0
    while i < per_dir and len(held) < 200:
        let path: String = "/d" + str(d) + "/f" + str(i) + ".txt"
        let fd: Int = fs.open(path, 0)
        if fd < 0:
            break
        push(held, fd)
        push(expect, "payload " + str(d) + "/" + str(i))
        i = i + 1
    d = d + 1
check("200 descriptors open at once", len(held), 200)
var still_good: Int = 0
var m = 0
while m < len(held):
    fs.lseek(held[m], 0, 0)
    let cc2: Bytes = fs.read(held[m], 64)
    if bytes_to_string(cc2) == expect[m]:
        still_good = still_good + 1
    m = m + 1
check("every one of them still reads its own file", still_good, 200)
var n = 0
while n < len(held):
    fs.close(held[n])
    n = n + 1
check("unmount", fs.unmount(), true)

## ---- everything is on disk ----
let fs2: vfs.VFS = vfs.VFS(dev)
check("remount", fs2.mount(), true)
var missing: Int = 0
var dd = 0
while dd < dirs:
    var i = 0
    while i < per_dir:
        if not fs2.stat("/d" + str(dd) + "/f" + str(i) + ".txt")["exists"]:
            missing = missing + 1
        i = i + 1
    dd = dd + 1
check("every file survived the remount", missing, 0)
check("unmount", fs2.unmount(), true)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  DESCRIPTOR BUDGET TESTS FAILED")
else:
    print("  ALL DESCRIPTOR BUDGET TESTS PASSED")