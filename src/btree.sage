import io
import math
import sys

let BTREE_NODE_SIZE: Int = 4096
## The node tag, stored big-endian. This is the one deliberate departure from the
## little-endian rule every other on-disk integer follows.
##
## It is a tag, not data: it is written and read with the same helper, so nothing
## is ever misread, and it exists to be recognised rather than interpreted. Every
## actual field below -- level, generation, owner_nid, the item and pointer
## tables -- is little-endian, as is the hand-packed inode entry in imgio.sage.
##
## Reordering this would invalidate existing images and is a format change, not a
## cleanup. testing/test_endianness.sage asserts the byte layout of the data
## fields so the convention cannot drift silently; the tag is left alone.
let BTREE_MAGIC: Int = 0x42545245
let BTREE_MAX_KEYS: Int = 84
let BTREE_MIN_KEYS: Int = 42

proc write_le32(buf: Bytes, val: Int):
    bytes_push(buf, val & 0xFF)
    bytes_push(buf, (val >> 8) & 0xFF)
    bytes_push(buf, (val >> 16) & 0xFF)
    bytes_push(buf, (val >> 24) & 0xFF)

proc write_le64(buf: Bytes, val: Int):
    for i in range(8):
        bytes_push(buf, (val >> (i * 8)) & 0xFF)

proc write_be32(buf: Bytes, val: Int):
    bytes_push(buf, (val >> 24) & 0xFF)
    bytes_push(buf, (val >> 16) & 0xFF)
    bytes_push(buf, (val >> 8) & 0xFF)
    bytes_push(buf, val & 0xFF)

proc write_key(buf: Bytes, key):
    for i in range(8):
        bytes_push(buf, (key.object_id >> (56 - i * 8)) & 0xFF)
    bytes_push(buf, key.type & 0xFF)
    for i in range(7):
        bytes_push(buf, (key.offset >> (48 - i * 8)) & 0xFF)

proc read_le32(buf: Bytes, off: Int) -> Int:
    let b0 = bytes_get(buf, off)
    let b1 = bytes_get(buf, off + 1)
    let b2 = bytes_get(buf, off + 2)
    let b3 = bytes_get(buf, off + 3)
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)

proc read_le64(buf: Bytes, off: Int) -> Int:
    var val = 0
    for i in range(8):
        val = val | (bytes_get(buf, off + i) << (i * 8))
    return val

proc read_be32(buf: Bytes, off: Int) -> Int:
    let b0 = bytes_get(buf, off)
    let b1 = bytes_get(buf, off + 1)
    let b2 = bytes_get(buf, off + 2)
    let b3 = bytes_get(buf, off + 3)
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3

proc read_key(buf: Bytes, off: Int):
    var object_id = 0
    for i in range(8):
        object_id = object_id | (bytes_get(buf, off + i) << (56 - i * 8))
    let type_val = bytes_get(buf, off + 8)
    var off_val = 0
    for i in range(7):
        off_val = off_val | (bytes_get(buf, off + 9 + i) << (48 - i * 8))
    return BTreeKey(object_id, type_val, off_val)

class BTreeKey:
    proc init(self, object_id: Int, type: Int, offset: Int):
        self.object_id = object_id
        self.type = type
        self.offset = offset

    proc compare(self, other) -> Int:
        if self.object_id < other.object_id:
            return -1
        elif self.object_id > other.object_id:
            return 1

        if self.type < other.type:
            return -1
        elif self.type > other.type:
            return 1

        if self.offset < other.offset:
            return -1
        elif self.offset > other.offset:
            return 1

        return 0

    proc serialize(self) -> Bytes:
        let b = bytes()
        for i in range(8):
            bytes_push(b, (self.object_id >> (56 - i * 8)) & 0xFF)
        bytes_push(b, self.type & 0xFF)
        for i in range(7):
            bytes_push(b, (self.offset >> (48 - i * 8)) & 0xFF)
        return b

    proc to_string(self) -> String:
        return "BTreeKey(" + str(self.object_id) + ", " + str(self.type) + ", " + str(self.offset) + ")"

class BTreeItem:
    proc init(self, key, data_offset: Int, data_size: Int):
        self.key = key
        self.data_offset = data_offset
        self.data_size = data_size

