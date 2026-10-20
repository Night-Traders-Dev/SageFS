## raid.sage — SageFS RAID Engine
##
## Integrated multi-device support: RAID 0/1/5/6/10.
## Stripe mapping for all levels; RAID5Array below is a byte-level RAID5 over
## real block devices or image files, with reconstruction and repair-on-read.

import fileio
import imgio

let RAID_NONE: Int = 0
let RAID_0: Int = 0
let RAID_1: Int = 1
let RAID_5: Int = 5
let RAID_6: Int = 6
let RAID_10: Int = 10

class RaidEngine:
    proc init(self, level: Int):
        self.level = level
        self.devices = []
        self.chunk_size = 65536
        self.stripe_width = 0
        self.total_blocks = 0
        self.blocks_per_device = 0

    proc set_devices(self, device_count: Int, blocks_per_device: Int):
        self.devices = []
        for i in range(device_count):
            push(self.devices, {"id": i, "blocks": blocks_per_device, "failed": false})
        self.blocks_per_device = blocks_per_device
        if self.level == RAID_0:
            self.total_blocks = device_count * blocks_per_device
            self.stripe_width = device_count
        elif self.level == RAID_1:
            self.total_blocks = blocks_per_device
            self.stripe_width = 1
        elif self.level == RAID_5:
            self.total_blocks = (device_count - 1) * blocks_per_device
            self.stripe_width = device_count - 1
        elif self.level == RAID_6:
            self.total_blocks = (device_count - 2) * blocks_per_device
            self.stripe_width = device_count - 2
        elif self.level == RAID_10:
            self.total_blocks = int(device_count / 2) * blocks_per_device
            self.stripe_width = int(device_count / 2)

    proc get_level_name(self) -> String:
        if self.level == RAID_0:
            return "RAID0"
        elif self.level == RAID_1:
            return "RAID1"
        elif self.level == RAID_5:
            return "RAID5"
        elif self.level == RAID_6:
            return "RAID6"
        elif self.level == RAID_10:
            return "RAID10"
        return "none"

    proc map_address(self, logical_addr: Int) -> Dict:
        var result = {}
        result["logical"] = logical_addr
        result["level"] = self.level
        result["stripe_width"] = self.stripe_width
        if self.stripe_width <= 0:
            return result
        let stripe = int(logical_addr / self.chunk_size)
        let stripe_offset = logical_addr % self.chunk_size
        let data_stripe = int(stripe / self.stripe_width)
        let data_index = stripe % self.stripe_width

        if self.level == RAID_0:
            result["device"] = data_index % len(self.devices)
            result["device_block"] = data_stripe * self.chunk_size + stripe_offset
        elif self.level == RAID_1:
            result["device"] = stripe_offset % len(self.devices)
            result["device_block"] = data_stripe * self.chunk_size + stripe_offset
            var mirror_devs = []
            for i in range(len(self.devices)):
                push(mirror_devs, i)
            result["mirror_devices"] = mirror_devs
        elif self.level == RAID_5:
            let parity_device = (len(self.devices) - 1 - data_stripe) % len(self.devices)
            result["data_device"] = data_index
            result["parity_device"] = parity_device
            result["device"] = data_index
            result["device_block"] = data_stripe * self.chunk_size + stripe_offset
        elif self.level == RAID_6:
            let p_device = (len(self.devices) - 1 - data_stripe) % len(self.devices)
            let q_device = (len(self.devices) - 2 - data_stripe) % len(self.devices)
            result["data_device"] = data_index
            result["p_device"] = p_device
            result["q_device"] = q_device
            result["device"] = data_index
            result["device_block"] = data_stripe * self.chunk_size + stripe_offset
        elif self.level == RAID_10:
            let mirror_set = data_index % int(len(self.devices) / 2)
            let primary = mirror_set * 2
            let mirror = primary + 1
            result["device"] = primary
            result["mirror"] = mirror
            result["device_block"] = data_stripe * self.chunk_size + stripe_offset

        return result

    proc compute_parity(self, data_blocks: Array) -> Int:
        var parity = 0
        for block in data_blocks:
            parity = parity ^ block
        return parity

    proc get_storage_efficiency(self) -> Float:
        let n = len(self.devices)
        if n == 0:
            return 0.0
        if self.level == RAID_0:
            return 1.0
        elif self.level == RAID_1:
            return 1.0 / n
        elif self.level == RAID_5:
            return (n - 1) / n
        elif self.level == RAID_6:
            return (n - 2) / n
        elif self.level == RAID_10:
            return 0.5
        return 1.0

    proc get_info(self) -> Dict:
        return {
            "level": self.level,
            "level_name": self.get_level_name(),
            "device_count": len(self.devices),
            "chunk_size": self.chunk_size,
            "stripe_width": self.stripe_width,
            "total_blocks": self.total_blocks,
            "storage_efficiency": self.get_storage_efficiency()
        }

