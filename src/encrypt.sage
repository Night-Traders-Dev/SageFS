## encrypt.sage — SageFS Encryption Layer
##
## **This is not AES.** No AES is implemented here and none is available in this
## runtime, so what follows is a repeating-key XOR stream -- the same construction
## as a Vigenere cipher, broken by Kasiski examination and by frequency analysis
## of a single byte against a single keystream. The derived per-inode key does
## not help: it is the master key expanded by a hash, so the keystream is still
## repeating.
##
## It is here because the call sites, the inode flag and the on-disk format byte
## need to exist and be round-trippable. It is not a confidentiality mechanism
## and must not be treated as one.
##
## It used to announce itself as ENCRYPT_AES256_XTS, with
## filename_algorithm "AES-256-CTS", which made `get_stats()` and anything reading
## the format byte report a cipher that does not exist. The identifiers now name
## what is implemented, and a layer constructed without a key does not pretend to
## encrypt at all: with an empty master key the derived key is empty too, so the
## "encryption" would XOR everything against zero and return the plaintext while
## counting it as encrypted.
##
## Real AES-256-XTS needs a constant-time primitive and a KDF, neither of which
## can be written here in a way anyone should trust.

import checksum

let ENCRYPT_NONE: Int = 0
## The identifier stored in the on-disk format byte and reported by get_stats().
## It names the repeating-key XOR that is actually implemented. The old value 1
## remains reserved for a real AES-256-XTS so the byte is never ambiguous later.
let ENCRYPT_REPEATING_XOR: Int = 2
let ENCRYPT_AES256_XTS: Int = 1

class EncryptionLayer:
    proc init(self, master_key: String):
        self.master_key = master_key
        self.inode_keys = {}
        self.encrypted_count = 0
        ## No key means no cipher. Refusing here is the point: an empty master key
        ## derives an empty per-inode key, so every byte would be XORed against
        ## zero and the result -- the plaintext -- would be stored under a format
        ## byte claiming encryption.
        self.algorithm = ENCRYPT_NONE
        self.filename_algorithm = "none"
        if len(master_key) > 0:
            self.algorithm = ENCRYPT_REPEATING_XOR
            self.filename_algorithm = "repeating-key-xor"
        else:
            print("SageFS: EncryptionLayer constructed with an empty master key; it will "
                  + "not encrypt. This runtime has no AES implementation and the cipher "
                  + "that does exist is a repeating-key XOR, which provides no "
                  + "confidentiality.")

    proc derive_inode_key(self, ino: Int, salt: String) -> String:
        let key_id = str(ino) + ":" + salt
        if not dict_has(self.inode_keys, key_id):
            var key = ""
            let base = checksum.fnv1a_str(self.master_key + "_" + str(ino) + "_" + salt)
            for i in range(32):
                let nibble = (base >> (i * 4)) & 0x0F
                key = key + str(nibble)
            self.inode_keys[key_id] = key
        return self.inode_keys[key_id]

    proc encrypt_data(self, data: Bytes, ino: Int) -> Bytes:
        if self.algorithm == ENCRYPT_NONE:
            return data
        let key = self.derive_inode_key(ino, "data")
        var result = bytes()
        let n = bytes_len(data)
        bytes_push(result, self.algorithm & 0xFF)
        for i in range(n):
            let key_byte = ord(key[i % len(key)])
            bytes_push(result, bytes_get(data, i) ^ key_byte)
        self.encrypted_count = self.encrypted_count + 1
        return result

    proc decrypt_data(self, data: Bytes, ino: Int) -> Bytes:
        if bytes_len(data) == 0:
            return data
        let algo = bytes_get(data, 0)
        if algo == ENCRYPT_NONE:
            var result = bytes()
            for i in range(1, bytes_len(data)):
                bytes_push(result, bytes_get(data, i))
            return result
        let key = self.derive_inode_key(ino, "data")
        var result = bytes()
        let n = bytes_len(data) - 1
        for i in range(n):
            let key_byte = ord(key[i % len(key)])
            bytes_push(result, bytes_get(data, 1 + i) ^ key_byte)
        return result

    proc encrypt_filename(self, name: String, dir_ino: Int) -> String:
        let key = self.derive_inode_key(dir_ino, "filename")
        var result = ""
        for i in range(len(name)):
            let key_char = key[i % len(key)]
            let encrypted_char = ord(name[i]) ^ ord(key_char)
            result = result + chr(encrypted_char)
        return result

    proc decrypt_filename(self, encrypted_name: String, dir_ino: Int) -> String:
        let key = self.derive_inode_key(dir_ino, "filename")
        var result = ""
        for i in range(len(encrypted_name)):
            let key_char = key[i % len(key)]
            let decrypted_char = ord(encrypted_name[i]) ^ ord(key_char)
            result = result + chr(decrypted_char)
        return result

    proc get_stats(self) -> Dict:
        return {
            "algorithm": self.algorithm,
            "encrypted_inodes": self.encrypted_count,
            "inode_keys_cached": len(dict_keys(self.inode_keys))
        }
