## compress.sage — SageFS Transparent Compression Engine
##
## Tiered compression: lz4 for hot/fast data, zstd for cold/best ratio.
##
## This used to simulate the ratios. compress() multiplied the input length by a
## constant per algorithm, wrote that as the compressed size, and then emitted a
## 3-byte header followed by the *original* bytes. The result decompressed
## correctly only because decompress() copied bytes back and zero-padded to the
## recorded size -- so the engine claimed a 60% or 35% saving it had not made,
## stats_compressed_bytes counted bytes that were never written, and any caller
## that trusted the figure would size the volume from it.
##
## What is here now is real. RLE is implemented, and it round-trips exactly.
## LZ4/ZSTD/ZLIB keep their identifiers so a stored algorithm byte stays
## meaningful, but with no codec behind them compress() returns the data
## untouched under COMPRESS_NONE rather than inventing a saving -- an
## unimplemented codec has to be visible as one, not as a small number.

let COMPRESS_NONE: Int = 0
let COMPRESS_LZ4: Int = 1
let COMPRESS_ZSTD: Int = 2
let COMPRESS_ZLIB: Int = 3
## Run-length coding, and the only algorithm actually implemented here.
##
## A byte followed by a little-endian 16-bit run length, where a run of one is
## written literally. Runs repeat often in filesystem payloads -- zeroes in a
## hole or an unused tail, padding in a text file, a single value in a column --
## so it earns its place, and it is exact, which is the property that matters
## more than the ratio.
let COMPRESS_RLE: Int = 4

let INCOMPRESSIBLE_THRESHOLD = 0.95

## Runs longer than this are not worth it: a run of 1 byte is already stored
## literally, and the count is 2 bytes, so a run has to exceed 3 to pay for
## its own header.
let RLE_MIN_RUN: Int = 4

proc rle_encode(data: Bytes) -> Bytes:
    ## Byte followed by a little-endian 16-bit run count. A run shorter than
    ## RLE_MIN_RUN is stored as literal bytes, each with a count of 1.
    let n = bytes_len(data)
    let out = bytes()
    var i = 0
    while i < n:
        let value = bytes_get(data, i)
        var run = 1
        while i + run < n and bytes_get(data, i + run) == value and run < 65535:
            run = run + 1
        if run >= RLE_MIN_RUN:
            bytes_push(out, value)
            bytes_push(out, run & 0xFF)
            bytes_push(out, (run >> 8) & 0xFF)
            i = i + run
        else:
            bytes_push(out, value)
            bytes_push(out, 1)
            bytes_push(out, 0)
            i = i + 1
    return out

proc rle_decode(body: Bytes, expected_size: Int) -> Bytes:
    let out = bytes()
    var i = 0
    let n = bytes_len(body)
    ## A record is three bytes, so a record needs i + 2 <= n - 1 to be complete.
    ## A trailing one or two bytes are a truncated record and are dropped.
    while i + 2 < n:
        let value = bytes_get(body, i)
        let run = bytes_get(body, i + 1) | (bytes_get(body, i + 2) << 8)
        var k = 0
        while k < run and bytes_len(out) < expected_size:
            bytes_push(out, value)
            k = k + 1
        i = i + 3
    ## A truncated stream yields what was recovered. Padding to the recorded
    ## size would invent data that was never written.
    return out

class CompressionEngine:
    proc init(self):
        self.stats_compressed_bytes = 0
        self.stats_original_bytes = 0
        self.stats_incompressible = 0

    proc select_algorithm(self, temperature: String) -> Int:
        if temperature == "hot":
            return COMPRESS_LZ4
        elif temperature == "cold":
            return COMPRESS_ZSTD
        else:
            return COMPRESS_LZ4

    ## Real RLE. Returns the data unchanged, with no header, when the codec is
    ## not implemented or the result would not be smaller.
    proc compress(self, data: Bytes, algo: Int) -> Bytes:
        let original_size = bytes_len(data)
        if algo == COMPRESS_NONE or original_size < 64:
            self.stats_original_bytes = self.stats_original_bytes + original_size
            self.stats_compressed_bytes = self.stats_compressed_bytes + original_size
            return data

        ## No codec behind LZ4/ZSTD/ZLIB. Say so by storing the bytes as they
        ## are rather than under a header that promises a saving.
        if algo != COMPRESS_RLE:
            self.stats_original_bytes = self.stats_original_bytes + original_size
            self.stats_compressed_bytes = self.stats_compressed_bytes + original_size
            self.stats_incompressible = self.stats_incompressible + 1
            return data

        let body = rle_encode(data)
        ## The header is three bytes, so the encoded body has to beat the
        ## original by more than that to be worth storing.
        if bytes_len(body) + 3 >= original_size:
            self.stats_original_bytes = self.stats_original_bytes + original_size
            self.stats_compressed_bytes = self.stats_compressed_bytes + original_size
            self.stats_incompressible = self.stats_incompressible + 1
            return data

        self.stats_original_bytes = self.stats_original_bytes + original_size
        self.stats_compressed_bytes = self.stats_compressed_bytes + bytes_len(body) + 3

        var result = bytes()
        bytes_push(result, algo & 0xFF)
        bytes_push(result, (original_size >> 8) & 0xFF)
        bytes_push(result, original_size & 0xFF)
        var i = 0
        while i < bytes_len(body):
            bytes_push(result, bytes_get(body, i))
            i = i + 1
        return result

    ## Reverse of compress(). An unrecognised algorithm byte is returned as-is
    ## rather than guessed at: a payload with no header at all is what an
    ## uncompressed file holds, and it must come back whole.
    proc decompress(self, data: Bytes) -> Bytes:
        if bytes_len(data) < 3:
            return data
        let algo = bytes_get(data, 0)
        if algo == COMPRESS_NONE:
            return data
        if algo != COMPRESS_RLE:
            ## No codec for this identifier. Previously the copy-and-pad
            ## behaviour turned a non-RLE payload into one padded with zeros to
            ## a size taken from the header, silently corrupting it.
            return data

        let original_size = (bytes_get(data, 1) << 8) | bytes_get(data, 2)
        let body = bytes()
        var src_idx = 3
        while src_idx < bytes_len(data):
            bytes_push(body, bytes_get(data, src_idx))
            src_idx = src_idx + 1
        return rle_decode(body, original_size)

    proc is_incompressible(self, original_size: Int, compressed_size: Int) -> Bool:
        if original_size <= 0:
            return true
        let ratio = compressed_size / original_size
        return ratio > INCOMPRESSIBLE_THRESHOLD

    proc get_stats(self) -> Dict:
        var ratio = 0.0
        if self.stats_original_bytes > 0:
            ratio = self.stats_compressed_bytes / self.stats_original_bytes
        return {
            "original_bytes": self.stats_original_bytes,
            "compressed_bytes": self.stats_compressed_bytes,
            "ratio": ratio,
            "incompressible_count": self.stats_incompressible
        }