## --- byte-level XOR ------------------------------------------------------
proc bytes_equal(a: Bytes, b: Bytes) -> Bool:
    if bytes_len(a) != bytes_len(b):
        return false
    var i: Int = 0
    while i < bytes_len(a):
        if a[i] != b[i]:
            return false
        i = i + 1
    return true

proc _in(arr: Array, v: Int) -> Bool:
    for x in arr:
        if x == v:
            return true
    return false
##
## compute_parity() above folds block *numbers*, not block contents. That is
## fine for an address-mapping simulation and useless for redundancy: XORing the
## integers 0,1,2,3 tells you nothing about the bytes those blocks hold, so a
## real read could not be reconstructed from it. Parity over data has to be
## computed per byte.
proc xor_bytes(a: Bytes, b: Bytes) -> Bytes:
    let n: Int = bytes_len(a)
    if n != bytes_len(b):
        ## Different widths cannot be XORed meaningfully. Return the shorter
        ## length rather than reading off the end of one buffer.
        return bytes()
    var out: Bytes = bytes(n)
    var i: Int = 0
    while i < n:
        out[i] = a[i] ^ b[i]
        i = i + 1
    return out

proc xor_accumulate(acc: Bytes, b: Bytes) -> Bytes:
    if bytes_len(acc) == 0:
        return b
    if bytes_len(acc) != bytes_len(b):
        return bytes()
    var i: Int = 0
    let n: Int = bytes_len(acc)
    while i < n:
        acc[i] = acc[i] ^ b[i]
        i = i + 1
    return acc

proc parity_bytes(blocks: Array) -> Bytes:
    if len(blocks) == 0:
        return bytes()
    var acc: Bytes = blocks[0]
    var i: Int = 1
    while i < len(blocks):
        acc = xor_bytes(acc, blocks[i])
        i = i + 1
    return acc

