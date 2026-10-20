## test_raid.sage — RAID5 stripe layout, byte parity, reconstruction, repair.

import raid
import fileio
import sys

var TESTS_RUN: Int = 0
var TESTS_PASSED: Int = 0

proc check(name: String, got, expected):
    TESTS_RUN = TESTS_RUN + 1
    if got == expected:
        TESTS_PASSED = TESTS_PASSED + 1
        print("    PASS  " + name)
    else:
        print("    FAIL  " + name + "  got=" + str(got) + " expected=" + str(expected))

proc check_bool(name: String, cond: Bool):
    check(name, cond, true)

proc bytes_equal(a: Bytes, b: Bytes) -> Bool:
    if bytes_len(a) != bytes_len(b):
        return false
    var i: Int = 0
    while i < bytes_len(a):
        if a[i] != b[i]:
            return false
        i = i + 1
    return true

proc pattern(tag: Int, n: Int) -> Bytes:
    let b: Bytes = bytes(n)
    var i: Int = 0
    while i < n:
        b[i] = (tag * 37 + i * 11) & 0xFF
        i = i + 1
    return b

## --- byte-level XOR ------------------------------------------------------

proc test_xor_bytes():
    let a: Bytes = pattern(1, 16)
    let b: Bytes = pattern(2, 16)
    let x: Bytes = raid.xor_bytes(a, b)
    check("xor length preserved", bytes_len(x), 16)
    var i: Int = 0
    var ok: Bool = true
    while i < 16:
        if x[i] != (a[i] ^ b[i]):
            ok = false
        i = i + 1
    check_bool("xor is bytewise", ok)
    ## XOR is its own inverse -- the whole basis of reconstruction.
    check_bool("xor is an involution", bytes_equal(raid.xor_bytes(x, b), a))
    check_bool("xor of a block with itself is zero",
               bytes_equal(raid.xor_bytes(a, a), bytes(16)))

proc test_xor_width_mismatch():
    ## Different-width blocks cannot be XORed. Truncating to the shorter one
    ## would silently drop bytes, so this returns empty instead.
    check("mismatched widths yield empty", bytes_len(raid.xor_bytes(bytes(8), bytes(16))), 0)

proc test_parity_bytes():
    ## Parity over three blocks must equal the XOR of any two, which is exactly
    ## what lets a missing block be rebuilt from the survivors.
    let a: Bytes = pattern(1, 12)
    let b: Bytes = pattern(2, 12)
    let c: Bytes = pattern(3, 12)
    let p: Bytes = raid.parity_bytes([a, b, c])
    check("parity length", bytes_len(p), 12)
    let ab: Bytes = raid.xor_bytes(a, b)
    check_bool("parity recovers third block", bytes_equal(raid.xor_bytes(p, ab), c))
    check_bool("parity order does not matter", bytes_equal(raid.parity_bytes([c, a, b]), p))
    check("parity of nothing is empty", bytes_len(raid.parity_bytes([])), 0)

## --- stripe layout -------------------------------------------------------

proc make_array(n: Int, block_size: Int) -> raid.Raid5Array:
    var paths: Array = []
    var i: Int = 0
    while i < n:
        let p: String = "/tmp/sagefs_raid_test_" + str(i) + ".img"
        ## os here is the bare-metal library, which has no exists/remove.
        sys.exec("rm -f " + p)
        fileio.write_at(p, 0, bytes(block_size))
        push(paths, p)
        i = i + 1
    return raid.Raid5Array(paths, block_size)

proc test_parity_device_rotation():
    let r = make_array(4, 8)
    check_bool("4 devices usable", r.usable())
    check("data width is N-1", r.data_width, 3)
    ## The parity device must rotate: if it stayed put, one device would carry
    ## parity for every stripe and lose a quarter of its capacity to redundancy.
    var seen: Array = []
    var s: Int = 0
    var distinct: Int = 0
    while s < 4:
        let p: Int = r.parity_device(s)
        if not _seen_before(seen, p):
            distinct = distinct + 1
        push(seen, p)
        s = s + 1
    check("parity rotates across 4 stripes", distinct, 4)