class BTreePointer:
    proc init(self, key, block_addr: Int, generation: Int):
        self.key = key
        self.block_addr = block_addr
        self.generation = generation

class SplitResult:
    proc init(self, node, median_key):
        self.node = node
        self.median_key = median_key

class BTreeNode:
    proc init(self):
        self.is_leaf = true
        self.num_items = 0
        self.level = 0
        self.generation = 0
        self.owner_nid = 0
        self.block_addr = 0
        self.items = []
        self.pointers = []
        self.data_area = bytes()
        ## Whether deserialize() found BTREE_MAGIC at offset 0. A node that
        ## failed to deserialise still yields plausible-looking fields -- a zeroed
        ## block reads as is_leaf false with no items and no pointers, which the
        ## search and scan guards already read as "empty" -- so nothing about the
        ## node's contents distinguishes damage from a legitimately empty tree.
        ## This does, and the mount loader needs the difference: an inode tree
        ## whose root block is unreadable has to fall back to the legacy area,
        ## and one that is merely empty must not.
        self.valid = false

    proc serialize(self) -> Bytes:
        let b = bytes()
        write_be32(b, BTREE_MAGIC)
        if self.is_leaf:
            bytes_push(b, 1)
        else:
            bytes_push(b, 0)
        write_le32(b, self.level)
        write_le64(b, self.generation)
        write_le64(b, self.owner_nid)
        write_le32(b, self.num_items)
        write_le32(b, bytes_len(self.data_area))
        for _ in range(7):
            bytes_push(b, 0)

        if self.is_leaf:
            for i in range(self.num_items):
                let item = self.items[i]
                write_key(b, item.key)
                write_le32(b, item.data_offset)
                write_le32(b, item.data_size)
            for i in range(bytes_len(self.data_area)):
                bytes_push(b, bytes_get(self.data_area, i))
        else:
            for i in range(self.num_items):
                let ptr = self.pointers[i]
                write_key(b, ptr.key)
                write_le64(b, ptr.block_addr)
                write_le64(b, ptr.generation)

        while bytes_len(b) < BTREE_NODE_SIZE:
            bytes_push(b, 0)
        return b

    proc deserialize(self, data: Bytes):
        let magic = read_be32(data, 0)
        self.valid = (magic == BTREE_MAGIC)
        let flags = bytes_get(data, 4)
        self.is_leaf = (flags & 1) != 0
        self.level = read_le32(data, 5)
        self.generation = read_le64(data, 9)
        self.owner_nid = read_le64(data, 17)
        self.num_items = read_le32(data, 25)
        let data_area_len = read_le32(data, 29)

        self.items = []
        self.pointers = []
        self.data_area = bytes()

        var off = 40
        if self.is_leaf:
            for i in range(self.num_items):
                let key = read_key(data, off)
                let data_off = read_le32(data, off + 16)
                let data_sz = read_le32(data, off + 20)
                push(self.items, BTreeItem(key, data_off, data_sz))
                off = off + 24
            for i in range(data_area_len):
                bytes_push(self.data_area, bytes_get(data, off + i))
        else:
            for i in range(self.num_items):
                let key = read_key(data, off)
                let block_addr = read_le64(data, off + 16)
                let gen = read_le64(data, off + 24)
                push(self.pointers, BTreePointer(key, block_addr, gen))
                off = off + 32

    ## Rebuild data_area by copying each item's data sequentially,
    ## updating data_offset values to match the compacted layout.
    proc compact_data_area(self):
        if not self.is_leaf:
            return
        if self.num_items == 0:
            self.data_area = bytes()
            return
        let new_data = bytes()
        for i in range(self.num_items):
            let item = self.items[i]
            let old_off = item.data_offset
            let old_sz = item.data_size
            item.data_offset = bytes_len(new_data)
            for j in range(old_sz):
                bytes_push(new_data, bytes_get(self.data_area, old_off + j))
        self.data_area = new_data

    ## Append other.items[index] to this node, carrying its bytes across from
    ## other's data_area and rebasing the offset.
    ##
    ## A plain push() is wrong here: the item's data_offset would still point
    ## into the *other* node's buffer, and only this node's data_area is ever
    ## serialized, so the value would read back empty. That is how a merge could
    ## drop keys that were still present in the tree.
    proc append_item_from(self, other, index: Int):
        if not self.is_leaf:
            let src_ptr = other.pointers[index]
            push(self.pointers, src_ptr)
            self.num_items = self.num_items + 1
            return
        let src = other.items[index]
        let rebased = bytes_len(self.data_area)
        for j in range(src.data_size):
            bytes_push(self.data_area, bytes_get(other.data_area, src.data_offset + j))
        push(self.items, BTreeItem(src.key, rebased, src.data_size))
        self.num_items = self.num_items + 1

    proc search(self, key) -> Int:
        var low: Int = 0
        var high: Int = self.num_items - 1

        while low <= high:
            let mid = low + ((high - low) >> 1)
            var cmp: Int = 0
            if self.is_leaf:
                cmp = self.items[mid].key.compare(key)
            else:
                cmp = self.pointers[mid].key.compare(key)

            if cmp == 0:
                return mid
            elif cmp < 0:
                low = mid + 1
            else:
                high = mid - 1

        return low

    proc insert(self, key, data: Bytes):
        let idx = self.search(key)

        if idx < self.num_items and self.items[idx].key.compare(key) == 0:
            let item = self.items[idx]
            item.data_offset = bytes_len(self.data_area)
            item.data_size = bytes_len(data)
            for i in range(bytes_len(data)):
                bytes_push(self.data_area, bytes_get(data, i))
            ## Replacing a value appends the new bytes and repoints the item, but
            ## leaves the old ones in data_area. Nothing reclaimed them:
            ## compact_data_area() was only ever called from delete(), so a key
            ## updated repeatedly grew its leaf's data area without bound. Values
            ## still read back correctly, because the item points at the newest
            ## bytes, which is why this was silent -- until the data area outgrew
            ## BTREE_NODE_SIZE and the node could no longer be serialized. Updating
            ## one key 146 times with a 28-byte value was enough to do that, and
            ## rewriting a dirty inode on every unmount hits this directly.
            ##
            ## Compacted on a threshold rather than on every update, so reclaiming
            ## does not make a bulk rewrite quadratic in the number of keys.
            var live: Int = 0
            var k: Int = 0
            while k < self.num_items:
                live = live + self.items[k].data_size
                k = k + 1
            if bytes_len(self.data_area) > live * 2 + 64:
                self.compact_data_area()
            return
        let data_offset = bytes_len(self.data_area)
        let data_size = bytes_len(data)

        for i in range(data_size):
            bytes_push(self.data_area, bytes_get(data, i))

        let new_item = BTreeItem(key, data_offset, data_size)
        push(self.items, new_item)
        self.num_items = self.num_items + 1

        var curr = self.num_items - 1
        while curr > idx:
            let temp = self.items[curr]
            self.items[curr] = self.items[curr - 1]
            self.items[curr - 1] = temp
            curr = curr - 1

    proc split(self) -> SplitResult:
        let new_node = BTreeNode()
        new_node.is_leaf = self.is_leaf
        new_node.level = self.level
        new_node.generation = self.generation
        new_node.owner_nid = self.owner_nid

        let mid_idx = self.num_items / 2
        var median_key = BTreeKey(0, 0, 0)

        if self.is_leaf:
            median_key = self.items[mid_idx].key
            var i = mid_idx
            while i < self.num_items:
                push(new_node.items, self.items[i])
                new_node.num_items = new_node.num_items + 1
                i = i + 1

            let remove_count = self.num_items - mid_idx
            for _ in range(remove_count):
                pop(self.items)
            self.num_items = mid_idx

            var new_data = bytes()
            for i in range(new_node.num_items):
                let item = new_node.items[i]
                let old_off = item.data_offset
                let old_sz = item.data_size
                item.data_offset = bytes_len(new_data)
                for j in range(old_sz):
                    bytes_push(new_data, bytes_get(self.data_area, old_off + j))
            new_node.data_area = new_data
        else:
            median_key = self.pointers[mid_idx].key
            var i = mid_idx
            while i < self.num_items:
                push(new_node.pointers, self.pointers[i])
                new_node.num_items = new_node.num_items + 1
                i = i + 1

            let remove_count = self.num_items - mid_idx
            for _ in range(remove_count):
                pop(self.pointers)
            self.num_items = mid_idx

        # Compact the original (left) node's data_area (leaf nodes only)
        if self.is_leaf:
            var left_data = bytes()
            for i in range(self.num_items):
                let item = self.items[i]
                let old_off = item.data_offset
                let old_sz = item.data_size
                item.data_offset = bytes_len(left_data)
                for j in range(old_sz):
                    bytes_push(left_data, bytes_get(self.data_area, old_off + j))
            self.data_area = left_data

        return SplitResult(new_node, median_key)

