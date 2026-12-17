defmodule SanbaseWeb.Graphql.CacheCodec do
  @moduledoc """
  Turns cached values into binaries and back.

  A value is serialized with `:erlang.term_to_binary/1` and prefixed with one
  format byte:

    * `0` — the serialized term as is. Used below
      512 bytes, where compression makes the value bigger (a cached
      `{:ok, float}` is 16 bytes raw, 36 gzipped) and slower to read.
    * `1` — the serialized term compressed with zstd (built into OTP 28+).
      Compared to the gzip it replaced: 2-6x faster to encode and 15-20%
      smaller. Reads are unaffected — decoding is dominated by
      `:erlang.binary_to_term/1`, not by decompression.

  Every encoded value is a binary, which the provider relies on to tell a
  stored value from a miss and to sum the payload size.

  Numbers: `load_test/scripts/graphql_cache_microbench.exs`.
  """

  @raw 0
  @zstd 1
  @compress_threshold_bytes 512

  @spec encode(term()) :: binary()
  def encode(term) do
    binary = :erlang.term_to_binary(term)

    if byte_size(binary) < @compress_threshold_bytes do
      <<@raw, binary::binary>>
    else
      # :zstd returns iodata
      compressed = binary |> :zstd.compress() |> IO.iodata_to_binary()
      <<@zstd, compressed::binary>>
    end
  end

  @spec decode(binary()) :: term()
  def decode(<<@raw, binary::binary>>), do: :erlang.binary_to_term(binary)

  def decode(<<@zstd, compressed::binary>>) do
    compressed
    |> :zstd.decompress()
    |> IO.iodata_to_binary()
    |> :erlang.binary_to_term()
  end
end
