defmodule Sanbase.MCP2.AssetSlug do
  @moduledoc "Checks the asset slugs that come in tool arguments."

  alias Sanbase.MCP2.Error

  # An ETS table of all slugs in prod and dev, a database query in the test env
  @slugs_module Application.compile_env(:sanbase, :available_slugs_module)

  @doc "The slug as the catalog spells it."
  @spec resolve(String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def resolve(asset) do
    asset = String.trim(asset)

    # A few group slugs are upper case, so the slug is tried as given first
    case Enum.find([asset, String.downcase(asset)], &@slugs_module.valid_slug?/1) do
      nil ->
        {:error,
         Error.permanent(:unknown_asset, "\"#{asset}\" is not an asset slug.", [
           "Use the lowercase slug, for example \"bitcoin\" and not \"BTC\"."
         ])}

      slug ->
        {:ok, slug}
    end
  end
end
