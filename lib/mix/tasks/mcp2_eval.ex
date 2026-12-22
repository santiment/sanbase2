defmodule Mix.Tasks.Mcp2Eval do
  @shortdoc "Evaluate the v2 MCP server: search and end-to-end questions"

  @moduledoc """
  Evaluates a running v2 MCP server.

      SANTIMENT_MCP_KEY=... mix mcp2_eval search
      SANTIMENT_MCP_KEY=... mix mcp2_eval tasks --model sonnet --only crowd,chart

  `SANTIMENT_MCP_KEY` is an API key of a team account.

    * `search` - is a right metric among the first results of `search_metrics`? Prints
      recall@5, recall@10, the mean reciprocal rank and the misses. Questions are in
      `priv/mcp2/evals/search.json`.
    * `tasks` - an agent (the `claude` command) answers the questions of
      `priv/mcp2/evals/tasks.json` with the server as its only tool. It uses tokens of the
      account `claude` is signed in with. Checks the tools it used. Whether the answer meets
      `pass` is for a person to judge, the answers are written to `--out`.

  ## Options

    * `--url` - the server, `http://localhost:4000/mcp2` by default
    * `--model` - the model of `tasks`, `sonnet` by default
    * `--only` - ids of the tasks to run, all by default
    * `--out` - the file for the answers of `tasks`, in the temporary directory by default
  """
  use Mix.Task

  @key_variable "SANTIMENT_MCP_KEY"
  @protocol_version "2026-07-28"
  @switches [url: :string, model: :string, only: :string, out: :string]
  @max_budget_usd "1"
  @concurrency 4

  @impl Mix.Task
  def run(args) do
    {options, positional, _invalid} = OptionParser.parse(args, strict: @switches)
    options = Map.merge(%{url: "http://localhost:4000/mcp2", model: "sonnet"}, Map.new(options))

    System.get_env(@key_variable) || Mix.raise("Set #{@key_variable}.")
    {:ok, _} = Application.ensure_all_started(:req)

    case positional do
      ["search"] -> search(options)
      ["tasks"] -> tasks(options)
      _ -> Mix.raise("Use: mix mcp2_eval search|tasks")
    end
  end

  # Search

  defp search(options) do
    results =
      "search.json"
      |> load()
      |> Task.async_stream(&Map.put(&1, "rank", search_rank(&1, options)),
        max_concurrency: @concurrency,
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    count = length(results)
    recall = fn k -> Enum.count(results, &(&1["rank"] && &1["rank"] <= k)) / count end
    reciprocal = Enum.sum_by(results, &if(&1["rank"], do: 1 / &1["rank"], else: 0)) / count

    for %{"rank" => rank} = result <- results, rank == nil or rank > 5 do
      Mix.shell().info("#{rank || "missing"}: #{result["query"]} (#{hd(result["accept"])}, ...)")
    end

    Mix.shell().info(
      "#{count} queries · recall@5 #{percent(recall.(5))} · recall@10 #{percent(recall.(10))} · " <>
        "mean reciprocal rank #{Float.round(reciprocal / 1, 2)}"
    )
  end

  # A row lists the variants of its metric, all of them count
  defp search_rank(%{"query" => query, "accept" => accept}, options) do
    index =
      "search_metrics"
      |> call_tool(%{query: query, limit: 10}, options)
      |> String.split("\n## notes")
      |> hd()
      |> String.split("\n- **")
      |> tl()
      |> Enum.find_index(fn row ->
        Enum.any?(accept, &Regex.match?(~r/(?<![a-z0-9_])#{Regex.escape(&1)}(?![a-z0-9_])/, row))
      end)

    index && index + 1
  end

  defp call_tool(name, arguments, options) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @protocol_version,
      "io.modelcontextprotocol/clientCapabilities" => %{},
      "io.modelcontextprotocol/clientInfo" => %{name: "mcp2-eval", version: "1"}
    }

    response =
      Req.post!(options.url,
        json: %{
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: %{name: name, arguments: arguments, _meta: meta}
        },
        headers: %{
          "accept" => "application/json, text/event-stream",
          "authorization" => "Apikey " <> System.fetch_env!(@key_variable),
          "mcp-protocol-version" => @protocol_version,
          "mcp-method" => "tools/call",
          "mcp-name" => name
        },
        receive_timeout: 50_000
      )

    case response.body do
      %{"result" => %{"content" => [%{"text" => text} | _]}} -> text
      other -> Mix.raise("Unexpected response, status #{response.status}: #{inspect(other)}")
    end
  end

  # Tasks

  defp tasks(options) do
    claude = System.find_executable("claude") || Mix.raise("The claude command is not installed.")
    only = options[:only] && String.split(options.only, ",")
    directory = Path.join(System.tmp_dir!(), "mcp2_eval_#{System.os_time(:second)}")
    File.mkdir_p!(directory)

    results =
      "tasks.json"
      |> load()
      |> Enum.filter(&(is_nil(only) or &1["id"] in only))
      |> Task.async_stream(&run_task(&1, claude, directory, options),
        max_concurrency: @concurrency,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    out = options[:out] || Path.join(directory, "answers.md")
    File.write!(out, Enum.map_join(results, "\n\n", &format_answer/1))

    Enum.each(results, &Mix.shell().info(format_result(&1)))
    calls = results |> Enum.map(&length(&1.calls)) |> Enum.sort()

    Mix.shell().info(
      "#{length(results)} tasks · right tools #{Enum.count(results, & &1.tools_ok?)} · " <>
        "median calls #{Enum.at(calls, div(length(calls), 2))} · " <>
        "$#{results |> Enum.sum_by(& &1.cost) |> Kernel./(1) |> Float.round(2)} · answers: #{out}"
    )
  end

  defp run_task(task, claude, directory, options) do
    # The variable is expanded by claude, so the key is in no file and no process list
    config = %{
      mcpServers: %{
        santiment: %{
          type: "http",
          url: options.url,
          headers: %{"Authorization" => "Apikey ${#{@key_variable}}"}
        }
      }
    }

    # Runs in an empty directory and without settings, so that only the server is evaluated
    arguments = [
      "-p",
      task["question"],
      "--model",
      options.model,
      "--output-format",
      "stream-json",
      "--verbose",
      "--no-session-persistence",
      "--strict-mcp-config",
      "--mcp-config",
      Jason.encode!(config),
      "--setting-sources",
      "",
      "--tools",
      "",
      "--allowedTools",
      "mcp__santiment",
      "--max-budget-usd",
      @max_budget_usd
    ]

    # Without a standard input claude waits for one
    script = ~s(exec "$0" "$@" < /dev/null)

    {output, _status} =
      System.cmd("sh", ["-c", script, claude | arguments],
        cd: directory,
        env: [{"CLAUDECODE", nil}]
      )

    task |> summarize(events(output))
  end

  defp events(output) do
    for line <- String.split(output, "\n"), {:ok, %{} = event} <- [Jason.decode(line)], do: event
  end

  defp summarize(task, events) do
    contents =
      for %{"message" => %{"content" => content}} <- events, is_list(content), do: content

    parts = List.flatten(contents)

    calls =
      for %{"type" => "tool_use", "name" => "mcp__santiment__" <> name, "input" => input} <- parts,
          do: {name, input}

    names = Enum.map(calls, &elem(&1, 0))
    final = Enum.find(events, %{}, &(&1["type"] == "result"))

    %{
      task: task,
      calls: calls,
      errors: Enum.count(parts, &match?(%{"type" => "tool_result", "is_error" => true}, &1)),
      tools_ok?:
        List.first(names) in task["first_tool"] and task["required_tools"] -- names == [],
      answer: final["result"] || "no answer: #{final["subtype"]}",
      cost: final["total_cost_usd"] || 0
    }
  end

  defp format_result(result) do
    names = Enum.map_join(result.calls, ", ", &elem(&1, 0))

    "#{if result.tools_ok?, do: "ok   ", else: "TOOLS"} #{result.task["id"]}: #{names} " <>
      "(#{result.errors} errors)"
  end

  defp format_answer(result) do
    calls =
      Enum.map_join(result.calls, "\n", fn {name, input} ->
        "- #{name} #{Jason.encode!(input)}"
      end)

    """
    # #{result.task["id"]}: #{result.task["question"]}

    To pass: #{result.task["pass"]}

    #{calls}

    #{result.answer}
    """
  end

  defp load(file),
    do:
      [:code.priv_dir(:sanbase), "mcp2", "evals", file]
      |> Path.join()
      |> File.read!()
      |> Jason.decode!()

  defp percent(share), do: "#{round(100 * share)}%"
end
