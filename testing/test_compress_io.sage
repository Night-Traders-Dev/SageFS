## Inline compression, end to end, across a remount.
##
## Compression was implemented but not wired, on the grounds that the per-inode
## feature flags were not persisted: the compressed bit lived in memory, died at
## unmount, and the file read back as its *encoded* bytes. Silently corrupt, and
## not obviously so -- the bytes were the right length and looked like content.
##
## The flag is now persisted in the inode entry, so this test's subject is
## whether that is true end to end rather than whether RLE works.
##
## The decisive check is the remount. An in-process round trip would pass even
## with the flag held only in memory, because the same flag object would still
## be there to be read.

import vfs
import mkfs
import inode as inode_module

var passed: Int = 0
var failed: Int = 0

proc check(name: String, got: Any, expected: Any):
    if str(got) == str(expected):
        passed = passed + 1
        print("  PASS  " + name)
    else:
        failed = failed + 1
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

proc mk(img: String):
    mkfs.format_device(img, {"device": img, "size_mb": 256, "label": "Cz",
                             "block_size": 4096, "segment_size": 512,
                             "force": true, "check": false})

proc write_file(fs, path: String, data: Bytes):
    let fd: Int = fs.create_file(path)
    if fd < 0:
        return
    fs.write(fd, data)
    fs.close(fd)

proc read_file(fs, path: String) -> Bytes:
    let fd: Int = fs.open(path, 0)
    if fd < 0:
        return bytes()
    let d: Bytes = fs.read(fd, 65536)
    fs.close(fd)
    return d

proc zeroes(n: Int) -> Bytes:
    var b: Bytes = bytes()
    var i = 0
    while i < n:
        bytes_push(b, 0)
        i = i + 1
    return b

proc ones(n: Int) -> Bytes:
    var b: Bytes = bytes()
    var i = 0
    while i < n:
        bytes_push(b, 65)
        i = i + 1
    return b

## ---- a highly compressible file survives a remount ----
let dev: String = "/tmp/sagefs_compress_io.img"
mk(dev)
let payload: Bytes = zeroes(1500)
let fs: vfs.VFS = vfs.VFS(dev)
check("mount", fs.mount(), true)
write_file(fs, "/zeros.bin", payload)
let ino = fs.resolve_path("/zeros.bin")
let ino_obj = fs.inode.get_inode(ino)
check("the inode is marked compressed", ino_obj.has_flag(inode_module.INODE_FLAG_COMPRESSED), true)
check("size is the uncompressed length", ino_obj.size, 1500)
## The whole point: RLE turns 1500 identical bytes into a handful, and the stored
## payload must be that short form rather than the original.
let stored: Bytes = fs._hex_to_bytes(ino_obj.get_inline_data())
check("the stored payload is compressed", bytes_len(stored) < 1500, true)
check("unmount", fs.unmount(), true)

## ---- and comes back correct after a remount ----
let fs2: vfs.VFS = vfs.VFS(dev)
check("remount", fs2.mount(), true)
let back: Bytes = read_file(fs2, "/zeros.bin")
check("the file reads back its full length", bytes_len(back), 1500)
check("and every byte is intact", back == payload, true)
let ino2 = fs2.resolve_path("/zeros.bin")
let ino2_obj = fs2.inode.get_inode(ino2)
check("the compressed flag survived the remount", ino2_obj.has_flag(inode_module.INODE_FLAG_COMPRESSED), true)
check("size survived too", ino2_obj.size, 1500)
check("unmount", fs2.unmount(), true)

## ---- a second remount, to catch a flag that is written but re-read wrong ----
let fs3: vfs.VFS = vfs.VFS(dev)
check("third mount", fs3.mount(), true)
check("still correct", read_file(fs3, "/zeros.bin") == payload, true)
check("unmount", fs3.unmount(), true)

## ---- incompressible data is stored verbatim, not made worse ----
## A run of distinct-ish bytes does not compress. Storing the encoded form
## anyway would make the file larger than it was, and would leave the flag set on
## a payload that was never encoded.
let noise_dev: String = "/tmp/sagefs_compress_noise.img"
mk(noise_dev)
var noise: Bytes = bytes()
var n = 0
while n < 300:
    bytes_push(noise, (n * 7) % 251)
    n = n + 1
let nfs: vfs.VFS = vfs.VFS(noise_dev)
check("mount the noise volume", nfs.mount(), true)
write_file(nfs, "/noise.bin", noise)
let nino = nfs.resolve_path("/noise.bin")
let nino_obj = nfs.inode.get_inode(nino)
check("incompressible data is not marked compressed", nino_obj.has_flag(inode_module.INODE_FLAG_COMPRESSED), false)
check("its stored payload is the original", nfs._hex_to_bytes(nino_obj.get_inline_data()) == noise, true)
check("unmount", nfs.unmount(), true)
let nfs2: vfs.VFS = vfs.VFS(noise_dev)
check("remount the noise volume", nfs2.mount(), true)
check("noise round-trips exactly", read_file(nfs2, "/noise.bin") == noise, true)
check("unmount", nfs2.unmount(), true)