proc _seen_before(arr: Array, v: Int) -> Bool:
    for x in arr:
        if x == v:
            return true
    return false

proc test_too_few_devices():
    ## Three is the minimum for RAID5: two would be mirroring.
    check_bool("2 devices rejected", not raid.Raid5Array(["/tmp/x", "/tmp/y"], 8).usable())

## --- write, read, reconstruct, repair -----------------------------------

proc test_stripe_roundtrip():
    let r = make_array(3, 32)
    let d0: Bytes = pattern(1, 32)
    let d1: Bytes = pattern(2, 32)
    check_bool("write_stripe succeeds", r.write_stripe(0, [d0, d1]))
    let got: Array = r.read_stripe(0, [])
    check("read returns data width", len(got), 2)
    if len(got) == 2:
        check_bool("data block 0 intact", bytes_equal(got[0], d0))
        check_bool("data block 1 intact", bytes_equal(got[1], d1))

proc test_reconstruct_each_failed_device():
    ## Every device in turn fails and must come back byte-identical.
    let r = make_array(4, 48)
    let data: Array = [pattern(1, 48), pattern(2, 48), pattern(3, 48)]
    check_bool("stripe written", r.write_stripe(5, data))
    var dev: Int = 0
    while dev < 4:
        let rec: Bytes = r.reconstruct(5, [dev])
        check_bool("device " + str(dev) + " reconstructs", bytes_len(rec) == 48)
        let pd: Int = r.parity_device(5)
        if dev == pd:
            check_bool("parity block recovered",
                       bytes_equal(rec, raid.parity_bytes(data)))
        else:
            var slot: Int = 0
            var expect: Bytes = bytes()
            var i: Int = 0
            while i < 4:
                if i != pd:
                    if i == dev:
                        expect = data[slot]
                    slot = slot + 1
                i = i + 1
            check_bool("data block recovered for device " + str(dev),
                       bytes_equal(rec, expect))
        dev = dev + 1

proc test_read_stripe_reconstructs_in_place():
    let r = make_array(3, 32)
    let d0: Bytes = pattern(7, 32)
    let d1: Bytes = pattern(8, 32)
    r.write_stripe(0, [d0, d1])
    ## Wipe the first data device the way a dead disk would: zeros on disk.
    let first: Int = 0
    fileio.write_at(r.paths[first], 0, bytes(32))
    let got: Array = r.read_stripe(0, [first])
    check("read still returns full width", len(got), 2)
    if len(got) == 2:
        check_bool("lost block reconstructed from parity", bytes_equal(got[0], d0))
        check_bool("surviving block still correct", bytes_equal(got[1], d1))

proc test_repair_on_read():
    let r = make_array(3, 32)
    let d0: Bytes = pattern(11, 32)
    let d1: Bytes = pattern(12, 32)
    r.write_stripe(2, [d0, d1])
    ## For stripe 2 on 3 devices the parity lives on device 0, so failing
    ## device 0 would recover parity rather than data. Fail a data device.
    let dead: Int = 1
    fileio.write_at(r.paths[dead], 2 * 32, bytes(32))
    check("read triggers a repair", r.repair_on_read(2, [dead]), 1)
    ## After repair the data is back on the device itself, so a read that trusts
    ## the disk rather than the parity must agree.
    let raw: Bytes = fileio.read_at(r.paths[dead], 2 * 32, 32)
    ## Device 1 carries the first data block, so the repair restores d0.
    check_bool("repaired block written back to disk", bytes_equal(raw, d0))

proc test_two_failures_refused():
    ## With one parity block, two dead devices in the same stripe cannot be
    ## rebuilt. Returning zeros would be silent corruption, so it must refuse.
    let r = make_array(3, 32)
    r.write_stripe(0, [pattern(1, 32), pattern(2, 32)])
    check("two failures reconstruct nothing", bytes_len(r.reconstruct(0, [0, 1])), 0)
    check("two-failure read refused", len(r.read_stripe(0, [0, 1])), 0)
    check("two-failure repair refused", r.repair_on_read(0, [0, 1]), 0)

