defmodule Sanbase.PostHog do
  @moduledoc """
  PostHog API client, used to delete the data of a user.

  Our frontends identify a logged in user with their Sanbase user id, which links
  everything they did, the anonymous visits before logging in included, to one person.
  """

  alias Sanbase.Utils.Config

  @doc "Whether the credentials needed by this module are set."
  @spec configured?() :: boolean()
  def configured?(), do: config(:personal_api_key) != "" and config(:project_id) != ""

  @doc """
  Queue the deletion of the person, their events and session recordings. Returns the
  number of persons found.

  PostHog removes the person within minutes and the events in a later batch job.
  https://posthog.com/docs/privacy/data-deletion
  """
  @spec delete_user_data(non_neg_integer()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def delete_user_data(user_id) do
    [
      url: "#{config(:host)}/api/projects/#{config(:project_id)}/persons/bulk_delete/",
      auth: {:bearer, config(:personal_api_key)},
      json: %{
        distinct_ids: [to_string(user_id)],
        delete_events: true,
        delete_recordings: true
      },
      receive_timeout: 30_000,
      retry: false
    ]
    |> Keyword.merge(Config.module_get(__MODULE__, :req_options, nil) || [])
    |> Req.post()
    |> case do
      # A 202 can still carry errors for the single persons
      {:ok, %{status: 202, body: %{"deletion_errors" => [_ | _]}}} ->
        {:error, "PostHog could not delete the person"}

      {:ok, %{status: 202, body: %{"persons_found" => count}}} ->
        {:ok, count}

      {:ok, %{status: 202}} ->
        {:error, "PostHog did not say whether it found the person"}

      {:ok, %{status: status}} ->
        {:error, "PostHog responded with HTTP #{status}"}

      {:error, exception} ->
        {:error, "Could not reach PostHog: #{Exception.message(exception)}"}
    end
  end

  defp config(key), do: to_string(Config.module_get(__MODULE__, key, nil))
end
