defmodule SanbaseWeb.Graphql.Resolvers.BillingResolver do
  alias Sanbase.Billing
  alias Sanbase.Billing.Subscription
  alias Sanbase.Billing.Plan
  alias Sanbase.Billing.UserPromoCode

  alias Sanbase.Accounts.User

  require Logger

  def products_with_plans(_root, _args, resolution) do
    # Institutional and Enterprise are listed once the offering is on sale (staff
    # see them earlier), the same gate `bundleCatalog` uses.
    visible? = Sanbase.Billing.Plan.SaleControls.bundle_plans_visible?(current_user(resolution))

    Plan.product_with_plans(include_new_offering: visible?)
  end

  def plan_api_call_limits(%Plan{} = plan, _args, _resolution) do
    {:ok, Plan.api_call_limits(plan)}
  end

  @doc ~s"""
  The `bundle` field of a subscription: its items and resolved entitlement, or
  `nil` for any subscription that is not a bundle.

  Reads only local rows - `subscription_items`, `bundle_prices` and the entitlement
  stored on the subscription - so it never calls Stripe. A customer holds at most
  one bundle subscription, so this is not a batching concern.
  """
  def bundle_subscription_details(%Subscription{} = subscription, _args, _resolution) do
    subscription = Sanbase.Repo.preload(subscription, :plan)

    case Plan.type(subscription.plan.name) do
      :bundle -> {:ok, Sanbase.Billing.Plan.Bundle.subscription_details(subscription)}
      _ -> {:ok, nil}
    end
  end

  def bundle_catalog(_root, %{interval: interval}, resolution) do
    user = current_user(resolution)

    if Sanbase.Billing.Plan.SaleControls.bundle_plans_visible?(user) do
      prices =
        interval
        |> to_string()
        |> Sanbase.Billing.Plan.Bundle.Price.sellable()
        # `interval` is a string column, and the field is a GraphQL enum. Absinthe
        # serializes an enum from its internal value, so handing it the string
        # raises rather than returning a catalog.
        |> Enum.map(&%{&1 | interval: interval})

      {:ok, prices}
    else
      {:error, "Bundle catalog is not available"}
    end
  end

  def ppp_settings(_root, _args, _resolution) do
    {:ok, %{is_eligible_for_ppp: false}}
  end

  def subscribe(_root, %{plan_id: plan_id} = args, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    payment_instrument = Map.take(args, [:card_token, :payment_method_id])
    coupon = Map.get(args, :coupon)

    with {_, %Plan{is_deprecated: false} = plan} <- {:plan?, Plan.by_id(plan_id)},
         :ok <- ensure_standard_subscribe_allowed(plan),
         true <- UserPromoCode.is_coupon_usable(coupon, plan),
         {:ok, subscription} <- route_subscription(current_user, plan, payment_instrument, coupon) do
      # If the coupon exists in the user_promo_codes table, times_redeemed
      # will be bumped by one. We don't check beforehand if the coupon exists and if it's valid,
      # as the Stripe API will take care of this.
      if coupon, do: UserPromoCode.use_coupon(coupon)

      {:ok, subscription}
    else
      result ->
        handle_subscription_error_result(
          result,
          "Subscription attempt failed",
          %{plan_id: plan_id}
        )
    end
  end

  def subscribe_bundle(_root, args, %{context: %{auth: %{current_user: current_user}}}) do
    opts = [
      packages: Map.fetch!(args, :packages),
      api_calls_addon: Map.get(args, :api_calls_addon),
      interval: to_string(Map.fetch!(args, :interval)),
      card_token: Map.get(args, :card_token),
      payment_method_id: Map.get(args, :payment_method_id),
      coupon: Map.get(args, :coupon)
    ]

    case Sanbase.Billing.Plan.Bundle.Lifecycle.subscribe(current_user, opts) do
      {:ok, subscription} ->
        if opts[:coupon], do: UserPromoCode.use_coupon(opts[:coupon])
        {:ok, subscription}

      result ->
        handle_subscription_error_result(result, "Bundle subscription attempt failed", %{})
    end
  end

  def add_bundle_item(_root, %{subscription_id: subscription_id, sku: sku}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Sanbase.Billing.Plan.Bundle.Lifecycle.add_item(current_user, subscription_id, sku) do
      {:ok, subscription} ->
        {:ok, subscription}

      result ->
        handle_subscription_error_result(result, "Add bundle item failed", %{
          user_id: current_user.id,
          subscription_id: subscription_id
        })
    end
  end

  def remove_bundle_item(_root, %{subscription_id: subscription_id, sku: sku}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Sanbase.Billing.Plan.Bundle.Lifecycle.remove_item(current_user, subscription_id, sku) do
      {:ok, subscription} ->
        {:ok, subscription}

      result ->
        handle_subscription_error_result(result, "Remove bundle item failed", %{
          user_id: current_user.id,
          subscription_id: subscription_id
        })
    end
  end

  def switch_bundle_interval(_root, %{subscription_id: subscription_id}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Sanbase.Billing.Plan.Bundle.Lifecycle.switch_interval(current_user, subscription_id) do
      {:ok, subscription} ->
        {:ok, subscription}

      result ->
        handle_subscription_error_result(result, "Switch bundle interval failed", %{
          user_id: current_user.id,
          subscription_id: subscription_id
        })
    end
  end

  def cancel_bundle_subscription(_root, %{subscription_id: subscription_id}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Sanbase.Billing.Plan.Bundle.Lifecycle.cancel(current_user, subscription_id) do
      {:ok, result} ->
        {:ok, result}

      result ->
        handle_subscription_error_result(result, "Cancel bundle subscription failed", %{
          user_id: current_user.id,
          subscription_id: subscription_id
        })
    end
  end

  def pay_now(_root, %{subscription_id: subscription_id}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Subscription.pay_now(current_user, subscription_id) do
      {:ok, subscription} ->
        {:ok, subscription}

      result ->
        handle_subscription_error_result(result, "Pay now failed", %{
          user_id: current_user.id,
          subscription_id: subscription_id
        })
    end
  end

  def route_subscription(current_user, plan, payment_instrument, coupon) do
    case payment_instrument do
      %{payment_method_id: payment_method_id} when is_binary(payment_method_id) ->
        Subscription.subscribe2(current_user, plan, payment_method_id, coupon)

      %{card_token: card_token} when is_binary(card_token) ->
        Billing.subscribe(current_user, plan, card_token, coupon)

      _ ->
        Billing.subscribe(current_user, plan, nil, coupon)
    end
  end

  def update_subscription(_root, %{subscription_id: subscription_id, plan_id: plan_id}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    user_id = current_user.id

    with {_, %Subscription{user_id: ^user_id} = subscription} <-
           {:subscription?, Subscription.by_id(subscription_id)},
         {_, %Subscription{cancel_at_period_end: false}} <-
           {:not_cancelled?, subscription},
         {_, %Plan{is_deprecated: false} = new_plan} <- {:plan?, Plan.by_id(plan_id)},
         :ok <- ensure_standard_subscribe_allowed(new_plan),
         :ok <- ensure_new_offering_for_sale(current_user, new_plan),
         :ok <- ensure_not_bundle_subscription(subscription),
         {:ok, subscription} <- Billing.update_subscription(subscription, new_plan) do
      {:ok, subscription}
    else
      result ->
        handle_subscription_error_result(
          result,
          "Upgrade/Downgrade failed",
          %{user_id: user_id, subscription_id: subscription_id, plan_id: plan_id}
        )
    end
  end

  def get_subscription_with_payment_intent(_root, %{subscription_id: subscription_id}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Billing.refresh_subscription_payment_intent(current_user, subscription_id) do
      {:ok, _} = ok ->
        ok

      result ->
        handle_subscription_error_result(
          result,
          "Fetching latest payment intent failed",
          %{user_id: current_user.id, subscription_id: subscription_id}
        )
    end
  end

  def cancel_subscription_at_period_end(_root, %{subscription_id: subscription_id}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    user_id = current_user.id

    with {_, %Subscription{user_id: ^user_id} = subscription} <-
           {:subscription?, Subscription.by_id(subscription_id)},
         {_, %Subscription{cancel_at_period_end: false}} <-
           {:not_cancelled?, subscription},
         {:ok, cancel_subscription_at_period_end} <-
           Billing.cancel_subscription_at_period_end(subscription) do
      {:ok, cancel_subscription_at_period_end}
    else
      result ->
        handle_subscription_error_result(
          result,
          "Canceling subscription failed",
          %{user_id: user_id, subscription_id: subscription_id}
        )
    end
  end

  def renew_cancelled_subscription(_root, %{subscription_id: subscription_id}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    user_id = current_user.id

    with {_, %Subscription{user_id: ^user_id} = subscription} <-
           {:subscription?, Subscription.by_id(subscription_id)},
         {_, %Subscription{cancel_at_period_end: true}} <- {:cancelled?, subscription},
         {:ok, subscription} <- Billing.renew_cancelled_subscription(subscription) do
      {:ok, subscription}
    else
      result ->
        handle_subscription_error_result(
          result,
          "Renewing subscription failed",
          %{user_id: user_id, subscription_id: subscription_id}
        )
    end
  end

  def payments(_root, _args, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Billing.list_payments(current_user) do
      {:ok, payments} ->
        {:ok, payments}

      {:error, reason} ->
        log_error("Listing payments failed", reason)
        {:error, Subscription.generic_error_message()}
    end
  end

  def get_coupon(_root, %{coupon: coupon}, %{
        context: %{remote_ip: remote_ip, auth: %{current_user: current_user}}
      }) do
    remote_ip = Sanbase.Utils.IP.ip_tuple_to_string(remote_ip)

    with :ok <- Sanbase.Accounts.CouponAttempt.check_attempt_limit(current_user, remote_ip),
         {:ok, _} <- Sanbase.Accounts.CouponAttempt.create(current_user, remote_ip),
         {:ok, coupon_data} <- Billing.retrieve_coupon(coupon) do
      {:ok, coupon_data}
    else
      {:error, :too_many_attempts} ->
        {:error, "Too many coupon attempts. Please try again later."}

      {:error, %Stripe.Error{message: message, extra: %{card_code: :resource_missing}} = reason} ->
        Logger.error("Error checking coupon. Reason: #{inspect(reason)}")
        report_missing_coupon(coupon)
        {:error, message}

      {:error, %Stripe.Error{message: message} = reason} ->
        log_error("Error checking coupon", reason)
        {:error, message}
    end
  end

  def upcoming_invoice(_root, %{subscription_id: subscription_id}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Billing.upcoming_invoice(current_user, subscription_id) do
      {:ok, invoice} ->
        {:ok, invoice}

      {:error, %Stripe.Error{message: message} = reason} ->
        log_error("Error fetching upcoming invoice", reason)
        {:error, message}

      _ ->
        {:error, "Can't fetch upcoming invoice for the provided subscription"}
    end
  end

  def fetch_default_payment_instrument(_root, _args, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Billing.default_payment_instrument(current_user) do
      {:ok, card} ->
        {:ok, card}

      {:error, :no_default_payment_instrument} ->
        {:error, "Customer has no default payment instrument"}

      {:error, %Stripe.Error{message: message} = reason} ->
        log_error("Error fetching default payment instrument", reason)
        {:error, message}

      _ ->
        {:error, "Can't fetch the default payment instrument"}
    end
  end

  def obtain_sanr_nft_subscription(_root, _args, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    has_active_subscription? =
      if Subscription.user_has_active_sanbase_subscriptions?(current_user.id) do
        {:error, "The user already has an active Sanbase subscription"}
      else
        false
      end

    addresses = Sanbase.Accounts.EthAccount.all_by_user(current_user.id) |> Enum.map(& &1.address)

    has_accounts_linked? =
      if [] == addresses do
        {:error, "The user does not have any blockchain addresses connected"}
      else
        true
      end

    token_data = Sanbase.SmartContracts.SanrNFT.get_latest_valid_nft_token(addresses)

    has_sanr_nft_token? =
      case token_data do
        {:ok, _} ->
          true

        {:error, _} ->
          {:error,
           "The user is not eligible for the SanR NFT subscription. None of user addresses has a valid SanR NFT token."}
      end

    with false <- has_active_subscription?,
         true <- has_accounts_linked?,
         true <- has_sanr_nft_token? do
      {:ok, %{end_date: end_date}} = token_data

      Subscription.NFTSubscription.create_nft_subscription(
        current_user.id,
        :sanr_points_nft,
        end_date
      )
    end
  end

  def check_sanr_nft_subscription_eligibility(_root, _args, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    addresses = Sanbase.Accounts.EthAccount.all_by_user(current_user.id) |> Enum.map(& &1.address)

    case Sanbase.SmartContracts.SanrNFT.get_latest_valid_nft_token(addresses) do
      {:ok, _} -> {:ok, true}
      {:error, _} -> {:ok, false}
    end
  end

  def update_default_payment_instrument(_root, %{card_token: card_token}, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Billing.update_default_payment_instrument(current_user, card_token) do
      {:ok, true} ->
        {:ok, true}

      {:error, %Stripe.Error{message: message} = reason} ->
        log_error("Update customer card: user=#{inspect(current_user)}", reason)
        {:error, message}

      _ ->
        {:error, "Can't update the default payment instrument"}
    end
  end

  def delete_default_payment_instrument(_root, _args, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Billing.delete_default_payment_instrument(current_user) do
      {:ok, true} ->
        {:ok, true}

      {:error, %Stripe.Error{message: message} = reason} ->
        log_error("Delete customer card: user=#{inspect(current_user)}", reason)
        {:error, message}

      _ ->
        {:error, "Can't delete the default payment instrument"}
    end
  end

  def create_stripe_setup_intent(_root, _args, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    case Billing.create_setup_intent(current_user) do
      {:ok, payload} ->
        {:ok, payload}

      {:error, %Stripe.Error{message: message} = reason} ->
        log_error("Create setup intent: user=#{inspect(current_user)}", reason)
        {:error, message}

      _ ->
        {:error, "Can't create setup intent"}
    end
  end

  def subscriptions(%User{} = user, _args, _resolution) do
    {:ok, Subscription.user_subscriptions_plus_incomplete(user)}
  end

  def public_user_subscriptions(%User{} = user, _args, _resolution) do
    subscriptions = Subscription.user_subscriptions_plus_incomplete(user)

    public_subscriptions =
      Enum.map(subscriptions, fn sub ->
        %{
          plan_name: Plan.plan_name(sub.plan),
          product_name: sub.plan.product.code
        }
      end)

    {:ok, public_subscriptions}
  end

  def eligible_for_sanbase_trial?(%User{} = user, _args, _resolution) do
    {:ok, Billing.eligible_for_sanbase_trial?(user.id)}
  end

  def eligible_for_api_trial?(%User{} = user, _args, _resolution) do
    {:ok, Billing.eligible_for_api_trial?(user.id)}
  end

  def san_credit_balance(%User{} = user, _args, _resolution) do
    {:ok, Billing.san_credit_balance(user)}
  end

  def check_annual_discount_eligibility(_root, _args, %{
        context: %{auth: %{current_user: current_user}}
      }) do
    {:ok, Subscription.annual_discount_eligibility(current_user.id)}
  end

  # private functions
  defp handle_subscription_error_result(result, log_message, params) do
    case result do
      {:error, %Stripe.Error{message: message} = reason} ->
        log_error(log_message, reason)
        {:error, message}

      {:error, %Subscription.Error{message: message}} ->
        log_error(log_message, message)
        {:error, message}

      {:plan?, _} ->
        reason = "Cannot find plan with id #{params.plan_id}"
        log_error(log_message, reason)
        {:error, reason}

      {:subscription?, _} ->
        reason =
          "Cannot find subscription with id #{params.subscription_id} for user with id #{params.user_id}. Either this subscription doesn not exist or it does not belong to the user."

        log_error(log_message, reason)
        {:error, reason}

      {:not_cancelled?,
       %Subscription{cancel_at_period_end: true, current_period_end: current_period_end}} ->
        reason =
          "Subscription is scheduled for cancellation at the end of the paid period: #{current_period_end}"

        log_error(log_message, reason)
        {:error, reason}

      {:cancelled?, %Subscription{cancel_at_period_end: false}} ->
        reason = "Subscription is not scheduled for cancellation so it cannot be renewed"

        log_error(log_message, reason)
        {:error, reason}

      {:end_period_reached_error, reason} ->
        log_error(log_message, reason)
        {:error, reason}

      {:error, reason} when is_binary(reason) ->
        log_error(log_message, reason)
        {:error, reason}

      {:error, %Ecto.Changeset{} = changeset} ->
        # Logged in full, reported generically. Changeset errors name database
        # fields and validation internals, which is of no use to the caller and
        # not ours to publish.
        log_error(log_message, inspect(changeset.errors))
        report_unexpected_error(log_message, "changeset", inspect(changeset.errors))
        {:error, Subscription.generic_error_message()}

      {:error, reason} ->
        log_error(log_message, reason)
        report_unexpected_error(log_message, "unexpected", inspect(reason))
        {:error, Subscription.generic_error_message()}
    end
  end

  defp current_user(%{context: %{auth: %{current_user: user}}}), do: user
  defp current_user(_), do: nil

  # Bundle marker plans and custom plans are rejected here. `is_private` deliberately
  # is not enforced: on production the current Sanbase tiers (`PRO`, `PRO_PLUS`,
  # `MAX`) and `FREE` are all `is_private = true` and are bought through this
  # mutation every day, whatever the field's name suggests. Turning it into a
  # gate would stop those purchases.
  #
  # Custom plans (`CUSTOM` and `CUSTOM_*`) are never self-serve: they are set up by
  # staff in Stripe and reach us through the webhook. The legacy `CUSTOM` plans cost
  # $0 and give more access than Business Max, so subscribing to one, or switching an
  # existing subscription onto one, handed out top-tier access for free.
  defp ensure_standard_subscribe_allowed(%Plan{} = plan) do
    cond do
      Plan.type(plan.name) == :bundle ->
        {:error, "Bundle plans must be purchased via subscribeBundle"}

      custom_plan?(plan) ->
        {:error, "Custom plans cannot be subscribed to directly. Please contact Santiment."}

      true ->
        :ok
    end
  end

  defp custom_plan?(%Plan{name: "CUSTOM"}), do: true
  defp custom_plan?(%Plan{} = plan), do: Plan.type(plan.name) == :custom

  # `updateSubscription` is a second route onto a plan, and it needs the sale switch
  # as much as `subscribe` does. Without this, any customer holding a legacy SanAPI
  # subscription could move themselves onto Institutional or Enterprise while the
  # offering is still deactivated - `is_private` is not a purchase gate anywhere in
  # the codebase (§15 Q14), so nothing else would stop them.
  #
  # Only the switch is checked, not the one-live-subscription rule: this path
  # replaces the subscription it is called on, so it cannot create a second one.
  defp ensure_new_offering_for_sale(%User{} = user, %Plan{name: "INSTITUTIONAL" <> _}) do
    Sanbase.Billing.Plan.Bundle.Lifecycle.ensure_institutional_for_sale(user)
  end

  defp ensure_new_offering_for_sale(%User{} = user, %Plan{name: "ENTERPRISE" <> _}) do
    Sanbase.Billing.Plan.Bundle.Lifecycle.ensure_enterprise_for_sale(user)
  end

  defp ensure_new_offering_for_sale(_user, _plan), do: :ok

  defp ensure_not_bundle_subscription(%Subscription{} = subscription) do
    subscription = Sanbase.Repo.preload(subscription, :plan)

    if subscription.plan && Plan.type(subscription.plan.name) == :bundle do
      {:error, "Bundle subscriptions cannot use upgrade/downgrade; use bundle item mutations"}
    else
      :ok
    end
  end

  defp log_error(log_message, reason) do
    Logger.error("#{log_message}. Reason: #{inspect(reason)}")
    maybe_report_stripe_error(log_message, reason)
  end

  # Card declines and network failures are not ours to fix. Other Stripe errors
  # mean a wrong request, key or permission, or a Stripe outage.
  @expected_stripe_error_codes [:card_error, :rate_limit_error]
  # Stripe answers so when a canceled subscription has no next invoice
  @expected_stripe_card_codes [:invoice_upcoming_none]

  defp maybe_report_stripe_error(log_message, %Stripe.Error{source: :stripe} = error) do
    card_code = Map.get(error.extra || %{}, :card_code)

    if error.code not in @expected_stripe_error_codes and
         card_code not in @expected_stripe_card_codes do
      operation = operation_name(log_message)

      Sentry.capture_message("Stripe call failed: #{operation}",
        level: :error,
        fingerprint: ["billing_stripe_error", operation, to_string(error.code)],
        tags: %{stripe_error_code: to_string(error.code), stripe_request_id: error.request_id},
        extra: %{message: error.message, card_code: card_code && to_string(card_code)}
      )
    end

    :ok
  end

  defp maybe_report_stripe_error(_log_message, _reason), do: :ok

  defp report_unexpected_error(log_message, kind, reason) do
    operation = operation_name(log_message)

    Sentry.capture_message("Subscription mutation failed unexpectedly: #{operation}",
      level: :error,
      fingerprint: ["billing_mutation_error", operation, kind],
      extra: %{reason: String.slice(reason, 0, 1000)}
    )
  end

  # Some log messages carry the user after a colon: keep only the operation
  defp operation_name(log_message) do
    log_message |> String.split(":", parts: 2) |> hd() |> String.trim()
  end

  # One issue for all missing codes. The `coupon` tag shows which codes were tried
  # and how often, such as a campaign code that was never created in Stripe.
  defp report_missing_coupon(coupon) do
    Sentry.capture_message("Coupon code not found in Stripe",
      level: :warning,
      fingerprint: ["stripe_coupon_missing"],
      tags: %{coupon: coupon |> to_string() |> String.upcase() |> String.slice(0, 40)}
    )
  end
end
