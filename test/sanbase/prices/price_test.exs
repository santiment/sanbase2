defmodule Sanbase.PriceTest do
  use Sanbase.DataCase, async: false

  alias Sanbase.ClickhouseRepo
  alias Sanbase.Price

  setup do
    Sanbase.Cache.clear_all()
    :ok
  end

  describe "combined_marketcap_and_volume/5" do
    test "caches chunked (> 30 slugs) queries per from, to, interval and source" do
      slugs = Enum.map(1..31, &"slug_#{&1}")

      t1 = ~U[2026-01-01 00:00:00Z]
      t2 = ~U[2026-01-02 00:00:00Z]
      t3 = ~U[2026-01-03 00:00:00Z]
      ts = DateTime.to_unix(t1)

      counter = :counters.new(1, [])

      Sanbase.Mock.prepare_mock(ClickhouseRepo, :query, fn _sql, _args, _opts ->
        n = :counters.get(counter, 1) + 1
        :counters.put(counter, 1, n)
        {:ok, %{rows: [[ts, n * 1.0, 1.0, 1]]}}
      end)
      |> Sanbase.Mock.run_with_mocks(fn ->
        {:ok, first} = Price.combined_marketcap_and_volume(slugs, t1, t2, "1d")
        # Same parameters hit the cache (counter does not advance)
        {:ok, repeated} = Price.combined_marketcap_and_volume(slugs, t1, t2, "1d")
        assert repeated == first
        count_after_first = :counters.get(counter, 1)

        # Explicit default source shares the default cache entry
        {:ok, same_default_source} =
          Price.combined_marketcap_and_volume(slugs, t1, t2, "1d", source: "coinmarketcap")

        assert same_default_source == first
        assert :counters.get(counter, 1) == count_after_first

        # Changing `to`, `interval`, or `source` must each miss the cache
        {:ok, diff_to} = Price.combined_marketcap_and_volume(slugs, t1, t3, "1d")
        assert :counters.get(counter, 1) > count_after_first
        refute diff_to == first

        count_after_to = :counters.get(counter, 1)
        {:ok, diff_interval} = Price.combined_marketcap_and_volume(slugs, t1, t2, "1h")
        assert :counters.get(counter, 1) > count_after_to
        refute diff_interval == first

        count_after_interval = :counters.get(counter, 1)

        {:ok, diff_source} =
          Price.combined_marketcap_and_volume(slugs, t1, t2, "1d", source: "cryptocompare")

        assert :counters.get(counter, 1) > count_after_interval
        refute diff_source == first
      end)
    end
  end
end
