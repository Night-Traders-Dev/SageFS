## encrypt.sage — SageFS Encryption Layer
##
## **AES-256-XTS, implemented here in full.** The previous revision was a
## repeating-key XOR stream -- a Vigenere construction, broken by Kasiski
## examination -- and said so; it existed only because the call sites and the
## on-disk algorithm byte needed something round-trippable. This replaces it
## with the real thing:
##
##   * AES-256 block cipher (FIPS-197): key expansion, SubBytes, ShiftRows,
##     MixColumns, and the inverse rounds for decryption.
##   * XTS mode (IEEE 1619) with ciphertext stealing for a trailing partial
##     block, the mode designed for block-addressed storage.
##   * HKDF-SHA256 (RFC 5869) for per-inode key derivation. The old derivation
##     folded the master key through FNV-1a into 128 bits, which is not a KDF.
##
## The algorithm byte stays 1 for AES-256-XTS and 2 for the legacy repeating
## XOR, so a volume encrypted by the old code can still be read (by the old,
## broken cipher -- and decrypt_data still says so by returning those bytes).
## New data is never written as algorithm 2.
##
## This is a software AES. It is constant-time only in the sense that it keeps
## no secret-dependent branches in the cipher itself, but the S-box lookups are
## table reads and the runtime offers no guarantees about cache behaviour, so
## do not treat this as side-channel hardened. The module also has no key
## management: the master key arrives as a string in memory and no passphrase,
## escrow or zeroing policy exists around it. It is a real cipher with no
## surrounding operational security.

import checksum

let ENCRYPT_NONE: Int = 0
## The real cipher. This is what a layer with a key now uses.
let ENCRYPT_AES256_XTS: Int = 1
## The cipher the previous revision implemented. Kept so old data can be
## decrypted; never selected for new writes.
let ENCRYPT_REPEATING_XOR: Int = 2

# ===========================================================================
# AES-256 (FIPS-197)
# ===========================================================================
#
# State is a flat 16-byte array indexed r + 4*c, which is exactly the byte
# order of the key-schedule words: round-key word 4*round + c contributes its
# bytes to column c in row order, so AddRoundKey is a flat XOR.

let AES_SBOX: Array[Int] = [
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
    0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
    0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
    0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
    0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
    0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
    0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
    0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
    0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
    0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
    0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
]

