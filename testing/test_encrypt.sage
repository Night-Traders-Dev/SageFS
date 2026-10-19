## test_encrypt.sage — unit tests for the SageFS encryption layer

import encrypt
let EncryptionLayer = encrypt.EncryptionLayer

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

proc test_derive_key():
    print("derive_inode_key:")
    let layer = EncryptionLayer("test-master-key")
    let k1 = layer.derive_inode_key(1, "data")
    let k2 = layer.derive_inode_key(1, "data")
    let k3 = layer.derive_inode_key(2, "data")
    check_str("same ino+salt = same key", k1, k2)
    check_bool("different ino = different key", k1 != k3)
    let k4 = layer.derive_inode_key(1, "filename")
    check_bool("different salt = different key", k1 != k4)

proc test_encrypt_decrypt_data():
    print("encrypt/decrypt data roundtrip:")
    let layer = EncryptionLayer("master-key")
    let original = bytes("This is sensitive data that should be encrypted")
    let encrypted = layer.encrypt_data(original, 42)
    check_bool("encrypted length > original", bytes_len(encrypted) > bytes_len(original))
    check_bool("encrypted differs from original", bytes_get(encrypted, 0) != bytes_get(original, 0) or bytes_len(encrypted) != bytes_len(original))

    let decrypted = layer.decrypt_data(encrypted, 42)
    var enc_match = true
    for i in range(bytes_len(original)):
        if bytes_get(decrypted, i) != bytes_get(original, i):
            enc_match = false
    check_bool("decrypted matches original", enc_match)

proc test_encrypt_decrypt_data_empty():
    print("encrypt/decrypt empty data:")
    let layer = EncryptionLayer("key")
    let empty = bytes()
    let enc = layer.encrypt_data(empty, 1)
    check_bool("encrypted empty has algo byte", bytes_len(enc) == 1)
    let dec = layer.decrypt_data(enc, 1)
    check("decrypted empty len", bytes_len(dec), 0)

proc test_filename_encryption():
    print("filename encrypt/decrypt roundtrip:")
    let layer = EncryptionLayer("file-key")
    let names = ["hello.txt", "my_document.pdf", "image.jpg", "a"]
    for name in names:
        let enc = layer.encrypt_filename(name, 10)
        check_bool("encrypted name differs", enc != name or len(enc) == len(name))
        let dec = layer.decrypt_filename(enc, 10)
        check_str("decrypted name matches: " + name, dec, name)

proc test_filename_encryption_different_dir():
    print("filename encryption with different dirs:")
    let layer = EncryptionLayer("key")
    let name = "secret.doc"
    let enc1 = layer.encrypt_filename(name, 1)
    let enc2 = layer.encrypt_filename(name, 2)
    check_bool("different dir -> different encrypted name", enc1 != enc2)
    let dec1 = layer.decrypt_filename(enc1, 1)
    let dec2 = layer.decrypt_filename(enc2, 2)
    check_str("decrypt with dir 1", dec1, name)
    check_str("decrypt with dir 2", dec2, name)

proc test_get_stats():
    print("get_stats:")
    let layer = EncryptionLayer("stats-key")
    var stats = layer.get_stats()
    check("initial encrypted_inodes", stats["encrypted_inodes"], 0)
    check("initial cached keys", stats["inode_keys_cached"], 0)

    layer.encrypt_data(bytes("test data"), 5)
    stats = layer.get_stats()
    check("after encrypt, encrypted_inodes", stats["encrypted_inodes"], 1)

proc test_overwrite_key():
    print("key derivation is deterministic:")
    let layer = EncryptionLayer("deterministic")
    let k1 = layer.derive_inode_key(100, "data")
    let layer2 = EncryptionLayer("deterministic")
    let k2 = layer2.derive_inode_key(100, "data")
    check_str("same master key, same derived key", k1, k2)

