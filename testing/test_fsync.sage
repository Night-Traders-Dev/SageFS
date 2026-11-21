## fsync has to mean the data is on the image, not merely that the in-memory
## inode was updated.
##
## The FUSE handler used to call _persist_all(), which writes dirty inode and
## directory metadata. Data still sitting in the pending write buffer was not
## written, and the image window was not written or fsynced. A crash -- or a
## reader of the image -- could see a file whose size and name were committed
## while its blocks were never written.
##
## Copying the backing file while the volume is still mounted is the important
## part of the test: unmount() already flushed everything before this change, so
## a test that unmounts first would pass even with the old fsync handler.

import fileio
import fuse
import mkfs
import sys
import vfs

var TESTS_RUN: Int = 0
var TESTS_PASSED: Int = 0

proc check(name: String, got: Bool, expected: Bool = true):
    TESTS_RUN = TESTS_RUN + 1
    if got == expected:
        TESTS_PASSED = TESTS_PASSED + 1
        print("  PASS  " + name)
    else:
        print("  FAIL  " + name)

proc check_int(name: String, got: Int, want: Int):
    check(name + " (got " + str(got) + ", want " + str(want) + ")", got == want)

proc pattern(n: Int, seed: Int) -> Bytes:
    var out: Bytes = bytes(n)
    var i: Int = 0
    while i < n:
        out[i] = (i * 31 + seed) % 251
        i = i + 1
    return out

proc same_bytes(a: Bytes, b: Bytes) -> Bool:
    if bytes_len(a) != bytes_len(b):
        return false
    var i: Int = 0
    while i < bytes_len(a):
        if bytes_get(a, i) != bytes_get(b, i):
            return false
        i = i + 1
    return true

proc read_all(fs: vfs.VFS, path: String) -> Bytes:
    let fd: Int = fs.open(path, 0)
    if fd < 0:
        return bytes()
    var out: Bytes = bytes()
    var piece: Bytes = fs.read(fd, 4096)
    while bytes_len(piece) > 0:
        bytes_extend(out, piece)
        piece = fs.read(fd, 4096)
    fs.close(fd)
    return out

let dev: String = "/tmp/sagefs_fsync.img"
let image_copy: String = "/tmp/sagefs_fsync_copy.img"
sys.exec("rm -f " + dev + " " + image_copy)
check("format", mkfs.format_device(dev, {"device": dev, "size_mb": 256,
                                         "label": "Fsync", "block_size": 4096,
                                         "segment_size": 512, "force": true,
                                         "check": false}), true)

let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)

## A sync with nothing pending must still be a successful no-op.
check("sync on a clean volume", fs.sync(), true)
check("fsync rejects a negative descriptor", fs.fsync(-1), false)
check("fsync rejects an unused descriptor", fs.fsync(999), false)

## A block-mapped file, so the write path really has deferred data blocks. A
## 64 KiB payload also forces the inode out of inline storage.
let payload: Bytes = pattern(65536, 7)
let fd: Int = fs.create_file("/durable.bin", 577)
check("create block file", fd >= 0, true)
check_int("write block file", fs.write(fd, payload), 65536)

check("mkdir", fs.mkdir("/dir"), true)
let inline_fd: Int = fs.create_file("/dir/inline.txt", 577)
check("create inline file", inline_fd >= 0, true)
let inline_text: String = "fsync keeps directories and inline data"
check_int("write inline file", fs.write(inline_fd, bytes(inline_text)), len(inline_text))

## fsync through the VFS while both descriptors are still open.
check("fsync block file", fs.fsync(fd), true)
check("fsync is repeatable", fs.fsync(fd), true)
check("fsync inline file", fs.fsync(inline_fd), true)
check("sync after fsync", fs.sync(), true)

## The FUSE entry point is what a mounted filesystem actually calls. It has no
## descriptor argument, but must perform the same full flush.
check_int("FUSE fsync returns success", fuse.on_op_fsync(fs, 1), 0)

## Copy the backing image without unmounting or closing the files. This is the
## observation point: if fsync only updated in-memory metadata, the copied
## image has no pending data blocks and the file reads back empty or wrong.
let copied: Int = sys.exec("cp " + dev + " " + image_copy)
check_int("copy image while still mounted", copied, 0)

let copy_fs: vfs.VFS = vfs.VFS(image_copy)
check("mount copied image", copy_fs.mount(), true)
check("block file survives at the filename", copy_fs.stat("/durable.bin")["exists"], true)
check("directory survives", copy_fs.stat("/dir")["exists"], true)
check("inline file survives", copy_fs.stat("/dir/inline.txt")["exists"], true)
let copied_payload: Bytes = read_all(copy_fs, "/durable.bin")
check("block file content survives fsync", same_bytes(copied_payload, payload), true)
let copied_inline: Bytes = read_all(copy_fs, "/dir/inline.txt")
check("inline content survives fsync", bytes_to_string(copied_inline) == inline_text, true)
copy_fs.unmount()

## Fsync must leave the live volume usable, not unmount it or invalidate fds.
check("volume is still mounted", fs.stat("/durable.bin")["exists"], true)
check_int("descriptor still writable after fsync", fs.write(fd, bytes("tail")), 4)
check("fsync appended tail", fs.fsync(fd), true)
let read_fd: Int = fs.open("/durable.bin", 0)
check("reopen the file for reading", read_fd >= 0, true)
check_int("seek back to the tail", fs.lseek(read_fd, 65536, 0), 65536)
let tail: Bytes = fs.read(read_fd, 4)
check("new data reads back after the second fsync", bytes_to_string(tail) == "tail", true)
check("close read descriptor", fs.close(read_fd), true)
check("close after fsync", fs.close(fd), true)
check("closed descriptor is no longer fsyncable", fs.fsync(fd), false)
check("unmount", fs.unmount(), true)

## A final remount checks the ordinary path still works after the shared
## unmount/fsync persistence sequence.
let remount: vfs.VFS = vfs.VFS(dev)
check("remount", remount.mount(), true)
let final_payload: Bytes = read_all(remount, "/durable.bin")
check("original payload plus tail survived unmount", bytes_len(final_payload) == 65540, true)
check("tail is at the end", bytes_to_string(fileio.slice_bytes(final_payload, 65536, 65540)) == "tail", true)
check("unmount remount", remount.unmount(), true)

sys.exec("rm -f " + dev + " " + image_copy)
print("  Results: " + str(TESTS_PASSED) + "/" + str(TESTS_RUN) + " passed")
if TESTS_PASSED == TESTS_RUN:
    print("ALL FSYNC TESTS PASSED")
else:
    print("FSYNC TESTS FAILED")
