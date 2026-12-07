defmodule BridgeForTeams.WorkVisibility do
  @moduledoc """
  Who made a Swarm's timed work (its Schedules and Background Loops), and
  who may read it, for the CFT dashboard. One rule for both.

  ## Kind

  An item a person asked for in a chat is `"personal"` when that chat is
  private (`origin_chat.private` is `true`: a chat with the bot or a closed
  group, recorded by `SalixAgent.OriginChat`), `"enterprise"` when the chat
  is shared, and `"unknown"` when the item records no chat (made before
  chats were recorded). Items the dashboard, a Task or meeting preparation
  made are `"enterprise"`.

  ## Who reads what

  A Swarm admin reads every item. A member reads `"enterprise"` items and
  their own; of another person's `"personal"` or `"unknown"` item they read
  only that it is that person's private item (`mask/2`): no text, time,
  recurrence, target or email. An `"unknown"` item fails closed because a
  private one made public cannot be taken back.

  ## Creator

  A creator is the encoded principal the item records (`ifc_creator` on a
  Schedule, `creator` on a Loop): `provider_user|<connect>|<user>` or
  `comma_user|<id>`. `describe_creators/3` names them; `own?/3` decides
  whether the viewer made the item by stable ids first (the Comma account
  linked to the member, the Slack user and Feishu/Lark open ids the member
  linked for their daily brief) and by email only when no id is known.
  """

  import Ecto.Query, only: [from: 2]

  alias BridgeForTeams.{Accounts, ChatIdentity, Repo}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{DailyBriefMember, Project}

  @creator_ids_per_connect 50
  # The dashboard waits this long for names; a directory that answers later
  # leaves its people unnamed on this load.
  @creator_lookup_ms 6_000

  @type viewer :: %{
          admin?: boolean(),
          user_id: String.t() | nil,
          email: String.t() | nil,
          provider_user_ids: MapSet.t(String.t())
        }

  @doc """
  The viewer of a Swarm's dashboard: whether they administer it, and the
  chat user ids the member linked (`daily_brief_members`: Slack user,
  Feishu/Lark open ids in every app). One indexed read of the org's rows for
  that user.
  """
  @spec viewer(Ecto.UUID.t(), map(), String.t()) :: viewer()
  def viewer(org_id, user, role) do
    ids =
      from(m in DailyBriefMember,
        where: m.org_id == ^org_id and m.user_id == ^user.id,
        select: {m.slack_user_id, m.open_id, m.app_open_ids}
      )
      |> Repo.all()
      |> Enum.flat_map(fn {slack, open_id, app_open_ids} ->
        [slack, open_id | Map.values(app_open_ids || %{})]
      end)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    %{
      admin?: role == "admin",
      user_id: user.id,
      email: user.email,
      provider_user_ids: MapSet.new(ids)
    }
  end

  @doc "The kind of an item from its source and the chat it was asked in."
  @spec kind(String.t(), map() | nil) :: String.t()
  def kind(source, origin_chat) when source in ["chat", "loop"] do
    case origin_chat do
      %{"private" => true} -> "personal"
      %{"private" => false} -> "enterprise"
      _unrecorded -> "unknown"
    end
  end

  def kind(_source, _origin_chat), do: "enterprise"

  @doc "Whether `viewer` reads only that the item exists and whose it is."
  @spec masked?(String.t(), String.t() | nil, map(), viewer()) :: boolean()
  def masked?(_kind, _principal, _creators, %{admin?: true}), do: false
  def masked?("enterprise", _principal, _creators, _viewer), do: false
  def masked?(_kind, principal, creators, viewer), do: not own?(principal, creators, viewer)

  @doc "Whether `viewer` manages the item: a swarm admin, or the person who asked for it."
  @spec manages?(String.t() | nil, map(), viewer()) :: boolean()
  def manages?(_principal, _creators, %{admin?: true}), do: true
  def manages?(principal, creators, viewer), do: own?(principal, creators, viewer)

  @doc """
  Whether `viewer` made the item `principal` names: the user part of a chat
  principal is one of the viewer's linked ids, or a Comma principal is the
  account linked to them; by email only when no id decides.
  """
  @spec own?(String.t() | nil, map(), viewer()) :: boolean()
  def own?(principal, creators, viewer) when is_binary(principal) do
    case String.split(principal, "|") do
      ["provider_user", _connect, user] ->
        MapSet.member?(viewer.provider_user_ids, user) or
          same_email?(creators[principal], viewer)

      ["comma_user", _id] ->
        match?(%{"user_id" => id} when id == viewer.user_id, creators[principal])

      _other ->
        false
    end
  end

  def own?(_principal, _creators, _viewer), do: false

  defp same_email?(%{"email" => email}, %{email: viewer_email})
       when is_binary(email) and is_binary(viewer_email),
       do: String.downcase(email) == String.downcase(viewer_email)

  defp same_email?(_creator, _viewer), do: false

  @doc """
  What a masked item shows: its id, kind and that it is private, its agent
  (and the agent's page), and its maker's name; every other field is left
  out.
  """
  @spec mask(map()) :: map()
  def mask(public) do
    creator =
      case public["creator"] do
        %{} = creator -> Map.put(creator, "email", nil)
        other -> other
      end

    public
    |> Map.take(["id", "type", "kind", "target", "agent_name", "href", "project", "swarm_name"])
    |> Map.merge(%{"private" => true, "creator" => creator})
  end

  @doc "A creator as the dashboard shows it, or `nil` for an item nobody asked for."
  @spec public_creator(String.t() | nil, map()) :: map() | nil
  def public_creator(principal, creators) when is_binary(principal) do
    kind = if String.starts_with?(principal, "comma_user|"), do: "comma", else: "chat"

    case creators[principal] do
      %{} = person -> %{"name" => person["name"], "email" => person["email"], "kind" => kind}
      nil -> %{"name" => nil, "email" => nil, "kind" => kind}
    end
  end

  def public_creator(_principal, _creators), do: nil

  @doc """
  Name and email of the people `principals` name, keyed by principal. A chat
  user is described by the directory of the connect they wrote from, at most
  #{@creator_ids_per_connect} people a connect, one directory read for each
  connect, the connects at the same time, waiting at most
  #{@creator_lookup_ms} ms; a Comma user is the organization member their
  Comma account is linked to (with that member's `user_id`). A principal
  nobody answers for is left out.
  """
  @spec describe_creators(Project.t(), String.t() | nil, [String.t() | nil]) :: %{
          String.t() => map()
        }
  def describe_creators(%Project{} = project, tenant_id, principals) when is_list(principals) do
    {provider_users, comma_users} =
      principals
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.reduce({%{}, []}, fn principal, {providers, comma} ->
        case String.split(principal, "|") do
          ["provider_user", connect, user] when connect != "" and user != "" ->
            {Map.update(providers, connect, [user], &[user | &1]), comma}

          ["comma_user", user] when user != "" ->
            {providers, [user | comma]}

          _other ->
            {providers, comma}
        end
      end)

    Map.merge(
      describe_provider_creators(project, tenant_id, provider_users),
      describe_comma_creators(project, comma_users)
    )
  end

  defp describe_provider_creators(_project, _tenant_id, providers) when providers == %{},
    do: %{}

  defp describe_provider_creators(%Project{salix_group_id: group_id}, tenant_id, providers)
       when is_binary(tenant_id) and is_binary(group_id) do
    client = Client.impl()

    if Code.ensure_loaded?(client) and function_exported?(client, :data_policy_describe_people, 4) do
      providers
      |> SystemsClock.async_stream(
        fn {connect, users} ->
          ids = users |> Enum.reverse() |> Enum.take(@creator_ids_per_connect)

          case client.data_policy_describe_people(tenant_id, group_id, connect, ids) do
            {:ok, %{} = people} -> creator_people(connect, people)
            _unavailable -> %{}
          end
        end,
        max_concurrency: 4,
        timeout: @creator_lookup_ms,
        on_timeout: :kill_task
      )
      |> Enum.reduce(%{}, fn
        {:ok, people}, acc -> Map.merge(acc, people)
        _failed, acc -> acc
      end)
    else
      %{}
    end
  end

  defp describe_provider_creators(_project, _tenant_id, _providers), do: %{}

  defp creator_people(connect, people) do
    for {id, %{} = person} <- people, into: %{} do
      {"provider_user|#{connect}|#{id}",
       %{"name" => present_text(person["name"]), "email" => present_text(person["email"])}}
    end
  end

  defp describe_comma_creators(_project, []), do: %{}

  defp describe_comma_creators(%Project{org_id: org_id}, comma_users) do
    for comma_user <- Enum.take(comma_users, @creator_ids_per_connect),
        member_id = ChatIdentity.linked_member(org_id, comma_user),
        is_binary(member_id),
        {:ok, user} <- [Accounts.get_user(member_id)],
        into: %{} do
      {"comma_user|#{comma_user}",
       %{
         "name" => present_text(user.name),
         "email" => present_text(user.email),
         "user_id" => user.id
       }}
    end
  end

  defp present_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp present_text(_value), do: nil
end