class BTreeEngine:
    proc init(self, allocator, root_block: Int, gen: Int):
        self.allocator = allocator
        self.root_block = root_block
        self.current_generation = gen
        ## Root block that was recorded but did not hold a node, kept so the
        ## damage is visible after the tree has rebuilt itself over it.
        self.damaged_root_block = 0

    proc read_node(self, block_addr: Int):
        let data = self.allocator.read_block(block_addr)
        let node = BTreeNode()
        node.block_addr = block_addr
        node.deserialize(data)
        return node

    proc root_is_readable(self) -> Bool:
        ## True when the tree has a root and that root block really holds a
        ## B-tree node.
        ##
        ## Distinct from count() == 0, which a damaged root also reports: a
        ## zeroed or overwritten root block deserialises into a node that reads
        ## as empty rather than failing, so the two cases are indistinguishable
        ## from the contents alone. A caller deciding between "this index is
        ## empty" and "this index is damaged and I have a fallback" needs the
        ## difference, and only the magic can supply it.
        if self.root_block == 0:
            return false
        return self.read_node(self.root_block).valid

    proc write_node(self, node):
        let data = node.serialize()
        self.allocator.write_block(node.block_addr, data)

    proc needs_split(self, node) -> Bool:
        ## Whether a node has outgrown what a single block can hold.
        ##
        ## Key count is only half the limit. A leaf's serialized size is its
        ## header plus 32 bytes per item plus its data area, so one large value
        ## among several small ones can leave a node well under BTREE_MAX_KEYS
        ## and still past BTREE_NODE_SIZE. That was silently destructive: the
        ## allocator's write_block copies at most one block, so an oversized
        ## node lost everything past the boundary -- part of the item records and
        ## the tail of the data area -- with no error, and the tree then reported
        ## the full key count while search() returned nothing for the keys whose
        ## bytes had been dropped. A root directory's dentry blob is enough to
        ## do this, which is how the inode table found it; extent values are small
        ## enough that it never came up there.
        ##
        ## A single item that does not fit is left alone: splitting cannot make it
        ## smaller, and looping on it would not terminate. Storing a value larger
        ## than a block needs an overflow chain, which this format does not have
        ## yet.
        if node.num_items > BTREE_MAX_KEYS:
            return true
        if node.num_items > 1 and bytes_len(node.serialize()) > BTREE_NODE_SIZE:
            return true
        return false

    proc cow_node(self, node):
        if node.generation == self.current_generation:
            return node

        let new_block = self.allocator.alloc_block()
        let new_node = BTreeNode()
        new_node.is_leaf = node.is_leaf
        new_node.num_items = node.num_items
        new_node.level = node.level
        new_node.generation = self.current_generation
        new_node.owner_nid = node.owner_nid
        new_node.block_addr = new_block

        for item in node.items:
            push(new_node.items, BTreeItem(item.key, item.data_offset, item.data_size))
        for ptr in node.pointers:
            push(new_node.pointers, BTreePointer(ptr.key, ptr.block_addr, ptr.generation))

        for i in range(bytes_len(node.data_area)):
            bytes_push(new_node.data_area, bytes_get(node.data_area, i))

        return new_node

    proc search(self, key) -> Bytes:
        if self.root_block == 0:
            return bytes()

        var curr_node = self.read_node(self.root_block)

        while curr_node.is_leaf == false:
            ## An internal node with no child pointers is not a tree. A root
            ## block of zeros -- a freshly formatted volume, or metadata that has
            ## been damaged -- deserialises with is_leaf = false, no items and no
            ## pointers, and the arithmetic below walked off the end: idx came out
            ## as num_items - 1 == -1, pointers[-1] was nil, and the search died on
            ## a property access instead of reporting that there is nothing to
            ## find. Treat it as empty, so damaged metadata reads as "no such key"
            ## rather than crashing the filesystem on the next lookup.
            if len(curr_node.pointers) == 0:
                return bytes()
            var idx = curr_node.search(key)
            if idx == curr_node.num_items:
                idx = curr_node.num_items - 1
            elif idx > 0 and idx < len(curr_node.pointers) and curr_node.pointers[idx].key.compare(key) > 0:
                idx = idx - 1
            if idx < 0 or idx >= len(curr_node.pointers):
                return bytes()
            curr_node = self.read_node(curr_node.pointers[idx].block_addr)

        let idx = curr_node.search(key)
        if idx < curr_node.num_items and curr_node.items[idx].key.compare(key) == 0:
            let item = curr_node.items[idx]
            let val = bytes()
            for i in range(item.data_size):
                bytes_push(val, bytes_get(curr_node.data_area, item.data_offset + i))
            return val

        return bytes()

    proc collect_leaves(self, node, out: Array):
        ## Append every leaf under node to out, left to right.
        ##
        ## An internal node with no pointers is treated as a dead end rather than
        ## descended into, matching search()'s handling of a zeroed root. Without
        ## that guard a damaged root would send us to pointers[-1].
        if node.is_leaf:
            push(out, node)
            return
        var i: Int = 0
        while i < len(node.pointers):
            let child = self.read_node(node.pointers[i].block_addr)
            self.collect_leaves(child, out)
            i = i + 1

    proc collect_node_blocks(self, node, out: Array):
        ## Append every node block under `node`, root included. Snapshot roots are
        ## the only record of their own tree, so anything protecting them from
        ## being handed out to a new file has to walk these physical addresses.
        push(out, node.block_addr)
        if node.is_leaf:
            return
        var i: Int = 0
        while i < len(node.pointers):
            self.collect_node_blocks(self.read_node(node.pointers[i].block_addr), out)
            i = i + 1

    proc all_node_blocks(self) -> Array:
        var out: Array = []
        if self.root_block == 0:
            return out
        self.collect_node_blocks(self.read_node(self.root_block), out)
        return out

    proc scan(self) -> Array:
        ## Return every (key, data) pair in the tree, in ascending key order.
        ##
        ## Needed by anything that has to enumerate a whole index rather than
        ## look one key up: the inode table at mount has to load every inode, and
        ## fsck has to walk them all. Returns an empty array for an empty tree.
        if self.root_block == 0:
            return []
        var leaves: Array = []
        self.collect_leaves(self.read_node(self.root_block), leaves)
        var out: Array = []
        var li: Int = 0
        while li < len(leaves):
            let leaf = leaves[li]
            var i: Int = 0
            while i < leaf.num_items:
                let item = leaf.items[i]
                let val = bytes()
                for j in range(item.data_size):
                    bytes_push(val, bytes_get(leaf.data_area, item.data_offset + j))
                push(out, {"key": item.key, "data": val})
                i = i + 1
            li = li + 1
        return out

    proc count(self) -> Int:
        ## Number of key/value pairs in the tree.
        if self.root_block == 0:
            return 0
        var leaves: Array = []
        self.collect_leaves(self.read_node(self.root_block), leaves)
        var n: Int = 0
        var li: Int = 0
        while li < len(leaves):
            n = n + leaves[li].num_items
            li = li + 1
        return n

    proc insert(self, key, data: Bytes):
        if self.root_block == 0 or not self.root_is_readable():
            ## A recorded root that does not hold a node is a dead index, and it
            ## has to be treated as an empty tree rather than indexed into.
            ## search() and scan() already read such a root as empty -- a zeroed
            ## block deserialises to is_leaf false with no items and no
            ## pointers -- so leaving insert() to walk it made the two disagree,
            ## and the walk is the one that dies: with num_items 0 the child
            ## index went to -1 and pointers[-1] was nil, so the first write after
            ## a damaged root took the filesystem down at unmount. Starting a new
            ## root matches what reads already reported and keeps the volume
            ## writable; the damaged index's contents are lost, but they were
            ## already unreadable.
            if self.root_block != 0:
                ## Keep the old block for debugging rather than reusing it.
                self.damaged_root_block = self.root_block
            let root = BTreeNode()
            root.generation = self.current_generation
            root.block_addr = self.allocator.alloc_block()
            root.insert(key, data)
            self.write_node(root)
            self.root_block = root.block_addr
            return

        var path = []
        var current = self.cow_node(self.read_node(self.root_block))
        self.root_block = current.block_addr

        while not current.is_leaf:
            let idx = current.search(key)
            var child_idx = idx
            if child_idx == current.num_items:
                child_idx = child_idx - 1
            elif child_idx > 0 and current.pointers[child_idx].key.compare(key) > 0:
                child_idx = child_idx - 1
            push(path, [current, child_idx])

            let child = self.cow_node(self.read_node(current.pointers[child_idx].block_addr))
            current.pointers[child_idx].block_addr = child.block_addr
            current.pointers[child_idx].generation = child.generation
            current = child

        current.insert(key, data)

        while self.needs_split(current):
            let split = current.split()
            split.node.block_addr = self.allocator.alloc_block()
            self.write_node(current)
            self.write_node(split.node)

            if len(path) == 0:
                let new_root = BTreeNode()
                new_root.is_leaf = false
                new_root.level = current.level + 1
                new_root.generation = self.current_generation
                new_root.block_addr = self.allocator.alloc_block()
                push(new_root.pointers, BTreePointer(BTreeKey(0, 0, 0), current.block_addr, self.current_generation))
                push(new_root.pointers, BTreePointer(split.median_key, split.node.block_addr, self.current_generation))
                new_root.num_items = 2
                self.write_node(new_root)
                self.root_block = new_root.block_addr
                return

            let p_info = pop(path)
            let parent = p_info[0]
            let insert_at = p_info[1] + 1

            let old_count = parent.num_items
            push(parent.pointers, parent.pointers[old_count - 1])
            var k = old_count - 1
            while k >= insert_at:
                parent.pointers[k + 1] = parent.pointers[k]
                k = k - 1
            parent.pointers[insert_at] = BTreePointer(split.median_key, split.node.block_addr, self.current_generation)
            parent.num_items = old_count + 1

            current = parent

        self.write_node(current)
        while len(path) > 0:
            let p_info = pop(path)
            self.write_node(p_info[0])

    proc delete(self, key):
        if self.root_block == 0:
            return

        var path = []
        var current = self.cow_node(self.read_node(self.root_block))
        self.root_block = current.block_addr

        while not current.is_leaf:
            let idx = current.search(key)
            var child_idx = idx
            if child_idx == current.num_items:
                child_idx = child_idx - 1
            elif child_idx > 0 and current.pointers[child_idx].key.compare(key) > 0:
                child_idx = child_idx - 1
            push(path, [current, child_idx])

            let child = self.cow_node(self.read_node(current.pointers[child_idx].block_addr))
            current.pointers[child_idx].block_addr = child.block_addr
            current.pointers[child_idx].generation = child.generation
            current = child

        let item_idx = current.search(key)
        if item_idx >= current.num_items or current.items[item_idx].key.compare(key) != 0:
            self.write_node(current)
            while len(path) > 0:
                let p_info = pop(path)
                self.write_node(p_info[0])
            return

        var j = item_idx
        while j < current.num_items - 1:
            current.items[j] = current.items[j + 1]
            j = j + 1
        pop(current.items)
        current.num_items = current.num_items - 1
        current.compact_data_area()
        self.write_node(current)

        while current.num_items < BTREE_MIN_KEYS and len(path) > 0:
            let p_info = pop(path)
            let parent = p_info[0]
            let child_idx = p_info[1]

            let left_idx = child_idx - 1
            let right_idx = child_idx + 1

            var left_sib = nil
            var right_sib = nil

            if left_idx >= 0:
                left_sib = self.cow_node(self.read_node(parent.pointers[left_idx].block_addr))
            if right_idx < parent.num_items:
                right_sib = self.cow_node(self.read_node(parent.pointers[right_idx].block_addr))

            current = self.cow_node(self.read_node(parent.pointers[child_idx].block_addr))

            var handled = false

            if not handled and left_sib != nil and left_sib.num_items > BTREE_MIN_KEYS:
                if current.is_leaf:
                    # append_item_from copies the bytes across and rebases the
                    # offset. A bare push() would leave data_offset pointing into
                    # left_sib's data_area, which is not serialized with this
                    # node, so the value read back as unrelated bytes.
                    let last = left_sib.num_items - 1
                    current.append_item_from(left_sib, last)
                    pop(left_sib.items)
                    left_sib.num_items = left_sib.num_items - 1
                    # append_item_from put the newcomer last; walk it to the front.
                    var kk = current.num_items - 1
                    while kk > 0:
                        let tmp = current.items[kk]
                        current.items[kk] = current.items[kk - 1]
                        current.items[kk - 1] = tmp
                        kk = kk - 1
                    parent.pointers[child_idx].key = current.items[0].key
                else:
                    let mover = left_sib.pointers[left_sib.num_items - 1]
                    pop(left_sib.pointers)
                    left_sib.num_items = left_sib.num_items - 1
                    push(current.pointers, mover)
                    # Same off-by-one as the leaf case above.
                    var kk = current.num_items
                    while kk > 0:
                        let tmp = current.pointers[kk]
                        current.pointers[kk] = current.pointers[kk - 1]
                        current.pointers[kk - 1] = tmp
                        kk = kk - 1
                    current.num_items = current.num_items + 1
                    parent.pointers[child_idx].key = mover.key
                handled = true

            if not handled and right_sib != nil and right_sib.num_items > BTREE_MIN_KEYS:
                if current.is_leaf:
                    # Take the sibling's first item, carrying its bytes across
                    # before the sibling's list is shifted underneath us.
                    current.append_item_from(right_sib, 0)
                    var kk = 0
                    while kk < right_sib.num_items - 1:
                        right_sib.items[kk] = right_sib.items[kk + 1]
                        kk = kk + 1
                    pop(right_sib.items)
                    right_sib.num_items = right_sib.num_items - 1
                    parent.pointers[right_idx].key = right_sib.items[0].key
                else:
                    let mover = right_sib.pointers[0]
                    var kk = 0
                    while kk < right_sib.num_items - 1:
                        right_sib.pointers[kk] = right_sib.pointers[kk + 1]
                        kk = kk + 1
                    pop(right_sib.pointers)
                    right_sib.num_items = right_sib.num_items - 1
                    push(current.pointers, mover)
                    current.num_items = current.num_items + 1
                    parent.pointers[right_idx].key = right_sib.pointers[0].key
                handled = true

            if not handled:
                if left_sib != nil:
                    var m = 0
                    while m < current.num_items:
                        left_sib.append_item_from(current, m)
                        m = m + 1
                    var kk = child_idx
                    while kk < parent.num_items - 1:
                        parent.pointers[kk] = parent.pointers[kk + 1]
                        kk = kk + 1
                    pop(parent.pointers)
                    parent.num_items = parent.num_items - 1
                    current = left_sib
                else:
                    var m = 0
                    while m < right_sib.num_items:
                        current.append_item_from(right_sib, m)
                        m = m + 1
                    var kk = right_idx
                    while kk < parent.num_items - 1:
                        parent.pointers[kk] = parent.pointers[kk + 1]
                        kk = kk + 1
                    pop(parent.pointers)
                    parent.num_items = parent.num_items - 1

            self.write_node(current)
            if left_sib != nil:
                self.write_node(left_sib)
            if right_sib != nil:
                self.write_node(right_sib)

            # The borrow and merge branches both mutate the parent: a borrow
            # rewrites a separator key, a merge pops a pointer outright. It has
            # to be written back here, because it was popped off `path` above
            # and so is no longer covered by the loop at the bottom of delete().
            # When the tree is two levels that loop has nothing left to write,
            # the parent kept its stale separators, and a key that had just been
            # borrowed across was unreachable: present in a leaf, but every
            # search descended into the wrong one.
            self.write_node(parent)

            current = parent

        while len(path) > 0:
            let p_info = pop(path)
            self.write_node(p_info[0])

        if not current.is_leaf:
            if current.num_items == 0:
                self.root_block = 0
            elif current.num_items == 1:
                self.root_block = current.pointers[0].block_addr

    proc update(self, key, new_data: Bytes):
        self.insert(key, new_data)
