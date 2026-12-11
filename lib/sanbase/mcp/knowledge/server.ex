defmodule Sanbase.MCP.Knowledge.Server do
  @moduledoc """
  Team-only MCP server for the knowledge base, served at `/mcp_knowledge`.
  `handle_request/2` re-checks access so a routing mistake cannot expose it.
  """

  use Anubis.Server,
    name: "santiment-knowledge",
    version: "1.0.0",
    capabilities: [:tools]

  alias Sanbase.Accounts.User
  alias Sanbase.MCP.Auth
  alias Sanbase.MCP.Knowledge.Access

  @required_scope "mcp:knowledge"

  component(Sanbase.MCP.Knowledge.SearchKnowledgeTool)
  component(Sanbase.MCP.Knowledge.FetchEntryTool)
  component(Sanbase.MCP.Knowledge.AnswerQuestionTool)
  component(Sanbase.MCP.Knowledge.CreateFaqDraftTool)
  component(Sanbase.MCP.Knowledge.UpdateFaqDraftTool)
  component(Sanbase.MCP.Knowledge.GetUserAccountTool)
  component(Sanbase.MCP.Knowledge.ListTrialPlansTool)
  component(Sanbase.MCP.Knowledge.GrantTrialTool)

  @impl true
  def server_instructions() do
    """
    Santiment's internal knowledge base (FAQ, Academy articles, Insights) for the support team.

    To answer a user question:
    1. Call `search_knowledge` with the question. It returns numbered excerpts, not an answer.
    2. If an excerpt is cut short, call `fetch_entry` with its `type` and `id` for the full text.
    3. Write the answer yourself from the excerpts only, citing them as [n]. Say plainly what
       the knowledge base does not cover instead of filling gaps from general knowledge.
    Use `answer_question` only when explicitly asked for Santiment's own generated answer.

    When the knowledge base has no good answer and the team provides the missing information,
    offer to save it with `create_faq_draft`. Drafts are reviewed by a person before they are
    published, and are never used in answers until then.

    For a question about one user's account (subscription, billing, API rate limits), call
    `get_user_account` with their user id, email or username. Its data is personal: never put
    it in FAQ drafts.

    To grant a user a free trial: find them with `get_user_account`, pick the plan with
    `list_trial_plans`, confirm the user, plan and length (at most 90 days) with the team
    member, then call `grant_trial`. It changes a real customer's account: never call it
    without that confirmation. Only team members with the Trial Granter, Admin Panel
    Editor or Admin Panel Owner role may grant trials.
    """
  end

  @impl true
  def init(_client_info, %Anubis.Server.Frame{} = frame) do
    {:ok, assign_current_user(frame)}
  end

  @impl true
  def handle_request(%{"method" => method} = request, %Anubis.Server.Frame{} = frame) do
    frame = assign_current_user(frame)

    if Access.allowed?(frame.assigns[:current_user]) or method == "ping" do
      Anubis.Server.Handlers.handle(request, __MODULE__, frame)
    else
      {:error, Anubis.MCP.Error.protocol(:invalid_request, %{message: Access.denied_message()}),
       frame}
    end
  end

  defp assign_current_user(%Anubis.Server.Frame{} = frame) do
    headers = frame.context.headers || []

    user =
      if Auth.has_authorization_header?(headers) do
        Auth.headers_list_to_user(headers, required_scope: @required_scope)
      else
        reload_user(frame.assigns[:current_user])
      end

    frame
    |> assign(:current_user, user)
    |> assign(:is_authenticated, not is_nil(user))
  end

  defp reload_user(%User{id: id}) when is_integer(id) do
    case User.by_id(id) do
      {:ok, user} -> user
      _ -> nil
    end
  end

  defp reload_user(_), do: nil
end