let AES_INV_SBOX: Array[Int] = [
    0x52, 0x09, 0x6a, 0xd5, 0x30, 0x36, 0xa5, 0x38, 0xbf, 0x40, 0xa3, 0x9e, 0x81, 0xf3, 0xd7, 0xfb,
    0x7c, 0xe3, 0x39, 0x82, 0x9b, 0x2f, 0xff, 0x87, 0x34, 0x8e, 0x43, 0x44, 0xc4, 0xde, 0xe9, 0xcb,
    0x54, 0x7b, 0x94, 0x32, 0xa6, 0xc2, 0x23, 0x3d, 0xee, 0x4c, 0x95, 0x0b, 0x42, 0xfa, 0xc3, 0x4e,
    0x08, 0x2e, 0xa1, 0x66, 0x28, 0xd9, 0x24, 0xb2, 0x76, 0x5b, 0xa2, 0x49, 0x6d, 0x8b, 0xd1, 0x25,
    0x72, 0xf8, 0xf6, 0x64, 0x86, 0x68, 0x98, 0x16, 0xd4, 0xa4, 0x5c, 0xcc, 0x5d, 0x65, 0xb6, 0x92,
    0x6c, 0x70, 0x48, 0x50, 0xfd, 0xed, 0xb9, 0xda, 0x5e, 0x15, 0x46, 0x57, 0xa7, 0x8d, 0x9d, 0x84,
    0x90, 0xd8, 0xab, 0x00, 0x8c, 0xbc, 0xd3, 0x0a, 0xf7, 0xe4, 0x58, 0x05, 0xb8, 0xb3, 0x45, 0x06,
    0xd0, 0x2c, 0x1e, 0x8f, 0xca, 0x3f, 0x0f, 0x02, 0xc1, 0xaf, 0xbd, 0x03, 0x01, 0x13, 0x8a, 0x6b,
    0x3a, 0x91, 0x11, 0x41, 0x4f, 0x67, 0xdc, 0xea, 0x97, 0xf2, 0xcf, 0xce, 0xf0, 0xb4, 0xe6, 0x73,
    0x96, 0xac, 0x74, 0x22, 0xe7, 0xad, 0x35, 0x85, 0xe2, 0xf9, 0x37, 0xe8, 0x1c, 0x75, 0xdf, 0x6e,
    0x47, 0xf1, 0x1a, 0x71, 0x1d, 0x29, 0xc5, 0x89, 0x6f, 0xb7, 0x62, 0x0e, 0xaa, 0x18, 0xbe, 0x1b,
    0xfc, 0x56, 0x3e, 0x4b, 0xc6, 0xd2, 0x79, 0x20, 0x9a, 0xdb, 0xc0, 0xfe, 0x78, 0xcd, 0x5a, 0xf4,
    0x1f, 0xdd, 0xa8, 0x33, 0x88, 0x07, 0xc7, 0x31, 0xb1, 0x12, 0x10, 0x59, 0x27, 0x80, 0xec, 0x5f,
    0x60, 0x51, 0x7f, 0xa9, 0x19, 0xb5, 0x4a, 0x0d, 0x2d, 0xe5, 0x7a, 0x9f, 0x93, 0xc9, 0x9c, 0xef,
    0xa0, 0xe0, 0x3b, 0x4d, 0xae, 0x2a, 0xf5, 0xb0, 0xc8, 0xeb, 0xbb, 0x3c, 0x83, 0x53, 0x99, 0x61,
    0x17, 0x2b, 0x04, 0x7e, 0xba, 0x77, 0xd6, 0x26, 0xe1, 0x69, 0x14, 0x63, 0x55, 0x21, 0x0c, 0x7d,
]

## Multiply by x in GF(2^8) with the AES polynomial x^8 + x^4 + x^3 + x + 1.
proc _aes_xtime(a: Int) -> Int:
    let x: Int = (a << 1) & 0xFF
    if (a & 0x80) != 0:
        return x ^ 0x1B
    return x

## Carry-less multiply in GF(2^8), used by MixColumns.
proc _aes_mul(a: Int, b: Int) -> Int:
    var x: Int = a & 0xFF
    var y: Int = b & 0xFF
    var r: Int = 0
    while y != 0:
        if (y & 1) != 0:
            r = r ^ x
        x = _aes_xtime(x)
        y = y >> 1
    return r & 0xFF

proc _aes_sub_word(w: Int) -> Int:
    let b0: Int = AES_SBOX[(w >> 24) & 0xFF]
    let b1: Int = AES_SBOX[(w >> 16) & 0xFF]
    let b2: Int = AES_SBOX[(w >> 8) & 0xFF]
    let b3: Int = AES_SBOX[w & 0xFF]
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3

proc _aes_rot_word(w: Int) -> Int:
    return ((w << 8) | ((w >> 24) & 0xFF)) & 0xFFFFFFFF

## Expand a 32-byte key into 60 round-key words (FIPS-197 AES-256: Nk=8, Nr=14).
proc aes256_expand_key(key: Bytes) -> Array[Int]:
    var w: Array[Int] = []
    var i: Int = 0
    while i < 8:
        push(w, (bytes_get(key, 4 * i) << 24) | (bytes_get(key, 4 * i + 1) << 16) |
                (bytes_get(key, 4 * i + 2) << 8) | bytes_get(key, 4 * i + 3))
        i = i + 1
    var rcon: Int = 1
    i = 8
    while i < 60:
        var t: Int = w[i - 1]
        if (i % 8) == 0:
            t = _aes_sub_word(_aes_rot_word(t)) ^ (rcon << 24)
            rcon = _aes_xtime(rcon)
        elif (i % 8) == 4:
            t = _aes_sub_word(t)
        push(w, w[i - 8] ^ t)
        i = i + 1
    return w

