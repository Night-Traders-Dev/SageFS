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

proc put_le32(buf: Bytes, off: Int, val: Int):
    bytes_set(buf, off, val & 0xFF)
    bytes_set(buf, off + 1, (val >> 8) & 0xFF)
    bytes_set(buf, off + 2, (val >> 16) & 0xFF)
    bytes_set(buf, off + 3, (val >> 24) & 0xFF)

proc put_le64(buf: Bytes, off: Int, val: Int):
    var i = 0
    while i < 8:
        bytes_set(buf, off + i, (val >> (i * 8)) & 0xFF)
        i = i + 1

proc put_be32(buf: Bytes, off: Int, val: Int):
    bytes_set(buf, off, (val >> 24) & 0xFF)
    bytes_set(buf, off + 1, (val >> 16) & 0xFF)
    bytes_set(buf, off + 2, (val >> 8) & 0xFF)
    bytes_set(buf, off + 3, val & 0xFF)

proc put_key(buf: Bytes, off: Int, key):
    ## One native copy of the key's cached encoding. Writing its 16 bytes with
    ## bytes_set() cost about 15 interpreted calls per key, and a node rewrite
    ## touches every key: a 42-item leaf spent roughly a millisecond per
    ## serialize() just re-encoding keys that had not changed.
    bytes_copy_range(buf, off, key.serialize(), 0, 16)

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
        ## Filled on first use; keys are immutable after construction.
        self.encoded = bytes()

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
        if bytes_len(self.encoded) > 0:
            return self.encoded
        let b = bytes(16)
        var i = 0
        while i < 8:
            bytes_set(b, i, (self.object_id >> (56 - i * 8)) & 0xFF)
            i = i + 1
        bytes_set(b, 8, self.type & 0xFF)
        i = 0
        while i < 7:
            bytes_set(b, 9 + i, (self.offset >> (48 - i * 8)) & 0xFF)
            i = i + 1
        self.encoded = b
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
        ## Fingerprint of the block these fields were parsed from. The parsed
        ## node cache checks it before returning an entry, so a block written
        ## behind the engine's back -- journal replay, a test zeroing the root,
        ## fsck repair -- is re-parsed rather than served stale.
        self.source_hash = ""

    proc serialize(self) -> Bytes:
        ## Start from a zeroed block and write fields in place. The previous
        ## version appended byte by byte and then padded to 4096 with a
        ## bytes_push() loop, so serialising even a one-item node cost thousands
        ## of interpreted calls -- on every B-tree update.
        let data_len: Int = bytes_len(self.data_area)
        ## Size the buffer for the real contents, padding only when smaller than
        ## one block. Hard-coding 4096 hid oversized nodes from needs_split(),
        ## which asks this method how large the node is; the node was then
        ## written truncated, losing item records and the tail of the data area.
        var size: Int = BTREE_NODE_SIZE
        if self.is_leaf:
            let needed: Int = 40 + 24 * self.num_items + data_len
            if needed > size:
                size = needed
        let b: Bytes = bytes(size)
        put_be32(b, 0, BTREE_MAGIC)
        if self.is_leaf:
            bytes_set(b, 4, 1)
        put_le32(b, 5, self.level)
        put_le64(b, 9, self.generation)
        put_le64(b, 17, self.owner_nid)
        put_le32(b, 25, self.num_items)
        put_le32(b, 29, data_len)

        var off = 40
        if self.is_leaf:
            var i = 0
            while i < self.num_items:
                let item = self.items[i]
                put_key(b, off, item.key)
                put_le32(b, off + 16, item.data_offset)
                put_le32(b, off + 20, item.data_size)
                off = off + 24
                i = i + 1
            if data_len > 0:
                bytes_copy_range(b, off, self.data_area, 0, data_len)
        else:
            var i = 0
            while i < self.num_items:
                let ptr = self.pointers[i]
                put_key(b, off, ptr.key)
                put_le64(b, off + 16, ptr.block_addr)
                put_le64(b, off + 24, ptr.generation)
                off = off + 32
                i = i + 1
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
            if data_area_len > 0:
                self.data_area = bytes(data_area_len)
                ## A block is only so large. If the recorded data area does not
                ## fit after the item records -- a node written before the size
                ## check below existed, or a single value larger than a block --
                ## copy the part that is present and leave the rest zeroed. The
                ## old append loop did this implicitly. The range copy refuses
                ## the whole request when the source is short, which turned one
                ## truncated tail into an entirely blank node.
                var avail: Int = bytes_len(data) - off
                if avail > data_area_len:
                    avail = data_area_len
                if avail > 0:
                    bytes_copy_range(self.data_area, 0, data, off, avail)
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
            bytes_extend(new_data, bytes_slice(self.data_area, old_off, old_off + old_sz))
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
        bytes_extend(self.data_area,
                     bytes_slice(other.data_area, src.data_offset, src.data_offset + src.data_size))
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
            bytes_extend(self.data_area, data)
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

        bytes_extend(self.data_area, data)

        let new_item = BTreeItem(key, data_offset, data_size)
        push(self.items, new_item)
        self.num_items = self.num_items + 1

        var curr = self.num_items - 1
        while curr > idx:
            let temp = self.items[curr]
            self.items[curr] = self.items[curr - 1]
            self.items[curr - 1] = temp
            curr = curr - 1

    ## split_index — how many items the left half should keep.
    ##
    ## Item count alone is wrong once values differ in size. Splitting 15 items
    ## down the middle can leave one half with two large directory payloads and
    ## push it back over the block size, where the old write path silently
    ## truncated it. Fill the left half by serialized size instead, stopping
    ## before it outgrows one block or the key limit.
    proc split_index(self) -> Int:
        let n: Int = self.num_items
        if n <= 2:
            return 1
        if not self.is_leaf:
            var mid: Int = int(n / 2)
            if mid > BTREE_MAX_KEYS:
                mid = BTREE_MAX_KEYS
            if mid >= n:
                mid = n - 1
            return mid
        ## Balance by bytes, not item count, so both halves fit. A pure
        ## largest-prefix rule would leave the right half nearly empty, and an
        ## ascending insert would split that same right-hand leaf on every
        ## insert, turning the tree into a chain of tiny nodes.
        var total: Int = 40
        var i = 0
        while i < n:
            total = total + 24 + self.items[i].data_size
            i = i + 1
        var best: Int = 1
        var best_diff: Int = total
        var left: Int = 40 + 24 + self.items[0].data_size
        var k = 1
        while k < n:
            let right: Int = 40 + (total - 40) - (left - 40)
            if left <= BTREE_NODE_SIZE and right <= BTREE_NODE_SIZE and k <= BTREE_MAX_KEYS and n - k <= BTREE_MAX_KEYS:
                var diff: Int = left - right
                if diff < 0:
                    diff = -diff
                if diff < best_diff:
                    best_diff = diff
                    best = k
            if k < n - 1:
                left = left + 24 + self.items[k].data_size
            k = k + 1
        return best

    proc split(self, mid_idx: Int = -1) -> SplitResult:
        let new_node = BTreeNode()
        new_node.is_leaf = self.is_leaf
        new_node.level = self.level
        new_node.generation = self.generation
        new_node.owner_nid = self.owner_nid

        ## Integer division: `/` yields a fraction in SageLang, and assigning
        ## that to num_items left a half-item count. Splitting then stored one
        ## more item record than the count said, shifting the data area by the
        ## size of that record and corrupting every value in the left node.
        var mid: Int = mid_idx
        if mid < 0:
            mid = int(self.num_items / 2)
        if mid < 1:
            mid = 1
        if mid >= self.num_items:
            mid = self.num_items - 1
        var median_key = BTreeKey(0, 0, 0)

        if self.is_leaf:
            median_key = self.items[mid].key
            var i = mid
            while i < self.num_items:
                push(new_node.items, self.items[i])
                new_node.num_items = new_node.num_items + 1
                i = i + 1

            let remove_count = self.num_items - mid
            for _ in range(remove_count):
                pop(self.items)
            self.num_items = mid

            var new_data = bytes()
            for i in range(new_node.num_items):
                let item = new_node.items[i]
                let old_off = item.data_offset
                let old_sz = item.data_size
                item.data_offset = bytes_len(new_data)
                bytes_extend(new_data, bytes_slice(self.data_area, old_off, old_off + old_sz))
            new_node.data_area = new_data
        else:
            median_key = self.pointers[mid].key
            var i = mid
            while i < self.num_items:
                push(new_node.pointers, self.pointers[i])
                new_node.num_items = new_node.num_items + 1
                i = i + 1

            let remove_count = self.num_items - mid
            for _ in range(remove_count):
                pop(self.pointers)
            self.num_items = mid

        # Compact the original (left) node's data_area (leaf nodes only)
        if self.is_leaf:
            var left_data = bytes()
            for i in range(self.num_items):
                let item = self.items[i]
                let old_off = item.data_offset
                let old_sz = item.data_size
                item.data_offset = bytes_len(left_data)
                bytes_extend(left_data, bytes_slice(self.data_area, old_off, old_off + old_sz))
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
        ## Parsed nodes, keyed by block address. Every search used to read the
        ## block -- cheap once VFS caches it -- and then deserialize it again:
        ## decoding 40-80 keys and their records in the interpreter cost about
        ## 1.4 ms per leaf, which dominated extent insertion. Nodes are only
        ## mutated by this engine and write_node() refreshes the entry, so the
        ## cached object is the same state the next read would parse.
        self.node_cache = {}
        self.batch_depth = 0
        self.dirty_nodes = {}

    proc _cache_node(self, node):
        let key: String = str(node.block_addr)
        if not dict_has(self.node_cache, key):
            if len(dict_keys(self.node_cache)) >= 512:
                dict_delete(self.node_cache, dict_keys(self.node_cache)[0])
        self.node_cache[key] = node

    proc read_node(self, block_addr: Int):
        let key: String = str(block_addr)
        if self.batch_depth > 0 and dict_has(self.dirty_nodes, key):
            return self.dirty_nodes[key]
        let data = self.allocator.read_block(block_addr)
        if dict_has(self.node_cache, key):
            let cached = self.node_cache[key]
            if cached.source_hash == crc32c_native(data):
                return cached
        let node = BTreeNode()
        node.block_addr = block_addr
        node.deserialize(data)
        node.source_hash = crc32c_native(data)
        self._cache_node(node)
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
        node.valid = true
        if self.batch_depth > 0:
            self.dirty_nodes[str(node.block_addr)] = node
            self._cache_node(node)
            return
        let data = node.serialize()
        self.allocator.write_block(node.block_addr, data)
        ## A node built in memory never ran deserialize(), so its valid flag is
        ## still the constructor's false. The old guard re-read every root from
        ## disk and got a valid node back; once reads are cached, an unmarked
        ## fresh root looked damaged and insert rebuilt the tree on the next
        ## write.
        node.source_hash = crc32c_native(data)
        self._cache_node(node)

    proc begin_batch(self):
        self.batch_depth = self.batch_depth + 1

    proc end_batch(self):
        if self.batch_depth <= 0:
            return
        self.batch_depth = self.batch_depth - 1
        if self.batch_depth > 0:
            return
        let dirty = self.dirty_nodes
        self.dirty_nodes = {}
        for key in dict_keys(dirty):
            let node = dirty[key]
            let data = node.serialize()
            self.allocator.write_block(node.block_addr, data)
            node.valid = true
            node.source_hash = crc32c_native(data)
            self._cache_node(node)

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
        if node.num_items <= 1:
            return false
        if node.is_leaf:
            ## A replaced value leaves its old bytes in data_area until
            ## compaction. Serialization writes the whole area, not just the
            ## live bytes, so a node whose live values fit can still serialize
            ## past one block and be truncated by the allocator. Reclaim the
            ## dead bytes before making the size decision; if the compacted
            ## node still does not fit, split it.
            var size: Int = 24 * node.num_items + bytes_len(node.data_area)
            if 40 + size > BTREE_NODE_SIZE:
                node.compact_data_area()
                size = 24 * node.num_items + bytes_len(node.data_area)
            return 40 + size > BTREE_NODE_SIZE
        return 40 + 32 * node.num_items > BTREE_NODE_SIZE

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

        new_node.data_area = bytes_slice(node.data_area, 0, bytes_len(node.data_area))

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
            return bytes_slice(curr_node.data_area,
                               item.data_offset,
                               item.data_offset + item.data_size)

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
                let val = bytes_slice(leaf.data_area,
                                      item.data_offset,
                                      item.data_offset + item.data_size)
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
        ## Read the root once. The old guard called root_is_readable(), which
        ## read and deserialized the same block that the walk below immediately
        ## reads again -- doubling the root cost of every insert.
        var root_node = nil
        if self.root_block != 0:
            root_node = self.read_node(self.root_block)
        if self.root_block == 0 or not root_node.valid:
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
        let old_root_addr: Int = self.root_block
        var current = self.cow_node(root_node)
        self.root_block = current.block_addr
        var pending_write: Bool = current.block_addr != old_root_addr

        while not current.is_leaf:
            let idx = current.search(key)
            var child_idx = idx
            if child_idx == current.num_items:
                child_idx = child_idx - 1
            elif child_idx > 0 and current.pointers[child_idx].key.compare(key) > 0:
                child_idx = child_idx - 1
            push(path, [current, child_idx, pending_write])

            let old_addr: Int = current.pointers[child_idx].block_addr
            let child = self.cow_node(self.read_node(old_addr))
            pending_write = child.block_addr != old_addr
            if pending_write:
                current.pointers[child_idx].block_addr = child.block_addr
                current.pointers[child_idx].generation = child.generation
                path[len(path) - 1][2] = true
            current = child

        current.insert(key, data)

        while self.needs_split(current):
            ## One split is not always enough. The halves are chosen by size,
            ## but a badly distributed node can still leave its right part over
            ## the limit. Keep splitting the remaining (left) part until it
            ## fits, and carry every right-hand piece up to the parent. The old
            ## code split once and wrote both halves unconditionally; a half
            ## still larger than a block was then silently truncated by the
            ## block write, which is how a directory inode came back empty.
            var pieces = []
            var fix = current
            var leftmost: Bool = true
            while self.needs_split(fix) and fix.num_items > 1:
                let split = fix.split(fix.split_index())
                split.node.block_addr = self.allocator.alloc_block()
                if leftmost:
                    current = fix
                    leftmost = false
                else:
                    pieces[len(pieces) - 1][1] = fix
                push(pieces, [split.median_key, split.node])
                ## The right half may still be too large; split it as well
                ## before it is handed to the parent, or it would be written
                ## truncated just like the old single-split path.
                fix = split.node

            self.write_node(current)
            var pi = 0
            while pi < len(pieces):
                self.write_node(pieces[pi][1])
                pi = pi + 1

            if len(path) == 0:
                let new_root = BTreeNode()
                new_root.is_leaf = false
                new_root.level = current.level + 1
                new_root.generation = self.current_generation
                new_root.block_addr = self.allocator.alloc_block()
                push(new_root.pointers, BTreePointer(BTreeKey(0, 0, 0), current.block_addr, self.current_generation))
                pi = 0
                while pi < len(pieces):
                    push(new_root.pointers, BTreePointer(pieces[pi][0], pieces[pi][1].block_addr, self.current_generation))
                    pi = pi + 1
                new_root.num_items = len(pieces) + 1
                self.write_node(new_root)
                self.root_block = new_root.block_addr
                return

            let p_info = pop(path)
            let parent = p_info[0]
            let insert_at = p_info[1] + 1
            let old_count = parent.num_items
            let add_count = len(pieces)
            while len(parent.pointers) < old_count + add_count:
                push(parent.pointers, parent.pointers[len(parent.pointers) - 1])
            var k = old_count - 1
            while k >= insert_at:
                parent.pointers[k + add_count] = parent.pointers[k]
                k = k - 1
            pi = 0
            while pi < add_count:
                parent.pointers[insert_at + pi] = BTreePointer(pieces[pi][0], pieces[pi][1].block_addr, self.current_generation)
                pi = pi + 1
            parent.num_items = old_count + add_count

            current = parent

        self.write_node(current)
        while len(path) > 0:
            let p_info = pop(path)
            if p_info[2]:
                self.write_node(p_info[0])

    proc delete(self, key):
        if self.root_block == 0:
            return

        var path = []
        let old_root_addr: Int = self.root_block
        var current = self.cow_node(self.read_node(self.root_block))
        self.root_block = current.block_addr
        var pending_write: Bool = current.block_addr != old_root_addr

        while not current.is_leaf:
            let idx = current.search(key)
            var child_idx = idx
            if child_idx == current.num_items:
                child_idx = child_idx - 1
            elif child_idx > 0 and current.pointers[child_idx].key.compare(key) > 0:
                child_idx = child_idx - 1
            push(path, [current, child_idx, pending_write])

            let old_addr: Int = current.pointers[child_idx].block_addr
            let child = self.cow_node(self.read_node(old_addr))
            pending_write = child.block_addr != old_addr
            if pending_write:
                current.pointers[child_idx].block_addr = child.block_addr
                current.pointers[child_idx].generation = child.generation
                path[len(path) - 1][2] = true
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
