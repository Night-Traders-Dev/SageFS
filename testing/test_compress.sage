## test_compress.sage — unit tests for the SageFS compression engine

import compress
let CompressionEngine = compress.CompressionEngine
let COMPRESS_NONE = compress.COMPRESS_NONE
let COMPRESS_LZ4 = compress.COMPRESS_LZ4
let COMPRESS_ZSTD = compress.COMPRESS_ZSTD
let COMPRESS_RLE = compress.COMPRESS_RLE

var TESTS_RUN: Int = 0
var TESTS_PASSED: Int = 0

proc check(name: String, got: Int, expected: Int):
    TESTS_RUN = TESTS_RUN + 1
    if got == expected:
        TESTS_PASSED = TESTS_PASSED + 1
        print("  PASS  " + name)
    else:
        print("  FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

proc check_bool(name: String, got: Bool):
    TESTS_RUN = TESTS_RUN + 1
    if got:
        TESTS_PASSED = TESTS_PASSED + 1
        print("  PASS  " + name)
    else:
        print("  FAIL  " + name)

proc check_str(name: String, got: String, expected: String):
    TESTS_RUN = TESTS_RUN + 1
    if got == expected:
        TESTS_PASSED = TESTS_PASSED + 1
        print("  PASS  " + name)
    else:
        print("  FAIL  " + name + "  got=" + got + " expected=" + expected)

proc test_select_algo():
    print("select_algorithm:")
    let engine = CompressionEngine()
    check("hot algo", engine.select_algorithm("hot"), COMPRESS_LZ4)
    check("cold algo", engine.select_algorithm("cold"), COMPRESS_ZSTD)
    check("default algo", engine.select_algorithm("warm"), COMPRESS_LZ4)

proc test_compress_none():
    print("compress with NONE:")
    let engine = CompressionEngine()
    var data = bytes("hello world this is test data")
    let result = engine.compress(data, COMPRESS_NONE)
    check("none: same length", bytes_len(result), bytes_len(data))
    check("none: same content", bytes_get(result, 0), bytes_get(data, 0))

proc test_small_data_returns_original():
    print("small data (<64 bytes) returns original:")
    let engine = CompressionEngine()
    var small = bytes("small")
    let result = engine.compress(small, COMPRESS_LZ4)
    check("small: same length", bytes_len(result), bytes_len(small))
    check("small: same first byte", bytes_get(result, 0), bytes_get(small, 0))

proc same_bytes(a: Bytes, b: Bytes) -> Bool:
    if bytes_len(a) != bytes_len(b):
        return false
    var i = 0
    while i < bytes_len(a):
        if bytes_get(a, i) != bytes_get(b, i):
            return false
        i = i + 1
    return true

proc repeated(byte: Int, n: Int) -> Bytes:
    var out = bytes()
    var i = 0
    while i < n:
        bytes_push(out, byte)
        i = i + 1
    return out

## An algorithm with no codec behind it must hand the bytes back untouched.
##
## These two used to assert the opposite. compress() multiplied the length by a
## per-algorithm constant and emitted a 3-byte header followed by the *original*
## bytes, so it claimed a 60% or 35% saving it had not made and the stats
## counted bytes that were never written. The round-trip still worked -- because
## decompress() copied the bytes back and zero-padded to the size in the header --
## which is exactly why the fiction survived: everything observable still said
## "correct", and only the size was lying.
proc test_unimplemented_codec_is_honest():
    print("an algorithm with no codec returns the bytes unchanged:")
    let engine = CompressionEngine()
    let original = bytes("This is a test string for LZ4 compression roundtrip verification in SageFS")
    let lz4_out = engine.compress(original, COMPRESS_LZ4)
    check_bool("lz4 stores no header", bytes_len(lz4_out) == bytes_len(original))
    check_bool("lz4 output is the input", same_bytes(lz4_out, original))

    let zstd_original = bytes("ZSTD compression test with some repetitive data that should compress nicely")
    let zstd_out = engine.compress(zstd_original, COMPRESS_ZSTD)
    check_bool("zstd stores no header", bytes_len(zstd_out) == bytes_len(zstd_original))
    check_bool("zstd output is the input", same_bytes(zstd_out, zstd_original))

    ## A payload with no header at all has to survive decompress untouched,
    ## since that is what every uncompressed file holds.
    let passthrough = engine.decompress(zstd_original)
    check_bool("decompress of a headerless payload is a no-op", same_bytes(passthrough, zstd_original))

## RLE is the codec that is actually implemented, so it has to actually shrink
## repetitive data and has to give it back byte for byte.
proc test_rle_really_compresses():
    print("RLE compresses and round-trips:")
    let engine = CompressionEngine()

    let zeroes = repeated(0, 4096)
    let packed = engine.compress(zeroes, COMPRESS_RLE)
    check_bool("4096 zero bytes compress", bytes_len(packed) < bytes_len(zeroes))
    check_bool("rle records the original length", bytes_len(engine.decompress(packed)) == 4096)
    check_bool("4096 zero bytes round-trip exactly", same_bytes(engine.decompress(packed), zeroes))

    ## A mix of runs and literals is the case a run-only codec gets wrong.
    var mixed = bytes()
    var i = 0
    while i < 20:
        var j = 0
        while j < 40:
            bytes_push(mixed, 65 + (j % 3))
            j = j + 1
        i = i + 1
    let mixed_packed = engine.compress(mixed, COMPRESS_RLE)
    check_bool("a mixed payload round-trips exactly", same_bytes(engine.decompress(mixed_packed), mixed))

    ## Compression must not be claimed where there is none to be had.
    var noise = bytes()
    var k = 0
    while k < 4096:
        ## A stride coprime with 256 makes every byte distinct.
        bytes_push(noise, (k * 37 + 11) % 256)
        k = k + 1
    let noise_out = engine.compress(noise, COMPRESS_RLE)
    check_bool("incompressible data is stored as-is", bytes_len(noise_out) == bytes_len(noise))
    check_bool("incompressible data is byte-identical", same_bytes(noise_out, noise))

## The stats have to describe the bytes, since a caller sizing a volume from them
## is exactly what the old fabricated ratio would have misled.
proc test_stats_are_real():
    print("stats count real bytes:")
    let engine = CompressionEngine()
    let zeroes = repeated(0, 8192)
    let packed = engine.compress(zeroes, COMPRESS_RLE)
    check("original bytes counted", engine.stats_original_bytes, 8192)
    check("compressed bytes counted", engine.stats_compressed_bytes, bytes_len(packed))

    let engine2 = CompressionEngine()
    engine2.compress(zeroes, COMPRESS_LZ4)
    check("an unimplemented codec saves nothing", engine2.stats_original_bytes, engine2.stats_compressed_bytes)
    check("an unimplemented codec is counted as incompressible", engine2.stats_incompressible, 1)

proc test_is_incompressible():
    print("is_incompressible:")
    let engine = CompressionEngine()
    check_bool("size zero is incompressible", engine.is_incompressible(0, 0))
    check_bool("ratio > 0.95 is incompressible", engine.is_incompressible(100, 99))
    check_bool("ratio 0.5 is compressible", engine.is_incompressible(100, 50) == false)

proc test_stats():
    print("stats tracking:")
    let engine = CompressionEngine()
    var stats = engine.get_stats()
    check("initial original_bytes", stats["original_bytes"], 0)
    check("initial compressed_bytes", stats["compressed_bytes"], 0)

    var d1 = bytes()
    for i in range(200):
        bytes_push(d1, 97)
    engine.compress(d1, COMPRESS_LZ4)
    stats = engine.get_stats()
    check_bool("stats original > 0", stats["original_bytes"] > 0)
    check_bool("stats compressed > 0", stats["compressed_bytes"] > 0)
    check_bool("stats ratio valid", stats["ratio"] > 0.0)

proc test_decompress_uncompressed_data():
    print("decompress uncompressed data:")
    let engine = CompressionEngine()
    var data = bytes("plain data")
    let result = engine.decompress(data)
    check("uncompressed passthrough len", bytes_len(result), bytes_len(data))

proc main():
    print("=== SageFS Compression Engine Tests ===")
    test_select_algo()
    test_compress_none()
    test_small_data_returns_original()
    test_unimplemented_codec_is_honest()
    test_rle_really_compresses()
    test_stats_are_real()
    test_is_incompressible()
    test_stats()
    test_decompress_uncompressed_data()
    print("")
    print("Results: " + str(TESTS_PASSED) + "/" + str(TESTS_RUN) + " passed")
    if TESTS_PASSED == TESTS_RUN:
        print("ALL TESTS PASSED")
    else:
        print("SOME TESTS FAILED")

main()
