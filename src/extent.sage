import btree

## extent.sage
##
## Implements the SageFS Extent Map for extent-based file allocation.
## This maps logical file offsets to contiguous physical block runs,
## backed by a B+ tree via BTreeEngine.

let MAX_EXTENT_LEN: Int = 1048576
## Pending extent records are operations the write path has already accepted
## but not yet folded into the B+ tree. Flushing every 4096 entries put a
## whole B-tree descent per record on the 4097th 4 KiB write of a random
## workload, even though no caller had asked for durability yet. Bound the
## batch by memory instead; fsync and close still flush it in full.
let PENDING_EXTENT_LIMIT: Int = 65536
let EXTENT_ITEM: Int = 12

class Extent:
    ## Represents a contiguous run of physical blocks allocated to a file
    ## at a specific logical offset.

    proc init(self, file_offset: Int, block_addr: Int, length: Int):
        self.file_offset = file_offset
        self.block_addr = block_addr
        self.length = length

    proc end_offset(self) -> Int:
        return self.file_offset + self.length

    proc serialize(self) -> Bytes:
        ## Serializes the extent into a Bytes object.
        ## Format: 8 bytes file_offset, 8 bytes block_addr, 8 bytes length
        let b = bytes()
        for i in range(8):
            bytes_push(b, (self.file_offset >> (56 - i * 8)) & 0xFF)
        for i in range(8):
            bytes_push(b, (self.block_addr >> (56 - i * 8)) & 0xFF)
        for i in range(8):
            bytes_push(b, (self.length >> (56 - i * 8)) & 0xFF)
        return b


## Serialize extent fields without constructing an Extent. The flush path
## already has the three numbers and only needs the 24-byte record; a wrapper
## object per pending extent would be one more allocation for the GC.
proc extent_bytes(file_offset: Int, block_addr: Int, length: Int) -> Bytes:
    let b = bytes()
    for i in range(8):
        bytes_push(b, (file_offset >> (56 - i * 8)) & 0xFF)
    for i in range(8):
        bytes_push(b, (block_addr >> (56 - i * 8)) & 0xFF)
    for i in range(8):
        bytes_push(b, (length >> (56 - i * 8)) & 0xFF)
    return b


## Read one 8-byte big-endian field from a serialized extent.
proc extent_field(data: Bytes, start: Int) -> Int:
    var value: Int = 0
    var i: Int = start
    while i < start + 8:
        value = (value << 8) | bytes_get(data, i)
        i = i + 1
    return value


proc extent_from_bytes(data: Bytes) -> Extent:
    ## Deserializes a Bytes object into an Extent.
    if bytes_len(data) < 24:
        return nil
    var file_offset: Int = 0
    for i in range(8):
        file_offset = (file_offset << 8) | bytes_get(data, i)
    var block_addr: Int = 0
    for i in range(8):
        block_addr = (block_addr << 8) | bytes_get(data, 8 + i)
    var length: Int = 0
    for i in range(8):
        length = (length << 8) | bytes_get(data, 16 + i)
    return Extent(file_offset, block_addr, length)


class SearchGeResult:
    proc init(self, leaf: btree.BTreeNode, idx: Int):
        self.leaf = leaf
        self.idx = idx


