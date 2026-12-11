# GraphQL cache: improvement plan

Goal: fewer recomputations, lower tail latency, less CPU per request. No change
to what is cached or for whom.

Source: micro-benchmarks run on 2026-12-06 (M-series, 8 schedulers, OTP 28,
Cachex 4.1.1) plus an independent code review. Numbers are noisy by about ±30%;
the ratios are stable.

## Status (2026-12-07)

Implemented, uncommitted:

- Step 0: benchmark in `load_test/scripts/graphql_cache_microbench.exs`.
- Step 1: response sizes measured off the request path, with zstd,
  `Task.Supervisor.start_child`. Still two inner tasks (export, usage update),
  so a failure in one does not skip the other.
- Step 2: lock-leak window closed. Also: no guard process for an attempt on a
  lock that is visibly held; the guard is told to stop even when taking the
  lock raises.
- Step 3: time bucket removed from the key.
- Step 4: waiters are told the holder's outcome. Differences from the text
  below, all found while implementing or in the second review:
  - The registry is per cache and started by the provider itself
    (`CachexProvider.start_link/1` is a small supervisor: registry + Cachex).
    No change in `application.ex`, tests or bench setup; no way to run a cache
    without its registry.
  - Messages go to a process alias created per wait, so a late message cannot
    reach the mailbox or be taken for another call's.
  - `:ready` and `{:result, _}` are sent while the lock is held, `:retry`
    (new: for `:nocache`, middleware tuples and unexpected exceptions) after
    the release. A waiter checks its mailbox before trying the lock.
  - The message of an unexpected exception is not shared (it may contain the
    caller's data). Domain `{:error, _}` and `CatchableError` are.
  - Wait timeout is a monotonic deadline. The waiter that times out and
    computes without the lock tells the others its outcome.
  - A holder skips the registry when no process is waiting (a counter).
- TTL bound: base TTL + offset is capped at 3 600 s in `cache_key/3`. The
  largest TTL set in code is 600 s, so only client `caching_params` are
  affected. (The time bucket used to cap whole-document entries at 239 s by
  accident; resolver entries had no cap at all.)
- Step 5: `CacheCodec` (zstd, small values uncompressed), shed check before
  encoding. `Cachex.put/4` result is checked. (Minor follow-up: `CacheCodec.encode/1`
  at `cache_codec.ex:34-35` can use `IO.iodata_to_binary([@zstd, :zstd.compress(bin)])`
  to avoid copying the compressed binary a second time to prepend the prefix byte.)
- Step 7: docs.
- Not in the original steps:
  - `CacheStats` counters (hits, misses, lock waits, lock timeouts, writes,
    shed, oversized), logged per minute by `CacheMonitor`.
  - `CacheMonitor`: a failed check or sweep is logged instead of crashing the
    monitor; sweep target is at least 1 entry; no second table walk after a
    sweep; counters cannot be logged twice.
  - `CachexBoundEnforcer`: 1 s wait after a failed prune (exits included); a
    failed prune is retried by the next write, not in a loop.
  - `Sanbase.Cache.clear_all/1` selects keys only.

Not implemented, on purpose:

- **Step 6 (document lookup only when all queries are cacheable). Do not do
  it as written.** The `CacheDocument` phase has a side effect:
  `sanitize_blueprint/1` sets `:do_not_cache_query` for private watchlists,
  and resolver caches with `honor_do_not_cache_flag: true`
  (`project_queries.ex:70`, `entity_queries.ex`, `user_list_types.ex`) rely on
  it. Skipping the phase for mixed documents would let them cache
  private-watchlist data. `InsightResolver.exempt_author?/1` also reads the
  presence of `:query_cache_key`. Belongs to the watchlist work in the other
  session: the flag has to be set independently of the lookup first.
- **DateTime as integers in the codec.** Measured: 30–35% faster encode and
  decode, but 15–22% larger after zstd (struct fields compress better than
  microsecond integers). Space was chosen over speed.
- **JSON instead of terms for whole documents.** Measured: hit 7.4 ms → 0.5 ms,
  stored size +32%. Same decision.
- **Whole parent object in the key.** Needs a per-type decision on what
  identifies a parent; a wrong one makes different objects share an entry.

Checked, no change needed:

- `Sanbase.Cache.store/3` keeps `{:nocache, _}` values on purpose:
  `RehydratingCache` stores and serves partial results that way
  (`rehydrating_cache.ex:590-603`).
- `{key, ttl}` with a TTL over 86 400 s: `store` and `get` use the same key,
  and no caller passes more than 86 400.

Open, yours to decide:

- Sharing domain errors with concurrent waiters. If a cached resolver returns
  an error that depends on the caller while its key does not, a concurrent
  caller with the same key gets that error. Such a resolver would already
  share its `{:ok, _}` across those callers. The second review named
  `SignalResolver.get_metadata/3`, `get_raw_signals/3`,
  `MetricResolver.get_metadata/3`, `get_available_projects/3` as candidates;
  not verified.

## Decisions already made

- zstd (built into OTP 28+, prod runs OTP 29.1.3) replaces gzip for cache
  values **and** for the response-size measurement in `AbsintheBeforeSend`.
- Accepted consequence: `compressed_response_size_byte` (Kafka/ClickHouse) and
  `min_byte_size` (API call limit usage) become about 15–21% smaller from the
  deploy on. History before/after is not comparable; users get slightly more
  quota per byte.
- "zstd for everything" (2026-12-07) is applied to everything the cache and
  the size measurement own. Formats owned by clients stay gzip: computed-query results
  (`Sanbase.Queries.Executor.Result`), CSV export, the ClickHouse stacktrace
  blob in `clickhouse_repo.ex:75`.

## Rules for every step

- One step = one reviewable change. Do not start the next step until the tests
  of the current one pass.
- Tests need the local test database only. `.env.dev` points `DATABASE_URL` at
  stage: never run tests or the app with that file loaded. Use a fresh
  `MIX_TEST_PARTITION` if the shared test DB is polluted.
- Benchmarks run with `mix run --no-start` (only `:cachex` is started).
- No commits by the agent. Run `mix compile --warnings-as-errors`,
  `mix format --check-formatted`, and `mix credo` at the very end.

---

## Step 0 — Keep the benchmark in the repo

1. Copy `/private/tmp/claude-501/s/184014351884/scratchpad/graphql_cache_bench.exs`
   to `load_test/scripts/graphql_cache_microbench.exs` (the scratchpad does not
   survive a reboot).
2. Run it and save the output as the baseline:
   `mix run --no-start load_test/scripts/graphql_cache_microbench.exs`
3. Add a short section for it in `docs/graphql-caching.md` under "How to test
   the caching".

Baseline to beat:

| Measurement | Now |
|---|---|
| 30 callers, 100 ms resolver, result is an error | 30 executions, 3.2 s |
| same, result over 500 kb compressed | 30 executions, 6.0 s |
| Waiter latency over a 50 ms / 2 s resolver | +23 ms / +100 ms |
| Recomputations of an always-hot key, default TTL | +42% over ideal |
| Encode, timeseries 365 pts / allProjects 2000 rows | 635 µs / 12.0 ms |
| Hit on a scalar | 2.0 µs |

---

## Step 1 — Take response-size measurement off the request path

File: `lib/sanbase_web/graphql/absinthe_before_send.ex`

Problem: `result_sizes/1` (line 144) runs `term_to_binary` + gzip on every
response before it is sent (12–20 ms on large responses). Its output is read
only inside the two async tasks (lines 171, 195, 301–307).

1. Change `result_sizes/1` to zstd:
   `byte_result |> :zstd.compress() |> IO.iodata_length()`.
   `:zstd.compress/1` returns iodata, and `IO.iodata_length/1` computes its
   size without allocating a flattened binary just to discard it.
2. In `query_metadata/4` (line 98) remove the `result_sizes` computation and
   the `result_sizes:` key.
3. In `before_send/2` compute `result_sizes(result)` inside one async task and
   dispatch export and usage update as two inner tasks so a failure in one
   cannot skip the other:

   ```elixir
   result = blueprint.result

   maybe_async(fn ->
     query_metadata = Map.put(query_metadata, :result_sizes, result_sizes(result))

     # Still two tasks, so a failure in one does not skip the other.
     maybe_async(fn -> export_api_call_data(query_metadata) end)
     maybe_async(fn -> maybe_update_api_call_limit_usage(query_metadata) end)
   end)
   ```

   Change `result_sizes/1` to take the result map instead of the blueprint.
   Bind `result` outside the closure so only the result is copied into the
   task, not the whole blueprint.
4. In the non-test `maybe_async/1` (line 65) use
   `Task.Supervisor.start_child(Sanbase.TaskSupervisor, fun)`. Nothing awaits
   the task, and `async_nolink` leaves reply messages in the request process.
5. `build_export_records/1` keeps reading `query_metadata.result_sizes`; its
   shape does not change.

Tests:
- `mix test test/sanbase_web/graphql/absinthe_before_send_privacy_test.exs`
- `mix test test/sanbase_web/graphql/document`
- End-to-end tests that enable `:api_call_exporting_enabled` and actually run
  `before_send/2` and `result_sizes/1`:
  - `test/sanbase_web/api_call_limit/api_call_limit_api_test.exs`
  - `test/sanbase_web/graphql/clickhouse/api_call_data_api_test.exs`
  - `test/sanbase_web/graphql/insight/paywalled_insights_document_cache_test.exs`
  - `test/sanbase_web/channels/absinthe_socket_test.exs`
  - `test/sanbase_web/plans/business_plans_test.exs`
- Any test asserting API call limit usage bytes or exported
  `compressed_response_size_byte`: find with
  `grep -rn "response_size_byte\|min_byte_size\|update_usage" test` and update
  expected values to zstd sizes.

Done when: tests pass and a rate-limited test still sees usage updated even if
export raises.

---

## Step 2 — Close the lock-leak window

File: `lib/sanbase_web/graphql/cache/cachex_key_lock.ex`

Problem: `try_with_lock/3` takes the lock (line 60) and only then spawns the
release guard (line 65). A brutal kill in between leaks the lock forever.
Today the time bucket in the key hides that; Step 3 removes the bucket, so this
must go first.

1. Check `:ets.member(@locksmith_table, {cache_name, key})` first so an attempt
   on a visibly held lock returns `:locked` without spawning a guard. Otherwise,
   spawn the guard **before** `Locksmith.lock/2`, and wrap the whole `case` in
   `try ... after send(guard, :done) end` so the guard cannot leak even if
   `Locksmith.lock/2` raises:

   ```elixir
   guard = start_release_guard(cache_record, key, self())

   try do
     case Locksmith.lock(cache_record, [key]) do
       false ->
         :locked

       true ->
         try do
           {:executed, fun.()}
         after
           Locksmith.unlock(cache_record, [key])
         end
     end
   after
     send(guard, :done)
   end
   ```

   The guard's cleanup is an owner-matched `:ets.delete_object/2`, so it is a
   no-op when the lock was never taken. `Process.monitor/1` on an already dead
   pid delivers `:DOWN` immediately, so no window remains.
2. Update the moduledoc paragraph about the guard to state the ordering and why.

Tests (`test/sanbase_web/cache/cachex_provider_test.exs`, or a new
`cachex_key_lock_test.exs`):
- Owner killed with `Process.exit(pid, :kill)` while holding the lock → the
  lock is gone afterwards (assert via `Locksmith.locked/1` or a successful
  `try_with_lock/3`), synchronizing on the owner's `:DOWN`, not on sleep.
- `:locked` path leaves no guard process behind (`guard` is private, so assert
  `eventually(fn -> Process.info(self(), :monitored_by) == {:monitored_by, []} end)`
  from the contending caller — safe under `async: true`).

Cost: one extra spawn (about 3 µs) per failed lock attempt. After Step 4 failed
attempts happen at most every 100 ms per waiter.

---

## Step 3 — Remove the time bucket from the cache key

File: `lib/sanbase_web/graphql/cache/cache.ex`, `cache_key/3` (lines 285–320)

Problem: the key contains `current_bucket`. When it rolls over, a still-valid
entry becomes unreachable and stays in ETS until its TTL. For an always-hot key
that is +42% recomputations at the default TTL and +92% at a 1 h TTL; about 30%
of stored entry lifetime is dead weight against `max_entries` and the payload
bound. It also defeats the `caching_params` TTL on the document cache: that key
is built with `ttl: 30, max_ttl_offset: 30`, so it rolls over every 60–239 s
whatever TTL `before_send` stores it with.

The bucket existed so a leaked lock could not pin a key forever. Step 2 plus
the unlocked fallback after `@lock_wait_timeout_ms` now cover that.

1. Delete `bucket_ttl`, `current_bucket` and the comment above them
   (lines 309–313).
2. Build the key as
   `{__MODULE__, :__internal_graphql_api_caching__, name, args} |> Sanbase.Cache.hash()`.
3. Leave the TTL jitter (`ttl = base_ttl + phash2(...)`) and the `%DateTime{}`
   rounding in `convert_values/2` unchanged, and cap `ttl` at 3 600 s so client
   `caching_params` cannot pin entries indefinitely now that the bucket is gone.

Tests:
- `mix test test/sanbase_web/cache test/sanbase_web/graphql`
- New test in the cache tests: `cache_key/3` returns the same key for the same
  `name`/`args` regardless of the wall clock (call twice; no dependence on
  `DateTime.utc_now/0` remains, which is also what makes this testable).
- New test for the document cache: a result stored through `caching_params`
  with a TTL over 240 s has `Cachex.ttl/2 > 240_000` (without sleeping) and is
  still found with the key from a later `cache_key/3` call. Note that
  `DocumentProvider` still passes `ttl: 30, max_ttl_offset: 30` to `cache_key/3`,
  so `%DateTime{}` args in a document are still rounded to a 30–59 s window by
  `convert_values/2` (fixed datetimes and datetime-free queries like
  `allProjects` keep the full `caching_params` TTL).
- `grep -rn "current_bucket\|bucket" test lib/sanbase_web/graphql` to catch
  tests or comments that depended on the bucket.

Done when: bench section 7 no longer applies (delete it from the script) and
key generation is not slower than the baseline 6 µs.

---

## Step 4 — Waiters receive the holder's outcome instead of polling

File: `lib/sanbase_web/graphql/cache/cachex_provider.ex`

Problems:
- When the holder's result is not cached (`{:error, _}`, value over 500 kb
  compressed, write shed at the hard limit) every waiter takes the lock in turn
  and recomputes: 30 callers → 30 serial executions.