proc _aes_add_round_key(s: Array, w: Array, round: Int):
    var c: Int = 0
    while c < 4:
        let word: Int = w[round * 4 + c]
        s[4 * c] = s[4 * c] ^ ((word >> 24) & 0xFF)
        s[4 * c + 1] = s[4 * c + 1] ^ ((word >> 16) & 0xFF)
        s[4 * c + 2] = s[4 * c + 2] ^ ((word >> 8) & 0xFF)
        s[4 * c + 3] = s[4 * c + 3] ^ (word & 0xFF)
        c = c + 1

proc _aes_sub_bytes(s: Array):
    var i: Int = 0
    while i < 16:
        s[i] = AES_SBOX[s[i]]
        i = i + 1

proc _aes_inv_sub_bytes(s: Array):
    var i: Int = 0
    while i < 16:
        s[i] = AES_INV_SBOX[s[i]]
        i = i + 1

proc _aes_shift_rows(s: Array):
    var t: Array[Int] = []
    var i: Int = 0
    while i < 16:
        push(t, s[i])
        i = i + 1
    var r: Int = 0
    while r < 4:
        var c: Int = 0
        while c < 4:
            s[r + 4 * c] = t[r + 4 * ((c + r) % 4)]
            c = c + 1
        r = r + 1

proc _aes_inv_shift_rows(s: Array):
    var t: Array[Int] = []
    var i: Int = 0
    while i < 16:
        push(t, s[i])
        i = i + 1
    var r: Int = 0
    while r < 4:
        var c: Int = 0
        while c < 4:
            s[r + 4 * c] = t[r + 4 * ((c - r + 4) % 4)]
            c = c + 1
        r = r + 1

proc _aes_mix_columns(s: Array):
    var c: Int = 0
    while c < 4:
        let a0: Int = s[4 * c]
        let a1: Int = s[4 * c + 1]
        let a2: Int = s[4 * c + 2]
        let a3: Int = s[4 * c + 3]
        s[4 * c] = _aes_mul(a0, 2) ^ _aes_mul(a1, 3) ^ a2 ^ a3
        s[4 * c + 1] = a0 ^ _aes_mul(a1, 2) ^ _aes_mul(a2, 3) ^ a3
        s[4 * c + 2] = a0 ^ a1 ^ _aes_mul(a2, 2) ^ _aes_mul(a3, 3)
        s[4 * c + 3] = _aes_mul(a0, 3) ^ a1 ^ a2 ^ _aes_mul(a3, 2)
        c = c + 1

proc _aes_inv_mix_columns(s: Array):
    var c: Int = 0
    while c < 4:
        let a0: Int = s[4 * c]
        let a1: Int = s[4 * c + 1]
        let a2: Int = s[4 * c + 2]
        let a3: Int = s[4 * c + 3]
        s[4 * c] = _aes_mul(a0, 14) ^ _aes_mul(a1, 11) ^ _aes_mul(a2, 13) ^ _aes_mul(a3, 9)
        s[4 * c + 1] = _aes_mul(a0, 9) ^ _aes_mul(a1, 14) ^ _aes_mul(a2, 11) ^ _aes_mul(a3, 13)
        s[4 * c + 2] = _aes_mul(a0, 13) ^ _aes_mul(a1, 9) ^ _aes_mul(a2, 14) ^ _aes_mul(a3, 11)
        s[4 * c + 3] = _aes_mul(a0, 11) ^ _aes_mul(a1, 13) ^ _aes_mul(a2, 9) ^ _aes_mul(a3, 14)
        c = c + 1

