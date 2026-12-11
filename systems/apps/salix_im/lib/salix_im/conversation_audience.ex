defmodule SalixIM.ConversationAudience do
  @moduledoc """
  Who can read one provider conversation, from live provider reads only:
  `:internal_only`, `:external_or_mixed` or `:unknown`.

  Comma for Teams asks it before it delegates a chat message to a member's
  Team Comma Workspace and before it reports a result back into that chat
  (`BridgeForTeams.TeamWorkspaceBridge`). Only `:internal_only` permits
  either. Nothing stored about the conversation or its people is trusted:
  every answer comes from the provider at the time of the call.

  * Slack: `conversations.info` must not be shared (`is_shared`,
    `is_ext_shared`, `is_org_shared` give `:external_or_mixed`). A direct
    message (`is_im`) has the one person it names in `user`. Any other
    conversation's complete member list (`conversations.members`, at most
    1,000) must be non-empty and at most 20 people. `users.info` must prove
    each one a member of the
    connect's own workspace or Enterprise Grid organization (bots included),
    not deactivated, not a guest and not a stranger. A guest, a stranger or a
    user of another workspace gives `:external_or_mixed`. Any other answer
    gives `:unknown`.
  * Feishu and Lark group chats: the live chat must say `external: false`
    (`true` gives `:external_or_mixed`, no answer gives `:unknown`) and its
    complete member list must be non-empty.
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
  @slack_user_limit 20
  @chat_member_page_size 100
  @chat_member_page_limit div(@member_limit, @chat_member_page_size)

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
    do: slack_people([user_id], &slack_placement(connect, &1))

  defp slack(connect, channel_id), do: verify_slack_channel(connect, channel_id)

  @doc """
  The audience of Slack conversation `channel_id` of `connect`, by the rules
  above, from live reads. `opts`: `:channels_only` (a direct or group direct
  message is `:unknown`), and the reads themselves for a caller that makes
  its own calls: `:fetch_channel` (`fn -> channel map | nil end`),
  `:fetch_members` (`fn -> {:ok, ids} | other end`) and `:lookup_user`
  (`fn user_id -> :internal | :external | other end`, by default
  `AudiencePlacement.lookup_user/2` with its one-minute cache).
  """
  @spec verify_slack_channel(map(), String.t(), keyword()) :: audience()
  def verify_slack_channel(connect, channel_id, opts \\ []) do
    fetch_channel =
      Keyword.get(opts, :fetch_channel, fn -> slack_channel(connect, channel_id) end)

    fetch_members =
      Keyword.get(opts, :fetch_members, fn -> slack_members(connect, channel_id) end)

    lookup_user = Keyword.get(opts, :lookup_user, &slack_placement(connect, &1))

    case fetch_channel.() do
      %{"id" => _} = channel ->
        cond do
          Enum.any?(~w(is_shared is_ext_shared is_org_shared), &(channel[&1] == true)) ->
            :external_or_mixed

          Keyword.get(opts, :channels_only, false) and
              (channel["is_im"] == true or channel["is_mpim"] == true) ->
            :unknown

          channel["is_im"] == true ->
            case channel["user"] do
              user when is_binary(user) -> slack_people([user], lookup_user)
              _no_person -> :unknown
            end

          true ->
            case fetch_members.() do
              {:ok, [_ | _] = members} -> slack_people(members, lookup_user)
              _incomplete_or_failed -> :unknown
            end
        end

      _unavailable ->
        :unknown
    end
  end

  defp slack_people(user_ids, lookup_user) do
    users = Enum.uniq(user_ids)

    if users == [] or length(users) > @slack_user_limit or not Enum.all?(users, &present?/1) do
      :unknown
    else
      placements = Enum.map(users, lookup_user)

      cond do
        :external in placements -> :external_or_mixed
        Enum.all?(placements, &(&1 == :internal)) -> :internal_only
        true -> :unknown
      end
    end
  end

  defp slack_placement(connect, user_id) do
    AudiencePlacement.lookup_user(connect, user_id)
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

  defp chat(api, connect, "@" <> open_id), do: directory_people(api, connect, [open_id])

  defp chat(api, connect, chat_id) do
    case read(api, connect, "/im/v1/chats/#{URI.encode(chat_id)}") do
      {:ok, %{"external" => true}} ->
        :external_or_mixed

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

  defp chat_members(api, connect, chat_id, page \\ 1, page_token \\ nil, seen \\ []) do
    params = %{
      member_id_type: "open_id",
      page_size: @chat_member_page_size,
      page_token: page_token
    }

    case read(api, connect, "/im/v1/chats/#{URI.encode(chat_id)}/members", params) do
      {:ok, %{"items" => items} = answer} when is_list(items) ->
        ids = Enum.map(items, &(is_map(&1) && &1["member_id"]))

        if Enum.all?(ids, &present?/1) do
          members = seen ++ ids
          next = answer["page_token"]

          cond do
            answer["has_more"] != true -> {:ok, Enum.uniq(members)}
            page >= @chat_member_page_limit -> :incomplete
            not present?(next) -> :incomplete
            true -> chat_members(api, connect, chat_id, page + 1, next, members)
          end
        else
          :incomplete
        end

      _other ->
        :error
    end
  end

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
