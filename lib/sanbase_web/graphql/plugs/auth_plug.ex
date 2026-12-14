defmodule SanbaseWeb.Graphql.AuthPlug.AuthStruct do
  defstruct permissions: nil,
            auth: nil,
            product_id: nil,
            product_code: nil,
            new_access_token: nil,
            requested_product_id: nil,
            requested_product: nil,
            subscription_product_id: nil,
            subscription_product: nil
end

defmodule SanbaseWeb.Graphql.AuthPlug do
  @moduledoc ~s"""
  Plug that handles the authentication

  It performs the following operations:
  - Check the `Authorization` header and verifies the credentials. Basic auth,
  JSON Web Token (JWT) and apikey are the supported credential mechanisms.
  - Inject the permissions for the logged in or anonymous user. The permissions
  are a simple map that marks if the user has access to historical and realtime data
  """

  @behaviour Plug

  @compile {:inline,
            authenticate: 2,
            build_error_msg: 1,
            jwt_access_token_authentication: 1,
            jwt_auth_header_authentication: 1,
            bearer_authenticate: 2,
            basic_authentication: 1,
            basic_authenticate: 1,
            apikey_authenticate: 1,
            get_no_auth_product_id: 1,
            get_apikey_product_id: 1}

  import Plug.Conn

  alias SanbaseWeb.Graphql.AuthPlug
  alias SanbaseWeb.Graphql.AuthPlug.AuthStruct
  alias Sanbase.Accounts.User
  alias Sanbase.Billing.{Subscription, Product}
  alias Sanbase.Chart.Configuration.SharedAccessToken
  alias Sanbase.RequestContext
  alias Sanbase.Utils.Config

  defguard no_auth_header(header) when header in [[], ["null"], [""], nil]

  @authentication_methods [
    &AuthPlug.jwt_access_token_authentication/1,
    &AuthPlug.jwt_auth_header_authentication/1,
    &AuthPlug.apikey_authentication/1,
    &AuthPlug.basic_authentication/1
  ]

  @augmenting_auth_methods [
    &AuthPlug.augment_auth_with_shared_access_token/2
  ]

  @product_id_api Product.product_api()
  @product_id_sanbase Product.product_sanbase()

  @anon_user_auth_struct %AuthStruct{
    permissions: User.Permissions.no_permissions(),
    auth: %{
      auth_method: :none,
      subscription: nil,
      plan: "FREE"
    },
    product_id: nil,
    product_code: nil,
    requested_product_id: nil,
    subscription_product_id: nil
  }
  def init(opts), do: opts

  def call(conn, _) do
    conn = conn |> put_private(:origin_url_map, get_origin(conn))

    case authenticate(conn, @authentication_methods) do
      # A banned user is refused whatever they authenticated with. The flag comes
      # with the user row that authentication loaded, so this is no extra query.
      {:ok, %AuthStruct{auth: %{current_user: %User{is_banned: true}}}} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(403, build_error_msg(Sanbase.Accounts.Ban.suspended_message()))
        |> halt()

      {:ok, %AuthStruct{} = auth_struct} ->
        auth_struct = augment_auth(auth_struct, conn)
        conn = put_private(conn, :san_authentication, Map.from_struct(auth_struct))
        ctx = RequestContext.from_conn(conn)

        case auth_struct do
          %{auth: %{current_user: %{id: user_id}}} ->
            # Tag Sentry events with the user id. `RequestContextPlug` clears it between
            # requests, so Cowboy worker reuse cannot leak the previous user's id.
            Sentry.Context.set_user_context(%{id: user_id})

          _ ->
            :ok
        end

        RequestContext.put_logger_metadata(ctx)

        conn
        |> maybe_put_new_access_token(auth_struct)
        |> assign(:request_context, ctx)

      {:error, error_msg} ->
        conn
        |> send_resp(400, build_error_msg(error_msg))
        |> halt()
    end
  end

  # Additions to the auth struct, not authentication itself. For example a shared access
  # token, which grants access to the metrics of a chart layout.
  defp augment_auth(%AuthStruct{} = auth_struct, %Plug.Conn{} = conn) do
    @augmenting_auth_methods
    |> Enum.reduce(auth_struct, fn augment_auth_method, auth_struct_acc ->
      %AuthStruct{} = augment_auth_method.(auth_struct_acc, conn)
    end)
  end

  # The X-SharedAccess-Authorization header's token grants access to the metrics and
  # queries of a chart layout. Only augments the auth struct, used on some pages only.
  def augment_auth_with_shared_access_token(%AuthStruct{} = auth_struct, %Plug.Conn{} = conn) do
    with ["SharedAccessToken " <> uuid] <- get_req_header(conn, "x-sharedaccess-authorization"),
         {:ok, sat} <- SharedAccessToken.by_uuid(uuid),
         {:ok, resolved_sat} <- SharedAccessToken.get_resolved_token(sat) do
      Map.put(auth_struct, :resolved_shared_access_token, resolved_sat)
    else
      _ ->
        auth_struct
    end
  end

  defp maybe_put_new_access_token(%Plug.Conn{} = conn, %AuthStruct{} = auth_struct) do
    case Map.get(auth_struct, :new_access_token) do
      nil ->
        conn

      access_token ->
        conn
        |> put_session(:access_token, access_token)
    end
  end

  defp build_error_msg(msg) do
    # The message can quote the sent apikey, which may not be valid UTF-8.
    %{errors: %{details: String.replace_invalid(msg)}} |> Jason.encode!()
  end

  defp authenticate(conn, [auth_method | rest]) do
    case auth_method.(conn) do
      :try_next ->
        authenticate(conn, rest)

      {:error, error_msg} ->
        {:error, error_msg}

      %AuthStruct{} = auth_struct ->
        {:ok, auth_struct}
    end
  end

  defp authenticate(conn, []) do
    case get_req_header(conn, "authorization") do
      header when no_auth_header(header) ->
        # No authentication succeeded and no authentication header - an anonymous user.
        {:ok, anon_user_auth_struct(conn)}

      [header] ->
        error_msg = """
        Unsupported authorization header value: #{inspect(header)}.
        The supported formats of the authorization header are:
          "Bearer <JWT>"
          "Apikey <apikey>"
          "Basic <basic>"
        """

        {:error, error_msg}
    end
  end

  def jwt_access_token_authentication(%Plug.Conn{} = conn) do
    access_token = get_session(conn, :access_token)

    case access_token && bearer_authenticate(conn, access_token) do
      {:ok, %{current_user: current_user} = map} ->
        # The subscription of the linked primary user, or of the current user if none.
        subscriptions = current_subscriptions_by_product(current_user.id)
        subscription = get_user_subscription_for_sanbase(subscriptions)
        subscription_product_id = if subscription, do: subscription.plan.product_id, else: nil

        subscription_product =
          if subscription, do: Product.code_by_id(subscription.plan.product_id), else: nil

        %AuthStruct{
          permissions: permissions(subscriptions),
          auth: %{
            auth_method: :user_token,
            current_user: current_user,
            subscription: subscription,
            subscriptions_by_product: subscriptions,
            plan: effective_plan_name(subscription, "SANBASE")
          },
          requested_product_id: @product_id_sanbase,
          requested_product: "SANBASE",
          subscription_product_id: subscription_product_id,
          subscription_product: subscription_product
        }
        |> Map.merge(Map.take(map, [:new_access_token]))

      {:error, error} ->
        {:error, error}

      _ ->
        :try_next
    end
  end

  def jwt_auth_header_authentication(%Plug.Conn{} = conn) do
    with {_, ["Bearer " <> token]} <- {:has_header?, get_req_header(conn, "authorization")},
         {:ok, %{current_user: current_user} = map} <- bearer_authenticate(conn, token) do
      requested_product_id = @product_id_sanbase
      requested_product = "SANBASE"
      subscriptions = current_subscriptions_by_product(current_user.id)
      subscription = find_best_subscription(requested_product_id, subscriptions)
      subscription_product_id = if subscription, do: subscription.plan.product_id, else: nil

      subscription_product =
        if subscription, do: Product.code_by_id(subscription.plan.product_id), else: nil

      %AuthStruct{
        permissions: permissions(subscriptions),
        auth: %{
          auth_method: :user_token,
          current_user: current_user,
          subscription: subscription,
          subscriptions_by_product: subscriptions,
          plan: effective_plan_name(subscription, requested_product)
        },
        requested_product_id: requested_product_id,
        requested_product: requested_product,
        product_code: requested_product,
        subscription_product_id: subscription_product_id,
        subscription_product: subscription_product
      }
      |> Map.merge(Map.take(map, [:new_access_token]))
    else
      {:has_header?, _} ->
        # There is authentication header, but it does not start with Bearer
        :try_next

      error ->
        error
    end
  end

  def basic_authentication(%Plug.Conn{} = conn) do
    with {_, ["Basic " <> auth_attempt]} <- {:has_header?, get_req_header(conn, "authorization")},
         {:ok, current_user} <- basic_authenticate(auth_attempt) do
      %AuthStruct{
        permissions: User.Permissions.full_permissions(),
        auth: %{
          auth_method: :basic,
          current_user: current_user,
          subscription: nil,
          plan: nil
        },
        requested_product_id: @product_id_api,
        requested_product: "SANAPI",
        product_code: "SANAPI"
      }
    else
      {:has_header?, _} ->
        :try_next

      _ ->
        # Do not error on wrong basic auth - it breaks local development and is not a
        # production user flow.
        anon_user_auth_struct(conn)
    end
  end

  def apikey_authentication(%Plug.Conn{} = conn) do
    with {_, ["Apikey " <> apikey]} <- {:has_header?, get_req_header(conn, "authorization")},
         {:ok, current_user} <- apikey_authenticate(apikey),
         {:ok, {token, _apikey}} <- Sanbase.Accounts.Hmac.split_apikey(apikey) do
      requested_product_id =
        get_req_header(conn, "user-agent")
        |> get_apikey_product_id()

      subscriptions = current_subscriptions_by_product(current_user.id)
      subscription = find_best_subscription(requested_product_id, subscriptions)
      subscription_product_id = if subscription, do: subscription.plan.product_id, else: nil

      subscription_product =
        if subscription, do: Product.code_by_id(subscription.plan.product_id), else: nil

      %AuthStruct{
        permissions: permissions(subscriptions),
        auth: %{
          auth_method: :apikey,
          current_user: current_user,
          token: token,
          subscription: subscription,
          subscriptions_by_product: subscriptions,
          plan: effective_plan_name(subscription, Product.code_by_id(requested_product_id))
        },
        subscription_product_id: subscription_product_id,
        subscription_product: subscription_product,
        requested_product_id: requested_product_id,
        requested_product: Product.code_by_id(requested_product_id),
        product_code: Product.code_by_id(requested_product_id)
      }
    else
      # There is an authentication header, but it does not start with `Bearer`
      {:has_header?, _} -> :try_next
      error -> error
    end
  end

  # Private functions

  # All of the user's current subscriptions in one query, keyed by product id. Per
  # product the highest id wins, the same as `Subscription.current_subscription/2`.
  # The subscription choice and the permissions are computed from this map, and it is
  # kept in the auth map so resolvers can reuse it via
  # `Subscription.current_subscription_from_auth/2`.
  defp current_subscriptions_by_product(user_id) do
    Subscription.user_subscriptions(%User{id: user_id})
    |> Enum.reduce(%{}, fn %Subscription{plan: %{product_id: product_id}} = sub, acc ->
      Map.put_new(acc, product_id, sub)
    end)
  end

  defp permissions(subscriptions_by_product) do
    User.Permissions.permissions_from_subscriptions(Map.values(subscriptions_by_product))
  end

  defp find_best_subscription(requested_product, subscriptions_by_product) do
    # Cross-product fallback both ways, so paying customers keep their benefits in the
    # other product. The plan name is translated in effective_plan_name/2.
    api_sub = Map.get(subscriptions_by_product, @product_id_api)
    sanbase_sub = Map.get(subscriptions_by_product, @product_id_sanbase)

    case Product.code_by_id(requested_product) do
      "SANBASE" -> sanbase_sub || api_sub
      "SANAPI" -> api_sub || sanbase_sub
    end
  end

  # A SanAPI custom plan's raw name ("CUSTOM_FOO") encodes an API-specific metric
  # whitelist that must not apply to Sanbase, so a Sanbase request falling back to one
  # resolves the plan's `restricted_access_as_plan` (default FREE) instead.
  #
  # A bundle is the same case: its packages say which *metrics* were bought, which means
  # nothing for Sanbase, and letting the name through sends Sanbase access checks down the
  # bundle path where the Sanbase limits have no per-package answer. A bundle is a SanAPI
  # product and Sanbase is not part of what was sold, so these customers get FREE - see
  # `Bundle.sanbase_equivalent_plan/0`. Not `equivalent_standard_plan/0`: that one is the
  # SanAPI-side answer and is still PRO.
  defp effective_plan_name(subscription, "SANBASE") do
    case subscription do
      %Subscription{plan: %{has_custom_restrictions: true, name: name}} ->
        Sanbase.Queries.Authorization.fetch_base_plan_for_custom(name)

      %Subscription{plan: %{name: name}} = subscription ->
        case Sanbase.Billing.Plan.type(name) do
          :bundle -> Sanbase.Billing.Plan.Bundle.sanbase_equivalent_plan()
          _ -> Subscription.plan_name(subscription)
        end

      _ ->
        Subscription.plan_name(subscription)
    end
  end

  defp effective_plan_name(subscription, _requested_product) do
    Subscription.plan_name(subscription)
  end

  defp get_user_subscription_for_sanbase(subscriptions_by_product) do
    # Falls back to a SanAPI subscription so paying SanAPI users keep their Sanbase
    # benefits. Custom plans are translated in effective_plan_name/2.
    Map.get(subscriptions_by_product, @product_id_sanbase) ||
      Map.get(subscriptions_by_product, @product_id_api)
  end

  defp anon_user_auth_struct(conn) do
    product_id =
      conn.private[:origin_url_map]
      |> Map.get(:origin_host)
      |> get_no_auth_product_id()

    @anon_user_auth_struct
    |> Map.merge(%{
      requested_product_id: product_id,
      requested_product: Product.code_by_id(product_id),
      product_code: Product.code_by_id(product_id)
    })
  end

  defp bearer_authenticate(conn, token) do
    case SanbaseWeb.Guardian.resource_from_token(token) do
      {:ok, %User{} = user, _} ->
        {:ok, %{current_user: user}}

      {:error, :token_expired} ->
        bearer_authenticate_refresh_token(conn)

      {:error, :invalid_token} ->
        {:error, "Invalid JSON Web Token (JWT)"}

      _error ->
        {:error, "Invalid JSON Web Token (JWT)"}
    end
  end

  defp bearer_authenticate_refresh_token(conn) do
    case try_refresh_token(conn) do
      {:ok, %{current_user: _, new_access_token: _}} = result ->
        result

      _ ->
        anon_user_auth_struct(conn)
    end
  end

  defp basic_authenticate(auth_attempt) do
    username = Config.module_get(__MODULE__, :basic_auth_username)
    password = Config.module_get(__MODULE__, :basic_auth_password)

    case Base.encode64(username <> ":" <> password) do
      ^auth_attempt ->
        # Roles must be [], or computing moderator/superuser hits NotLoaded.
        {:ok, %User{id: -1, is_superuser: true, roles: []}}

      _ ->
        {:error, "Invalid basic authentication header credentials"}
    end
  end

  defp apikey_authenticate(apikey) do
    Sanbase.Accounts.Apikey.apikey_to_user(apikey)
  end

  defp try_refresh_token(conn) do
    case get_session(conn, :refresh_token) do
      refresh_token when is_binary(refresh_token) ->
        exchange_refresh_for_access_token(refresh_token)

      _ ->
        {:error, :no_refresh_token}
    end
  end

  defp exchange_refresh_for_access_token(refresh_token) do
    opts = [ttl: SanbaseWeb.Guardian.access_token_ttl()]

    case SanbaseWeb.Guardian.exchange(refresh_token, "refresh", "access", opts) do
      {:ok, _old_stuff, {new_access_token, _claims}} ->
        case SanbaseWeb.Guardian.resource_from_token(new_access_token) do
          {:ok, %User{} = user, _} ->
            {:ok, %{current_user: user, new_access_token: new_access_token}}

          _ ->
            {:error, :invalid_new_access_token}
        end

      _ ->
        {:error, :invalid_refresh_token}
    end
  end

  @sanbase_origin_domains [
    "santiment.net",
    "santiment.network",
    "scorearena.ai",
    "sanitize.page"
  ]

  defp get_no_auth_product_id(nil), do: @product_id_api

  defp get_no_auth_product_id(origin_host) do
    case sanbase_origin_host?(String.downcase(origin_host)) do
      true -> @product_id_sanbase
      false -> @product_id_api
    end
  end

  # The argument is a host, not a URL. A bare suffix test accepts `evilsantiment.net`, so
  # the domain must match exactly or over a dot boundary.
  defp sanbase_origin_host?(host) do
    Enum.any?(@sanbase_origin_domains, fn domain ->
      host == domain or String.ends_with?(host, "." <> domain)
    end)
  end

  defp get_apikey_product_id([user_agent]) do
    case SanbaseWeb.Graphql.SansheetsHelper.sansheets_user_agent?(user_agent) do
      true -> @product_id_sanbase
      false -> @product_id_api
    end
  end

  defp get_apikey_product_id(_), do: @product_id_api

  defp get_origin(conn) do
    Plug.Conn.get_req_header(conn, "origin")
    |> List.first()
    |> case do
      origin_url when is_binary(origin_url) ->
        # Strip trailing backslashes, ports, etc.
        %URI{host: origin_host} = origin_url |> URI.parse()
        origin_host_parts = String.split(origin_host || "", ".")

        %{
          origin_host: origin_host,
          origin_url: origin_url,
          origin_host_parts: origin_host_parts
        }

      _ ->
        %{
          origin_host: nil,
          origin_url: nil,
          origin_host_parts: nil
        }
    end
  end
end