- Waiters poll at 10→100 ms, so they return up to 100 ms after the value lands.

Design: no marker entries in the cache (a marker would block fresh retries and
keep a decision alive past the callers that were actually waiting). The holder
notifies the processes waiting right now.

1. Make `CachexProvider.start_link/1` a `:one_for_all` supervisor that starts a
   per-cache duplicate `Registry` (1 partition: duplicate lookup checks every
   partition, and a holder checks on misses) alongside `Cachex`, plus a
   per-cache `:counters` waiter count stored in `:persistent_term` so holders
   skip the registry when nobody is waiting. Because the registry is owned by
   the provider, no changes are needed in `application.ex`, tests, or bench
   scripts, and a cache can never run without its registry.
2. In `CachexProvider` replace `lock_or_poll/6` with a waiter loop. Order
   inside the loop matters (register first, then re-check), otherwise a wakeup
   can be lost:

   - Create a process alias (`alias()`) per wait and store it as the registry
     value; messages go to the alias, and `unalias/1` in `after` ensures late
     messages cannot reach the caller's mailbox or leak into another call.
   - Use a monotonic `deadline = System.monotonic_time(:millisecond) + @lock_wait_timeout_ms`
     rather than accumulating `waited_ms + @lock_poll_ms` in the `after`
     branch, so early `:ready`/`:retry` wakeups and scheduler drift cannot
     stretch past `@lock_wait_timeout_ms`.
   - `@lock_poll_ms 100` (fixed) replaces `@lock_poll_initial_ms` /
     `@lock_poll_max_ms`. The timeout is the safety net for lost wakeups and
     for a holder that died; it is no longer the normal path.
   - Check the mailbox for an already-delivered message before retrying the
     lock; on timeout, compute without the lock and notify the remaining
     waiters with the outcome.
