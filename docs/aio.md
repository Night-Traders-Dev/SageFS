# Async I/O Engine
**Module:** [`src/aio.sage`](../src/aio.sage) · **Phase:** 5 (Performance) · **Status:** ✅ Queue topology implemented; no device overlap

## Purpose
Queues I/O requests in per-CPU, per-priority rings so a lower layer can submit
without allocating or taking a lock. The engine is still synchronous: `poll()`
drains the rings and marks requests complete. There is no io_uring integration
and no worker thread in this runtime, so the module does not overlap device
I/O. What is real is the bounded hot path and the queue topology a threaded or
interrupt-driven completion source can use unchanged.

## Design
`AsyncIOEngine(shards = 8, depth = 256)` creates `shards` independent queues,
each with three fixed-size rings (priority 0 is highest). Every ring is a
single-producer/single-consumer circular buffer:

- Submission writes the request at `tail` and advances it. The producer owns
  `tail`; the consumer owns `head`.
- A full ring refuses the request with `-1` instead of growing an Array. The
  engine counts it in `stats["dropped"]`.
- `poll(cpu_id)` drains one shard; `poll()` drains every shard, priorities high
  to low within each shard.
- `get_completions(cpu_id)` drains completed requests per shard.
- Submitting with `cpu_id >= 0` pins a request to that queue. A negative id
  round-robins across shards, which spreads work when the caller has no CPU
  affinity.

The SPSC split is what makes the rings lock-free. Pinning one submitting thread
and one polling thread to the same shard is the intended deployment; no mutex
exists on either side. Because this runtime is single-threaded, the operations
are currently serialized by the caller anyway.

## API
| Method | Description |
|--------|-------------|
| `submit_read(lba, length, priority, cpu_id = -1) -> Int` | Queue a read; request id or -1 when the ring is full |
| `submit_write(lba, data, priority, cpu_id = -1) -> Int` | Queue a write; request id or -1 when the ring is full |
| `poll(cpu_id = -1) -> Int` | Complete queued requests, one shard or all |
| `get_completions(cpu_id = -1) -> Array` | Drain completions, one shard or all |
| `pending_count(cpu_id = -1) -> Int` | Queued requests, one shard or all |
| `get_stats() -> Dict` | Counters plus `shards`, `ring_depth`, `completed`, `dropped` |

## Limits
- **Not asynchronous.** `poll()` is instant; no request waits on a device.
- **Not in the file I/O path.** The VFS reads and writes blocks directly;
  nothing submits to this engine yet.
- **No threads or io_uring.** True parallelism needs a kernel or native
  completion source; the rings are the part that does not need to change when
  one arrives.

## Related
[allocator.md](allocator.md) · [cache.md](cache.md)
