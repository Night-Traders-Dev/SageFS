## bench_all.sage — SageFS VFS workload benchmark
##
## Runs the workloads the performance targets are phrased in: sequential and
## random 4 KiB writes/reads plus metadata operations. Every phase formats a
## real image with mkfs and drives the same VFS API the FUSE bridge uses.
##
## Usage:
##   sage-c --runtime bytecode -I src benchmark/bench_all.sage [seq_mb] [rand_ops] [meta_ops] [unique]
##
## Defaults are deliberately small: the bytecode VM, not the disk, is the
## bottleneck. Raise the sizes when measuring the compiled runtime. The image is
## sized independently (at least 64 MiB, the smallest geometry mkfs accepts with
## 128-block segments).

import sys
import cli_args
import mkfs
import vfs

var seq_mb: Int = 8
var rand_ops: Int = 512
var meta_ops: Int = 60

proc elapsed_ms(start: Float) -> Float:
    return (clock() - start) * 1000.0

proc rate_mb_s(bytes_count: Int, ms: Float) -> String:
    if ms <= 0.0:
        return "n/a"
    let mb: Float = (bytes_count * 1.0 / 1048576.0) / (ms / 1000.0)
    return str(int(mb * 100.0) / 100.0)

proc rate_ops_s(ops: Int, ms: Float) -> String:
    if ms <= 0.0:
        return "n/a"
    return str(int((ops * 1.0 / (ms / 1000.0)) * 100.0) / 100.0)

## 64 distinct blocks, cycled. The same block repeated 8 MiB would dedup to one
## physical block and measure the sharing path instead of allocation.
proc make_blocks(count: Int, block_size: Int, unique: Bool = false) -> Array:
    var out: Array = []
    ## Build the repeated body once. Filling 4096 bytes for every unique block
    ## was 67 million interpreted bytes_set() calls for a 64 MiB image, which
    ## made benchmark setup dominate a perf profile of the filesystem itself.
    let template: Bytes = bytes(block_size)
    var t = 0
    while t < block_size:
        bytes_set(template, t, (t * 13) & 0xFF)
        t = t + 1
    var i = 0
    while i < count:
        let b: Bytes = bytes(block_size)
        if unique:
            bytes_copy_range(b, 0, template, 0, block_size)
            var j = 0
            while j < 4:
                bytes_set(b, j, (i >> (j * 8)) & 0xFF)
                j = j + 1
        else:
            var j = 0
            while j < block_size:
                bytes_set(b, j, (i * 37 + j * 13) & 0xFF)
                j = j + 1
        push(out, b)
        i = i + 1
    return out

proc format_image(path: String, mb: Int):
    mkfs.format_device(path, {"device": path, "size_mb": mb, "label": "Bench",
                              "block_size": 4096, "segment_size": 128,
                              "force": true, "check": false})

proc bench_sequential_write(dev: String, blocks: Array, total: Int, ms_out: Dict):
    let path: String = "/seq_write.bin"
    let fs = vfs.VFS(dev)
    if not fs.mount():
        print "  sequential write: mount failed"
        return
    let fd: Int = fs.open(path, vfs.O_CREAT | vfs.O_RDWR)
    gc_collect()
    let start: Float = clock()
    var i = 0
    while i < total:
        fs.write(fd, blocks[i % len(blocks)])
        i = i + 1
    let ms: Float = elapsed_ms(start)
    fs.close(fd)
    fs.unmount()
    ms_out["sequential_write"] = ms
    print "  sequential write: " + rate_mb_s(total * 4096, ms) + " MB/s  (" + str(int(ms)) + " ms)"

proc bench_sequential_read(dev: String, total: Int, ms_out: Dict):
    let fs = vfs.VFS(dev)
    if not fs.mount():
        print "  sequential read: mount failed"
        return
    let fd: Int = fs.open("/seq_write.bin", vfs.O_RDONLY)
    if fd < 0:
        print "  sequential read: open failed"
        fs.unmount()
        return
    gc_collect()
    let start: Float = clock()
    var got: Int = 0
    var i = 0
    while i < total:
        let data: Bytes = fs.read(fd, 4096)
        got = got + bytes_len(data)
        i = i + 1
    let ms: Float = elapsed_ms(start)
    fs.close(fd)
    fs.unmount()
    ms_out["sequential_read"] = ms
    print "  sequential read:  " + rate_mb_s(got, ms) + " MB/s  (" + str(int(ms)) + " ms)"

