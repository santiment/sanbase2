defmodule Sanbase.Sentry.BeforeSendTest do
  # The throttle counters are shared by the whole node
  use ExUnit.Case, async: false

  alias Sanbase.Sentry.{BeforeSend, Throttle}
  alias Sentry.Interfaces.{Exception, Message, Stacktrace}

  @hour_start 1_800_000_000 - rem(1_800_000_000, 3600)

  setup do
    Throttle.reset()
    on_exit(&Throttle.reset/0)
  end

  describe "throttling" do
    test "sends the first 10 events of a kind in an hour, then one per 5 minutes" do
      key = {:message, "same error"}

      results = for _ <- 1..15, do: Throttle.check(key, @hour_start)

      assert Enum.take(results, 10) == List.duplicate({:allow, 0}, 10)
      assert Enum.drop(results, 10) == List.duplicate(:drop, 5)

      # The first event of the next 5-minute slot is sent with the dropped count
      assert Throttle.check(key, @hour_start + 300) == {:allow, 5}
      assert Throttle.check(key, @hour_start + 301) == :drop
    end

    test "different kinds of events have separate budgets" do
      for _ <- 1..10, do: Throttle.check(:a, @hour_start)

      assert Throttle.check(:a, @hour_start) == :drop
      assert Throttle.check(:b, @hour_start) == {:allow, 0}
    end

    test "the budget is renewed every hour" do
      for _ <- 1..11, do: Throttle.check(:a, @hour_start)

      assert Throttle.check(:a, @hour_start + 3600) == {:allow, 1}
    end

    test "sweeping removes old counters but keeps the current ones" do
      for _ <- 1..11, do: Throttle.check(:old, @hour_start)
      for _ <- 1..11, do: Throttle.check(:current, @hour_start + 3 * 3600)

      assert throttle_rows(:old) != []

      Throttle.sweep(@hour_start + 3 * 3600)

      assert throttle_rows(:old) == []
      assert Throttle.check(:old, @hour_start + 3 * 3600) == {:allow, 0}
      assert Throttle.check(:current, @hour_start + 3 * 3600) == :drop
    end

    test "before_send drops an event over the budget and marks the next one sent" do
      event = message_event("Cannot fetch data for slug bitcoin")

      sent = for _ <- 1..12, do: BeforeSend.before_send(event, @hour_start)

      assert Enum.count(sent, &(&1 == false)) == 2
      assert %Sentry.Event{tags: tags} = hd(sent)
      refute Map.has_key?(tags, :throttled)

      # The first event of the next 5-minute slot carries the dropped count
      assert %Sentry.Event{tags: tags, extra: extra} =
               BeforeSend.before_send(event, @hour_start + 300)

      assert tags.throttled == "true"
      assert extra.suppressed_count == 2
    end
  end

  describe "group_key/1" do
    test "an explicit fingerprint groups the events" do
      event = %Sentry.Event{message_event("a") | fingerprint: ["metricshub", "unexpected"]}

      assert Throttle.group_key(event) == {:fingerprint, ["metricshub", "unexpected"]}
    end

    test "a fingerprint with {{ default }} keeps the errors of one worker apart" do
      a = exception_event("MatchError", "x", "lib/a.ex", 10)
      b = exception_event("RuntimeError", "y", "lib/b.ex", 20)

      oban = fn %Sentry.Event{} = event ->
        %Sentry.Event{event | fingerprint: ["MyWorker", "{{ default }}"]}
      end

      assert Throttle.group_key(oban.(a)) == Throttle.group_key(oban.(a))
      refute Throttle.group_key(oban.(a)) == Throttle.group_key(oban.(b))
      # The worker stays in the key, so the same error of another worker is apart
      refute Throttle.group_key(oban.(a)) == Throttle.group_key(a)

      assert Throttle.group_key(%Sentry.Event{a | fingerprint: ["{{ default }}"]}) ==
               Throttle.group_key(a)
    end

    test "Sentry marks frames of our modules as in app" do
      event =
        Sentry.Event.create_event(
          exception: %RuntimeError{message: "boom"},
          stacktrace: [
            {Enum, :map, 2, [file: ~c"lib/enum.ex", line: 1]},
            {Sanbase.Sentry.Throttle, :check, 2,
             [file: ~c"lib/sanbase/sentry/throttle.ex", line: 1]},
            {SanbaseWeb.Endpoint, :call, 2, [file: ~c"lib/sanbase_web/endpoint.ex", line: 1]}
          ]
        )

      in_app =
        for %{in_app: true, module: module} <- hd(event.exception).stacktrace.frames, do: module

      assert Enum.sort(in_app) == [Sanbase.Sentry.Throttle, SanbaseWeb.Endpoint]
    end

    test "long messages that differ only at the end are different kinds" do
      prefix = String.duplicate("a", 500)

      assert Throttle.group_key(message_event(prefix <> " user 1")) ==
               Throttle.group_key(message_event(prefix <> " user 2"))

      refute Throttle.group_key(message_event(prefix <> " timeout")) ==
               Throttle.group_key(message_event(prefix <> " refused"))
    end

    test "messages that differ only in ids and numbers are the same kind" do
      a = message_event("Task #PID<0.123.0> failed for user 42 in 1500ms")
      b = message_event("Task #PID<0.999.0> failed for user 7 in 20ms")
      c = message_event("Another failure")

      assert Throttle.group_key(a) == Throttle.group_key(b)
      refute Throttle.group_key(a) == Throttle.group_key(c)
    end

    test "exceptions are grouped by type and the last frames of our code" do
      a = exception_event("MatchError", "no match of {:error, 1}", "lib/a.ex", 10)
      b = exception_event("MatchError", "no match of {:error, 2}", "lib/a.ex", 10)
      c = exception_event("MatchError", "no match of {:error, 1}", "lib/b.ex", 10)

      assert Throttle.group_key(a) == Throttle.group_key(b)
      refute Throttle.group_key(a) == Throttle.group_key(c)
    end
  end

  describe "scrubbing" do
    test "emails and Stripe customer ids are removed from the event text" do
      text = ~s(user: #User<id: 1, email: "someone@example.com", stripe_customer_id: "cus_Ab12">)

      event = %Sentry.Event{
        message_event(text)
        | exception: [%Exception{type: "MatchError", value: text}],
          extra: %{"args" => [text], "nested" => %{"value" => text}}
      }

      %Sentry.Event{} = scrubbed = BeforeSend.before_send(event)

      for value <- [
            scrubbed.message.formatted,
            scrubbed.message.message,
            hd(scrubbed.exception).value,
            hd(scrubbed.extra["args"]),
            scrubbed.extra["nested"]["value"]
          ] do
        refute value =~ "someone@example.com"
        refute value =~ "cus_Ab12"
        assert value =~ "[email]"
      end
    end

    test "frame vars, threads, request, user, tags, contexts and breadcrumbs are scrubbed" do
      text = ~s(%{email: "someone@example.com", customer: "cus_Ab12"})

      frames = [%Stacktrace.Frame{module: A, function: "f/1", vars: %{"arg0" => text}}]

      event = %Sentry.Event{
        message_event("x")
        | exception: [
            %Exception{
              type: "FunctionClauseError",
              value: "no clause",
              stacktrace: %Stacktrace{frames: frames}
            }
          ],
          threads: [%Sentry.Interfaces.Thread{id: 1, stacktrace: %Stacktrace{frames: frames}}],
          request: %Sentry.Interfaces.Request{
            url: "https://example.com/?email=someone@example.com",
            query_string: "email=someone@example.com",
            data: %{"params" => text}
          },
          user: %{email: "someone@example.com"},
          tags: %{customer: "cus_Ab12"},
          contexts: %{os: %{name: text}},
          breadcrumbs: [%Sentry.Interfaces.Breadcrumb{message: "m", data: %{"q" => text}}]
      }

      %Sentry.Event{} = scrubbed = BeforeSend.before_send(event)

      rendered = scrubbed |> Sentry.Client.render_event() |> Jason.encode!()

      refute rendered =~ "someone@example.com"
      refute rendered =~ "cus_Ab12"
      assert rendered =~ "[email]"
    end

    test "inspected GenServer state given as chardata is scrubbed" do
      # Sentry.LoggerHandler puts the inspected state into extra as chardata,
      # with the email split between its pieces
      state = ["%{", [["email: ", ~c"\"someone@", "example.com\""]], "}"]

      event = %Sentry.Event{
        message_event("x")
        | extra: %{genserver_state: state, ids: [1234, 5678]}
      }

      %Sentry.Event{extra: extra} = BeforeSend.before_send(event)

      assert extra.genserver_state == ~s(%{email: "[email]"})
      assert extra.ids == [1234, 5678]
    end

    test "other lists keep their shape and numbers" do
      event = %Sentry.Event{message_event("x") | extra: %{"mixed" => ["someone@example.com", 65]}}

      %Sentry.Event{extra: extra} = BeforeSend.before_send(event)

      assert extra["mixed"] == ["[email]", 65]
    end

    test "map keys and percent-encoded emails are scrubbed" do
      event = %Sentry.Event{
        message_event("x")
        | extra: %{"someone@example.com" => 1, "other@example.com" => 2, "ok" => 3},
          request: %Sentry.Interfaces.Request{
            url: "https://example.com/?email=someone%40example.com",
            query_string: "email=Someone%40Example.com&x=1"
          }
      }

      %Sentry.Event{extra: extra, request: request} = BeforeSend.before_send(event)

      assert extra["ok"] == 3
      assert Map.keys(extra) |> Enum.sort() == ["[email]", "ok"]
      assert request.url == "https://example.com/?email=[email]"
      assert request.query_string == "email=[email]&x=1"
    end

    test "the fingerprint is scrubbed and keeps {{ default }}" do
      event = %Sentry.Event{
        message_event("x")
        | fingerprint: ["{{ default }}", "user someone@example.com", "fixed"]
      }

      %Sentry.Event{fingerprint: fingerprint} = BeforeSend.before_send(event)

      assert fingerprint == ["{{ default }}", "user [email]", "fixed"]
    end

    test "structs in extra are scrubbed" do
      event = %Sentry.Event{
        message_event("x")
        | extra: %{
            "error" => %RuntimeError{message: "failed for someone@example.com"},
            "at" => ~U[2026-12-03 00:00:00Z]
          }
      }

      %Sentry.Event{extra: extra} = BeforeSend.before_send(event)

      refute inspect(extra) =~ "someone@example.com"
      assert extra["at"] == "2026-12-03T00:00:00Z"
    end

    test "tuples and keyword lists are scrubbed" do
      event = %Sentry.Event{
        message_event("x")
        | extra: %{
            "reason" => {:error, "no user someone@example.com"},
            "opts" => [customer: "cus_Ab12", retries: 3]
          }
      }

      %Sentry.Event{extra: extra} = BeforeSend.before_send(event)

      assert extra["reason"] == {:error, "no user [email]"}
      assert extra["opts"] == [customer: "cus_[filtered]", retries: 3]
    end

    test "an event that cannot be scrubbed is dropped" do
      # Exceptions that are not a list make the scrubbing raise
      event = %Sentry.Event{message_event("someone@example.com") | exception: :not_a_list}

      assert BeforeSend.before_send(event) == false
    end

    test "anything that is not an event is returned unchanged" do
      assert BeforeSend.before_send(:transaction) == :transaction
    end
  end

  test "an inspected user does not show the email or the Stripe customer id" do
    user = %Sanbase.Accounts.User{
      id: 1,
      email: "someone@example.com",
      stripe_customer_id: "cus_1"
    }

    refute inspect(user) =~ "someone@example.com"
    refute inspect(user) =~ "cus_1"
  end

  defp throttle_rows(key), do: :ets.match_object(:sanbase_sentry_throttle, {{key, :_, :_}, :_})

  defp message_event(text) do
    %Sentry.Event{
      event_id: Sentry.UUID.uuid4_hex(),
      timestamp: "2026-12-03T00:00:00",
      message: %Message{message: text, formatted: text},
      tags: %{},
      extra: %{}
    }
  end

  defp exception_event(type, value, filename, lineno) do
    frames = [
      %Stacktrace.Frame{module: Enum, function: "map/2", filename: "lib/enum.ex", in_app: false},
      %Stacktrace.Frame{
        module: A,
        function: "f/1",
        filename: filename,
        lineno: lineno,
        in_app: true
      }
    ]

    %Sentry.Event{
      event_id: Sentry.UUID.uuid4_hex(),
      timestamp: "2026-12-03T00:00:00",
      exception: [%Exception{type: type, value: value, stacktrace: %Stacktrace{frames: frames}}]
    }
  end
end
