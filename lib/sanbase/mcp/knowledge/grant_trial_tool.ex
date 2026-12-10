defmodule Sanbase.MCP.Knowledge.GrantTrialTool do
  @moduledoc """
  Grant a user a free trial of one plan. Creates a Stripe trial subscription that is
  cancelled automatically just before the trial ends, so the user is never charged.

  Before calling it:
  - Find the user with `get_user_account` and pass their `id`.
  - Pick the plan with `list_trial_plans` and pass its `plan_id`. For SanAPI and Sanbase
    trials together, call this once per plan.
  - Confirm the user, plan and length with the team member first: this changes a real
    customer's account.

  Only team members with the Trial Granter, Admin Panel Editor or Admin Panel Owner role
  may grant trials, as in the admin panel. The trial is refused when
  the user already has an active, trialing or past due subscription to the same product -
  an upgrade or extension is done from the admin panel. Every trial records the team member who granted it, and that it came from the MCP.
  """

  use Anubis.Server.Component, type: :tool

  import Ecto.Query

  require Logger

  alias Anubis.Server.Response
  alias Sanbase.Accounts.Role
  alias Sanbase.Accounts.User
  alias Sanbase.Admin.Permissions
  alias Sanbase.Billing.Plan
  alias Sanbase.Billing.Subscription
  alias Sanbase.Billing.Subscription.PromoTrial
  alias Sanbase.MCP.Knowledge.Format
  alias Sanbase.MCP.Knowledge.ListTrialPlansTool
  alias Sanbase.MCP.ToolError
  alias Sanbase.Repo

  @max_trial_days 90
  # `users.id` is a bigint: a larger number cannot be an id, and Postgrex raises on it.
  @max_id 9_223_372_036_854_775_807

  def name(), do: "grant_trial"

  @spec max_trial_days() :: pos_integer()
  def max_trial_days(), do: @max_trial_days

  @impl true
  def annotations() do
    %{
      "title" => "Grant Trial",
      "readOnlyHint" => false,
      "destructiveHint" => false,
      "idempotentHint" => false,
      "openWorldHint" => true
    }
  end

  schema do
    field(:user_id, :integer,
      required: true,
      description: "The user's id, from `get_user_account`."
    )

    field(:plan_id, :integer,
      required: true,
      description: "The plan's `plan_id`, from `list_trial_plans`."
    )

    field(:trial_days, :integer,
      required: true,
      description: "Length of the trial in days, 1 to #{@max_trial_days}."
    )
  end

  @impl true
  def execute(%{user_id: user_id, plan_id: plan_id, trial_days: trial_days}, frame) do
    granted_by = frame.assigns.current_user

    result =
      with :ok <- check_can_grant(granted_by),
           :ok <- validate_trial_days(trial_days),
           {:ok, user} <- fetch_user(user_id),
           {:ok, plan} <- fetch_plan(plan_id),
           :ok <- check_no_current_subscription(user, plan) do
        grant(user, plan, trial_days, granted_by)
      end

    {:reply, to_response(result), frame}
  end

  # The knowledge MCP role alone is not enough: the same roles as in the admin panel.
  defp check_can_grant(%User{id: user_id}) do
    role_names = Map.get(Role.role_names_by_user_ids([user_id]), user_id, [])

    case Permissions.can_grant_trials?(roles: role_names) do
      true ->
        :ok

      false ->
        {:error,
         ToolError.permanent(
           "Granting a trial needs the Trial Granter, Admin Panel Editor or Admin Panel " <>
             "Owner role. Ask an Admin Panel Owner to grant you the Trial Granter role."
         )}
    end
  end

  defp validate_trial_days(days) when is_integer(days) and days in 1..@max_trial_days, do: :ok

  defp validate_trial_days(days),
    do:
      {:error,
       ToolError.permanent(
         "trial_days must be between 1 and #{@max_trial_days}, got #{inspect(days)}."
       )}

  defp fetch_user(user_id) when is_integer(user_id) and user_id > 0 and user_id <= @max_id do
    case User.by_id(user_id) do
      {:ok, %User{} = user} -> {:ok, user}
      {:error, _} -> {:error, ToolError.permanent("No user with id #{user_id}.")}
    end
  end

  defp fetch_user(user_id),
    do: {:error, ToolError.permanent("No user with id #{inspect(user_id)}.")}

  defp fetch_plan(plan_id) do
    case Enum.find(PromoTrial.grantable_plans(), &(&1.id == plan_id)) do
      %Plan{} = plan ->
        {:ok, plan}

      nil ->
        {:error,
         ToolError.permanent(
           "Plan #{inspect(plan_id)} cannot be granted as a trial. " <>
             "Pick a plan_id from `list_trial_plans`."
         )}
    end
  end

  defp check_no_current_subscription(%User{} = user, %Plan{} = plan) do
    case Subscription.current_subscription(user, plan.product_id) do
      nil ->
        :ok

      %Subscription{} = sub ->
        {:error,
         ToolError.permanent(
           "User #{user.id} already has a #{sub.status} #{sub.plan.product.name} / " <>
             "#{sub.plan.name} subscription (id #{sub.id}). Trials are only granted to " <>
             "users without a current subscription to the product - change existing " <>
             "subscriptions in the admin panel."
         )}
    end
  end

  defp grant(%User{} = user, %Plan{} = plan, trial_days, %User{} = granted_by) do
    attrs = %{user_id: user.id, plan_id: plan.id, trial_days: trial_days}

    case PromoTrial.create_promo_trial(attrs, granted_by: granted_by, source: :mcp) do
      {:ok, %Subscription{} = subscription} ->
        Logger.info(
          "[MCP Knowledge] User #{granted_by.id} granted user #{user.id} a #{trial_days} day " <>
            "trial of plan #{plan.id}, subscription #{subscription.id}"
        )

        {:ok, user, plan, trial_days, subscription}

      {:error, reason} ->
        Logger.error(
          "[MCP Knowledge] User #{granted_by.id} failed to grant user #{user.id} a trial " <>
            "of plan #{plan.id}: #{inspect(reason)}"
        )

        {:error, ToolError.permanent("Could not create the trial: #{error_message(reason)}")}
    end
  end

  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(reason), do: inspect(reason)

  defp to_response({:ok, user, plan, trial_days, subscription}) do
    promo_trial = promo_trial_for(subscription)

    Response.json(Response.tool(), %{
      granted: true,
      message:
        "Granted #{user.email || user.username || "user #{user.id}"} a #{trial_days} day " <>
          "#{plan.product.name} / #{plan.name} trial. It is cancelled automatically before " <>
          "it ends, so the user is not charged.",
      promo_trial_id: promo_trial && promo_trial.id,
      user_id: user.id,
      plan: ListTrialPlansTool.plan_row(plan),
      trial_days: trial_days,
      subscription: %{
        id: subscription.id,
        status: subscription.status,
        trial_end: subscription.trial_end,
        stripe_subscription_id: subscription.stripe_id
      },
      admin_links: %{
        promo_trials: "#{SanbaseWeb.Endpoint.admin_url()}/admin/promo_trials",
        user_overview: "#{SanbaseWeb.Endpoint.admin_url()}/admin/user_overview?user_id=#{user.id}"
      }
    })
  end

  defp to_response({:error, message}), do: Format.error_response(message)

  defp promo_trial_for(%Subscription{id: id, user_id: user_id}) do
    from(pt in PromoTrial,
      where: pt.user_id == ^user_id and ^id in pt.subscription_ids,
      order_by: [desc: pt.id],
      limit: 1
    )
    |> Repo.one()
  end
end
