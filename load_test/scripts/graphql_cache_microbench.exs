# Micro-benchmarks for the GraphQL cache hot paths: value codec, hit path,
# key generation, miss overhead, waiter latency and uncached-result stampede.
#
# Starts only :cachex - no Postgres, no ClickHouse, no Kafka.
#
# Usage:
#   mix run --no-start load_test/scripts/graphql_cache_microbench.exs

defmodule GqlCacheBench do
  alias SanbaseWeb.Graphql.Cache
  alias SanbaseWeb.Graphql.CachexProvider, as: Provider

  @cache :graphql_cache

  def run() do
    {:ok, _} = Application.ensure_all_started(:cachex)
    {:ok, _} = Provider.start_link(name: @cache, id: @cache, max_entries: 2_000_000)

    IO.puts(
      "OTP #{System.otp_release()} / Elixir #{System.version()} / schedulers #{System.schedulers_online()}"
    )

    codecs()
    hit_path()
    key_generation()
    miss_path()
    stampede()
    failed_stampede()
  end

  # ---------------------------------------------------------------- payloads

  defp payloads() do
    :rand.seed(:exsss, {1, 2, 3})

    [
      {"scalar {:ok, float}", {:ok, 1234.5678}},
      {"timeseries 30 pts", {:ok, ts(30)}},
      {"timeseries 365 pts", {:ok, ts(365)}},
      {"timeseries 2000 pts", {:ok, ts(2000)}},
      {"timeseries 10000 pts", {:ok, ts(10_000)}},
      {"allProjects doc 2000 rows", doc(2000)}
    ]
  end

  defp ts(n) do
    base = ~U[2024-01-01 00:00:00Z]

    for i <- 1..n do
      %{datetime: DateTime.add(base, i * 86_400, :second), value: :rand.uniform() * 70_000}
    end
  end

  defp doc(n) do
    rows =
      for i <- 1..n do
        %{
          "slug" => "project-#{i}",
          "name" => "Project Number #{i}",
          "ticker" => "PR#{i}",
          "priceUsd" => :rand.uniform() * 1000,
          "marketcapUsd" => :rand.uniform() * 1.0e9,
          "volumeUsd" => :rand.uniform() * 1.0e8,
          "percentChange24h" => :rand.uniform() * 10 - 5,
          "devActivity30" => :rand.uniform() * 100,
          "dailyActiveAddresses" => :rand.uniform(100_000),
          "rank" => i,
          "infrastructure" => "ETH",
          "logoUrl" => "https://example.com/logos/project-#{i}.png"
        }
      end

    %{data: %{"allProjects" => rows}}
  end

  # ------------------------------------------------------------------ codecs

  defp codec_list() do
    [
      {"CacheCodec [current]", &SanbaseWeb.Graphql.CacheCodec.encode/1,
       &SanbaseWeb.Graphql.CacheCodec.decode/1},
      {"gzip(t2b) [before]", &(&1 |> :erlang.term_to_binary() |> :zlib.gzip()),
       &(&1 |> :zlib.gunzip() |> :erlang.binary_to_term())},
      {"t2b compressed:1", &:erlang.term_to_binary(&1, compressed: 1), &:erlang.binary_to_term/1},
      {"t2b compressed:6", &:erlang.term_to_binary(&1, compressed: 6), &:erlang.binary_to_term/1},
      {"zstd(t2b)",
       &(&1 |> :erlang.term_to_binary() |> :zstd.compress() |> IO.iodata_to_binary()),
       &(&1 |> :zstd.decompress() |> IO.iodata_to_binary() |> :erlang.binary_to_term())},
      {"t2b plain", &:erlang.term_to_binary/1, &:erlang.binary_to_term/1}
    ]
  end

  defp codecs() do
    header("1. Value codec: encode (write) / decode (every hit) / stored size")

    tab = :ets.new(:raw_terms, [:set, :public, read_concurrency: true])

    for {pname, value} <- payloads() do
      IO.puts("\n  #{pname}")
      row(["codec", "encode µs", "decode µs", "bytes"])

      for {cname, enc, dec} <- codec_list() do
        bin = enc.(value)
        ^value = dec.(bin)
        row([cname, us(fn -> enc.(value) end), us(fn -> dec.(bin) end), byte_size(bin)])
      end

      :ets.insert(tab, {:k, value})

      row([
        "raw term in ETS",
        us(fn -> :ets.insert(tab, {:k, value}) end),
        us(fn -> :ets.lookup(tab, :k) end),
        :erts_debug.flat_size(value) * 8
      ])
    end
  end

  # ---------------------------------------------------------------- hit path

  defp hit_path() do
    header("2. Hit path through the provider (get_or_store on a warm key)")
    row(["payload", "provider hit µs", "Cachex.get µs", "ets.lookup µs", "decode µs"])

    for {pname, value} <- payloads() do
      key = {"hit_" <> pname, 300}
      Provider.store(@cache, key, value)
      true_key = "hit_" <> pname
      {:ok, bin} = Cachex.get(@cache, true_key)
      fun = fn -> value end
      mw = fn _, _, v -> v end

      row([
        pname,
        us(fn -> Provider.get_or_store(@cache, key, fun, mw) end),
        us(fn -> Cachex.get(@cache, true_key) end),
        us(fn -> :ets.lookup(@cache, true_key) end),
        us(fn -> SanbaseWeb.Graphql.CacheCodec.decode(bin) end)
      ])
    end

    IO.puts("\n  Parallel hit throughput (timeseries 365 pts), 1s per run")
    # Its own key with a long TTL: on a slow or busy machine the measurements
    # above can outlast the 300s TTL of their keys.
    key = {"hit_parallel", 3600}
    {_, value} = Enum.find(payloads(), fn {pname, _} -> pname == "timeseries 365 pts" end)
    Provider.store(@cache, key, value)
    fun = fn -> raise "a warm key must not be computed" end
    mw = fn _, _, v -> v end

    for workers <- [1, 8, 32] do
      ops = parallel_ops(workers, 1000, fn -> Provider.get_or_store(@cache, key, fun, mw) end)
      IO.puts("    #{String.pad_leading("#{workers}", 2)} workers: #{ops} hits/s")
    end
  end

  # ---------------------------------------------------------- key generation

  defp key_generation() do
    header("3. Cache key generation (paid on every cached resolver call, hit or miss)")

    args = %{
      slug: "bitcoin",
      from: ~U[2024-01-01 00:00:00Z],
      to: ~U[2024-12-31 00:00:00Z],
      interval: "1d",
      aggregation: nil,
      transform: %{type: "none"},
      include_incomplete_data: false
    }

    selector_args = Map.merge(args, %{selector: %{slug: "bitcoin"}}) |> Map.delete(:slug)
    small_source = %{metric: "price_usd", version: "1.0"}

    big_source =
      Map.new(1..60, fn i -> {:"field_#{i}", String.duplicate("x", 40)} end)
      |> Map.put(
        :preloaded,
        for(i <- 1..50, do: %{name: "n#{i}", url: "https://example.com/#{i}"})
      )

    name = {:timeseries_data, %{}, small_source, [], []}
    term = {Cache, 123_456, :__internal_graphql_api_caching__, name, args}
    bin = :erlang.term_to_binary(term)

    row(["step", "µs"])
    row(["Cache.cache_key/3 (typical args)", us(fn -> Cache.cache_key(name, args, []) end)])
    row(["  Sanbase.Cache.hash/1 alone", us(fn -> Sanbase.Cache.hash(term) end)])

    row([
      "    RequestContextStripper.strip",
      us(fn -> Sanbase.Cache.RequestContextStripper.strip(term) end)
    ])

    row(["    term_to_binary", us(fn -> :erlang.term_to_binary(term) end)])
    row(["    sha256", us(fn -> :crypto.hash(:sha256, bin) end)])

    row([
      "    sha256 + Base.encode64",
      us(fn -> :crypto.hash(:sha256, bin) |> Base.encode64() end)
    ])

    row(["    alt: :erlang.md5", us(fn -> :erlang.md5(bin) end)])

    row([
      "    alt: phash2(term, 2^32) (32 bit!)",
      us(fn -> :erlang.phash2(term, 4_294_967_296) end)
    ])

    row(["  DateTime.utc_now", us(fn -> DateTime.utc_now() end)])

    resolver = Cache.from(fn _, _, _ -> {:ok, 1.0} end, fun_name: :bench_resolver)
    ctx = %{auth: %{plan: "FREE"}, product_id: 1}
    call = fn source, a -> resolver.(%{}, a, %{source: source, context: ctx}) end
    call.(small_source, args)
    call.(small_source, selector_args)
    call.(big_source, args)

    row(["full cache_resolve hit, scalar value", us(fn -> call.(small_source, args) end)])
    row(["  same, selector args", us(fn -> call.(small_source, selector_args) end)])
    row(["  same, big parent source (no id/slug)", us(fn -> call.(big_source, args) end)])

    row([
      "  watchlist arg probes only",
      us(fn ->
        Sanbase.Project.Selector.watchlist_references(args) ++
          Sanbase.Project.ListSelector.watchlist_base_projects(args) ++
          Sanbase.WatchlistFunction.watchlist_references(Map.get(args, :function))
      end)
    ])

    plain = fn -> {:ok, 1.0} end
    row(["  reference: uncached resolver call", us(fn -> plain.() end)])
  end

  # --------------------------------------------------------------- miss path

  defp miss_path() do
    header("4. Miss path overhead (unique keys, instant resolver)")
    mw = fn _, _, v -> v end
    small = {:ok, 1.0}
    {_, medium} = Enum.at(payloads(), 2)
    counter = :counters.new(1, [])

    next = fn ->
      :counters.add(counter, 1, 1)
      {"miss_#{:counters.get(counter, 1)}", 300}
    end

    row(["step", "µs"])

    row([
      "get_or_store miss, scalar",
      us(fn -> Provider.get_or_store(@cache, next.(), fn -> small end, mw) end, 20_000)
    ])

    row([
      "get_or_store miss, timeseries 365",
      us(fn -> Provider.get_or_store(@cache, next.(), fn -> medium end, mw) end, 5_000)
    ])

    row(["  Cachex.inspect(cache, :cache)", us(fn -> Cachex.inspect(@cache, :cache) end)])

    row([
      "  spawn + monitor guard + :done",
      us(fn ->
        owner = self()

        pid =
          spawn(fn ->
            ref = Process.monitor(owner)

            receive do
              :done -> :ok
              {:DOWN, ^ref, _, _, _} -> :ok
            end
          end)

        send(pid, :done)
      end)
    ])

    row([
      "  Cachex.put scalar bin",
      us(fn -> Cachex.put(@cache, "put_bench", <<1, 2, 3>>, expire: 300_000) end)
    ])

    row([
      "  BoundEnforcer.enforce",
      us(fn -> SanbaseWeb.Graphql.CachexBoundEnforcer.enforce(@cache) end)
    ])

    IO.puts("\n  Parallel miss throughput (scalar), 1s per run")

    for workers <- [1, 8, 32] do
      ops =
        parallel_ops(workers, 1000, fn ->
          Provider.get_or_store(@cache, next.(), fn -> small end, mw)
        end)

      IO.puts("    #{String.pad_leading("#{workers}", 2)} workers: #{ops} misses/s")
    end

    Cachex.clear(@cache)
  end

  # ---------------------------------------------------------------- stampede

  defp stampede() do
    header("5. Stampede: waiter latency over the resolver's own duration")
    mw = fn _, _, v -> v end
    row(["resolver ms", "callers", "executions", "p50 ms", "p90 ms", "p99 ms", "max ms"])

    # Unmeasured first round: with `mix run` modules are loaded on first use,
    # and the wait path would otherwise be loaded inside the first measurement.
    1..50
    |> Enum.map(fn _ ->
      Task.async(fn ->
        Provider.get_or_store(
          @cache,
          {"stampede_warmup", 300},
          fn ->
            Process.sleep(20)
            {:ok, :value}
          end,
          mw
        )
      end)
    end)
    |> Task.await_many(60_000)

    for {work_ms, callers} <- [{5, 200}, {50, 200}, {500, 200}, {2000, 200}] do
      key = {"stampede_#{work_ms}", 300}
      execs = :counters.new(1, [])

      fun = fn ->
        :counters.add(execs, 1, 1)
        Process.sleep(work_ms)
        {:ok, :value}
      end

      times =
        1..callers
        |> Enum.map(fn _ ->
          Task.async(fn ->
            {t, {:ok, :value}} = :timer.tc(fn -> Provider.get_or_store(@cache, key, fun, mw) end)
            t / 1000
          end)
        end)
        |> Task.await_many(60_000)
        |> Enum.sort()

      row([
        work_ms,
        callers,
        :counters.get(execs, 1),
        pct(times, 50),
        pct(times, 90),
        pct(times, 99),
        Float.round(List.last(times), 1)
      ])
    end
  end

  # --------------------------------------------- stampede on uncached results

  defp failed_stampede() do
    header("6. Stampede when the result is NOT cached (error / nocache / oversized)")
    mw = fn _, _, v -> v end
    big = {:ok, :crypto.strong_rand_bytes(600_000)}

    row(["case", "callers", "executions", "wall ms", "ideal ms", "p50 ms", "max ms"])

    for {label, result} <- [
          {"{:error, _}", {:error, "boom"}},
          {"{:nocache, {:ok, _}}", {:nocache, {:ok, 1}}},
          {"oversized (>500kb)", big}
        ] do
      callers = 30
      work_ms = 100
      key = {"failed_#{label}", 300}
      execs = :counters.new(1, [])

      fun = fn ->
        :counters.add(execs, 1, 1)
        Process.sleep(work_ms)
        result
      end

      {wall, times} =
        :timer.tc(fn ->
          1..callers
          |> Enum.map(fn _ ->
            Task.async(fn ->
              {t, _} = :timer.tc(fn -> Provider.get_or_store(@cache, key, fun, mw) end)
              t / 1000
            end)
          end)
          |> Task.await_many(120_000)
          |> Enum.sort()
        end)

      row([
        label,
        callers,
        :counters.get(execs, 1),
        div(wall, 1000),
        work_ms,
        pct(times, 50),
        Float.round(List.last(times), 1)
      ])
    end
  end

  # ----------------------------------------------------------------- helpers

  # Median of 5 timed batches, in µs per call.
  defp us(fun, iters \\ nil) do
    iters = iters || calibrate(fun)

    samples =
      for _ <- 1..5 do
        {t, _} = :timer.tc(fn -> loop(fun, iters) end)
        t / iters
      end

    samples |> Enum.sort() |> Enum.at(2) |> fmt()
  end

  defp calibrate(fun) do
    {t, _} = :timer.tc(fn -> loop(fun, 20) end)
    per = max(t / 20, 0.01)
    trunc(200_000 / per) |> max(20) |> min(1_000_000)
  end

  defp loop(_fun, 0), do: :ok

  defp loop(fun, n) do
    fun.()
    loop(fun, n - 1)
  end

  defp parallel_ops(workers, ms, fun) do
    deadline = System.monotonic_time(:millisecond) + ms

    1..workers
    |> Enum.map(fn _ -> Task.async(fn -> count_until(fun, deadline, 0) end) end)
    |> Task.await_many(60_000)
    |> Enum.sum()
    |> then(&trunc(&1 * 1000 / ms))
  end

  defp count_until(fun, deadline, n) do
    fun.()

    if rem(n, 64) == 0 and System.monotonic_time(:millisecond) >= deadline,
      do: n + 1,
      else: count_until(fun, deadline, n + 1)
  end

  defp pct(sorted, p) do
    idx = min(length(sorted) - 1, trunc(length(sorted) * p / 100))
    Float.round(Enum.at(sorted, idx), 1)
  end

  defp fmt(v) when v >= 100, do: Float.round(v, 0) |> trunc()
  defp fmt(v) when v >= 10, do: Float.round(v, 1)
  defp fmt(v), do: Float.round(v, 3)

  defp header(text), do: IO.puts("\n\n=== #{text} ===")

  defp row([first | rest]) do
    IO.puts(
      "  " <>
        String.pad_trailing("#{first}", 40) <>
        Enum.map_join(rest, "", &String.pad_leading("#{&1}", 16))
    )
  end
end

GqlCacheBench.run()
