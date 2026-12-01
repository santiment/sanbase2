defmodule SanbaseWeb.MetricsAccessDiffTest do
  use ExUnit.Case, async: true

  alias SanbaseWeb.MetricsAccessDiff

  @full {:window, nil, nil}

  describe "change/2" do
    test "the same access, or locked on both, is no change" do
      assert MetricsAccessDiff.change({:window, 365, 30}, {:window, 365, 30}).kind == :same
      assert MetricsAccessDiff.change({:locked, "sanbase_max"}, {:locked, nil}).kind == :same
    end

    test "unlocked and locked" do
      assert MetricsAccessDiff.change({:locked, "sanbase_pro"}, {:window, 365, 30}) ==
               %{kind: :new, history: :up, delay: :up}

      assert MetricsAccessDiff.change(@full, {:locked, nil}) ==
               %{kind: :lost, history: :down, delay: :down}
    end

    test "more history and less delay are gains, all history and no delay the most" do
      assert MetricsAccessDiff.change({:window, 365, 30}, {:window, 730, nil}) ==
               %{kind: :better, history: :up, delay: :up}

      assert MetricsAccessDiff.change({:window, 730, nil}, @full) ==
               %{kind: :better, history: :up, delay: :same}

      assert MetricsAccessDiff.change({:window, 730, 30}, {:window, 730, 7}) ==
               %{kind: :better, history: :same, delay: :up}
    end

    test "losses, and a gain on one half with a loss on the other" do
      assert MetricsAccessDiff.change(@full, {:window, 730, 30}) ==
               %{kind: :worse, history: :down, delay: :down}

      assert MetricsAccessDiff.change({:window, 365, nil}, {:window, 730, 30}) ==
               %{kind: :mixed, history: :up, delay: :down}
    end
  end

  describe "labels/2" do
    test "new, locked and same" do
      assert MetricsAccessDiff.labels({:locked, "sanbase_pro"}, @full) == [{:new, "Unlocked"}]
      assert MetricsAccessDiff.labels(@full, {:locked, nil}) == [{:loss, "Locked"}]
      assert MetricsAccessDiff.labels(@full, @full) == [{:same, "Same"}]
    end

    test "history and delay gains" do
      assert MetricsAccessDiff.labels({:window, 365, 30}, {:window, 730, nil}) ==
               [{:gain, "+1y history"}, {:gain, "No delay"}]

      assert MetricsAccessDiff.labels({:window, 730, nil}, @full) == [{:gain, "All history"}]

      assert MetricsAccessDiff.labels({:window, 90, 30}, {:window, 180, 7}) ==
               [{:gain, "+90d history"}, {:gain, "Delay 30d → 7d"}]
    end

    test "losses" do
      assert MetricsAccessDiff.labels(@full, {:window, 730, 30}) ==
               [{:loss, "Last 2y only"}, {:loss, "30-day delay"}]

      assert MetricsAccessDiff.labels({:window, 730, 7}, {:window, 365, 30}) ==
               [{:loss, "−1y history"}, {:loss, "Delay 7d → 30d"}]
    end
  end

  test "kind_rank/1 puts the biggest gains first and the unchanged last" do
    assert Enum.sort_by(
             [:same, :worse, :new, :lost, :mixed, :better],
             &MetricsAccessDiff.kind_rank/1
           ) ==
             [:new, :better, :mixed, :lost, :worse, :same]
  end

  test "summary/4 counts each kind of change once, history and delay apart" do
    rows =
      for {from, to} <- [
            {{:locked, "sanbase_pro"}, {:window, 365, 30}},
            {{:window, 365, 30}, {:window, 730, nil}},
            {{:window, 730, nil}, @full},
            {@full, @full},
            {@full, {:locked, nil}},
            {{:window, 365, nil}, {:window, 730, 30}}
          ] do
        %{access: %{{"a", :api} => from, {"b", :api} => to}}
      end

    assert MetricsAccessDiff.summary(rows, "a", "b", :api) == %{
             total: 6,
             same: 1,
             new: 1,
             lost: 1,
             more_history: 3,
             less_history: 0,
             fresher: 1,
             staler: 1,
             improved: 2,
             worsened: 0
           }
  end
end
