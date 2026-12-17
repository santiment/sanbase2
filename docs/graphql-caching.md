# GraphQL Caching: How It Works and How to Test It

The GraphQL API caches resolver results per field: `cache_resolve` (in
`SanbaseWeb.Graphql.Cache`) wraps Absinthe resolvers, and the storage layer is
Cachex, wrapped by three small modules:

- `SanbaseWeb.Graphql.CachexProvider` — get/store/get_or_store on top of
  Cachex, value compression, TTLs
- `SanbaseWeb.Graphql.CachexBoundEnforcer` — hard entry-count bound
- `SanbaseWeb.Graphql.CacheMonitor` — stats logging + byte-size bound

The moduledocs carry the detailed design rationale (including why several
Cachex built-ins are deliberately not used); this document explains how the
current approach works and how to test and observe it.

## How it works

### Reads and writes

Values are stored as `term_to_binary` binaries, zstd-compressed from 512
bytes up (`SanbaseWeb.Graphql.CacheCodec`). A cache key is either
a plain key (default TTL) or a `{key, ttl_seconds}` tuple (per-entry TTL).
Expired entries are invisible to reads immediately (`lazy: true`) and swept by
the Cachex janitor every 10s. Results that must not be cached never are:
`{:error, _}` tuples, `{:nocache, _}` tuples (which also set the
`:do_not_cache_query` process flag so `AbsintheBeforeSend` skips caching the
whole document), and values whose compressed size exceeds 500kb.

### Entry-count bound

Every write checks the ETS entry count inline (`CachexBoundEnforcer`):

- over `max_entries` → exactly one process (an `:atomics` flag decides) spawns
  an async `Cachex.prune/3`, evicting the oldest ~30%;
- over `1.1 × max_entries` → the write is shed. Dropping a cache write is
  always correct, and it keeps the bound hard even when writes outpace the
  pruner.

A low-frequency `Cachex.Limit.Scheduled` hook (30s) remains as a backstop.
The bench measures the effect: under a 32-writer burst the cache peaks at
1.1× the bound (the built-in hooks alone let it reach ~8× — see the
`CachexBoundEnforcer` moduledoc).

### Byte-size bound and monitoring

`CacheMonitor` (started in `web`/`all` containers) logs a stats line every
minute:

```text
GraphQL cache stats: entries=152340 table_memory_mb=27.4 payload_mb=214.8 hits=9120 misses=2210 hit_ratio=0.805 get_hits=310 get_misses=95 lock_waits=42 lock_timeouts=0 writes=2150 writes_shed=0 writes_oversized=3
```

The first three numbers are the current state. The rest are events since the
previous line (`CacheStats`):

| Counter | Meaning |
| --- | --- |
| `hits`, `misses`, `hit_ratio` | Resolver cache (`cache_resolve`), first lookup |
| `get_hits`, `get_misses` | Whole-document cache lookup |
| `lock_waits` | Callers that found the key being computed and waited for it |
| `lock_timeouts` | Callers that waited the full 102s and computed without the lock |
| `writes` | Values stored |
| `writes_shed` | Writes dropped: cache over the hard entry limit |
| `writes_oversized` | Writes dropped: encoded value over the 500 kb cap |

`misses` minus `writes` is the number of results that were computed but not
cached (errors, `:nocache`, oversized, shed).

When the payload exceeds `max_payload_mb`, it sweeps the oldest entries
(LRW; our entries are written once, so that is insertion order) back under
the bound and logs a warning with the entry count before/after (the payload
after the sweep is in the next stats line). The sweep is
proportional to the overshoot — just over the bound sheds ~10% of entries,
1.1× over ~18%, 2× over ~55% — and deliberately uncapped so one tick restores
the bound. Full sweep math: `CacheMonitor` moduledoc.

The two bounds are complementary: count is enforced per-write (cheap),
bytes per-minute (needs an O(n) walk).

### Stampede protection

