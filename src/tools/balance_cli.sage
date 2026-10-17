import sys
import cli_args
from raid import RaidEngine, RAID_0

proc main(args: Array):
    let level = RAID_0
    ## Positional arguments start at 0; this started at 1 and so silently used
    ## defaults for every invocation that passed exactly the documented ones.
    if len(args) >= 1:
        level = tonumber(args[0])
    let engine = RaidEngine(level)
    let device_count = 1
    let blocks_per_device = 65536
    let chunk_size = 65536
    if len(args) >= 2:
        device_count = tonumber(args[1])
    if len(args) >= 3:
        blocks_per_device = tonumber(args[2])
    if len(args) >= 4:
        chunk_size = tonumber(args[3])
    engine.set_devices(device_count, blocks_per_device)
    let info = engine.get_info()
    print "SageFS Balance / RAID Report"
    print "  RAID level:       " + info["level_name"] + " (" + str(info["level"]) + ")"
    print "  Devices:          " + str(info["device_count"])
    print "  Chunk size:       " + str(info["chunk_size"]) + " bytes"
    print "  Stripe width:     " + str(info["stripe_width"])
    print "  Total blocks:     " + str(info["total_blocks"])
    print "  Storage eff:      " + str(info["storage_efficiency"])
    if device_count <= 1:
        print "  Status:           single-device mode, balance not applicable"
        print "  All blocks are on the only device — no rebalancing needed"
    else:
        ## This reports geometry. It does not rebalance, and must not say it did.
        ##
        ## It used to print "Rebalancing across N devices..." and then "Balance
        ## completed successfully" -- two lines of progress and a success
        ## message for work that never ran. Everything above is arithmetic over a
        ## device count supplied on the command line; no device was opened, no
        ## stripe was read, nothing was moved. A balance tool that reports
        ## success having done nothing is worse than one that is absent, because
        ## it is evidence.
        print "  Status:           multi-device configured, but this tool only reports geometry"
        print "  No devices were opened and no data was moved."
        print "  Balance is not implemented: a real one has to read the per-device"
        print "  occupancy and rewrite stripes onto less-full devices, and revalidate"
        print "  parity as it goes. Raid5Array can read, write and reconstruct stripes;"
        print "  nothing calls it from here to relocate any."

main(cli_args.program_args(sys.args()))
