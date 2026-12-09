defmodule Sanbase.Email.ApiBusinessOnboardingEnqueueTest do
  use SanbaseWeb.ConnCase
  use Oban.Testing, repo: Sanbase.Repo

  import Sanbase.Factory

  alias Sanbase.Billing.Subscription
  alias Sanbase.Email.ApiBusinessOnboardingWorker

  setup_all do
    subscriber = Sanbase.EventBus.BillingEventSubscriber
    Sanbase.EventBus.subscribe_subscriber(subscriber)

    on_exit(fn ->
      Sanbase.EventBus.drain_topics(subscriber.topics(), 10_000)
      Sanbase.EventBus.unsubscribe_subscriber(subscriber)
    end)
  end

  test "a subscription create event enqueues a durable onboarding job" do
    user = insert(:user, email: "biz@example.com")

    {:ok, subscription} =
      Subscription.create(%{
        stripe_id: "sub_biz_#{user.id}",
        user_id: user.id,
        # plan_id 107 => API BUSINESS_PRO monthly (see test seed)
        plan_id: 107,
        status: "active"
      })

    # Process the emitted billing event synchronously while the shared sandbox
    # connection is still checked out, so the subscriber's Oban.insert lands.
    Sanbase.EventBus.drain_topics(["billing_events"], 10_000)

    assert_enqueued(
      worker: ApiBusinessOnboardingWorker,
      args: %{subscription_id: subscription.id}
    )
  end

  test "on a scrapers pod the job is inserted through the scrapers Oban instance" do
    # Scrapers pods do not run :oban_web. This test is not async, so changing
    # the env var does not affect other tests.
    System.put_env("CONTAINER_TYPE", "scrapers")
    on_exit(fn -> System.delete_env("CONTAINER_TYPE") end)

    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:oban, :engine, :insert_job, :stop],
      fn _event, _measurements, %{conf: conf, job: job}, _config ->
        if job.worker == inspect(ApiBusinessOnboardingWorker),
          do: send(test_pid, {:inserted_via, conf.name, job.args})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    user = insert(:user, email: "biz-scrapers@example.com")

    {:ok, subscription} =
      Subscription.create(%{
        stripe_id: "sub_biz_scrapers_#{user.id}",
        user_id: user.id,
        # plan_id 107 => API BUSINESS_PRO monthly (see test seed)
        plan_id: 107,
        status: "active"
      })

    Sanbase.EventBus.drain_topics(["billing_events"], 10_000)

    subscription_id = subscription.id

    assert_receive {:inserted_via, :oban_scrapers, %{subscription_id: ^subscription_id}}

    assert_enqueued(
      worker: ApiBusinessOnboardingWorker,
      args: %{subscription_id: subscription.id}
    )
  end
end