proc bench_random_write(dev: String, blocks: Array, ops: Int, ms_out: Dict):
    let fs = vfs.VFS(dev)
    if not fs.mount():
        print "  random write: mount failed"
        return
    let created: Int = fs.create_file("/rand_write.bin")
    if created >= 0:
        fs.close(created)
    let fd: Int = fs.open("/rand_write.bin", vfs.O_RDWR)
    gc_collect()
    let start: Float = clock()
    var i = 0
    while i < ops:
        let target: Int = ((i * 7919) % ops) * 4096
        fs.lseek(fd, target, vfs.SEEK_SET)
        fs.write(fd, blocks[i % len(blocks)])
        i = i + 1
    let ms: Float = elapsed_ms(start)
    fs.close(fd)
    fs.unmount()
    ms_out["random_write"] = ms
    print "  random write:     " + rate_mb_s(ops * 4096, ms) + " MB/s  (" + str(int(ms)) + " ms)"

proc bench_random_read(dev: String, ops: Int, ms_out: Dict):
    let fs = vfs.VFS(dev)
    if not fs.mount():
        print "  random read: mount failed"
        return
    let fd: Int = fs.open("/rand_write.bin", vfs.O_RDONLY)
    if fd < 0:
        print "  random read: open failed"
        fs.unmount()
        return
    gc_collect()
    let start: Float = clock()
    var got: Int = 0
    var i = 0
    while i < ops:
        let target: Int = ((i * 7919) % ops) * 4096
        fs.lseek(fd, target, vfs.SEEK_SET)
        let data: Bytes = fs.read(fd, 4096)
        got = got + bytes_len(data)
        i = i + 1
    let ms: Float = elapsed_ms(start)
    fs.close(fd)
    fs.unmount()
    ms_out["random_read"] = ms
    print "  random read:      " + rate_mb_s(got, ms) + " MB/s  (" + str(int(ms)) + " ms)"

proc bench_metadata(dev: String, count: Int, ms_out: Dict):
    let fs = vfs.VFS(dev)
    if not fs.mount():
        print "  metadata: mount failed"
        return
    gc_collect()
    let start: Float = clock()
    var created: Int = 0
    var i = 0
    while i < count:
        let fd: Int = fs.open("/m_" + str(i), vfs.O_CREAT | vfs.O_RDWR)
        if fd >= 0:
            fs.close(fd)
            created = created + 1
        i = i + 1
    i = 0
    while i < created:
        fs.stat("/m_" + str(i))
        i = i + 1
    let listed: Array = fs.readdir("/")
    i = 0
    while i < int(created / 2):
        fs.unlink("/m_" + str(i))
        i = i + 1
    let ms: Float = elapsed_ms(start)
    let ops: Int = created * 2 + int(created / 2)
    fs.unmount()
    ms_out["metadata"] = ms
    print "  metadata ops:     " + rate_ops_s(ops, ms) + " ops/s  (" + str(int(ms)) + " ms, " + str(created) + " files)"

proc snapshot_metrics(ms_out: Dict) -> String:
    var text = ""
    for key in dict_keys(ms_out):
        if len(text) > 0:
            text = text + ","
        text = text + key + "=" + str(int(ms_out[key]))
    return text

proc main(args: Array):
    if len(args) >= 1:
        seq_mb = tonumber(args[0])
    if len(args) >= 2:
        rand_ops = tonumber(args[1])
    if len(args) >= 3:
        meta_ops = tonumber(args[2])
    var unique_data = false
    if len(args) >= 4 and args[3] == "unique":
        unique_data = true
    var size_mb: Int = seq_mb * 2
    if unique_data:
        size_mb = seq_mb * 4
    if size_mb < 64:
        size_mb = 64
    let total: Int = (seq_mb * 1024 * 1024) / 4096
    var data_mode: String = "shared"
    if unique_data:
        data_mode = "unique"
    print "SageFS benchmark: image=" + str(size_mb) + " MB, sequential=" + str(total) + " blocks, random=" + str(rand_ops) + " ops, metadata=" + str(meta_ops) + " files, data=" + data_mode
    var metrics: Dict = {}
    let blocks: Array = make_blocks(64, 4096)
    var seq_blocks: Array = blocks
    var rand_blocks: Array = blocks
    if unique_data:
        seq_blocks = make_blocks(total, 4096, true)
        rand_blocks = make_blocks(rand_ops, 4096, true)

    let seq_dev: String = "/tmp/sagefs_bench_all.img"
    format_image(seq_dev, size_mb)
    bench_sequential_write(seq_dev, seq_blocks, total, metrics)
    bench_sequential_read(seq_dev, total, metrics)

    let rand_dev: String = "/tmp/sagefs_bench_rand.img"
    format_image(rand_dev, size_mb)
    bench_random_write(rand_dev, rand_blocks, rand_ops, metrics)
    bench_random_read(rand_dev, rand_ops, metrics)

    let meta_dev: String = "/tmp/sagefs_bench_meta.img"
    format_image(meta_dev, size_mb)
    bench_metadata(meta_dev, meta_ops, metrics)

    print "METRICS " + snapshot_metrics(metrics)

main(cli_args.program_args(sys.args()))
