defmodule Sanbase.AI.ChatAIService do
  @moduledoc """
  Chat title generation for the AI chats.
  """

  require Logger

  alias Sanbase.AI.OpenAIClient
  alias Sanbase.Chat

  @doc """
  Generates and updates chat title based on the first user message (synchronous).
  """
  @spec generate_and_update_chat_title_sync(String.t(), String.t()) ::
          {:ok, Chat.t()} | {:error, String.t()}
  def generate_and_update_chat_title_sync(chat_id, first_message) do
    case openai_client().generate_chat_title(first_message) do
      {:ok, title} ->
        case Chat.update_chat_title(chat_id, title) do
          {:ok, updated_chat} ->
            Logger.info("Updated chat title for chat #{chat_id}")
            {:ok, updated_chat}

          {:error, reason} ->
            Logger.error("Failed to update chat title: #{reason}")
            {:error, "Failed to update chat title: #{reason}"}
        end

      {:error, reason} ->
        Logger.error("Failed to generate chat title: #{reason}")
        {:error, "Failed to generate chat title: #{reason}"}
    end
  end

  defp openai_client do
    Application.get_env(:sanbase, :openai_client, OpenAIClient)
  end
end