A cache miss takes a per-key lock (`CachexKeyLock`, plain ETS operations on
Cachex's own Locksmith table — no process in the path) and runs the resolver
function **in the caller process**, which Absinthe resolvers require (their
state — Dataloader batching, process-dictionary signals — is process-scoped;
the `CachexKeyLock` moduledoc has the full analysis).

Lock losers wait and are told the outcome by the holder. Each cache has a
`Registry` of its waiters (started with the cache, under one supervisor); the
holder messages them after it released the lock:

| Holder's outcome | Cached | Waiters |
|---|---|---|
| `{:ok, _}`, stored | yes | read it from the cache |
| `{:ok, _}`, not stored (over the size cap, or the write was shed) | no | get the holder's value |
| `{:error, _}` | no | get the holder's error |
| `{:nocache, _}` | no | compute it themselves, one at a time |
| `{:middleware, _, _}` | no | build their own, one at a time |

So N concurrent callers of one key cost one execution, also when the result
cannot be cached. An uncached outcome is shared only with the callers waiting
at that moment — nothing is remembered, the next call computes again.
`:nocache` values are not shared: they may depend on the caller, and every
caller must set `:do_not_cache_query` itself.

The message is an optimization, not a requirement: a waiter also re-checks
the cache and the lock every 100ms, which covers a holder that died. If the
lock is still held after 102s (above the ClickHouse query budget, see
`docs/timeouts.md`), the waiter logs a warning and computes the value itself
without the lock — a duplicate computation, never a user-facing error — and
tells the other waiters its outcome. Locks leaked by brutally-killed request
processes are released immediately by a per-lock guard process.

### Cache key

`Cache.cache_key/3` hashes the query name and its arguments. Datetime
arguments are rounded to TTL-sized windows, so `to: now` requests within one
window share an entry. The key has no other time component: an entry is
reachable for its whole TTL. This also means the TTL set with
`caching_params` on a whole-document entry takes full effect. A TTL (base
plus offset) is capped at 1 hour, whatever the client asks for.

## Defaults

| Setting | Default | Where |
|---|---|---|
| `max_entries` | 50,000 | `CachexProvider` |
| `reclaim` on prune | 0.3 | `CachexProvider` |
| default TTL | 300s | `CachexProvider` |
| per-entry size cap | 500kb compressed | `CachexProvider` |
| `max_payload_mb` | 1024 | `CachexProvider.max_payload_mb/0` |
| waiter re-check interval (safety net) | 100ms | `CachexProvider` |
| lock wait before computing without lock | 102s | `CachexProvider` |

All overridable per cache via the provider/monitor child opts.

## How to test the caching

### 1. Unit / regression tests (CI)

```bash
mix test test/sanbase_web/cache/
```

- `cachex_provider_test.exs` — get/store/get_or_store behavior, TTL-tuple
  keys, error/nocache handling, concurrency (single computation per key,
  value sharing, error retry semantics), oversized-value rejection, eviction
  config. Includes two guard tests that fail if cache-miss functions stop
  running in the caller process.
- `cachex_bound_enforcer_test.exs` — bound registration, soft/hard limit
  reporting, async prune, convergence without further writes.
- `cache_monitor_test.exs` — stats logging, byte-bound sweep (oldest entries
  evicted, newest survive), missing-table safety.

### 2. Provider benchmark (no DB, no app boot)

```bash
mix run --no-start load_test/scripts/cachex_provider_bench.exs
```

Asserts the cache's core invariants and prints a report per scenario:

1. **Stampede** — 500 concurrent callers, one computation.
2. **Bounded growth** — burst writes vs `max_entries`; asserts peak ≤ 1.5×
   the bound (an unbounded-cache regression shows up as peak ≈ total writes).
3. **Mixed load** — throughput + latency percentiles, 90% hot / 10% unique.
4. **Oversized values** — compressed > 500kb not cached.
5. **TTL expiry** — janitor sweep reclaims entries.
6. **Memory footprint at controlled hit ratios** — 90% / 50% / 10% hit
   ratios, reporting measured hit ratio, entries, ETS MB, bytes/entry and
   BEAM before/peak/settled memory.
7. **Parallel-friendliness** — lock throughput scaling on distinct keys,
   same-key contention behavior, and a max-mailbox scan across all processes
   (a process bottleneck shows up as a growing mailbox; this design shows 0).

Per-operation costs (codec, hit path, key generation, miss overhead, waiter
latency) are measured by a second script:

```bash
mix run --no-start load_test/scripts/graphql_cache_microbench.exs
```

Tunables: `BENCH_DURATION_MS`, `BENCH_WORKERS`, `BENCH_MAX_ENTRIES`,
`BENCH_HITRATIO_OPS`. A comparison against the previous (Cachex 3.6)
implementation is in PR #5268.

### 3. End-to-end k6 tests (real queries, running server)

See `load_test/README.md` for setup (`mix load_test.seed_projects`,
`mix load_test.setup`). Two scripts:

- `scripts/graphql_load_test.js` — realistic traffic mix.
- `scripts/cache_saturation_test.js` — controlled server-side cache hit
  ratio. "Pool" requests repeat a deterministic set of
  (metric, slug, window, interval) combinations → cache hits after warmup;
  "fresh" requests use per-request-unique time windows → guaranteed misses
  that keep inserting entries. Latency is reported separately per class:

```bash
cd load_test
k6 run --env HIT_RATIO=0.9 scripts/cache_saturation_test.js
k6 run --env HIT_RATIO=0.5 scripts/cache_saturation_test.js
k6 run --env HIT_RATIO=0.1 scripts/cache_saturation_test.js
```

Expect `pool_query_duration` ≪ `fresh_query_duration`; `graphql_errors`
below threshold; server memory bounded (watch below).

## Observing the cache on a live node

From the server's IEx shell (works in prod via remote console):

```elixir
SanbaseWeb.Graphql.Cache.count()          # entries, O(1)
SanbaseWeb.Graphql.Cache.size()           # ETS table MB (overhead only), O(1)
SanbaseWeb.Graphql.Cache.payload_bytes()  # true value bytes, O(n), on demand
:erlang.memory(:total)                    # whole-BEAM footprint
:erlang.memory(:binary)                   # binary heap (where the payloads live)
:ets.info(:cachex_locksmith)              # lock table (size ≈ in-flight cache misses)
```

What the numbers mean:

- `count()` must plateau near `max_entries`; unbounded growth here is the
  OOM failure signature.
- `size()` counts only per-entry table overhead (~190 B/entry) — the compressed
  values are refc binaries stored on the shared binary heap, outside the ETS
  table's memory accounting.
- `payload_bytes()` is the true footprint of cached values — an O(n) walk,
  on demand only (see `CachexProvider.payload_bytes/1` for why it cannot be
  a maintained counter).

During a deploy of cache-related changes, watch pod RSS, `count()` and
`payload_bytes()` — all three must plateau instead of growing without bound.