3. Notify waiters once the outcome is known:

   | Holder outcome | Stored | Sent to waiters | When |
   |---|---|---|---|
   | `{:ok, _}` written to the cache | yes | `:ready` — waiters decode it themselves, in parallel | inside the lock, after `put` |
   | `{:ok, _}` not written (oversized or shed) | no | `{:result, ok_tuple}` | inside the lock |
   | `{:error, _}` (domain error / `CatchableError`) | no | `{:result, error}` | inside the lock |
   | unexpected exception | no | `:retry` — message may contain caller data | **after** releasing the lock |
   | `{:nocache, value}` | no | `:retry` — waiters re-try the lock immediately | **after** releasing the lock |
   | `{:middleware, _, _}` | no | `:retry` — per-request tuple, must not be shared | **after** releasing the lock |

   `put_compressed/4` must return whether it stored (`:stored | :skipped`) so
   the caller can pick the first or second row. Skip `pid == self()` inside
   `Registry.dispatch/3` (a former waiter that wakes up and wins the lock is
   still registered until `after` runs).
   Sending `:retry` after unlocking avoids regressing waiters from today's
   10 ms initial poll to a 100 ms stall on Dataloader/Async, `:nocache`, and
   exception paths.
   Note: broadcasting `{:result, ok_tuple}` for oversized values deep-copies the
   term per waiter inside the holder; acceptable vs N× DB queries (if high-fanout
   oversized stampedes appear later, send the serialized refc binary so waiters
   `binary_to_term` in parallel).
