defmodule Sanbase.AI.ChatAIServiceTest do
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Mox

  alias Sanbase.AI.ChatAIService
  alias Sanbase.Chat

  setup :verify_on_exit!

  setup do
    user = insert(:user)

    {:ok, chat} =
      Chat.create_chat(%{
        title: "Test Chat",
        user_id: user.id,
        type: "academy_qa"
      })

    %{user: user, chat: chat}
  end

  describe "generate_and_update_chat_title_sync/2" do
    test "generates and updates chat title synchronously", %{chat: chat} do
      first_message = "What are the key metrics for Bitcoin analysis?"
      mock_title = "Bitcoin Analysis Metrics"

      expect(Sanbase.AI.MockOpenAIClient, :generate_chat_title, fn message ->
        assert message == first_message
        {:ok, mock_title}
      end)

      assert {:ok, updated_chat} =
               ChatAIService.generate_and_update_chat_title_sync(chat.id, first_message)

      # Verify the chat title was updated immediately
      assert updated_chat.title == mock_title

      # Verify in database too
      db_chat = Chat.get_chat(chat.id)
      assert db_chat.title == mock_title
    end

    @tag capture_log: true
    test "handles title generation errors", %{chat: chat} do
      first_message = "Test message"

      expect(Sanbase.AI.MockOpenAIClient, :generate_chat_title, fn message ->
        assert message == first_message
        {:error, "API error"}
      end)

      assert {:error, "Failed to generate chat title: API error"} =
               ChatAIService.generate_and_update_chat_title_sync(chat.id, first_message)

      # Chat title should remain unchanged
      updated_chat = Chat.get_chat(chat.id)
      assert updated_chat.title == "Test Chat"
    end
  end
end
