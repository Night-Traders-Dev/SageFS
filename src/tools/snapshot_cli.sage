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
    print "  ls <snap> [path]    List a directory through a snapshot's read path"
    print "  cat <snap> <path>   Print a file's contents from a snapshot"
    print "  stat <snap> <path>  Show a path's type, inode and size in a snapshot"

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

proc cmd_ls(image_path: String, snap: String, path: String) -> Bool:
    let fs = mounted(image_path)
    if fs == nil:
        return false
    let reader = fs.snapshot_reader(snap)
    if reader == nil:
        print "Failed: snapshot '" + snap + "' has no readable roots"
        fs.unmount()
        return false
    for name in reader.read_dir(path):
        print "  " + name
    fs.unmount()
    return true

proc cmd_cat(image_path: String, snap: String, path: String) -> Bool:
    let fs = mounted(image_path)
    if fs == nil:
        return false
    let reader = fs.snapshot_reader(snap)
    if reader == nil:
        print "Failed: snapshot '" + snap + "' has no readable roots"
        fs.unmount()
        return false
    if not reader.exists(path):
        print "Failed: '" + path + "' is not in snapshot '" + snap + "'"
        fs.unmount()
        return false
    let data: Bytes = reader.read_file(path)
    if len(reader.stat(path)) > 0 and reader.stat(path)["type"] == "dir":
        print "Failed: '" + path + "' is a directory"
        fs.unmount()
        return false
    print bytes_to_string(data)
    fs.unmount()
    return true

proc cmd_stat(image_path: String, snap: String, path: String) -> Bool:
    let fs = mounted(image_path)
    if fs == nil:
        return false
    let reader = fs.snapshot_reader(snap)
    if reader == nil:
        print "Failed: snapshot '" + snap + "' has no readable roots"
        fs.unmount()
        return false
    let info: Dict = reader.stat(path)
    if len(dict_keys(info)) == 0:
        print "Failed: '" + path + "' is not in snapshot '" + snap + "'"
        fs.unmount()
        return false
    print "  path:  " + path
    print "  ino:   " + str(info["ino"])
    print "  type:  " + info["type"]
    print "  mode:  " + str(info["mode"])
    print "  size:  " + str(info["size"])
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
    elif cmd == "ls" and len(args) >= 3:
        var ls_path = "/"
        if len(args) >= 4:
            ls_path = args[3]
        cmd_ls(image_path, args[2], ls_path)
    elif cmd == "cat" and len(args) >= 4:
        cmd_cat(image_path, args[2], args[3])
    elif cmd == "stat" and len(args) >= 4:
        cmd_stat(image_path, args[2], args[3])
    else:
        usage()

main(cli_args.program_args(sys.args()))
