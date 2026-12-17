defmodule Sanbase.Affiliate.FirstPromoterApi do
  @moduledoc """
  Wrapper for the First Promoter API v1: https://docs.firstpromoter.com/api-reference-v1
  """

  require Logger
  alias Sanbase.Utils.Config

  alias Sanbase.Accounts.User

  @promoters_api_base_url "https://firstpromoter.com/api/v1/promoters/"

  @type promoter_args :: %{
          optional(:ref_id) => String.t(),
          optional(:coupon_code) => String.t()
        }
  @type promoter :: map()

  @spec list() :: {:ok, list(promoter)} | {:error, String.t()}
  def list() do
    do_list(promoters: [], page: 1)
  end

  @spec create(%User{}, promoter_args) :: {:ok, promoter} | {:error, String.t()}
  def create(user, args \\ %{})

  def create(%User{id: id, email: email}, args) when is_binary(email) do
    data = Map.merge(%{email: email, cust_id: id}, args) |> URI.encode_query()

    Path.join(@promoters_api_base_url, "create")
    |> http_client().post(
      data,
      headers() ++ [{"Content-Type", "application/x-www-form-urlencoded"}]
    )
    |> handle_response()
  end

  def create(_user, _),
    do: {:error, "Can't create promoter account. User doesn't have an email address."}

  @spec show(String.t()) :: {:ok, promoter} | {:error, String.t()}
  def show(user_id) do
    Path.join(@promoters_api_base_url, "show?cust_id=#{user_id}")
    |> http_client().get(headers())
    |> handle_response()
  end

  @spec update(String.t(), promoter_args) :: {:ok, promoter} | {:error, String.t()}
  def update(user_id, args) do
    data = Map.merge(%{cust_id: user_id}, args) |> URI.encode_query()

    Path.join(@promoters_api_base_url, "update")
    |> http_client().put(
      data,
      [{"Content-Type", "application/x-www-form-urlencoded"} | headers()]
    )
    |> handle_response()
  end

  @spec delete(String.t()) :: {:ok, promoter} | {:error, String.t()}
  def delete(user_id) do
    Path.join(@promoters_api_base_url, "delete?cust_id=#{user_id}")
    |> http_client().delete(headers())
    |> handle_response()
  end

  @doc """
  Delete everything FirstPromoter holds about the user: the promoter, when they joined
  the affiliate program, and the leads, when someone referred them. Returns the number
  of deleted records.

  Leads are deleted by user id and then by email, which finds those created before the
  user id was known. Not found is a success.
  """
  @spec delete_user_data(non_neg_integer(), String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def delete_user_data(user_id, email) do
    # A user id is the id of one promoter at most
    with {:ok, promoters} <- delete_once("promoters/delete", cust_id: user_id),
         {:ok, leads_by_id} <- delete_all("leads/delete", uid: user_id),
         {:ok, leads_by_email} <-
           if(email, do: delete_all("leads/delete", email: email), else: {:ok, 0}) do
      {:ok, promoters + leads_by_id + leads_by_email}
    end
  end

  def has_api_key?() do
    key = Config.module_get(__MODULE__, :api_key)
    is_binary(key) and key != ""
  end

  # One request deletes one record, so it is repeated until nothing is found. The limit
  # stops a loop if FirstPromoter keeps answering that it deleted something.
  @max_deletes_per_lookup 20

  defp delete_all(path, params, deleted \\ 0)

  defp delete_all(_path, _params, @max_deletes_per_lookup),
    do: {:error, "FirstPromoter still finds records after #{@max_deletes_per_lookup} deletes"}

  defp delete_all(path, params, deleted) do
    case delete_once(path, params) do
      {:ok, 1} -> delete_all(path, params, deleted + 1)
      {:ok, 0} -> {:ok, deleted}
      error -> error
    end
  end

  # The number of deleted records, 0 or 1
  defp delete_once(path, params) do
    [
      method: :delete,
      url: "https://firstpromoter.com/api/v1/" <> path,
      params: params,
      headers: [{"x-api-key", "#{Config.module_get(__MODULE__, :api_key)}"}],
      receive_timeout: 30_000,
      retry: false
    ]
    |> Keyword.merge(Config.module_get(__MODULE__, :req_options, nil) || [])
    |> Req.request()
    |> case do
      {:ok, %{status: status}} when status in 200..299 ->
        {:ok, 1}

      {:ok, %{status: 404}} ->
        {:ok, 0}

      # The body can hold the user's data, so only the status is reported
      {:ok, %{status: status}} ->
        {:error, "FirstPromoter responded with HTTP #{status}"}

      {:error, exception} ->
        {:error, "Could not reach FirstPromoter: #{Exception.message(exception)}"}
    end
  end

  # helpers
  defp do_list(promoters: promoters, page: page) do
    Path.join(@promoters_api_base_url, "list?page=#{page}")
    |> http_client().get(headers())
    |> handle_response()
    |> case do
      {:ok, []} ->
        promoters

      {:ok, new_promoters} ->
        do_list(promoters: promoters ++ new_promoters, page: page + 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp handle_response(response) do
    default_error_msg = "Error response from first promoter API"

    response
    |> case do
      {:ok, %HTTPoison.Response{status_code: code, body: body}} when code in 200..299 ->
        {:ok, Jason.decode!(body)}

      {:ok, %HTTPoison.Response{status_code: _code, body: body}} = response ->
        Logger.error("#{default_error_msg}: #{inspect(filter_response(response))}")
        {:error, Jason.decode!(body) |> Map.get("error", default_error_msg)}

      response ->
        Logger.error("#{default_error_msg}: #{inspect(filter_response(response))}")
        {:error, default_error_msg}
    end
  end

  defp http_client(), do: HTTPoison

  defp headers() do
    [
      {"x-api-key", "#{Config.module_get(__MODULE__, :api_key)}"}
    ]
  end

  defp filter_response(
         {:ok, %HTTPoison.Response{request: %HTTPoison.Request{headers: _}} = response}
       ) do
    response
    |> Map.put(:request, Map.put(Map.from_struct(response.request), :headers, "***filtered***"))
  end

  defp filter_response(other), do: other
end