class ExtentTree:
    ## Manages extents for an inode using a B+ tree backed by BTreeEngine.
    ## Extents are keyed by BTreeKey(ino, EXTENT_ITEM, file_offset).

    proc init(self, tree_engine: btree.BTreeEngine, block_size: Int = 4096):
        self.btree = tree_engine
        ## Pending extents are stored in three parallel arrays per inode
        ## (offset, physical block, length) rather than one Extent object per
        ## entry. A 64 MiB sequential write creates thousands of records, and
        ## the wrapper objects were pure GC overhead until flush.
        self.pending = {}
        self.pending_addrs = {}
        self.pending_lengths = {}
        self.pending_starts = {}
        self.pending_unaligned = {}
        self.pending_count = 0
        ## Block size in bytes. Needed because extents are block-granular:
        ## punch_hole() has to convert a byte range into a block-number delta,
        ## and it was adding byte offsets straight to block addresses.
        self.block_size = block_size
        ## The pending maps are keyed by str(ino). Sequential writes hit the
        ## same inode thousands of times, and str() allocates a String every
        ## call, so remember the last key. This is a correctness-neutral cache:
        ## a different inode simply recomputes it.
        self._pending_key_ino = -1
        self._pending_key = ""
        self._pending_entries = nil
        self._pending_addrs = nil
        self._pending_lengths = nil
        self._pending_starts_ready = false

    proc _ino_key(self, ino: Int) -> String:
        if self._pending_key_ino != ino:
            self._pending_key_ino = ino
            self._pending_key = str(ino)
            self._pending_entries = nil
            self._pending_addrs = nil
            self._pending_lengths = nil
            self._pending_starts_ready = false
        return self._pending_key

    ## Build a BTreeKey for an extent at the given inode and file offset.
    proc _key(self, ino: Int, offset: Int) -> btree.BTreeKey:
        return btree.BTreeKey(ino, EXTENT_ITEM, offset)

    ## Number of whole blocks a byte length covers, or -1 when it ends part-way
    ## through a block. Physical adjacency only says anything about the next
    ## block when the run fills every block it names. Comparing a byte length
    ## straight against a block address (the old code did) never matched a
    ## 4096-byte extent whose next block was actually adjacent, so sequential
    ## writes never merged at all.
    proc _full_block_span(self, length: Int) -> Int:
        if self.block_size <= 0 or length <= 0:
            return -1
        if length % self.block_size != 0:
            return -1
        return int(length / self.block_size)

    ## Read item data from a leaf node's data_area.
    proc _read_data(self, leaf: btree.BTreeNode, item: btree.BTreeItem) -> Bytes:
        let val: Bytes = bytes(item.data_size)
        if item.data_size > 0:
            bytes_copy_range(val, 0, leaf.data_area, item.data_offset, item.data_size)
        return val

    ## Find the first leaf item with key >= given key.
    ## Returns SearchGeResult or nil. Traverses the tree with path tracking
    ## to scan across leaf boundaries.
    proc _search_le(self, key: btree.BTreeKey) -> Dict:
        ## Find the last item whose key is strictly less than `key`, returning
        ## {"leaf": leaf, "idx": index} or nil if there is none.
        ##
        ## _search_ge() cannot answer this. It returns the first item with a key >=
        ## the search key, and nil when the key is past every item in the tree --
        ## which is exactly the situation when a new extent is appended past the
        ## end of a file. That made insert_extent()'s left-merge unreachable for
        ## appends, so two physically and logically adjacent extents never merged
        ## when the second was written past the end of the file. The merge tests
        ## that passed all inserted in the middle, where a successor existed for
        ## _search_ge() to return.
        ##
        ## The cost of that is not cosmetic: a file built by repeated appends
        ## accumulated one extent per write instead of merging them, so a GiB
        ## written in 4 KiB chunks grew 262144 extents of 24 bytes plus keys in
        ## the B+ tree, and MAX_EXTENT_LEN never got a chance to cap anything.
        if self.btree.root_block == 0:
            return nil

        var path = []
        var node = self.btree.read_node(self.btree.root_block)
        while not node.is_leaf:
            var idx = node.search(key)
            if idx >= node.num_items:
                idx = node.num_items - 1
            elif idx > 0 and node.pointers[idx].key.compare(key) > 0:
                idx = idx - 1
            if idx < 0 or idx >= len(node.pointers):
                return nil
            push(path, [node, idx])
            node = self.btree.read_node(node.pointers[idx].block_addr)

        ## node is the leaf that would hold the key. The predecessor is the item
        ## before the insertion point, unless the insertion point is the start of
        ## this leaf, in which case it is the last item of the previous leaf.
        var pos = node.search(key)
        if pos > 0:
            return {"leaf": node, "idx": pos - 1}
        while len(path) > 0:
            let entry = pop(path)
            let parent = entry[0]
            let child_idx = entry[1]
            if child_idx - 1 < 0:
                continue
            let prev_leaf = self.btree.read_node(parent.pointers[child_idx - 1].block_addr)
            if prev_leaf.num_items > 0:
                return {"leaf": prev_leaf, "idx": prev_leaf.num_items - 1}
        return nil

    proc _search_ge(self, key: btree.BTreeKey):
        if self.btree.root_block == 0:
            return nil

        var path = []

        var node = self.btree.read_node(self.btree.root_block)
        while not node.is_leaf:
            var idx = node.search(key)
            if idx >= node.num_items:
                idx = node.num_items - 1
            elif idx > 0 and node.pointers[idx].key.compare(key) > 0:
                idx = idx - 1
            push(path, [node, idx])
            node = self.btree.read_node(node.pointers[idx].block_addr)

        let idx = node.search(key)
        if idx < node.num_items:
            return SearchGeResult(node, idx)

        # Key >= all items in this leaf. Walk up the path to
        # find the next leaf with any items.
        while len(path) > 0:
            let entry = pop(path)
            let parent = entry[0]
            let child_idx = entry[1]
            var next_c = child_idx + 1
            while next_c < parent.num_items:
                var next_node = self.btree.read_node(parent.pointers[next_c].block_addr)
                while not next_node.is_leaf:
                    next_node = self.btree.read_node(next_node.pointers[0].block_addr)
                if next_node.num_items > 0:
                    return SearchGeResult(next_node, 0)
                next_c = next_c + 1

        return nil

    ## Does the inode have at least one extent?
    ##
    ## write() asks this on every write to decide whether a small file may stay
    ## inline. It used to call _collect_extents(), which walks and decodes every
    ## extent in the file; that made appending to an N-extent file O(N) per
    ## write and the whole append loop O(N^2). An indexed search for the first
    ## possible key answers the same question in O(log N).
    proc has_extents(self, ino: Int) -> Bool:
        let pending_key: String = self._ino_key(ino)
        let pending_entries = self.pending[pending_key]
        if pending_entries != nil and len(pending_entries) > 0:
            return true
        if self.btree.root_block == 0:
            return false
        let sgr = self._search_ge(self._key(ino, 0))
        if sgr == nil:
            return false
        let item = sgr.leaf.items[sgr.idx]
        return item.key.object_id == ino and item.key.type == EXTENT_ITEM

    ## Collect all extents for the given inode.
    ## Walk the leaves from an inode's first extent, collecting either the
    ## decoded extents or their keys.
    ##
    ## The previous implementation called _search_ge() once per extent. Each of
    ## those descends from the root, allocates a BTreeKey and a SearchGeResult,
    ## and then throws the path away -- so materialising a 4096-extent file cost
    ## 4096 root-to-leaf walks. Keep the descent path instead and step across
    ## leaves, which visits each leaf in the inode's key range once.
    proc _scan_inode(self, ino: Int, want_extents: Bool):
        var out = []
        if self.btree.root_block == 0:
            return out
        let key = self._key(ino, 0)
        var path = []
        var node = self.btree.read_node(self.btree.root_block)
        while not node.is_leaf:
            if len(node.pointers) == 0:
                return out
            var idx = node.search(key)
            if idx >= node.num_items:
                idx = node.num_items - 1
            elif idx > 0 and node.pointers[idx].key.compare(key) > 0:
                idx = idx - 1
            if idx < 0 or idx >= len(node.pointers):
                return out
            push(path, [node, idx])
            node = self.btree.read_node(node.pointers[idx].block_addr)
        var idx = node.search(key)
        while node != nil:
            while idx < node.num_items:
                let item = node.items[idx]
                if item.key.object_id > ino:
                    return out
                if item.key.object_id == ino and item.key.type == EXTENT_ITEM:
                    if want_extents:
                        let ext = extent_from_bytes(self._read_data(node, item))
                        if ext != nil:
                            push(out, ext)
                    else:
                        push(out, item.key)
                idx = idx + 1
            ## The current leaf is exhausted. Move to the next sibling at the
            ## deepest level that has one, then descend its left spine.
            node = nil
            while len(path) > 0:
                let level: Int = len(path) - 1
                let parent = path[level][0]
                let next_idx: Int = path[level][1] + 1
                if next_idx < parent.num_items:
                    path[level][1] = next_idx
                    var nxt = self.btree.read_node(parent.pointers[next_idx].block_addr)
                    while not nxt.is_leaf:
                        if len(nxt.pointers) == 0:
                            nxt = nil
                            break
                        push(path, [nxt, 0])
                        nxt = self.btree.read_node(nxt.pointers[0].block_addr)
                    if nxt != nil:
                        node = nxt
                        idx = 0
                    break
                pop(path)
        return out

    proc _collect_extents(self, ino: Int):
        self.flush()
        return self._scan_inode(ino, true)

    ## Delete all extents for the given inode from the B-tree.
    proc _delete_extents(self, ino: Int):
        self.flush()
        let keys = self._scan_inode(ino, false)
        for k in keys:
            self.btree.delete(k)

    ## Insert an extent, merging with physically and logically
    ## adjacent extents where possible.
    proc insert_extent(self, ino: Int, file_offset: Int, block_addr: Int, length: Int,
                        allow_merge: Bool = true):
        ## allow_merge=false keeps one block per record, which is what deduplication
        ## needs. An extent normally describes a *run*: length bytes from block_addr
        ## map to consecutive physical blocks. That holds only while the file owns
        ## those blocks. A shared block sits wherever the first copy of that content
        ## landed, so a run through it points at whatever happens to follow -- another
        ## file's data. Callers that may share pass false and get single-block
        ## extents, at the cost of a record per block.
        if length <= 0:
            return
        if length > MAX_EXTENT_LEN:
            length = MAX_EXTENT_LEN

        if not allow_merge:
            self.flush()
            self._insert_extent_now(ino, file_offset, block_addr, length, false)
            return true

        let bs: Int = self.block_size
        var pending_key: String = self._pending_key
        if self._pending_key_ino != ino:
            self._pending_key_ino = ino
            pending_key = str(ino)
            self._pending_key = pending_key
            self._pending_entries = nil
            self._pending_addrs = nil
            self._pending_lengths = nil
            self._pending_starts_ready = false
        var offsets = self._pending_entries
        if offsets == nil:
            if not dict_has(self.pending, pending_key):
                self.pending[pending_key] = []
                self.pending_addrs[pending_key] = []
                self.pending_lengths[pending_key] = []
                ## The start-offset index is built on first lookup. Sequential
                ## appends never look a pending extent up again before flush, and
                ## building it eagerly cost one str() and one dict insert per
                ## 4 KiB block.
                self.pending_starts[pending_key] = nil
                self._pending_starts_ready = false
                self.pending_unaligned[pending_key] = false
            offsets = self.pending[pending_key]
            self._pending_entries = offsets
            self._pending_addrs = self.pending_addrs[pending_key]
            self._pending_lengths = self.pending_lengths[pending_key]
        let addrs = self._pending_addrs
        let lengths = self._pending_lengths
        let count: Int = len(offsets)
        if count > 0:
            let li: Int = count - 1
            let last_len: Int = lengths[li]
            let last_off: Int = offsets[li]
            var left_blocks: Int = -1
            if bs > 0 and last_len > 0 and last_len % bs == 0:
                left_blocks = int(last_len / bs)
            if left_blocks >= 0 and last_off + last_len == file_offset and addrs[li] + left_blocks == block_addr:
                if last_len + length <= MAX_EXTENT_LEN:
                    let merged_len: Int = last_len + length
                    lengths[li] = merged_len
                    if bs > 0 and (length % bs != 0 or merged_len % bs != 0):
                        self.pending_unaligned[pending_key] = true
                    return true
        push(offsets, file_offset)
        push(addrs, block_addr)
        push(lengths, length)
        if self._pending_starts_ready:
            let starts = self.pending_starts[pending_key]
            starts[str(file_offset)] = count
        if bs > 0 and (file_offset % bs != 0 or length % bs != 0):
            self.pending_unaligned[pending_key] = true
        let next_count: Int = self.pending_count + 1
        self.pending_count = next_count
        if next_count >= PENDING_EXTENT_LIMIT:
            self.flush()
        return true

    proc flush(self):
        if len(dict_keys(self.pending)) == 0:
            return
        let batches = self.pending
        let batch_addrs = self.pending_addrs
        let batch_lengths = self.pending_lengths
        ## Pending extents are stored in three parallel arrays per inode
        ## (offset, physical block, length) rather than one Extent object per
        ## entry. A 64 MiB sequential write creates thousands of records, and
        ## the wrapper objects were pure GC overhead until flush.
        self.pending = {}
        self.pending_addrs = {}
        self.pending_lengths = {}
        self.pending_starts = {}
        self.pending_unaligned = {}
        self.pending_count = 0
        self._pending_entries = nil
        self._pending_addrs = nil
        self._pending_lengths = nil
        self._pending_starts_ready = false
        self.btree.begin_batch()
        for key in dict_keys(batches):
            let ino: Int = tonumber(key)
            let offsets = batches[key]
            let addrs = batch_addrs[key]
            let lengths = batch_lengths[key]
            var ei: Int = 0
            while ei < len(offsets):
                self._insert_extent_now(ino, offsets[ei], addrs[ei], lengths[ei], true)
                ei = ei + 1
        self.btree.end_batch()

    proc _insert_extent_now(self, ino: Int, file_offset: Int, block_addr: Int, length: Int,
                            allow_merge: Bool):
        if not allow_merge:
            self.btree.insert(self._key(ino, file_offset),
                              extent_bytes(file_offset, block_addr, length))
            return

        let new_key = self._key(ino, file_offset)
        let nb = self._search_neighbors(new_key)
        ## Copy the neighbour fields before deleting anything. A node that is
        ## already part of the current generation is mutated in place by delete,
        ## so an index into its items is only valid until the first delete.
        ##
        ## Parse the three integers rather than materialising Extent wrappers:
        ## a flush inserts thousands of records, and two throwaway objects per
        ## record was pure GC traffic.
        var has_left: Bool = false
        var left_off: Int = 0
        var left_addr: Int = 0
        var left_len: Int = 0
        var has_right: Bool = false
        var right_off: Int = 0
        var right_addr: Int = 0
        var right_len: Int = 0
        var exact_found = nb["exact"] != nil
        if nb["prev"] != nil:
            let p_leaf = nb["prev"]["leaf"]
            let p_item = p_leaf.items[nb["prev"]["idx"]]
            if p_item.key.object_id == ino and p_item.key.type == EXTENT_ITEM:
                let p_data = self._read_data(p_leaf, p_item)
                left_off = extent_field(p_data, 0)
                left_addr = extent_field(p_data, 8)
                left_len = extent_field(p_data, 16)
                has_left = true
        if nb["next"] != nil:
            let n_leaf = nb["next"]["leaf"]
            let n_item = n_leaf.items[nb["next"]["idx"]]
            if n_item.key.object_id == ino and n_item.key.type == EXTENT_ITEM:
                let n_data = self._read_data(n_leaf, n_item)
                right_off = extent_field(n_data, 0)
                right_addr = extent_field(n_data, 8)
                right_len = extent_field(n_data, 16)
                has_right = true

        if has_left:
            let left_blocks: Int = self._full_block_span(left_len)
            if left_blocks >= 0 and left_off + left_len == file_offset and left_addr + left_blocks == block_addr:
                if left_len + length <= MAX_EXTENT_LEN:
                    file_offset = left_off
                    block_addr = left_addr
                    length = left_len + length

        var merge_right = false
        if has_right:
            let run_blocks: Int = self._full_block_span(length)
            if right_off > file_offset:
                if run_blocks >= 0 and file_offset + length == right_off and block_addr + run_blocks == right_addr:
                    if length + right_len <= MAX_EXTENT_LEN:
                        merge_right = true

        if exact_found:
            self.btree.delete(new_key)
        if merge_right:
            self.btree.delete(self._key(ino, right_off))
            length = length + right_len

        # Insert at the left extent's key when merged, which replaces its old
        # record, otherwise at the original offset.
        let final_key = self._key(ino, file_offset)
        self.btree.insert(final_key, extent_bytes(file_offset, block_addr, length))

    ## Find the item immediately before and after `key` in one tree descent.
    ##
    ## insert_extent() used to answer this with up to three separate searches:
    ## one for an exact-key match, one for the predecessor, and one for the
    ## successor. Each descent re-reads the root and every internal node. The
    ## three questions are all about one position in the key order, so one walk
    ## can answer them.
    ##
    ## `_adjacent_leaf()` walks back up the recorded path and descends to the
    ## first non-empty leaf on that side. That matters once the tree has more
    ## than one level: the old predecessor helper treated a sibling internal
    ## node as if it were a leaf.
    proc _adjacent_leaf(self, path, step: Int):
        var level: Int = len(path) - 1
        while level >= 0:
            let parent = path[level][0]
            let child_idx = path[level][1]
            var sib: Int = child_idx + step
            while sib >= 0 and sib < parent.num_items:
                var node = self.btree.read_node(parent.pointers[sib].block_addr)
                while not node.is_leaf:
                    if len(node.pointers) == 0:
                        break
                    var pick: Int = 0
                    if step < 0:
                        pick = len(node.pointers) - 1
                    node = self.btree.read_node(node.pointers[pick].block_addr)
                if node.is_leaf and node.num_items > 0:
                    return node
                sib = sib + step
            level = level - 1
        return nil

    proc _search_neighbors(self, key) -> Dict:
        var result = {"prev": nil, "exact": nil, "next": nil}
        if self.btree.root_block == 0:
            return result

        var path = []
        var node = self.btree.read_node(self.btree.root_block)
        while not node.is_leaf:
            if len(node.pointers) == 0:
                return result
            var idx = node.search(key)
            if idx >= node.num_items:
                idx = node.num_items - 1
            elif idx > 0 and node.pointers[idx].key.compare(key) > 0:
                idx = idx - 1
            if idx < 0 or idx >= len(node.pointers):
                return result
            push(path, [node, idx])
            node = self.btree.read_node(node.pointers[idx].block_addr)

        let pos = node.search(key)
        if pos > 0:
            result["prev"] = {"leaf": node, "idx": pos - 1}
        else:
            let left = self._adjacent_leaf(path, -1)
            if left != nil:
                result["prev"] = {"leaf": left, "idx": left.num_items - 1}

        var next_idx: Int = pos
        if pos < node.num_items and node.items[pos].key.compare(key) == 0:
            result["exact"] = {"leaf": node, "idx": pos}
            next_idx = pos + 1
        if next_idx < node.num_items:
            result["next"] = {"leaf": node, "idx": next_idx}
        else:
            let right = self._adjacent_leaf(path, 1)
            if right != nil:
                result["next"] = {"leaf": right, "idx": 0}
        return result

    ## Look up the extent containing the given logical file offset.
    ## Returns the Extent, or nil if no extent maps to the offset.
    proc lookup_extent(self, ino: Int, file_offset: Int) -> Extent:
        let pending_key: String = self._ino_key(ino)
        if dict_has(self.pending, pending_key):
            let offsets = self.pending[pending_key]
            let addrs = self.pending_addrs[pending_key]
            let lengths = self.pending_lengths[pending_key]
            var starts = self.pending_starts[pending_key]
            if starts == nil:
                ## First lookup into this batch: build the offset index from the
                ## entries inserted so far, then keep it current.
                starts = {}
                var si: Int = 0
                while si < len(offsets):
                    starts[str(offsets[si])] = si
                    si = si + 1
                self.pending_starts[pending_key] = starts
                self._pending_starts_ready = true
            let start_key: String = str(file_offset)
            let start_idx = starts[start_key]
            if start_idx != nil:
                return Extent(offsets[start_idx], addrs[start_idx], lengths[start_idx])
            var scan_pending: Bool = true
            if self.block_size > 0 and file_offset % self.block_size == 0:
                if not self.pending_unaligned[pending_key]:
                    scan_pending = false
            if scan_pending:
                var pi: Int = len(offsets) - 1
                while pi >= 0:
                    if offsets[pi] <= file_offset and offsets[pi] + lengths[pi] > file_offset:
                        return Extent(offsets[pi], addrs[pi], lengths[pi])
                    pi = pi - 1
        if self.btree.root_block == 0:
            return nil
        let sgr = self._search_ge(self._key(ino, file_offset))
        if sgr == nil:
            ## No extent *starts* at or after file_offset, so the only candidate is
            ## the last extent, which may well contain the offset.
            ##
            ## This returned nil outright. The common case of "which extent holds
            ## offset X" is a lookup into the middle or tail of the last stored
            ## extent -- an offset past every extent's start key -- and every one
            ## of those reported "no such extent" for a file that plainly had one.
            ## The successor branch below only runs when _search_ge() found a
            ## successor to point at, so the tail of the file was unreachable
            ## through this call.
            let prev_loc = self._search_le(self._key(ino, file_offset))
            if prev_loc == nil:
                return nil
            let pleaf = prev_loc["leaf"]
            let pidx = prev_loc["idx"]
            if pidx >= 0 and pidx < pleaf.num_items:
                let pitem = pleaf.items[pidx]
                if pitem.key.object_id == ino and pitem.key.type == EXTENT_ITEM:
                    let pext = extent_from_bytes(self._read_data(pleaf, pitem))
                    if pext.file_offset <= file_offset and pext.end_offset() > file_offset:
                        return pext
            return nil
        let leaf = sgr.leaf
        let idx = sgr.idx

        # Check the item at idx (first extent with start >= file_offset)
        if idx < leaf.num_items:
            let item = leaf.items[idx]
            if item.key.object_id == ino and item.key.type == EXTENT_ITEM:
                let ext = extent_from_bytes(self._read_data(leaf, item))
                if ext.file_offset <= file_offset and ext.end_offset() > file_offset:
                    return ext

        # Check the previous extent (starts before file_offset)
        if idx > 0:
            let prev_item = leaf.items[idx - 1]
            if prev_item.key.object_id == ino and prev_item.key.type == EXTENT_ITEM:
                let prev_ext = extent_from_bytes(self._read_data(leaf, prev_item))
                if prev_ext.file_offset <= file_offset and prev_ext.end_offset() > file_offset:
                    return prev_ext

        return nil

    ## replace_block — Re-point the block containing `file_offset` at a new
    ## physical block, preserving the rest of the extent.
    ##
    ## Copy-on-write used to call insert_extent() directly. When the edit landed
    ## in the first block of a multi-block extent, insert_extent() found the key
    ## at exactly that file offset -- the run's own start -- deleted the whole
    ## run, and inserted a single-block record. Every later block in the run lost
    ## its mapping, so editing the start of a shared 64 KiB file truncated it to
    ## 4 KiB with no error. Splitting the extent into prefix / replacement /
    ## suffix keeps the remaining blocks mapped.
    proc replace_block(self, ino: Int, file_offset: Int, new_block_addr: Int) -> Bool:
        self.flush()
        let ext = self.lookup_extent(ino, file_offset)
        if ext == nil or self.block_size <= 0:
            return false
        let bs: Int = self.block_size
        let delta: Int = file_offset - ext.file_offset
        let idx: Int = int(delta / bs)
        let block_start: Int = ext.file_offset + idx * bs
        var take: Int = bs
        if ext.length - idx * bs < take:
            take = ext.length - idx * bs
        if take <= 0:
            return false
        let suffix_len: Int = ext.length - idx * bs - take
        self.btree.delete(self._key(ino, ext.file_offset))
        if block_start > ext.file_offset:
            self.insert_extent(ino, ext.file_offset, ext.block_addr,
                               block_start - ext.file_offset, false)
        self.insert_extent(ino, block_start, new_block_addr, take, false)
        if suffix_len > 0:
            self.insert_extent(ino, block_start + take,
                               ext.block_addr + idx + 1, suffix_len, false)
        return true

    ## Replace the entire extent map for `ino` with `extents`.
    ##
    ## truncate() and punch_hole() both compute a complete replacement list and
    ## call this. It did not exist, so both raised at runtime -- which meant
    ## punch_hole(), the operation a filesystem uses to release blocks, freed
    ## nothing and truncate() could not shrink a file. The extent map was left
    ## describing the old size either way.
    ##
    ## Existing keys are collected before any deletion: mutating a B+ tree while
    ## walking it invalidates the leaf pointer and index the walk is reading from.
    ## Insertion goes back through insert_extent() so the usual adjacent-extent
    ## merging still applies.
    ##
    ## Blocks dropped by the caller are NOT returned to the allocator -- the tree
    ## holds only a BTreeEngine and no allocator reference, so there is nowhere to
    ## free them to. The map stops referencing them, so they are leaked until the
    ## segment is reused. Wiring an allocator through is separate work; what
    ## matters here is that the map itself is now correct.
    proc _write_extents(self, ino: Int, extents):
        let existing = self._collect_extents(ino)
        for e in existing:
            self.btree.delete(self._key(ino, e.file_offset))
        for e in extents:
            if e.length > 0:
                self.insert_extent(ino, e.file_offset, e.block_addr, e.length)

    ## Truncate extents to a new smaller file size.
    ## Removes extents past new_size and truncates any straddling extent.
    proc truncate(self, ino: Int, new_size: Int):
        var extents = self._collect_extents(ino)
        var result = []
        for e in extents:
            if e.file_offset >= new_size:
                continue
            if e.end_offset() > new_size:
                e.length = new_size - e.file_offset
            push(result, e)
        self._write_extents(ino, result)

    ## Punch a hole (deallocate blocks) in the extent map for the
    ## given range. Splits extents if the hole falls in the middle.
    ##
    ## Block arithmetic here is in blocks. It used to add the byte trim straight
    ## to a block address, so punching 1024..3072 in a file whose first extent
    ## started at block 240 produced a tail extent at block 3312 -- a block
    ## number pointing at unrelated data.
    ##
    ## The caller must pass a block-aligned range. Extents are block-granular --
    ## file_offset and length are both multiples of the block size -- so a
    ## sub-block hole cannot be represented in this model and is not rounded for
    ## you. A byte-granular extent model is the real fix.
    proc punch_hole(self, ino: Int, offset: Int, length: Int):
        if length <= 0:
            return
        let bs = self.block_size
        if bs <= 0:
            return
        let hole_offset = offset
        let hole_end = offset + length
        var extents = self._collect_extents(ino)
        var result = []

        for e in extents:
            # Case 1: Extent completely swallowed by the hole
            if e.file_offset >= hole_offset and e.end_offset() <= hole_end:
                continue
            # Case 2: Hole overlaps the beginning of the extent
            elif e.file_offset >= hole_offset and e.file_offset < hole_end and e.end_offset() > hole_end:
                let trim = hole_end - e.file_offset
                e.file_offset = hole_end
                ## Blocks, not bytes.
                e.block_addr = e.block_addr + (trim / bs)
                e.length = e.length - trim
                push(result, e)
            # Case 3: Hole overlaps the end of the extent
            elif e.file_offset < hole_offset and e.end_offset() > hole_offset and e.end_offset() <= hole_end:
                e.length = hole_offset - e.file_offset
                push(result, e)
            # Case 4: Hole splits the extent into two pieces
            elif e.file_offset < hole_offset and e.end_offset() > hole_end:
                let orig_end = e.end_offset()
                let orig_block = e.block_addr
                let orig_off = e.file_offset
                # First piece (before the hole)
                e.length = hole_offset - e.file_offset
                push(result, e)
                # Second piece (after the hole)
                let second_length = orig_end - hole_end
                let second_block = orig_block + ((hole_end - orig_off) / bs)
                push(result, Extent(hole_end, second_block, second_length))
            else:
                push(result, e)

        self._write_extents(ino, result)


class ExtentAllocator:
    ## Coordinates with a lower-level BlockAllocator to request
    ## contiguous runs of blocks for file data.

    proc init(self, block_allocator: Any):
        self.block_allocator = block_allocator

    proc allocate_run(self, temperature: String, count: Int):
        ## Allocates `count` blocks, ideally as a single extent, but may
        ## return multiple if contiguous space isn't available.
        var allocated: Array[Extent] = []
        var remaining = count
        var current_offset = 0

        while remaining > 0:
            var request_count = remaining
            if request_count > MAX_EXTENT_LEN:
                request_count = MAX_EXTENT_LEN

            ## Extents address physical blocks, so a data allocation here does
            ## not need a NAT entry.
            let start_block: Int = self.block_allocator.allocate_data_physical(temperature)
            if start_block < 0:
                break

            let actual_count = 1

            let ext = Extent(current_offset, start_block, actual_count)
            push(allocated, ext)

            remaining = remaining - actual_count
            current_offset = current_offset + actual_count

        return allocated
