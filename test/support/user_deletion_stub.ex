defmodule Sanbase.UserDeletionStub do
  @moduledoc """
  Points every external client used by `Sanbase.Accounts.Deletion` to one `Req.Test`
  stub, with fake credentials, and enables the external steps.

  Every request is sent to the test process as `{:external_request, service, request}`,
  where the request is a map with `:method`, `:path`, `:query`, `:body` and `:version`.
  """

  alias Sanbase.Accounts.Deletion

  @stub_name __MODULE__

  @configs [
    {Deletion, [delete_external?: true]},
    {Sanbase.StripeApi, []},
    {Sanbase.StripeConfig, [api_key: "stripe_test_key"]},
    {Sanbase.Intercom, [api_key: "intercom_test_key"]},
    {Sanbase.Email.MailjetApi, []},
    {Sanbase.TemplateMailer, [api_key: "mailjet_test_key", secret: "mailjet_test_secret"]},
    {Sanbase.Affiliate.FirstPromoterApi, [api_key: "firstpromoter_test_key"]},
    {Sanbase.PostHog,
     [personal_api_key: "posthog_test_key", project_id: "42", host: "https://eu.posthog.com"]}
  ]

  @doc """
  `overrides` maps a service to `{status, body}`, used for all its requests, or to a
  function that receives the request and returns `{status, body}` or `:default`.
  """
  def setup_stub(overrides \\ %{}) do
    Req.Test.set_req_test_to_shared(%{})
    client = Application.get_env(:sanbase, :mailjet_api)
    Application.put_env(:sanbase, :mailjet_api, Sanbase.Email.MailjetApi)

    restore =
      for {module, config} <- @configs do
        previous = Application.get_env(:sanbase, module)
        config = Keyword.put(config, :req_options, plug: {Req.Test, @stub_name})
        Application.put_env(:sanbase, module, Keyword.merge(previous || [], config))
        {module, previous}
      end

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:sanbase, :mailjet_api, client)

      for {module, previous} <- restore do
        if previous,
          do: Application.put_env(:sanbase, module, previous),
          else: Application.delete_env(:sanbase, module)
      end
    end)

    stub(overrides)
  end

  @doc "Replace the responses."
  def stub(overrides) do
    test_pid = self()

    Req.Test.stub(@stub_name, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      service = service(conn.host)

      request = %{
        method: conn.method,
        path: conn.request_path,
        query: URI.decode_query(conn.query_string),
        body: decode(body),
        version: conn |> Plug.Conn.get_req_header("intercom-version") |> List.first()
      }

      send(test_pid, {:external_request, service, request})

      {status, body} =
        case overrides[service] do
          nil ->
            default(service, request)

          fun when is_function(fun) ->
            with :default <- fun.(request), do: default(service, request)

          response ->
            response
        end

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)

    :ok
  end

  defp service("api.stripe.com"), do: :stripe
  defp service("api.intercom.io"), do: :intercom
  defp service("api.mailjet.com"), do: :mailjet
  defp service("eu.posthog.com"), do: :posthog
  defp service("firstpromoter.com"), do: :firstpromoter

  defp default(:stripe, %{method: "GET", path: "/v1/customers"}), do: {200, %{"data" => []}}

  defp default(:stripe, %{method: "DELETE", path: "/v1/customers/" <> id}),
    do: {200, %{"id" => id, "deleted" => true}}

  defp default(:intercom, %{path: "/contacts/search"}),
    do: {200, %{"data" => [%{"id" => "contact_1", "external_id" => nil}]}}

  defp default(:intercom, _), do: {200, %{"id" => "1"}}
  defp default(:mailjet, %{method: "GET"}), do: {200, %{"Data" => [%{"ID" => 77}]}}
  defp default(:mailjet, %{method: "DELETE"}), do: {200, %{}}
  defp default(:posthog, _), do: {202, %{"persons_found" => 1, "deletion_errors" => []}}

  # One lead found by user id, then nothing. The requests of one run come from one
  # process, so it remembers what it deleted.
  defp default(:firstpromoter, %{path: "/api/v1/leads/delete", query: %{"uid" => _}} = request) do
    key = {:firstpromoter_deleted, request.query}

    if Process.get(key) do
      {404, %{"error" => "Lead not found."}}
    else
      Process.put(key, true)
      {200, %{"message" => "Lead removed."}}
    end
  end

  defp default(:firstpromoter, _), do: {404, %{"error" => "Not found."}}

  defp decode(""), do: nil

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      _ -> URI.decode_query(body)
    end
  end
end
