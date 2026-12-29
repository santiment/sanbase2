defmodule Mix.Tasks.LoadTest.Setup do
  use Mix.Task

  @shortdoc "Seed test users with API keys and Business Max subscriptions for load testing"

  @moduledoc """
  Creates load test users with API keys and Business Max subscriptions,
  then writes the API keys to a JSON file for k6.

      mix load_test.setup --users 20
      mix load_test.setup --users 20 --no-rate-limits

  Options:
    --users           Number of users to create (default: 20)
    --no-rate-limits  Disable API rate limits for all load test users

  Each user gets:
    - An email like `loadtest_N@sanload.test`
    - One API key
    - A Business Max monthly subscription (plan_id 109). It has no history limit;
      Business Pro would cut the `from` of the oldest k6 windows to 2 years ago

  The API keys are written to `load_test/data/apikeys.json`.

  Requires the billing plans (`mix run priv/repo/seed_plans_and_products.exs`)
  and the `APIKEY_HMAC_SECRET_KEY` env var.

  This task is idempotent — re-running it will reuse existing users and
  their existing API keys (generating a key only when a user has none).
  """

  @business_max_monthly_plan_id 109
  @sanapi_product_id 1

  @impl Mix.Task
  def run(args) do
    Sanbase.LoadTest.DbGuard.start_app_on_local_database!()
    check_prerequisites!()

    opts = parse_args(args)
    count = Keyword.get(opts, :users, 20)
    no_rate_limits = Keyword.get(opts, :no_rate_limits, false)
    label = if no_rate_limits, do: " (no rate limits)", else: ""

    Mix.shell().info(
      "Creating #{count} load test users with Business Max subscriptions#{label}..."
    )

    apikeys =
      1..count
      |> Enum.map(&setup_user(&1, no_rate_limits, label))
      |> Enum.reject(&is_nil/1)

    if apikeys == [], do: Mix.raise("No API keys were created, see the errors above.")

    output_path = Path.join([File.cwd!(), "load_test", "data", "apikeys.json"])
    File.write!(output_path, Jason.encode!(apikeys, pretty: true))

    Mix.shell().info("\nDone! #{length(apikeys)} of #{count} API keys written to #{output_path}")
  end

  defp setup_user(i, no_rate_limits, label) do
    email = "loadtest_#{i}@sanload.test"

    with {:ok, user} <-
           Sanbase.Accounts.User.find_or_insert_by(
             :email,
             email,
             %{username: "loadtest_#{i}", privacy_policy_accepted: true},
             skip_registration_check: true
           ),
         {:ok, _subscription} <- ensure_subscription(user),
         {:ok, apikey} <- ensure_apikey(user) do
      if no_rate_limits, do: disable_rate_limits(user)
      Mix.shell().info("  User #{i}: #{email} -> apikey + Business Max#{label}")
      apikey
    else
      {:error, reason} ->
        Mix.shell().error("  User #{i}: #{email} failed: #{inspect(reason)}")
        nil
    end
  end

  defp ensure_apikey(user) do
    case Sanbase.Accounts.Apikey.apikeys_list(user) do
      {:ok, [apikey | _]} -> {:ok, apikey}
      {:ok, []} -> Sanbase.Accounts.Apikey.generate_apikey(user)
    end
  end

  defp check_prerequisites!() do
    if is_nil(Sanbase.Repo.get(Sanbase.Billing.Plan, @business_max_monthly_plan_id)) do
      Mix.raise(
        "Plan #{@business_max_monthly_plan_id} (Business Max) is missing. " <>
          "Run `mix run priv/repo/seed_plans_and_products.exs` first."
      )
    end

    if Sanbase.Utils.Config.module_get(Sanbase.Accounts.Hmac, :secret_key) in [nil, ""] do
      Mix.raise(
        "APIKEY_HMAC_SECRET_KEY is not set, so API keys cannot be generated. " <>
          "Set it to any long random string in .env.dev."
      )
    end
  end

  defp ensure_subscription(user) do
    case Sanbase.Billing.Subscription.current_subscription(user, @sanapi_product_id) do
      nil ->
        %Sanbase.Billing.Subscription{user_id: user.id}
        |> Sanbase.Billing.Subscription.changeset(%{
          plan_id: @business_max_monthly_plan_id,
          status: "active",
          current_period_end: Timex.shift(Timex.now(), years: 1),
          type: :fiat
        })
        |> Sanbase.Repo.insert()

      subscription ->
        {:ok, subscription}
    end
  end

  defp disable_rate_limits(user) do
    alias Sanbase.ApiCallLimit
    alias Sanbase.Repo

    case Repo.get_by(ApiCallLimit, user_id: user.id) do
      nil ->
        # Trigger creation of the record, then update it
        ApiCallLimit.get_quota_db(:user, user)
        disable_rate_limits(user)

      %ApiCallLimit{} = acl ->
        acl
        |> ApiCallLimit.changeset(%{has_limits: false, has_limits_no_matter_plan: false})
        |> Repo.update!()
    end
  end

  defp parse_args(args) do
    {opts, _, _} =
      OptionParser.parse(args, strict: [users: :integer, no_rate_limits: :boolean])

    opts
  end
end