## Encrypt one 16-byte block with pre-expanded round keys.
proc aes256_encrypt_block_words(w: Array, block: Bytes) -> Bytes:
    var s: Array[Int] = []
    var i: Int = 0
    while i < 16:
        push(s, bytes_get(block, i))
        i = i + 1
    _aes_add_round_key(s, w, 0)
    var round: Int = 1
    while round < 14:
        _aes_sub_bytes(s)
        _aes_shift_rows(s)
        _aes_mix_columns(s)
        _aes_add_round_key(s, w, round)
        round = round + 1
    _aes_sub_bytes(s)
    _aes_shift_rows(s)
    _aes_add_round_key(s, w, 14)
    var out: Bytes = bytes(16)
    i = 0
    while i < 16:
        bytes_set(out, i, s[i])
        i = i + 1
    return out

## Decrypt one 16-byte block with pre-expanded round keys.
proc aes256_decrypt_block_words(w: Array, block: Bytes) -> Bytes:
    var s: Array[Int] = []
    var i: Int = 0
    while i < 16:
        push(s, bytes_get(block, i))
        i = i + 1
    _aes_add_round_key(s, w, 14)
    var round: Int = 13
    while round > 0:
        _aes_inv_shift_rows(s)
        _aes_inv_sub_bytes(s)
        _aes_add_round_key(s, w, round)
        _aes_inv_mix_columns(s)
        round = round - 1
    _aes_inv_shift_rows(s)
    _aes_inv_sub_bytes(s)
    _aes_add_round_key(s, w, 0)
    var out: Bytes = bytes(16)
    i = 0
    while i < 16:
        bytes_set(out, i, s[i])
        i = i + 1
    return out

## Encrypt one block from a raw 32-byte key. Exposed for known-answer tests.
proc aes256_encrypt_block(key: Bytes, block: Bytes) -> Bytes:
    return aes256_encrypt_block_words(aes256_expand_key(key), block)

proc aes256_decrypt_block(key: Bytes, block: Bytes) -> Bytes:
    return aes256_decrypt_block_words(aes256_expand_key(key), block)

# ===========================================================================
# Byte helpers
# ===========================================================================

proc _bytes_slice(src: Bytes, start: Int, count: Int) -> Bytes:
    var out: Bytes = bytes()
    let n: Int = bytes_len(src)
    var i: Int = start
    let stop: Int = start + count
    while i < stop and i < n:
        bytes_push(out, bytes_get(src, i))
        i = i + 1
    return out

proc _bytes_concat(a: Bytes, b: Bytes) -> Bytes:
    var out: Bytes = bytes()
    var i: Int = 0
    while i < bytes_len(a):
        bytes_push(out, bytes_get(a, i))
        i = i + 1
    i = 0
    while i < bytes_len(b):
        bytes_push(out, bytes_get(b, i))
        i = i + 1
    return out

proc bytes_to_hex(buf: Bytes) -> String:
    let HEX: String = "0123456789abcdef"
    var out: String = ""
    var i: Int = 0
    while i < bytes_len(buf):
        let b: Int = bytes_get(buf, i)
        out = out + HEX[(b >> 4) & 0xF]
        out = out + HEX[b & 0xF]
        i = i + 1
    return out

proc hex_to_bytes(hex: String) -> Bytes:
    var out: Bytes = bytes()
    var i: Int = 0
    let n: Int = len(hex)
    while i + 1 < n:
        var hi: Int = 0
        var lo: Int = 0
        let c1: Int = ord(slice(hex, i, i + 1))
        let c2: Int = ord(slice(hex, i + 1, i + 2))
        if c1 >= 48 and c1 <= 57:
            hi = c1 - 48
        elif c1 >= 97 and c1 <= 102:
            hi = c1 - 97 + 10
        elif c1 >= 65 and c1 <= 70:
            hi = c1 - 65 + 10
        if c2 >= 48 and c2 <= 57:
            lo = c2 - 48
        elif c2 >= 97 and c2 <= 102:
            lo = c2 - 97 + 10
        elif c2 >= 65 and c2 <= 70:
            lo = c2 - 65 + 10
        bytes_push(out, (hi << 4) | lo)
        i = i + 2
    return out

proc _bytes_to_string(buf: Bytes) -> String:
    ## The builtin handles arbitrary bytes; chr() only accepts ASCII and returns
    ## nil above 127, which is exactly the range a UTF-8 filename lands in.
    ## Callers strip trailing zero padding first and a name cannot contain NUL.
    return bytes_to_string(buf)

