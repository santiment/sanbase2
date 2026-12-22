defmodule Sanbase.MCP2.Server do
  @moduledoc """
  v2 of the Santiment metrics MCP server, served at `/mcp2`.

  Every request resolves the user again and re-checks `Sanbase.MCP2.Access`, so a
  routing mistake cannot expose it and a ban applies in the middle of a session.
  """

  use Anubis.Server,
    name: "santiment",
    version: "2.0.0",
    capabilities: [:tools, :resources]

  alias Anubis.MCP.Error, as: ProtocolError
  alias Anubis.Server.Frame
  alias Anubis.Server.Handlers
  alias Sanbase.Accounts.User
  alias Sanbase.MCP.Auth
  alias Sanbase.MCP2.Access
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Instructions
  alias Sanbase.MCP2.Response
  alias Sanbase.MCP2.Tracking
  alias Sanbase.RequestContext

  # `use Anubis.Server` already requires Logger in the test build, not in others
  require Logger, warn: false

  component(Sanbase.MCP2.Tools.SearchMetrics)
  component(Sanbase.MCP2.Tools.DescribeMetrics)
  component(Sanbase.MCP2.Tools.SearchAssets)
  component(Sanbase.MCP2.Tools.GetAssetProfile)
  component(Sanbase.MCP2.Tools.FetchMetrics)
  component(Sanbase.MCP2.Tools.ScreenAssets)
  component(Sanbase.MCP2.Tools.GetSocialTrends)
  component(Sanbase.MCP2.Tools.ShowChart)

  # The widgets of the last two tools, the same as in v1
  component(Sanbase.MCP.SocialTrendsUI)
  component(Sanbase.MCP.ChartUI)

  @impl true
  def server_instructions(), do: Instructions.text()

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
      arguments = integers_to_floats(tool.input_schema, arguments)

      request
      |> put_in(["params", "arguments"], arguments)
      |> Handlers.handle(__MODULE__, frame)
      |> invalid_params_to_tool_error(tool, arguments)
    else
      nil -> Handlers.handle(request, __MODULE__, frame)
      {:error, %Error{} = error} -> tool_error(error, frame)
    end
  end

  # In JSON 10 is a number like 10.5, but the validation takes only floats as numbers
  defp integers_to_floats(%{"type" => "number"}, value) when is_integer(value), do: value / 1

  defp integers_to_floats(%{"properties" => properties}, %{} = value) do
    Map.new(value, fn {name, nested} -> {name, integers_to_floats(properties[name], nested)} end)
  end

  defp integers_to_floats(%{"items" => %{} = schema}, values) when is_list(values),
    do: Enum.map(values, &integers_to_floats(schema, &1))

  defp integers_to_floats(_schema, value), do: value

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
        Enum.find_value(arguments, :ok, fn {name, value} ->
          case check_nested_names("#{path}.#{name}", properties[name], value) do
            :ok -> nil
            error -> error
          end
        end)

      [unknown | _] ->
        {:error, unknown_argument(path, unknown, Map.keys(properties))}
    end
  end

  # The arguments that are objects, or lists of objects, have names of their own
  defp check_nested_names(path, %{"properties" => %{}} = schema, %{} = value),
    do: check_argument_names(path, schema, value)

  defp check_nested_names(path, %{"items" => %{} = schema}, values) when is_list(values),
    do: Enum.find_value(values, :ok, &nested_error(path, schema, &1))

  defp check_nested_names(_path, _schema, _value), do: :ok

  defp nested_error(path, schema, value) do
    with :ok <- check_nested_names(path, schema, value), do: nil
  end

  defp unknown_argument(path, unknown, known) do
    # The API calls it slug
    aliases =
      Enum.filter(
        %{"slug" => "asset", "slugs" => "assets"}[unknown] |> List.wrap(),
        &(&1 in known)
      )

    hint =
      case aliases ++ (Error.closest(unknown, known) -- aliases) do
        [] -> "Arguments: #{known |> Enum.sort() |> Enum.join(", ")}"
        closest -> "Did you mean: #{Enum.join(closest, ", ")}?"
      end

    Error.permanent(:invalid_argument, "#{path} has no argument \"#{unknown}\".", [hint])
  end

  # Clients show a tool error to the model, which can then fix the arguments. A
  # protocol error often stops at the client.
  defp invalid_params_to_tool_error(
         {:error, %ProtocolError{reason: :invalid_params} = error, frame},
         tool,
         arguments
       ) do
    message =
      case is_function(tool.validate_input, 1) and tool.validate_input.(arguments) do
        {:error, [_ | _] = errors} -> errors |> Enum.flat_map(&messages/1) |> Enum.join("; ")
        _ -> error.data[:message] || error.message
      end

    tool_error(Error.permanent(:invalid_argument, message), frame)
  end

  defp invalid_params_to_tool_error(result, _tool, _arguments), do: result

  # The library leaves out what is wrong inside of an object or a list of objects
  defp messages(%{errors: [_ | _] = errors}), do: Enum.flat_map(errors, &messages/1)

  defp messages(%{path: [_ | _] = path, message: message}),
    do: ["#{Enum.join(path, ".")}: #{message}"]

  defp messages(%{message: message}), do: [message]
  defp messages(error), do: [inspect(error)]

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
