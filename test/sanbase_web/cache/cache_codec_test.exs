defmodule SanbaseWeb.Graphql.CacheCodecTest do
  use ExUnit.Case, async: true

  alias SanbaseWeb.Graphql.CacheCodec

  @raw 0
  @zstd 1

  defp timeseries(points) do
    for i <- 1..points do
      %{datetime: DateTime.add(~U[2024-01-01 00:00:00Z], i, :day), value: i * 1.5}
    end
  end

  test "round-trips scalars, nested terms and large lists" do
    values = [
      {:ok, 1234.5678},
      {:ok, nil},
      {:ok, %{name: "Alice", tags: [:a, :b], nested: %{x: {1, 2}}}},
      {:ok, timeseries(1000)},
      %{data: %{"allProjects" => for(i <- 1..500, do: %{"slug" => "p#{i}", "rank" => i})}}
    ]

    for value <- values do
      assert value == value |> CacheCodec.encode() |> CacheCodec.decode()
    end
  end

  test "small values are stored uncompressed, with a 1 byte overhead" do
    value = {:ok, 1234.5678}
    raw = :erlang.term_to_binary(value)

    assert <<@raw, ^raw::binary>> = CacheCodec.encode(value)
  end

  test "values from 512 serialized bytes up are compressed" do
    below = {:ok, String.duplicate("a", 400)}
    above = {:ok, String.duplicate("a", 600)}

    assert byte_size(:erlang.term_to_binary(below)) < 512
    assert byte_size(:erlang.term_to_binary(above)) >= 512

    assert <<@raw, _::binary>> = CacheCodec.encode(below)
    assert <<@zstd, _::binary>> = encoded = CacheCodec.encode(above)
    assert byte_size(encoded) < byte_size(:erlang.term_to_binary(above))
  end

  test "the encoded value is always a binary" do
    for value <- [{:ok, 1}, {:ok, timeseries(5000)}] do
      assert is_binary(CacheCodec.encode(value))
    end
  end
end
