defmodule SanbaseWeb.MetricsAccessDiff do
  @moduledoc """
  The compare-two-plans view of the metrics access page: how one metric's access
  moves from one plan to another in one channel, the words for it, and the
  counts the view sums up.

  A move is per half of the access bar: more history is `:up`, a shorter delay is
  `:up`. A metric that gains on one half and loses on the other is `:mixed`.
  """

  alias Sanbase.Billing.Plan.PlanMetricAccess

  @type move :: :up | :down | :same
  @type kind :: :new | :better | :mixed | :lost | :worse | :same
  @type change :: %{kind: kind(), history: move(), delay: move()}
  @type tone :: :new | :gain | :loss | :same

  @type summary :: %{
          total: non_neg_integer(),
          same: non_neg_integer(),
          new: non_neg_integer(),
          lost: non_neg_integer(),
          more_history: non_neg_integer(),
          less_history: non_neg_integer(),
          fresher: non_neg_integer(),
          staler: non_neg_integer(),
          improved: non_neg_integer(),
          worsened: non_neg_integer()
        }

  @same %{kind: :same, history: :same, delay: :same}

  @kind_order [:new, :better, :mixed, :lost, :worse, :same]

  @doc "How access moves from `from` to `to`."
  @spec change(PlanMetricAccess.access(), PlanMetricAccess.access()) :: change()
  def change(same, same), do: @same
  # Locked on both: the plan that unlocks it is the row's own, whatever the plan.
  def change({:locked, _}, {:locked, _}), do: @same
  def change({:locked, _}, {:window, _, _}), do: %{kind: :new, history: :up, delay: :up}
  def change({:window, _, _}, {:locked, _}), do: %{kind: :lost, history: :down, delay: :down}

  def change({:window, from_history, from_delay}, {:window, to_history, to_delay}) do
    history = move(span(to_history), span(from_history))
    # Less delay is the gain.
    delay = move(lag(from_delay), lag(to_delay))

    kind =
      cond do
        history == :same and delay == :same -> :same
        history != :down and delay != :down -> :better
        history != :up and delay != :up -> :worse
        true -> :mixed
      end

    %{kind: kind, history: history, delay: delay}
  end

  # nil history is all of it; nil delay is none.
  defp span(nil), do: :infinity
  defp span(days), do: days

  defp lag(nil), do: 0
  defp lag(days), do: days

  # :infinity sorts after every number in Erlang's term order.
  defp move(after_value, before_value) when after_value > before_value, do: :up
  defp move(after_value, before_value) when after_value < before_value, do: :down
  defp move(_after_value, _before_value), do: :same

  @doc "The change of `row` between two plans, in `channel`."
  @spec row_change(PlanMetricAccess.row(), String.t(), String.t(), PlanMetricAccess.channel()) ::
          change()
  def row_change(row, from, to, channel),
    do: change(row.access[{from, channel}], row.access[{to, channel}])

  @doc """
  0 for the biggest gain: new metrics first, then those that only gain, the
  mixed ones, the ones locked on the second plan, those that only lose, and the
  unchanged ones last.
  """
  @spec kind_rank(kind()) :: 0..5
  def kind_rank(kind), do: Enum.find_index(@kind_order, &(&1 == kind))

  @doc """
  What changes, in short phrases with a tone: `[{:new, "Unlocked"}]`,
  `[{:gain, "+1y history"}, {:gain, "No delay"}]`, `[{:loss, "Locked"}]`,
  `[{:same, "Same"}]`.
  """
  @spec labels(PlanMetricAccess.access(), PlanMetricAccess.access()) :: [{tone(), String.t()}]
  def labels(from, to) do
    case change(from, to) do
      %{kind: :same} -> [{:same, "Same"}]
      %{kind: :new} -> [{:new, "Unlocked"}]
      %{kind: :lost} -> [{:loss, "Locked"}]
      change -> window_labels(change, from, to)
    end
  end

  defp window_labels(change, {:window, from_history, from_delay}, {:window, to_history, to_delay}) do
    history_label(change.history, from_history, to_history) ++
      delay_label(change.delay, from_delay, to_delay)
  end

  defp history_label(:same, _from, _to), do: []
  defp history_label(:up, _from, nil), do: [{:gain, "All history"}]
  defp history_label(:up, from, to), do: [{:gain, "+#{span_code(to - from)} history"}]
  defp history_label(:down, nil, to), do: [{:loss, "Last #{span_code(to)} only"}]
  defp history_label(:down, from, to), do: [{:loss, "−#{span_code(from - to)} history"}]

  defp delay_label(:same, _from, _to), do: []
  defp delay_label(:up, _from, nil), do: [{:gain, "No delay"}]
  defp delay_label(:down, nil, to), do: [{:loss, "#{to}-day delay"}]
  defp delay_label(:up, from, to), do: [{:gain, "Delay #{from}d → #{to}d"}]
  defp delay_label(:down, from, to), do: [{:loss, "Delay #{from}d → #{to}d"}]

  # 730 => "2y", 90 => "90d"
  defp span_code(days) when rem(days, 365) == 0, do: "#{div(days, 365)}y"
  defp span_code(days), do: "#{days}d"

  @doc """
  Counts over `rows` from plan `from` to plan `to` in `channel`. A metric can
  count both in `more_history` and `fresher`; `improved` and `worsened` count
  each metric once (those only gaining, those only losing), new and locked
  metrics apart.
  """
  @spec summary([PlanMetricAccess.row()], String.t(), String.t(), PlanMetricAccess.channel()) ::
          summary()
  def summary(rows, from, to, channel) do
    empty = %{
      total: 0,
      same: 0,
      new: 0,
      lost: 0,
      more_history: 0,
      less_history: 0,
      fresher: 0,
      staler: 0,
      improved: 0,
      worsened: 0
    }

    Enum.reduce(rows, empty, fn row, acc ->
      acc
      |> bump(:total)
      |> count(row_change(row, from, to, channel))
    end)
  end

  defp count(acc, %{kind: :same}), do: bump(acc, :same)
  defp count(acc, %{kind: :new}), do: bump(acc, :new)
  defp count(acc, %{kind: :lost}), do: bump(acc, :lost)

  defp count(acc, change) do
    acc
    |> bump_if(change.history == :up, :more_history)
    |> bump_if(change.history == :down, :less_history)
    |> bump_if(change.delay == :up, :fresher)
    |> bump_if(change.delay == :down, :staler)
    |> bump_if(change.kind == :better, :improved)
    |> bump_if(change.kind == :worse, :worsened)
  end

  defp bump(acc, key), do: Map.update!(acc, key, &(&1 + 1))

  defp bump_if(acc, true, key), do: bump(acc, key)
  defp bump_if(acc, false, _key), do: acc

  @doc "Whether the two plans give `row` the same access in `channel`."
  @spec same?(PlanMetricAccess.row(), String.t(), String.t(), PlanMetricAccess.channel()) ::
          boolean()
  def same?(row, from, to, channel), do: row_change(row, from, to, channel).kind == :same
end