## ---- appending to a compressed file decodes before merging ----
## The append path reads the existing payload off the inode to merge into it. For
## a compressed file that payload is the *encoded* form, so merging without
## decoding first splices encoded and plain bytes together -- a file that grows
## and is unreadable, with a plausible length.
let app_dev: String = "/tmp/sagefs_compress_append.img"
mk(app_dev)
let afs: vfs.VFS = vfs.VFS(app_dev)
check("mount the append volume", afs.mount(), true)
write_file(afs, "/a.bin", zeroes(600))
let afd: Int = afs.open("/a.bin", vfs.O_WRONLY | vfs.O_APPEND)
check("reopen for append", afd >= 0, true)
afs.write(afd, zeroes(400))
afs.close(afd)
check("append is readable in-process", bytes_len(read_file(afs, "/a.bin")), 1000)
check("unmount", afs.unmount(), true)
let afs2: vfs.VFS = vfs.VFS(app_dev)
check("remount the append volume", afs2.mount(), true)
let appended: Bytes = read_file(afs2, "/a.bin")
check("the appended file is 1000 bytes after a remount", bytes_len(appended), 1000)
check("and all zeroes", appended == zeroes(1000), true)
check("unmount", afs2.unmount(), true)

## ---- a compressed file that outgrows its inode ----
## The inline payload of a compressed file is the *encoded* stream. When the file
## grows past INLINE_DATA_MAX it migrates to blocks, and the migration used to
## hand those blocks the encoded bytes verbatim -- the extent path does not
## decompress -- while leaving the compressed flag set. The file then read back as
## compressed garbage of very nearly the right length: same size, no error, head
## not what was written.
let grow_dev: String = "/tmp/sagefs_compress_grow.img"
mk(grow_dev)
let gfs: vfs.VFS = vfs.VFS(grow_dev)
check("mount the growth volume", gfs.mount(), true)
write_file(gfs, "/g.bin", zeroes(1500))
let g_ino = gfs.resolve_path("/g.bin")
let g_inode = gfs.inode.get_inode(g_ino)
check("it starts compressed and inline", g_inode.has_flag(inode_module.INODE_FLAG_COMPRESSED) and g_inode.is_inline(), true)
## 1500 + 400 > INLINE_DATA_MAX/2, so this crosses the boundary.
let gfd: Int = gfs.open("/g.bin", vfs.O_WRONLY | vfs.O_APPEND)
check("reopen for append", gfd >= 0, true)
gfs.write(gfd, ones(400))
gfs.close(gfd)
let g_inode2 = gfs.inode.get_inode(g_ino)
check("it is block-mapped now", g_inode2.is_inline(), false)
check("the compressed flag is gone, because blocks hold plain bytes",
      g_inode2.has_flag(inode_module.INODE_FLAG_COMPRESSED), false)
let grown: Bytes = gfs.read_inode_data(g_ino)
check("it reads back at the full length", bytes_len(grown), 1900)
check("the migrated head is the original zeroes", bytes_len(grown) >= 1500 and bytes_get(grown, 0) == 0 and bytes_get(grown, 1499) == 0, true)
check("the appended tail is the appended byte", bytes_get(grown, 1500), 65)
check("unmount", gfs.unmount(), true)

let gfs2: vfs.VFS = vfs.VFS(grow_dev)
check("remount the growth volume", gfs2.mount(), true)
let grown2: Bytes = read_file(gfs2, "/g.bin")
check("the grown file survives a remount", bytes_len(grown2), 1900)
check("still zeroes up to the boundary", bytes_get(grown2, 0) == 0 and bytes_get(grown2, 1499) == 0, true)
check("and still the appended byte after it", bytes_get(grown2, 1500), 65)
check("unmount", gfs2.unmount(), true)

## ---- mixed compressible and plain files coexist ----
let mix_dev: String = "/tmp/sagefs_compress_mixed.img"
mk(mix_dev)
let mfs: vfs.VFS = vfs.VFS(mix_dev)
check("mount the mixed volume", mfs.mount(), true)
write_file(mfs, "/runs.bin", ones(900))
write_file(mfs, "/plain.bin", noise)
let mixfd: Int = mfs.open("/runs.bin", vfs.O_WRONLY | vfs.O_APPEND)
mfs.write(mixfd, ones(100))
mfs.close(mixfd)
check("unmount", mfs.unmount(), true)
let mfs2: vfs.VFS = vfs.VFS(mix_dev)
check("remount the mixed volume", mfs2.mount(), true)
check("the runs file survives append and remount", read_file(mfs2, "/runs.bin") == ones(1000), true)
check("the plain file is untouched", read_file(mfs2, "/plain.bin") == noise, true)
check("unmount", mfs2.unmount(), true)

## ---- an empty file is left alone ----
let e_dev: String = "/tmp/sagefs_compress_empty.img"
mk(e_dev)
let efs: vfs.VFS = vfs.VFS(e_dev)
check("mount the empty-file volume", efs.mount(), true)
let efd: Int = efs.create_file("/empty.bin")
efs.close(efd)
let eino_obj = efs.inode.get_inode(efs.resolve_path("/empty.bin"))
check("an empty file is not marked compressed", eino_obj.has_flag(inode_module.INODE_FLAG_COMPRESSED), false)
check("unmount", efs.unmount(), true)
let efs2: vfs.VFS = vfs.VFS(e_dev)
check("remount", efs2.mount(), true)
check("an empty file reads back empty", bytes_len(read_file(efs2, "/empty.bin")), 0)
check("unmount", efs2.unmount(), true)

print("  Results: " + str(passed) + "/" + str(passed + failed) + " passed")
if failed > 0:
    print("  COMPRESSION I/O TESTS FAILED")
else:
    print("  ALL COMPRESSION I/O TESTS PASSED")