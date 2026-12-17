defmodule Sanbase.Intercom do
  @moduledoc """
  Intercom API client: creates contacts for newly registered users, updates
  contact attributes and fetches user events.
  """

  import Ecto.Query
  import Sanbase.Accounts.User.Ecto, only: [is_registered: 0]

  alias Sanbase.Utils.Config
  alias Sanbase.Accounts.{User, ProtectedUser, ActivityTracesConfig}
  alias Sanbase.Repo

  require Logger

  @user_events_url "https://api.intercom.io/events?type=user"
  @contacts_url "https://api.intercom.io/contacts"
  @user_delete_requests_url "https://api.intercom.io/user_delete_requests"
  @data_attributes_url "https://api.intercom.io/data_attributes"

  def sync_newly_registered_to_intercom() do
    since = Timex.shift(Timex.now(), hours: -30)

    if has_intercom_api_key?() do
      sync_newly_registered_to_intercom(since)
    end

    :ok
  end

  def sync_newly_registered_to_intercom(dt) do
    hidden_ids = intercom_hidden_ids()

    fetch_new_registrations_since(dt)
    # NDA-protected users must not be created as contacts in the external CRM.
    |> Enum.reject(&MapSet.member?(hidden_ids, &1))
    |> Enum.each(fn user_id ->
      if is_nil(get_contact_by_user_id(user_id)) do
        create_contact(user_id)
      end
    end)
  end

  # Protected-user id set to exclude from the CRM export, or an empty set
  # when the `hide_intercom` switch is off (then the rejects are no-ops).
  defp intercom_hidden_ids() do
    if ActivityTracesConfig.enabled?(:hide_intercom) do
      ProtectedUser.activity_traces_hidden_user_ids()
    else
      MapSet.new()
    end
  end

  def save_contacts_to_intercom(contacts) do
    contacts
    |> Enum.each(fn contact ->
      update_contact(contact["id"], contact)
    end)
  end

  def fetch_new_registrations_since(dt) do
    from(u in User, where: is_registered() and u.inserted_at > ^dt, select: u.id)
    |> Repo.all()
  end

  def create_contact(user_id) do
    body =
      %{
        role: "user",
        external_id: user_id
      }
      |> Jason.encode!()

    HTTPoison.post(@contacts_url, body, intercom_headers())
  end

  def create_data_attribute(name, type) do
    body =
      %{
        name: name,
        model: "contact",
        data_type: type
      }
      |> Jason.encode!()

    HTTPoison.post(@data_attributes_url, body, intercom_headers())
  end

  def list_data_attributes() do
    HTTPoison.get(@data_attributes_url <> "?model=contact", intercom_headers())
  end

  def get_contact_by_user_id(user_id) do
    body =
      %{
        query: %{
          field: "external_id",
          operator: "=",
          value: user_id |> to_string()
        }
      }
      |> Jason.encode!()

    with {:ok, response} <- HTTPoison.post("#{@contacts_url}/search", body, intercom_headers()) do
      response
      |> Map.get(:body)
      |> Jason.decode!()
      |> Map.get("data")
      |> List.first()
    end
  end

  def update_contact(intercom_id, params) do
    body_json = Jason.encode!(params)

    HTTPoison.put("#{@contacts_url}/#{intercom_id}", body_json, intercom_headers())
    |> case do
      {:ok, response} ->
        response

      {:error, reason} ->
        Logger.error("Error updating contact: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Permanently delete everything Intercom holds about the user, conversations included.
  Returns the number of deleted contacts.

  A user can have several contacts: their own, and leads created from the same email
  before they logged in. Contacts that belong to another Sanbase user are left alone.

  Each contact gets a permanent delete request, which Intercom completes within 90
  days, and is then deleted so it disappears from Intercom right away.
  """
  @spec delete_user_data(non_neg_integer(), String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def delete_user_data(user_id, email) do
    with {:ok, contact_ids} <- find_contact_ids(user_id, email),
         :ok <- delete_contacts(contact_ids) do
      {:ok, length(contact_ids)}
    end
  end

  defp find_contact_ids(user_id, email, starting_after \\ nil, acc \\ []) do
    external_id = to_string(user_id)
    by_id = %{field: "external_id", operator: "=", value: external_id}
    by_email = %{field: "email", operator: "=", value: email}
    conditions = if email, do: [by_id, by_email], else: [by_id]

    pagination =
      if starting_after,
        do: %{per_page: 150, starting_after: starting_after},
        else: %{per_page: 150}

    body = %{query: %{operator: "OR", value: conditions}, pagination: pagination}

    case request(:post, @contacts_url <> "/search", json: body) do
      {:ok, %{status: 200, body: %{"data" => contacts} = response}} ->
        ids =
          for %{"id" => id} = contact <- contacts,
              not other_users_contact?(contact["external_id"], external_id),
              do: id

        case get_in(response, ["pages", "next", "starting_after"]) do
          next when is_binary(next) and next != "" ->
            find_contact_ids(user_id, email, next, acc ++ ids)

          _ ->
            {:ok, acc ++ ids}
        end

      error ->
        {:error, request_error(error)}
    end
  end

  # A contact we created has the user id as its external id. A lead from the chat has
  # one generated by Intercom, a UUID, and belongs to whoever has the email.
  defp other_users_contact?(contact_external_id, external_id) do
    case Integer.parse(contact_external_id || "") do
      {_id, ""} -> contact_external_id != external_id
      _ -> false
    end
  end

  defp delete_contacts(contact_ids) do
    Enum.reduce_while(contact_ids, :ok, fn contact_id, :ok ->
      with {:ok, %{status: status}} when status in 200..299 <-
             request(:post, @user_delete_requests_url,
               json: %{intercom_user_id: contact_id},
               # The last version that documents this endpoint
               headers: %{"intercom-version" => "1.3"}
             ),
           {:ok, %{status: status}} when status in [200, 404] <-
             request(:delete, @contacts_url <> "/" <> contact_id) do
        {:cont, :ok}
      else
        error -> {:halt, {:error, request_error(error)}}
      end
    end)
  end

  defp request(method, url, opts \\ []) do
    req_options = Application.get_env(:sanbase, __MODULE__, []) |> Keyword.get(:req_options, [])

    [
      method: method,
      url: url,
      auth: {:bearer, intercom_api_key()},
      headers: %{"intercom-version" => "2.5"},
      receive_timeout: 30_000,
      retry: false
    ]
    |> Keyword.merge(opts)
    |> Keyword.merge(req_options)
    |> Req.request()
  end

  # The body can hold the user's data, so only the status is reported.
  defp request_error({:ok, %{status: status}}), do: "Intercom responded with HTTP #{status}"

  defp request_error({:error, exception}),
    do: "Could not reach Intercom: #{Exception.message(exception)}"

  def get_events_for_user(user_id, since \\ nil) do
    url = "#{@user_events_url}&user_id=#{user_id}"
    url = if since, do: "#{url}&since=#{since}", else: url

    fetch_all_events(url)
  end

  def has_intercom_api_key?() do
    apikey = intercom_api_key()
    is_binary(apikey) and apikey != ""
  end

  defp fetch_all_events(url, all_events \\ []) do
    case fetch_events(url) do
      {:ok, %{"events" => []}} ->
        all_events

      {:ok, %{"events" => events, "pages" => %{"next" => next}}} ->
        fetch_all_events(next, all_events ++ events)

      {:ok, %{"events" => events}} ->
        all_events ++ events

      {:error, _} ->
        all_events
    end
  end

  defp fetch_events(url) do
    HTTPoison.get(url, intercom_headers())
    |> case do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        Jason.decode(body)

      # Users that were never synced to Intercom have no contact there.
      # They have no events, so this is not an error.
      {:ok, %HTTPoison.Response{status_code: 404}} ->
        {:ok, %{"events" => []}}

      # Log only the status and Intercom's error codes: the response struct
      # also holds the request with its Authorization header, and the body
      # is not guaranteed to be free of user data.
      {:ok, %HTTPoison.Response{status_code: status, body: body}} ->
        Logger.warning(
          "Error fetching intercom events for url: #{url}. Status: #{status}. Errors: #{intercom_errors(body)}"
        )

        {:error, status}

      {:error, %HTTPoison.Error{} = error} ->
        Logger.error(
          "Error fetching intercom events for url: #{url}. Reason: #{HTTPoison.Error.message(error)}"
        )

        {:error, error}
    end
  end

  # Intercom errors look like
  # {"type": "error.list", "errors": [{"code": "...", "message": "..."}]}.
  # Anything else is left out of the logs.
  defp intercom_errors(body) do
    case Jason.decode(body) do
      {:ok, %{"type" => "error.list", "errors" => errors}} when is_list(errors) ->
        errors
        |> Enum.map(fn
          %{} = error -> "#{error["code"]}: #{error["message"]}"
          _ -> "unknown"
        end)
        |> Enum.join("; ")
        |> String.slice(0, 500)

      _ ->
        "(not an Intercom error list, body not logged)"
    end
  end

  defp intercom_headers() do
    [
      {"Content-Type", "application/json"},
      {"Accept", "application/json"},
      {"Authorization", "Bearer #{intercom_api_key()}"},
      {"Intercom-Version", "2.5"}
    ]
  end

  defp intercom_api_key() do
    Config.module_get(__MODULE__, :api_key)
  end
end
