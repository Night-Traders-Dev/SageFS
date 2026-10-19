import sys
import cli_args
import vfs as vfs_module

## Snapshot CLI over a real image.
##
## This used to build a fresh, empty SnapshotEngine() on every invocation and
## never mount a volume, so `create` could not succeed under any input: there
## was no subvolume to snapshot. It now mounts the image, operates through the
## VFS API, and unmounts so the records land in the reserved SSA slot.

proc usage():
    print "Usage: snapshot_cli.sage <image> <command> [args]"
    print "Commands:"
    print "  create <snap>       Take a snapshot of the mounted volume"
    print "  list                List snapshots (oldest first is not guaranteed)"
    print "  delete <snap>       Delete a snapshot"
    print "  diff <a> <b>        Report changed inode numbers between two snapshots"

proc mounted(image_path: String) -> vfs_module.VFS:
    let fs = vfs_module.VFS(image_path, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil)
    if not fs.mount():
        print "Failed to mount image '" + image_path + "'"
        return nil
    return fs

proc cmd_create(image_path: String, snap: String) -> Bool:
    let fs = mounted(image_path)
    if fs == nil:
        return false
    let ok = fs.create_snapshot(snap)
    if ok:
        print "Created snapshot '" + snap + "'"
    else:
        print "Failed to create snapshot '" + snap + "'"
    fs.unmount()
    return ok

proc cmd_list(image_path: String) -> Bool:
    let fs = mounted(image_path)
    if fs == nil:
        return false
    let snaps = fs.list_snapshots()
    if len(snaps) == 0:
        print "No snapshots"
    else:
        print "Snapshots:"
        for s in snaps:
            var line = "  " + s.name + "  inode_root=" + str(s.inode_root)
            line = line + "  extent_root=" + str(s.extent_root)
            line = line + "  created=" + str(s.creation_time)
            line = line + "  inodes=" + str(s.manifest_size())
            print line
    fs.unmount()
    return true

proc cmd_delete(image_path: String, snap: String) -> Bool:
    let fs = mounted(image_path)
    if fs == nil:
        return false
    let ok = fs.delete_snapshot(snap)
    if ok:
        print "Deleted snapshot '" + snap + "'"
    else:
        print "Failed: snapshot '" + snap + "' not found"
    fs.unmount()
    return ok

proc cmd_diff(image_path: String, a: String, b: String) -> Bool:
    let fs = mounted(image_path)
    if fs == nil:
        return false
    let d = fs.diff_snapshots(a, b)
    if len(dict_keys(d)) == 0:
        print "Failed: one of '" + a + "' or '" + b + "' not found"
        fs.unmount()
        return false
    print "Diff " + a + " -> " + b + " (" + str(d["detail"]) + ")"
    print "  added:    " + str(d["added"])
    print "  removed:  " + str(d["removed"])
    print "  modified: " + str(d["modified"])
    fs.unmount()
    return true

proc main(args: Array):
    if len(args) < 2:
        usage()
        return
    let image_path = args[0]
    let cmd = args[1]
    if cmd == "create" and len(args) >= 3:
        cmd_create(image_path, args[2])
    elif cmd == "list":
        cmd_list(image_path)
    elif cmd == "delete" and len(args) >= 3:
        cmd_delete(image_path, args[2])
    elif cmd == "diff" and len(args) >= 4:
        cmd_diff(image_path, args[2], args[3])
    else:
        usage()

main(cli_args.program_args(sys.args()))
