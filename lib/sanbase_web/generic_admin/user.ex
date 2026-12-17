defmodule SanbaseWeb.GenericAdmin.User do
  @behaviour SanbaseWeb.GenericAdmin
  alias Sanbase.Accounts.User

  @schema_module User

  def schema_module, do: @schema_module
  def resource_name, do: "users"
  def singular_resource_name, do: "user"

  def resource do
    %{
      # No :delete. It would delete only the database row and leave the user in Stripe,
      # Intercom, etc. Users are deleted from the page behind `delete_user_everywhere`.
      actions: [:edit],
      index_fields: [
        :id,
        :username,
        :email,
        :is_superuser,
        :metric_access_level,
        :are_activity_traces_hidden
      ],
      edit_fields: [
        :is_superuser,
        :test_san_balance,
        :email,
        :stripe_customer_id,
        :metric_access_level,
        :feature_access_level,
        :available_metrics_lookback_days,
        :is_mcp_banned,
        :are_activity_traces_hidden
      ],
      fields_override: %{
        metric_access_level: %{
          type: :select,
          collection: ~w[alpha beta released]
        },
        feature_access_level: %{
          type: :select,
          collection: ~w[alpha beta released]
        },
        stripe_customer_id: %{
          value_modifier: fn user ->
            case user.stripe_customer_id do
              nil ->
                nil

              stripe_customer_id ->
                PhoenixHTMLHelpers.Link.link(stripe_customer_id,
                  to: "https://dashboard.stripe.com/customers/#{stripe_customer_id}",
                  class: "text-blue-600 hover:text-blue-800"
                )
            end
          end
        }
      }
    }
  end

  @doc """
  Custom show-page actions, mapped to the permission each needs.
  `GenericAdminController.show_action/2` dispatches only what is listed here.
  `view_user_overview`, `view_user_metrics_usage` and `delete_user_everywhere` get
  `:show` because they only redirect to a page with its own role gate; everything else
  mutates the user, so the controller runs it only on POST (CSRF-checked), never on GET.
  """
  def show_actions() do
    %{
      view_user_overview: :show,
      view_user_metrics_usage: :show,
      delete_user_everywhere: :show,
      reset_api_call_limits: :edit,
      reset_queries_credits_spent: :edit,
      mcp_ban_user: :edit,
      mcp_unban_user: :edit,
      hide_activity_traces_user: :edit,
      unhide_activity_traces_user: :edit
    }
  end

  @doc """
  GenericAdmin hook called after a successful create/update. When the
  admin edit form flipped `:are_activity_traces_hidden`, fan the cache
  refresh out to the rest of the cluster so the change applies
  immediately on every web pod instead of waiting up to 30 minutes for
  the TTL.
  """
  def after_filter(%Sanbase.Accounts.User{}, %Ecto.Changeset{} = changeset, _changes) do
    if Map.has_key?(changeset.changes, :are_activity_traces_hidden) do
      Sanbase.Accounts.ProtectedUser.refresh()
    end

    :ok
  end

  def has_many(user) do
    user =
      user
      |> Sanbase.Repo.preload([
        :eth_accounts,
        :user_settings,
        :posts,
        subscriptions: [plan: [:product]]
      ])

    [
      %{
        resource: "subscriptions",
        resource_name: "Subscriptions",
        rows: user.subscriptions,
        fields: [
          :id,
          :stripe_id,
          :plan,
          :status,
          :type,
          :current_period_end,
          :trial_end,
          :cancel_at_period_end,
          :inserted_at,
          :updated_at
        ],
        funcs: %{
          plan: fn s -> s.plan.product.name <> "/" <> s.plan.name end
        },
        create_link_kv: []
      },
      %{
        resource: "eth_accounts",
        resource_name: "Eth Accounts",
        rows: user.eth_accounts,
        fields: [:id, :address, :san_balance],
        funcs: %{
          san_balance: fn eth_account ->
            case Sanbase.Accounts.EthAccount.san_balance(eth_account) do
              :error -> +0.0
              san_balance -> san_balance
            end
          end
        },
        create_link_kv: []
      },
      %{
        resource: "posts",
        resource_name: "Last 10 Published Insights",
        rows: Sanbase.Insight.Post.user_public_insights(user.id, page: 1, page_size: 10),
        fields: [:id, :title, :published_at],
        funcs: %{},
        create_link_kv: []
      },
      %{
        resource: "user_apikey_tokens",
        resource_name: "Apikey tokens",
        actions: [:delete],
        rows: Sanbase.Accounts.UserApikeyToken.user_tokens_structs(user) |> elem(1),
        fields: [:id, :token, :revoked_at, :inserted_at],
        funcs: %{},
        create_link_kv: []
      },
      %{
        resource: "user_settings",
        resource_name: "User Settings",
        rows: if(user.user_settings, do: [user.user_settings], else: []),
        fields: [:id],
        funcs: %{},
        create_link_kv: []
      }
    ]
  end

  def belongs_to(user) do
    {_, acl} = Sanbase.ApiCallLimit.get_quota_db(:user, user)

    api_calls_count =
      case Sanbase.Clickhouse.ApiCallData.api_call_count(
             user.id,
             Timex.beginning_of_month(Timex.now()),
             Timex.now(),
             :apikey
           ) do
        {:ok, api_calls_count} -> api_calls_count
        {:error, _} -> 0
      end

    {:ok, executions_details} = Sanbase.Queries.user_executions_summary(user.id)

    [
      %{
        name: "Overview Dashboard",
        fields: [
          %{
            field_name: "user overview",
            data: "Subscription, all creations with depth, and abuse flags"
          }
        ],
        actions: [:view_user_overview]
      },
      %{
        name: "Metrics Usage",
        fields: [
          %{
            field_name: "metrics usage",
            data: "Metrics, signals and queries called (API key and webapp), from api_call_data"
          }
        ],
        actions: [:view_user_metrics_usage]
      },
      %{
        name: "Api Calls Limits",
        fields: [
          %{
            field_name: "api calls limits",
            data: inspect(acl, pretty: true)
          }
        ],
        actions: [:reset_api_call_limits]
      },
      %{
        name: "Api Calls Used",
        fields: [
          %{
            field_name: "Api Calls Used",
            data: api_calls_count
          }
        ],
        actions: []
      },
      %{
        name: "Queries Resources Spent",
        fields: [
          %{
            field_name: "Queries Resources Spent",
            data: inspect(executions_details, pretty: true)
          }
        ],
        actions: [:reset_queries_credits_spent]
      },
      %{
        name: "SAN Staked in LP SAN/ETH",
        fields: [
          %{
            field_name: "SAN Staked",
            data: fetch_san_staked(user)
          }
        ],
        actions: []
      },
      %{
        name: "MCP Access",
        fields: [
          %{field_name: "is_mcp_banned", data: inspect(user.is_mcp_banned)},
          %{field_name: "mcp_banned_at", data: inspect(user.mcp_banned_at)},
          %{field_name: "mcp_banned_reason", data: user.mcp_banned_reason || "-"}
        ],
        actions: if(user.is_mcp_banned, do: [:mcp_unban_user], else: [:mcp_ban_user])
      },
      %{
        name: "Activity Traces (NDA Privacy)",
        fields: [
          %{
            field_name: "are_activity_traces_hidden",
            data: inspect(user.are_activity_traces_hidden)
          }
        ],
        actions:
          if(user.are_activity_traces_hidden,
            do: [:unhide_activity_traces_user],
            else: [:hide_activity_traces_user]
          )
      },
      %{
        name: "Delete User",
        fields: [
          %{
            field_name: "delete user",
            data: "Delete the user from Sanbase and every service we share their data with"
          }
        ],
        actions: [:delete_user_everywhere]
      }
    ]
  end

  def fetch_san_staked(user) do
    try do
      Sanbase.Accounts.User.UniswapStaking.fetch_uniswap_san_staked_user(user.id)
    rescue
      _error -> 0.0
    end
  end

  def view_user_overview(conn, %{id: id}) do
    Phoenix.Controller.redirect(conn, to: "/admin/user_overview?user_id=#{id}")
  end

  def view_user_metrics_usage(conn, %{id: id}) do
    Phoenix.Controller.redirect(conn, to: "/admin/user_metrics_usage?user_id=#{id}")
  end

  def delete_user_everywhere(conn, %{id: id}) do
    Phoenix.Controller.redirect(conn, to: "/admin/user_deletions/#{id}")
  end

  def reset_api_call_limits(conn, %{id: id}) do
    {:ok, user} = Sanbase.Math.to_integer(id) |> User.by_id()

    Sanbase.ApiCallLimit.reset(user)

    redirect_to_user(conn, user.id, "API call limits reset.")
  end

  def reset_queries_credits_spent(conn, %{id: user_id}) do
    Sanbase.Math.to_integer(user_id)
    |> Sanbase.ModeratorQueries.reset_user_monthly_credits()

    redirect_to_user(conn, user_id, "Queries credits spent reset.")
  end

  def mcp_ban_user(conn, %{id: id}) do
    {:ok, user} = Sanbase.Math.to_integer(id) |> User.by_id()
    User.mcp_ban!(user, "Banned via admin")
    redirect_to_user(conn, user.id, "User banned from MCP.")
  end

  def mcp_unban_user(conn, %{id: id}) do
    {:ok, user} = Sanbase.Math.to_integer(id) |> User.by_id()
    User.mcp_unban!(user)
    redirect_to_user(conn, user.id, "User unbanned from MCP.")
  end

  def hide_activity_traces_user(conn, %{id: id}) do
    {:ok, user} = Sanbase.Math.to_integer(id) |> User.by_id()
    User.hide_activity_traces!(user)
    redirect_to_user(conn, user.id, "Activity traces hidden.")
  end

  def unhide_activity_traces_user(conn, %{id: id}) do
    {:ok, user} = Sanbase.Math.to_integer(id) |> User.by_id()
    User.unhide_activity_traces!(user)
    redirect_to_user(conn, user.id, "Activity traces unhidden.")
  end

  # Mutating actions arrive as a POST: redirect back to the user page
  # (post/redirect/get) so a browser refresh does not resubmit the action.
  defp redirect_to_user(conn, user_id, message) do
    conn
    |> Phoenix.Controller.put_flash(:info, message)
    |> Phoenix.Controller.redirect(to: "/admin/generic/#{user_id}?resource=users")
  end

  def user_link(row) do
    if row.user_id do
      SanbaseWeb.GenericAdmin.resource_link(
        "users",
        row.user_id,
        row.user.email || row.user.username
      )
    else
      ""
    end
  end

  defimpl String.Chars, for: Map do
    def to_string(map) do
      inspect(map)
    end
  end
end
