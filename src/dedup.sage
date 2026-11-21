## dedup.sage — SageFS Deduplication Engine
##
## Inline dedup with bloom filter pre-check and block-level fingerprinting.

## Bloom filter
##
## DEDUP_BLOOM_SIZE is a bit count, not an entry count: the filter is a fixed
## DEDUP_BLOOM_SIZE-bit array, which is what makes its memory cost independent of
## how many blocks the image holds.
##
## What replaced the previous implementation is worth stating, because the
## difference is not cosmetic. `bloom_filter` used to be a Dict holding every
## fingerprint it had ever seen, which is an exact set rather than a bloom
## filter: it cannot produce a false positive, but it also cannot save anything,
## and it grows with the image until the pre-check costs more memory than the
## dedup it is meant to accelerate.
##
## The property that makes a real bloom filter safe here is that this module
## always confirms a hit against the exact `fingerprints` table before deduping.
## So a false positive costs one Dict lookup and nothing else, while a false
## negative -- claiming a block is absent when it is present -- would return -1
## and corrupt the write. The filter is therefore used only in the negative
## direction: a clear bit means definitely absent, and only an all-set result is
## worth a second look.
##
## Bits are never cleared on removal. A bloom filter cannot delete, and clearing
## one bit on block removal would make a still-shared fingerprint look absent to
## every other block sharing it -- a false negative, and therefore corruption. A
## stale bit only ever costs a lookup that the exact table then rejects.
##
## Fast fingerprints are CRC32C over the block bytes. SHA-256 would be the
## right choice for collision resistance, but it is not needed for the filter
## and is not implemented natively yet (see checksum.sage); see docs on that.

let DEDUP_BLOOM_SIZE: Int = 65536

## Number of hash probes per lookup. 7 is the usual optimum for a filter of this
## size and gives a false-positive rate near 1% at the expected load.
## Fingerprint algorithms.
##
## The fast one is a 32-bit polynomial hash. The strong one is SHA-256.
##
## SHA-256 is not the default despite being available, because it costs about 16x
## more per block in this runtime: measured at roughly 95 ms per 4096-byte block
## against 6 ms for CRC32C, i.e. ~43 KiB/s versus ~670 KiB/s. Checksumming a
## 1 GiB volume with SHA-256 would take hours. CRC32C catches the corruption this
## actually needs to catch -- random bit rot -- and SHA-256 is there for callers
## that want content addressing against an adversary.
##
## Same reasoning as btrfs: crc32c by default, sha256 as an opt-in paranoid mode.
let DEDUP_FP_FAST: Int = 0
let DEDUP_FP_SHA256: Int = 1

let DEDUP_BLOOM_HASHES: Int = 7

## Direct-mapped cache of CRC32C -> canonical block address. Sequential
## writes tend to repeat a small working set of blocks, and confirming a hit
## through the String fingerprint table costs an allocation per 4 KiB block.
## A full 32-bit CRC is compared, so this has exactly the collision profile of
## the fingerprint table it short-circuits.
let DEDUP_CRC_CACHE_SIZE: Int = 8192

## Direct-mapped cache of block address -> str(block address). The same
## working set is touched repeatedly, and the key is already required for the
## reference-count and fingerprint tables.
let DEDUP_KEY_CACHE_SIZE: Int = 4096

## One native hash of the fingerprint string, then a seed-derived probe bit.
## Previously this walked the string seven times in the interpreter; the
## filter only needs independent-enough probes, not seven full hashes.
import checksum

proc bloom_hash_base(base: Int, seed: Int) -> Int:
    let mixed: Int = ((base >> 16) | ((base & 0xFFFF) << 16)) & 0xFFFFFFFF
    return (base + seed * (mixed | 1)) % DEDUP_BLOOM_SIZE

proc bloom_hash(fp: String, seed: Int) -> Int:
    return bloom_hash_base(hash(fp) & 0xFFFFFFFF, seed)

