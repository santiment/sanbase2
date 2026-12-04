defmodule Sanbase.ExternalServices.Coinmarketcap.CryptocurrencyInfo do
  use Tesla

  alias Sanbase.Project
  alias Sanbase.ExternalServices.Coinmarketcap

  require Logger
  alias Sanbase.Utils.Config

  defstruct [:slug, :logo]

  plug(Sanbase.ExternalServices.RateLimiting.Middleware, name: :api_coinmarketcap_rate_limiter)

  plug(Tesla.Middleware.Headers, [
    {"X-CMC_PRO_API_KEY", Config.module_get(Coinmarketcap, :api_key)}
  ])

  plug(Tesla.Middleware.BaseUrl, Config.module_get(Coinmarketcap, :api_url))
  plug(Tesla.Middleware.Compression, max_body_size: 32 * 1024 * 1024)
  plug(Tesla.Middleware.Logger)

  def fetch_data(projects) when is_list(projects) and length(projects) <= 100 do
    projects_count = Enum.count(projects)
    Logger.info("[CMC] Fetching data for #{projects_count} projects")

    coinmarketcap_ids =
      Enum.map(projects, &Project.coinmarketcap_id/1)
      |> Enum.sort()

    "v2/cryptocurrency/info?slug=#{Enum.join(coinmarketcap_ids, ",")}"
    |> get()
    |> case do
      {:ok, %Tesla.Env{status: 200, body: body}} ->
        case parse_json(body) do
          {:ok, data} ->
            Logger.info(
              "[CMC] Successfully fetched cryptocurrency info for: #{projects_count} projects."
            )

            {:ok, data}

          :error ->
            error_msg =
              "[CMC] Failed fetching cryptocurrency info for: #{projects_count} projects. Invalid response body"

            Logger.error(error_msg)
            {:error, error_msg}
        end

      {:ok, %Tesla.Env{} = resp} ->
        handle_error_response(projects, resp)

      {:error, reason} ->
        error_msg =
          "[CMC] Failed fetching cryptocurrency info for: #{projects_count} projects. Reason: #{inspect(reason)}"

        Logger.error(error_msg)
        {:error, error_msg}
    end
  end

  def fetch_data(_projects) do
    {:error,
     """
     Accepting over 100 projects will most probably result in very long URL.
     URLs over 2,000 characters are considered problematic.
     """}
  end

  defp handle_error_response(projects, resp) do
    %Tesla.Env{status: status, body: body} = resp
    projects_count = Enum.count(projects)

    cleaned_projects =
      case parse_invalid_slugs_error(body) do
        [] -> projects
        invalid_slugs -> clean_invalid_slugs(projects, invalid_slugs)
      end

    # Retry only if some invalid slugs were removed, otherwise the same request
    # would be sent again forever.
    if cleaned_projects == projects do
      error_msg =
        "[CMC] Failed fetching cryptocurrency info for: #{projects_count} projects. Status: #{status}"

      Logger.warning(error_msg)
      {:error, error_msg}
    else
      fetch_data(cleaned_projects)
    end
  end

  defp parse_invalid_slugs_error(error) do
    case Jason.decode(error) do
      {:ok, %{"status" => %{"error_message" => ~s|Invalid values for "slug": | <> slugs}}} ->
        split_invalid_slugs(slugs)

      {:ok, %{"status" => %{"error_message" => ~s|Invalid value for "slug": | <> slug}}} ->
        split_invalid_slugs(slug)

      _ ->
        []
    end
  end

  defp split_invalid_slugs(slugs) do
    slugs
    |> String.trim_leading("\"")
    |> String.trim_trailing("\"")
    |> String.split(",")
  end

  defp clean_invalid_slugs(projects, invalid_slugs) do
    Enum.reject(projects, fn project ->
      Project.coinmarketcap_id(project) in invalid_slugs
    end)
  end

  defp parse_json(json) do
    case Jason.decode(json) do
      {:ok, %{"data" => data}} when is_map(data) ->
        {:ok,
         for {_, %{"slug" => slug, "logo" => logo}} <- data do
           %__MODULE__{slug: slug, logo: logo}
         end}

      _ ->
        :error
    end
  end
end