proc test_repair_noop_when_healthy():
    let r = make_array(3, 32)
    r.write_stripe(0, [pattern(1, 32), pattern(2, 32)])
    ## Already-present data must not be counted as a repair.
    check("healthy stripe needs no repair", r.repair_on_read(0, [0]), 0)

proc test_multiple_stripes_independent():
    ## Repairing one stripe must not disturb its neighbours.
    let r = make_array(3, 16)
    var s: Int = 0
    while s < 4:
        r.write_stripe(s, [pattern(s * 3 + 1, 16), pattern(s * 3 + 2, 16)])
        s = s + 1
    fileio.write_at(r.paths[0], 1 * 16, bytes(16))
    check("neighbour stripe repaired", r.repair_on_read(1, [0]), 1)
    var s2: Int = 0
    var ok: Bool = true
    while s2 < 4:
        let got: Array = r.read_stripe(s2, [])
        if len(got) != 2:
            ok = false
        else:
            if not bytes_equal(got[0], pattern(s2 * 3 + 1, 16)):
                ok = false
            if not bytes_equal(got[1], pattern(s2 * 3 + 2, 16)):
                ok = false
        s2 = s2 + 1
    check_bool("all stripes correct after repair", ok)

proc make_striped(n: Int, block_size: Int, stripes: Int) -> raid.Raid5Array:
    var paths: Array = []
    var i: Int = 0
    while i < n:
        let p: String = "/tmp/sagefs_raid_test_" + str(i) + ".img"
        sys.exec("rm -f " + p)
        fileio.write_at(p, 0, bytes(block_size * stripes))
        push(paths, p)
        i = i + 1
    return raid.Raid5Array(paths, block_size)

proc test_write_rejects_wrong_count():
    let r = make_array(3, 32)
    ## A partial stripe must not be written: it would reconstruct to garbage.
    check_bool("too few blocks refused", not r.write_stripe(0, [pattern(1, 32)]))
    check_bool("too many blocks refused",
               not r.write_stripe(0, [pattern(1, 32), pattern(2, 32), pattern(3, 32)]))

proc test_scrub_clean_array():
    let r = make_striped(3, 16, 4)
    var s: Int = 0
    while s < 4:
        r.write_stripe(s, [pattern(s * 2 + 1, 16), pattern(s * 2 + 2, 16)])
        s = s + 1
    let res = r.scrub(false)
    check("scrub covers all stripes", res["stripes"], 4)
    check("clean array has no mismatches", res["mismatches"], 0)
    check("clean array has nothing unrecoverable", res["unrecoverable"], 0)
    check_bool("clean array reports clean", res["clean"])

proc test_scrub_repairs_parity():
    let r = make_striped(3, 16, 3)
    var s: Int = 0
    while s < 3:
        r.write_stripe(s, [pattern(s * 2 + 5, 16), pattern(s * 2 + 6, 16)])
        s = s + 1
    let pd: Int = r.parity_device(1)
    fileio.write_at(r.paths[pd], 16, bytes(16))
    let found = r.scrub(false)
    check("torn parity found", found["mismatches"], 1)
    check("torn parity not repaired without repair flag", found["repaired"], 0)
    check_bool("torn parity is not clean", not found["clean"])
    let fixed = r.scrub(true)
    check("torn parity repaired", fixed["repaired"], 1)
    check_bool("repair leaves array clean", r.scrub(false)["clean"])
    let got: Array = r.read_stripe(1, [])
    check_bool("data intact after parity repair", bytes_equal(got[0], pattern(7, 16)) and bytes_equal(got[1], pattern(8, 16)))

proc test_scrub_rebuilds_missing_device():
    let r = make_striped(3, 16, 3)
    var s: Int = 0
    while s < 3:
        r.write_stripe(s, [pattern(s * 2 + 9, 16), pattern(s * 2 + 10, 16)])
        s = s + 1
    let missing: String = "/tmp/sagefs_raid_missing.img"
    sys.exec("rm -f " + missing)
    r.paths[1] = missing
    let dry = r.scrub(false)
    check("missing device counts every stripe", dry["mismatches"], 3)
    check("missing device is recoverable from parity", dry["unrecoverable"], 0)
    let fixed = r.scrub(true)
    check("missing device blocks rewritten", fixed["repaired"], 3)
    check_bool("array clean after rebuild", r.scrub(false)["clean"])

