defmodule Sanbase.Billing.UserPromoCode do
  use Ecto.Schema

  alias Sanbase.Repo
  alias Sanbase.Accounts.User
  alias Sanbase.Billing.Plan
  alias Sanbase.StripeApi

  import Ecto.Query
  import Ecto.Changeset

  @timestamps_opts [type: :utc_datetime]
  schema "user_promo_codes" do
    field(:campaign, :string)
    field(:coupon, :string)
    field(:percent_off, :integer)
    field(:redeem_by, :utc_datetime)
    field(:max_redemptions, :integer, default: 1)
    field(:times_redeemed, :integer, default: 0)
    field(:metadata, :map, default: %{})
    field(:extra_data, :map, default: %{})

    field(:valid, :boolean, default: true)

    belongs_to(:user, User)

    timestamps()
  end

  def changeset(%__MODULE__{} = promo, attrs) do
    promo
    |> cast(attrs, [
      :campaign,
      :coupon,
      :user_id,
      :percent_off,
      :redeem_by,
      :metadata,
      :extra_data,
      :max_redemptions,
      :times_redeemed
    ])
    |> validate_required([:campaign, :coupon, :user_id, :redeem_by, :percent_off])
  end

  def create(args) do
    changeset(%__MODULE__{}, args)
    |> Sanbase.Repo.insert()
  end

  @doc ~s"""
  Mark that the coupon has been used one time by increasing
  the times_redeemed field by one. This is done so we can stop
  showing used codes in the list of the available user promo codes
  """
  def use_coupon(coupon) do
    from(p in __MODULE__, where: p.coupon == ^coupon)
    |> Repo.update_all(inc: [times_redeemed: +1])
  end

  @doc ~s"""
  Get all currently valid promo codes for a user
  """
  def get_user_promo_codes(user_id) do
    user_promo_codes_base_query(user_id)
    |> Repo.all()
  end

  @doc ~s"""
  Get all promo codes for a campgain, including no longer valid promo codes.
  This is used when counting how many promo codes in total have been issued
  """
  def get_total_user_promo_codes_for_campaign(user_id, campaign) do
    query = from(p in __MODULE__, where: p.user_id == ^user_id and p.campaign == ^campaign)

    {:ok, Repo.all(query)}
  end

  @doc ~s"""
  Check if `coupon` can be redeemed on `plan`.

  Returns `true` or `{:error, reason}`. Codes issued through the `user_promo_codes`
  table are checked against their row first. Every coupon is then checked against
  the restrictions stored in its Stripe metadata, which Stripe itself cannot
  enforce - see `check_stripe_restrictions/2`.
  """
  def is_coupon_usable(nil, _), do: true

  def is_coupon_usable(coupon, %Plan{} = plan) do
    with true <- check_promo_code_row(coupon, plan),
         :ok <- check_stripe_restrictions(coupon, plan) do
      true
    end
  end

  defp check_promo_code_row(coupon, plan) do
    case Repo.get_by(__MODULE__, coupon: coupon) do
      nil ->
        # If there is no information in this table, this means that the coupon
        # is issued in another way, e.g. by Stripe directly. Its restrictions,
        # if any, are in its Stripe metadata. If it is not usable at all, the
        # step that submits it to the Stripe API will fail
        true

      %__MODULE__{} = promo ->
        # `promo.metadata` is read directly rather than through `get_in/2`: structs
        # do not implement Access, so `get_in(promo, [...])` raises.
        product = Map.get(promo.metadata || %{}, "product")

        cond do
          # The query that lists a user's own codes already filters on `valid`
          # (`user_promo_codes_base_query/1`), so without this a code hidden from
          # that list stays redeemable by anyone who kept the string.
          promo.valid == false ->
            {:error, "The coupon is no longer valid."}

          not is_nil(product) and product != plan.product.code ->
            {:error, "The coupon is not valid for this product."}

          # The rest of the checks are not really needed as Stripe API will
          # check them anyway, but we do them here to avoid unnecessary API
          # calls and to have more unified coupon validation failed messages
          expired?(promo) ->
            {:error, "The coupon has expired."}

          exhausted?(promo) ->
            {:error, "The coupon has been used too many times."}

          true ->
            true
        end
    end
  end

  # A Stripe coupon can be limited to products (`applies_to`), but not to a billing
  # interval: the monthly and the annual price of a product are the same product to
  # it. A coupon meant only for annual (or only for monthly) subscriptions carries
  # `interval` in its Stripe metadata - `year` or `month` - and it is enforced here.
  # A coupon without it applies to both.
  defp check_stripe_restrictions(coupon, %Plan{} = plan) do
    case StripeApi.retrieve_coupon(coupon) do
      {:ok, %Stripe.Coupon{metadata: metadata}} ->
        check_interval(Map.get(metadata || %{}, "interval"), plan)

      {:error, _} = error ->
        error
    end
  end

  defp check_interval(nil, _plan), do: :ok

  defp check_interval(interval, %Plan{interval: plan_interval}) when is_binary(interval) do
    case normalize_interval(interval) do
      ^plan_interval -> :ok
      "year" -> {:error, "The coupon is valid only for annual subscriptions."}
      "month" -> {:error, "The coupon is valid only for monthly subscriptions."}
      :unknown -> {:error, "The coupon is not valid for this plan."}
    end
  end

  defp normalize_interval(interval) do
    case interval |> String.trim() |> String.downcase() do
      i when i in ["year", "yearly", "annual", "annually"] -> "year"
      i when i in ["month", "monthly"] -> "month"
      _ -> :unknown
    end
  end

  # `coupon` is the code, a string - the dates live on the row it was looked up
  # from. A coupon with no expiry never expires, and one with no cap on
  # redemptions is never exhausted.
  defp expired?(%__MODULE__{redeem_by: nil}), do: false

  defp expired?(%__MODULE__{redeem_by: redeem_by}) do
    DateTime.compare(DateTime.utc_now(), redeem_by) == :gt
  end

  defp exhausted?(%__MODULE__{max_redemptions: nil}), do: false

  defp exhausted?(%__MODULE__{times_redeemed: times_redeemed, max_redemptions: max_redemptions}) do
    (times_redeemed || 0) >= max_redemptions
  end

  # Private functions
  defp user_promo_codes_base_query(user_id) do
    from(p in __MODULE__,
      where:
        p.user_id == ^user_id and
          p.max_redemptions > p.times_redeemed and
          p.redeem_by > fragment("now()") and p.valid == true
    )
  end
end
