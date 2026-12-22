defmodule Sanbase.MCP2.Server do
  @moduledoc """
  v2 of the Santiment metrics MCP server, served at `/mcp2`.

  Every request resolves the user again and re-checks `Sanbase.MCP2.Access`, so a
  routing mistake cannot expose it and a ban applies in the middle of a session.
  """

  use Anubis.Server,
    name: "santiment",
    version: "2.0.0",
    capabilities: [:tools]

  alias Anubis.MCP.Error, as: ProtocolError
  alias Anubis.Server.Frame
  alias Anubis.Server.Handlers
  alias Sanbase.Accounts.User
  alias Sanbase.MCP.Auth
  alias Sanbase.MCP2.Access
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Response
  alias Sanbase.MCP2.Tracking
  alias Sanbase.RequestContext

  # `use Anubis.Server` already requires Logger in the test build, not in others
  require Logger, warn: false

  component(Sanbase.MCP2.Tools.SearchMetrics)
  component(Sanbase.MCP2.Tools.DescribeMetrics)
  component(Sanbase.MCP2.Tools.SearchAssets)
  component(Sanbase.MCP2.Tools.GetAssetProfile)

  @impl true
  def init(_client_info, %Frame{} = frame), do: {:ok, assign_current_user(frame)}

  @impl true
  def handle_request(%{"method" => method} = request, %Frame{} = frame) do
    frame = assign_current_user(frame)

    if method == "ping" or Access.allowed?(frame.assigns.current_user) do
      ctx = RequestContext.from_mcp_frame(frame)
      with_request_context(ctx, fn -> handle_allowed(request, frame, ctx) end)
    else
      error = ProtocolError.protocol(:invalid_request, %{message: Access.denied_message()})
      {:error, error, frame}
    end
  end

  defp handle_allowed(%{"method" => "tools/call"} = request, frame, ctx) do
    start_time = System.monotonic_time(:millisecond)
    result = call_tool(request, frame)
    Tracking.record(result, ctx, request, System.monotonic_time(:millisecond) - start_time)
    result
  end

  defp handle_allowed(request, frame, _ctx), do: Handlers.handle(request, __MODULE__, frame)

  defp call_tool(request, frame) do
    name = get_in(request, ["params", "name"])
    arguments = get_in(request, ["params", "arguments"]) || %{}
    tool = __MODULE__ |> Handlers.get_server_tools(frame) |> Enum.find(&(&1.name == name))

    with %{} <- tool,
         :ok <- check_argument_names(tool, arguments) do
      request |> Handlers.handle(__MODULE__, frame) |> invalid_params_to_tool_error()
    else
      nil -> Handlers.handle(request, __MODULE__, frame)
      {:error, %Error{} = error} -> tool_error(error, frame)
    end
  end

  # An unknown argument is dropped by the schema validation, and the caller would read
  # the answer as if the argument had been applied.
  defp check_argument_names(tool, arguments),
    do: check_argument_names(tool.name, tool.input_schema, arguments)

  defp check_argument_names(path, schema, arguments) do
    properties =
      schema
      |> Map.get("properties", %{})
      |> Map.new(fn {name, prop} -> {to_string(name), prop} end)

    case Map.keys(arguments) -- Map.keys(properties) do
      [] ->
        # The arguments that are objects have names of their own
        Enum.find_value(arguments, :ok, fn {name, value} ->
          with true <- is_map(value) and is_map(properties[name]["properties"]),
               {:error, _} = error <-
                 check_argument_names("#{path}.#{name}", properties[name], value) do
            error
          else
            _ -> nil
          end
        end)

      [unknown | _] ->
        {:error, unknown_argument(path, unknown, Map.keys(properties))}
    end
  end

  defp unknown_argument(path, unknown, known) do
    hint =
      case Error.closest(unknown, known) do
        [] -> "Arguments: #{known |> Enum.sort() |> Enum.join(", ")}"
        closest -> "Did you mean: #{Enum.join(closest, ", ")}?"
      end

    Error.permanent(:invalid_argument, "#{path} has no argument \"#{unknown}\".", [hint])
  end

  # Clients show a tool error to the model, which can then fix the arguments. A
  # protocol error often stops at the client.
  defp invalid_params_to_tool_error(
         {:error, %ProtocolError{reason: :invalid_params} = error, frame}
       ) do
    tool_error(Error.permanent(:invalid_argument, error.data[:message] || error.message), frame)
  end

  defp invalid_params_to_tool_error(result), do: result

  defp tool_error(%Error{} = error, frame) do
    {:reply, response, frame} = Response.error(error, frame)
    {:reply, Anubis.Server.Response.to_protocol(response), frame}
  end

  # The metadata carries the user to the ClickHouse log comment and hides the
  # activity of users who opted out.
  defp with_request_context(%RequestContext{} = ctx, fun) do
    old_metadata = Logger.metadata()
    RequestContext.put_logger_metadata(ctx)

    try do
      fun.()
    after
      Logger.reset_metadata(old_metadata)
    end
  end

  defp assign_current_user(%Frame{} = frame) do
    headers = frame.context.headers || %{}

    user =
      if Auth.has_authorization_header?(headers),
        do: Auth.headers_list_to_user(headers),
        else: reload_user(frame.assigns[:current_user])

    frame
    |> assign(:current_user, user)
    |> assign(:is_authenticated, not is_nil(user))
  end

  defp reload_user(%User{id: id}) do
    case User.by_id(id) do
      {:ok, user} -> user
      _ -> nil
    end
  end

  defp reload_user(_), do: nil
end