proc test_rebuild_device():
    let r = make_striped(4, 16, 5)
    var s: Int = 0
    while s < 5:
        r.write_stripe(s, [pattern(s * 3 + 1, 16), pattern(s * 3 + 2, 16), pattern(s * 3 + 3, 16)])
        s = s + 1
    let missing: String = "/tmp/sagefs_raid_missing.img"
    let replacement: String = "/tmp/sagefs_raid_rebuild.img"
    sys.exec("rm -f " + missing + " " + replacement)
    r.paths[2] = missing
    let res = r.rebuild_device(2, replacement)
    check("rebuild covers all stripes", res["stripes"], 5)
    check("rebuild wrote every stripe", res["rebuilt"], 5)
    check("rebuild had no failures", res["failed"], 0)
    check_bool("rebuild complete", res["complete"])
    var ok: Bool = true
    s = 0
    while s < 5:
        let got: Array = r.read_stripe(s, [])
        if len(got) != 3:
            ok = false
        else:
            if not bytes_equal(got[0], pattern(s * 3 + 1, 16)):
                ok = false
            if not bytes_equal(got[1], pattern(s * 3 + 2, 16)):
                ok = false
            if not bytes_equal(got[2], pattern(s * 3 + 3, 16)):
                ok = false
        s = s + 1
    check_bool("all data readable after device rebuild", ok)
    check_bool("array clean after rebuild", r.scrub(false)["clean"])

proc test_scrub_two_failures():
    let r = make_striped(3, 16, 2)
    var s: Int = 0
    while s < 2:
        r.write_stripe(s, [pattern(s * 2 + 21, 16), pattern(s * 2 + 22, 16)])
        s = s + 1
    let m0: String = "/tmp/sagefs_raid_missing.img"
    let m1: String = "/tmp/sagefs_raid_missing2.img"
    sys.exec("rm -f " + m0 + " " + m1)
    r.paths[0] = m0
    r.paths[1] = m1
    let res = r.scrub(false)
    check("two failures per stripe are unrecoverable", res["unrecoverable"], 2)
    check("two failures report no repairable stripe", res["mismatches"], 0)
    check_bool("two failures are not clean", not res["clean"])
    let rb = r.rebuild_device(0, "/tmp/sagefs_raid_rebuild2.img")
    check_bool("rebuild refuses with a second failure", not rb["complete"])
    check("rebuild reports the refusal", rb["failed"], 1)
    check("rebuild wrote nothing", rb["rebuilt"], 0)

proc test_resync_rewrites_all_parity():
    let r = make_striped(3, 16, 3)
    var s: Int = 0
    while s < 3:
        r.write_stripe(s, [pattern(s * 2 + 31, 16), pattern(s * 2 + 32, 16)])
        s = s + 1
    ## Damage one parity block, then resync. Unlike scrub(repair), resync must
    ## rewrite every stripe even when its parity is already correct.
    fileio.write_at(r.paths[r.parity_device(1)], 16, bytes(16))
    let res = r.resync()
    check("resync covers every stripe", res["stripes"], 3)
    check("resync rewrites every stripe", res["rewritten"], 3)
    check("resync has no failures", res["failed"], 0)
    check_bool("resync complete", res["complete"])
    check_bool("array clean after resync", r.scrub(false)["clean"])

proc test_scrub_range_is_incremental():
    let r = make_striped(3, 16, 5)
    var s: Int = 0
    while s < 5:
        r.write_stripe(s, [pattern(s * 2 + 41, 16), pattern(s * 2 + 42, 16)])
        s = s + 1
    fileio.write_at(r.paths[r.parity_device(4)], 4 * 16, bytes(16))
    let first = r.scrub_range(0, 2, false)
    check("first slice starts at zero", first["from"], 0)
    check("first slice ends at two", first["to"], 2)
    check("first slice finds nothing", first["mismatches"], 0)
    check_bool("first slice is not the end", not first["done"])
    let second = r.scrub_range(first["next_stripe"], 2, false)
    check("second slice resumes", second["from"], 2)
    check("second slice finds nothing", second["mismatches"], 0)
    let last = r.scrub_range(second["next_stripe"], 2, false)
    check("last slice reaches the end", last["to"], 5)
    check_bool("last slice done", last["done"])
    check("last slice finds the damage", last["mismatches"], 1)
    let fixed = r.scrub_range(4, 1, true)
    check("range repair fixes the stripe", fixed["repaired"], 1)
    check_bool("array clean after ranged repair", r.scrub(false)["clean"])