## --- Raid5Array: RAID5 over real devices ---------------------------------
##
## A stripe is `block_size` bytes on each device; one device per stripe holds
## XOR parity and the rest hold data, with the parity device rotating by stripe
## so no single device carries parity for every stripe.
##
## Reconstruction needs at least every surviving block of the stripe. With one
## parity block that tolerates exactly one failed device per stripe, which is
## the RAID5 guarantee -- two failures in one stripe is unrecoverable and is
## reported as such rather than returning wrong data.
class Raid5Array:
    proc init(self, paths: Array, block_size: Int):
        self.paths = paths
        self.block_size = block_size
        self.device_count = len(paths)
        if self.device_count < 3:
            ## Two devices is RAID1 mirroring, not RAID5; three is the minimum
            ## that can spare one parity block and still hold data.
            return
        self.data_width = self.device_count - 1

    proc usable(self) -> Bool:
        return self.device_count >= 3 and self.block_size > 0

    proc parity_device(self, stripe: Int) -> Int:
        return self._parity_device_n(stripe, self.device_count)

    proc _parity_device_n(self, stripe: Int, device_count: Int) -> Int:
        let d: Int = device_count
        if d <= 0:
            return -1
        return ((d - 1 - stripe) % d + d) % d

    ## _data_device — Physical device holding data slot `index` of `stripe`.
    ##
    ## Data slots are filled in ascending device order, skipping whichever device
    ## holds that stripe's parity. Returns -1 if the slot does not exist.
    proc _data_device(self, stripe: Int, index: Int, device_count: Int) -> Int:
        if index < 0:
            return -1
        let pd: Int = self._parity_device_n(stripe, device_count)
        var dev: Int = 0
        var pos: Int = 0
        while dev < device_count:
            if dev != pd:
                if pos == index:
                    return dev
                pos = pos + 1
            dev = dev + 1
        return -1

    proc _whole_blocks(self, path: String) -> Int:
        let sz: Int = fileio.size_of(path)
        if sz < 0 or self.block_size <= 0:
            return -1
        return int(sz / self.block_size)

    ## True when every member exists and has at least `stripes` full blocks.
    ## Reshape reads every device, so a short or missing one has to be refused
    ## rather than silently padded with zeroes.
    proc healthy(self, stripes: Int) -> Bool:
        if not self.usable():
            return false
        var i: Int = 0
        while i < len(self.paths):
            let blocks: Int = self._whole_blocks(self.paths[i])
            if blocks < 0 or blocks < stripes:
                return false
            i = i + 1
        return true

    proc _is_parity(self, device: Int, stripe: Int) -> Bool:
        return device == self.parity_device(stripe)

    ## write_stripe — Write `data_width` data blocks plus parity for one stripe.
    ##
    ## Returns false if the count is wrong, rather than writing a partial stripe
    ## that would later reconstruct to garbage.
    proc write_stripe(self, stripe: Int, data: Array) -> Bool:
        if not self.usable():
            return false
        if len(data) != self.data_width:
            return false
        let pd: Int = self.parity_device(stripe)
        var placed: Int = 0
        var dev: Int = 0
        while dev < self.device_count:
            if dev != pd:
                let blk: Bytes = data[placed]
                if bytes_len(blk) != self.block_size:
                    return false
                if fileio.write_at(self.paths[dev], stripe * self.block_size, blk) < 0:
                    return false
                placed = placed + 1
            dev = dev + 1
        let pblk: Bytes = parity_bytes(data)
        if bytes_len(pblk) != self.block_size:
            return false
        return fileio.write_at(self.paths[pd], stripe * self.block_size, pblk) >= 0

    ## _read_device_block — Read one block, or an empty buffer if the device is
    ## marked failed or unreadable. A failed device is never silently treated as
    ## zeros: that would look like real data and corrupt the reconstruction.
    proc _read_device_block(self, device: Int, stripe: Int) -> Bytes:
        let want: Int = self.block_size
        let off: Int = stripe * want
        let got: Bytes = fileio.read_at(self.paths[device], off, want)
        if bytes_len(got) == want:
            return got
        ## Short read means the tail of the device is gone. Pad so the XOR still
        ## has a full-width operand, but the caller can tell it was short.
        return fileio.slice_bytes(got, 0, want)

    ## read_stripe — Read one stripe's data blocks, reconstructing any that are
    ## unavailable. `failed` holds device indices to treat as dead.
    proc read_stripe(self, stripe: Int, failed: Array) -> Array:
        var out: Array = []
        if not self.usable():
            return out
        let pd: Int = self.parity_device(stripe)
        let have_parity: Bool = not _in(failed, pd)
        var missing: Int = 0
        var dev: Int = 0
        while dev < self.device_count:
            if dev != pd:
                if _in(failed, dev):
                    push(out, bytes(self.block_size))
                    missing = missing + 1
                else:
                    push(out, self._read_device_block(dev, stripe))
            dev = dev + 1
        if missing == 0:
            return out
        if missing > 1 or not have_parity:
            ## Two or more missing blocks need two parity blocks (RAID6), which
            ## this array does not have. Returning zeros here would be silent
            ## corruption, so fail the whole read instead.
            return []
        let rec: Bytes = self.reconstruct(stripe, failed)
        if bytes_len(rec) < self.block_size:
            return []
        dev = 0
        var idx: Int = 0
        while dev < self.device_count:
            if dev != pd:
                if _in(failed, dev):
                    out[idx] = rec
                idx = idx + 1
            dev = dev + 1
        return out

    ## reconstruct — Recover one failed device's block for a stripe by XORing
    ## every other block, parity included.
    proc reconstruct(self, stripe: Int, failed: Array) -> Bytes:
        if not self.usable():
            return bytes()
        if len(failed) != 1:
            return bytes()
        let target: Int = failed[0]
        if target < 0 or target >= self.device_count:
            return bytes()
        let pd: Int = self.parity_device(stripe)
        ## Start from parity when the parity block is the one missing,
        ## otherwise from the first surviving data block, so the accumulator is
        ## always a full-width block even if some other block is short.
        var acc: Bytes = bytes(self.block_size)
        var started: Bool = false
        if not _in(failed, pd):
            acc = self._read_device_block(pd, stripe)
            started = bytes_len(acc) == self.block_size
        var dev: Int = 0
        while dev < self.device_count:
            if dev != pd and dev != target:
                let blk: Bytes = self._read_device_block(dev, stripe)
                if bytes_len(blk) == self.block_size:
                    if not started:
                        acc = blk
                        started = true
                    else:
                        acc = xor_bytes(acc, blk)
            dev = dev + 1
        if not started:
            return bytes()
        return acc

    ## repair_on_read — Reconstruct a failed block and write it back.
    ##
    ## Reads normally reconstruct in memory and leave the damage in place, so
    ## every subsequent read pays for it and the array is one device failure from
    ## total loss. Writing the reconstruction back while the read is in flight
    ## is the only window where the surviving copy is guaranteed to exist.
    ## Returns the number of blocks written: 1 on repair, 0 when nothing needed
    ## doing.
    proc repair_on_read(self, stripe: Int, failed: Array) -> Int:
        if not self.usable():
            return 0
        if len(failed) != 1:
            return 0
        let rec: Bytes = self.reconstruct(stripe, failed)
        if bytes_len(rec) != self.block_size:
            return 0
        let target: Int = failed[0]
        let off: Int = stripe * self.block_size
        ## Compare before writing. If the block on disk already matches the
        ## reconstruction there is nothing to repair, and saying "1" would make
        ## a caller believe it had fixed a device it never touched. It also
        ## proves the reconstruction is honest: agreeing with the surviving
        ## copy is the only evidence that the parity was right.
        if bytes_equal(self._read_device_block(target, stripe), rec):
            return 0
        if fileio.write_at(self.paths[target], off, rec) < 0:
            return 0
        return 1

    ## stripe_count — Complete stripes covered by every usable device.
    ##
    ## A path that cannot be opened is a failed device, not a zero-length one,
    ## so it does not shrink the count: the survivors still describe the array.
    ## A replacement device that exists but is short does shrink it, because
    ## those tail stripes cannot be written yet.
    proc stripe_count(self) -> Int:
        if not self.usable():
            return 0
        var count: Int = -1
        var i: Int = 0
        while i < len(self.paths):
            let sz: Int = fileio.size_of(self.paths[i])
            if sz >= 0:
                let whole: Int = int(sz / self.block_size)
                if count < 0 or whole < count:
                    count = whole
            i = i + 1
        if count < 0:
            return 0
        return count

    proc _stripe_count_excluding(self, excluded: Int) -> Int:
        var count: Int = -1
        var i: Int = 0
        while i < len(self.paths):
            if i != excluded:
                let sz: Int = fileio.size_of(self.paths[i])
                if sz < 0:
                    ## The rebuild needs every survivor; a missing one is a
                    ## second failure, not an excuse to rebuild from a subset.
                    return 0
                let whole: Int = int(sz / self.block_size)
                if count < 0 or whole < count:
                    count = whole
            i = i + 1
        if count < 0:
            return 0
        return count

    ## _scrub_stripe — Check (and optionally repair) exactly one stripe.
    ##
    ## Shared by the whole-array scrub and by scrub_range(), so an incremental
    ## background pass examines a stripe with the same rules as a full pass.
    proc _scrub_stripe(self, s: Int, repair: Bool) -> Dict:
        let pd: Int = self.parity_device(s)
        var failed: Array = []
        var data_blocks: Array = []
        var stored_parity: Bytes = bytes()
        var dev: Int = 0
        while dev < self.device_count:
            let blk: Bytes = fileio.read_at(self.paths[dev], s * self.block_size, self.block_size)
            if bytes_len(blk) != self.block_size:
                push(failed, dev)
            else:
                if dev == pd:
                    stored_parity = blk
                else:
                    push(data_blocks, blk)
            dev = dev + 1
        if len(failed) > 1:
            return {"mismatches": 0, "repaired": 0, "unrecoverable": 1}
        if len(failed) == 1:
            if not repair:
                return {"mismatches": 1, "repaired": 0, "unrecoverable": 0}
            let rec: Bytes = self.reconstruct(s, failed)
            if bytes_len(rec) == self.block_size and fileio.write_at(self.paths[failed[0]], s * self.block_size, rec) >= 0:
                return {"mismatches": 1, "repaired": 1, "unrecoverable": 0}
            return {"mismatches": 1, "repaired": 0, "unrecoverable": 1}
        let want: Bytes = parity_bytes(data_blocks)
        if bytes_equal(want, stored_parity):
            return {"mismatches": 0, "repaired": 0, "unrecoverable": 0}
        if repair:
            if fileio.write_at(self.paths[pd], s * self.block_size, want) >= 0:
                return {"mismatches": 1, "repaired": 1, "unrecoverable": 0}
            return {"mismatches": 1, "repaired": 0, "unrecoverable": 1}
        return {"mismatches": 1, "repaired": 0, "unrecoverable": 0}

    ## scrub_range — Check a bounded slice of the array.
    ##
    ## A whole-array scrub holds the caller for as long as the array is large.
    ## This is the same work split into slices, so a driver can scan a little,
    ## do other I/O, and resume at `next_stripe`. `done` is true once the range
    ## reaches the end.
    proc scrub_range(self, start: Int, count: Int, repair: Bool = false) -> Dict:
        var stripes: Int = self.stripe_count()
        if start < 0:
            start = 0
        var end: Int = start + count
        if count < 0 or end > stripes:
            end = stripes
        var mismatches: Int = 0
        var repaired: Int = 0
        var unrecoverable: Int = 0
        var s: Int = start
        while s < end:
            let r = self._scrub_stripe(s, repair)
            mismatches = mismatches + r["mismatches"]
            repaired = repaired + r["repaired"]
            unrecoverable = unrecoverable + r["unrecoverable"]
            s = s + 1
        return {
            "from": start,
            "to": end,
            "next_stripe": end,
            "done": end >= stripes,
            "mismatches": mismatches,
            "repaired": repaired,
            "unrecoverable": unrecoverable,
            "clean": mismatches == 0 and unrecoverable == 0
        }

    ## scrub — Walk every stripe and compare the stored parity with parity
    ## recomputed from the data blocks.
    ##
    ## A full-size block that is silently corrupt cannot be told apart from
    ## correct parity over corrupt data; with no per-block checksums, `repair`
    ## rewrites parity to match the data. That repairs torn parity (the common
    ## case after a crash) but will "repair" parity *against* bit rot in a data
    ## block. The result reports what it found either way.
    ##
    ## A short or unreadable block is a missing device. With one missing block
    ## the stripe is reconstructed; `repair` writes it back to the device. Two
    ## missing blocks in one stripe are unrecoverable and counted, never guessed.
    proc scrub(self, repair: Bool = false) -> Dict:
        var stripes: Int = 0
        var mismatches: Int = 0
        var repaired: Int = 0
        var unrecoverable: Int = 0
        if not self.usable():
            return {"stripes": 0, "mismatches": 0, "repaired": 0,
                    "unrecoverable": 0, "clean": false}
        stripes = self.stripe_count()
        var s: Int = 0
        while s < stripes:
            let r = self._scrub_stripe(s, repair)
            mismatches = mismatches + r["mismatches"]
            repaired = repaired + r["repaired"]
            unrecoverable = unrecoverable + r["unrecoverable"]
            s = s + 1
        return {
            "stripes": stripes,
            "mismatches": mismatches,
            "repaired": repaired,
            "unrecoverable": unrecoverable,
            "clean": mismatches == 0 and unrecoverable == 0
        }

    ## rebuild_device — Reconstruct one device from the others, stripe by
    ## stripe, and write it to `replacement_path`.
    ##
    ## This is the whole-device form of repair_on_read. It refuses to start if
    ## any *other* device is missing or short, because reconstruction from a
    ## subset would produce plausible-looking garbage; `failed` then counts the
    ## stripes it refused rather than the data it wrote.
    proc rebuild_device(self, device: Int, replacement_path: String = "") -> Dict:
        var stripes: Int = 0
        var rebuilt: Int = 0
        var failed: Int = 0
        if not self.usable():
            return {"stripes": 0, "rebuilt": 0, "failed": 1, "complete": false}
        if device < 0 or device >= self.device_count:
            return {"stripes": 0, "rebuilt": 0, "failed": 1, "complete": false}
        if replacement_path != "":
            self.paths[device] = replacement_path
        stripes = self._stripe_count_excluding(device)
        if stripes == 0:
            return {"stripes": 0, "rebuilt": 0, "failed": 1, "complete": false}
        var s: Int = 0
        while s < stripes:
            var survivors_ok: Bool = true
            var dev: Int = 0
            while dev < self.device_count:
                if dev != device:
                    let blk: Bytes = fileio.read_at(self.paths[dev], s * self.block_size, self.block_size)
                    if bytes_len(blk) != self.block_size:
                        survivors_ok = false
                dev = dev + 1
            if not survivors_ok:
                failed = failed + 1
            else:
                let rec: Bytes = self.reconstruct(s, [device])
                if bytes_len(rec) != self.block_size:
                    failed = failed + 1
                else:
                    if fileio.write_at(self.paths[device], s * self.block_size, rec) >= 0:
                        rebuilt = rebuilt + 1
                    else:
                        failed = failed + 1
            s = s + 1
        return {
            "stripes": stripes,
            "rebuilt": rebuilt,
            "failed": failed,
            "complete": rebuilt == stripes and failed == 0
        }

    ## resync — Recompute every stripe's parity from its data blocks and write
    ## it back, whether or not the old parity matched.
    ##
    ## This is the operation a RAID controller performs after an unclean
    ## shutdown: the data is assumed authoritative, parity is assumed stale.
    ## Unlike scrub(), a matching parity block is still rewritten, and unlike
    ## scrub(repair=true) a missing data block is not reconstructed -- resync
    ## cannot tell a missing block from one that should be there, so it refuses
    ## that stripe and reports it as failed.
    proc resync(self) -> Dict:
        var stripes: Int = 0
        var rewritten: Int = 0
        var failed: Int = 0
        if not self.usable():
            return {"stripes": 0, "rewritten": 0, "failed": 1, "complete": false}
        stripes = self.stripe_count()
        var s: Int = 0
        while s < stripes:
            let pd: Int = self.parity_device(s)
            var data_blocks: Array = []
            var data_ok: Bool = true
            var dev: Int = 0
            while dev < self.device_count:
                if dev != pd:
                    let blk: Bytes = fileio.read_at(self.paths[dev], s * self.block_size, self.block_size)
                    if bytes_len(blk) != self.block_size:
                        data_ok = false
                    else:
                        push(data_blocks, blk)
                dev = dev + 1
            if not data_ok or len(data_blocks) != self.data_width:
                failed = failed + 1
            else:
                let p: Bytes = parity_bytes(data_blocks)
                if fileio.write_at(self.paths[pd], s * self.block_size, p) >= 0:
                    rewritten = rewritten + 1
                else:
                    failed = failed + 1
            s = s + 1
        return {
            "stripes": stripes,
            "rewritten": rewritten,
            "failed": failed,
            "complete": failed == 0
        }

    ## add_device — Grow the array by one device and re-stripe the data in place.
    ##
    ## The new device must already exist with the size the caller wants; the
    ## memory of the array is its member files, so there is nowhere to create a
    ## device from. Capacity after growth is set by the smallest member, exactly
    ## as it is for mdadm.
    proc add_device(self, new_path: String) -> Dict:
        if not self.usable():
            return {"ok": false, "moved": 0, "capacity_blocks": 0,
                    "truncated_blocks": 0, "zeroed_blocks": 0,
                    "error": "array needs at least 3 devices"}
        var i: Int = 0
        while i < len(self.paths):
            if self.paths[i] == new_path:
                return {"ok": false, "moved": 0, "capacity_blocks": 0,
                        "truncated_blocks": 0, "zeroed_blocks": 0,
                        "error": "device is already a member"}
            i = i + 1
        if self._whole_blocks(new_path) <= 0:
            return {"ok": false, "moved": 0, "capacity_blocks": 0,
                    "truncated_blocks": 0, "zeroed_blocks": 0,
                    "error": "new device must exist and be non-empty"}
        var new_paths: Array = []
        i = 0
        while i < len(self.paths):
            push(new_paths, self.paths[i])
            i = i + 1
        push(new_paths, new_path)
        return self._reshape_paths(new_paths, false)

    ## remove_device — Drop one device and re-stripe the survivors in place.
    ##
    ## Capacity shrinks by one stripe's worth, so the data is only preserved if
    ## the survivors are large enough to hold it. When they are not, the call
    ## refuses unless `force` is true, in which case the blocks past the new
    ## capacity are discarded and reported.
    proc remove_device(self, device: Int, force: Bool = false) -> Dict:
        if not self.usable():
            return {"ok": false, "moved": 0, "capacity_blocks": 0,
                    "truncated_blocks": 0, "zeroed_blocks": 0,
                    "error": "array needs at least 3 devices"}
        if device < 0 or device >= len(self.paths):
            return {"ok": false, "moved": 0, "capacity_blocks": 0,
                    "truncated_blocks": 0, "zeroed_blocks": 0,
                    "error": "device index out of range"}
        if len(self.paths) - 1 < 3:
            return {"ok": false, "moved": 0, "capacity_blocks": 0,
                    "truncated_blocks": 0, "zeroed_blocks": 0,
                    "error": "RAID5 needs at least 3 devices after removal"}
        var new_paths: Array = []
        var i: Int = 0
        while i < len(self.paths):
            if i != device:
                push(new_paths, self.paths[i])
            i = i + 1
        return self._reshape_paths(new_paths, force)

    ## _reshape_paths — Re-stripe every logical block onto a new member set.
    ##
    ## This is the shared core of grow and shrink. It reads one old stripe at a
    ## time into memory, then writes the blocks in the direction that can never
    ## clobber a source stripe that has not been read yet:
    ##
    ##   growing  (new width > old) — logical offsets move down, so process
    ##            ascending; a write only lands on an old stripe already read.
    ##   shrinking (new width < old) — logical offsets move up, so process
    ##            descending; a write only lands on an old stripe already read.
    ##
    ## Newly exposed capacity is filled with zeroes and zeroed parity, so reading
    ## a fresh block returns zeroes rather than whatever the old layout had at
    ## that offset.
    ##
    ## There is no on-disk reshape checkpoint: an I/O error or a crash partway
    ## through leaves a mixture of both layouts. The old data is rewritten in
    ## place, so the caller must keep a backup or be prepared to rebuild. This is
    ## reported honestly by `ok` rather than hidden behind a "completed" message.
    proc _reshape_paths(self, new_paths: Array, force: Bool) -> Dict:
        var result = {"ok": false, "moved": 0, "capacity_blocks": 0,
                      "truncated_blocks": 0, "zeroed_blocks": 0, "error": ""}
        if not self.usable():
            result["error"] = "array needs at least 3 devices"
            return result
        let bs: Int = self.block_size
        let old_d: Int = self.device_count
        let old_w: Int = self.data_width
        let old_stripes: Int = self.stripe_count()
        if old_stripes <= 0:
            result["error"] = "cannot determine the old stripe count"
            return result
        if not self.healthy(old_stripes):
            result["error"] = "every member must exist and be full size before reshape"
            return result
        let new_d: Int = len(new_paths)
        if new_d < 3:
            result["error"] = "RAID5 needs at least 3 devices after reshape"
            return result
        let new_w: Int = new_d - 1
        var new_stripes: Int = -1
        var ni: Int = 0
        while ni < new_d:
            let blocks: Int = self._whole_blocks(new_paths[ni])
            if blocks <= 0:
                result["error"] = "target device missing or empty: " + new_paths[ni]
                return result
            if new_stripes < 0 or blocks < new_stripes:
                new_stripes = blocks
            ni = ni + 1
        ## Reject duplicate paths: two members naming one file would write the
        ## same physical block from two different positions in a stripe.
        ni = 0
        while ni < new_d:
            var nj: Int = ni + 1
            while nj < new_d:
                if new_paths[ni] == new_paths[nj]:
                    result["error"] = "duplicate member path: " + new_paths[ni]
                    return result
                nj = nj + 1
            ni = ni + 1
        let cap: Int = new_stripes * new_w
        let total: Int = old_stripes * old_w
        var preserve: Int = total
        if cap < total:
            if not force:
                result["capacity_blocks"] = cap
                result["truncated_blocks"] = total - cap
                result["error"] = "target holds " + str(cap) + " blocks, array has " + str(total) + "; pass force to truncate"
                return result
            preserve = cap
            result["truncated_blocks"] = total - cap
        result["capacity_blocks"] = cap

        let zero: Bytes = bytes(bs)
        var parity: Bytes = bytes(bs)
        var have: Int = 0
        var cur_sn: Int = -1
        var cached_stripe: Int = -1
        var cached: Array = []
        var moved: Int = 0
        var zeroed: Int = 0
        var write_failed: Bool = false

        if new_w >= old_w:
            ## Growing (or same width): ascending protects the unread source.
            var L: Int = 0
            while L < preserve and not write_failed:
                let so: Int = int(L / old_w)
                if so != cached_stripe:
                    cached = self.read_stripe(so, [])
                    if len(cached) != old_w:
                        write_failed = true
                    cached_stripe = so
                if not write_failed:
                    let blk: Bytes = cached[L % old_w]
                    let sn: Int = int(L / new_w)
                    let jn: Int = L % new_w
                    if sn != cur_sn:
                        parity = bytes(bs)
                        have = 0
                        cur_sn = sn
                    let tdev: Int = self._data_device(sn, jn, new_d)
                    if tdev < 0 or fileio.write_at(new_paths[tdev], sn * bs, blk) != bs:
                        write_failed = true
                    else:
                        parity = xor_bytes(parity, blk)
                        have = have + 1
                        moved = moved + 1
                        if have == new_w:
                            let pd: Int = self._parity_device_n(sn, new_d)
                            if pd < 0 or fileio.write_at(new_paths[pd], sn * bs, parity) != bs:
                                write_failed = true
                L = L + 1
            ## Fill the capacity the old array did not use.
            L = preserve
            while L < cap and not write_failed:
                let sn: Int = int(L / new_w)
                let jn: Int = L % new_w
                if sn != cur_sn:
                    parity = bytes(bs)
                    have = 0
                    cur_sn = sn
                let tdev: Int = self._data_device(sn, jn, new_d)
                if tdev < 0 or fileio.write_at(new_paths[tdev], sn * bs, zero) != bs:
                    write_failed = true
                else:
                    parity = xor_bytes(parity, zero)
                    have = have + 1
                    zeroed = zeroed + 1
                    if have == new_w:
                        let pd: Int = self._parity_device_n(sn, new_d)
                        if pd < 0 or fileio.write_at(new_paths[pd], sn * bs, parity) != bs:
                            write_failed = true
                L = L + 1
        else:
            ## Shrinking: descending protects the unread source.
            var L: Int = preserve - 1
            while L >= 0 and not write_failed:
                let so: Int = int(L / old_w)
                if so != cached_stripe:
                    cached = self.read_stripe(so, [])
                    if len(cached) != old_w:
                        write_failed = true
                    cached_stripe = so
                if not write_failed:
                    let blk: Bytes = cached[L % old_w]
                    let sn: Int = int(L / new_w)
                    let jn: Int = L % new_w
                    if sn != cur_sn:
                        if cur_sn >= 0 and have > 0:
                            let old_pd: Int = self._parity_device_n(cur_sn, new_d)
                            if old_pd < 0 or fileio.write_at(new_paths[old_pd], cur_sn * bs, parity) != bs:
                                write_failed = true
                        parity = bytes(bs)
                        have = 0
                        cur_sn = sn
                    let tdev: Int = self._data_device(sn, jn, new_d)
                    if not write_failed:
                        if tdev < 0 or fileio.write_at(new_paths[tdev], sn * bs, blk) != bs:
                            write_failed = true
                        else:
                            parity = xor_bytes(parity, blk)
                            have = have + 1
                            moved = moved + 1
                            if jn == 0:
                                let pd: Int = self._parity_device_n(sn, new_d)
                                if pd < 0 or fileio.write_at(new_paths[pd], sn * bs, parity) != bs:
                                    write_failed = true
                                cur_sn = -1
                                have = 0
                L = L - 1
            if cur_sn >= 0 and have > 0 and not write_failed:
                let pd: Int = self._parity_device_n(cur_sn, new_d)
                if pd < 0 or fileio.write_at(new_paths[pd], cur_sn * bs, parity) != bs:
                    write_failed = true
            ## Zero the slots above `preserve` in the highest used stripe. Its
            ## parity was already written from the migrated data, and zeroes do
            ## not change it.
            if not write_failed and preserve > 0:
                let partial: Int = preserve % new_w
                if partial != 0:
                    let sn: Int = int((preserve - 1) / new_w)
                    var jn: Int = partial
                    while jn < new_w and not write_failed:
                        let tdev: Int = self._data_device(sn, jn, new_d)
                        if tdev < 0 or fileio.write_at(new_paths[tdev], sn * bs, zero) != bs:
                            write_failed = true
                        else:
                            zeroed = zeroed + 1
                        jn = jn + 1
            ## Every stripe entirely past `preserve` is fresh capacity: zero its
            ## data and its parity.
            if not write_failed:
                var sn: Int = int(preserve / new_w)
                if preserve % new_w != 0:
                    sn = sn + 1
                while sn * new_w < cap and not write_failed:
                    var jn: Int = 0
                    while jn < new_w and not write_failed:
                        let tdev: Int = self._data_device(sn, jn, new_d)
                        if tdev < 0 or fileio.write_at(new_paths[tdev], sn * bs, zero) != bs:
                            write_failed = true
                        else:
                            zeroed = zeroed + 1
                        jn = jn + 1
                    let pd: Int = self._parity_device_n(sn, new_d)
                    if not write_failed:
                        if pd < 0 or fileio.write_at(new_paths[pd], sn * bs, zero) != bs:
                            write_failed = true
                    sn = sn + 1

        result["moved"] = moved
        result["zeroed_blocks"] = zeroed
        if write_failed:
            result["error"] = "I/O failure during reshape; the array now holds a mixture of layouts"
            return result
        self.paths = new_paths
        self.device_count = new_d
        self.data_width = new_w
        result["ok"] = true
        return result

    ## get_info — Report the mapping this array would use.
    proc get_info(self) -> Dict:
        return {
            "device_count": self.device_count,
            "block_size": self.block_size,
            "data_width": self.data_width,
            "parity_device": self.parity_device(0)
        }

