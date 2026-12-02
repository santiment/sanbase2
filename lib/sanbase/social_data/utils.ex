defmodule Sanbase.SocialData.Utils do
  @doc ~s"""
  Extract the timeseries of the requested `element` from the `data` map of a metricshub
  response.

  Since metrics-hub v1.4.0 the social endpoints key the data by the requested element
  (slug, search text, encoded search text or founder) even when only one element is
  requested:

      %{"bitcoin OR btc" => %{"2026-11-28T00:00:00Z" => 750, ...}}

  Older versions returned a flat timeseries for a single element:

      %{"2026-11-28T00:00:00Z" => 750, ...}

  Both shapes are accepted. An empty map means metricshub resolved no element (for
  example a slug without a social query), and is returned as an empty timeseries.
  """
  @spec element_timeseries(map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def element_timeseries(data, element) when is_map(data) and is_binary(element) do
    case data do
      %{^element => %{} = timeseries} ->
        {:ok, timeseries}

      empty when map_size(empty) == 0 ->
        {:ok, %{}}

      _ ->
        if flat_timeseries?(data) do
          {:ok, data}
        else
          {:error,
           "Unexpected metricshub response: no data for #{inspect(element)}. " <>
             "Got the keys: #{inspect(data |> Map.keys() |> Enum.take(5))}"}
        end
    end
  end

  def element_timeseries(data, element) do
    {:error, "Unexpected metricshub response for #{inspect(element)}: #{inspect(data, limit: 5)}"}
  end

  defp flat_timeseries?(data) do
    Enum.all?(data, fn {key, value} ->
      not is_map(value) and match?({:ok, _, _}, DateTime.from_iso8601(key))
    end)
  end

  def maybe_add_and_rename_field(map, selector, key, as_key) when is_map(map) do
    if value = Map.get(selector, key) do
      Map.put(map, as_key, value)
    else
      map
    end
  end

  def maybe_add_and_rename_field(list, selector, key, as_key) when is_list(list) do
    if value = Map.get(selector, key) do
      [{as_key, value}] ++ list
    else
      list
    end
  end
end
