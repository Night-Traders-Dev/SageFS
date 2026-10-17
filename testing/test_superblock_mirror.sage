## The superblock must carry a checksum that verifies, and must survive the loss
## of its primary copy.
##
## Two defects, both invisible until something checked them.
##
## 1. **Every volume mkfs produced had an unverifiable checksum.**
##    `total_segments` and `free_segments` were assigned from a division, which
##    yields a fraction in this runtime, so the in-memory superblock held 127.875
##    while the block on disk held 127. `serialize()` hashed the fractional value
##    and stored it, so the checksum described a superblock that was not the one
##    written. This went unnoticed because mount only ever checked the magic, and
##    because the only thing that rewrote the superblock was `unmount()` -- which
##    recomputes. So a volume was broken from format until it was mounted and
##    unmounted once, and no test looked, because none of them verified.
##
## 2. **The superblock was never mirrored**, though the README claimed it was.
##    Only block 0 was ever written. A crash during the superblock write -- the
##    one write that decides where everything else lives -- left nothing to fall
##    back to.
##
## The tests below tear the primary and mount again, and check both that the
## mirror carries the volume and that a checksum that does not verify is
## reported rather than quietly trusted.

import vfs
import mkfs
import imgio
import superblock
import fileio

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: Bool, expected: Bool):
    if got == expected:
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

proc write_file(fs, path: String, text: String):
    let fd: Int = fs.create_file(path)
    if fd < 0:
        return
    fs.write(fd, bytes(text))
    fs.close(fd)

proc read_all(fs, path: String) -> Bytes:
    let fd: Int = fs.open(path, 0)
    if fd < 0:
        return bytes()
    let d: Bytes = fs.read(fd, 65536)
    fs.close(fd)
    return d

proc zero_block(dev: String, blk: Int, bs: Int):
    var zeros: Bytes = bytes()
    var i: Int = 0
    while i < bs:
        bytes_push(zeros, 0)
        i = i + 1
    fileio.write_at(dev, blk * bs, zeros)

## ---- a formatted volume's superblock verifies ----
let dev: String = "/tmp/sagefs_sb_mirror.img"
mkfs.format_device(dev, {"device": dev, "size_mb": 256, "label": "SbMirror",
                         "block_size": 4096, "segment_size": 512,
                         "force": true, "check": false})

let on_disk = superblock.deserialize_superblock(
    imgio.read_image_range(dev, 0, superblock.SUPERBLOCK_CSUM_FIELD_END))
check("a formatted volume has the right magic", on_disk.magic == superblock.SAGEFS_MAGIC, true)
check("a formatted volume's superblock checksum verifies", on_disk.verify_checksum(), true)
## The whole defect in one assertion: these are integral on disk, and a
## fractional value here is what made every checksum unverifiable.
check("total_segments is whole", on_disk.total_segments == int(on_disk.total_segments), true)
check("free_segments is whole", on_disk.free_segments == int(on_disk.free_segments), true)
## The checksum region pointer sits at 480..491, past the 480-byte header, and
## every reader used to fetch exactly 480 bytes -- so it was written and never
## read back, and the region stopped being recorded after the first remount.
check("the checksum region pointer survives the round trip", on_disk.csum_start_blk > 0, true)
check("the region has a length", on_disk.csum_block_count > 0, true)

## ---- unmount stamps both copies ----
let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)
fs.mkdir("/d")
write_file(fs, "/d/a.txt", "hello from the mirror test")
check("unmount", fs.unmount(), true)

let mirror_raw: Bytes = imgio.read_image_range(dev, superblock.SUPERBLOCK_MIRROR_BLK * 4096,
                                              superblock.SUPERBLOCK_CSUM_FIELD_END)
let mirror = superblock.deserialize_superblock(mirror_raw)
check("the mirror holds a superblock", mirror.magic == superblock.SAGEFS_MAGIC, true)
check("the mirror's checksum verifies", mirror.verify_checksum(), true)

## ---- a torn primary is recovered from the mirror ----
zero_block(dev, 0, 4096)
let healed: vfs.VFS = vfs.VFS(dev)
check("mount over a torn primary succeeds", healed.mount(), true)
check("the volume is usable again", read_all(healed, "/d/a.txt") == bytes("hello from the mirror test"), true)
check("unmount", healed.unmount(), true)

## ---- and the mirror being torn too is reported, not hidden ----
zero_block(dev, 0, 4096)
zero_block(dev, superblock.SUPERBLOCK_MIRROR_BLK, 4096)
let broken: vfs.VFS = vfs.VFS(dev)
check("a volume with neither copy is refused", broken.mount(), false)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  SUPERBLOCK MIRROR TESTS FAILED")
else:
    print("  ALL SUPERBLOCK MIRROR TESTS PASSED")
