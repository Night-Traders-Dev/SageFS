## Nested directories and their files must survive unmount/remount.
##
## The README listed "only one directory can persist" as a known issue: _save_dir()
## wrote a directory listing into the inode-entry slot at area_start regardless of
## which inode was the parent, so every directory saved over the same slot and
## only the root survived -- and only because _get_dir(ROOT_INO) short-circuited
## to the in-memory DirManager.
##
## That is no longer what the code does. _save_dir() puts the listing on the
## inode's own inline payload and _persist_all() writes each inode's payload at
## its own slot, so the claim is stale. This test is here so it cannot quietly
## become true again -- it is the failure mode that loses whole subtrees, and it
## would not show up in any test that only ever wrote to the root directory.

import vfs
import mkfs

let dev = "/tmp/sagefs_dir_persist.img"

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: String, expected: String):
    if got == expected:
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=[" + got + "] expected=[" + expected + "]")

proc check_bool(name: String, got: Bool, expected: Bool):
    check(name, str(got), str(expected))

## Read a whole file back as text. The VFS takes Bytes, not String: write() with
## a String reports 0 written, because bytes_len() of a String is 0.
proc slurp(fs, path: String) -> String:
    let fd: Int = fs.open(path, 0)
    if fd < 0:
        return "<open-failed>"
    let data: Bytes = fs.read(fd, 65536)
    fs.close(fd)
    var out: String = ""
    var i: Int = 0
    while i < bytes_len(data):
        out = out + chr(bytes_get(data, i))
        i = i + 1
    return out

proc write_file(fs, path: String, text: String) -> String:
    let fd: Int = fs.create_file(path)
    if fd < 0:
        return "create-failed"
    let n: Int = fs.write(fd, bytes(text))
    fs.close(fd)
    return str(n)

## Directory listing order is an implementation detail; membership and count
## are what the test is about. Asserting the exact sequence would make this fail
## on a harmless reordering rather than on a lost subtree.
proc listing_has(fs, path: String, name: String) -> Bool:
    let names: Array = fs.readdir(path)
    var i: Int = 0
    while i < len(names):
        if names[i] == name:
            return true
        i = i + 1
    return false

proc listing_len(fs, path: String) -> Int:
    return len(fs.readdir(path))

mkfs.format_device(dev, {"device": dev, "size_mb": 256, "label": "DirPersist",
                         "block_size": 4096, "segment_size": 512,
                         "force": true, "check": false})

let fs: vfs.VFS = vfs.VFS(dev)
check_bool("mount", fs.mount(), true)

check_bool("mkdir /a", fs.mkdir("/a"), true)
check_bool("mkdir /a/b", fs.mkdir("/a/b"), true)
check_bool("mkdir /a/b/c", fs.mkdir("/a/b/c"), true)
check_bool("mkdir /z (sibling of /a)", fs.mkdir("/z"), true)

check("write at the root reports every byte", write_file(fs, "/top.txt", "top-level"), str(len("top-level")))
check("write one level down reports every byte", write_file(fs, "/a/one.txt", "depth-one"), str(len("depth-one")))
check("write three levels down reports every byte", write_file(fs, "/a/b/c/three.txt", "depth-three"), str(len("depth-three")))

## Contents must be right *before* unmount too, or a later failure could be
## mistaken for a persistence problem rather than a write problem.
check("root file reads back before unmount", slurp(fs, "/top.txt"), "top-level")
check("nested file reads back before unmount", slurp(fs, "/a/b/c/three.txt"), "depth-three")

check_bool("unmount", fs.unmount(), true)

let fs2: vfs.VFS = vfs.VFS(dev)
check_bool("remount", fs2.mount(), true)

## The listings are the point of the test: if every directory saved to the same
## slot, these would all be the root's listing.
## The listings are the point of the test: if every directory saved to the same
## slot, these would all be the root's listing.
check_bool("root still lists its own entries", listing_has(fs2, "/", "top.txt"), true)
check_bool("root still lists a", listing_has(fs2, "/", "a"), true)
check_bool("root still lists z", listing_has(fs2, "/", "z"), true)
check_bool("root listing is not a nested one", listing_has(fs2, "/", "one.txt"), false)

check_bool("/a lists b", listing_has(fs2, "/a", "b"), true)
check_bool("/a lists its own file", listing_has(fs2, "/a", "one.txt"), true)
check_bool("/a listing is not the root's", listing_has(fs2, "/a", "top.txt"), false)

check_bool("/a/b lists c", listing_has(fs2, "/a/b", "c"), true)
check_bool("/a/b listing is not its parent's", listing_has(fs2, "/a/b", "b"), false)

check_bool("/a/b/c lists its own file", listing_has(fs2, "/a/b/c", "three.txt"), true)
check_bool("/a/b/c listing is not its parent's", listing_has(fs2, "/a/b/c", "c"), false)

## Each directory has . and .. plus exactly its own entries.
check("/a holds two entries and the dot pair", str(listing_len(fs2, "/a")), "4")
check("/a/b holds one entry and the dot pair", str(listing_len(fs2, "/a/b")), "3")
check("/a/b/c holds one entry and the dot pair", str(listing_len(fs2, "/a/b/c")), "3")

check("root file survived", slurp(fs2, "/top.txt"), "top-level")
check("one-level file survived", slurp(fs2, "/a/one.txt"), "depth-one")
check("three-level file survived", slurp(fs2, "/a/b/c/three.txt"), "depth-three")

## A file created at depth must not be reachable only from the root listing: the
## path has to resolve through the nested directories.
check_bool("resolve three levels deep", fs2.resolve_path("/a/b/c/three.txt") > 0, true)
check_bool("resolve a sibling directory", fs2.resolve_path("/z") > 0, true)

check_bool("second unmount", fs2.unmount(), true)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  DIR PERSISTENCE TESTS FAILED")
else:
    print("  ALL DIR PERSISTENCE TESTS PASSED")
