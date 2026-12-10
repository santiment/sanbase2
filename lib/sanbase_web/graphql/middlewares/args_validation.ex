defmodule SanbaseWeb.Graphql.Middlewares.ArgsValidation do
  @moduledoc ~s"""
  Validates field arguments before the resolver runs.

  The middleware is prepended, at schema build time via
  `SanbaseWeb.Graphql.Schema.middleware/3`, to every field that has an argument
  covered by a rule in `@rules`. When an argument breaks its rule, the field
  resolves to an error and the resolver is not called.

  Rules match the field's top-level arguments by name. Values nested in input
  objects keep their own validation.

  A field whose resolver already validates some of these arguments, with its own
  error message, lists them in its meta so this middleware skips them:

      field :all_insights, list_of(:post) do
        meta(validated_args: [:page, :page_size])
        ...
      end

  To add a rule, add an entry to `@rules` and the matching `valid?/2` and
  `message/2` clauses.
  """
  @behaviour Absinthe.Middleware

  alias Absinthe.Resolution

  # rule name => the argument names it applies to
  @rules %{
    # These end up in SQL LIMIT/OFFSET clauses, where a negative value makes the
    # database query fail.
    non_negative: [:limit, :page, :page_size, :size]
  }

  @impl true
  def call(%Resolution{state: :unresolved, arguments: arguments} = resolution, checks) do
    case Enum.find(checks, fn {arg, rule} -> not valid?(rule, Map.get(arguments, arg)) end) do
      nil ->
        resolution

      {arg, rule} ->
        resolution = Resolution.put_result(resolution, {:error, message(rule, arg)})

        # Absinthe keeps calling the remaining middleware after `put_result/2`, and
        # they could overwrite this error. Nothing after this must run.
        %{resolution | middleware: []}
    end
  end

  def call(%Resolution{} = resolution, _checks), do: resolution

  @doc ~s"""
  Prepend this middleware to the field's middleware if any of the field's
  arguments is covered by a rule. Called by `SanbaseWeb.Graphql.Schema.middleware/3`.
  """
  def maybe_prepend(middleware, %{args: args} = field, _object) when is_map(args) do
    skipped = Absinthe.Type.meta(field, :validated_args) || []

    checks =
      for {rule, rule_args} <- @rules,
          arg <- rule_args,
          Map.has_key?(args, arg),
          arg not in skipped,
          do: {arg, rule}

    case checks do
      [] -> middleware
      _ -> [{__MODULE__, checks} | middleware]
    end
  end

  def maybe_prepend(middleware, _field, _object), do: middleware

  # A missing or null argument is left to the resolver
  defp valid?(_rule, nil), do: true
  defp valid?(:non_negative, value), do: not (is_integer(value) and value < 0)

  defp message(:non_negative, arg), do: "The #{arg_name(arg)} argument must not be negative."

  defp arg_name(arg), do: Absinthe.Utils.camelize(to_string(arg), lower: true)
end