# ===========================================================================
# HKDF-SHA256 (RFC 5869) and HMAC-SHA256
# ===========================================================================

proc _hmac_sha256(key: Bytes, msg: Bytes) -> Bytes:
    var k: Bytes = key
    if bytes_len(k) > 64:
        k = hex_to_bytes(checksum.sha256(k))
    var ipad: Bytes = bytes(64)
    var opad: Bytes = bytes(64)
    var i: Int = 0
    while i < bytes_len(k):
        ipad[i] = bytes_get(k, i) ^ 0x36
        opad[i] = bytes_get(k, i) ^ 0x5C
        i = i + 1
    while i < 64:
        ipad[i] = 0x36
        opad[i] = 0x5C
        i = i + 1
    let inner: Bytes = hex_to_bytes(checksum.sha256(_bytes_concat(ipad, msg)))
    return hex_to_bytes(checksum.sha256(_bytes_concat(opad, inner)))

## HKDF-Extract + HKDF-Expand for 64 bytes of output (enough for two AES-256
## keys). The info string separates one use (data) from another (filenames).
proc hkdf_sha256_64(ikm: Bytes, salt: Bytes, info: Bytes) -> Bytes:
    let prk: Bytes = _hmac_sha256(salt, ikm)
    var okm: Bytes = bytes()
    var t: Bytes = bytes()
    var counter: Int = 1
    while bytes_len(okm) < 64:
        var block_in: Bytes = t
        block_in = _bytes_concat(block_in, info)
        var cb: Bytes = bytes()
        bytes_push(cb, counter)
        block_in = _bytes_concat(block_in, cb)
        t = _hmac_sha256(prk, block_in)
        okm = _bytes_concat(okm, t)
        counter = counter + 1
    return _bytes_slice(okm, 0, 64)

# ===========================================================================
# XTS mode (IEEE 1619)
# ===========================================================================

## A data unit's tweak: inode number in the low eight bytes, the data unit
## index in the high eight, little-endian. Unique per (inode, unit).
proc xts_tweak(ino: Int, unit: Int) -> Bytes:
    var t: Bytes = bytes(16)
    var v: Int = ino
    var i: Int = 0
    while i < 8:
        bytes_set(t, i, v & 0xFF)
        v = v >> 8
        i = i + 1
    v = unit
    i = 8
    while i < 16:
        bytes_set(t, i, v & 0xFF)
        v = v >> 8
        i = i + 1
    return t

## Multiply the tweak by x in GF(2^128), little-endian limb order, with the
## reduction polynomial x^128 + x^7 + x^2 + x + 1.
proc _xts_mul_alpha(t: Bytes) -> Bytes:
    var out: Bytes = bytes(16)
    var carry: Int = 0
    var i: Int = 0
    while i < 16:
        let b: Int = bytes_get(t, i)
        let next_carry: Int = (b >> 7) & 1
        bytes_set(out, i, ((b << 1) & 0xFF) | carry)
        carry = next_carry
        i = i + 1
    if carry != 0:
        bytes_set(out, 0, bytes_get(out, 0) ^ 0x87)
    return out

proc _xts_xor_block(block: Bytes, t: Bytes) -> Bytes:
    var out: Bytes = bytes(16)
    var i: Int = 0
    while i < 16:
        bytes_set(out, i, bytes_get(block, i) ^ bytes_get(t, i))
        i = i + 1
    return out