4. Update the moduledoc (constraint 2) and `@lock_*` comments.

Tests (`cachex_provider_test.exs`), all with a counter for executions:
- Update `await_polling/1` (lines 537–545): waiters no longer call
  `Process.sleep/1`, so all 7 existing concurrent tests would time out. Wait
  instead until all waiter pids appear in the cache's waiters registry.
- Update the existing concurrent domain-error test (lines 285–298) from
  `count_received(:computed) == n` to `== 1` (while keeping unexpected
  exceptions unshared, `== n`).
- 30 concurrent callers, resolver returns `{:error, _}` → exactly 1 execution,
  all 30 get the error.
- Same with a value over the size cap → 1 execution, all get the value,
  nothing cached.
- Existing retry-after-error (line 300), nocache (lines 327, 343), and
  caller-process guard tests (lines 422, 444) stay green (with the updated
  wait helper).
- Waiter's mailbox is empty after `get_or_store` returns
  (`Process.info(self(), :message_queue_len)`).
- Holder killed mid-computation → a waiter takes over and returns a value
  (synchronize on `:DOWN`, no sleeps).

Done when (bench sections 5 and 6): 1 execution and about 0.1 s wall for the
error and oversized cases; waiter overhead under 5 ms for a 50 ms resolver.

Open decision: sharing `{:error, _}` with concurrent waiters. The key already
defines who may share a successful result, so an error for the same key goes to
the same audience, but error text comes from `Exception.message/1`. If that is
not acceptable, send waiters a generic retry signal instead and accept serial
recomputation for errors.

