defmodule Sanbase.Email.MailjetApiBehaviour do
  @callback subscribe(atom(), String.t() | [String.t()]) :: :ok | {:error, term()}
  @callback unsubscribe(atom(), String.t() | [String.t()]) :: :ok | {:error, term()}
  @callback fetch_list_emails(atom()) :: {:ok, [String.t()]} | {:error, term()}
  @callback fetch_list_subscribed_emails(atom()) :: {:ok, [String.t()]} | {:error, term()}
  @callback delete_contact(String.t()) :: {:ok, :deleted | :not_found} | {:error, String.t()}
  @callback send_campaign(atom(), String.t(), keyword()) :: :ok | {:error, term()}
end

defmodule Sanbase.Email.MailjetApi do
  @behaviour Sanbase.Email.MailjetApiBehaviour

  require Logger
  alias Sanbase.Utils.Config

  @base_url "https://api.mailjet.com/v3/REST/"
  # Only the v4 API can delete a contact
  @contacts_v4_url "https://api.mailjet.com/v4/contacts/"
  @default_fetch_page_limit 1000
  @bi_weekly_list_id -1
  @monthly_newsletter_list_id 61_085
  @mailjet_sanr_list_id 10_321_582
  @alpha_naratives_list_id 10_321_590
  @metric_updates_list_id 10_327_883
  @dev_metric_updates_list_id 10_326_671
  @stage_metric_updates_list_id 10_326_676
  @new_registrations_list_id 10_327_896

  @mailjet_lists %{
    bi_weekly: @bi_weekly_list_id,
    monthly_newsletter: @monthly_newsletter_list_id,
    sanr_network_emails: @mailjet_sanr_list_id,
    alpha_naratives_emails: @alpha_naratives_list_id,
    metric_updates: @metric_updates_list_id,
    metric_updates_dev: @dev_metric_updates_list_id,
    metric_updates_stage: @stage_metric_updates_list_id,
    new_registrations: @new_registrations_list_id
  }

  def client do
    Application.get_env(:sanbase, :mailjet_api, __MODULE__)
  end

  @doc """
  Creates and sends a campaign to a specified contact list.

  ## Parameters

  * `list_atom` - The atom representing the contact list to send to
  * `html_content` - The HTML content of the email
  * `opts` - Additional options for the campaign
    * `:title` - The title of the campaign (default: "Metric Updates")
    * `:subject` - The subject line of the email (default: "Metric Updates")
    * `:sender_email` - The sender email address (default: "metrics@santiment.net")
    * `:sender_name` - The sender name (default: "Santiment Metrics")
    * `:locale` - The locale for the campaign (default: "en_US")
    * `:text_content` - The plain text content of the email (default: "")


  ## Returns

  * `:ok` - If the campaign was successfully created and sent
  * `{:error, reason}` - If there was an error at any step

  ## Example

  ```elixir
  html_content = \"\"\"
  <h2>New Metrics Available</h2>
  <p>We've added the following metrics:</p>
  <ul>
    <li>Price/Volume Correlation</li>
    <li>Exchange Inflow</li>
  </ul>
  <p><a href=\\"[[UNSUB_LINK_EN]]\\">Unsubscribe</a></p>
  \"\"\"

  Sanbase.Email.MailjetApi.send_campaign(
    :metric_updates_dev,
    html_content,
    [
      title: "April Metrics Update",
      subject: "New Metrics Available - April 2025"
    ]
  )
  ```
  """
  @spec send_campaign(atom(), String.t(), keyword()) :: :ok | {:error, term()}
  def send_campaign(list_atom, html_content, opts \\ []) do
    campaign_url = @base_url <> "campaigndraft"
    list_id = resolve_list_id(list_atom)

    # Default sender information can be overridden through opts
    title = Keyword.get(opts, :title, "Metric Updates")
    subject = Keyword.get(opts, :subject, "Metric Updates")
    sender_email = Keyword.get(opts, :sender_email, "support@santiment.net")
    sender_name = Keyword.get(opts, :sender_name, "Santiment Metrics")
    locale = Keyword.get(opts, :locale, "en_US")
    text_content = Keyword.get(opts, :text_content, "")

    # Create campaign draft
    draft_data = %{
      "Title" => title,
      "Subject" => subject,
      "SenderEmail" => sender_email,
      "Sender" => sender_name,
      "ContactsListID" => list_id,
      "Locale" => locale
    }

    result =
      with true <- has_mailjet_params?(),
           {:ok, %{body: %{"Data" => data}}} <- make_request(:post, campaign_url, draft_data),
           draft_id when is_integer(draft_id) <- get_draft_id(data),

           # Calculate URLs and prepare content data
           content_url = "#{campaign_url}/#{draft_id}/detailcontent",
           content_data = %{
             "Headers" => "object",
             "Html-part" => html_content,
             "Text-part" => text_content
           },
           {:ok, _content_response} <- make_request(:post, content_url, content_data),

           # Send the campaign
           send_url = "#{campaign_url}/#{draft_id}/send",
           {:ok, _send_response} <- make_request(:post, send_url, %{}) do
        Logger.info("Campaign successfully created and sent to list #{list_atom}")
        :ok
      else
        {:draft_id_error, reason} ->
          Logger.error("Failed to extract draft ID: #{inspect(reason)}")
          {:error, reason}

        {:ok, response} ->
          Logger.error("Unexpected response format from Mailjet API: #{inspect(response)}")
          {:error, {:unexpected_format, response}}

        {:error, response} ->
          Logger.error(
            "Failed to create/send campaign to list #{list_atom}: #{inspect(response)}"
          )

          {:error, response}
      end

    # Log the complete result for debugging
    Logger.debug("Campaign operation result: #{inspect(result)}")

    result
  end

  # Helper function to extract draft ID from response
  defp get_draft_id(data) when is_list(data) and data != [] do
    case Enum.at(data, 0) do
      %{"ID" => id} when is_integer(id) ->
        id

      other ->
        Logger.error("Could not find ID in draft data: #{inspect(other)}")
        {:draft_id_error, {:invalid_draft_data, other}}
    end
  end

  defp get_draft_id(data) do
    Logger.error("Invalid draft data structure: #{inspect(data)}")
    {:draft_id_error, {:invalid_data_structure, data}}
  end

  # Helper function to make HTTP requests to Mailjet API
  defp make_request(method, url, data) do
    Logger.debug("Making #{method} request to #{url} with data: #{inspect(data)}")

    try do
      result = apply(Req, method, [url, [json: data, headers: headers()]])

      case result do
        {:ok, %{status: status, body: body}} when status in 200..299 ->
          Logger.debug("Successful response from #{url}: #{inspect(body)}")
          {:ok, %{status: status, body: body}}

        {:ok, %{status: status, body: body}} ->
          Logger.error("Error response from #{url}: Status #{status}, Body: #{inspect(body)}")
          {:error, {:unexpected_format, body}}

        {:error, response} ->
          Logger.error("Error response from #{url}: #{inspect(response)}")
          {:error, response}
      end
    rescue
      error ->
        Logger.error("Error making request to Mailjet API #{url}: #{inspect(error)}")
        {:error, error}
    end
  end

  def subscribe(list_atom, email_or_emails) do
    subscribe_unsubscribe(list_atom, email_or_emails, :subscribe)
  end

  def unsubscribe(list_atom, email_or_emails) do
    subscribe_unsubscribe(list_atom, email_or_emails, :unsubscribe)
  end

  def fetch_list_emails(list_atom) do
    case resolve_list_id(list_atom) do
      nil ->
        {:error, :list_not_configured}

      list_id ->
        case fetch_all_list_emails(list_id, 0, []) do
          {:ok, emails} ->
            Logger.info("Successfully fetched #{length(emails)} emails from list #{list_atom}")
            {:ok, emails}

          {:error, _} = error ->
            error
        end
    end
  rescue
    error ->
      Logger.error(
        "Error fetching emails from Mailjet list #{list_atom}. Reason: #{inspect(error)}"
      )

      {:error, error}
  end

  @doc """
  Returns the emails of the contacts that receive the list's campaigns: on the
  list, not unsubscribed from it and not excluded from all campaigns.
  """
  def fetch_list_subscribed_emails(list_atom) do
    case resolve_list_id(list_atom) do
      nil ->
        {:error, :list_not_configured}

      list_id ->
        with {:ok, contacts} <- fetch_all_pages("contact", ContactsList: list_id),
             {:ok, recipients} <- fetch_all_pages("listrecipient", ContactsList: list_id) do
          subscribed_contact_ids =
            for %{"ContactID" => id, "IsUnsubscribed" => false} <- recipients,
                into: MapSet.new(),
                do: id

          emails =
            for %{"ID" => id, "Email" => email} = contact <- contacts,
                MapSet.member?(subscribed_contact_ids, id),
                contact["IsExcludedFromCampaigns"] != true,
                do: email

          {:ok, emails}
        end
    end
  rescue
    error ->
      Logger.error(
        "Error fetching subscribed emails from Mailjet list #{list_atom}. Reason: #{inspect(error)}"
      )

      {:error, error}
  end

  @doc """
  Permanently delete the contact from Mailjet and from every list it is on.

  Mailjet anonymizes the contact immediately and deletes its records after 30 days.
  https://dev.mailjet.com/docs/email-api/contact-management/gdpr-delete-contacts
  """
  def delete_contact(email) when is_binary(email) do
    url = @base_url <> "contact/" <> URI.encode(email, &URI.char_unreserved?/1)

    case contact_request(:get, url) do
      {:ok, %{status: 200, body: %{"Data" => [%{"ID" => id} | _]}}} ->
        case contact_request(:delete, @contacts_v4_url <> to_string(id)) do
          {:ok, %{status: 200}} -> {:ok, :deleted}
          error -> {:error, contact_error(error)}
        end

      {:ok, %{status: 404}} ->
        {:ok, :not_found}

      error ->
        {:error, contact_error(error)}
    end
  end

  # private

  defp contact_request(method, url) do
    opts = [method: method, url: url, headers: headers(), receive_timeout: 30_000, retry: false]
    Req.request(opts ++ req_options())
  end

  # The URL and the body hold the email, so only the status is reported.
  defp contact_error({:ok, %{status: status}}), do: "Mailjet responded with HTTP #{status}"

  defp contact_error({:error, exception}),
    do: "Could not reach Mailjet: #{Exception.message(exception)}"

  defp fetch_all_list_emails(list_id, offset, acc) do
    case fetch_page("contact", [ContactsList: list_id], offset) do
      {:ok, data} ->
        emails = acc ++ Enum.map(data, & &1["Email"])

        if length(data) < fetch_page_limit(),
          do: {:ok, emails},
          else: fetch_all_list_emails(list_id, offset + fetch_page_limit(), emails)

      {:error, _} = error ->
        error
    end
  end

  defp fetch_all_pages(resource, params, offset \\ 0, acc \\ []) do
    case fetch_page(resource, params, offset) do
      {:ok, data} ->
        acc = acc ++ data

        if length(data) < fetch_page_limit(),
          do: {:ok, acc},
          else: fetch_all_pages(resource, params, offset + fetch_page_limit(), acc)

      {:error, _} = error ->
        error
    end
  end

  defp fetch_page(resource, params, offset) do
    url = @base_url <> resource

    opts =
      [
        headers: headers(),
        params: params ++ [Limit: fetch_page_limit(), Offset: offset]
      ] ++ req_options()

    case Req.get!(url, opts) do
      %{status: 200, body: %{"Data" => data}} ->
        {:ok, data}

      %{status: _status} = response ->
        Logger.error(
          "Error fetching Mailjet #{resource} #{inspect(params)}: #{inspect(response)}"
        )

        {:error, response.body}
    end
  end

  defp fetch_page_limit do
    case Application.get_env(:sanbase, __MODULE__, [])
         |> Keyword.get(:fetch_list_page_limit, @default_fetch_page_limit) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_fetch_page_limit
    end
  end

  defp req_options do
    case Application.get_env(:sanbase, __MODULE__, []) |> Keyword.get(:req_options, []) do
      opts when is_list(opts) -> opts
      _ -> []
    end
  end

  defp subscribe_unsubscribe(list_atom, email_or_emails, action) do
    case resolve_list_id(list_atom) do
      nil ->
        Logger.info(
          "Mailjet list #{inspect(list_atom)} is not configured for this environment; skipping #{action}."
        )

        :ok

      list_id ->
        contacts =
          email_or_emails
          |> List.wrap()
          |> Enum.map(fn email -> %{"Email" => email} end)

        %{
          "Contacts" => contacts,
          "Action" => mailjet_action(list_atom, action)
        }
        |> Jason.encode!()
        |> manage_subscription(list_id, action)
    end
  end

  # Subscriptions to the marketing newsletter list only happen after an explicit
  # opt-in by the user, so "addforce" is used to re-add contacts that have
  # previously unsubscribed from it. "addnoforce" leaves such contacts unsubscribed.
  defp mailjet_action(:marketing_newsletter, :subscribe), do: "addforce"
  defp mailjet_action(_list_atom, :subscribe), do: "addnoforce"
  defp mailjet_action(_list_atom, :unsubscribe), do: "remove"

  # Resolves a list atom to its Mailjet list id. Most lists have static ids; the
  # api_business_onboarding and marketing_newsletter list ids are provided
  # per-environment via config so that dev/stage never write to the production
  # list (nil => calls no-op).
  defp resolve_list_id(:api_business_onboarding),
    do: configured_list_id(:api_business_onboarding_list_id)

  defp resolve_list_id(:marketing_newsletter),
    do: configured_list_id(:marketing_newsletter_list_id)

  defp resolve_list_id(list_atom), do: @mailjet_lists[list_atom]

  defp configured_list_id(config_key) do
    case Config.module_get(__MODULE__, config_key, nil) do
      id when is_integer(id) ->
        id

      id when is_binary(id) ->
        case Integer.parse(id) do
          {int, _} -> int
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp manage_subscription(body_json, list_id, action) do
    HTTPoison.post(
      @base_url <> "contactslist/#{list_id}/managemanycontacts",
      body_json,
      headers()
    )
    |> case do
      {:ok, %HTTPoison.Response{status_code: 201}} ->
        Logger.info("Email #{action} to Mailjet: #{body_json}")
        :ok

      {:ok, %HTTPoison.Response{status_code: status, body: body}} ->
        Logger.error(
          "Error #{action} email to Mailjet: #{inspect(body_json)}}. Status: #{status}. Body: #{inspect(body)}"
        )

        {:error, body}

      {:error, reason} ->
        Logger.error(
          "Error #{action} email to Mailjet : #{body_json}}. Reason: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp basic_auth do
    Base.encode64(
      Config.module_get!(Sanbase.TemplateMailer, :api_key) <>
        ":" <> Config.module_get!(Sanbase.TemplateMailer, :secret)
    )
  end

  defp has_mailjet_params?() do
    has? =
      not is_nil(Config.module_get(Sanbase.TemplateMailer, :api_key)) and
        not is_nil(Config.module_get(Sanbase.TemplateMailer, :secret))

    if has? do
      true
    else
      {:error, "Missing Mailjet API key and/or secret"}
    end
  end

  defp headers do
    [
      {"Content-Type", "application/json"},
      {"Accept", "application/json"},
      {"Authorization", "Basic #{basic_auth()}"}
    ]
  end
end