proc read_all_data(r: raid.Raid5Array, stripes: Int) -> Array:
    var out: Array = []
    var s: Int = 0
    while s < stripes:
        let blocks: Array = r.read_stripe(s, [])
        var j: Int = 0
        while j < len(blocks):
            push(out, blocks[j])
            j = j + 1
        s = s + 1
    return out

proc test_add_device_restripes_in_place():
    let r = make_striped(3, 16, 6)
    var s: Int = 0
    while s < 6:
        r.write_stripe(s, [pattern(s * 2 + 51, 16), pattern(s * 2 + 52, 16)])
        s = s + 1
    let extra: String = "/tmp/sagefs_raid_extra.img"
    sys.exec("rm -f " + extra)
    fileio.write_at(extra, 0, bytes(16 * 6))
    let res = r.add_device(extra)
    check_bool("add_device succeeds", res["ok"])
    check("add_device moves all old blocks", res["moved"], 12)
    check("add_device zero-fills new capacity", res["zeroed_blocks"], 6)
    check("geometry has four devices", r.device_count, 4)
    check("data width grew", r.data_width, 3)
    check("new capacity is six stripes", r.stripe_count() * r.data_width, 18)
    var ok: Bool = true
    var L: Int = 0
    while L < 12:
        let so: Int = int(L / 2)
        let j: Int = L % 2
        let expect: Bytes = pattern(so * 2 + j + 51, 16)
        let sn: Int = int(L / 3)
        let jn: Int = L % 3
        let blocks: Array = r.read_stripe(sn, [])
        if len(blocks) != 3 or not bytes_equal(blocks[jn], expect):
            ok = false
        L = L + 1
    check_bool("all old data readable under the wider layout", ok)
    var fresh_zero: Bool = true
    let tail: Array = r.read_stripe(4, [])
    var t: Int = 0
    while t < len(tail):
        if not bytes_equal(tail[t], bytes(16)):
            fresh_zero = false
        t = t + 1
    check_bool("new capacity reads back as zeroes", fresh_zero)
    check_bool("array clean after growth", r.scrub(false)["clean"])
    check_bool("duplicate add refused", not r.add_device(extra)["ok"])

proc test_remove_device_refuses_without_force():
    let r = make_striped(4, 16, 6)
    var s: Int = 0
    while s < 6:
        r.write_stripe(s, [pattern(s * 3 + 61, 16), pattern(s * 3 + 62, 16),
                           pattern(s * 3 + 63, 16)])
        s = s + 1
    let res = r.remove_device(1, false)
    check_bool("removal without room is refused", not res["ok"])
    check("refusal reports the capacity", res["capacity_blocks"], 12)
    check("refusal reports the lost blocks", res["truncated_blocks"], 6)
    check("refused removal leaves geometry alone", r.device_count, 4)

proc test_remove_device_shrinks_with_force():
    let r = make_striped(4, 16, 6)
    var s: Int = 0
    while s < 6:
        r.write_stripe(s, [pattern(s * 3 + 71, 16), pattern(s * 3 + 72, 16),
                           pattern(s * 3 + 73, 16)])
        s = s + 1
    let res = r.remove_device(1, true)
    check_bool("forced removal succeeds", res["ok"])
    check("forced removal migrates the surviving capacity", res["moved"], 12)
    check("forced removal truncates the rest", res["truncated_blocks"], 6)
    check("geometry has three devices", r.device_count, 3)
    check("data width shrank", r.data_width, 2)
    var ok: Bool = true
    var L: Int = 0
    while L < 12:
        let so: Int = int(L / 3)
        let j: Int = L % 3
        let expect: Bytes = pattern(so * 3 + j + 71, 16)
        let sn: Int = int(L / 2)
        let jn: Int = L % 2
        let blocks: Array = r.read_stripe(sn, [])
        if len(blocks) != 2 or not bytes_equal(blocks[jn], expect):
            ok = false
        L = L + 1
    check_bool("surviving data readable after shrink", ok)
    check_bool("array clean after shrink", r.scrub(false)["clean"])