---

## Step 5 — zstd codec, no compression for small values

Files: new `lib/sanbase_web/graphql/cache/cache_codec.ex`,
`lib/sanbase_web/graphql/cache/cachex_provider.ex`

Problems: gzip level 6 is the slowest encoder measured (635 µs vs 262 µs for
365 points; 12.0 ms vs 1.8 ms for a 2000-row document) with larger output;
scalars are stored as 36 bytes instead of 16 and decode 3× slower; the value
is compressed before the shed check.

1. New module `SanbaseWeb.Graphql.CacheCodec` (one module in its own file):

   ```elixir
   @raw 0
   @zstd 1
   @compress_threshold_bytes 512

   def encode(term) do
     bin = :erlang.term_to_binary(term)

     if byte_size(bin) < @compress_threshold_bytes do
       <<@raw, bin::binary>>
     else
       IO.iodata_to_binary([@zstd, :zstd.compress(bin)])
     end
   end

   def decode(<<@raw, bin::binary>>), do: :erlang.binary_to_term(bin)

   def decode(<<@zstd, bin::binary>>),
     do: bin |> :zstd.decompress() |> IO.iodata_to_binary() |> :erlang.binary_to_term()
   ```

   Using `IO.iodata_to_binary([@zstd, :zstd.compress(bin)])` flattens and
   prepends the prefix byte in a single allocation/copy. Every stored value
   stays a binary, so `lookup/2` (`when is_binary`) and `payload_bytes/1` keep
   working unchanged.
