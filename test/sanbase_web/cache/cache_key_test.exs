defmodule SanbaseWeb.Graphql.CacheKeyTest do
  use ExUnit.Case, async: true

  alias SanbaseWeb.Graphql.Cache

  # The key used to contain a time bucket of ttl + max_ttl_offset + 0..179
  # seconds. With a 1 + 1 second TTL a bucket rolled over at least every 181
  # seconds, so this would not be a proof - the key simply has no input from
  # the clock any more, and the arguments are all that is left to compare.
  test "the same name and arguments give the same key and ttl" do
    args = %{slug: "bitcoin", metric: "price_usd", interval: "1d"}

    assert Cache.cache_key(:some_query, args) == Cache.cache_key(:some_query, args)
  end

  test "different arguments give different keys" do
    {key_1, _} = Cache.cache_key(:some_query, %{slug: "bitcoin"})
    {key_2, _} = Cache.cache_key(:some_query, %{slug: "ethereum"})
    {key_3, _} = Cache.cache_key(:other_query, %{slug: "bitcoin"})

    assert 3 == [key_1, key_2, key_3] |> Enum.uniq() |> length()
  end

  test "datetimes in the same ttl-sized window give the same key" do
    # 300 seconds windows: both datetimes are in the window starting 00:00:00
    {key_1, _} =
      Cache.cache_key(:some_query, %{from: ~U[2024-01-01 00:00:01Z]}, ttl: 300, max_ttl_offset: 1)

    {key_2, _} =
      Cache.cache_key(:some_query, %{from: ~U[2024-01-01 00:04:59Z]}, ttl: 300, max_ttl_offset: 1)

    {key_3, _} =
      Cache.cache_key(:some_query, %{from: ~U[2024-01-01 00:05:01Z]}, ttl: 300, max_ttl_offset: 1)

    assert key_1 == key_2
    assert key_1 != key_3
  end

  test "caching_params set the ttl of the entry and of the whole document" do
    args = %{slug: "bitcoin", caching_params: %{base_ttl: 600, max_ttl_offset: 1}}

    assert {_key, 600} = Cache.cache_key(:some_query, args)
    assert 600 == Process.get(:__change_absinthe_before_send_caching_ttl__)
  end

  test "the ttl is at most 1 hour, whatever the client asks for" do
    for {base_ttl, max_ttl_offset} <- [
          {1_000_000, 1},
          {3600, 100_000},
          {100, 1_000_000},
          {3599, 500},
          {1_000_000, 1_000_000}
        ],
        slug <- ["bitcoin", "ethereum", "santiment"] do
      args = %{slug: slug, caching_params: %{base_ttl: base_ttl, max_ttl_offset: max_ttl_offset}}

      assert {_key, ttl} = Cache.cache_key(:some_query, args)
      assert ttl in min(base_ttl, 3600)..3600
      assert ttl == Process.get(:__change_absinthe_before_send_caching_ttl__)
    end
  end

  test "a ttl under the bound is not changed" do
    assert {_key, 600} =
             Cache.cache_key(:some_query, %{slug: "bitcoin"}, ttl: 600, max_ttl_offset: 1)

    assert {_key, ttl} =
             Cache.cache_key(:some_query, %{slug: "bitcoin"}, ttl: 300, max_ttl_offset: 90)

    assert ttl in 300..389
  end
end