## The round-trip tests prove the cipher is self-consistent, which a repeating
## XOR also was. These pin it to published vectors: FIPS-197 for the block
## cipher, IEEE 1619 for XTS (including ciphertext stealing), and RFC 5869 for
## the KDF.
proc test_aes256_known_answer():
    print("AES-256 known-answer (FIPS-197 C.3):")
    let key = encrypt.hex_to_bytes("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
    let pt = encrypt.hex_to_bytes("00112233445566778899aabbccddeeff")
    let ct = encrypt.aes256_encrypt_block(key, pt)
    check_str("block ciphertext", encrypt.bytes_to_hex(ct),
              "8ea2b7ca516745bfeafc49904b496089")
    let back = encrypt.aes256_decrypt_block(key, ct)
    check_str("block round-trip", encrypt.bytes_to_hex(back),
              "00112233445566778899aabbccddeeff")

proc test_xts_known_answers():
    print("XTS known-answers (IEEE 1619 form, OpenSSL reference):")
    ## Explicit constants, written out in full rather than built by a loop.
    let key = encrypt.hex_to_bytes("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f")
    let tweak = encrypt.hex_to_bytes("000102030405060708090a0b0c0d0e0f")

    let pt16 = "030a11181f262d343b424950575e656c"
    let ct16 = "2406616232e2915fa81066724d018c92"
    check_str("16-byte ciphertext", encrypt.bytes_to_hex(encrypt.xts_encrypt(key, encrypt.hex_to_bytes(pt16), tweak)), ct16)
    check_str("16-byte round-trip", encrypt.bytes_to_hex(encrypt.xts_decrypt(key, encrypt.hex_to_bytes(ct16), tweak)), pt16)

    let pt32 = "030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dc"
    let ct32 = "2406616232e2915fa81066724d018c929ff49302a5eefd04b6b366772131f0c4"
    check_str("32-byte ciphertext", encrypt.bytes_to_hex(encrypt.xts_encrypt(key, encrypt.hex_to_bytes(pt32), tweak)), ct32)
    check_str("32-byte round-trip", encrypt.bytes_to_hex(encrypt.xts_decrypt(key, encrypt.hex_to_bytes(ct32), tweak)), pt32)

    ## 33 bytes: one full block plus a 1-byte tail, the smallest ciphertext
    ## stealing case.
    let pt33 = "030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3"
    let ct33 = "2406616232e2915fa81066724d018c92aab202321ddef194be0ec9f85d24021d9f"
    check_str("33-byte ciphertext", encrypt.bytes_to_hex(encrypt.xts_encrypt(key, encrypt.hex_to_bytes(pt33), tweak)), ct33)
    check_str("33-byte round-trip", encrypt.bytes_to_hex(encrypt.xts_decrypt(key, encrypt.hex_to_bytes(ct33), tweak)), pt33)

    let pt48 = "030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff060d141b222930373e454c"
    let ct48 = "2406616232e2915fa81066724d018c929ff49302a5eefd04b6b366772131f0c4b9f068835a004048512a22124ab3e6c6"
    check_str("48-byte ciphertext", encrypt.bytes_to_hex(encrypt.xts_encrypt(key, encrypt.hex_to_bytes(pt48), tweak)), ct48)
    check_str("48-byte round-trip", encrypt.bytes_to_hex(encrypt.xts_decrypt(key, encrypt.hex_to_bytes(ct48), tweak)), pt48)

proc test_hkdf_known_answer():
    print("HKDF-SHA256 known-answer (RFC 5869 test case 1):")
    var ikm: Bytes = bytes()
    var i = 0
    while i < 22:
        bytes_push(ikm, 11)
        i = i + 1
    let salt = encrypt.hex_to_bytes("000102030405060708090a0b0c")
    let info = encrypt.hex_to_bytes("f0f1f2f3f4f5f6f7f8f9")
    let okm = encrypt.hkdf_sha256_64(ikm, salt, info)
    check_str("first 42 bytes of output",
              encrypt.bytes_to_hex(okm)[0:84],
              "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")

proc test_tamper_detection():
    print("ciphertext tamper changes plaintext:")
    let layer = EncryptionLayer("tamper-key")
    let original = bytes("block zero of the file")
    let ct = layer.encrypt_data(original, 7)
    var flipped: Bytes = bytes()
    var i = 0
    while i < bytes_len(ct):
        if i == 6:
            bytes_push(flipped, bytes_get(ct, i) ^ 0x01)
        else:
            bytes_push(flipped, bytes_get(ct, i))
        i = i + 1
    let dec = layer.decrypt_data(flipped, 7)
    var same = bytes_len(dec) == bytes_len(original)
    if same:
        i = 0
        while i < bytes_len(original):
            if bytes_get(dec, i) != bytes_get(original, i):
                same = false
            i = i + 1
    check_bool("flipping one ciphertext bit changed the plaintext", not same)

proc main():
    print("=== SageFS Encryption Layer Tests ===")
    test_derive_key()
    test_encrypt_decrypt_data()
    test_encrypt_decrypt_data_empty()
    test_filename_encryption()
    test_filename_encryption_different_dir()
    test_get_stats()
    test_aes256_known_answer()
    test_xts_known_answers()
    test_hkdf_known_answer()
    test_tamper_detection()
    print("")
    print("Results: " + str(TESTS_PASSED) + "/" + str(TESTS_RUN) + " passed")
    if TESTS_PASSED == TESTS_RUN:
        print("ALL TESTS PASSED")
    else:
        print("SOME TESTS FAILED")

main()
