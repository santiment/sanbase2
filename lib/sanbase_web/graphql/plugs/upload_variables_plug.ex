defmodule SanbaseWeb.Graphql.UploadVariablesPlug do
  @moduledoc ~s"""
  Rejects a multipart GraphQL request that puts a file directly inside `variables`.

  A file is passed to a GraphQL `Upload` argument by naming its multipart part in the
  variables (`"images": ["image_1"]`). A part named like `variables[images][0]` is
  instead parsed by Plug into a `%Plug.Upload{}` nested in the variables map, which
  Absinthe cannot parse and crashes on. Such a request is malformed, so it gets a 400.
  """
  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{params: %{"variables" => variables}} = conn, _opts) do
    if contains_upload?(variables) do
      body =
        Jason.encode!(%{
          errors: [
            %{
              message:
                "Files must be sent as separate multipart parts and referenced by name in the variables."
            }
          ]
        })

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(400, body)
      |> halt()
    else
      conn
    end
  end

  def call(conn, _opts), do: conn

  defp contains_upload?(%Plug.Upload{}), do: true
  defp contains_upload?(%{} = map), do: Enum.any?(map, fn {_k, v} -> contains_upload?(v) end)
  defp contains_upload?(list) when is_list(list), do: Enum.any?(list, &contains_upload?/1)
  defp contains_upload?(_), do: false
end
