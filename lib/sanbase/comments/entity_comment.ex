defmodule Sanbase.Comments.EntityComment do
  @moduledoc """
  Module for dealing with comments for certain entities.
  """
  import Ecto.Query
  import Sanbase.Comments.EventEmitter, only: [emit_event: 3]

  alias Sanbase.Repo
  alias Sanbase.Comment

  alias Sanbase.Comment.{
    BlockchainAddressComment,
    ChartConfigurationComment,
    DashboardComment,
    PostComment,
    WatchlistComment
  }

  @type comment_struct ::
          %BlockchainAddressComment{}
          | %ChartConfigurationComment{}
          | %DashboardComment{}
          | %PostComment{}
          | %WatchlistComment{}

  @type entity_id :: non_neg_integer()
  @type entity_type ::
          :blockchain_address
          | :chart_configuration
          | :dashboard
          | :insight
          | :watchlist

  @comments_feed_entities [
    :blockchain_addresses,
    :chart_configurations,
    :dashboards,
    :insights
  ]

  @entity_singular_map %{
    blockchain_addresses: :blockchain_address,
    chart_configurations: :chart_configuration,
    dashboards: :dashboard,
    insights: :insight
  }

  @spec create_and_link(
          entity_type,
          entity_id,
          user_id :: non_neg_integer(),
          parent_id :: non_neg_integer() | nil,
          content :: String.t()
        ) ::
          {:ok, %Comment{}} | {:error, any()}
  def create_and_link(entity_type, entity_id, user_id, parent_id, content) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(
      :check_can_create_comment,
      fn _repo, _changes -> Comment.user_can_comment_entity?(entity_type, entity_id, user_id) end
    )
    |> Ecto.Multi.run(
      :check_parent_entity,
      fn _repo, _changes -> check_parent_entity(entity_type, entity_id, parent_id) end
    )
    |> Ecto.Multi.run(
      :create_comment,
      fn _repo, _changes -> Comment.create(user_id, content, parent_id) end
    )
    |> Ecto.Multi.run(:link_comment_and_entity, fn
      _repo, %{create_comment: comment} ->
        link(entity_type, entity_id, comment.id)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{create_comment: comment}} -> {:ok, comment}
      {:error, _name, error, _} -> {:error, error}
    end
    |> maybe_emit_event(:create_comment, entity_type, entity_id, parent_id)
  end

  @spec link(entity_type, entity_id, comment_id :: non_neg_integer()) ::
          {:ok, comment_struct} | {:error, Ecto.Changeset.t()}
  def link(entity_type, entity_id, comment_id)

  def link(:insight, entity_id, comment_id) do
    %PostComment{}
    |> PostComment.changeset(%{comment_id: comment_id, post_id: entity_id})
    |> Repo.insert()
  end

  def link(:blockchain_address, entity_id, comment_id) do
    %BlockchainAddressComment{}
    |> BlockchainAddressComment.changeset(%{
      comment_id: comment_id,
      blockchain_address_id: entity_id
    })
    |> Repo.insert()
  end

  def link(:dashboard, entity_id, comment_id) do
    %DashboardComment{}
    |> DashboardComment.changeset(%{
      comment_id: comment_id,
      dashboard_id: entity_id
    })
    |> Repo.insert()
  end

  def link(:watchlist, entity_id, comment_id) do
    %WatchlistComment{}
    |> WatchlistComment.changeset(%{
      comment_id: comment_id,
      watchlist_id: entity_id
    })
    |> Repo.insert()
  end

  def link(:chart_configuration, entity_id, comment_id) do
    %ChartConfigurationComment{}
    |> ChartConfigurationComment.changeset(%{
      comment_id: comment_id,
      chart_configuration_id: entity_id
    })
    |> Repo.insert()
  end

  def delete_all_by_entity_id(entity_type, entity_id) when is_number(entity_id) do
    entity_comments_query(entity_type, entity_id)
    |> Repo.delete_all()
  end

  @doc ~s"""
  Get the comments of one entity, or of all entities of a type when
  `entity_id` is nil.

  Comments inherit the visibility of their entity:
  - for a single entity, they are returned only if the entity is public or
    owned by `querying_user_id`; otherwise the result is empty;
  - the listing across all entities of a type (`entity_id` nil) includes only
    the comments of public entities.
  """
  @spec get_comments(entity_type, entity_id | nil, map(), non_neg_integer() | nil) ::
          [comment_struct]
  def get_comments(entity_type, entity_id, %{limit: _} = args, querying_user_id) do
    case entity_id do
      nil ->
        entity_comments_query(entity_type, nil)
        |> only_public_entities(entity_type)
        |> paginate(args)

      _ ->
        with {:ok, entity_id} <- Sanbase.Utils.EctoCommon.cast_id(entity_id),
             true <- can_read_comments?(entity_type, entity_id, querying_user_id) do
          entity_comments_query(entity_type, entity_id) |> paginate(args)
        else
          _ -> []
        end
    end
  end

  @doc ~s"""
  Whether the user (nil for anonymous) can read the comments of the entity:
  the entity must be public or owned by the user. Blockchain addresses have no
  owner or visibility, so their comments are always readable.
  """
  @spec can_read_comments?(entity_type, entity_id | String.t(), non_neg_integer() | nil) ::
          boolean()
  def can_read_comments?(:blockchain_address, _entity_id, _querying_user_id), do: true

  def can_read_comments?(entity_type, entity_id, querying_user_id) do
    with {:ok, entity_id} <- Sanbase.Utils.EctoCommon.cast_id(entity_id),
         {:ok, visibility} <- Sanbase.Entity.get_visibility_data(entity_type, entity_id) do
      visibility.is_public == true or
        (not is_nil(querying_user_id) and visibility.user_id == querying_user_id)
    else
      _ -> false
    end
  end

  @doc ~s"""
  Return `{entity_type, entity_id}` of the entity a comment (top-level or
  reply) is linked to, or nil if it is not linked to any.
  """
  @spec entity_of_comment(non_neg_integer()) :: {entity_type, entity_id} | nil
  def entity_of_comment(comment_id) do
    [
      {:insight, PostComment, :post_id},
      {:watchlist, WatchlistComment, :watchlist_id},
      {:dashboard, DashboardComment, :dashboard_id},
      {:chart_configuration, ChartConfigurationComment, :chart_configuration_id},
      {:blockchain_address, BlockchainAddressComment, :blockchain_address_id}
    ]
    |> Enum.find_value(fn {entity_type, schema, field} ->
      from(c in schema, where: c.comment_id == ^comment_id, select: field(c, ^field), limit: 1)
      |> Repo.one()
      |> case do
        nil -> nil
        entity_id -> {entity_type, entity_id}
      end
    end)
  end

  def get_comments(%{limit: limit} = args) do
    cursor = Map.get(args, :cursor) || %{}
    order = Map.get(cursor, :order, :desc)

    all_feed_comments_query()
    |> exclude_not_public_insights()
    |> exclude_not_public_chart_configurations()
    |> exclude_not_public_dashboards()
    |> apply_cursor(cursor)
    |> order_by([c], [{^order, c.id}])
    |> limit(^limit)
    |> Repo.all()
    |> transform_entity_list_to_singular()
  end

  # Private Functions

  # A reply must be linked to the same entity as its parent. `subcomments` checks
  # only the root comment's entity, so a reply linked to another (private) entity
  # would be shown in the parent's (public) thread.
  defp check_parent_entity(_entity_type, _entity_id, nil), do: {:ok, nil}

  defp check_parent_entity(entity_type, entity_id, parent_id) do
    with {:ok, parent_id} <- Sanbase.Utils.EctoCommon.cast_id(parent_id),
         {:ok, entity_id} <- Sanbase.Utils.EctoCommon.cast_id(entity_id),
         {^entity_type, ^entity_id} <- entity_of_comment(parent_id) do
      {:ok, parent_id}
    else
      _ -> {:error, "The parent comment does not belong to the same entity"}
    end
  end

  defp paginate(query, %{limit: limit} = args) do
    cursor = Map.get(args, :cursor) || %{}
    order = Map.get(cursor, :order, :asc)

    query
    |> apply_cursor(cursor)
    |> order_by([c], [{^order, c.inserted_at}])
    |> limit(^limit)
    |> Repo.all()
  end

  # Keep only the comments whose entity is public. Mirrors the per-entity
  # `get_visibility_data/1` definitions of `is_public`.
  defp only_public_entities(query, :insight) do
    from(c in query,
      join: post in Sanbase.Insight.Post,
      on: post.id == c.post_id,
      where: post.state == "approved" and post.ready_state == "published"
    )
  end

  defp only_public_entities(query, :watchlist) do
    from(c in query,
      join: watchlist in Sanbase.UserList,
      on: watchlist.id == c.watchlist_id,
      where: watchlist.is_public == true
    )
  end

  defp only_public_entities(query, :dashboard) do
    from(c in query,
      join: dashboard in Sanbase.Dashboards.Dashboard,
      on: dashboard.id == c.dashboard_id,
      where: dashboard.is_public == true
    )
  end

  defp only_public_entities(query, :chart_configuration) do
    from(c in query,
      join: config in Sanbase.Chart.Configuration,
      on: config.id == c.chart_configuration_id,
      where: config.is_public == true
    )
  end

  defp only_public_entities(query, :blockchain_address), do: query

  defp maybe_emit_event({:ok, comment}, event_type, entity_type, entity_id, parent_id) do
    with false <- entity_type in [:blockchain_address],
         %{entity_owner_user_id: _, entity_name: _} = entity_data <-
           get_entity_data(entity_type, entity_id) do
      args =
        Map.merge(entity_data, %{
          entity_type: entity_type,
          entity_id: entity_id,
          parent_id: parent_id
        })

      emit_event({:ok, comment}, event_type, args)
    end

    {:ok, comment}
  end

  defp maybe_emit_event({:error, error}, _event_type, _entity_type, _entity_id, _parent_id),
    do: {:error, error}

  defp maybe_add_entity_id_clause(query, _field, nil), do: query

  defp maybe_add_entity_id_clause(query, field, entity_id) do
    query
    |> where([elem], field(elem, ^field) == ^entity_id)
  end

  # Returns the comments that are associated with some of the
  # entities used in the feed
  defp all_feed_comments_query() do
    # Avoid cases where the mapping for a comment is deleted, thus
    # removing the comment from the list of comments for an entity,
    # but the comment is still in the comments table. This happens
    # when an insight is deleted for some reasons - the cascade delete
    # is not propagated to all levels.
    comment_ids_query =
      from(pc in PostComment, select: pc.comment_id)
      |> union_all(^from(pc in BlockchainAddressComment, select: pc.comment_id))
      |> union_all(^from(pc in ChartConfigurationComment, select: pc.comment_id))

    # Exclude deleted comments
    anonymous_user_id = Sanbase.Accounts.User.anonymous_user_id()

    from(
      c in Comment,
      where: c.id in subquery(comment_ids_query) and c.user_id != ^anonymous_user_id,
      preload: ^@comments_feed_entities
    )
  end

  defp exclude_not_public_insights(query) do
    subquery =
      from(
        post_comment in PostComment,
        left_join: post in Sanbase.Insight.Post,
        on: post_comment.post_id == post.id,
        where: post.state != "approved" or post.ready_state != "published",
        select: post_comment.comment_id
      )

    from(
      c in query,
      where: c.id not in subquery(subquery)
    )
  end

  defp exclude_not_public_dashboards(query) do
    subquery =
      from(
        dashboard_comment in DashboardComment,
        left_join: dashboard in Sanbase.Dashboards.Dashboard,
        on: dashboard_comment.dashboard_id == dashboard.id,
        where: dashboard.is_public != true,
        select: dashboard_comment.comment_id
      )

    from(
      c in query,
      where: c.id not in subquery(subquery)
    )
  end

  defp exclude_not_public_chart_configurations(query) do
    subquery =
      from(
        chart_configuration_comment in ChartConfigurationComment,
        left_join: config in Sanbase.Chart.Configuration,
        on: chart_configuration_comment.chart_configuration_id == config.id,
        where: config.is_public != true,
        select: chart_configuration_comment.comment_id
      )

    from(
      c in query,
      where: c.id not in subquery(subquery)
    )
  end

  # Since polymorphic comments are modeled with many_to_many :through but the actual
  # association is belongs_to, like `comment` belongs_to `insight` we need to
  # transform preloaded entities like so: insights: [%{}] -> insight: %{}
  defp transform_entity_list_to_singular(comments) do
    comments
    |> Enum.map(fn comment ->
      @comments_feed_entities
      |> Enum.reduce(comment, fn entity_type, acc ->
        value = Map.get(acc, entity_type) |> List.first()

        singular_entity = @entity_singular_map[entity_type]

        acc
        |> Map.delete(entity_type)
        |> Map.put(singular_entity, value)
      end)
    end)
  end

  defp entity_comments_query(:watchlist, entity_id) do
    from(
      comment in WatchlistComment,
      preload: [:comment, comment: :user]
    )
    |> maybe_add_entity_id_clause(:watchlist_id, entity_id)
  end

  defp entity_comments_query(:chart_configuration, entity_id) do
    from(
      comment in ChartConfigurationComment,
      preload: [:comment, comment: :user]
    )
    |> maybe_add_entity_id_clause(:chart_configuration_id, entity_id)
  end

  defp entity_comments_query(:dashboard, entity_id) do
    from(
      comment in DashboardComment,
      preload: [:comment, comment: :user]
    )
    |> maybe_add_entity_id_clause(:dashboard_id, entity_id)
  end

  defp entity_comments_query(:insight, entity_id) do
    from(comment in PostComment,
      preload: [:comment, comment: :user]
    )
    |> maybe_add_entity_id_clause(:post_id, entity_id)
  end

  defp entity_comments_query(:blockchain_address, entity_id) do
    from(comment in BlockchainAddressComment,
      preload: [:comment, comment: :user]
    )
    |> maybe_add_entity_id_clause(:blockchain_address_id, entity_id)
  end

  defp apply_cursor(query, %{type: :before, datetime: datetime}) do
    from(c in query, where: c.inserted_at <= ^(datetime |> DateTime.to_naive()))
  end

  defp apply_cursor(query, %{type: :after, datetime: datetime}) do
    from(c in query, where: c.inserted_at >= ^(datetime |> DateTime.to_naive()))
  end

  defp apply_cursor(query, _), do: query

  defp get_entity_data(entity_type, entity_id) do
    case Sanbase.Entity.by_id(entity_type, entity_id) do
      {:ok, entity} ->
        user_id = entity.user_id

        name =
          case entity do
            %{name: name} -> name
            %{title: title} -> title
            %{trigger: %{title: title}} -> title
            _ -> nil
          end

        %{entity_owner_user_id: user_id, entity_name: name}

      _ ->
        %{}
    end
  end
end
