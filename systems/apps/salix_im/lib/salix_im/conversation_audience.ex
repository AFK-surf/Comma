defmodule SalixIM.ConversationAudience do
  @moduledoc """
  Who can read one provider conversation: `:internal_only`,
  `:external_or_mixed` or `:unknown`.

  Comma for Teams asks it before it delegates a chat message to a member's
  Team Comma Workspace and before it reports a result back into that chat
  (`BridgeForTeams.TeamWorkspaceBridge`). Only `:internal_only` permits
  either. Explicitly exempted chats (`trusted_internal_chat_ids`) are allowed
  directly (subject to `:channels_only` on Slack). Otherwise, conversation
  metadata and membership are read live from the provider, while Slack member
  placement uses a 60-second workspace directory cache (`users.list`) and a
  60-second single-user `users.info` cache.

  * Slack: `conversations.info` must not be shared (`is_shared`,
    `is_ext_shared`, `is_org_shared` give `:external_or_mixed` unless
    `trusted_external_user_ids` is configured and every active member is
    internal or trusted). A direct message (`is_im`) has the one person it
    names in `user`. Any other conversation's complete member list
    (`conversations.members`, at most 1,000) must be non-empty. Active
    members are resolved against a 60-second workspace directory cache from
    `users.list` (up to 5 pages of 1,000, TTL measured from fetch start) with
    bounded `users.info` fallback (at most 20 misses); deactivated accounts
    (`deleted: true`) are skipped in multi-member channels (an all-inactive
    channel or a DM with a deactivated user still gives `:unknown`). A guest,
    a stranger or a user of another workspace gives `:external_or_mixed`
    unless listed in `trusted_external_user_ids`. Any other answer gives
    `:unknown`.
  * Feishu and Lark group chats: the live chat must say `external: false`
    (`true` gives `:external_or_mixed` unless `trusted_external_user_ids` is
    configured and every member in the complete member list is same-tenant or
    explicitly trusted; no answer gives `:unknown`) and its complete member
    list must be non-empty.
  * Feishu and Lark private chats (`chat_mode: "p2p"`): the live chat's
    `external: false` is the proof. The member list is a group endpoint and
    is not asked.
  * A Slack direct scope named by its person (`@<user id>`) has that one
    member. A Feishu or Lark one (`@<open_id>`) has no chat to read: the
    tenant's Contacts directory (`/contact/v3/users/:open_id`) must return
    the person as an active user, else it gives `:unknown`.
  * Any other provider gives `:unknown`.

  A `users.info` answer that proves a placement is kept for one minute per
  connect generation and user, in a table of 4,096 fixed slots that
  `SalixIM.Application` owns. A failed or inconclusive answer is not kept.
  """

  require Logger

  alias SalixIM.Provider.Feishu.API, as: FeishuAPI
  alias SalixIM.Provider.Lark.API, as: LarkAPI
  alias SalixIM.Provider.Slack.API, as: SlackAPI
  alias SalixIM.Provider.Slack.AudiencePlacement
  alias SalixIM.ProviderConnects

  @type scope :: %{tenant_id: String.t(), group_id: String.t(), connect_id: String.t()}
  @type audience :: :internal_only | :external_or_mixed | :unknown

  @member_limit 1000
  @slack_fallback_user_limit 20
  @lark_member_directory_fallback_limit 10
  @chat_member_page_size 100
  @chat_member_page_limit div(@member_limit, @chat_member_page_size)

  @doc """
  Returns the trimmed, non-empty `trusted_internal_chat_ids` configured on `connect`.
  """
  @spec trusted_internal_chat_ids(map()) :: [String.t()]
  def trusted_internal_chat_ids(connect) when is_map(connect),
    do: normalize_id_list(connect["trusted_internal_chat_ids"])

  def trusted_internal_chat_ids(_connect), do: []

  @doc """
  Returns the trimmed, non-empty `trusted_external_user_ids` configured on `connect`.
  """
  @spec trusted_external_user_ids(map()) :: [String.t()]
  def trusted_external_user_ids(connect) when is_map(connect),
    do: normalize_id_list(connect["trusted_external_user_ids"])

  def trusted_external_user_ids(_connect), do: []

  @doc "Whether `chat_id` is explicitly exempted as an internal chat on `connect`."
  @spec trusted_internal_chat?(map(), String.t() | nil) :: boolean()
  def trusted_internal_chat?(connect, chat_id) when is_map(connect) and is_binary(chat_id) do
    id = String.trim(chat_id)
    id != "" and id in trusted_internal_chat_ids(connect)
  end

  def trusted_internal_chat?(_connect, _chat_id), do: false

  @doc "Whether `user_id` is explicitly exempted as a trusted external user on `connect`."
  @spec trusted_external_user?(map(), String.t() | nil) :: boolean()
  def trusted_external_user?(connect, user_id) when is_map(connect) and is_binary(user_id) do
    id = String.trim(user_id)
    id != "" and id in trusted_external_user_ids(connect)
  end

  def trusted_external_user?(_connect, _user_id), do: false

  defp normalize_id_list(ids) when is_list(ids) do
    ids
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_id_list(_ids), do: []

  @doc """
  The audience of conversation `scope_id` of the connect in `scope`.
  `{:error, :connect_unavailable}` when the connect is not an active connect
  of that Group and tenant.
  """
  @spec verify_conversation_audience(scope(), String.t()) ::
          {:ok, audience()} | {:error, :connect_unavailable}
  def verify_conversation_audience(
        %{tenant_id: tenant_id, group_id: group_id, connect_id: connect_id} = scope,
        scope_id
      )
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(connect_id) and connect_id != "" and is_binary(scope_id) do
    case connect(scope) do
      {:ok, connect} ->
        case String.trim(scope_id) do
          "" -> {:ok, :unknown}
          id -> {:ok, audience(connect, id)}
        end

      :error ->
        {:error, :connect_unavailable}
    end
  end

  def verify_conversation_audience(_scope, _scope_id), do: {:ok, :unknown}

  defp connect(scope) do
    case ProviderConnects.get_active_connect_by_id(scope.group_id, scope.connect_id) do
      {:ok, %{"tenant_id" => tenant_id} = connect} when tenant_id == scope.tenant_id ->
        {:ok, connect}

      _other ->
        :error
    end
  rescue
    _exception -> :error
  end

  defp audience(%{"provider" => "slack"} = connect, scope_id), do: slack(connect, scope_id)

  defp audience(%{"provider" => provider} = connect, scope_id)
       when provider in ["feishu", "lark"],
       do: chat(api(provider), connect, scope_id)

  defp audience(_connect, _scope_id), do: :unknown

  # ---------------------------------------------------------------------------
  # Slack
  # ---------------------------------------------------------------------------

  defp slack(connect, "@" <> user_id),
    do: slack_dm_person(connect, user_id, &slack_placement(connect, &1))

  defp slack(connect, channel_id), do: verify_slack_channel(connect, channel_id)

  @doc """
  The audience of Slack conversation `channel_id` of `connect`, by the rules
  above, from live reads. `opts`: `:channels_only` (a direct or group direct
  message is `:unknown`), and the reads themselves for a caller that makes
  its own calls: `:fetch_channel` (`fn -> channel map | nil end`),
  `:fetch_members` (`fn -> {:ok, ids} | other end`) and `:lookup_user`
  (`fn user_id -> :internal | :external | :inactive | other end`, by default
  `AudiencePlacement.workspace_directory/1` with bounded `users.info`
  fallback).
  """
  @spec verify_slack_channel(map(), String.t(), keyword()) :: audience()
  def verify_slack_channel(connect, channel_id, opts \\ []) do
    channels_only? = Keyword.get(opts, :channels_only, false)
    trusted_chat? = trusted_internal_chat?(connect, channel_id)
    trusted_users = trusted_external_user_ids(connect)

    if trusted_chat? and not channels_only? do
      :internal_only
    else
      fetch_channel =
        Keyword.get(opts, :fetch_channel, fn -> slack_channel(connect, channel_id) end)

      fetch_members =
        Keyword.get(opts, :fetch_members, fn -> slack_members(connect, channel_id) end)

      case fetch_channel.() do
        %{"id" => _} = channel ->
          cond do
            channels_only? and (channel["is_im"] == true or channel["is_mpim"] == true) ->
              :unknown

            trusted_chat? ->
              :internal_only

            trusted_users == [] and
                Enum.any?(~w(is_shared is_ext_shared is_org_shared), &(channel[&1] == true)) ->
              :external_or_mixed

            channel["is_im"] == true ->
              case channel["user"] do
                user when is_binary(user) ->
                  lookup_dm = Keyword.get(opts, :lookup_user, &slack_placement(connect, &1))
                  slack_dm_person(connect, user, lookup_dm)

                _no_person ->
                  :unknown
              end

            true ->
              case fetch_members.() do
                {:ok, [_ | _] = members} ->
                  slack_channel_members(connect, members, trusted_users, opts)

                _incomplete_or_failed ->
                  :unknown
              end
          end

        _unavailable ->
          :unknown
      end
    end
  end

  defp slack_dm_person(connect, user_id, lookup_user) do
    cond do
      not present?(user_id) ->
        :unknown

      trusted_external_user?(connect, user_id) ->
        :internal_only

      true ->
        case lookup_user.(user_id) do
          :internal -> :internal_only
          :external -> :external_or_mixed
          _other -> :unknown
        end
    end
  end

  defp slack_channel_members(connect, members, trusted_users, opts) do
    users = Enum.uniq(members)

    if users == [] or length(users) > @member_limit or not Enum.all?(users, &present?/1) do
      :unknown
    else
      trusted_set = MapSet.new(trusted_users)

      {trusted, unchecked} =
        Enum.split_with(users, &MapSet.member?(trusted_set, String.trim(&1)))

      case resolve_slack_channel_members(connect, unchecked, opts) do
        {:ok, unchecked_placements} ->
          placements = List.duplicate(:internal, length(trusted)) ++ unchecked_placements
          classify_channel_placements(placements)

        :unknown ->
          :unknown
      end
    end
  end

  defp resolve_slack_channel_members(_connect, [], _opts), do: {:ok, []}

  defp resolve_slack_channel_members(connect, unchecked, opts) do
    case Keyword.fetch(opts, :lookup_user) do
      {:ok, lookup_user} ->
        {:ok, Enum.map(unchecked, lookup_user)}

      :error ->
        case AudiencePlacement.workspace_directory(connect) do
          {:ok, directory} ->
            {hits, misses} = Enum.split_with(unchecked, &Map.has_key?(directory, &1))

            if length(misses) > @slack_fallback_user_limit do
              :unknown
            else
              hit_placements = Enum.map(hits, &Map.fetch!(directory, &1))
              miss_placements = Enum.map(misses, &slack_channel_member_placement(connect, &1))
              {:ok, hit_placements ++ miss_placements}
            end

          _unavailable ->
            if length(unchecked) <= @slack_fallback_user_limit do
              {:ok, Enum.map(unchecked, &slack_channel_member_placement(connect, &1))}
            else
              :unknown
            end
        end
    end
  end

  defp classify_channel_placements(placements) do
    active = Enum.reject(placements, &(&1 == :inactive))

    cond do
      :external in active -> :external_or_mixed
      active == [] -> :unknown
      Enum.all?(active, &(&1 == :internal)) -> :internal_only
      true -> :unknown
    end
  end

  defp slack_placement(connect, user_id) do
    AudiencePlacement.lookup_user(connect, user_id)
  rescue
    exception -> slack_failure("users.info", exception)
  catch
    _kind, _reason -> nil
  end

  defp slack_channel_member_placement(connect, user_id) do
    AudiencePlacement.lookup_channel_member(connect, user_id)
  rescue
    exception -> slack_failure("users.info", exception)
  catch
    _kind, _reason -> nil
  end

  defp slack_channel(connect, channel_id) do
    connect |> SlackAPI.installation() |> SlackAPI.conversation_info(channel_id)
  rescue
    exception -> slack_failure("conversations.info", exception)
  catch
    _kind, _reason -> nil
  end

  defp slack_members(connect, channel_id) do
    connect
    |> SlackAPI.installation()
    |> SlackAPI.conversation_members_complete(channel_id, @member_limit)
  rescue
    exception -> slack_failure("conversations.members", exception)
  catch
    _kind, _reason -> nil
  end

  defp slack_failure(method, exception) do
    Logger.debug("conversation audience: slack #{method} failed: #{Exception.message(exception)}")
    nil
  end

  # ---------------------------------------------------------------------------
  # Feishu and Lark (the same Open Platform API)
  # ---------------------------------------------------------------------------

  defp api("feishu"), do: FeishuAPI
  defp api("lark"), do: LarkAPI

  defp chat(api, connect, "@" <> open_id) do
    if trusted_external_user?(connect, open_id),
      do: :internal_only,
      else: directory_people(api, connect, [open_id])
  end

  defp chat(api, connect, chat_id) do
    if trusted_internal_chat?(connect, chat_id) do
      :internal_only
    else
      case read(api, connect, "/im/v1/chats/#{URI.encode(chat_id)}") do
        {:ok, %{"external" => true, "chat_mode" => "p2p"}} ->
          :external_or_mixed

        {:ok, %{"external" => true}} ->
          if external_lark_group_trusted?(connect, chat_id),
            do: :internal_only,
            else: :external_or_mixed

        {:ok, %{"external" => false, "chat_mode" => "p2p"}} ->
          :internal_only

        {:ok, %{"external" => false}} ->
          case chat_members(api, connect, chat_id) do
            {:ok, [_ | _]} -> :internal_only
            _incomplete_or_failed -> :unknown
          end

        _no_answer ->
          :unknown
      end
    end
  end

  @doc """
  Whether every member of an external Feishu or Lark group chat is either a
  same-tenant member (matched via each member item's `tenant_key` against
  `connect["tenant_key"]`, zero extra HTTP) or explicitly listed in
  `trusted_external_user_ids`.

  Only when `connect["tenant_key"]` or a member's `tenant_key` is missing does
  it fall back to `/contact/v3/users/:open_id`, strictly bounded to at most
  #{@lark_member_directory_fallback_limit} unresolved members; above that bound
  it fails closed (`false`) without fanning out.
  """
  @spec external_lark_group_trusted?(map(), String.t()) :: boolean()
  def external_lark_group_trusted?(%{"provider" => provider} = connect, chat_id)
      when provider in ["feishu", "lark"] and is_binary(chat_id) do
    trusted_users = trusted_external_user_ids(connect)

    if trusted_users == [] do
      false
    else
      api = api(provider)
      trusted_set = MapSet.new(trusted_users)
      connect_tenant = trim_text(connect["tenant_key"])

      case chat_member_entries(api, connect, chat_id) do
        {:ok, [_ | _] = members} ->
          classify_lark_external_members(api, connect, members, trusted_set, connect_tenant)

        _incomplete_or_failed ->
          false
      end
    end
  end

  def external_lark_group_trusted?(_connect, _chat_id), do: false

  defp classify_lark_external_members(api, connect, members, trusted_set, connect_tenant) do
    result =
      Enum.reduce_while(members, {:ok, []}, fn %{id: id, tenant_key: member_tenant},
                                               {:ok, needs_lookup} ->
        cond do
          MapSet.member?(trusted_set, String.trim(id)) ->
            {:cont, {:ok, needs_lookup}}

          connect_tenant != "" and member_tenant == connect_tenant ->
            {:cont, {:ok, needs_lookup}}

          connect_tenant != "" and member_tenant != "" and member_tenant != connect_tenant ->
            {:halt, :external}

          true ->
            {:cont, {:ok, [id | needs_lookup]}}
        end
      end)

    case result do
      :external ->
        false

      {:ok, []} ->
        true

      {:ok, needs_lookup} when length(needs_lookup) > @lark_member_directory_fallback_limit ->
        false

      {:ok, needs_lookup} ->
        Enum.all?(needs_lookup, &directory_member?(api, connect, &1))
    end
  end

  # A person named without a chat is internal only when the tenant's own
  # Contacts directory returns them as an active user. Feishu and Lark return
  # no user of another tenant there.
  defp directory_people(api, connect, open_ids) do
    people = Enum.uniq(open_ids)

    if people != [] and Enum.all?(people, &present?/1) and
         Enum.all?(people, &directory_member?(api, connect, &1)),
       do: :internal_only,
       else: :unknown
  end

  defp directory_member?(api, connect, open_id) do
    case read(api, connect, "/contact/v3/users/#{URI.encode(open_id)}", %{user_id_type: "open_id"}) do
      {:ok, %{"user" => %{"open_id" => ^open_id} = user}} -> active?(user["status"])
      _other -> false
    end
  end

  defp active?(%{} = status) do
    not Enum.any?(~w(is_frozen is_resigned is_exited is_unjoin), &(status[&1] == true))
  end

  defp active?(_status), do: false

  defp chat_members(api, connect, chat_id) do
    case chat_member_entries(api, connect, chat_id) do
      {:ok, entries} -> {:ok, Enum.map(entries, & &1.id)}
      other -> other
    end
  end

  defp chat_member_entries(
         api,
         connect,
         chat_id,
         page \\ 1,
         page_token \\ nil,
         seen \\ [],
         expected_total \\ nil
       ) do
    params = %{
      member_id_type: "open_id",
      page_size: @chat_member_page_size,
      page_token: page_token
    }

    case read(api, connect, "/im/v1/chats/#{URI.encode(chat_id)}/members", params) do
      {:ok, %{"items" => items} = answer} when is_list(items) ->
        entries =
          Enum.map(items, fn
            %{"member_id" => id} = item ->
              %{id: id, tenant_key: trim_text(item["tenant_key"])}

            _other ->
              %{id: nil, tenant_key: ""}
          end)

        with true <- answer["trigger_security_conf_limit"] != true,
             true <- Enum.all?(entries, &present?(&1.id)),
             {:ok, next_total} <- merge_member_total(expected_total, answer["member_total"]) do
          members = seen ++ entries
          next = answer["page_token"]

          case answer["has_more"] do
            false ->
              unique = Enum.uniq_by(members, & &1.id)

              if is_integer(next_total) and length(unique) < next_total,
                do: :incomplete,
                else: {:ok, unique}

            true ->
              cond do
                page >= @chat_member_page_limit ->
                  :incomplete

                not present?(next) ->
                  :incomplete

                true ->
                  chat_member_entries(api, connect, chat_id, page + 1, next, members, next_total)
              end

            _missing_or_non_boolean ->
              :incomplete
          end
        else
          _incomplete ->
            :incomplete
        end

      _other ->
        :error
    end
  end

  defp merge_member_total(expected_total, nil), do: {:ok, expected_total}

  defp merge_member_total(nil, page_total) when is_integer(page_total) and page_total >= 0,
    do: {:ok, page_total}

  defp merge_member_total(expected_total, page_total)
       when is_integer(expected_total) and is_integer(page_total) and page_total >= 0 do
    if page_total == expected_total, do: {:ok, expected_total}, else: :incomplete
  end

  defp merge_member_total(_expected_total, _invalid), do: :incomplete

  defp trim_text(value) when is_binary(value), do: String.trim(value)
  defp trim_text(_value), do: ""

  defp read(api, connect, path, params \\ %{}) do
    api.get(connect, path, params)
  rescue
    exception ->
      Logger.debug(
        "conversation audience: #{inspect(api)} read failed: #{Exception.message(exception)}"
      )

      :error
  catch
    _kind, _reason -> :error
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
