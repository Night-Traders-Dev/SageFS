import sys
import cli_args
import vfs as vfs_module

## Reflink CLI over a real image.
##
## The FUSE bridge exposes no ioctl, so FICLONE is not available through a
## mounted filesystem. This tool performs the same operation offline: mount the
## image, share the source file's blocks with a new destination, unmount.

proc usage():
    print "Usage: reflink_cli.sage <image> <source> <destination>"
    print "Shares the source file's data blocks with a new destination file."

proc main(args: Array):
    if len(args) < 3:
        usage()
        return
    let image_path: String = args[0]
    let src: String = args[1]
    let dst: String = args[2]
    let fs = vfs_module.VFS(image_path, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil)
    if not fs.mount():
        print "Failed to mount image '" + image_path + "'"
        return
    let shared: Int = fs.reflink(src, dst)
    fs.unmount()
    if shared < 0:
        print "Failed: source '" + src + "' is missing or not a regular file, or"
        print "destination '" + dst + "' already exists"
        return
    print "Reflinked '" + src + "' -> '" + dst + "'"
    print "  shared block references: " + str(shared)

main(cli_args.program_args(sys.args()))
