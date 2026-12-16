defmodule Sanbase.Billing.Subscription do
  @moduledoc """
  Module for managing user subscriptions - create, upgrade/downgrade, cancel.
  Also containing some helper functions that take user subscription as argument and
  return some properties of the subscription plan.
  """
  use Ecto.Schema

  import Ecto.Query
  import Ecto.Changeset
  import Sanbase.Billing.EventEmitter, only: [emit_event: 3]

  alias Sanbase.Billing
  alias Sanbase.Billing.Plan
  alias Sanbase.Billing.Product
  alias Sanbase.Billing.Subscription.Query
  alias Sanbase.Accounts.User
  alias Sanbase.Repo
  alias Sanbase.StripeApi

  require Logger

  @percent_discount_1000_san 20
  @generic_error_message """

  Current subscription attempt failed.
  Please, contact administrator of the site for more information.
  """
  @product_sanbase Product.product_sanbase()
  @product_api Product.product_api()
  @sanbase_basic_plan_id 205
  @preload_fields [:user, plan: [:product]]
  @trial_days 14
  @san_holder_coupon "SAN_HOLDER_1000"

  # SanAPI plans that include Sanbase PRO or higher. Institutional and Enterprise are
  # matched by prefix, the same way `StandardAccessChecker.max_plan?/2` matches them.
  @api_plans_with_sanbase ["BUSINESS_PRO", "BUSINESS_MAX"]
  @api_plan_prefixes_with_sanbase ["INSTITUTIONAL", "ENTERPRISE"]

  # Unused due to disabling of annual discounts
  # @one_month_discount_days 30
  # @during_trial_discount_percent_off 50

  # @one_month_trial_discount_percent_off 35
  # @annual_discount_plan_ids [202]

  schema "subscriptions" do
    field(:stripe_id, :string)
    field(:current_period_end, :utc_datetime)
    field(:cancel_at_period_end, :boolean, default: false)

    field(:status, Ecto.Enum,
      values: [
        :initial,
        :incomplete,
        :incomplete_expired,
        :trialing,
        :active,
        :past_due,
        :canceled,
        :unpaid
      ]
    )

    field(:trial_end, :utc_datetime)

    field(:type, Ecto.Enum,
      values: [:fiat, :liquidity, :burning_regular, :burning_nft, :sanr_points_nft]
    )

    field(:payment_intent, :map, virtual: true)

    # Only for bundle subscriptions, recomputed when the items change so access checks
    # never decode items or call Stripe. NULL otherwise; see §5.4 of
    # docs/composable-api-plans-handover.md. `on_replace: :delete`, not `:update`: merging
    # would keep the old value of a field the new calculation omits, so a customer who
    # dropped a package could keep part of what it gave them.
    embeds_one(:bundle_entitlement, Sanbase.Billing.Plan.Bundle.Entitlement, on_replace: :delete)

    # An add-on granted by sales and applied from the admin panel - extra API calls,
    # full history on individual packages. Deliberately a separate column from
    # `bundle_entitlement`: that one is recomputed from the Stripe items on every
    # `customer.subscription.updated`, so a grant stored inside it would be erased by
    # the next webhook. NULL unless someone granted something; see §8 task GR.
    embeds_one(:grant, Sanbase.Billing.Subscription.Grant, on_replace: :delete)

    # Only bundle subscriptions have items - that is how the two are told apart without
    # asking Stripe.
    has_many(:items, Sanbase.Billing.Subscription.Item, on_delete: :delete_all)

    belongs_to(:user, User)
    belongs_to(:plan, Plan)

    timestamps()
  end

  def generic_error_message(), do: @generic_error_message

  def changeset(%__MODULE__{} = subscription, attrs \\ %{}) do
    subscription
    |> cast(attrs, [
      :plan_id,
      :user_id,
      :stripe_id,
      :current_period_end,
      :trial_end,
      :cancel_at_period_end,
      :status,
      :inserted_at,
      :type
    ])
    |> foreign_key_constraint(:plan_id, name: :subscriptions_plan_id_fkey)
  end

  @doc ~s"""
  Sets the resolved bundle entitlement, replacing any previous one outright.

  Deliberately separate from `changeset/2`: an entitlement is what a customer is
  allowed to use and how much of it, so it is only ever written by the code that
  works it out from the subscription's items - never carried in with ordinary
  subscription attributes.

  The replacement is wholesale rather than a merge. Building on top of the stored
  value would let a field the new calculation leaves out keep its old value, so a
  customer who dropped a package could silently keep part of what it granted.
  """
  @spec bundle_entitlement_changeset(%__MODULE__{}, map() | nil) :: Ecto.Changeset.t()
  def bundle_entitlement_changeset(%__MODULE__{} = subscription, nil) do
    subscription
    |> change()
    |> put_embed(:bundle_entitlement, nil)
  end

  def bundle_entitlement_changeset(%__MODULE__{} = subscription, attrs) when is_map(attrs) do
    changeset = subscription |> change()

    # Built from a blank struct so nothing carries over from the stored value.
    %Plan.Bundle.Entitlement{}
    |> Plan.Bundle.Entitlement.changeset(attrs)
    |> case do
      %{valid?: true} = entitlement_changeset ->
        put_embed(
          changeset,
          :bundle_entitlement,
          Ecto.Changeset.apply_changes(entitlement_changeset)
        )

      invalid ->
        changeset
        |> put_embed(:bundle_entitlement, invalid)
        |> Map.put(:valid?, false)
    end
  end

  @doc ~s"""
  The stored bundle entitlement, or `nil` for anything that is not a bundle.

  Total on purpose. Callers hold whatever the request context gave them - a
  subscription, `nil` for an anonymous or free user, or an unloaded association -
  and every one of those means the same thing here: no entitlement. Keeping the
  `nil` handling in one place stops each call site inventing its own.
  """
  @spec bundle_entitlement(%__MODULE__{} | nil | term()) :: Plan.Bundle.Entitlement.t() | nil
  def bundle_entitlement(%__MODULE__{
        bundle_entitlement: %Plan.Bundle.Entitlement{} = entitlement
      }),
      do: entitlement

  def bundle_entitlement(_), do: nil

  @doc ~s"""
  Sets the sales-applied grant, replacing any previous one outright.

  Separate from `changeset/2` for the same reason `bundle_entitlement_changeset/2`
  is: a grant is an entitlement decision, written only by the admin path that
  records who granted it, never carried in with ordinary subscription attributes.

  Pass `nil` to remove the grant. The replacement is wholesale - a partial update
  would let a package dropped from the new grant keep the metrics the old one
  expanded for it.
  """
  @spec grant_changeset(%__MODULE__{}, map() | nil) :: Ecto.Changeset.t()
  def grant_changeset(%__MODULE__{} = subscription, nil) do
    subscription
    |> change()
    |> put_embed(:grant, nil)
  end

  def grant_changeset(%__MODULE__{} = subscription, attrs) when is_map(attrs) do
    changeset = subscription |> change()

    %__MODULE__.Grant{}
    |> __MODULE__.Grant.changeset(attrs)
    |> case do
      %{valid?: true} = grant_changeset ->
        put_embed(changeset, :grant, Ecto.Changeset.apply_changes(grant_changeset))

      invalid ->
        changeset
        |> put_embed(:grant, invalid)
        |> Map.put(:valid?, false)
    end
  end

  @doc ~s"""
  The stored grant, or `nil` when there is none.

  Total for the same reason `bundle_entitlement/1` is: callers hold whatever the
  request context gave them, and a missing subscription, an anonymous user and an
  unloaded association all mean the same thing here.
  """
  @spec grant(%__MODULE__{} | nil | term()) :: __MODULE__.Grant.t() | nil
  def grant(%__MODULE__{grant: %__MODULE__.Grant{} = grant}), do: grant
  def grant(_), do: nil

  @doc ~s"""
  Bundle subscriptions, newest first, with their user, plan and items loaded.

  Keyed on the plan *name* rather than a plan id, so it keeps working when more
  `BUNDLE` marker rows are added (a second interval, or a Sanbase one later).

  Ordered by `inserted_at` before `id` because a subscription synced from Stripe
  takes its `inserted_at` from the Stripe creation time
  (`create_subscription_db/3`), so insertion order and chronological order can
  differ. `id` is the tie-breaker, which keeps the order stable.

  Bounded by `limit` so an admin listing cannot degrade as the table grows. This
  is not pagination - it is a ceiling. Add paging here when the count approaches
  it.
  """
  @spec list_bundle_subscriptions(pos_integer()) :: [%__MODULE__{}]
  def list_bundle_subscriptions(limit \\ 200) do
    bundle_pattern = "BUNDLE%"

    from(s in __MODULE__,
      join: p in Plan,
      on: s.plan_id == p.id,
      where: like(p.name, ^bundle_pattern),
      order_by: [desc: s.inserted_at, desc: s.id],
      limit: ^limit,
      preload: [:user, :items, plan: :product]
    )
    |> Repo.all()
  end

  @doc ~s"""
  One bundle subscription by id, preloaded the same way the listing is, or `nil`.

  Read fresh rather than picked out of a list an admin page loaded earlier: the
  page can sit open while the row is changed or deleted elsewhere, and acting on
  the stale struct raises `Ecto.StaleEntryError` instead of reporting that the row
  is gone.
  """
  @spec get_bundle_subscription(pos_integer()) :: %__MODULE__{} | nil
  def get_bundle_subscription(id) when is_integer(id) do
    bundle_pattern = "BUNDLE%"

    from(s in __MODULE__,
      join: p in Plan,
      on: s.plan_id == p.id,
      where: s.id == ^id and like(p.name, ^bundle_pattern),
      preload: [:user, :items, plan: :product]
    )
    |> Repo.one()
  end

  def get_bundle_subscription(_), do: nil

  def create(params, opts \\ []) do
    %__MODULE__{}
    |> changeset(params)
    |> Repo.insert(Keyword.take(opts, [:on_conflict]))
    |> case do
      {:ok, %{id: nil}} = result ->
        # With on_conflict: :nothing and no new subscription the id is nil - no event.
        result

      result ->
        result |> emit_event(:create_subscription, Keyword.get(opts, :event_args, %{}))
    end
  end

  def delete(%__MODULE__{} = subscription, opts \\ []) do
    Repo.delete(subscription)
    |> emit_event(:cancel_subscription_immediately, Keyword.get(opts, :event_args, %{}))
  end

  def by_id(id) do
    Repo.get(__MODULE__, id) |> default_preload()
  end

  @spec by_stripe_id(String.t()) :: %__MODULE__{} | nil
  def by_stripe_id(stripe_id) do
    Repo.get_by(__MODULE__, stripe_id: stripe_id) |> default_preload()
  end

  @doc """
  User has any active subscriptions.
  Active here is `active` and `past_due` statuses, but not `trialing`
  """
  @spec user_has_active_sanbase_subscriptions?(non_neg_integer()) :: boolean()
  def user_has_active_sanbase_subscriptions?(user_id) do
    __MODULE__
    |> Query.all_active_subscriptions_for_product(Product.product_sanbase())
    |> Query.filter_user(user_id)
    |> Repo.all()
    |> Enum.any?()
  end

  @spec free_subscription() :: %__MODULE__{}
  def free_subscription() do
    %__MODULE__{plan: Plan.free_plan()}
  end

  def create_subscription_db(stripe_subscription, user, plan) do
    %{
      stripe_id: stripe_subscription.id,
      user_id: user.id,
      plan_id: plan.id,
      current_period_end: DateTime.from_unix!(stripe_subscription.current_period_end),
      cancel_at_period_end: stripe_subscription.cancel_at_period_end,
      status: stripe_subscription.status,
      trial_end: format_trial_end(stripe_subscription.trial_end),
      inserted_at: DateTime.from_unix!(stripe_subscription.created) |> DateTime.to_naive()
    }
    |> create(on_conflict: :nothing)
    |> add_payment_intent(stripe_subscription)
  end

  def update_subscription_db(subscription, params) do
    changeset = subscription |> changeset(params)

    changeset
    |> Repo.update()
    |> emit_event(:update_subscription, %{changeset: changeset})
  end

  @doc """
  Subscribe user with card_token to a plan.

  - Create or update a Stripe customer with card details contained by the card_token param.
  - Create subscription record in Stripe.
  - Create a subscription record locally so we can check access control without calling Stripe.
  """
  @type string_or_nil :: String.t() | nil
  @spec subscribe(%User{}, %Plan{}, string_or_nil, string_or_nil) ::
          {:ok, %__MODULE__{}} | {:error, %Stripe.Error{} | String.t()}
  def subscribe(user, plan, card_token \\ nil, coupon \\ nil) do
    serialize_new_offering_purchase(user, plan, fn ->
      do_subscribe(user, plan, card_token, coupon)
    end)
  end

  defp do_subscribe(user, plan, card_token, coupon) do
    with {:ok, coupon} <- maybe_validate_san_holder_coupon(user, plan, coupon),
         :ok <- has_active_subscriptions(user, plan),
         :ok <- ensure_plan_is_for_sale(user, plan),
         :ok <- ensure_payment_method_for_trial(user, plan, card_token),
         {:ok, user} <- Billing.create_or_update_stripe_customer(user, card_token),
         {:ok, stripe_subscription} <- create_stripe_subscription(user, plan, coupon),
         {:ok, db_subscription} <- create_subscription_db(stripe_subscription, user, plan) do
      if db_subscription.status == :active do
        maybe_cancel_async(user.id, plan)
      end

      {:ok, default_preload(db_subscription, force: true)}
    end
  end

  @doc """
  Subscribe user with payment_method_id to a plan.
  """
  def subscribe2(user, plan, payment_method_id, coupon \\ nil) do
    serialize_new_offering_purchase(user, plan, fn ->
      do_subscribe2(user, plan, payment_method_id, coupon)
    end)
  end

  defp do_subscribe2(user, plan, payment_method_id, coupon) do
    with {:ok, coupon} <- maybe_validate_san_holder_coupon(user, plan, coupon),
         :ok <- has_active_subscriptions(user, plan),
         :ok <- ensure_plan_is_for_sale(user, plan),
         {:ok, user} <- StripeApi.attach_payment_method_to_customer(user, payment_method_id),
         {:ok, stripe_subscription} <- create_stripe_subscription(user, plan, coupon),
         {:ok, db_subscription} <- create_subscription_db(stripe_subscription, user, plan) do
      if db_subscription.status == :active do
        maybe_cancel_async(user.id, plan)
      end

      {:ok, default_preload(db_subscription, force: true)}
    end
  end

  # Only the new offering (Institutional, Enterprise) is serialized.
  # `ensure_plan_is_for_sale/2` reads the customer's live SanAPI subscriptions and
  # then charges, so without a lock two overlapping requests both pass that read and
  # both create a billable Stripe subscription - see `Subscription.PurchaseLock`.
  # `Bundle.Lifecycle.subscribe/2` takes the same lock, so all three flows exclude
  # each other per user.
  #
  # Every other plan keeps the exact path it had before, lock and all: their only
  # coexistence rule is `has_active_subscriptions/2`, which is unchanged, and
  # holding a connection across Stripe for the whole existing catalogue is a cost
  # with nothing to buy.
  defp serialize_new_offering_purchase(user, %Plan{name: "INSTITUTIONAL" <> _}, fun) do
    __MODULE__.PurchaseLock.with_lock(user.id, fun)
  end

  defp serialize_new_offering_purchase(user, %Plan{name: "ENTERPRISE" <> _}, fun) do
    __MODULE__.PurchaseLock.with_lock(user.id, fun)
  end

  defp serialize_new_offering_purchase(_user, _plan, fun), do: fun.()

  # A trial is only started for a customer who has a card. The trial ends in an
  # invoice; without a card that invoice cannot be paid, the subscription goes
  # `past_due`, and `past_due` still grants access - so a card-less trial is weeks
  # of the plan for free, repeatable with every new account. Normal checkout never
  # hits this: the payment dialog sends a new card (`card_token` here, or
  # `payment_method_id` via `subscribe2/4`, which attaches it first) or relies on
  # the card the customer already has saved.
  defp ensure_payment_method_for_trial(_user, _plan, card_token) when is_binary(card_token),
    do: :ok

  defp ensure_payment_method_for_trial(user, plan, nil) do
    cond do
      not trial_eligible?(user, plan) -> :ok
      customer_has_payment_method?(user) -> :ok
      true -> {:error, %__MODULE__.Error{message: "A card is required to start the free trial."}}
    end
  end

  defp customer_has_payment_method?(%User{stripe_customer_id: nil}), do: false

  defp customer_has_payment_method?(%User{} = user) do
    case StripeApi.customer_has_payment_method?(user) do
      {:ok, has_payment_method?} ->
        has_payment_method?

      {:error, error} ->
        Logger.error(
          "Could not check the saved card of user #{user.id} before a trial: #{inspect(error)}"
        )

        false
    end
  end

  # Async so the request is not blocked. Failure is acceptable, but report it to sentry.
  def maybe_cancel_async(user_id, plan) do
    run = fn ->
      try do
        maybe_cancel_subscriptions(user_id, plan)
        maybe_cancel_trialing_subscriptions(user_id, plan)
      rescue
        e ->
          Logger.error("Error cancelling subscriptions: #{inspect(e)}")

          Sentry.capture_exception(e,
            stacktrace: __STACKTRACE__,
            extra: %{user_id: user_id, plan: plan}
          )
      end
    end

    if Application.get_env(:sanbase, :subscribe_cancel_async?, true) do
      Task.Supervisor.async_nolink(Sanbase.TaskSupervisor, run)
    else
      run.()
    end
  end

  # We are upgrading. Cancel all active and trialing subscriptions for Sanbase plans
  def maybe_cancel_subscriptions(user_id, %Plan{product_id: product_id, name: name})
      when product_id == @product_api and name in ["BUSINESS_PRO", "BUSINESS_MAX"] do
    __MODULE__
    |> __MODULE__.Query.user_has_any_subscriptions_for_product(user_id, @product_sanbase)
    |> Repo.all()
    |> Enum.filter(fn subscription ->
      subscription.status in [
        :active,
        :trialing,
        :past_due,
        :incomplete,
        :incomplete_expired,
        :unpaid
      ]
    end)
    |> Enum.each(fn subscription ->
      StripeApi.cancel_subscription_immediately(subscription.stripe_id)
    end)
  end

  # We are downgrading. Cancel all active and trialing subscriptions for API plans
  def maybe_cancel_subscriptions(user_id, %Plan{product_id: product_id, name: name})
      when product_id == @product_sanbase and name in ["PRO", "PRO_PLUS", "MAX"] do
    __MODULE__
    |> __MODULE__.Query.user_has_any_subscriptions_for_product(user_id, @product_api)
    |> Repo.all()
    # Preload the plan association
    |> Repo.preload(:plan)
    |> Enum.filter(fn subscription ->
      subscription.plan.name in ["BUSINESS_PRO", "BUSINESS_MAX"] and
        subscription.status in [
          :active,
          :trialing,
          :past_due,
          :incomplete,
          :incomplete_expired,
          :unpaid
        ]
    end)
    |> Enum.each(fn subscription ->
      StripeApi.cancel_subscription_immediately(subscription.stripe_id)
    end)
  end

  def maybe_cancel_subscriptions(_user_id, _plan), do: :ok

  def maybe_cancel_trialing_subscriptions(user_id, %Plan{product_id: product_id})
      when product_id == @product_sanbase do
    __MODULE__
    |> __MODULE__.Query.user_has_any_subscriptions_for_product(user_id, @product_sanbase)
    |> Repo.all()
    |> Enum.filter(fn subscription -> subscription.status == :trialing end)
    |> Enum.each(fn subscription ->
      StripeApi.cancel_subscription_immediately(subscription.stripe_id)
    end)
  end

  def maybe_cancel_trialing_subscriptions(user_id, %Plan{product_id: product_id})
      when product_id == @product_api do
    __MODULE__
    |> __MODULE__.Query.user_has_any_subscriptions_for_product(user_id, @product_api)
    |> Repo.all()
    |> Enum.filter(fn subscription -> subscription.status == :trialing end)
    |> Enum.each(fn subscription ->
      StripeApi.cancel_subscription_immediately(subscription.stripe_id)
    end)
  end

  @doc """
  Upgrade or Downgrade plan:
  - Updates subcription in Stripe with new plan.
  - Updates local subscription
  Stripe docs: https://stripe.com/docs/billing/subscriptions/upgrading-downgrading#switching
  """
  def update_subscription(%__MODULE__{} = db_subscription, plan) do
    db_subscription = Repo.preload(db_subscription, :plan)

    # don't allow upgrade/downgrade for incomplete and canceled subscriptions
    with :ok <- check_can_upgrade_downgrade(db_subscription),
         :ok <- check_not_active_promo(db_subscription),
         :ok <- check_same_product(db_subscription, plan),
         :ok <- check_trial_allowed_on_plan(db_subscription, plan),
         {:ok, stripe_subscription} <-
           StripeApi.upgrade_downgrade(db_subscription, plan,
             coupon: san_holder_coupon_on_plan_change(db_subscription, plan)
           ),
         {:ok, db_subscription} <-
           sync_subscription_with_stripe(stripe_subscription, db_subscription),
         db_subscription <- default_preload(db_subscription, force: true) do
      {:ok, db_subscription}
    end
  end

  defp check_can_upgrade_downgrade(%__MODULE__{status: status})
       when status in [:incomplete, :incomplete_expired, :canceled, :unpaid] do
    {:error,
     %__MODULE__.Error{
       message: "Cannot upgrade or downgrade a subscription with status #{status}"
     }}
  end

  defp check_can_upgrade_downgrade(%__MODULE__{}), do: :ok

  # A promo subscription granted as active is free because of a 100% coupon, which Stripe
  # keeps when the plan or the cancellation date changes. Any of these changes would give
  # the user a higher plan or a longer period for free.
  @doc false
  def check_not_active_promo(%__MODULE__{} = subscription) do
    if __MODULE__.PromoTrial.active_grant?(subscription) do
      {:error,
       %__MODULE__.Error{
         message:
           "This is a free promotional subscription. It ends automatically and cannot be changed."
       }}
    else
      :ok
    end
  end

  # Trial eligibility is "the user has no subscription for this product", answered from
  # the plan each subscription is on *now*. Moving a subscription to another product's
  # plan would leave the user with no subscription for the original product and so make
  # them eligible for its trial again - repeatable for unlimited trials. Changing
  # product is a new purchase and goes through `subscribe`, which also runs the
  # cross-product cancellations in `maybe_cancel_subscriptions/2`.
  defp check_same_product(
         %__MODULE__{plan: %Plan{product_id: product_id}},
         %Plan{product_id: product_id}
       ),
       do: :ok

  defp check_same_product(%__MODULE__{}, %Plan{} = plan) do
    {:error,
     %__MODULE__.Error{
       message:
         "Cannot move this subscription to #{Plan.plan_full_name(plan)} as it is a " <>
           "different product. Subscribe to it instead."
     }}
  end

  # Stripe keeps `trial_end` when only the price changes, so a trialing subscription
  # takes its trial to the new plan. See `Billing.trial_plan_change_allowed?/2` for which
  # moves that is acceptable for. The rest are refused rather than ending the trial
  # here: ending a trial charges the card immediately, which a plan change must not do.
  defp check_trial_allowed_on_plan(
         %__MODULE__{plan: %Plan{} = current_plan} = subscription,
         %Plan{} = plan
       ) do
    if trialing?(subscription) and not Billing.trial_plan_change_allowed?(current_plan, plan) do
      {:error,
       %__MODULE__.Error{
         message:
           "#{Plan.plan_full_name(plan)} is not available during the free trial. " <>
             "You can change to it once the trial has ended."
       }}
    else
      :ok
    end
  end

  # `trial_end` is checked as well as the status so a row whose status has not been
  # synced from Stripe yet is still treated as trialing.
  defp trialing?(%__MODULE__{status: :trialing}), do: true

  defp trialing?(%__MODULE__{trial_end: %DateTime{} = trial_end}),
    do: DateTime.compare(trial_end, DateTime.utc_now()) == :gt

  defp trialing?(%__MODULE__{}), do: false

  @doc """
  Cancel subscription.
  Cancellation means scheduling for cancellation at the end of the billing cycle.
  It updates the `cancel_at_period_end` field which will cancel the subscription
  at `current_period_end` future time. That allows user to use the subscription for the time
  left that he has already paid for.
  https://stripe.com/docs/billing/subscriptions/canceling-pausing#canceling
  """
  def cancel_subscription_at_period_end(%__MODULE__{stripe_id: stripe_id} = db_subscription)
      when is_binary(stripe_id) do
    with :ok <- check_not_active_promo(db_subscription),
         {:ok, stripe_subscription} <- StripeApi.cancel_subscription_at_period_end(stripe_id),
         {:ok, _canceled_sub} <-
           sync_subscription_with_stripe(stripe_subscription, db_subscription),
         db_subscription <- default_preload(db_subscription, force: true) do
      emit_event({:ok, db_subscription}, :cancel_subscription_at_period_end, %{})

      {:ok,
       %{
         is_scheduled_for_cancellation: true,
         scheduled_for_cancellation_at: db_subscription.current_period_end
       }}
    end
  end

  def cancel_subscription_at_period_end(_),
    do: {:error, "This type of automatically created subscription can't be cancelled"}

  @doc """
  Renew cancelled subscription if `current_period_end` is not reached.

  https://stripe.com/docs/billing/subscriptions/canceling-pausing#reactivating-canceled-subscriptions
  """
  def renew_cancelled_subscription(%__MODULE__{} = db_sub) do
    dt_comparison = DateTime.compare(Timex.now(), db_sub.current_period_end)

    with {_, :lt} <- {:end_period_reached?, dt_comparison},
         :ok <- check_not_active_promo(db_sub),
         {:ok, stripe_sub} <-
           StripeApi.update_subscription(db_sub.stripe_id, %{cancel_at_period_end: false}),
         {:ok, db_sub} <- sync_subscription_with_stripe(stripe_sub, db_sub),
         db_sub <- default_preload(db_sub, force: true) do
      emit_event({:ok, db_sub}, :renew_subscription, %{})
      {:ok, db_sub}
    else
      {:end_period_reached?, _} ->
        {:end_period_reached_error,
         """
         Cancelled subscription has already reached the end period at \
         #{db_sub.current_period_end}
         """}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def pay_now(current_user, subscription_id) do
    case by_id(subscription_id) do
      %__MODULE__{user_id: user_id} = subscription when user_id == current_user.id ->
        pay_now(subscription)

      _ ->
        {:error, "User is not authorized to pay for this subscription"}
    end
  end

  def pay_now(subscription) do
    case subscription.status do
      :trialing -> end_trial(subscription)
      _ -> {:error, "Subscription is not trialing"}
    end
  end

  def end_trial(subscription) do
    with {:ok, stripe_subscription} <-
           StripeApi.update_subscription(subscription.stripe_id, %{trial_end: "now"}),
         {:ok, db_subscription} <-
           sync_subscription_with_stripe(stripe_subscription, subscription) do
      {:ok, db_subscription}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc ~s"""
  50% off if customer buys annual subscription while trialing
  35% if customer buys annual subscription within 30 days of the trial start date
  """
  def annual_discount_eligibility(user_id) do
    __MODULE__
    |> Query.filter_user(user_id)
    |> Query.last_subscription_for_product(@product_sanbase)
    |> Repo.one()
    |> case do
      %__MODULE__{trial_end: trial_end} when not is_nil(trial_end) ->
        # Removing annual discount eligibility temporally
        # do_check_eligibility(trial_end)
        %{is_eligible: false}

      _ ->
        %{is_eligible: false}
    end
  end

  @doc ~s"""
  Sync the subscriptions stored in the database with the ones in Stripe.
  If changes are found, the local subscriptions are updated with the latest data
  in Stripe.
  """
  def sync_stripe_subscriptions() do
    Logger.info("Start syncing subscriptions with Stripe.")

    __MODULE__
    |> Repo.all()
    |> Enum.each(&sync_subscription_with_stripe/1)
  end

  def sync_subscription_with_stripe(%__MODULE__{stripe_id: stripe_id} = db_subscription)
      when is_binary(stripe_id) do
    with {:ok, stripe_subscription} <- StripeApi.retrieve_subscription(stripe_id),
         plan_id <- fetch_plan_id(db_subscription, stripe_subscription) do
      update_local_subsciption(db_subscription, stripe_subscription, plan_id)
    end
  end

  def sync_subscription_with_stripe(_), do: :ok

  def sync_subscription_with_stripe(stripe_subscription, db_subscription) do
    plan_id = fetch_plan_id(db_subscription, stripe_subscription)
    update_local_subsciption(db_subscription, stripe_subscription, plan_id)
  end

  # Leave first active subscription and remove rest
  def remove_duplicate_subscriptions() do
    Logger.info("Start removing duplicate subscriptions.")

    __MODULE__.Stats.duplicate_sanbase_subscriptions()
    |> Enum.filter(fn subs ->
      subs |> List.first() |> elem(3) == :active
    end)
    |> Enum.each(fn [_ | rest] ->
      Enum.each(rest, fn {_, stripe_id, _, _, _} ->
        Logger.info("Delete duplicate subscription: #{stripe_id}")
        StripeApi.cancel_subscription_immediately(stripe_id)
      end)
    end)
  end

  @doc """
  List all active user subscriptions with plans and products.
  """
  def user_subscriptions(%User{id: user_id}) do
    __MODULE__
    |> Query.filter_user(user_id)
    |> Query.all_active_and_trialing_subscriptions()
    |> Query.join_plan_and_product()
    |> Query.order_by()
    |> Repo.all()
  end

  def user_subscriptions_plus_incomplete(%User{id: user_id}) do
    __MODULE__
    |> Query.filter_user(user_id)
    |> Query.all_active_and_trialing_incomplete_subscriptions()
    |> Query.join_plan_and_product()
    |> Query.order_by()
    |> Repo.all()
  end

  def user_subscription_names(user) do
    user_subscriptions(user)
    |> Enum.map(fn %{plan: %{name: plan_name, product: %{name: product_name}}} ->
      "#{product_name} / #{plan_name}"
    end)
  end

  @doc """
  List active subcriptions' product ids
  """
  def user_subscriptions_product_ids(%User{id: user_id}) do
    __MODULE__
    |> Query.filter_user(user_id)
    |> Query.all_active_and_trialing_subscriptions()
    |> Query.select_product_id()
    |> Query.order_by()
    |> Repo.all()
  end

  def all_user_subscriptions_for_product(user_id, product_id) do
    __MODULE__
    |> __MODULE__.Query.user_has_any_subscriptions_for_product(user_id, product_id)
    |> Repo.all()
  end

  def user_sanbase_plan(user_id) do
    case get_user_subscription(user_id, @product_sanbase) do
      {:ok, %__MODULE__{plan: %{name: name}}} when name in ["PRO", "PRO_PLUS", "MAX"] -> name
      _ -> nil
    end
  end

  def get_subscriptions_for_plan(plan_id) do
    __MODULE__
    |> Query.all_active_and_trialing_subscriptions()
    |> Query.filter_plan_id(plan_id)
    |> Query.order_by()
    |> Query.preload(@preload_fields)
    |> Repo.all()
  end

  def get_direct_sanbase_pro_user_ids() do
    __MODULE__
    |> Query.all_active_and_trialing_subscriptions()
    |> Query.filter_product_id(@product_sanbase)
    |> select([sub], sub.user_id)
    |> Sanbase.Repo.all()
  end

  @doc ~s"""
  The ids of the users with an active or trialing SanAPI plan that includes Sanbase.
  """
  def get_api_plans_with_sanbase_user_ids() do
    __MODULE__
    |> Query.all_active_and_trialing_subscriptions()
    |> join(:inner, [sub], p in assoc(sub, :plan))
    |> where([_sub, p], p.product_id == @product_api)
    |> select([sub, p], {sub.user_id, p.name})
    |> Sanbase.Repo.all()
    |> Enum.flat_map(fn {user_id, plan_name} ->
      if api_plan_includes_sanbase?(plan_name), do: [user_id], else: []
    end)
  end

  def trialing_sanbase_pro?(subscription) do
    subscription = Repo.preload(subscription, :plan)

    subscription.plan.product_id == @product_sanbase and subscription.status == :trialing and
      subscription.plan.name in ["PRO", "PRO_PLUS", "MAX"]
  end

  def active_sanbase_pro?(subscription) do
    subscription = Repo.preload(subscription, :plan)

    subscription.plan.product_id == @product_sanbase and subscription.status == :active and
      subscription.plan.name in ["PRO", "PRO_PLUS", "MAX"]
  end

  def user_has_sanbase_pro?(user_id) do
    case get_user_subscription(user_id, @product_sanbase) do
      {:ok, %__MODULE__{plan: %{name: name}}} when name in ["PRO", "PRO_PLUS", "MAX"] -> true
      _ -> false
    end
  end

  @doc ~s"""
  Whether the user has Sanbase PRO or higher, either from a Sanbase subscription or
  from a SanAPI plan that includes Sanbase (Business, Institutional, Enterprise).
  """
  def user_has_sanbase_pro_access?(user_id) do
    user_has_sanbase_pro?(user_id) or
      case get_user_subscription(user_id, @product_api) do
        {:ok, %__MODULE__{plan: %{name: name}}} -> api_plan_includes_sanbase?(name)
        _ -> false
      end
  end

  @doc ~s"""
  Whether the SanAPI plan includes Sanbase PRO or higher.
  """
  @spec api_plan_includes_sanbase?(String.t() | nil) :: boolean()
  def api_plan_includes_sanbase?(plan_name) when is_binary(plan_name) do
    plan_name in @api_plans_with_sanbase or
      String.starts_with?(plan_name, @api_plan_prefixes_with_sanbase)
  end

  def api_plan_includes_sanbase?(_plan_name), do: false

  @spec get_user_subscription(any, any) :: {:ok, %__MODULE__{} | nil}
  def get_user_subscription(user_id, product_id) do
    {:ok, current_subscription(user_id, product_id)}
  end

  @doc """
  Current subscription is the last active subscription for a product.
  """
  def current_subscription(%User{id: user_id}, product_id) do
    fetch_current_subscription(user_id, product_id)
  end

  def current_subscription(user_id, product_id) when is_integer(user_id) do
    fetch_current_subscription(user_id, product_id)
  end

  @doc """
  Same as `current_subscription/2` for the authenticated user of a request. The
  auth map built by `SanbaseWeb.Graphql.AuthPlug` already holds the user's current
  subscriptions, so no query is made. Without them, falls back to a query.
  """
  def current_subscription_from_auth(%{subscriptions_by_product: %{} = subscriptions}, product_id) do
    Map.get(subscriptions, product_id)
  end

  def current_subscription_from_auth(%{current_user: %User{} = user}, product_id) do
    current_subscription(user, product_id)
  end

  def current_subscription_plan(user_id, product_id) do
    current_subscription(user_id, product_id) |> plan_name()
  end

  def plan_name(nil), do: "FREE"
  def plan_name(%__MODULE__{plan: plan}), do: plan |> Plan.plan_name()

  # Private functions

  defp has_active_subscriptions(user, plan) do
    __MODULE__
    |> Query.all_active_subscriptions_for_plan(plan.id)
    |> Query.filter_user(user.id)
    |> Repo.all()
    |> Enum.empty?()
    |> case do
      false ->
        {
          :error,
          %__MODULE__.Error{
            message: "You are already subscribed to #{Plan.plan_full_name(plan)}"
          }
        }

      true ->
        :ok
    end
  end

  # Institutional and Enterprise belong to the new SanAPI offering and answer to its
  # commercial rules, not only to `has_active_subscriptions/2` above - that compares plan
  # ids and would sell one to a customer already on a bundle, leaving two live SanAPI
  # subscriptions billing. Every other plan behaves as before.
  defp ensure_plan_is_for_sale(user, %Plan{name: "INSTITUTIONAL" <> _}) do
    case Sanbase.Billing.Plan.Bundle.Lifecycle.ensure_can_subscribe_institutional(user) do
      :ok -> :ok
      {:error, message} -> {:error, %__MODULE__.Error{message: message}}
    end
  end

  # A withdrawn plan. Delisting it from `product_with_plans/0` is not enough: `subscribe`
  # takes a plan id and `is_private` gates nothing (§15 Q14), so `ENTERPRISE_BASIC` stayed
  # buyable by anyone who knew the id was 105 - the charge went through, then every
  # authenticated request raised `CaseClauseError` in `Plan.plan_name/1`.
  defp ensure_plan_is_for_sale(_user, %Plan{name: "RETIRED_" <> _}) do
    {:error, %__MODULE__.Error{message: "This plan is no longer available for purchase"}}
  end

  defp ensure_plan_is_for_sale(user, %Plan{name: "ENTERPRISE" <> _}) do
    case Sanbase.Billing.Plan.Bundle.Lifecycle.ensure_can_subscribe_enterprise(user) do
      :ok -> :ok
      {:error, message} -> {:error, %__MODULE__.Error{message: message}}
    end
  end

  defp ensure_plan_is_for_sale(_user, _plan), do: :ok

  # Add 80% off Sanbase Basic subscription for first month
  defp create_stripe_subscription(user, %Plan{id: plan_id} = plan, _)
       when plan_id == @sanbase_basic_plan_id do
    with {:ok, coupon} <- StripeApi.create_coupon(%{percent_off: 80, duration: "once"}) do
      subscription_defaults(user, plan)
      |> update_subscription_with_coupon(coupon)
      |> StripeApi.create_subscription()
    end
  end

  # When user doesn't provide coupon - check if he holds enough SAN
  defp create_stripe_subscription(user, plan, nil) do
    percent_off = san_holder_percent_off(user, plan)

    # recalc percent off if customer buys annual subscription and is within 30 days from trial start date
    # comment temporarily until we decide to bring the annual discounts back
    # percent_off = recalc_percent_off(user.id, plan.id) || percent_off

    subscription_defaults(user, plan)
    |> update_subscription_with_coupon(percent_off)
    |> case do
      {:ok, subscription} ->
        StripeApi.create_subscription(subscription)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # When user provided a coupon - use it
  defp create_stripe_subscription(user, plan, coupon) when not is_nil(coupon) do
    with {:ok, stripe_coupon} <- StripeApi.retrieve_coupon(coupon) do
      subscription_defaults(user, plan)
      |> update_subscription_with_coupon(stripe_coupon)
      |> StripeApi.create_subscription()
    end
  end

  defp subscription_defaults(user, %Plan{product_id: product_id} = plan)
       when product_id in [@product_sanbase, @product_api] do
    defaults = %{
      customer: user.stripe_customer_id,
      items: [%{plan: plan.stripe_id}],
      off_session: true
    }

    if trial_eligible?(user, plan) do
      trial_end_unix = Sanbase.Utils.DateTime.days_after(@trial_days) |> DateTime.to_unix()
      Map.put(defaults, :trial_end, trial_end_unix)
    else
      defaults
    end
  end

  defp subscription_defaults(user, plan) do
    %{
      customer: user.stripe_customer_id,
      items: [%{plan: plan.stripe_id}],
      off_session: true
    }
  end

  # Which plans are trialled at all is decided by `Billing.trial_plan?/1`, the same
  # check `update_subscription/2` uses to stop a trial moving to another plan.
  defp trial_eligible?(user, %Plan{product_id: product_id} = plan) do
    cond do
      not Billing.trial_plan?(plan) -> false
      product_id == @product_sanbase -> Billing.eligible_for_sanbase_trial?(user.id)
      product_id == @product_api -> Billing.eligible_for_api_trial?(user.id)
      true -> false
    end
  end

  defp update_subscription_with_coupon(subscription, %Stripe.Coupon{id: coupon_id}) do
    Map.put(subscription, :coupon, coupon_id)
  end

  defp update_subscription_with_coupon(subscription, percent_off) when is_integer(percent_off) do
    with {:ok, coupon} <-
           StripeApi.create_coupon(%{percent_off: percent_off, duration: "forever"}) do
      {:ok, Map.put(subscription, :coupon, coupon.id)}
    end
  end

  defp update_subscription_with_coupon(subscription, nil), do: {:ok, subscription}

  # The SAN holder discount is for Sanbase plans only. SanAPI plans are never
  # discounted for holding SAN, neither automatically nor with `@san_holder_coupon`.
  defp san_holder_percent_off(user, %Plan{product_id: @product_sanbase}) do
    user
    |> User.san_balance_or_zero()
    |> percent_discount()
  end

  defp san_holder_percent_off(_user, _plan), do: nil

  # A SAN holder who moves to another Sanbase plan gets the same discount as one
  # who subscribes to it. `StripeApi.upgrade_downgrade/3` adds it only when the
  # subscription has no discount yet.
  defp san_holder_coupon_on_plan_change(db_subscription, %Plan{product_id: @product_sanbase}) do
    %{user: user} = Repo.preload(db_subscription, :user)

    if User.san_balance_or_zero(user) >= 1000, do: @san_holder_coupon
  end

  defp san_holder_coupon_on_plan_change(_db_subscription, _plan), do: nil

  defp percent_discount(balance) when balance >= 1000, do: @percent_discount_1000_san
  defp percent_discount(_), do: nil

  # Dropped rather than refused, so a client that always sends the code for SAN
  # holders can still check out a SanAPI plan - just without the discount.
  defp maybe_validate_san_holder_coupon(_user, %Plan{product_id: product_id}, @san_holder_coupon)
       when product_id != @product_sanbase do
    {:ok, nil}
  end

  defp maybe_validate_san_holder_coupon(user, _plan, @san_holder_coupon) do
    if User.san_balance_or_zero(user) >= 1000 do
      {:ok, @san_holder_coupon}
    else
      {:error, "You need at least 1000 SAN tokens to use this discount code"}
    end
  end

  defp maybe_validate_san_holder_coupon(_user, _plan, coupon), do: {:ok, coupon}

  defp fetch_current_subscription(user_id, product_id) do
    __MODULE__
    |> Query.filter_user(user_id)
    |> Query.all_active_and_trialing_subscriptions()
    |> Query.last_subscription_for_product(product_id)
    |> Query.preload(plan: [:product])
    |> Repo.one()
  end

  defp default_preload(subscription, opts \\ []) do
    Repo.preload(subscription, @preload_fields, opts)
  end

  defp update_local_subsciption(db_subscription, stripe_subscription, plan_id) do
    args = %{
      current_period_end: DateTime.from_unix!(stripe_subscription.current_period_end),
      cancel_at_period_end: stripe_subscription.cancel_at_period_end,
      status: stripe_subscription.status,
      plan_id: plan_id,
      trial_end: format_trial_end(stripe_subscription.trial_end),
      inserted_at: DateTime.from_unix!(stripe_subscription.created) |> DateTime.to_naive()
    }

    update_subscription_db(db_subscription, args)
    |> add_payment_intent(stripe_subscription)
  end

  def add_payment_intent({:ok, db_subscription}, stripe_subscription) do
    case stripe_subscription.latest_invoice do
      %Stripe.Invoice{payment_intent: %Stripe.PaymentIntent{} = payment_intent} ->
        db_subscription = %{db_subscription | payment_intent: Map.from_struct(payment_intent)}
        {:ok, db_subscription}

      _ ->
        {:ok, db_subscription}
    end
  end

  def add_payment_intent(result, _), do: result

  defp fetch_plan_id(db_subscription, stripe_subscription) do
    # In order: a legacy single-item sub reports a Stripe Plan id, resolved locally; a
    # Price API sub reports `price` and no `plan`, whose legacy plan id resolves the same
    # way; anything unresolvable keeps the local plan_id. Bundle items only hit the last
    # two - their price ids live in `bundle_prices`, so the local BUNDLE marker is kept.
    case stripe_subscription.items.data do
      [%{plan: %{id: stripe_plan_id}} | _] when is_binary(stripe_plan_id) ->
        case Plan.by_stripe_id(stripe_plan_id) do
          %Plan{id: plan_id} -> plan_id
          nil -> db_subscription.plan_id
        end

      [%{price: %{id: stripe_price_id}} | _] when is_binary(stripe_price_id) ->
        case Plan.by_stripe_id(stripe_price_id) do
          %Plan{id: plan_id} -> plan_id
          nil -> db_subscription.plan_id
        end

      _ ->
        db_subscription.plan_id
    end
  end

  defp format_trial_end(nil), do: nil
  defp format_trial_end(trial_end), do: DateTime.from_unix!(trial_end)
end
