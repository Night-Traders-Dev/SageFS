## aio.sage — Async I/O queue topology
##
## The engine is a set of per-CPU, per-priority single-producer/single-consumer
## ring buffers. Submission never takes a lock and never grows an Array: a slot
## is written at `tail`, the tail is advanced, and a full ring refuses the
## request instead of allocating. A caller that pins a shard to one submitting
## thread and polls from its consumer has the usual SPSC safety without a mutex.
##
## There are still no threads and no io_uring in this runtime. The value here is
## the queue topology and bounded hot path: when a lower layer grows real
## completion sources, it can use these rings unchanged. `poll()` is what drains
## completions today; it does not make device I/O overlap.

let AIO_PRIORITIES: Int = 3

class IORequest:
    proc init(self, req_id: Int, lba: Int, data: Bytes, op: String, priority: Int):
        self.req_id = req_id
        self.lba = lba
        self.data = data
        self.op = op
        self.priority = priority
        self.shard = 0
        self.completed = false
        self.error = false

class AsyncIOEngine:
    ## `shards` is the number of per-CPU queues and `depth` the fixed number of
    ## slots in each priority ring. A depth of 256 per priority per shard is
    ## 3072 in-flight requests at eight shards, which is far past what this
    ## synchronous engine will ever accumulate.
    proc init(self, shards: Int = 8, depth: Int = 256):
        if shards < 1:
            shards = 1
        if depth < 1:
            depth = 1
        self.shard_count = shards
        self.ring_depth = depth
        self.shards = []
        var s = 0
        while s < shards:
            let shard = {}
            var rings: Array = []
            var heads: Array = []
            var tails: Array = []
            var counts: Array = []
            var p = 0
            while p < AIO_PRIORITIES:
                let ring: Array = []
                var slot = 0
                while slot < depth:
                    push(ring, nil)
                    slot = slot + 1
                push(rings, ring)
                push(heads, 0)
                push(tails, 0)
                push(counts, 0)
                p = p + 1
            shard["submit"] = rings
            shard["head"] = heads
            shard["tail"] = tails
            shard["count"] = counts
            shard["completions"] = []
            push(self.shards, shard)
            s = s + 1
        self.next_shard = 0
        self.next_req_id = 1
        self.total_reads = 0
        self.total_writes = 0
        self.bytes_read = 0
        self.bytes_written = 0
        self.completed_requests = 0
        self.dropped_requests = 0
        self.read_ahead_enabled = true
        self.write_back_enabled = true

    proc _pick_shard(self, cpu_id: Int) -> Int:
        ## A negative id means "no affinity": round-robin so a caller that does
        ## not know its CPU still spreads requests instead of hammering shard 0.
        if cpu_id >= 0:
            return cpu_id % self.shard_count
        let chosen: Int = self.next_shard % self.shard_count
        self.next_shard = (chosen + 1) % self.shard_count
        return chosen

    proc _priority(self, priority: Int) -> Int:
        if priority < 0:
            return 0
        if priority >= AIO_PRIORITIES:
            return AIO_PRIORITIES - 1
        return priority

    proc _can_submit(self, shard: Int, priority: Int) -> Bool:
        return self.shards[shard]["count"][priority] < self.ring_depth

    proc _enqueue(self, shard: Int, priority: Int, req):
        let entry = self.shards[shard]
        let tail: Int = entry["tail"][priority]
        entry["submit"][priority][tail] = req
        entry["tail"][priority] = (tail + 1) % self.ring_depth
        entry["count"][priority] = entry["count"][priority] + 1

    proc submit_read(self, lba: Int, length: Int, priority: Int, cpu_id: Int = -1) -> Int:
        let p: Int = self._priority(priority)
        let shard: Int = self._pick_shard(cpu_id)
        if not self._can_submit(shard, p):
            self.dropped_requests = self.dropped_requests + 1
            return -1
        let req = IORequest(self.next_req_id, lba, bytes(), "read", p)
        req.shard = shard
        self.next_req_id = self.next_req_id + 1
        self._enqueue(shard, p, req)
        self.total_reads = self.total_reads + 1
        self.bytes_read = self.bytes_read + length
        return req.req_id

    proc submit_write(self, lba: Int, data: Bytes, priority: Int, cpu_id: Int = -1) -> Int:
        let p: Int = self._priority(priority)
        let shard: Int = self._pick_shard(cpu_id)
        if not self._can_submit(shard, p):
            self.dropped_requests = self.dropped_requests + 1
            return -1
        let req = IORequest(self.next_req_id, lba, data, "write", p)
        req.shard = shard
        self.next_req_id = self.next_req_id + 1
        self._enqueue(shard, p, req)
        self.total_writes = self.total_writes + 1
        self.bytes_written = self.bytes_written + bytes_len(data)
        return req.req_id

    ## Drain one shard, or every shard when `cpu_id` is negative. Priorities are
    ## drained high to low within each shard.
    proc poll(self, cpu_id: Int = -1) -> Int:
        var first: Int = 0
        var last: Int = self.shard_count
        if cpu_id >= 0:
            first = self._pick_shard(cpu_id)
            last = first + 1
        var completed: Int = 0
        var s = first
        while s < last:
            let entry = self.shards[s]
            var p = 0
            while p < AIO_PRIORITIES:
                var count: Int = entry["count"][p]
                while count > 0:
                    let head: Int = entry["head"][p]
                    let req = entry["submit"][p][head]
                    entry["submit"][p][head] = nil
                    entry["head"][p] = (head + 1) % self.ring_depth
                    count = count - 1
                    entry["count"][p] = count
                    req.completed = true
                    push(entry["completions"], req)
                    completed = completed + 1
                p = p + 1
            s = s + 1
        self.completed_requests = self.completed_requests + completed
        return completed

    proc get_completions(self, cpu_id: Int = -1) -> Array:
        var result: Array = []
        var first: Int = 0
        var last: Int = self.shard_count
        if cpu_id >= 0:
            first = cpu_id % self.shard_count
            last = first + 1
        var s = first
        while s < last:
            for req in self.shards[s]["completions"]:
                push(result, req)
            self.shards[s]["completions"] = []
            s = s + 1
        return result

    proc pending_count(self, cpu_id: Int = -1) -> Int:
        var first: Int = 0
        var last: Int = self.shard_count
        if cpu_id >= 0:
            first = cpu_id % self.shard_count
            last = first + 1
        var count: Int = 0
        var s = first
        while s < last:
            var p = 0
            while p < AIO_PRIORITIES:
                count = count + self.shards[s]["count"][p]
                p = p + 1
            s = s + 1
        return count

    proc get_stats(self) -> Dict:
        return {
            "total_reads": self.total_reads,
            "total_writes": self.total_writes,
            "bytes_read": self.bytes_read,
            "bytes_written": self.bytes_written,
            "pending": self.pending_count(),
            "read_ahead": self.read_ahead_enabled,
            "write_back": self.write_back_enabled,
            "shards": self.shard_count,
            "ring_depth": self.ring_depth,
            "completed": self.completed_requests,
            "dropped": self.dropped_requests
        }