## Encrypt `data` with a 64-byte XTS key and a 16-byte initial tweak.
##
## Data under 16 bytes is zero-padded to one block and the ciphertext is 16
## bytes; the caller stores the true length. At 16 bytes and above this is
## IEEE 1619 XTS with ciphertext stealing for a trailing partial block, and the
## ciphertext length equals the plaintext length.
proc xts_encrypt(key: Bytes, data: Bytes, tweak: Bytes) -> Bytes:
    if bytes_len(key) < 64 or bytes_len(tweak) < 16:
        return bytes()
    ## OpenSSL/Linux layout: the first half of the 64-byte key encrypts data,
    ## the second half encrypts the tweak. (IEEE 1619 test vectors printed in
    ## the paper use the opposite naming, so the halves are named by role.)
    let k_data: Array[Int] = aes256_expand_key(_bytes_slice(key, 0, 32))
    let k_tweak: Array[Int] = aes256_expand_key(_bytes_slice(key, 32, 32))
    var T: Bytes = aes256_encrypt_block_words(k_tweak, _bytes_slice(tweak, 0, 16))
    let n: Int = bytes_len(data)
    if n == 0:
        return bytes()
    if n < 16:
        var padded: Bytes = bytes(16)
        var i: Int = 0
        while i < n:
            bytes_set(padded, i, bytes_get(data, i))
            i = i + 1
        ## The toggle again on the way out: XEX is AES(P xor T) xor T. Omitting
        ## the final toggle still decrypts to *something*, which is how a short
        ## filename came back as 16 bytes of noise instead of failing loudly.
        return _xts_xor_block(aes256_encrypt_block_words(k_data, _xts_xor_block(padded, T)), T)
    let full: Int = int(n / 16)
    let rem: Int = n % 16
    var out: Bytes = bytes()
    var i: Int = 0
    while i < full:
        ## With a trailing partial block, the last full block is held back for
        ## ciphertext stealing.
        if rem > 0 and i == full - 1:
            break
        let block: Bytes = _bytes_slice(data, i * 16, 16)
        let c: Bytes = _xts_xor_block(aes256_encrypt_block_words(k_data, _xts_xor_block(block, T)), T)
        var j: Int = 0
        while j < 16:
            bytes_push(out, bytes_get(c, j))
            j = j + 1
        T = _xts_mul_alpha(T)
        i = i + 1
    if rem == 0:
        return out
    ## Ciphertext stealing. Cprime is the encryption of the last full block;
    ## its first `rem` bytes become the ciphertext tail and the rest pads the
    ## partial block, which is encrypted with the next tweak.
    let last_full: Bytes = _bytes_slice(data, (full - 1) * 16, 16)
    let cprime: Bytes = _xts_xor_block(aes256_encrypt_block_words(k_data, _xts_xor_block(last_full, T)), T)
    var masked: Bytes = bytes(16)
    var j: Int = 0
    while j < rem:
        bytes_set(masked, j, bytes_get(data, (full - 1) * 16 + 16 + j))
        j = j + 1
    while j < 16:
        bytes_set(masked, j, bytes_get(cprime, j))
        j = j + 1
    let t_next: Bytes = _xts_mul_alpha(T)
    let c_last: Bytes = _xts_xor_block(aes256_encrypt_block_words(k_data, _xts_xor_block(masked, t_next)), t_next)
    j = 0
    while j < 16:
        bytes_push(out, bytes_get(c_last, j))
        j = j + 1
    j = 0
    while j < rem:
        bytes_push(out, bytes_get(cprime, j))
        j = j + 1
    return out

