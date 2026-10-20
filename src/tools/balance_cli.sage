import sys
import cli_args
import raid

## RAID5 management CLI.
##
## This used to compute stripe geometry from a device count supplied on the
## command line, never open a device, and print that no data had been moved.
## It now opens the real member files and performs the operations the library
## provides: parity scrub, parity resync, in-place growth and in-place shrink.
##
## Usage:
##   balance_cli.sage info   <block_size> <dev>...
##   balance_cli.sage scrub  <block_size> <dev>...
##   balance_cli.sage resync <block_size> <dev>...
##   balance_cli.sage step   <block_size> <start> <count> <dev>...
##   balance_cli.sage add    <block_size> <dev>... <new_dev>
##   balance_cli.sage remove <block_size> <index> <dev>...
##
## Reshape (add/remove) rewrites the array in place. The array must not be in
## use by anything else while it runs, and there is no on-disk reshape
## checkpoint: stop it and you have a mixture of both layouts. Keep a backup.

proc usage():
    print "Usage: balance_cli.sage <command> <block_size> [args] <dev>..."
    print "  info                            report geometry and member sizes"
    print "  scrub                           verify parity (read only)"
    print "  resync                          rewrite all parity from data"
    print "  step <start> <count>            scrub a bounded slice"
    print "  add <dev>... <new_dev>          grow by one device, in place"
    print "  remove <index> <dev>...         shrink by one device, in place"
    print "  remove! <index> <dev>...        shrink even if it truncates data"

proc devices_from(args: Array, start: Int) -> Array:
    var out: Array = []
    var i: Int = start
    while i < len(args):
        push(out, args[i])
        i = i + 1
    return out

proc open_array(block_size: Int, paths: Array):
    let arr = raid.Raid5Array(paths, block_size)
    if not arr.usable():
        print "Not a usable RAID5 array: need at least 3 members and a block size"
        return nil
    return arr

proc cmd_info(block_size: Int, paths: Array):
    let arr = open_array(block_size, paths)
    if arr == nil:
        return
    print "SageFS RAID5"
    print "  Devices:       " + str(arr.device_count)
    print "  Data width:    " + str(arr.data_width)
    print "  Block size:    " + str(arr.block_size) + " bytes"
    print "  Stripes:       " + str(arr.stripe_count())
    print "  Capacity:      " + str(arr.stripe_count() * arr.data_width) + " blocks"
    print "  Members:"
    var i: Int = 0
    while i < len(arr.paths):
        let blocks: Int = arr._whole_blocks(arr.paths[i])
        var state: String = "ok"
        if blocks < 0:
            state = "missing"
        elif blocks < arr.stripe_count():
            state = "short"
        print "    [" + str(i) + "] " + arr.paths[i] + "  blocks=" + str(blocks) + "  " + state
        i = i + 1

proc cmd_scrub(block_size: Int, paths: Array):
    let arr = open_array(block_size, paths)
    if arr == nil:
        return
    let res = arr.scrub(false)
    let line = "Scrub: " + str(res["stripes"]) + " stripes, " + str(res["mismatches"]) + " mismatches, " + str(res["unrecoverable"]) + " unrecoverable"
    print line
    if res["clean"]:
        print "Array is clean"
    else:
        print "Array is NOT clean"

proc cmd_resync(block_size: Int, paths: Array):
    let arr = open_array(block_size, paths)
    if arr == nil:
        return
    let res = arr.resync()
    let line = "Resync: " + str(res["rewritten"]) + "/" + str(res["stripes"]) + " parity blocks rewritten, " + str(res["failed"]) + " failed"
    print line
    if res["complete"]:
        print "Resync complete"
    else:
        print "Resync did not complete"

proc cmd_step(block_size: Int, paths: Array, start: Int, count: Int):
    let arr = open_array(block_size, paths)
    if arr == nil:
        return
    let res = arr.scrub_range(start, count, false)
    let line = "Scrub slice [" + str(res["from"]) + ", " + str(res["to"]) + "): " + str(res["mismatches"]) + " mismatches, " + str(res["unrecoverable"]) + " unrecoverable, done=" + str(res["done"])
    print line
    print "Next stripe: " + str(res["next_stripe"])

proc cmd_add(block_size: Int, paths: Array, new_dev: String):
    let arr = open_array(block_size, paths)
    if arr == nil:
        return
    let res = arr.add_device(new_dev)
    if res["ok"]:
        print "Added " + new_dev
        print "  Migrated blocks: " + str(res["moved"])
        print "  New capacity:    " + str(res["capacity_blocks"]) + " blocks"
        print "  Zero-filled:     " + str(res["zeroed_blocks"])
    else:
        print "Add failed: " + res["error"]

proc cmd_remove(block_size: Int, paths: Array, index: Int, force: Bool):
    let arr = open_array(block_size, paths)
    if arr == nil:
        return
    let res = arr.remove_device(index, force)
    if res["ok"]:
        print "Removed device " + str(index)
        print "  Migrated blocks: " + str(res["moved"])
        print "  New capacity:    " + str(res["capacity_blocks"]) + " blocks"
        print "  Truncated:       " + str(res["truncated_blocks"]) + " blocks"
        print "  Zero-filled:     " + str(res["zeroed_blocks"])
    else:
        print "Remove failed: " + res["error"]

proc main(args: Array):
    if len(args) < 3:
        usage()
        return
    let cmd: String = args[0]
    let block_size: Int = tonumber(args[1])
    if block_size <= 0:
        print "Block size must be positive"
        return
    if cmd == "info":
        cmd_info(block_size, devices_from(args, 2))
    elif cmd == "scrub":
        cmd_scrub(block_size, devices_from(args, 2))
    elif cmd == "resync":
        cmd_resync(block_size, devices_from(args, 2))
    elif cmd == "step" and len(args) >= 5:
        cmd_step(block_size, devices_from(args, 4), tonumber(args[2]), tonumber(args[3]))
    elif cmd == "add" and len(args) >= 4:
        var members: Array = []
        var i: Int = 2
        while i < len(args) - 1:
            push(members, args[i])
            i = i + 1
        cmd_add(block_size, members, args[len(args) - 1])
    elif cmd == "remove" and len(args) >= 4:
        cmd_remove(block_size, devices_from(args, 3), tonumber(args[2]), false)
    elif cmd == "remove!" and len(args) >= 4:
        cmd_remove(block_size, devices_from(args, 3), tonumber(args[2]), true)
    else:
        usage()

main(cli_args.program_args(sys.args()))