proc test_remove_device_keeps_all_when_survivors_are_big():
    ## The smallest member sets capacity. Removing it when the survivors have
    ## more room must keep every block and zero-fill only the new tail.
    var paths: Array = []
    let sizes: Array = [6, 10, 10, 10]
    var i: Int = 0
    while i < 4:
        let p: String = "/tmp/sagefs_raid_test_" + str(i) + ".img"
        sys.exec("rm -f " + p)
        fileio.write_at(p, 0, bytes(16 * sizes[i]))
        push(paths, p)
        i = i + 1
    let r = raid.Raid5Array(paths, 16)
    var s: Int = 0
    while s < 6:
        r.write_stripe(s, [pattern(s * 3 + 81, 16), pattern(s * 3 + 82, 16),
                           pattern(s * 3 + 83, 16)])
        s = s + 1
    let res = r.remove_device(0, false)
    check_bool("removal with spare room succeeds", res["ok"])
    check("removal keeps every old block", res["moved"], 18)
    check("removal truncates nothing", res["truncated_blocks"], 0)
    check("removal zero-fills the new tail", res["zeroed_blocks"], 2)
    var ok: Bool = true
    var L: Int = 0
    while L < 18:
        let so: Int = int(L / 3)
        let j: Int = L % 3
        let expect: Bytes = pattern(so * 3 + j + 81, 16)
        let sn: Int = int(L / 2)
        let jn: Int = L % 2
        let blocks: Array = r.read_stripe(sn, [])
        if len(blocks) != 2 or not bytes_equal(blocks[jn], expect):
            ok = false
        L = L + 1
    check_bool("all data survived the smallest-device removal", ok)
    check("capacity is the new minimum width", r.stripe_count() * r.data_width, 20)
    check_bool("array clean after non-truncating removal", r.scrub(false)["clean"])

proc cleanup():
    var i: Int = 0
    while i < 8:
        let p: String = "/tmp/sagefs_raid_test_" + str(i) + ".img"
        ## os here is the bare-metal library, which has no exists/remove.
        sys.exec("rm -f " + p)
        i = i + 1
    sys.exec("rm -f /tmp/sagefs_raid_missing.img /tmp/sagefs_raid_missing2.img")
    sys.exec("rm -f /tmp/sagefs_raid_rebuild.img /tmp/sagefs_raid_rebuild2.img")
    sys.exec("rm -f /tmp/sagefs_raid_extra.img")

proc main():
    print("=== SageFS RAID Tests ===")
    test_xor_bytes()
    test_xor_width_mismatch()
    test_parity_bytes()
    test_parity_device_rotation()
    test_too_few_devices()
    test_stripe_roundtrip()
    test_reconstruct_each_failed_device()
    test_read_stripe_reconstructs_in_place()
    test_repair_on_read()
    test_two_failures_refused()
    test_repair_noop_when_healthy()
    test_multiple_stripes_independent()
    test_write_rejects_wrong_count()
    test_scrub_clean_array()
    test_scrub_repairs_parity()
    test_scrub_rebuilds_missing_device()
    test_rebuild_device()
    test_scrub_two_failures()
    test_resync_rewrites_all_parity()
    test_scrub_range_is_incremental()
    test_add_device_restripes_in_place()
    test_remove_device_refuses_without_force()
    test_remove_device_shrinks_with_force()
    test_remove_device_keeps_all_when_survivors_are_big()
    cleanup()
    print("")
    print("Results: " + str(TESTS_PASSED) + "/" + str(TESTS_RUN) + " passed")
    if TESTS_PASSED == TESTS_RUN:
        print("ALL TESTS PASSED")
    else:
        print("SOME TESTS FAILED")

main()