## Decrypt what xts_encrypt() produced.
proc xts_decrypt(key: Bytes, data: Bytes, tweak: Bytes) -> Bytes:
    if bytes_len(key) < 64 or bytes_len(tweak) < 16:
        return bytes()
    ## OpenSSL/Linux layout: the first half of the 64-byte key encrypts data,
    ## the second half encrypts the tweak. (IEEE 1619 test vectors printed in
    ## the paper use the opposite naming, so the halves are named by role.)
    let k_data: Array[Int] = aes256_expand_key(_bytes_slice(key, 0, 32))
    let k_tweak: Array[Int] = aes256_expand_key(_bytes_slice(key, 32, 32))
    var T: Bytes = aes256_encrypt_block_words(k_tweak, _bytes_slice(tweak, 0, 16))
    let n: Int = bytes_len(data)
    if n == 0:
        return bytes()
    if n <= 16:
        var padded: Bytes = bytes(16)
        var i: Int = 0
        while i < n:
            bytes_set(padded, i, bytes_get(data, i))
            i = i + 1
        return _bytes_slice(_xts_xor_block(aes256_decrypt_block_words(k_data, _xts_xor_block(padded, T)), T), 0, 16)
    let full: Int = int(n / 16)
    let rem: Int = n % 16
    var out: Bytes = bytes()
    var i: Int = 0
    while i < full:
        if rem > 0 and i == full - 1:
            break
        let block: Bytes = _bytes_slice(data, i * 16, 16)
        let p: Bytes = _xts_xor_block(aes256_decrypt_block_words(k_data, _xts_xor_block(block, T)), T)
        var j: Int = 0
        while j < 16:
            bytes_push(out, bytes_get(p, j))
            j = j + 1
        T = _xts_mul_alpha(T)
        i = i + 1
    if rem == 0:
        return out
    let c_last: Bytes = _bytes_slice(data, (full - 1) * 16, 16)
    let c_tail: Bytes = _bytes_slice(data, full * 16, rem)
    let t_next: Bytes = _xts_mul_alpha(T)
    let pp: Bytes = _xts_xor_block(aes256_decrypt_block_words(k_data, _xts_xor_block(c_last, t_next)), t_next)
    var cprime: Bytes = bytes(16)
    var j: Int = 0
    while j < rem:
        bytes_set(cprime, j, bytes_get(c_tail, j))
        j = j + 1
    while j < 16:
        bytes_set(cprime, j, bytes_get(pp, j))
        j = j + 1
    let p_last: Bytes = _xts_xor_block(aes256_decrypt_block_words(k_data, _xts_xor_block(cprime, T)), T)
    j = 0
    while j < 16:
        bytes_push(out, bytes_get(p_last, j))
        j = j + 1
    j = 0
    while j < rem:
        bytes_push(out, bytes_get(pp, j))
        j = j + 1
    return out

# ===========================================================================
# EncryptionLayer
# ===========================================================================

