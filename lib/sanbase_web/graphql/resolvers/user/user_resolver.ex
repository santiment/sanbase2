defmodule SanbaseWeb.Graphql.Resolvers.UserResolver do
  require Logger

  import Sanbase.Utils.ErrorHandling, only: [changeset_errors: 1, changeset_errors_string: 1]
  import Absinthe.Resolution.Helpers, except: [async: 1]
  import SanbaseWeb.Graphql.Helpers.Utils, only: [requested_fields: 1]

  alias Sanbase.Accounts
  alias Sanbase.Accounts.User
  alias Sanbase.Accounts.UserFollower
  alias Sanbase.Accounts.UserSettings
  alias SanbaseWeb.Graphql.SanbaseDataloader

  def moderator?(%User{} = user, _args, resolution),
    do: user_has_role(user, "Santiment Moderator", resolution)

  def santiment_team_member?(%User{} = user, _args, resolution),
    do: user_has_role(user, "Santiment Team Member", resolution)

  # Roles may not be preloaded (e.g. sql_query.user); load them
  defp user_has_role(%User{id: user_id, roles: roles}, role_name, %{context: %{loader: loader}}) do
    if Ecto.assoc_loaded?(roles) and Enum.all?(roles, &Ecto.assoc_loaded?(&1.role)) do
      {:ok, Enum.any?(roles, fn user_role -> user_role.role.name == role_name end)}
    else
      loader
      |> Dataloader.load(SanbaseDataloader, :user_role_names, user_id)
      |> on_load(fn loader ->
        role_names = Dataloader.get(loader, SanbaseDataloader, :user_role_names, user_id) || []
        {:ok, role_name in role_names}
      end)
    end
  end

  def feature_access_level(%User{feature_access_level: level}, _args, _resolution) do
    level_to_atom(level)
  end

  def metric_access_level(%User{metric_access_level: level}, _args, _resolution) do
    level_to_atom(level)
  end

  defp level_to_atom(level) do
    case level do
      "alpha" -> {:ok, :alpha}
      "beta" -> {:ok, :beta}
      "released" -> {:ok, :released}
      _ -> {:error, "Invalid access level"}
    end
  end

  def email(%User{email: nil}, _args, _resolution), do: {:ok, nil}

  def email(%User{id: id, email: email}, _args, %{
        context: %{auth: %{current_user: %User{id: id}}} = context
      }) do
    # Only the user sees their own email in full
    SanbaseWeb.Graphql.Cache.do_not_cache_whole_query(context)

    {:ok, email}
  end

  def email(%User{} = user, _args, _resolution) do
    {:ok, User.Public.hide_private_data(user).email}
  end

  def permissions(
        %User{} = user,
        _args,
        _resolution
      ) do
    {:ok, User.Permissions.permissions(user)}
  end

  @spec san_balance(%User{}, map(), Absinthe.Resolution.t()) :: {:ok, float()}
  def san_balance(
        %User{} = user,
        _args,
        _res
      ) do
    case User.san_balance(user) do
      {:ok, san_balance} ->
        {:ok, san_balance || 0}

      {:error, error} ->
        Logger.warning("Error getting a user's san balance. Reason: #{inspect(error)}")
        {:nocache, {:ok, 0.0}}
    end
  end

  def votes_stats(%User{} = user, _args, _resolution) do
    Sanbase.Vote.user_total_votes(user.id)
  end

  def last_sanbase_activity(%User{} = user, _args, _resolutiond) do
    # Two JWTs: a 5-minute access token and a 30-day refresh token. An expired access token
    # is exchanged for a new one, bumping `last_exchanged_at`. Apikey calls do not show here.
    with {:ok, datetime} <- SanbaseWeb.Guardian.Token.user_id_last_activity(user.id) do
      {:ok, format_activity_bucket(DateTime.utc_now(), datetime)}
    end
  end

  @doc false
  def format_activity_bucket(now, datetime) do
    cond do
      DateTime.diff(now, datetime, :second) < 300 -> "Last 5 minutes"
      DateTime.diff(now, datetime, :second) < 3600 -> "Last hour"
      DateTime.diff(now, datetime, :hour) < 24 -> "Last 24 hours"
      DateTime.diff(now, datetime, :day) < 3 -> "Last 3 days"
      true -> "More than 3 days ago"
    end
  end

  def joined_at(%User{} = user, _args, _resolution) do
    do_get_joined_at(user)
  end

  def joined_at(_root, _args, %{context: %{auth: %{current_user: user}}}) do
    do_get_joined_at(user)
  end

  defp do_get_joined_at(%User{} = user) do
    case user do
      %{registration_state: %{"state" => "finished", "datetime" => datetime_iso8601}} ->
        {:ok, Sanbase.Utils.DateTime.from_iso8601!(datetime_iso8601)}

      %{inserted_at: %NaiveDateTime{} = naive_datetime} ->
        {:ok, DateTime.from_naive!(naive_datetime, "Etc/UTC")}
    end
  end

  def entities_stats(%User{} = user, _args, _resolution) do
    with {:ok, map} <- Sanbase.Entity.get_user_entities_stats(user.id) do
      {:ok, transform_entities_stats(map)}
    end
  end

  @doc false
  def transform_entities_stats(map) when is_map(map) do
    %{
      insights_created: Map.get(map, :insight, 0),
      chart_configurations_created: Map.get(map, :chart_configuration, 0),
      queries_created: Map.get(map, :query, 0),
      dashboards_created: Map.get(map, :dashboard, 0),
      alerts_created: Map.get(map, :user_trigger, 0),
      screeners_created: Map.get(map, :screener, 0),
      project_watchlists_created: Map.get(map, :project_watchlist, 0),
      address_watchlists_created: Map.get(map, :address_watchlist, 0)
    }
  end

  def api_calls_history(
        %User{} = user,
        %{from: from, to: to, interval: interval} = args,
        _resolution
      ) do
    auth_method = Map.get(args, :auth_method, :all)
    Sanbase.Clickhouse.ApiCallData.api_call_history(user.id, from, to, interval, auth_method)
  end

  def api_call_limits(_root, _args, %{context: %{auth: %{current_user: user}}}) do
    Sanbase.ApiCallLimit.usage_and_limits(:user, user)
  end

  def api_calls_count(
        %User{} = user,
        %{from: from, to: to} = args,
        _resolution
      ) do
    auth_method = Map.get(args, :auth_method, :all)
    Sanbase.Clickhouse.ApiCallData.api_call_count(user.id, from, to, auth_method)
  end

  def current_user(
        _root,
        _args,
        %{context: %{origin_url: origin_url, auth: %{current_user: user}}} = resolution
      ) do
    first_login_requested? = "firstLogin" in requested_fields(resolution)

    # Besides finishing registration this sets firstLogin: true, which the frontend uses for
    # analytics. A currentUser query not requesting the field would consume it and leave the
    # one that does seeing false, so both happen only when `firstLogin` is requested.
    case first_login_requested? and User.RegistrationState.login_to_finish_registration?(user) do
      false ->
        {:ok, user}

      true ->
        case User.RegistrationState.login_to_finish_registration?(user) do
          false ->
            {:ok, user}

          true ->
            # Users created via Google/Twitter OAuth: those endpoints return no user, so
            # first_login: true is set on the first `currentUser` call.
            case Sanbase.Accounts.forward_registration(user, "login", %{origin_url: origin_url}) do
              # :keep_state means a concurrent request already changed the state;
              # :evolve_state means this process did, so this is the true first login.
              {:ok, :evolve_state, user} -> {:ok, %{user | first_login: true}}
              {:ok, :keep_state, user} -> {:ok, user}
            end
        end
    end
  end

  def current_user(_root, _args, _context), do: {:ok, nil}

  def get_user(_root, %{selector: selector}, _resolution) when map_size(selector) != 1 do
    {:error, "Provide exactly one field in the user selector object"}
  end

  def get_user(_root, %{selector: selector}, _resolution) do
    User.by_selector(selector)
  end

  def following(%User{id: user_id}, _args, _resolution) do
    following = UserFollower.followed_by(user_id)

    {:ok, %{count: length(following), users: following}}
  end

  def following2(%User{id: user_id}, _args, _resolution) do
    following = UserFollower.followed_by2(user_id)

    {:ok, %{count: length(following), users: following}}
  end

  def followers(%User{id: user_id}, _args, _resolution) do
    followers = UserFollower.followers_of(user_id)

    {:ok, %{count: length(followers), users: followers}}
  end

  def followers2(%User{id: user_id}, _args, _resolution) do
    followers = UserFollower.followers_of2(user_id)

    {:ok, %{count: length(followers), users: followers}}
  end

  def queries_executions_info(_root, _args, %{context: %{auth: %{current_user: user}} = context}) do
    subscription_product = context.subscription_product
    plan_name = context.auth.plan

    with {:ok, details} <- Sanbase.Queries.user_executions_summary(user.id) do
      credits_limit = Sanbase.Queries.Authorization.credits_limit(subscription_product, plan_name)

      executions_limit =
        Sanbase.Queries.Authorization.query_executions_limit(subscription_product, plan_name)

      result = %{
        credits_available_month: credits_limit,
        credits_spent_month: details.monthly_credits_spent,
        credits_remaining_month: credits_limit - details.monthly_credits_spent,
        queries_executed_month: details.queries_executed_month,
        queries_executed_day: details.queries_executed_day,
        queries_executed_hour: details.queries_executed_hour,
        queries_executed_minute: details.queries_executed_minute,
        queries_executed_day_limit: executions_limit.day,
        queries_executed_hour_limit: executions_limit.hour,
        queries_executed_minute_limit: executions_limit.minute
      }

      {:ok, result}
    end
  end

  def disconnect_telegram_bot(_root, _args, %{context: %{auth: %{current_user: user}}}) do
    case UserSettings.disconnect_telegram_bot(user) do
      {:ok, _user_settings} ->
        # Refresh the data in the user
        Sanbase.Accounts.User.by_id(user.id)

      {:error, changeset} ->
        {
          :error,
          message: "Cannot disconnect current user's telegram bot",
          details: changeset_errors(changeset)
        }
    end
  end

  def change_name(_root, %{name: new_name}, %{context: %{auth: %{current_user: user}}}) do
    case User.change_name(user, new_name) do
      {:ok, user} ->
        {:ok, user}

      {:error, changeset} ->
        {
          :error,
          message: "Cannot update current user's name to #{new_name}",
          details: changeset_errors(changeset)
        }
    end
  end

  def change_username(_root, %{username: new_username}, %{context: %{auth: %{current_user: user}}}) do
    case User.change_username(user, new_username) do
      {:ok, user} ->
        {:ok, user}

      {:error, changeset} ->
        {
          :error,
          message: "Cannot update current user's username to #{new_username}",
          details: changeset_errors(changeset)
        }
    end
  end

  def change_avatar(_root, %{avatar_url: avatar_url}, %{
        context: %{auth: %{auth_method: :user_token, current_user: user}}
      }) do
    User.update_avatar_url(user, avatar_url)
    |> case do
      {:ok, user} ->
        {:ok, user}

      {:error, changeset} ->
        {
          :error,
          message: "Cannot change the avatar", details: changeset_errors(changeset)
        }
    end
  end

  def self_reset_api_rate_limits(_root, _args, %{context: %{auth: %{current_user: user}}}) do
    with settings <- UserSettings.settings_for(user),
         true <- UserSettings.can_self_reset_api_rate_limits?(settings),
         {:ok, _acl} <- Sanbase.ApiCallLimit.reset(user),
         {:ok, _settings} <-
           UserSettings.update_self_reset_api_rate_limits_datetime(user, DateTime.utc_now()) do
      {:ok, Accounts.reload_user_settings(user)}
    end
  end

  def eth_address_link_challenge(_root, %{address: address}, %{
        context: %{auth: %{auth_method: :user_token, current_user: user}}
      }) do
    Sanbase.Accounts.EthLoginChallenge.create_link(address, user.id)
  end

  def add_user_eth_address(
        _root,
        %{signature: _, address: _} = args,
        %{context: %{auth: %{auth_method: :user_token, current_user: user}}}
      ) do
    case Sanbase.Accounts.Auth.add_eth_address(user, args) do
      {:ok, user} ->
        {:ok, user}

      false ->
        {:error,
         "Could not add an ethereum address for user #{user.id}. Reason: Invalid signature"}

      {:error, :invalid_challenge} ->
        {:error,
         "Could not add an ethereum address for user #{user.id}. Reason: Invalid or expired challenge"}

      {:error, :legacy_eth_login_disabled} ->
        {:error,
         "Could not add an ethereum address for user #{user.id}. Reason: Sign a challenge from ethAddressLinkChallenge and pass its nonce"}

      {:error, error_or_changeset} ->
        reason =
          case error_or_changeset do
            %Ecto.Changeset{} = changeset -> changeset_errors_string(changeset)
            error -> inspect(error)
          end

        error_msg = "Could not add an ethereum address for user #{user.id}. Reason: #{reason}"
        Logger.warning(error_msg)
        {:error, error_msg}
    end
  end

  def remove_user_eth_address(_root, %{address: address}, %{
        context: %{auth: %{auth_method: :user_token, current_user: user}}
      }) do
    case Sanbase.Accounts.EthAccount.remove(user.id, address) do
      true ->
        {:ok, user}

      {:error, reason} ->
        error_msg =
          "Could not remove an ethereum address for user #{user.id}. Reason: #{inspect(reason)}"

        {:error, error_msg}
    end
  end

  def update_terms_and_conditions(_root, args, %{
        context: %{auth: %{auth_method: :user_token, current_user: user}}
      }) do
    # Update only the provided arguments
    args =
      args
      |> Enum.reject(fn {_key, value} -> value == nil end)
      |> Enum.into(%{})

    user
    |> Accounts.update_terms_and_conditions(args)
    |> case do
      {:ok, user} ->
        {:ok, user}

      {:error, %Ecto.Changeset{} = changeset} ->
        {
          :error,
          message: "Cannot update current user's terms and conditions",
          details: changeset_errors(changeset)
        }

      {:error, _error} ->
        {:error, "Cannot update current user's terms and conditions"}
    end
  end

  def user_promo_codes(_root, _args, %{context: %{auth: %{current_user: user}}}) do
    {:ok, Sanbase.Billing.UserPromoCode.get_user_promo_codes(user.id)}
  end

  def user_promo_codes(%Sanbase.Accounts.User{} = user, _args, _resolution) do
    {:ok, Sanbase.Billing.UserPromoCode.get_user_promo_codes(user.id)}
  end

  def user_promo_codes(_, _, _) do
    {:ok, []}
  end

  def user_no_preloads(%{user_id: user_id}, _args, %{context: %{loader: loader}}) do
    loader
    |> Dataloader.load(SanbaseDataloader, :users_by_id, user_id)
    |> on_load(fn loader ->
      {:ok, Dataloader.get(loader, SanbaseDataloader, :users_by_id, user_id)}
    end)
  end

  def update_profile(_root, args, %{context: %{auth: %{current_user: user}}}) do
    # `avatalUrl` is the old misspelled argument name, kept for existing clients
    {avatal_url, args} = Map.pop(args, :avatal_url)
    args = if avatal_url, do: Map.put_new(args, :avatar_url, avatal_url), else: args

    case Accounts.update_profile(user, args) do
      {:ok, user} ->
        {:ok, user}

      {:error, changeset} ->
        {
          :error,
          message: "Cannot update user profile", details: changeset_errors(changeset)
        }
    end
  end
end
