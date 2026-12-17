defmodule Sanbase.StripeApi do
  @moduledoc """
  Module wrapping communication with Stripe.
  """

  alias Sanbase.Billing
  alias Sanbase.Billing.{Product, Plan}
  alias Sanbase.Accounts.User

  @type subscription_item :: %{plan: String.t()}
  @type subscription :: %{
          optional(:coupon) => String.t(),
          customer: String.t(),
          items: list(subscription_item)
        }

  def create_product(%Product{name: name}) do
    Stripe.Product.create(%{name: name, type: "service"})
  end

  def create_plan(%Plan{
        name: name,
        currency: currency,
        amount: amount,
        interval: interval,
        product: %Product{stripe_id: product_stripe_id}
      }) do
    Stripe.Plan.create(%{
      nickname: name,
      currency: currency,
      amount: amount,
      interval: interval,
      product: product_stripe_id
    })
  end

  @doc ~s"""
  The amount a Stripe Plan actually charges, in cents.

  Used to confirm that a local `plans` row and the Stripe Plan it points at agree on
  price before treating a price change as already done - the local amount alone cannot
  tell a completed switch from a row that was seeded at the new figure.
  """
  @spec plan_amount(String.t()) :: {:ok, non_neg_integer() | nil} | {:error, term()}
  def plan_amount(stripe_plan_id) when is_binary(stripe_plan_id) do
    case Stripe.Plan.retrieve(stripe_plan_id) do
      {:ok, %{amount: amount}} -> {:ok, amount}
      {:error, error} -> {:error, error}
    end
  end

  @doc ~s"""
  Create a Stripe Product for a bundle catalog SKU (package or API-call add-on).

  Metadata `sanbase_sku` lets `find_bundle_product/1` reuse the product on re-sync.
  """
  @spec create_bundle_product(String.t(), map()) ::
          {:ok, Stripe.Product.t()} | {:error, Stripe.Error.t()} | {:error, term()}
  def create_bundle_product(name, metadata \\ %{}) when is_binary(name) and is_map(metadata) do
    Stripe.Product.create(%{name: name, type: "service", metadata: metadata})
  end

  @doc ~s"""
  Find an existing Stripe Product for a bundle SKU via metadata search.
  Returns `{:ok, nil}` when none exists yet.
  """
  @spec find_bundle_product(String.t()) ::
          {:ok, Stripe.Product.t() | nil} | {:error, Stripe.Error.t()} | {:error, term()}
  def find_bundle_product(sku) when is_binary(sku) do
    query = "metadata['sanbase_sku']:'#{sku}'"

    case Stripe.Product.search(%{query: query, limit: 1}) do
      {:ok, %{data: [product | _]}} -> {:ok, product}
      {:ok, %{data: []}} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  @doc ~s"""
  Create a recurring Stripe Price under a bundle Product.

  Expects `%{nickname, currency, unit_amount, interval, product}` and optional
  `:metadata`. Currency should be lowercase (`"usd"`).
  """
  @spec create_bundle_price(map()) ::
          {:ok, Stripe.Price.t()} | {:error, Stripe.Error.t()} | {:error, term()}
  def create_bundle_price(
        %{
          nickname: nickname,
          currency: currency,
          unit_amount: unit_amount,
          interval: interval,
          product: product
        } = attrs
      )
      when is_binary(nickname) and is_binary(currency) and is_integer(unit_amount) and
             interval in ["month", "year"] and is_binary(product) do
    params = %{
      nickname: nickname,
      currency: currency,
      unit_amount: unit_amount,
      recurring: %{interval: interval},
      product: product,
      metadata: Map.get(attrs, :metadata, %{})
    }

    Stripe.Price.create(params)
  end

  @spec create_customer_with_card(%User{}, nil | String.t()) ::
          {:ok, Stripe.Customer.t()} | {:error, Stripe.Error.t()}
  def create_customer_with_card(%User{} = user, nil) do
    Stripe.Customer.create(%{
      description: user.username,
      email: user.email
    })
  end

  def create_customer_with_card(%User{} = user, card_token) do
    Stripe.Customer.create(%{
      description: user.username,
      email: user.email,
      source: card_token
    })
  end

  @spec update_customer_card(%User{stripe_customer_id: binary()}, String.t()) ::
          {:ok, Stripe.Customer.t()} | {:error, Stripe.Error.t()}
  def update_customer_card(%User{stripe_customer_id: stripe_customer_id}, card_token)
      when is_binary(stripe_customer_id) do
    Stripe.Customer.update(stripe_customer_id, %{source: card_token})
  end

  @spec update_customer(String.t(), map()) ::
          {:ok, Stripe.Customer.t()} | {:error, Stripe.Error.t()}
  def update_customer(stripe_customer_id, params) when is_binary(stripe_customer_id) do
    Stripe.Customer.update(stripe_customer_id, params)
  end

  def fetch_stripe_customer(%User{stripe_customer_id: stripe_customer_id})
      when is_binary(stripe_customer_id) do
    Stripe.Customer.retrieve(stripe_customer_id, expand: ["default_source"])
  end

  def fetch_stripe_customer(_), do: {:error, "Customer has no default card"}

  def delete_default_card(%User{stripe_customer_id: stripe_customer_id})
      when is_binary(stripe_customer_id) do
    with {:ok, customer} <- Stripe.Customer.retrieve(stripe_customer_id),
         {:ok, _} <- delete_card(customer) do
      :ok
    end
  end

  def delete_default_card(_), do: {:error, "Customer has no default card"}

  # This function is used to delete the default card of a customer
  # First try to delete default_source, if it fails, try to delete default_payment_method
  # Old customers have default_source, new customers have default_payment_method - that is due to changes in the way payments are handled.
  def delete_card(customer) do
    cond do
      is_binary(customer.default_source) ->
        Stripe.Card.delete(customer.id, customer.default_source)

      is_binary(customer.invoice_settings.default_payment_method) ->
        Stripe.PaymentMethod.detach(customer.invoice_settings.default_payment_method)

      true ->
        {:error, "Customer has no default card"}
    end
  end

  @customers_url "https://api.stripe.com/v1/customers"

  @doc ~s"""
  Permanently delete a customer. Stripe cancels their subscriptions immediately and
  removes their cards. The invoices and payments stay in Stripe.

  Deleting an already deleted customer is a success. A customer Stripe has never seen
  is an error: it means the request went to the wrong Stripe account.

  Made with Req because stripity_stripe drops the `deleted` flag of a customer.
  """
  @spec delete_customer_by_id(String.t()) :: :ok | {:error, String.t()}
  def delete_customer_by_id(stripe_customer_id) when is_binary(stripe_customer_id) do
    url = @customers_url <> "/" <> stripe_customer_id

    case customer_request(method: :delete, url: url) do
      {:ok, %{"deleted" => true}} ->
        :ok

      {:ok, _} ->
        {:error, "Stripe did not confirm that #{stripe_customer_id} is deleted"}

      {:error, {404, _} = not_found} ->
        case customer_request(method: :get, url: url) do
          {:ok, %{"deleted" => true}} -> :ok
          _ -> {:error, customer_error(not_found)}
        end

      {:error, error} ->
        {:error, customer_error(error)}
    end
  end

  @doc "The ids of the not deleted customers that have exactly this email."
  @spec customer_ids_by_email(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def customer_ids_by_email(email) when is_binary(email),
    do: customer_ids_by_email(email, nil, [])

  # Stripe returns at most 100 customers per page
  defp customer_ids_by_email(email, starting_after, acc) do
    params =
      [email: email, limit: 100] ++
        if(starting_after, do: [starting_after: starting_after], else: [])

    case customer_request(method: :get, url: @customers_url, params: params) do
      {:ok, %{"data" => [_ | _] = customers, "has_more" => true}} ->
        ids = Enum.map(customers, & &1["id"])
        customer_ids_by_email(email, List.last(ids), acc ++ ids)

      {:ok, %{"data" => customers}} ->
        {:ok, acc ++ Enum.map(customers, & &1["id"])}

      {:ok, _} ->
        {:error, "Unexpected response from Stripe"}

      {:error, error} ->
        {:error, customer_error(error)}
    end
  end

  defp customer_request(opts) do
    opts =
      opts ++
        [
          auth: {:bearer, Sanbase.StripeConfig.api_key()},
          headers: [{"stripe-version", "2022-11-15"}],
          receive_timeout: 30_000,
          retry: false
        ] ++ req_options()

    case Req.request(opts) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {status, body}}
      {:error, exception} -> {:error, exception}
    end
  end

  # Not the whole message: Stripe can repeat the request parameters in it.
  defp customer_error({status, %{"error" => %{} = error}}),
    do: "Stripe responded with HTTP #{status} #{error["code"] || error["type"]}"

  defp customer_error({status, _body}), do: "Stripe responded with HTTP #{status}"

  defp customer_error(exception),
    do: "Could not reach Stripe: #{Exception.message(exception)}"

  def retrieve_payment_method(payment_method_id) do
    Stripe.PaymentMethod.retrieve(payment_method_id)
  end

  def retrieve_customer(%User{stripe_customer_id: stripe_customer_id}) do
    Stripe.Customer.retrieve(stripe_customer_id)
  end

  @doc ~s"""
  Whether the user's Stripe customer has a card Stripe charges by default: a default
  payment method (set by `attach_payment_method_to_customer/2`) or a legacy default
  source (set from a card token).
  """
  @spec customer_has_payment_method?(%User{}) :: {:ok, boolean()} | {:error, Stripe.Error.t()}
  def customer_has_payment_method?(%User{stripe_customer_id: nil}), do: {:ok, false}

  def customer_has_payment_method?(%User{stripe_customer_id: stripe_customer_id}) do
    with {:ok, %Stripe.Customer{} = customer} <- Stripe.Customer.retrieve(stripe_customer_id) do
      default_payment_method =
        case customer.invoice_settings do
          %{default_payment_method: payment_method} -> payment_method
          _ -> nil
        end

      {:ok, not is_nil(default_payment_method) or not is_nil(customer.default_source)}
    end
  end

  def attach_payment_method_to_customer(user, payment_method_id) do
    with {:ok, user} <- Billing.create_or_update_stripe_customer(user),
         {:ok, pm} <-
           Stripe.PaymentMethod.attach(payment_method_id, %{customer: user.stripe_customer_id}),
         {:ok, _} <-
           update_customer(user.stripe_customer_id, %{
             invoice_settings: %{default_payment_method: pm.id}
           }) do
      remove_duplicate_payment_methods(pm.id, user.stripe_customer_id)

      {:ok, user}
    end
  end

  @doc """
  Remove duplicate payment methods with the same fingerprint.
  """
  @spec remove_duplicate_payment_methods(String.t(), String.t()) :: :ok | any()
  def remove_duplicate_payment_methods(payment_method_id, customer_id) do
    with {:ok, payment_method} <- Stripe.PaymentMethod.retrieve(payment_method_id),
         {:ok, %Stripe.List{data: payment_methods}} <-
           Stripe.PaymentMethod.list(customer: customer_id),
         fingerprint <- payment_method.card.fingerprint do
      payment_methods
      |> Enum.filter(fn pm ->
        pm.card.fingerprint == fingerprint && pm.id != payment_method_id
      end)
      |> Enum.each(fn pm ->
        Stripe.PaymentMethod.detach(pm.id)
      end)
    end
  end

  # Detach payment method if it exists
  def maybe_detach_payment_method(stripe_customer_id) do
    with {:ok, customer} <- Stripe.Customer.retrieve(stripe_customer_id),
         default_payment_method when is_binary(default_payment_method) <-
           customer.invoice_settings.default_payment_method,
         {:ok, %Stripe.PaymentMethod{}} <- Stripe.PaymentMethod.detach(default_payment_method) do
      :ok
    end
  end

  # Stripe docs: https://stripe.com/docs/payments/setupintents/lifecycle
  # Stripe API: https://stripe.com/docs/api/setup_intents
  def create_setup_intent(%User{} = user) do
    case Billing.create_or_update_stripe_customer(user) do
      {:ok, user} ->
        Stripe.SetupIntent.create(%{
          customer: user.stripe_customer_id,
          usage: "off_session",
          automatic_payment_methods: %{
            enabled: true
          }
        })

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec create_subscription(subscription) ::
          {:ok, %Stripe.Subscription{}} | {:error, %Stripe.Error{}}
  def create_subscription(%{customer: _customer, items: _items} = subscription) do
    Stripe.Subscription.create(subscription, expand: ["latest_invoice.payment_intent"])
  end

  def update_subscription(stripe_id, params) do
    Stripe.Subscription.update(stripe_id, params, expand: ["latest_invoice.payment_intent"])
  end

  def cancel_subscription_at_period_end(stripe_id) do
    stripe_id
    |> update_subscription(%{cancel_at_period_end: true})
  end

  def cancel_subscription_immediately(stripe_id, params \\ %{})

  def cancel_subscription_immediately(stripe_id, params) when is_map(params) do
    Stripe.Subscription.cancel(stripe_id, params)
  end

  @doc ~s"""
  Cancel a Stripe subscription immediately and prorate unused time.
  """
  def cancel_subscription_with_proration(stripe_id) when is_binary(stripe_id) do
    cancel_subscription_immediately(stripe_id, %{prorate: true})
  end

  def retrieve_subscription(stripe_id) do
    Stripe.Subscription.retrieve(stripe_id, expand: ["latest_invoice.payment_intent"])
  end

  def list_subscriptions(params, kw_list \\ []) do
    Stripe.Subscription.list(params, kw_list)
  end

  @doc ~s"""
  Create a multi-item Stripe subscription using Price API ids (`price_…`).
  """
  @spec create_bundle_subscription(map()) ::
          {:ok, Stripe.Subscription.t()} | {:error, Stripe.Error.t()} | {:error, term()}
  def create_bundle_subscription(%{customer: customer, items: items} = params)
      when is_binary(customer) and is_list(items) and items != [] do
    Stripe.Subscription.create(params, expand: ["latest_invoice.payment_intent"])
  end

  @doc ~s"""
  Add a Price-based item to an existing Stripe subscription with proration.
  """
  def create_subscription_item(subscription_stripe_id, price_id, opts \\ [])
      when is_binary(subscription_stripe_id) and is_binary(price_id) do
    params = %{
      subscription: subscription_stripe_id,
      price: price_id,
      quantity: Keyword.get(opts, :quantity, 1),
      proration_behavior: Keyword.get(opts, :proration_behavior, "create_prorations")
    }

    Stripe.SubscriptionItem.create(params)
  end

  def delete_subscription_item(stripe_item_id, opts \\ []) when is_binary(stripe_item_id) do
    params = %{
      proration_behavior: Keyword.get(opts, :proration_behavior, "create_prorations")
    }

    Stripe.SubscriptionItem.delete(stripe_item_id, params)
  end

  @doc ~s"""
  Move a subscription to another plan.

  Options:
    * `:coupon` - a coupon to add, for example the SAN holder discount. It is
      added only when the subscription has no discount yet, so an existing
      discount is never replaced.
  """
  def upgrade_downgrade(db_subscription, plan, opts \\ []) do
    with :ok <- check_not_bundle(db_subscription),
         # One fetch gives both the item to move and the current discount
         {:ok, current} <- retrieve_subscription(db_subscription.stripe_id),
         params = %{items: [%{id: first_item_id(current), plan: plan.stripe_id}]},
         params = maybe_remove_coupon(params, db_subscription, current),
         params = maybe_add_coupon(params, current, Keyword.get(opts, :coupon)),
         {:ok, stripe_subscription} <- update_subscription(db_subscription.stripe_id, params) do
      {:ok, stripe_subscription}
    end
  end

  defp check_not_bundle(db_subscription) do
    db_subscription = Sanbase.Repo.preload(db_subscription, :plan)

    if match?(%Plan{name: name} when is_binary(name), db_subscription.plan) and
         Plan.type(db_subscription.plan.name) == :bundle do
      {:error, "Bundle subscriptions cannot use upgrade/downgrade; use bundle item mutations"}
    else
      :ok
    end
  end

  defp first_item_id(%{items: %{data: [item | _]}}), do: item.id

  def create_coupon(%{percent_off: percent_off, duration: duration}) do
    Stripe.Coupon.create(%{percent_off: percent_off, duration: duration})
  end

  def create_promo_coupon(promo_args) do
    Stripe.Coupon.create(promo_args)
  end

  def retrieve_coupon(coupon_id) do
    Stripe.Coupon.retrieve(coupon_id)
  end

  def list_payments(%User{stripe_customer_id: stripe_customer_id})
      when is_binary(stripe_customer_id) do
    Stripe.Charge.list(%{customer: stripe_customer_id})
  end

  def list_payments(_) do
    {:ok, []}
  end

  # Stripe refuses the upcoming invoice API for subscriptions in the flexible
  # billing mode. Those are previewed with the create preview API instead.
  def upcoming_invoice(stripe_id) do
    case Stripe.Invoice.upcoming(%{subscription: stripe_id}) do
      {:error, %Stripe.Error{message: message} = error} ->
        if is_binary(message) and String.contains?(message, "billing_mode = flexible"),
          do: preview_invoice(stripe_id),
          else: {:error, error}

      result ->
        result
    end
  end

  # stripity_stripe has no create preview function, so this request is made
  # with Req, on an API version that has the endpoint.
  @preview_invoice_api_version "2025-11-17.clover"

  defp preview_invoice(stripe_id) do
    opts =
      [
        url: "https://api.stripe.com/v1/invoices/create_preview",
        auth: {:bearer, Sanbase.StripeConfig.api_key()},
        headers: [{"stripe-version", @preview_invoice_api_version}],
        form: [subscription: stripe_id]
      ] ++ req_options()

    case Req.post(opts) do
      {:ok, %Req.Response{status: 200, body: %{"object" => "invoice"} = body}} ->
        {:ok, Stripe.Converter.convert_result(body)}

      {:ok, %Req.Response{status: status, body: body} = response} when status in 400..599 ->
        error_data = if is_map(body), do: body["error"]
        request_id = response |> Req.Response.get_header("request-id") |> List.first()
        {:error, Stripe.Error.from_stripe_error(status, error_data, request_id)}

      {:ok, %Req.Response{status: status}} ->
        {:error,
         %Stripe.Error{
           source: :stripe,
           code: :api_error,
           message: "Unexpected response from the create preview API (HTTP #{status})"
         }}

      {:error, exception} ->
        {:error,
         %Stripe.Error{
           source: :network,
           code: :network_error,
           message: Exception.message(exception)
         }}
    end
  end

  defp req_options do
    Application.get_env(:sanbase, __MODULE__, []) |> Keyword.get(:req_options, [])
  end

  def list_invoices(params, kw_list \\ []) do
    Stripe.Invoice.list(params, kw_list)
  end

  def list_invoice_line_items(invoice_id, params \\ %{}) do
    Stripe.LineItem.list(invoice_id, params)
  end

  def retrieve_invoice(invoice_id) when is_binary(invoice_id) do
    Stripe.Invoice.retrieve(invoice_id)
  end

  def list_charges(params, kw_list \\ []) do
    Stripe.Charge.list(params, kw_list)
  end

  def list_customer_balance_transactions(customer_id, params \\ %{}) do
    Stripe.CustomerBalanceTransaction.list(customer_id, params)
  end

  def add_credit(customer_id, amount, trx_id) do
    Stripe.CustomerBalanceTransaction.create(customer_id, %{
      amount: amount,
      currency: "USD",
      description: "https://etherscan.io/tx/#{trx_id}"
    })
  end

  # Helpers

  # Remove coupon for free basic API subscription
  defp maybe_remove_coupon(params, db_subscription, stripe_subscription) do
    percent_off =
      get_in(stripe_subscription, [
        Access.key(:discount),
        Access.key(:coupon),
        Access.key(:percent_off)
      ])

    is_basic_plan? =
      db_subscription.plan_id in Sanbase.Billing.Subscription.ProPlus.basic_api_plans()

    if is_basic_plan? and percent_off == 100.0 do
      Map.put(params, :coupon, nil)
    else
      params
    end
  end

  defp maybe_add_coupon(params, _stripe_subscription, nil), do: params

  defp maybe_add_coupon(params, %{discount: nil}, coupon), do: Map.put(params, :coupon, coupon)

  defp maybe_add_coupon(params, _stripe_subscription, _coupon), do: params

  def delete_customer(user) do
    Stripe.Customer.delete(user.stripe_customer_id)
    User.update_field(user, :stripe_customer_id, nil)
  end
end

defmodule Sanbase.StripeApi.Webhook do
  def construct_event(body, signature, webhook_secret) do
    Stripe.Webhook.construct_event(body, signature, webhook_secret)
  end
end
