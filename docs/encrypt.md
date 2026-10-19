# Encryption Layer
**Module:** [`src/encrypt.sage`](../src/encrypt.sage) · **Phase:** 4 (Advanced) · **Status:** ✅ Implemented (library; not wired into VFS I/O)

## Purpose
Provides per-inode file-data and per-directory filename encryption as a library.
It is not wired into the normal VFS I/O path: `VFS.mount()` creates no layer, and
an ordinary mount stores data in the clear. A caller passes an `EncryptionLayer`
with a real master key to `VFS()` to use it.

## Implementation Details
- **Data Encryption:** AES-256 (FIPS-197) in XEX/XTS mode with ciphertext
  stealing (IEEE 1619), so lengths that are not a multiple of 16 round-trip
  exactly. Key layout matches OpenSSL/Linux: the first 32 bytes of the 64-byte
  key encrypt data, the second 32 encrypt the tweak.
- **Key Derivation:** HKDF-SHA256 (RFC 5869) over the master key, with the inode,
  purpose (`data`/`filename`) and version in the `info` string, producing 64
  bytes per key. Keys are cached per `(ino, purpose)`.
- **Filename Encryption:** The same XTS construction under the directory key at
  tweak unit 1; the ciphertext is hex-encoded so it is a valid on-disk name.
  Original names cannot contain NUL, so stripping the trailing zero padding is
  lossless.
- **Format:** `[algo byte][LE32 plaintext length][ciphertext]` for non-empty
  input; only the algo byte for an empty one. Inputs shorter than 16 bytes are
  zero-padded before encryption and truncated back to the stored length on
  decrypt.
- **Legacy:** `ENCRYPT_REPEATING_XOR` (2) data is still decrypted for
  compatibility, but is never produced. `ENCRYPT_NONE` is returned when the
  master key is empty; constructing that layer prints a warning and it does not
  pretend to encrypt.

## Known-answer tests
`testing/test_encrypt.sage` checks the FIPS-197 AES-256 block vector, XTS
ciphertexts for 16/32/33/48-byte inputs (the last two exercise ciphertext
stealing), RFC 5869 HKDF test case 1, round-trips, per-inode/per-purpose key
separation, and tamper sensitivity.

## API
- `derive_inode_key(ino, salt) -> String`
- `encrypt_data(data, ino, unit) -> Bytes`
- `decrypt_data(data, ino, unit) -> Bytes`
- `encrypt_filename(name, dir_ino) -> String`
- `decrypt_filename(name, dir_ino) -> String`
- `xts_encrypt(key, data, tweak) -> Bytes` / `xts_decrypt(...)` — raw mode for tests
- `aes256_encrypt_block(key, block) -> Bytes` / `aes256_decrypt_block(...)`

## Related
[inode.md](inode.md) · [dir.md](dir.md)
