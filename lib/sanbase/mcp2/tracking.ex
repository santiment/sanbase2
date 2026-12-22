defmodule Sanbase.MCP2.Tracking do
  @moduledoc "Records every v2 tool call in `mcp_tool_invocations`, with `server: \"mcp2\"`."

  # Not used in the test build
  require Logger, warn: false

  alias Sanbase.Accounts.ActivityTracesConfig
  alias Sanbase.MCP.Privacy
  alias Sanbase.MCP.ToolInvocation
  alias Sanbase.RequestContext

  @doc "Record the result of a `tools/call` request. Never fails the call."
  @spec record(tuple(), RequestContext.t(), map(), non_neg_integer()) :: :ok
  def record(result, %RequestContext{} = ctx, request, duration_ms) do
    %{
      user_id: ctx.user_id,
      tool_name: get_in(request, ["params", "name"]),
      params: get_in(request, ["params", "arguments"]) || %{},
      duration_ms: duration_ms,
      auth_method: ctx.auth_method && Atom.to_string(ctx.auth_method),
      user_agent: ctx.user_agent,
      client: ctx.client,
      session_id: ctx.session_id,
      protocol_version: ctx.mcp_protocol_version,
      kind: "tool",
      server: "mcp2"
    }
    |> Map.merge(outcome(result))
    |> Privacy.mask_attrs(ActivityTracesConfig.hidden?(:hide_mcp_tool_invocations, ctx))
    |> persist(ctx)
  end

  defp outcome({:reply, %{"content" => content} = reply, _frame}) do
    error? = reply["isError"] == true

    %{
      is_successful: not error?,
      error_message: if(error?, do: Enum.map_join(content, "\n", &(&1["text"] || ""))),
      response_size_bytes: content |> Jason.encode!() |> byte_size()
    }
  end

  defp outcome({:error, error, _frame}),
    do: %{
      is_successful: false,
      error_message: error.data[:message] || error.message,
      response_size_bytes: nil
    }

  # In test the SQL sandbox ties the connection to the test process, so it is synchronous.
  if Application.compile_env(:sanbase, :env) == :test do
    defp persist(attrs, _ctx) do
      _ = ToolInvocation.create(attrs)
      :ok
    end
  else
    defp persist(attrs, ctx) do
      # The spawned task does not inherit the Logger metadata with the privacy flag.
      case Task.Supervisor.start_child(Sanbase.TaskSupervisor, fn ->
             RequestContext.put_logger_metadata(ctx)
             ToolInvocation.create(attrs)
           end) do
        {:ok, _pid} -> :ok
        other -> Logger.error("Failed to start the MCP v2 tracking task: #{inspect(other)}")
      end
    end
  end
end
