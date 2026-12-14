defmodule SalixIM.OperatorAudience do
  @moduledoc """
  Single-source audience gate for AI colleague (`operator`) Groups.

  Policy: once added to a group/channel, the AI colleague is allowed to
  participate in that group/channel (even when guests or external members are
  present), but external users are never allowed to communicate directly with
  the AI colleague (inbound, group triage, or outbound DMs/invitations).

  Only Groups marked `"operator" => true` on their server-side Group record are
  subject to this gate; ordinary Swarms pass through with zero behavior change
  and zero extra provider reads. If the Group record itself cannot be read,
  every gate fails closed rather than guessing an ordinary Swarm.

  Every gate (inbound, group triage, outbound) shares the same three-valued
  audience classifier: `:internal_only | :external | :unknown`. Only
  `:internal_only` is admitted; `:external` and `:unknown` fail closed.

  * **Slack (Operator path)**:
    - Inbound (`admit_inbound` / `admit_connect_inbound`): verifies the sender
      live via `users.info` without the 60-second positive placement cache
      (`classify_slack_user/3`). Missing `user_id` (including direct webhooks
      with `app_authored == true` and no valid `user_id`), guests
      (`is_restricted`, `is_ultra_restricted`, `is_stranger`), deleted, or
      invited users fail closed. Only top-level Slack channel `message`
      handoffs originating from `GroupTriage` (`im_provider:slack:<connect_id>:triage:<batch_id>`)
      with `app_authored == true` may be verified via
      `classify_slack_app_sender/3` (live `users.info` for modern apps with a
      `U…`/`W…` bot user ID, or live `bots.info` plus unshared-channel
      verification for classic `B…` webhooks).
    - Outbound / delivery (`authorize_outbound` / `authorize_delivery`):
      direct person targets (`slack.send_dm`, `slack.invite_users`,
      `slack.set_canvas_access`) verify each user live via `users.info`.
      Channel targets call `conversations.info`: 1:1 DMs (`is_im == true`)
      verify `channel["user"]` live; multi-party DMs (`is_mpim == true`) verify
      every member live; regular public/private channels (`is_channel == true`
      or `is_group == true`, non-DM/non-MPIM) are admitted directly without
      scanning members. API failures fail closed as `:unknown`.
  * **Feishu / Lark**:
    - Inbound (`admit_inbound` and `LarkSuiteInboundGate`): verifies the
      sender's tenant matches the connect's tenant and verifies the sender's
      `open_id` live against the tenant directory (`classify_lark_person/4`,
      requiring an explicitly activated, non-frozen/resigned/exited/unjoined
      status). `chat_presence` events pass.
    - Outbound / delivery (`authorize_outbound`, `authorize_delivery`,
      `LarkSuiteProgressCardClient`): direct person targets verify each user
      live via `classify_lark_person/4`. Chat targets call
      `GET /im/v1/chats/:chat_id`: 1:1 DMs (`chat_mode == "p2p"`) require
      `external == false`; group chats (`chat_mode != "p2p"`) are admitted
      directly regardless of `external`. API failures fail closed as `:unknown`.
  * **Other managed providers** (Telegram, WeCom, QQ, WeChat, LINE, Signal,
    iMessage, Voice): no enterprise audience proof exists in the shared
    classifier, so Operators always classify them as `:unknown` (fail-closed).
  """

  require Logger

  alias SalixIM.{GroupDirectory, Provider, ProviderConnects}
  alias SalixIM.Provider.Feishu.API, as: FeishuAPI
  alias SalixIM.Provider.Lark.API, as: LarkAPI
  alias SalixIM.Provider.OperationRegistry
  alias SalixIM.Provider.Slack.API, as: SlackAPI
  alias SalixIM.Provider.Slack.AudiencePlacement

  @type audience :: :internal_only | :external | :unknown
  @type ignore_reason :: :external_chat | :audience_unknown

  @member_limit 1000
  @slack_user_lookup_concurrency 8
  @slack_user_id_regex ~r/\A[UW][A-Z0-9]{2,30}\z/
  @slack_bot_id_regex ~r/\AB[A-Z0-9]{2,30}\z/

  @managed_im_providers ~w(slack feishu lark telegram wecom qq wechat line signal imessage voice discord)

  @read_media_apis MapSet.new(~w(
    slack.fetch_file
    feishu.fetch_message_resource
    feishu.fetch_doc_media
    feishu.fetch_minute_media
    lark.fetch_doc_media
    lark.fetch_minute_media
    qq.fetch_file
  ))

  # Workspace document/minute/table/calendar writes that do not write into an
  # IM conversation. Any unknown IM operation fails closed.
  @non_im_workspace_apis MapSet.new(~w(
    slack.edit_canvas
    slack.delete_canvas
    slack.delete_canvas_access
    feishu.create_doc
    feishu.update_doc
    feishu.insert_doc_media
    feishu.add_doc_comment
    feishu.reply_doc_comment
    feishu.resolve_doc_comment
    feishu.share_doc
    feishu.request_doc_access
    feishu.remove_doc_member
    feishu.update_doc_link_share
    feishu.delete_doc
    feishu.request_minute_access
    feishu.create_bitable_record
    feishu.update_bitable_record
    feishu.delete_bitable_record
    feishu.create_calendar_event
    feishu.update_calendar_event
    feishu.delete_calendar_event
    feishu.reply_calendar_event
    lark.create_doc
    lark.update_doc
    lark.insert_doc_media
    lark.add_doc_comment
    lark.reply_doc_comment
    lark.resolve_doc_comment
    lark.share_doc
    lark.request_doc_access
    lark.remove_doc_member
    lark.update_doc_link_share
    lark.delete_doc
    lark.request_minute_access
    lark.create_bitable_record
    lark.update_bitable_record
    lark.delete_bitable_record
    lark.create_calendar_event
    lark.update_calendar_event
    lark.delete_calendar_event
    lark.reply_calendar_event
  ))

  @slack_channel_write_apis MapSet.new(~w(
    slack.post_message
    slack.reply_message
    slack.post_channel_message
    slack.update_message
    slack.delete_message
    slack.add_reaction
    slack.pin_message
    slack.unpin_message
    slack.set_channel_topic
    slack.set_channel_purpose
    slack.add_bookmark
    slack.join_channel
    slack.post_task_card
    slack.post_map_card
    slack.post_stock_card
    slack.post_weather_card
    slack.bind_thread_to_task
    slack.leave_thread
  ))

  @lark_suite_message_target_apis MapSet.new(~w(
    feishu.reply_text
    feishu.reply_file
    feishu.update_message
    feishu.delete_message
    feishu.add_reaction
    feishu.remove_reaction
    feishu.pin_message
    feishu.unpin_message
    lark.update_message
    lark.delete_message
    lark.add_reaction
    lark.remove_reaction
    lark.pin_message
    lark.unpin_message
  ))

  @lark_suite_chat_target_apis MapSet.new(~w(
    feishu.post_task_card
    feishu.bind_thread_to_task
    feishu.leave_thread
    feishu.join_chat
    lark.post_task_card
    lark.bind_thread_to_task
    lark.leave_thread
    lark.join_chat
  ))

  # ---------------------------------------------------------------------------
  # Group flag helpers
  # ---------------------------------------------------------------------------

  @doc "Returns true only when the server-side Group record carries `\"operator\" => true`."
  @spec operator_group_record?(term()) :: boolean()
  def operator_group_record?(%{"operator" => true}), do: true
  def operator_group_record?(_group), do: false

  @doc """
  Reads the canonical Group record to determine whether the Operator gate
  applies. Returns `{:ok, true, group}`, `{:ok, false, group}`, or
  `{:error, reason}` (callers must fail closed on error).
  """
  @spec fetch_group_operator_status(String.t(), String.t() | nil) ::
          {:ok, boolean(), map()} | {:error, term()}
  def fetch_group_operator_status(group_id, tenant_id \\ nil) do
    case GroupDirectory.get_group(group_id, tenant_id) do
      {:ok, group} -> {:ok, operator_group_record?(group), group}
      {:error, _reason} = error -> error
    end
  end

  @doc "Maps a three-valued audience result to an ignore reason atom."
  @spec ignore_reason(audience()) :: ignore_reason()
  def ignore_reason(:external), do: :external_chat
  def ignore_reason(_unknown), do: :audience_unknown

  @doc "Maps a three-valued audience result to a group-triage reason_code string."
  @spec triage_reason_code(audience()) :: String.t()
  def triage_reason_code(:external), do: "external_chat"
  def triage_reason_code(_unknown), do: "audience_unknown"

  # ---------------------------------------------------------------------------
  # Core three-valued classifier
  # ---------------------------------------------------------------------------

  @doc """
  Classifies one conversation (or `@user` target) of `connect` as
  `:internal_only | :external | :unknown`.

  Optional test/adapter read overrides in `opts`:
  * Slack: `:fetch_channel`, `:fetch_members`, `:lookup_user`, `:channels_only`,
    `:sender_user_id`
  * Feishu / Lark: `:fetch_chat`, `:fetch_members`
  """
  @spec classify_conversation(map(), String.t(), keyword()) :: audience()
  def classify_conversation(connect, scope_id, opts \\ [])

  def classify_conversation(%{"provider" => "slack"} = connect, scope_id, opts)
      when is_binary(scope_id) do
    case String.trim(scope_id) do
      "" -> :unknown
      "@" <> user_id -> classify_slack_user(connect, user_id, opts)
      channel_id -> classify_slack_channel(connect, channel_id, opts)
    end
  end

  def classify_conversation(%{"provider" => provider} = connect, scope_id, opts)
      when provider in ["feishu", "lark"] and is_binary(scope_id) do
    case String.trim(scope_id) do
      "" -> :unknown
      "@" <> open_id -> classify_lark_person(api(provider), connect, "open_id", open_id, opts)
      chat_id -> classify_lark_chat(api(provider), connect, chat_id, opts)
    end
  end

  def classify_conversation(_connect, _scope_id, _opts), do: :unknown

  @doc "Classifies a single Slack user live (never using the 60-second positive cache)."
  @spec classify_slack_user(map(), String.t(), keyword()) :: audience()
  def classify_slack_user(connect, user_id, opts \\ [])

  def classify_slack_user(connect, user_id, opts) when is_map(connect) and is_binary(user_id) do
    user_id = String.trim(user_id)
    deadline_ms = Keyword.get(opts, :deadline_ms)

    if user_id == "" do
      :unknown
    else
      lookup_user =
        Keyword.get(opts, :lookup_user, &live_slack_placement(connect, &1, deadline_ms))

      case lookup_user.(user_id) do
        :internal -> :internal_only
        :external -> :external
        _other -> :unknown
      end
    end
  end

  def classify_slack_user(_connect, _user_id, _opts), do: :unknown

  @doc "Classifies a list of Slack users live (never using the 60-second positive cache)."
  @spec classify_slack_users(map(), [String.t()], keyword()) :: audience()
  def classify_slack_users(connect, user_ids, opts \\ [])

  def classify_slack_users(connect, user_ids, opts)
      when is_map(connect) and is_list(user_ids) do
    deadline_ms = Keyword.get(opts, :deadline_ms)

    lookup_user =
      Keyword.get(opts, :lookup_user, &live_slack_placement(connect, &1, deadline_ms))

    classify_slack_people(user_ids, lookup_user, deadline_ms)
  end

  def classify_slack_users(_connect, _user_ids, _opts), do: :unknown

  @doc """
  Classifies a Slack bot/app sender live (never using a positive cache) for
  Operator group triage and triage-to-Router handoffs.

  `app_info` accepts optional `:bot_id`, `:bot_user_id`, `:bot_team_id`, and
  `:channel_id` (atom or string keys). Non-Enterprise-Grid team mismatches fast-fail
  as `:external`; event-supplied matching `bot_team_id` is never treated as
  positive proof. Modern apps with a `U…`/`W…` `bot_user_id` delegate to
  `classify_slack_user/3`. Classic `B…` webhooks verify live via `bots.info`
  and, when `bots.info` returns neither a `user_id` nor a matching `team_id`,
  require the target channel to be an unshared regular channel of the workspace.
  """
  @spec classify_slack_app_sender(map(), map(), keyword()) :: audience()
  def classify_slack_app_sender(connect, app_info, opts \\ [])

  def classify_slack_app_sender(connect, app_info, opts)
      when is_map(connect) and is_map(app_info) do
    bot_id = app_field(app_info, :bot_id, "bot_id")
    bot_user_id = app_field(app_info, :bot_user_id, "bot_user_id")
    bot_team_id = app_field(app_info, :bot_team_id, "bot_team_id")
    channel_id = app_field(app_info, :channel_id, "channel_id")

    workspace_id = trim(connect["workspace_id"])
    enterprise_id = trim(connect["enterprise_id"])

    cond do
      enterprise_id == "" and workspace_id != "" and bot_team_id != "" and
          bot_team_id != workspace_id ->
        :external

      Regex.match?(@slack_user_id_regex, bot_user_id) ->
        classify_slack_user(connect, bot_user_id, opts)

      Regex.match?(@slack_bot_id_regex, bot_id) ->
        classify_slack_classic_bot(
          connect,
          bot_id,
          channel_id,
          workspace_id,
          enterprise_id,
          opts
        )

      true ->
        :unknown
    end
  end

  def classify_slack_app_sender(_connect, _app_info, _opts), do: :unknown

  defp classify_slack_classic_bot(connect, bot_id, channel_id, workspace_id, enterprise_id, opts) do
    deadline_ms = Keyword.get(opts, :deadline_ms)
    lookup_bot = Keyword.get(opts, :lookup_bot, &live_slack_bot(connect, &1, deadline_ms))

    case lookup_bot.(bot_id) do
      {:ok, %{"id" => ^bot_id} = bot} ->
        resolved_user_id = trim(bot["user_id"])
        resolved_team_id = trim(bot["team_id"])

        cond do
          bot["deleted"] == true ->
            :unknown

          Regex.match?(@slack_user_id_regex, resolved_user_id) ->
            classify_slack_user(connect, resolved_user_id, opts)

          resolved_team_id != "" and workspace_id != "" and resolved_team_id == workspace_id ->
            :internal_only

          resolved_team_id != "" and workspace_id != "" and resolved_team_id != workspace_id ->
            if(enterprise_id == "", do: :external, else: :unknown)

          resolved_team_id == "" ->
            classify_slack_unshared_channel(connect, channel_id, opts)

          true ->
            :unknown
        end

      _unavailable_or_mismatch ->
        :unknown
    end
  end

  defp classify_slack_unshared_channel(_connect, "", _opts), do: :unknown

  defp classify_slack_unshared_channel(connect, channel_id, opts) do
    deadline_ms = Keyword.get(opts, :deadline_ms)

    fetch_channel =
      Keyword.get(opts, :fetch_channel, fn -> slack_channel(connect, channel_id, deadline_ms) end)

    case fetch_channel.() do
      %{"id" => _} = channel ->
        if (channel["is_channel"] == true or channel["is_group"] == true) and
             channel["is_im"] != true and channel["is_mpim"] != true and
             channel["is_ext_shared"] == false and channel["is_shared"] == false and
             channel["is_org_shared"] == false do
          :internal_only
        else
          :unknown
        end

      _unavailable ->
        :unknown
    end
  end

  defp app_field(map, atom_key, string_key) do
    case Map.fetch(map, atom_key) do
      {:ok, val} when not is_nil(val) -> trim(val)
      _ -> trim(Map.get(map, string_key))
    end
  end

  @doc """
  Classifies a Slack channel / MPIM / DM for an Operator Group outbound or
  delivery target.

  Regular public/private channels (`is_channel == true` or `is_group == true`,
  non-DM/non-MPIM) are admitted directly without scanning members. 1:1 DMs
  (`is_im == true`) verify `channel["user"]` live; MPIMs (`is_mpim == true`)
  verify every member live. Unavailable `conversations.info` fails closed as
  `:unknown`.
  """
  @spec classify_slack_channel(map(), String.t(), keyword()) :: audience()
  def classify_slack_channel(connect, channel_id, opts \\ []) do
    deadline_ms = Keyword.get(opts, :deadline_ms)

    fetch_channel =
      Keyword.get(opts, :fetch_channel, fn -> slack_channel(connect, channel_id, deadline_ms) end)

    fetch_members =
      Keyword.get(opts, :fetch_members, fn -> slack_members(connect, channel_id, deadline_ms) end)

    lookup_user = Keyword.get(opts, :lookup_user, &live_slack_placement(connect, &1, deadline_ms))

    case fetch_channel.() do
      %{"id" => _} = channel ->
        cond do
          Keyword.get(opts, :channels_only, false) and
              (channel["is_im"] == true or channel["is_mpim"] == true) ->
            :unknown

          channel["is_im"] == true ->
            case trim(channel["user"]) do
              "" -> :unknown
              peer_id -> classify_slack_people([peer_id], lookup_user, deadline_ms)
            end

          channel["is_mpim"] == true ->
            case fetch_members.() do
              {:ok, [_ | _] = members} ->
                classify_slack_people(members, lookup_user, deadline_ms)

              _incomplete_or_failed ->
                :unknown
            end

          channel["is_channel"] == true or channel["is_group"] == true ->
            :internal_only

          true ->
            :unknown
        end

      _unavailable ->
        :unknown
    end
  end

  @slack_user_chunk_timeout_ms 5_000

  defp classify_slack_people([user_id], lookup_user, deadline_ms) do
    cond do
      is_integer(deadline_ms) and SystemsClock.monotonic_time(:millisecond) >= deadline_ms ->
        :unknown

      present?(user_id) ->
        case lookup_user.(user_id) do
          :internal -> :internal_only
          :external -> :external
          _unknown_or_error -> :unknown
        end

      true ->
        :unknown
    end
  end

  defp classify_slack_people(user_ids, lookup_user, deadline_ms) do
    users = Enum.uniq(user_ids)

    cond do
      users == [] or length(users) > @member_limit or not Enum.all?(users, &present?/1) ->
        :unknown

      length(users) == 1 ->
        classify_slack_people(users, lookup_user, deadline_ms)

      true ->
        users
        |> Enum.chunk_every(@slack_user_lookup_concurrency)
        |> Enum.reduce_while(:internal_only, fn chunk, _acc ->
          if is_integer(deadline_ms) and SystemsClock.monotonic_time(:millisecond) >= deadline_ms do
            {:halt, :unknown}
          else
            tasks =
              Enum.map(chunk, fn uid ->
                SystemsRuntime.Task.async(fn ->
                  try do
                    lookup_user.(uid)
                  rescue
                    _ -> :error
                  catch
                    _kind, _reason -> :error
                  end
                end)
              end)

            chunk_deadline =
              case deadline_ms do
                ms when is_integer(ms) -> ms
                _ -> SystemsClock.monotonic_time(:millisecond) + @slack_user_chunk_timeout_ms
              end

            results = await_slack_user_chunk(tasks, chunk_deadline)

            cond do
              :external in results -> {:halt, :external}
              Enum.all?(results, &(&1 == :internal)) -> {:cont, :internal_only}
              true -> {:halt, :unknown}
            end
          end
        end)
    end
  end

  defp await_slack_user_chunk(tasks, chunk_deadline) do
    Enum.map(tasks, fn task ->
      remaining = max(0, chunk_deadline - SystemsClock.monotonic_time(:millisecond))

      case SystemsClock.yield(task, remaining) do
        {:ok, result} ->
          result

        {:exit, _reason} ->
          :error

        nil ->
          case SystemsRuntime.Task.shutdown(task, :brutal_kill) do
            {:ok, result} -> result
            _ -> :timeout
          end
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Inbound gate (Gate 1)
  # ---------------------------------------------------------------------------

  @doc """
  Admits or rejects one inbound IM event for `group` before Router/Task routing
  or any visible provider side effect.

  Returns `:ok` for non-operator Groups, or when the sender is proven
  `:internal_only` (Slack live `users.info`; Feishu/Lark same tenant + live
  active directory user). Returns
  `{:error, {:ignored, :external_chat | :audience_unknown}}` otherwise.
  """
  @spec admit_inbound(map(), map(), String.t(), keyword()) ::
          :ok | {:error, {:ignored, ignore_reason()}}
  def admit_inbound(group, metadata, source_message_id, opts \\ [])

  def admit_inbound(%{"operator" => true} = group, metadata, source_message_id, opts)
      when is_map(metadata) do
    provider = trim(metadata["provider"])

    if provider in @managed_im_providers do
      with {:ok, connect} <- resolve_inbound_connect(group, provider, metadata, opts),
           :ok <- verify_inbound_sender(provider, connect, metadata, opts) do
        admit_inbound_sender(provider, connect, metadata, source_message_id, opts)
      else
        {:error, {:ignored, _reason}} = ignored -> ignored
        _unavailable -> {:error, {:ignored, :audience_unknown}}
      end
    else
      :ok
    end
  end

  def admit_inbound(_group, _metadata, _source_message_id, _opts), do: :ok

  defp admit_inbound_sender("slack", connect, metadata, source_message_id, opts) do
    sender_id = slack_inbound_sender_id(metadata)
    event_type = trim(metadata["event_type"])

    cond do
      sender_id != "" ->
        case classify_slack_user(connect, sender_id, opts) do
          :internal_only -> :ok
          other -> {:error, {:ignored, ignore_reason(other)}}
        end

      slack_triage_app_handoff?(connect, metadata, source_message_id) ->
        app_info = %{
          bot_id: metadata["source_bot_id"],
          bot_user_id: metadata["source_bot_user_id"],
          bot_team_id: metadata["source_bot_team_id"],
          channel_id: metadata["channel_id"]
        }

        case classify_slack_app_sender(connect, app_info, opts) do
          :internal_only -> :ok
          other -> {:error, {:ignored, ignore_reason(other)}}
        end

      event_type in ["channel_created", "member_joined_channel"] ->
        actor_id =
          [metadata["inviter_user_id"], metadata["creator_user_id"]]
          |> Enum.map(&trim/1)
          |> Enum.find("", &(&1 != ""))

        if actor_id == "" do
          :ok
        else
          case classify_slack_user(connect, actor_id, opts) do
            :internal_only -> :ok
            other -> {:error, {:ignored, ignore_reason(other)}}
          end
        end

      true ->
        {:error, {:ignored, :audience_unknown}}
    end
  end

  defp admit_inbound_sender(provider, connect, metadata, _source_message_id, opts)
       when provider in ["feishu", "lark"] do
    sender_open_id = lark_inbound_sender_open_id(metadata)

    if sender_open_id == "" do
      {:error, {:ignored, :audience_unknown}}
    else
      case classify_lark_person(api(provider), connect, "open_id", sender_open_id, opts) do
        :internal_only -> :ok
        other -> {:error, {:ignored, ignore_reason(other)}}
      end
    end
  end

  defp admit_inbound_sender(_provider, _connect, _metadata, _source_message_id, _opts),
    do: {:error, {:ignored, :audience_unknown}}

  defp slack_triage_app_handoff?(connect, metadata, source_message_id) do
    message_ts = trim(metadata["message_ts"])
    thread_ts = trim(metadata["thread_ts"])

    metadata["app_authored"] == true and
      trim(metadata["channel_type"]) == "channel" and
      trim(metadata["event_type"]) == "message" and
      slack_triage_handoff_source?(connect, source_message_id) and
      message_ts != "" and thread_ts == message_ts
  end

  defp slack_triage_handoff_source?(connect, source_message_id)
       when is_binary(source_message_id) do
    connect_id = trim(connect["connect_id"])
    prefix = "im_provider:slack:" <> connect_id <> ":triage:"

    connect_id != "" and
      String.starts_with?(source_message_id, prefix) and
      byte_size(source_message_id) > byte_size(prefix)
  end

  defp slack_triage_handoff_source?(_connect, _source_message_id), do: false

  @doc """
  Convenience wrapper for channel entrypoints (e.g. WeCom before `open_stream`,
  Slack slash commands before `SlackCommandThread.ensure`, Slack `inbound_tasks`
  or Telegram Task topic appends before Task routing) that hold a `connect` map
  but have not loaded `group` yet.
  """
  @spec admit_connect_inbound(map(), map(), String.t(), keyword()) ::
          :ok | {:error, {:ignored, ignore_reason()}} | {:error, term()}
  def admit_connect_inbound(connect, metadata, source_message_id, opts \\ [])
      when is_map(connect) and is_map(metadata) do
    on_ordinary_group = Keyword.get(opts, :on_ordinary_group)

    case fetch_group_operator_status(connect["group_id"], connect["tenant_id"]) do
      {:ok, false, _group} ->
        if is_function(on_ordinary_group, 0), do: on_ordinary_group.()
        :ok

      {:ok, true, group} ->
        admit_inbound(
          group,
          metadata,
          source_message_id,
          Keyword.put_new(opts, :connect, connect)
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Last-mile audience gate for background `SalixIM.ConversationDelivery` writes
  (including subsequent Task Card updates after an external member joins).

  Ordinary Swarms (`operator != true`) return `:ok` with zero provider API
  reads. Unreadable or missing Group records fail closed with
  `{:error, :audience_unknown}`.
  """
  @spec authorize_delivery(String.t() | nil, map(), String.t(), map(), keyword()) ::
          :ok | {:error, ignore_reason()}
  def authorize_delivery(group_id, connect, provider, target_attrs, opts \\ [])

  def authorize_delivery(group_id, connect, provider, target_attrs, opts)
      when is_map(connect) and is_binary(provider) and is_map(target_attrs) do
    case fetch_group_operator_status(group_id, connect["tenant_id"]) do
      {:ok, false, _group} ->
        :ok

      {:ok, true, _group} ->
        verify_delivery_target(connect, provider, target_attrs, opts)

      {:error, _reason} ->
        {:error, :audience_unknown}
    end
  end

  def authorize_delivery(_group_id, _connect, _provider, _target_attrs, _opts),
    do: {:error, :audience_unknown}

  defp verify_delivery_target(connect, "slack", target_attrs, opts) do
    case trim(target_attrs["channel_id"]) do
      "" ->
        {:error, :audience_unknown}

      channel_id ->
        map_delivery_audience(classify_slack_channel(connect, channel_id, opts))
    end
  end

  defp verify_delivery_target(connect, provider, target_attrs, opts)
       when provider in ["feishu", "lark"] do
    case trim(target_attrs["receive_open_id"]) do
      "ou_" <> _ = open_id ->
        map_delivery_audience(
          classify_lark_person(api(provider), connect, "open_id", open_id, opts)
        )

      _other ->
        case trim(target_attrs["chat_id"]) do
          "" ->
            {:error, :audience_unknown}

          chat_id ->
            map_delivery_audience(classify_lark_chat(api(provider), connect, chat_id, opts))
        end
    end
  end

  defp verify_delivery_target(_connect, _provider, _target_attrs, _opts),
    do: {:error, :audience_unknown}

  defp map_delivery_audience(:internal_only), do: :ok
  defp map_delivery_audience(:external), do: {:error, :external_chat}
  defp map_delivery_audience(_unknown), do: {:error, :audience_unknown}

  defp resolve_inbound_connect(group, provider, metadata, opts) do
    case Keyword.get(opts, :connect) do
      %{"provider" => ^provider} = connect ->
        {:ok, connect}

      _none ->
        connect_id = trim(metadata["connect_id"])

        if connect_id == "" do
          :error
        else
          ProviderConnects.get_active_connect_by_id(group["group_id"], connect_id, provider)
        end
    end
  rescue
    _exception -> :error
  end

  defp verify_inbound_sender(provider, connect, metadata, _opts)
       when provider in ["feishu", "lark"] do
    connect_tenant = trim(connect["tenant_key"])
    header_tenant = trim(metadata["tenant_key"])
    sender_tenant = trim(metadata["sender_tenant_key"])
    app_tenant = if header_tenant != "", do: header_tenant, else: connect_tenant

    cond do
      connect_tenant != "" and header_tenant != "" and header_tenant != connect_tenant ->
        {:error, {:ignored, :external_chat}}

      sender_tenant != "" and (app_tenant == "" or sender_tenant != app_tenant) ->
        {:error, {:ignored, :external_chat}}

      true ->
        :ok
    end
  end

  defp verify_inbound_sender(_provider, _connect, _metadata, _opts), do: :ok

  defp slack_inbound_sender_id(metadata) do
    [metadata["user_id"], metadata["from_user_id"]]
    |> Enum.map(&trim/1)
    |> Enum.find("", &(&1 != ""))
  end

  defp lark_inbound_sender_open_id(metadata) do
    [metadata["sender_open_id"], metadata["actor_open_id"]]
    |> Enum.map(&trim/1)
    |> Enum.find("", &(&1 != ""))
  end

  # ---------------------------------------------------------------------------
  # Outbound gate (Gate 3 — Provider.call_external)
  # ---------------------------------------------------------------------------

  @doc """
  Authorizes an outbound provider API call in `SalixIM.Provider.call_external/6`
  after the connect is authorized and before the provider execution runs.

  Non-operator Groups return `:ok` with zero extra reads. If the Group cannot be
  read, fails closed with `{:error, :audience_unknown}`.
  """
  @spec authorize_outbound(map(), map(), String.t(), String.t(), map(), keyword()) ::
          :ok | {:error, ignore_reason()}
  def authorize_outbound(scope, connect, provider, api, params, opts \\ [])
      when is_map(scope) and is_map(connect) and is_binary(provider) and is_binary(api) do
    case fetch_group_operator_status(scope.group_id, scope.tenant_id) do
      {:ok, false, _group} ->
        :ok

      {:ok, true, _group} ->
        params = if is_map(params), do: params, else: %{}

        with :ok <-
               authorize_digest_schedule_outbound(scope, connect, provider, api, params, opts) do
          authorize_operator_outbound(connect, provider, api, params, opts)
        end

      {:error, _reason} ->
        {:error, :audience_unknown}
    end
  end

  defp authorize_operator_outbound(connect, provider, api, params, opts) do
    if read_only_or_non_im_outbound?(provider, api, params) do
      :ok
    else
      case resolve_outbound_targets(connect, provider, api, params) do
        :allow_no_target ->
          :ok

        {:ok, [_ | _] = targets} ->
          verify_outbound_targets(connect, provider, targets, opts)

        {:error, reason} when reason in [:external_chat, :audience_unknown] ->
          {:error, reason}

        _unknown ->
          {:error, :audience_unknown}
      end
    end
  end

  # Hard outbound fence during a pure `operator_digest_schedule` turn:
  # - Read operations and non-IM workspace writes remain allowed.
  # - On all working days, generic public channel/thread/card writes and DMs to
  #   non-lead colleagues are forbidden.
  # - Monday–Thursday (in the schedule's timezone): all generic Slack outbound
  #   writes/DMs are forbidden (the only legal DM path is `swarm.slack_lead_briefing`).
  # - Friday (in the schedule's timezone): `slack.send_dm` is admitted ONLY when
  #   server-side verification proves the target `user_id` is the current direct lead.
  # Ordinary human turns and non-digest schedules are untouched.
  defp authorize_digest_schedule_outbound(scope, connect, provider, api, params, opts) do
    tool_context = Keyword.get(opts, :tool_context) || SalixIM.Provider.current_tool_context()

    case pure_digest_schedule_origin(tool_context, scope.group_id) do
      :none ->
        :ok

      {:ok, origin} ->
        if read_only_or_non_im_outbound?(provider, api, params) do
          :ok
        else
          authorize_digest_write(scope, connect, provider, api, params, origin, opts)
        end
    end
  end

  defp authorize_digest_write(scope, connect, "slack", "slack.send_dm", params, origin, opts) do
    with {:ok, 5} <- digest_day_of_week(origin),
         user_id when user_id != "" <- trim(params["user_id"]),
         connect_id when connect_id != "" <- trim(connect["connect_id"] || connect["id"]),
         true <- digest_lead_user?(scope.tenant_id, scope.group_id, connect_id, user_id, opts) do
      :ok
    else
      _ -> {:error, :digest_outbound_forbidden}
    end
  end

  defp authorize_digest_write(_scope, _connect, "slack", _api, _params, _origin, _opts),
    do: {:error, :digest_outbound_forbidden}

  defp authorize_digest_write(_scope, _connect, _provider, _api, _params, _origin, _opts),
    do: :ok

  defp pure_digest_schedule_origin(context, group_id) when is_map(context) do
    origins =
      case context[:trusted_origins] || context["trusted_origins"] do
        list when is_list(list) and list != [] -> Enum.filter(list, &is_map/1)
        _ -> List.wrap(SalixStore.ActingPerson.origin(context))
      end

    source_ids =
      (context[:activation_source_message_ids] || context["activation_source_message_ids"] ||
         context[:source_message_ids] || context["source_message_ids"] || [])
      |> List.wrap()
      |> Enum.map(&trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case origins do
      [%{"provider" => "operator_digest_schedule"} = origin] ->
        if trim(origin["group_id"]) == group_id and length(source_ids) <= 1 do
          {:ok, origin}
        else
          :none
        end

      _ ->
        :none
    end
  end

  defp pure_digest_schedule_origin(_context, _group_id), do: :none

  defp digest_day_of_week(%{"scheduled_for_ms" => ms} = origin) when is_integer(ms) do
    tz =
      case trim(origin["timezone"]) do
        "" -> "UTC"
        value -> value
      end

    with {:ok, utc} <- DateTime.from_unix(ms, :millisecond) do
      local =
        case tz do
          "UTC" -> utc
          zone -> match_or_utc(DateTime.shift_zone(utc, zone), utc)
        end

      {:ok, Date.day_of_week(DateTime.to_date(local))}
    end
  end

  defp digest_day_of_week(_origin), do: :error

  defp match_or_utc({:ok, dt}, _utc), do: dt
  defp match_or_utc(_, utc), do: utc

  defp digest_lead_user?(tenant_id, group_id, connect_id, user_id, opts) do
    case Keyword.get(opts, :lead_checker) do
      fun when is_function(fun, 4) ->
        fun.(tenant_id, group_id, connect_id, user_id) == true

      _default ->
        module = SystemsRuntime.get_env(:salix_agent, :operator_digest_mod)

        is_atom(module) and not is_nil(module) and
          SystemsRuntime.Proc.ensure_loaded?(module) and
          function_exported?(module, :lead_slack_user?, 4) and
          module.lead_slack_user?(tenant_id, group_id, connect_id, user_id) == true
    end
  end

  @doc false
  @spec outbound_operation_classified?(String.t(), String.t()) :: boolean()
  def outbound_operation_classified?(provider, api)
      when is_binary(provider) and is_binary(api) do
    cond do
      MapSet.member?(@read_media_apis, api) ->
        true

      MapSet.member?(@non_im_workspace_apis, api) ->
        true

      match?({:ok, %{"safety" => "read"}}, OperationRegistry.metadata(provider, api)) ->
        true

      provider == "slack" ->
        api in ~w(slack.create_channel slack.send_dm slack.invite_users slack.upload_file slack.create_canvas slack.set_canvas_access) or
          MapSet.member?(@slack_channel_write_apis, api)

      provider in ["feishu", "lark"] ->
        api in ~w(
          feishu.send_message lark.send_message feishu.forward_message lark.forward_message
          feishu.send_text feishu.send_image feishu.send_file
          feishu.create_chat lark.create_chat feishu.add_chat_members lark.add_chat_members
        ) or
          MapSet.member?(@lark_suite_message_target_apis, api) or
          MapSet.member?(@lark_suite_chat_target_apis, api)

      true ->
        false
    end
  end

  defp read_only_or_non_im_outbound?(provider, api, params) do
    cond do
      MapSet.member?(@read_media_apis, api) ->
        true

      MapSet.member?(@non_im_workspace_apis, api) ->
        true

      provider == "voice" and api == "voice.hang_up" and trim(params["text"]) == "" ->
        true

      match?({:ok, %{"safety" => "read"}}, OperationRegistry.metadata(provider, api)) ->
        true

      true ->
        false
    end
  end

  defp resolve_outbound_targets(_connect, "slack", "slack.create_channel", _params),
    do: :allow_no_target

  defp resolve_outbound_targets(_connect, "slack", "slack.send_dm", params) do
    case trim(params["user_id"]) do
      "" -> {:error, :audience_unknown}
      user_id -> {:ok, [{:slack_user, user_id}]}
    end
  end

  defp resolve_outbound_targets(_connect, "slack", "slack.invite_users", params) do
    channel = trim(params["channel"])
    users = parse_slack_users(params["users"])

    if channel == "" or users == [] do
      {:error, :audience_unknown}
    else
      {:ok, [{:channel, channel} | Enum.map(users, &{:slack_user, &1})]}
    end
  end

  defp resolve_outbound_targets(_connect, "slack", "slack.upload_file", params) do
    channels =
      [params["channel_id"], params["channel"], params["channels"]]
      |> Enum.flat_map(&split_csv/1)
      |> Enum.uniq()

    if channels == [],
      do: {:error, :audience_unknown},
      else: {:ok, Enum.map(channels, &{:channel, &1})}
  end

  defp resolve_outbound_targets(_connect, "slack", "slack.create_canvas", params) do
    case trim(params["channel"]) do
      "" -> :allow_no_target
      channel -> {:ok, [{:channel, channel}]}
    end
  end

  defp resolve_outbound_targets(_connect, "slack", "slack.set_canvas_access", params) do
    channel_targets =
      params["channel_ids"]
      |> List.wrap()
      |> Enum.map(&trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&{:channel, &1})

    user_targets =
      params["user_ids"]
      |> List.wrap()
      |> Enum.map(&trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&{:slack_user, &1})

    case channel_targets ++ user_targets do
      [] -> {:error, :audience_unknown}
      targets -> {:ok, targets}
    end
  end

  defp resolve_outbound_targets(_connect, "slack", api, params) do
    if MapSet.member?(@slack_channel_write_apis, api) do
      channel =
        [params["channel"], params["channel_id"]]
        |> Enum.map(&trim/1)
        |> Enum.find("", &(&1 != ""))

      if channel == "", do: {:error, :audience_unknown}, else: {:ok, [{:channel, channel}]}
    else
      # Unknown Slack write operation: fail closed.
      {:error, :audience_unknown}
    end
  end

  defp resolve_outbound_targets(connect, provider, api, params)
       when provider in ["feishu", "lark"] do
    cond do
      api in ["feishu.send_message", "lark.send_message"] ->
        resolve_lark_send_message_targets(connect, provider, params, allow_origin_default?: true)

      api in ["feishu.forward_message", "lark.forward_message"] ->
        resolve_lark_send_message_targets(connect, provider, params, allow_origin_default?: false)

      api in ["feishu.send_text", "feishu.send_image", "feishu.send_file"] ->
        id_type = blank_default(params["receive_id_type"], "chat_id")
        receive_id = trim(params["receive_id"])

        cond do
          receive_id == "" -> {:error, :audience_unknown}
          id_type == "chat_id" -> {:ok, [{:chat, receive_id}]}
          id_type in ~w(open_id user_id union_id email) -> {:ok, [{:person, id_type, receive_id}]}
          true -> {:error, :audience_unknown}
        end

      MapSet.member?(@lark_suite_message_target_apis, api) ->
        with {:ok, chat_id} <-
               resolve_lark_message_chat_id(api(provider), connect, params["message_id"]) do
          {:ok, [{:chat, chat_id}]}
        end

      MapSet.member?(@lark_suite_chat_target_apis, api) ->
        chat_id = trim(params["chat_id"])
        reply_msg_id = trim(params["reply_to_message_id"] || params["message_id"])

        cond do
          chat_id != "" and reply_msg_id != "" ->
            with {:ok, msg_chat_id} <-
                   resolve_lark_message_chat_id(api(provider), connect, reply_msg_id) do
              {:ok, Enum.uniq([{:chat, chat_id}, {:chat, msg_chat_id}])}
            end

          chat_id != "" ->
            {:ok, [{:chat, chat_id}]}

          reply_msg_id != "" ->
            with {:ok, msg_chat_id} <-
                   resolve_lark_message_chat_id(api(provider), connect, reply_msg_id) do
              {:ok, [{:chat, msg_chat_id}]}
            end

          true ->
            {:error, :audience_unknown}
        end

      api in ["feishu.create_chat", "lark.create_chat"] ->
        user_ids = lark_member_ids(params)

        if user_ids == [],
          do: {:error, :audience_unknown},
          else: {:ok, Enum.map(user_ids, &{:person, "open_id", &1})}

      api in ["feishu.add_chat_members", "lark.add_chat_members"] ->
        chat_id =
          case trim(params["chat_id"]) do
            "" -> default_origin_chat_id(provider, connect)
            explicit -> explicit
          end

        user_ids = lark_member_ids(params)

        if chat_id == "" or user_ids == [] do
          {:error, :audience_unknown}
        else
          {:ok, [{:chat, chat_id} | Enum.map(user_ids, &{:person, "open_id", &1})]}
        end

      true ->
        # Unknown Feishu/Lark write operation: fail closed.
        {:error, :audience_unknown}
    end
  end

  # All other managed providers (telegram, wecom, qq, wechat, line, signal,
  # imessage, voice) have no enterprise audience proof -> fail closed.
  defp resolve_outbound_targets(_connect, _provider, _api, _params),
    do: {:error, :audience_unknown}

  defp resolve_lark_send_message_targets(connect, provider, params, opts) do
    user_id = trim(params["user_id"])

    if user_id != "" do
      id_type = blank_default(params["user_id_type"], "open_id")

      if id_type in ~w(open_id user_id union_id email),
        do: {:ok, [{:person, id_type, user_id}]},
        else: {:error, :audience_unknown}
    else
      chat_id =
        case trim(params["chat_id"]) do
          "" ->
            if Keyword.get(opts, :allow_origin_default?, false),
              do: default_origin_chat_id(provider, connect),
              else: ""

          explicit ->
            explicit
        end

      reply_to = trim(params["reply_to"])

      cond do
        chat_id == "" ->
          {:error, :audience_unknown}

        reply_to != "" ->
          with {:ok, reply_chat_id} <-
                 resolve_lark_message_chat_id(api(provider), connect, reply_to) do
            {:ok, Enum.uniq([{:chat, chat_id}, {:chat, reply_chat_id}])}
          end

        true ->
          {:ok, [{:chat, chat_id}]}
      end
    end
  end

  defp default_origin_chat_id(provider, connect) do
    case Provider.reply_origin() do
      %{"provider" => ^provider, "provider_context" => %{} = context} ->
        if trim(context["connect_id"]) == trim(connect["connect_id"]),
          do: trim(context["chat_id"]),
          else: ""

      _other ->
        ""
    end
  end

  defp resolve_lark_message_chat_id(api, connect, message_id) do
    message_id = trim(message_id)

    if message_id == "" do
      {:error, :audience_unknown}
    else
      case read_lark(api, connect, "/im/v1/messages/#{URI.encode(message_id)}") do
        {:ok, %{"items" => [%{"chat_id" => chat_id} | _]}} when is_binary(chat_id) ->
          case String.trim(chat_id) do
            "" -> {:error, :audience_unknown}
            id -> {:ok, id}
          end

        _other ->
          {:error, :audience_unknown}
      end
    end
  end

  defp verify_outbound_targets(connect, provider, targets, opts) do
    Enum.reduce_while(targets, :ok, fn target, :ok ->
      audience =
        case target do
          {:channel, channel_id} ->
            classify_slack_channel(connect, channel_id, opts)

          {:slack_user, user_id} ->
            classify_slack_user(connect, user_id, opts)

          {:chat, chat_id} ->
            classify_lark_chat(api(provider), connect, chat_id, opts)

          {:person, id_type, id} ->
            classify_lark_person(api(provider), connect, id_type, id, opts)
        end

      case audience do
        :internal_only -> {:cont, :ok}
        other -> {:halt, {:error, ignore_reason(other)}}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Feishu / Lark live reads
  # ---------------------------------------------------------------------------

  @doc "Classifies a Feishu or Lark person live against the connect's directory."
  @spec classify_lark_person(map(), String.t(), String.t(), keyword()) :: audience()
  def classify_lark_person(connect, id_type, id, opts \\ [])

  def classify_lark_person(%{"provider" => provider} = connect, id_type, id, opts)
      when provider in ["feishu", "lark"] and is_binary(id_type) and is_binary(id) do
    classify_lark_person(api(provider), connect, id_type, id, opts)
  end

  def classify_lark_person(_connect, _id_type, _id, _opts), do: :unknown

  @doc false
  @spec classify_lark_user_record(map(), String.t(), String.t(), map() | nil) :: audience()
  def classify_lark_user_record(%{} = user, id_type, id, connect \\ nil) do
    connect_tenant = if is_map(connect), do: trim(connect["tenant_key"]), else: ""
    user_tenant = trim(user["tenant_key"])

    cond do
      connect_tenant != "" and user_tenant != "" and user_tenant != connect_tenant ->
        :external

      trim(user[id_type]) == id and active_lark_status?(user["status"]) ->
        :internal_only

      true ->
        :unknown
    end
  end

  defp api("feishu"), do: FeishuAPI
  defp api("lark"), do: LarkAPI

  defp classify_lark_chat(api, connect, chat_id, opts) do
    fetch_chat =
      Keyword.get(opts, :fetch_chat, fn ->
        read_lark(api, connect, "/im/v1/chats/#{URI.encode(chat_id)}")
      end)

    case fetch_chat.() do
      {:ok, %{"chat_mode" => "p2p", "external" => false}} ->
        :internal_only

      {:ok, %{"chat_mode" => "p2p", "external" => true}} ->
        :external

      {:ok, %{"chat_mode" => "p2p"}} ->
        :unknown

      {:ok, %{"chat_mode" => mode}} when is_binary(mode) and mode != "" ->
        :internal_only

      _other ->
        :unknown
    end
  end

  defp classify_lark_person(api, connect, "email", email, opts) do
    email = String.trim(email)

    if email == "" do
      :unknown
    else
      case post_lark(
             api,
             connect,
             "/contact/v3/users/batch_get_id?user_id_type=open_id",
             %{"emails" => [email]}
           ) do
        {:ok, %{"user_list" => [%{"user_id" => open_id} | _]}} when is_binary(open_id) ->
          classify_lark_person(api, connect, "open_id", open_id, opts)

        _other ->
          :unknown
      end
    end
  end

  defp classify_lark_person(api, connect, id_type, id, _opts)
       when id_type in ["open_id", "user_id", "union_id"] do
    id = String.trim(id)

    if id == "" do
      :unknown
    else
      case read_lark(api, connect, "/contact/v3/users/#{URI.encode(id)}", %{
             user_id_type: id_type
           }) do
        {:ok, %{"user" => %{} = user}} ->
          classify_lark_user_record(user, id_type, id, connect)

        _other ->
          :unknown
      end
    end
  end

  defp classify_lark_person(_api, _connect, _id_type, _id, _opts), do: :unknown

  # An empty status map `%{}` must never be treated as proven active.
  defp active_lark_status?(%{} = status) do
    status["is_activated"] == true and
      not Enum.any?(~w(is_frozen is_resigned is_exited is_unjoin), &(status[&1] == true))
  end

  defp active_lark_status?(_status), do: false

  defp read_lark(api, connect, path, params \\ %{}) do
    api.get(connect, path, params)
  rescue
    exception ->
      Logger.debug(
        "operator audience: #{inspect(api)} read failed: #{Exception.message(exception)}"
      )

      :error
  catch
    _kind, _reason -> :error
  end

  defp post_lark(api, connect, path, body) do
    api.post(connect, path, body)
  rescue
    exception ->
      Logger.debug(
        "operator audience: #{inspect(api)} post failed: #{Exception.message(exception)}"
      )

      :error
  catch
    _kind, _reason -> :error
  end

  # ---------------------------------------------------------------------------
  # Slack live reads
  # ---------------------------------------------------------------------------

  defp live_slack_placement(connect, user_id, deadline_ms) do
    case slack_deadline_opts(deadline_ms) do
      :expired -> nil
      req_opts -> AudiencePlacement.read_user(connect, user_id, req_opts)
    end
  rescue
    exception ->
      Logger.debug("operator audience: slack users.info failed: #{Exception.message(exception)}")
      nil
  catch
    _kind, _reason -> nil
  end

  defp live_slack_bot(connect, bot_id, deadline_ms) do
    case slack_deadline_opts(deadline_ms) do
      :expired ->
        :error

      req_opts ->
        case SlackAPI.request_form(
               SlackAPI.installation(connect),
               "bots.info",
               [bot: bot_id],
               req_opts
             ) do
          %{"bot" => %{} = bot} -> {:ok, bot}
          _other -> :error
        end
    end
  rescue
    exception in [SlackAPI.Error, ArgumentError] ->
      Logger.debug("operator audience: slack bots.info failed: #{Exception.message(exception)}")
      :error
  catch
    _kind, _reason -> :error
  end

  defp slack_channel(connect, channel_id, deadline_ms) do
    case slack_deadline_opts(deadline_ms) do
      :expired ->
        nil

      req_opts ->
        connect |> SlackAPI.installation() |> SlackAPI.conversation_info(channel_id, req_opts)
    end
  rescue
    exception ->
      Logger.debug(
        "operator audience: slack conversations.info failed: #{Exception.message(exception)}"
      )

      nil
  catch
    _kind, _reason -> nil
  end

  defp slack_members(connect, channel_id, deadline_ms) do
    opts = if is_integer(deadline_ms), do: [deadline_ms: deadline_ms], else: []

    connect
    |> SlackAPI.installation()
    |> SlackAPI.conversation_members_complete(channel_id, @member_limit, opts)
  rescue
    exception ->
      Logger.debug(
        "operator audience: slack conversations.members failed: #{Exception.message(exception)}"
      )

      nil
  catch
    _kind, _reason -> nil
  end

  defp slack_deadline_opts(nil), do: []

  defp slack_deadline_opts(deadline_ms) when is_integer(deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)
    if remaining <= 0, do: :expired, else: [timeout_ms: remaining, max_attempts: 1]
  end

  # ---------------------------------------------------------------------------
  # Utilities
  # ---------------------------------------------------------------------------

  defp parse_slack_users(users) when is_list(users) do
    users |> Enum.map(&trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()
  end

  defp parse_slack_users(users) when is_binary(users), do: split_csv(users)
  defp parse_slack_users(_users), do: []

  defp lark_member_ids(params) do
    (params["user_ids"] || params["user_id_list"] || params["id_list"] || [])
    |> List.wrap()
    |> Enum.map(&trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp split_csv(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp split_csv(_value), do: []

  defp blank_default(value, default) do
    case trim(value) do
      "" -> default
      nonblank -> nonblank
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
