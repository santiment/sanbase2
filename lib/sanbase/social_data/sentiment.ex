defmodule Sanbase.SocialData.Sentiment do
  import Sanbase.Utils.ErrorHandling
  import Sanbase.SocialData.Utils, only: [maybe_add_and_rename_field: 4]

  require Mockery.Macro

  alias Sanbase.Utils.Config
  alias Sanbase.SocialData.SocialHelper
  alias Sanbase.SocialData.Utils

  defp http_client, do: Mockery.Macro.mockable(HTTPoison)

  @recv_timeout 25_000

  @supported_sentiment_types [
    "positive",
    "negative",
    "balance",
    "volume_consumed",
    "weighted",
    "bearish",
    "bullish",
    "neutral"
  ]
  def supported_sentiment_types(), do: @supported_sentiment_types

  def sentiment(selector, from, to, interval, source, type) do
    with {:ok, selector_name, selector_value} <-
           SocialHelper.social_metrics_selector_handler(selector) do
      sentiment_request(
        {selector_name, selector_value},
        selector,
        from,
        to,
        interval,
        source,
        type
      )
      |> handle_response(selector, selector_value, type)
    end
  end

  defp handle_response(response, selector, selector_value, type) do
    case response do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, result} ->
            sentiment_result(result, selector_value, "/sentiment_#{type}")

          {:error, error} ->
            error_result(
              "Cannot decode sentiment #{type} response for #{inspect(selector)}: #{Exception.message(error)}"
            )
        end

      {:ok, %HTTPoison.Response{status_code: status}} ->
        warn_result("Error status #{status} fetching sentiment #{type} for #{inspect(selector)}")

      {:error, %HTTPoison.Error{} = error} ->
        error_result(
          "Cannot fetch sentiment #{type} data for #{inspect(selector)}: #{HTTPoison.Error.message(error)}"
        )

      {:error, error} ->
        {:error, error}
    end
  end

  defp sentiment_request(
         {selector_name, selector_value},
         selector,
         from,
         to,
         interval,
         source,
         type
       ) do
    url = "#{metrics_hub_url()}/sentiment_#{type}"

    options = [
      recv_timeout: @recv_timeout,
      params:
        [
          {selector_name, selector_value},
          {"from_timestamp", from |> DateTime.truncate(:second) |> DateTime.to_iso8601()},
          {"to_timestamp", to |> DateTime.truncate(:second) |> DateTime.to_iso8601()},
          {"interval", interval},
          {"source", source}
        ]
        |> maybe_add_and_rename_field(selector, :only_project_channels, "project")
        |> maybe_add_and_rename_field(selector, :only_project_channels_spec, "project_spec")
    ]

    http_client().get(url, [], options)
  end

  defp sentiment_result(%{"data" => data}, selector_value, endpoint) do
    with {:ok, timeseries} <- Utils.element_timeseries(data, selector_value, endpoint) do
      result =
        Enum.map(timeseries, fn {datetime, value} ->
          %{
            datetime: Sanbase.Utils.DateTime.from_iso8601!(datetime),
            value: value
          }
        end)
        |> Enum.sort_by(& &1.datetime, {:asc, DateTime})

      {:ok, result}
    end
  end

  defp sentiment_result(result, _selector_value, endpoint) do
    Utils.report_unexpected_response(endpoint, inspect(result, limit: 5))
  end

  defp metrics_hub_url() do
    Config.module_get(Sanbase.SocialData, :metricshub_url)
  end
end