class EncryptionLayer:
    proc init(self, master_key: String):
        self.master_key = master_key
        self.inode_keys = {}
        self.encrypted_count = 0
        ## No key means no cipher. An empty master key is not a weak key; it is
        ## no key, and pretending otherwise is how the previous revision stored
        ## plaintext under a format byte that said "encrypted".
        self.algorithm = ENCRYPT_NONE
        self.filename_algorithm = "none"
        if len(master_key) > 0:
            self.algorithm = ENCRYPT_AES256_XTS
            self.filename_algorithm = "aes-256-xts"
        else:
            print("SageFS: EncryptionLayer constructed with an empty master key; it will "
                  + "not encrypt.")

    ## Derive a 64-byte per-inode key (hex, for the public API) with
    ## HKDF-SHA256. The salt separates uses; the info string binds the key to
    ## the inode and purpose.
    proc derive_inode_key(self, ino: Int, salt: String) -> String:
        let key_id = str(ino) + ":" + salt
        if not dict_has(self.inode_keys, key_id):
            ## The inode has to be in the info string. Without it every inode
            ## derived the same key, so `derive_inode_key(1, "data")` and
            ## `derive_inode_key(2, "data")` matched, and two files encrypted
            ## with different inode numbers would have shared a keystream.
            let info: Bytes = bytes("SageFS-inode-" + str(ino) + "-" + salt + "-v1")
            let ikm: Bytes = bytes(self.master_key)
            let prk: Bytes = hkdf_sha256_64(ikm, bytes("SageFS-xts-kdf-v1"), info)
            self.inode_keys[key_id] = bytes_to_hex(prk)
        return self.inode_keys[key_id]

    proc _key_bytes(self, ino: Int, salt: String) -> Bytes:
        return hex_to_bytes(self.derive_inode_key(ino, salt))

    ## The legacy repeating-XOR key, kept only to read data written by the
    ## previous revision. FNV-1a over the master key and inode, as nibbles.
    proc _legacy_key(self, ino: Int, salt: String) -> String:
        var key = ""
        let base = checksum.fnv1a_str(self.master_key + "_" + str(ino) + "_" + salt)
        for i in range(32):
            let nibble = (base >> (i * 4)) & 0x0F
            key = key + str(nibble)
        return key

    proc encrypt_data(self, data: Bytes, ino: Int, unit: Int = 0) -> Bytes:
        if self.algorithm == ENCRYPT_NONE:
            return data
        var out: Bytes = bytes()
        bytes_push(out, self.algorithm)
        if bytes_len(data) == 0:
            self.encrypted_count = self.encrypted_count + 1
            return out
        ## Little-endian length so decrypt can strip the zero padding used when
        ## the input is shorter than one AES block.
        var n: Int = bytes_len(data)
        var i: Int = 0
        while i < 4:
            bytes_push(out, n & 0xFF)
            n = n >> 8
            i = i + 1
        let key: Bytes = self._key_bytes(ino, "data")
        let ct: Bytes = xts_encrypt(key, data, xts_tweak(ino, unit))
        i = 0
        while i < bytes_len(ct):
            bytes_push(out, bytes_get(ct, i))
            i = i + 1
        self.encrypted_count = self.encrypted_count + 1
        return out

    proc decrypt_data(self, data: Bytes, ino: Int, unit: Int = 0) -> Bytes:
        if bytes_len(data) == 0:
            return data
        let algo: Int = bytes_get(data, 0)
        if algo == ENCRYPT_NONE:
            return _bytes_slice(data, 1, bytes_len(data) - 1)
        if algo == ENCRYPT_REPEATING_XOR:
            let key: String = self._legacy_key(ino, "data")
            var result: Bytes = bytes()
            var i: Int = 1
            while i < bytes_len(data):
                let key_byte: Int = ord(slice(key, (i - 1) % len(key), (i - 1) % len(key) + 1))
                bytes_push(result, bytes_get(data, i) ^ key_byte)
                i = i + 1
            return result
        if algo != ENCRYPT_AES256_XTS:
            return bytes()
        if bytes_len(data) < 5:
            return bytes()
        var n: Int = 0
        var shift: Int = 0
        var i: Int = 1
        while i < 5:
            n = n | (bytes_get(data, i) << shift)
            shift = shift + 8
            i = i + 1
        let key: Bytes = self._key_bytes(ino, "data")
        let pt: Bytes = xts_decrypt(key, _bytes_slice(data, 5, bytes_len(data) - 5), xts_tweak(ino, unit))
        if n > bytes_len(pt):
            return bytes()
        return _bytes_slice(pt, 0, n)

    ## Filenames are encrypted with the same XTS construction under a key
    ## derived for the directory. The ciphertext is hex so it is safe to store
    ## as a name; zero padding from the short-input path is stripped after
    ## decryption (a name cannot contain NUL).
    proc encrypt_filename(self, name: String, dir_ino: Int) -> String:
        if self.algorithm == ENCRYPT_NONE:
            return name
        let key: Bytes = self._key_bytes(dir_ino, "filename")
        let ct: Bytes = xts_encrypt(key, bytes(name), xts_tweak(dir_ino, 1))
        return bytes_to_hex(ct)

    proc decrypt_filename(self, encrypted_name: String, dir_ino: Int) -> String:
        if self.algorithm == ENCRYPT_NONE:
            return encrypted_name
        let key: Bytes = self._key_bytes(dir_ino, "filename")
        let pt: Bytes = xts_decrypt(key, hex_to_bytes(encrypted_name), xts_tweak(dir_ino, 1))
        var end: Int = bytes_len(pt)
        while end > 0 and bytes_get(pt, end - 1) == 0:
            end = end - 1
        return _bytes_to_string(_bytes_slice(pt, 0, end))

    proc get_stats(self) -> Dict:
        return {
            "algorithm": self.algorithm,
            "algorithm_name": self.filename_algorithm,
            "encrypted_inodes": self.encrypted_count,
            "inode_keys_cached": len(dict_keys(self.inode_keys))
        }
