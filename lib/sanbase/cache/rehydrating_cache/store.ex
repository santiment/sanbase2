defmodule Sanbase.Cache.RehydratingCache.Store do
  def name(), do: :__rehydrating_cache_store__

  def put(store, key, data, ttl) when is_integer(ttl) and ttl > 0 do
    Sanbase.Cache.store_with_ttl(store, store_key(key), data, ttl)
  end

  def get(store, key) do
    Sanbase.Cache.get(store, store_key(key))
  end

  def delete(store, key) do
    Sanbase.Cache.clear(store, store_key(key))
  end

  # Wrap every key in a 3-tuple so `Sanbase.Cache.true_key/2` never treats a
  # caller's `{k, int}` key as a `{key, ttl}` wrapper.
  defp store_key(key), do: {__MODULE__, :entry, key}
end
