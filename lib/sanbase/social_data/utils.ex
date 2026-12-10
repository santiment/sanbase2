defmodule Sanbase.SocialData.Utils do
  require Logger

  @doc ~s"""
  Extract the timeseries of the requested `element` from the `data` map of a metricshub
  response. `endpoint` is the metricshub endpoint that returned the data, like
  "/social_volume". It is used only when reporting an unexpected response.

  Since metrics-hub v1.4.0 the social endpoints key the data by the requested element
  (slug, search text, encoded search text or founder) even when only one element is
  requested:

      %{"bitcoin OR btc" => %{"2026-11-28T00:00:00Z" => 750, ...}}

  Older versions returned a flat timeseries for a single element:

      %{"2026-11-28T00:00:00Z" => 750, ...}

  Both shapes are accepted. An empty map means metricshub resolved no element (for
  example a slug without a social query), and is returned as an empty timeseries.
  Any other shape is reported with `report_unexpected_response/2`.
  """
  @spec element_timeseries(term(), term(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def element_timeseries(data, element, endpoint) when is_map(data) and is_binary(element) do
    case data do
      %{^element => %{} = timeseries} ->
        {:ok, timeseries}

      empty when map_size(empty) == 0 ->
        {:ok, %{}}

      _ ->
        if flat_timeseries?(data) do
          {:ok, data}
        else
          report_unexpected_response(
            endpoint,
            "no data for #{inspect(element)}. " <>
              "Got the keys: #{inspect(data |> Map.keys() |> Enum.take(5))}"
          )
        end
    end
  end

  def element_timeseries(data, element, endpoint) do
    report_unexpected_response(
      endpoint,
      "expected the data for #{inspect(element)} to be a map, got: #{inspect(data, limit: 5)}"
    )
  end

  defp flat_timeseries?(data) do
    Enum.all?(data, fn {key, value} ->
      not is_map(value) and match?({:ok, _, _}, DateTime.from_iso8601(key))
    end)
  end

  @doc ~s"""
  Log a metricshub response that sanbase cannot parse and report it to Sentry.

  A response like this usually means that metricshub changed its response format, so
  it must not go unnoticed. The error is not raised, so the caller still returns an
  error tuple to the API user. A `Logger.error/1` alone does not reach Sentry, as the
  Sentry logger handler only reports crashes.
  """
  @spec report_unexpected_response(String.t(), String.t()) :: {:error, String.t()}
  def report_unexpected_response(endpoint, reason) do
    error = "Unexpected metricshub response from #{endpoint}: #{reason}"
    Logger.error("[SocialData] #{error}")

    Sentry.capture_message("Unexpected metricshub response",
      level: :error,
      tags: %{metricshub_endpoint: endpoint},
      extra: %{endpoint: endpoint, reason: reason}
    )

    {:error, error}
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