2. In `CachexProvider` delete `compress_value/1` and `decompress_value/1`
   (lines 335–345) and call the codec.
3. In `put_compressed/4` (line 289) check
   `CachexBoundEnforcer.enforce(cache) != :over_hard_limit` **before** encoding,
   then encode, then the size check, then `Cachex.put`, then the second
   `enforce/1`.
4. `@max_compressed_bytes 500_000` keeps its value. zstd output is 15–21%
   smaller, so slightly larger results become cacheable — intended.
5. No migration: the cache is in-memory and empty after a deploy.
6. Update `load_test/scripts/graphql_cache_microbench.exs`: replace the
   hardcoded `:zlib.gunzip() |> :erlang.binary_to_term()` in section 2
   (`hit_path/0`, line 129) with `CacheCodec.decode(bin)` (otherwise it crashes
   with `:data_error`), and add `CacheCodec` to section 1 (`codec_list/0`).

Tests:
- New `test/sanbase_web/cache/cache_codec_test.exs`: round-trip of scalars,
  nested maps, `DateTime` lists, a value just below and just above the
  threshold; first byte is `0` or `1` accordingly.
- `cachex_provider_test.exs`: rename "complex Elixir terms survive the gzip +
  term_to_binary round-trip" (line 62); re-check the expected numbers in
  "sums the compressed byte size of all stored values" (line 561) and the
  oversized tests (lines 583, 588) — their payload must still exceed the cap
  under zstd (random bytes do).
- `cache_monitor_test.exs` if it asserts concrete payload sizes.

Done when (bench sections 1, 2, 4): scalar hit under 1 µs, 365-point encode
under 350 µs, document encode under 3 ms, stored size not larger than baseline.
Read latency for large values is not expected to change: decode is dominated by
`binary_to_term`, not by decompression.

---

## Step 6 — Document cache lookup only when the result can be stored (DEFERRED — do not do as written)

File: `lib/sanbase_web/graphql/document/document_provider.ex` (line 98)

Problem: `CacheDocument` looks the document up when **any** query is in
`@cached_queries`; `AbsintheBeforeSend.maybe_cache_result/2` stores only when
**all** are. A mixed document pays blueprint sanitizing, hashing and a lookup
for a guaranteed miss.

