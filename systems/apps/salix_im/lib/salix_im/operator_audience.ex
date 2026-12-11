defmodule SalixIM.OperatorAudience do
  @moduledoc """
  Single-source internal-only audience gate for AI colleague (`operator`) Groups.

  Only Groups marked `"operator" => true` on their server-side Group record are
  subject to this gate; ordinary Swarms pass through with zero behavior change
  and zero extra provider reads. If the Group record itself cannot be read,
  every gate fails closed rather than guessing an ordinary Swarm.

  Every gate (inbound, group triage, outbound) shares the same three-valued
  audience classifier: `:internal_only | :external | :unknown`. Only
  `:internal_only` is admitted; `:external` and `:unknown` fail closed.

  * **Slack (Operator path)**: `is_ext_shared == true` is `:external`;
    `is_pending_ext_shared == true` or contradictory/unproven shared flags are
    `:unknown`; same-Enterprise-Grid internal shared channels
    (`is_org_shared == true`, `is_ext_shared == false`, non-empty
    `connect["enterprise_id"]`) proceed to member verification. Unlike
    `ConversationAudience` (which keeps its 20-member cap for ordinary Swarms
    and `TeamWorkspaceBridge`), the Operator path reads the full bounded member
    list (up to 1,000 members / 10 pages) and verifies every member live via
    `users.info` without the 60-second positive placement cache, checking guest
    flags (`is_restricted`, `is_ultra_restricted`, `is_stranger`) before
    workspace/enterprise ownership. Direct messages (`is_im`) verify `user`
    live; `@U...` targets verify `users.info` live before opening a DM.
  * **Feishu / Lark**: known `chat_id` requires live `external: false`, with
    `chat_mode: "p2p"` for private chats or a non-empty complete member list
    for group chats. Direct person targets (`open_id`, `user_id`, `union_id`,
    `email`) resolve the exact directory user and require an explicitly
    activated, non-frozen/resigned/exited/unjoined status (an empty status map
    is never accepted).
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
  @chat_member_page_size 100
  @chat_member_page_limit div(@member_limit, @chat_member_page_size)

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

  @doc """
  Classifies a Slack channel / MPIM / DM for an Operator Group without the
  20-member hard cap and without the 60-second positive placement cache.
  """
  @spec classify_slack_channel(map(), String.t(), keyword()) :: audience()
  def classify_slack_channel(connect, channel_id, opts \\ []) do
    deadline_ms = Keyword.get(opts, :deadline_ms)

    fetch_channel =
      Keyword.get(opts, :fetch_channel, fn -> slack_channel(connect, channel_id, deadline_ms) end)

    fetch_members =
      Keyword.get(opts, :fetch_members, fn -> slack_members(connect, channel_id, deadline_ms) end)

    lookup_user = Keyword.get(opts, :lookup_user, &live_slack_placement(connect, &1, deadline_ms))
    sender_user_id = trim(Keyword.get(opts, :sender_user_id))

    with :ok <- check_optional_slack_sender(sender_user_id, lookup_user) do
      case fetch_channel.() do
        %{"id" => _} = channel ->
          case slack_sharing_state(connect, channel) do
            :external ->
              :external

            :unknown ->
              :unknown

            :ok ->
              cond do
                Keyword.get(opts, :channels_only, false) and
                    (channel["is_im"] == true or channel["is_mpim"] == true) ->
                  :unknown

                channel["is_im"] == true ->
                  case trim(channel["user"]) do
                    "" ->
                      :unknown

                    peer_id when peer_id == sender_user_id ->
                      :internal_only

                    peer_id ->
                      classify_slack_people([peer_id], lookup_user, deadline_ms)
                  end

                true ->
                  case fetch_members.() do
                    {:ok, [_ | _] = members} ->
                      members_to_check =
                        if sender_user_id == "",
                          do: members,
                          else: Enum.reject(members, &(&1 == sender_user_id))

                      if members_to_check == [] do
                        :internal_only
                      else
                        classify_slack_people(members_to_check, lookup_user, deadline_ms)
                      end

                    _incomplete_or_failed ->
                      :unknown
                  end
              end
          end

        _unavailable ->
          :unknown
      end
    end
  end

  defp check_optional_slack_sender("", _lookup_user), do: :ok

  defp check_optional_slack_sender(sender_user_id, lookup_user) do
    case lookup_user.(sender_user_id) do
      :internal -> :ok
      :external -> :external
      _other -> :unknown
    end
  end

  # Slack Connect (`is_ext_shared == true`) is always `:external`.
  # Pending external share (`is_pending_ext_shared == true`) is `:unknown`.
  # Same-Enterprise-Grid internal shared channels (`is_org_shared == true`,
  # `is_ext_shared == false`, non-empty `connect["enterprise_id"]`) proceed to
  # full member verification. Any contradictory or unproven shared flag is
  # `:unknown`.
  defp slack_sharing_state(connect, channel) do
    cond do
      channel["is_ext_shared"] == true ->
        :external

      channel["is_pending_ext_shared"] == true ->
        :unknown

      channel["is_shared"] == true or channel["is_org_shared"] == true ->
        if channel["is_org_shared"] == true and channel["is_ext_shared"] == false and
             present?(connect["enterprise_id"]) do
          :ok
        else
          :unknown
        end

      true ->
        :ok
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

  Returns `:ok` for non-operator Groups, or when the conversation (and trusted
  sender, if present) is proven `:internal_only`. Returns
  `{:error, {:ignored, :external_chat | :audience_unknown}}` otherwise.
  """
  @spec admit_inbound(map(), map(), String.t(), keyword()) ::
          :ok | {:error, {:ignored, ignore_reason()}}
  def admit_inbound(group, metadata, source_message_id, opts \\ [])

  def admit_inbound(%{"operator" => true} = group, metadata, _source_message_id, opts)
      when is_map(metadata) do
    provider = trim(metadata["provider"])

    if provider in @managed_im_providers do
      with {:ok, connect} <- resolve_inbound_connect(group, provider, metadata, opts),
           :ok <- verify_inbound_sender(provider, connect, metadata, opts),
           {:ok, chat_id} <- inbound_chat_id(metadata) do
        audience_opts =
          case provider do
            "slack" ->
              sender_id = slack_inbound_sender_id(metadata)
              if sender_id == "", do: opts, else: Keyword.put(opts, :sender_user_id, sender_id)

            _ ->
              opts
          end

        case classify_conversation(connect, chat_id, audience_opts) do
          :internal_only -> :ok
          other -> {:error, {:ignored, ignore_reason(other)}}
        end
      else
        {:error, {:ignored, _reason}} = ignored -> ignored
        _unavailable -> {:error, {:ignored, :audience_unknown}}
      end
    else
      :ok
    end
  end

  def admit_inbound(_group, _metadata, _source_message_id, _opts), do: :ok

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

  defp inbound_chat_id(metadata) do
    chat_id =
      [metadata["channel_id"], metadata["chat_id"]]
      |> Enum.map(&trim/1)
      |> Enum.find("", &(&1 != ""))

    if chat_id == "", do: {:error, {:ignored, :audience_unknown}}, else: {:ok, chat_id}
  end

  defp slack_inbound_sender_id(metadata) do
    [metadata["user_id"], metadata["from_user_id"]]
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
        authorize_operator_outbound(connect, provider, api, params, opts)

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

  defp api("feishu"), do: FeishuAPI
  defp api("lark"), do: LarkAPI

  defp classify_lark_chat(api, connect, chat_id, opts) do
    fetch_chat =
      Keyword.get(opts, :fetch_chat, fn ->
        read_lark(api, connect, "/im/v1/chats/#{URI.encode(chat_id)}")
      end)

    fetch_members =
      Keyword.get(opts, :fetch_members, fn ->
        lark_chat_members(api, connect, chat_id)
      end)

    case fetch_chat.() do
      {:ok, %{"external" => true}} ->
        :external

      {:ok, %{"external" => false, "chat_mode" => "p2p"}} ->
        :internal_only

      {:ok, %{"external" => false}} ->
        case fetch_members.() do
          {:ok, [_ | _]} -> :internal_only
          _incomplete_or_failed -> :unknown
        end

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
          if trim(user[id_type]) == id and active_lark_status?(user["status"]),
            do: :internal_only,
            else: :unknown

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

  defp lark_chat_members(api, connect, chat_id, page \\ 1, page_token \\ nil, seen \\ []) do
    params = %{
      member_id_type: "open_id",
      page_size: @chat_member_page_size,
      page_token: page_token
    }

    case read_lark(api, connect, "/im/v1/chats/#{URI.encode(chat_id)}/members", params) do
      {:ok, %{"items" => items} = answer} when is_list(items) ->
        ids = Enum.map(items, &(is_map(&1) && &1["member_id"]))

        if Enum.all?(ids, &present?/1) do
          members = seen ++ ids
          next = answer["page_token"]

          cond do
            answer["has_more"] === false -> {:ok, Enum.uniq(members)}
            answer["has_more"] !== true -> :incomplete
            page >= @chat_member_page_limit -> :incomplete
            not present?(next) -> :incomplete
            true -> lark_chat_members(api, connect, chat_id, page + 1, next, members)
          end
        else
          :incomplete
        end

      _other ->
        :error
    end
  end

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
