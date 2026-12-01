defmodule KafkaExporterTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  setup do
    topic = :crypto.strong_rand_bytes(12) |> Base.encode64()
    %{topic: topic}
  end

  # Setting buffering max messages to 0 sends to kafka on each `persist_async` call
  test "buffering max messages works", %{topic: topic} do
    {:ok, exporter_pid} =
      Sanbase.KafkaExporter.start_link(
        name: rand_atom(),
        buffering_max_messages: 0,
        kafka_flush_timeout: 10_000,
        can_send_after_interval: 0,
        topic: topic
      )

    data = api_call_data()
    :ok = Sanbase.KafkaExporter.persist_async(data, exporter_pid)
    assert eventually(fn -> topic_data(topic) == data end)
  end

  # Setting kafka_flush_timeout to 100 flushes the buffer to kafka each 100ms
  test "kafka flush timeout works", %{topic: topic} do
    {:ok, exporter_pid} =
      Sanbase.KafkaExporter.start_link(
        name: rand_atom(),
        buffering_max_messages: 5000,
        kafka_flush_timeout: 100,
        can_send_after_interval: 0,
        topic: topic
      )

    data = api_call_data()
    :ok = Sanbase.KafkaExporter.persist_async(data, exporter_pid)
    assert eventually(fn -> topic_data(topic) == data end)
  end

  test "batching api calls works after flush timeout time has passed", %{topic: topic} do
    # Pre-build payloads so the flush timer is not racing the expensive data
    # generation (random bytes, gzip, Faker, JSON encode) on slow CI machines.
    payloads = for _ <- 1..50, do: api_call_data()

    {:ok, exporter_pid} =
      Sanbase.KafkaExporter.start_link(
        name: rand_atom(),
        buffering_max_messages: 5000,
        kafka_flush_timeout: 500,
        can_send_after_interval: 0,
        topic: topic
      )

    for data <- payloads, do: :ok = Sanbase.KafkaExporter.persist_async(data, exporter_pid)

    # The exporter has handled all 50 casts, but the flush timeout has not
    # passed yet, so nothing is sent
    _ = :sys.get_state(exporter_pid)
    assert topic_data(topic) == nil

    # After the kafka flush timeout has been reached the data is flushed
    assert eventually(fn -> length(topic_data(topic) || []) == 50 end)
  end

  test "batching api calls works after max messages number is reached", %{topic: topic} do
    {:ok, exporter_pid} =
      Sanbase.KafkaExporter.start_link(
        name: rand_atom(),
        buffering_max_messages: 500,
        kafka_flush_timeout: 100_000,
        can_send_after_interval: 0,
        topic: topic
      )

    for _ <- 1..600, do: :ok = Sanbase.KafkaExporter.persist_async(api_call_data(), exporter_pid)

    # buffering_max_messages has been sent, another 100 are still waiting in the exporter
    assert eventually(fn -> length(topic_data(topic) || []) == 500 end)
  end

  test "trigger multiple batch sends", %{topic: topic} do
    {:ok, exporter_pid} =
      Sanbase.KafkaExporter.start_link(
        name: rand_atom(),
        buffering_max_messages: 100,
        kafka_flush_timeout: 5000,
        can_send_after_interval: 0,
        topic: topic
      )

    for _ <- 1..10_000,
        do: :ok = Sanbase.KafkaExporter.persist_async(api_call_data(), exporter_pid)

    assert eventually(fn -> length(topic_data(topic) || []) == 10_000 end)
  end

  test "the periodic flush keeps firing across intervals", %{topic: topic} do
    {:ok, exporter_pid} =
      Sanbase.KafkaExporter.start_link(
        name: rand_atom(),
        buffering_max_messages: 5000,
        kafka_flush_timeout: 100,
        can_send_after_interval: 0,
        topic: topic
      )

    for round <- 1..3 do
      :ok = Sanbase.KafkaExporter.persist_async(api_call_data(), exporter_pid)

      assert eventually(fn -> length(topic_data(topic) || []) == round end),
             "expected #{round} flushed message(s) after round #{round}"
    end
  end

  test "an unexpected message does not kill the exporter", %{topic: topic} do
    {:ok, exporter_pid} =
      Sanbase.KafkaExporter.start_link(
        name: rand_atom(),
        buffering_max_messages: 5000,
        kafka_flush_timeout: 100_000,
        can_send_after_interval: 0,
        topic: topic
      )

    log =
      capture_log(fn ->
        send(exporter_pid, {:DOWN, make_ref(), :process, self(), :normal})
        send(exporter_pid, :not_a_flush)

        # The call round-trips through the same mailbox, so both messages
        # above have been handled by the time it returns.
        assert :ok = Sanbase.KafkaExporter.flush(exporter_pid)
      end)

    assert Process.alive?(exporter_pid)
    assert log =~ "Unexpected message in the KafkaExporter"
    assert log =~ ":not_a_flush"
  end

  defp api_call_data() do
    result = :crypto.strong_rand_bytes(1024) |> Base.encode64()

    %{
      timestamp: Timex.now() |> DateTime.to_unix(),
      query: random_query(),
      status_code: 200,
      user_id: :rand.uniform(100),
      token: :crypto.strong_rand_bytes(32) |> Base.encode64(),
      remote_ip: random_ip_v4(),
      user_agent: Faker.Internet.UserAgent.desktop_user_agent(),
      duration_ms: :rand.uniform_real() * 1000,
      san_tokens: Enum.random(200..2000),
      response_size_bytes: byte_size(result),
      compressed_response_size_bytes: byte_size(:zlib.gzip(result))
    }
    |> Sanbase.Kafka.ApiCall.json_kv_tuple()
  end

  defp random_query() do
    Enum.random(["all_projects", "token_age_consumed", "history_price", "current_user"])
  end

  defp random_ip_v4() do
    octet1 = :rand.uniform(255)
    octet2 = :rand.uniform(255)
    octet3 = :rand.uniform(255)
    octet4 = :rand.uniform(255)

    "#{octet1}.#{octet2}.#{octet3}.#{octet4}"
  end

  defp topic_data(topic), do: Sanbase.InMemoryKafka.Producer.get_state() |> Map.get(topic)

  # Polls every 10ms, for up to 5s
  defp eventually(condition_fun, attempts \\ 500)
  defp eventually(_condition_fun, 0), do: false

  defp eventually(condition_fun, attempts) do
    if condition_fun.() do
      true
    else
      Process.sleep(10)
      eventually(condition_fun, attempts - 1)
    end
  end

  defp rand_atom(), do: :crypto.strong_rand_bytes(12) |> Base.encode64() |> String.to_atom()
end