Why deferred (see Status above):
- `sanitize_blueprint/1` (lines 162–176) has a side effect: it sets
  `Process.put(:do_not_cache_query, true)` for private watchlists, which
  resolver caches with `honor_do_not_cache_flag: true` (`project_queries.ex:70`,
  `entity_queries.ex`, `user_list_types.ex`) rely on. Skipping `CacheDocument`
  for mixed documents would let them cache private-watchlist data (scoped to
  `user_id` via `watchlist_access` in `Cache.resolver/3`, so edits stay cached
  for 5 min instead of bypassing the cache).
- `InsightResolver.exempt_author?/1` (`insight_resolver.ex:113`) also checks
  `not Map.has_key?(resolution.context, :query_cache_key)`: skipping
  `CacheDocument` on mixed documents changes author paywall exemption there too.

Prerequisite before revisiting: set `:do_not_cache_query` independently of the
document-cache lookup, then apply:

1. Change the condition to
   `queries_in_request != [] and Enum.all?(queries_in_request, &(&1 in @cached_queries))`.
2. `get_cache_key/1` in `absinthe_before_send.ex` (line 216) reads
   `context.query_cache_key`, which is absent for mixed documents. It is only
   reached through `maybe_cache_result/2` when all queries are cacheable, so
   the key is always present there — add a test rather than a fallback.

Tests (`test/sanbase_web/graphql/document`): a document mixing a cached and an
uncached query resolves correctly and stores nothing; a document with only
cached queries is still served from the cache on the second request; an author
querying a paywalled insight in a mixed document (`getMostRecent` + an uncached
query) sees their full text.

---

## Step 7 — Docs

File: `docs/graphql-caching.md`

- Line 20: "gzipped" → zstd with a 1-byte format prefix, small values
  uncompressed. Same on line 173.
- Lines 70–75 and the defaults table (lines 86–87): waiters are notified by the
  holder, 100 ms fallback poll, lock wait 102 s (the doc says 60 s today, the
  code says 102 s).
- Remove any mention of the time bucket; note that `caching_params` TTLs now
  take full effect.
- `cache_monitor.ex` line 17 and `cachex_provider.ex` moduledocs: "gzipped" →
  "compressed".

## Step 8 — Verify

1. `mix test test/sanbase_web/cache test/sanbase_web/graphql`
2. `mix run --no-start load_test/scripts/cachex_provider_bench.exs` — all
   invariants must still pass.
3. `mix run --no-start load_test/scripts/graphql_cache_microbench.exs` —
   compare with the Step 0 baseline, put the before/after table in the PR.
4. `mix compile --warnings-as-errors`, `mix format --check-formatted`, and
   `mix credo`.
5. After deploy watch for one day: `GraphQL cache stats` log line (entries and
   `payload_mb` should drop for the same traffic), the "held longer than"
   lock warning (should not increase), ClickHouse query count from the web
   pods, pod RSS.

---

## Not in this plan

Known, deliberately left out; each needs its own design:

- **Stampede protection for the document cache.** A miss on `allProjects` lets
  every concurrent request resolve the whole tree. The lock would have to be
  held from the `CacheDocument` phase to `before_send`, across Absinthe phases.
- **Unlocked fallback after 102 s is a second stampede.** All waiters time out
  together and compute at once.
- **Dataloader-backed cached resolvers are not deduplicated on a cold cache.**
  The outer lock is released with the middleware tuple and each request runs
  its own batch. Inherent in running the fallback in the caller process.
- **Private-watchlist handling in `sanitize_blueprint/1`** and
  `context.auth.subscription` in the document key (possible per-user
  fragmentation). Reported by the second reviewer, not verified. Correctness
  question, should be checked before performance work on the document cache.
- **Pruner respawn loop** in `CachexBoundEnforcer` if `Cachex.prune/3` fails
  persistently; `{:ok, true} =` match in `CacheMonitor.sweep/3`.
- **`Sanbase.Cache` (ConCache)**: no size bound, `clear_all/1` copies the
  whole table, `{key, ttl}` with a TTL over 86 400 s is stored under the tuple.
- **Whole parent object in the key** when `resolution.source` has no
  `id`/`slug`/`word` (6 µs → about 45 µs per call).