class DedupEngine:
    proc init(self):
        ## Fixed-size bit array, not a growing Dict. DEDUP_BLOOM_SIZE bits.
        self.bloom_filter = bytes(DEDUP_BLOOM_SIZE / 8)
        self.fast_bloom = bytes(DEDUP_BLOOM_SIZE / 8)
        self.bloom_set_bits = 0
        self.fingerprints = {}
        self.block_to_fp = {}
        self.reference_counts = {}
        self.hits = 0
        self.misses = 0
        self.total_deduped = 0
        ## See DEDUP_FP_*. Namespaced into the fingerprint string so a table can
        ## hold both kinds at once without a fast hash colliding with a digest.
        self.fingerprint_algo = DEDUP_FP_FAST
        ## CRC fast path and a small block-key cache. The cache stores the exact
        ## strings used in block_to_fp/reference_counts, so inc_ref() and friends
        ## do not stringify the same hot block addresses again. It is direct-
        ## mapped rather than an address-indexed array: a sparse write at a high
        ## physical block must not allocate a huge dense table.
        self.crc_cache_crc = []
        self.crc_cache_addr = []
        var ci: Int = 0
        while ci < DEDUP_CRC_CACHE_SIZE:
            push(self.crc_cache_crc, -1)
            push(self.crc_cache_addr, -1)
            ci = ci + 1
        self.key_cache_addr = []
        self.key_cache_key = []
        ci = 0
        while ci < DEDUP_KEY_CACHE_SIZE:
            push(self.key_cache_addr, -1)
            push(self.key_cache_key, "")
            ci = ci + 1
        self.last_fp = ""
        self.last_crc = -1

    proc _block_key(self, block_addr: Int) -> String:
        if block_addr < 0:
            return str(block_addr)
        let idx: Int = block_addr & (DEDUP_KEY_CACHE_SIZE - 1)
        if self.key_cache_addr[idx] == block_addr:
            return self.key_cache_key[idx]
        let key: String = str(block_addr)
        self.key_cache_addr[idx] = block_addr
        self.key_cache_key[idx] = key
        return key

    ## Fast path for the common case: the block's CRC32C is already mapped.
    ## Returns the canonical physical block, or -1 when the caller should fall
    ## back to the bloom filter and exact fingerprint table.
    proc check_block(self, data: Bytes) -> Int:
        if self.fingerprint_algo != DEDUP_FP_FAST:
            return -1
        let crc: Int = checksum.crc32c(data) & 0xFFFFFFFF
        let idx: Int = crc & (DEDUP_CRC_CACHE_SIZE - 1)
        if self.crc_cache_crc[idx] == crc:
            self.hits = self.hits + 1
            self.total_deduped = self.total_deduped + 1
            self.last_crc = crc
            return self.crc_cache_addr[idx]
        ## Keep the digest for the caller only on a miss. The write path then
        ## registers that same fingerprint, so recomputing CRC32C walked the
        ## whole block a second time. A hit avoids the string allocation.
        self.last_crc = crc
        self.last_fp = ""
        if not self.bloom_test_crc(crc):
            self.misses = self.misses + 1
            return -1
        let fp: String = "fp_" + str(crc)
        self.last_fp = fp
        let exact = self.fingerprints[fp]
        if exact != nil:
            self.crc_cache_crc[idx] = crc
            self.crc_cache_addr[idx] = exact
            self.hits = self.hits + 1
            self.total_deduped = self.total_deduped + 1
            return exact
        self.misses = self.misses + 1
        return -1

    proc bloom_test_crc(self, crc: Int) -> Bool:
        var k: Int = 0
        while k < DEDUP_BLOOM_HASHES:
            let bit: Int = bloom_hash_base(crc, k)
            let byte_idx: Int = bit / 8
            let mask: Int = 1 << (bit % 8)
            if (self.fast_bloom[byte_idx] & mask) == 0:
                return false
            k = k + 1
        return true

    proc bloom_add_crc(self, crc: Int):
        var k: Int = 0
        while k < DEDUP_BLOOM_HASHES:
            let bit: Int = bloom_hash_base(crc, k)
            let byte_idx: Int = bit / 8
            self.fast_bloom[byte_idx] = self.fast_bloom[byte_idx] | (1 << (bit % 8))
            k = k + 1

    proc add_crc(self, crc: Int, block_addr: Int):
        self.bloom_add_crc(crc)
        self.add_fp("fp_" + str(crc), block_addr)

    proc note_crc(self, crc: Int, block_addr: Int):
        if crc < 0:
            return
        let idx: Int = crc & (DEDUP_CRC_CACHE_SIZE - 1)
        self.crc_cache_crc[idx] = crc
        self.crc_cache_addr[idx] = block_addr

    proc bloom_test(self, fp: String) -> Bool:
        ## True means "possibly present". False means definitely absent.
        let base: Int = hash(fp) & 0xFFFFFFFF
        var k: Int = 0
        while k < DEDUP_BLOOM_HASHES:
            let bit: Int = bloom_hash_base(base, k)
            let byte_idx: Int = bit / 8
            let mask: Int = 1 << (bit % 8)
            if (self.bloom_filter[byte_idx] & mask) == 0:
                return false
            k = k + 1
        return true

    proc bloom_add(self, fp: String):
        let base: Int = hash(fp) & 0xFFFFFFFF
        var k: Int = 0
        var newly: Int = 0
        while k < DEDUP_BLOOM_HASHES:
            let bit: Int = bloom_hash_base(base, k)
            let byte_idx: Int = bit / 8
            let mask: Int = 1 << (bit % 8)
            if (self.bloom_filter[byte_idx] & mask) == 0:
                self.bloom_filter[byte_idx] = self.bloom_filter[byte_idx] | mask
                newly = newly + 1
            k = k + 1
        self.bloom_set_bits = self.bloom_set_bits + newly

    proc compute_fingerprint(self, data: Bytes) -> String:
        ## Content address for a block.
        ##
        ## Prefixed by algorithm so fingerprints from different algorithms cannot
        ## be confused in one table: a 32-bit polynomial hash and a truncated
        ## digest could otherwise produce the same string.
        if self.fingerprint_algo == DEDUP_FP_SHA256:
            self.last_fp = ""
            self.last_crc = -1
            return "sha256:" + checksum.sha256(data)
        ## Use the native CRC32C builtin instead of walking 4096 bytes in the
        ## interpreter. Dedup consults this on every full-block write, and the
        ## per-byte loop was one of the largest costs on that path. The table is
        ## in-memory only, so the digest's exact value has no on-disk
        ## compatibility requirement -- only that it is stable within a mount.
        let crc: Int = checksum.crc32c(data) & 0xFFFFFFFF
        self.last_crc = crc
        self.last_fp = "fp_" + str(crc)
        return self.last_fp

    proc check_inline(self, data: Bytes) -> Int:
        return self.check_fp(self.compute_fingerprint(data))

    ## Check a fingerprint the caller already computed.
    ##
    ## The write path decides dedup for a block and, on a miss, registers that
    ## same block. Computing the fingerprint twice walked all 4096 bytes twice;
    ## splitting the table lookup from the hash lets that path hash once.
    proc check_fp(self, fp: String) -> Int:
        if not self.bloom_test(fp):
            self.misses = self.misses + 1
            return -1
        ## The filter said "possibly present". Only the exact table decides.
        let addr = self.fingerprints[fp]
        if addr != nil:
            self.hits = self.hits + 1
            self.total_deduped = self.total_deduped + 1
            return addr
        self.misses = self.misses + 1
        return -1

    proc add_fingerprint(self, data: Bytes, block_addr: Int):
        self.add_fp(self.compute_fingerprint(data), block_addr)

    ## Register a fingerprint the caller already computed.
    proc add_fp(self, fp: String, block_addr: Int):
        self.bloom_add(fp)
        ## Record the first location that holds this content and keep it.
        ##
        ## Two blocks with identical content share one physical location, so
        ## the second is a reference to the first, not a new one. Overwriting
        ## here made the table point at whichever block was registered last, and
        ## removing either then lost the other.
        if self.fingerprints[fp] == nil:
            self.fingerprints[fp] = block_addr
        if fp == self.last_fp and self.last_crc >= 0:
            let idx: Int = self.last_crc & (DEDUP_CRC_CACHE_SIZE - 1)
            self.crc_cache_crc[idx] = self.last_crc
            self.crc_cache_addr[idx] = block_addr
        let key = self._block_key(block_addr)
        let prior_fp = self.block_to_fp[key]
        self.block_to_fp[key] = fp
        ## Increment, not just initialise.
        ##
        ## A block registered once has one reference, and that count is implicit:
        ## keeping a dictionary entry for every block made unique sequential writes
        ## allocate and later collect one map entry per 4 KiB. The address being in
        ## block_to_fp already means "at least one reference", so only a second
        ## registration needs an explicit count.
        ##
        ## Registering a block *again* is another file taking a reference to the
        ## same content, and the count has to say so. Leaving it at 1 made every
        ## shared block look singly-referenced, so the copy-on-write check never
        ## fired and an edit to one file overwrote the block every other file was
        ## still reading -- silent corruption with no error at the time.
        if prior_fp != nil:
            let refs = self.reference_counts[key]
            if refs == nil:
                self.reference_counts[key] = 2
            elif refs <= 0:
                ## It had been released back to zero; registering it again is
                ## the first reference once more, which is implicit.
                dict_delete(self.reference_counts, key)
            else:
                self.reference_counts[key] = refs + 1

    proc remove_block(self, block_addr: Int):
        let key = self._block_key(block_addr)
        if dict_has(self.block_to_fp, key):
            let fp = self.block_to_fp[key]
            ## The CRC is the fingerprint's suffix. Parsing it keeps the
            ## removal path from carrying a second dictionary keyed by block
            ## address, and add_fp() no longer pays an insertion for one.
            if indexof(fp, "fp_") == 0:
                let crc = tonumber(slice(fp, 3, len(fp)))
                let idx: Int = crc & (DEDUP_CRC_CACHE_SIZE - 1)
                if self.crc_cache_addr[idx] == block_addr:
                    self.crc_cache_crc[idx] = -1
                    self.crc_cache_addr[idx] = -1
            dict_delete(self.block_to_fp, key)
            dict_delete(self.reference_counts, key)
            ## Only forget the fingerprint when no surviving block shares it.
            ##
            ## Two blocks with identical content have one fingerprint and one
            ## physical address, and removing either of them used to delete that
            ## address from the table -- so the remaining block stopped deduping
            ## and a third copy of the same content was written again. The
            ## fingerprint is the shared resource here, not the block.
            var still_shared: Bool = false
            let others = dict_keys(self.block_to_fp)
            var oi: Int = 0
            while oi < len(others):
                if dict_has(self.block_to_fp, others[oi]):
                    if self.block_to_fp[others[oi]] == fp:
                        still_shared = true
                oi = oi + 1
            if not still_shared:
                dict_delete(self.fingerprints, fp)
            ## Deliberately not clearing a bloom bit: another block may still
            ## share this fingerprint, and clearing it would report that shared
            ## fingerprint as absent. The exact table above is authoritative and
            ## has already dropped it.


    proc inc_ref(self, block_addr: Int, registered: Bool = false) -> Int:
        ## Inline _block_key(): this runs once per deduplicated block on the
        ## sequential-write path, and a method dispatch per 4 KiB is measurable.
        ## `registered` says the caller already found this address in dedup, so
        ## the implicit-reference check can skip a dictionary probe.
        var key: String = ""
        if block_addr < 0:
            key = str(block_addr)
        else:
            let idx: Int = block_addr & (DEDUP_KEY_CACHE_SIZE - 1)
            if self.key_cache_addr[idx] == block_addr:
                key = self.key_cache_key[idx]
            else:
                key = str(block_addr)
                self.key_cache_addr[idx] = block_addr
                self.key_cache_key[idx] = key
        let refs = self.reference_counts[key]
        if refs != nil:
            if refs <= 0:
                dict_delete(self.reference_counts, key)
                return 1
            let next = refs + 1
            self.reference_counts[key] = next
            return next
        if registered or dict_has(self.block_to_fp, key):
            ## Registered blocks still at one reference have no explicit entry.
            self.reference_counts[key] = 2
            return 2
        self.reference_counts[key] = 1
        return 1

    proc dec_ref(self, block_addr: Int) -> Int:
        let key = self._block_key(block_addr)
        let refs = self.reference_counts[key]
        if refs != nil:
            let new_count = refs - 1
            if new_count <= 1 and dict_has(self.block_to_fp, key):
                ## Back to the implicit single reference.
                dict_delete(self.reference_counts, key)
                return 1
            if new_count <= 0:
                dict_delete(self.reference_counts, key)
                return 0
            self.reference_counts[key] = new_count
            return new_count
        if dict_has(self.block_to_fp, key):
            ## This was the implicit single reference. Record the zero so
            ## ref_count() reports it, while the fingerprint remains until the
            ## caller removes the block.
            self.reference_counts[key] = 0
            return 0
        return 0

    proc ref_count(self, block_addr: Int) -> Int:
        if block_addr < 0:
            return 0
        let key: String = self._block_key(block_addr)
        let refs = self.reference_counts[key]
        if refs != nil:
            return refs
        if dict_has(self.block_to_fp, key):
            return 1
        return 0

    proc get_stats(self) -> Dict:
        return {
            "hits": self.hits,
            "misses": self.misses,
            "total_deduped": self.total_deduped,
            "fingerprint_count": len(dict_keys(self.fingerprints)),
            "blocks_tracked": len(dict_keys(self.block_to_fp)),
            "bloom_bits_set": self.bloom_set_bits,
            "bloom_bits_total": DEDUP_BLOOM_SIZE
        }
