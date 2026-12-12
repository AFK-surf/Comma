defmodule SalixIM.GroupTriage.Slack do
  @moduledoc """
  The Slack adapter of group triage (`SalixIM.GroupTriage.Adapter`), on for
  the tenants named in Postgres (`SalixStore.SlackGroupTriage.rollout_status/1`;
  `enable_tenant/2` and `disable_tenant/1` move one). None is on by default.

  For such a tenant the older Slack triage (`SalixIM.Triage.*`) is off: its
  one authority, `SalixIM.ProviderConnects.get_slack_triage_authority/4`,
  refuses the tenant, so its patrol, admission and every effect of it stop,
  and the two engines never both speak in one organization. Every node reads
  the same fact, and each write to a channel checks it again when it is
  granted (`confirm_send_authority/2`), so a tenant taken off stops at once.

  * `observe_slack/2` is called by `SalixIM.ProviderHTTP` for a verified
    channel message that no Router lane took: no command, no bound Task
    thread, not directed elsewhere. It keeps a person's message, and another
    app's or bot's root message (an alert); never this connect's own message,
    an edit or a delete, a direct message, a mention of the bot, or another
    bot's thread reply (two bots would answer each other). It only stores the
    message in its batch (`SalixStore.SlackGroupTriage`).
  * Before evaluation, a still.fail session that already works on the same
    thread (`SalixStore.StationTaskIndex`) keeps the batch silent
    (`already_handled`) unless people ask about its progress or for help;
    then the batch is evaluated with the session's state — for ordinary
    `:triage`, only in a chat without outside members; for an AI colleague
    (`:lead`/`:operator`), whenever all triggering human senders in the batch
    prove `:internal_only` (internal evaluation and Router-handoff input
    only, never posted directly to the chat).
  * Every read before a write is live (`conversations.*`), never the mirror:
    a reply or reaction goes out only while the target is unchanged and
    nobody, person or bot, wrote after it, in its thread included
    (`current?/3`). A channel counts as internal only when
    `SalixIM.ConversationAudience` proves every member is of the workspace
    (`external_chat?/3`).
  * A reply goes in the target's thread. An escalation is a private,
    read-only investigation Task (`:task_thread`): nothing is written to the
    channel when it starts.
  """

  @behaviour SalixIM.GroupTriage.Adapter

  require Logger

  import SalixIM.GroupTriage, only: [text: 1, bounded: 2]

  alias SalixIM.{
    ConversationAudience,
    ExpressionContext,
    GroupDirectory,
    GroupTriage,
    ProviderConnects,
    ProviderRecipientIdentity
  }

  alias SalixIM.GroupTriage.LarkSuite.TaskDelegator
  alias SalixIM.Provider.Slack, as: Provider
  alias SalixIM.Provider.Slack.{API, Addressee, AudiencePlacement, InboundEvent}
  alias SalixStore.SlackGroupTriage, as: Store
  alias SalixStore.SlackRouterThreadParticipations

  @subtypes ["", "bot_message", "file_share", "me_message", "thread_broadcast"]
  @ts ~r/\A([0-9]{1,12})\.([0-9]{1,6})\z/
  @channel_id ~r/\A[CG][A-Z0-9]{2,30}\z/
  @user_id ~r/\A[UW][A-Z0-9]{2,30}\z/
  @max_context_messages 10
  @max_context_text_bytes 500
  @context_page 20
  # A thread page is read oldest first; its newest messages are wanted.
  @thread_page 200
  @max_thread_pages 5
  @live_page 20
  # People asking how the work goes, where it is stuck, or for help; a report
  # of the problem itself ("deploy is stuck at migrate") is not such a question.
  @asks_progress ~r/(?:\b(?:any updates?|status|progress|eta|how(?:'s| is) it going|still (?:stuck|blocked)|need help|can (?:someone|anyone) help)\b|进度|进展|怎么样了|好了吗|好了没|搞定了吗|有更新吗|卡在哪|卡哪了|为什么卡|求助|帮帮忙|帮忙看)/iu

  @impl true
  def capabilities, do: %{thread_escalation: :task_thread}

  ## Rollout

  @doc """
  Whether Slack group triage serves `tenant_id`, and the older Slack triage
  is off for it: `{:ok, boolean}`, or `{:error, :unavailable}` when that
  cannot be read, which every caller treats as neither.
  """
  @spec rollout_status(term()) :: {:ok, boolean()} | {:error, :unavailable}
  def rollout_status(tenant_id), do: Store.rollout_status(tenant_id)

  @doc "`true` only when `rollout_status/1` reads `{:ok, true}`."
  @spec enabled_for?(term()) :: boolean()
  def enabled_for?(tenant_id), do: rollout_status(tenant_id) == {:ok, true}

  @doc """
  Moves `tenant_id` (one tenant, named) to Slack group triage. Unless `copy: false`,
  the sources and channels it watched with the older Slack triage come along,
  in the same transaction, with their switches (`older_triage_config/2`;
  `:groups` adds Groups whose connects predate the channel table). Records
  that exist are kept. `:updated_by` names who moved it.
  """
  @spec enable_tenant(String.t(), keyword()) :: :ok | {:error, term()}
  def enable_tenant(tenant_id, opts \\ [])

  def enable_tenant(tenant_id, opts) when is_binary(tenant_id) and tenant_id not in ["", "*"] do
    with {:ok, config} <-
           if(Keyword.get(opts, :copy, true),
             do: older_triage_config(tenant_id, Keyword.get(opts, :groups, [])),
             else: {:ok, %{sources: [], chats: []}}
           ) do
      Store.enable_tenant(
        tenant_id,
        Map.put(config, :updated_by, Keyword.get(opts, :updated_by)),
        Keyword.take(opts, [:now])
      )
    end
  end

  def enable_tenant(_tenant_id, _opts), do: {:error, :invalid_tenant}

  @doc "Takes `tenant_id` off Slack group triage; its unsettled batches end unanswered."
  @spec disable_tenant(String.t(), keyword()) :: :ok | {:error, term()}
  def disable_tenant(tenant_id, opts \\ []), do: Store.disable_tenant(tenant_id, opts)

  @doc """
  The tenant's Slack connects and channels as the older Slack triage has
  them (`ProviderConnects.list_configured_slack_triage_channels/3`): a source
  per connect, on when its triage is, and a chat per channel, on or paused.
  A Group or connect that is gone, or a connect the older triage cannot use,
  is left out; any other failed read, or a channel list it could not read
  whole, is an error, so the tenant is not moved with part of its channels.
  """
  def older_triage_config(tenant_id, groups) do
    with {:ok, pairs} <- Store.older_triage_connects(tenant_id),
         {:ok, listed} <- listed_group_connects(groups) do
      Enum.reduce_while(Enum.uniq(pairs ++ listed), {:ok, %{sources: [], chats: []}}, fn
        {group_id, connect_id}, {:ok, acc} ->
          case older_connect(tenant_id, group_id, connect_id) do
            {:ok, source, chats} ->
              {:cont, {:ok, %{sources: [source | acc.sources], chats: chats ++ acc.chats}}}

            :skip ->
              {:cont, {:ok, acc}}

            {:error, _reason} = error ->
              {:halt, error}
          end
      end)
    end
  end

  # The Slack connects of the Groups named, read whole: a Group that is gone
  # is left out, and any other failed read stops the move.
  defp listed_group_connects(groups) do
    Enum.reduce_while(groups, {:ok, []}, fn group_id, {:ok, acc} ->
      case ProviderConnects.list_group_im_connects(group_id, "slack") do
        {:ok, connects} ->
          {:cont, {:ok, acc ++ Enum.map(connects, &{group_id, &1["connect_id"]})}}

        {:error, :not_found} ->
          {:cont, {:ok, acc}}

        {:error, reason} ->
          {:halt, {:error, reason}}

        _unreadable ->
          {:halt, {:error, :unavailable}}
      end
    end)
  end

  defp older_connect(tenant_id, group_id, connect_id) do
    with {:ok, %{"router_agent_id" => router}} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok, %{"tenant_id" => ^tenant_id} = connect} <-
           ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack"),
         {:ok, %{channels: channels} = listed} <-
           ProviderConnects.list_configured_slack_triage_channels(tenant_id, group_id, connect_id),
         true <- listed[:scan_complete] == true || {:error, :incomplete_channel_scan} do
      base = %{tenant_id: tenant_id, group_id: group_id, connect_id: connect_id}

      {:ok,
       Map.merge(base, %{router_agent_id: router, enabled: connect["triage_enabled"] == true}),
       for(
         channel <- channels,
         do:
           Map.merge(base, %{
             chat_id: channel.channel_id,
             chat_name: channel.channel_name,
             enabled: channel.enabled
           })
       )}
    else
      {:error, reason} when reason in [:not_found, :slack_triage_authority_ineligible] -> :skip
      {:ok, _other_group_or_tenant} -> :skip
      {:error, reason} -> {:error, reason}
      _unreadable -> {:error, :unavailable}
    end
  end

  ## Intake

  @doc """
  Stores one Slack channel message for triage when the tenant is on Slack
  group triage and the channel is watched. Best effort: always `:ok`.
  """
  @spec observe_slack(map(), map()) :: :ok
  def observe_slack(connect, event) when is_map(connect) and is_map(event) do
    tenant_id = text(connect["tenant_id"])
    channel = InboundEvent.channel_id(event)
    ts = text(event["ts"])
    thread_ts = InboundEvent.thread_ts(event)
    bot? = InboundEvent.app_authored?(event) or InboundEvent.bot_authored?(event)

    with true <- connect["provider"] == "slack" and connect["owner_only"] != true,
         true <- text(connect["bot_user_id"]) != "",
         connect_id when connect_id != "" <- text(connect["connect_id"]),
         true <- InboundEvent.type(event) == "message",
         true <- InboundEvent.subtype(event) in @subtypes,
         true <- text(event["channel_type"]) not in ["im", "mpim"],
         true <- channel != "",
         {:ok, sent_at_ms} <- ts_ms(ts),
         true <- not own?(connect, event),
         true <- not Addressee.mentions_self?(connect, event),
         true <- not bot? or thread_ts in ["", ts],
         true <- not left_thread?(connect, channel, thread_ts, ts),
         sender_id when sender_id != "" <-
           if(bot?, do: bot_actor_id(event), else: InboundEvent.user_id(event)),
         body when body != "" <- message_text(event),
         {:ok, true} <- rollout_status(tenant_id) do
      GroupTriage.store_ambient(
        "slack",
        tenant_id,
        connect_id,
        channel,
        if(thread_ts == ts, do: "", else: thread_ts),
        %{
          message_id: ts,
          sender_id: sender_id,
          sender_name: if(bot?, do: bot_name(event), else: ""),
          text: body,
          sent_at_ms: sent_at_ms,
          sender_type: if(bot?, do: "app", else: "user")
        }
      )
    else
      _not_watched -> :ok
    end
  rescue
    exception ->
      Logger.warning("group_triage_observe_failed #{inspect(exception.__struct__)}")
      :ok
  catch
    _kind, _reason -> :ok
  end

  def observe_slack(_connect, _event), do: :ok

  # This connect's own message, by user, bot or app id (a connect without
  # them cannot tell, and keeps a bot message out).
  defp own?(connect, event),
    do:
      InboundEvent.from_own_connect?(connect, event) or
        InboundEvent.from_own_triage_connect?(connect, event)

  # A thread the Router left stays quiet until a person mentions it again
  # (`SlackRouterThreadParticipations`); an unknown status does not stop it.
  defp left_thread?(_connect, _channel, thread_ts, ts) when thread_ts in ["", ts], do: false

  defp left_thread?(connect, channel, thread_ts, _ts) do
    SlackRouterThreadParticipations.status(
      text(connect["group_id"]),
      text(connect["connect_id"]),
      text(connect["workspace_id"]),
      text(connect["bot_user_id"]),
      channel,
      thread_ts
    ) == :left
  end

  # An app's message names the app's bot before any user: a modern app posts
  # with a bot token as its own `U…` bot user and a `bot_id`.
  defp bot_actor_id(event) do
    profile = if is_map(event["bot_profile"]), do: event["bot_profile"], else: %{}

    Enum.find_value(
      [event["bot_id"], profile["id"], event["app_id"], InboundEvent.user_id(event)],
      "",
      &if(text(&1) != "", do: text(&1))
    )
  end

  defp bot_name(event) do
    profile = if is_map(event["bot_profile"]), do: event["bot_profile"], else: %{}

    bounded(
      text(profile["name"]) |> then(&if(&1 == "", do: text(event["username"]), else: &1)),
      256
    )
  end

  @doc false
  # The readable text of a Slack message: its text, and the text of its
  # blocks and attachments that the text does not already hold (an alert
  # often puts its summary in an attachment).
  def message_text(message) do
    [text(message["text"])]
    |> Kernel.++(block_text(message["blocks"]))
    |> Kernel.++(Enum.flat_map(List.wrap(message["attachments"]), &attachment_text/1))
    |> Enum.map(&text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.reject(fn part -> part != text(message["text"]) and contained?(message, part) end)
    |> Enum.join("\n")
  end

  defp contained?(message, part), do: String.contains?(text(message["text"]), part)

  defp attachment_text(%{} = attachment) do
    fields =
      Enum.flat_map(List.wrap(attachment["fields"]), fn
        %{} = field ->
          [
            Enum.join(
              Enum.reject([text(field["title"]), text(field["value"])], &(&1 == "")),
              ": "
            )
          ]

        _other ->
          []
      end)

    [attachment["pretext"], attachment["title"], attachment["text"]]
    |> Enum.map(&text/1)
    |> Kernel.++(fields)
    |> Kernel.++(block_text(attachment["blocks"]))
    |> then(fn parts ->
      if Enum.all?(parts, &(&1 == "")), do: [text(attachment["fallback"])], else: parts
    end)
  end

  defp attachment_text(_attachment), do: []

  defp block_text(blocks) when is_list(blocks), do: Enum.flat_map(blocks, &block_parts/1)
  defp block_text(_blocks), do: []

  defp block_parts(%{"type" => type} = block) when type in ["section", "header"] do
    [element_text(block["text"]) | Enum.map(List.wrap(block["fields"]), &element_text/1)]
  end

  defp block_parts(%{"type" => "context", "elements" => elements}) when is_list(elements),
    do: [Enum.map_join(elements, " ", &element_text/1)]

  defp block_parts(%{"type" => "markdown", "text" => value}) when is_binary(value), do: [value]
  defp block_parts(%{"type" => "rich_text"}), do: []
  defp block_parts(_block), do: []

  defp element_text(%{"text" => value}) when is_binary(value), do: value
  defp element_text(_element), do: ""

  @doc false
  # Milliseconds of a Slack `ts` (`<seconds>.<microseconds>`).
  def ts_ms(ts) do
    case Regex.run(@ts, text(ts)) do
      [_ts, seconds, micros] ->
        {:ok,
         String.to_integer(seconds) * 1_000 +
           div(String.to_integer(String.pad_trailing(micros, 6, "0")), 1_000)}

      nil ->
        :error
    end
  end

  ## Coordination with still.fail

  @doc """
  A still.fail session of the Group on the batch's thread
  (`SalixStore.StationTaskIndex.list_group_slack_thread/4`): one
  still working keeps the batch silent (`{:silence, "already_handled"}`)
  unless its messages ask about progress or for help. Otherwise `{:ok,
  session}`, `nil` when none is on the thread, else its state alone
  (`working`, `waiting_for_person` with the kind of card it waits on, or
  `failed`), never its title or note.
  """
  @impl true
  def coordination(batch, _connect, opts) do
    root = root(batch)

    reader =
      Keyword.get(opts, :station_tasks, fn group_id ->
        SalixStore.StationTaskIndex.list_group_slack_thread(group_id, batch.chat_id, root)
      end)

    session =
      batch.group_id
      |> reader.()
      |> Enum.filter(&same_thread?(&1, batch))
      |> Enum.map(&session_state/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.min_by(&state_rank/1, fn -> nil end)

    asks? = Enum.any?(batch.messages_json, &Regex.match?(@asks_progress, text(&1["text"])))

    case session do
      %{"state" => "working"} when not asks? -> {:silence, "already_handled"}
      _other -> {:ok, session}
    end
  rescue
    _exception -> {:ok, nil}
  end

  # A still.fail chat on a Slack thread names it `SLACK/<channel>/<ts>` or
  # `<channel>/<ts>`, with `@<station>` when it runs on another station.
  defp same_thread?(row, batch) do
    root = root(batch)
    thread = row |> Map.get(:thread) |> to_string() |> String.split("@") |> hd()

    thread in ["SLACK/#{batch.chat_id}/#{root}", "#{batch.chat_id}/#{root}"] or
      String.ends_with?(thread, "/#{batch.chat_id}/#{root}")
  end

  defp root(batch),
    do: if(batch.thread_key == "", do: batch.target_message_id, else: batch.thread_key)

  defp session_state(row) do
    attention = Map.get(row, :attention)
    status = Map.get(row, :status)

    cond do
      status in ["done", "cancelled", "archived"] or attention == "done" ->
        nil

      attention == "failed" ->
        %{"state" => "failed"}

      attention == "need" or status == "needs_review" ->
        case card_kind(Map.get(row, :labels)) do
          nil -> %{"state" => "waiting_for_person"}
          kind -> %{"state" => "waiting_for_person", "waits_for" => kind}
        end

      true ->
        %{"state" => "working"}
    end
  end

  defp card_kind(labels) do
    Enum.find_value(List.wrap(labels), fn
      "card:" <> kind
      when kind in ~w(login secret vault signin device adb rig confirm options text) ->
        kind

      _other ->
        nil
    end)
  end

  defp state_rank(%{"state" => "working"}), do: 0
  defp state_rank(%{"state" => "waiting_for_person"}), do: 1
  defp state_rank(_failed), do: 2

  ## Reads

  @impl true
  def sender_names(batch, connect, opts) do
    names =
      batch.messages_json
      |> Enum.filter(&(text(&1["sender_name"]) == ""))
      |> Enum.map(& &1["sender_id"])
      |> Enum.filter(&(is_binary(&1) and Regex.match?(@user_id, &1)))
      |> Enum.uniq()
      |> Map.new(fn user_id -> {user_id, user_name(batch, connect, user_id, opts)} end)

    messages =
      Enum.map(batch.messages_json, fn message ->
        case names[message["sender_id"]] do
          name when is_binary(name) and name != "" -> Map.put(message, "sender_name", name)
          _unknown -> message
        end
      end)

    %{batch | messages_json: messages}
  end

  defp user_name(batch, connect, user_id, opts) do
    case call(batch, connect, "users.info", %{"user" => user_id}, opts) do
      {:ok, %{} = user} ->
        profile = if is_map(user["profile"]), do: user["profile"], else: %{}

        Enum.find_value(
          [profile["display_name"], profile["real_name"], user["real_name"], user["name"]],
          "",
          &if(text(&1) != "", do: text(&1))
        )

      _unreadable ->
        ""
    end
  end

  @impl true
  def recent_context(batch, connect, opts) do
    batch_ids = MapSet.new(List.wrap(batch.message_ids))

    earliest =
      batch.messages_json
      |> Enum.min_by(&Store.message_order("slack", &1), fn -> %{} end)

    earliest_order = Store.message_order("slack", earliest)

    # A channel page lists the newest first, a thread page the oldest first:
    # oldest first either way, the sort keeps messages of one millisecond in
    # the order Slack gives them.
    batch
    |> context_page(connect, earliest, opts)
    |> Enum.filter(&is_map/1)
    |> Enum.reject(&(text(&1["subtype"]) in ["tombstone", "message_deleted"]))
    |> Enum.map(&context_message/1)
    |> Enum.reject(fn message ->
      message["message_id"] == "" or MapSet.member?(batch_ids, message["message_id"]) or
        message["text"] == "" or
        Store.message_order("slack", message) >= earliest_order
    end)
    |> Enum.sort_by(&Store.message_order("slack", &1))
    |> Enum.take(-@max_context_messages)
  rescue
    _exception -> []
  catch
    _kind, _reason -> []
  end

  defp context_page(%{thread_key: ""} = batch, connect, earliest, opts) do
    params =
      %{"channel" => batch.chat_id, "limit" => @context_page, "inclusive" => false}
      |> put_present("latest", earliest["message_id"])

    case page(call(batch, connect, "conversations.history", params, opts)) do
      {:ok, messages, _cursor} -> Enum.reverse(messages)
      :unreadable -> []
    end
  end

  # A thread is read oldest first, page by page, up to the batch's earliest
  # message; only the last pages' messages are kept. A thread too long to
  # reach that point in five pages gives no context rather than its start.
  defp context_page(batch, connect, earliest, opts) do
    params =
      %{"channel" => batch.chat_id, "ts" => batch.thread_key, "limit" => @thread_page}
      |> put_present("latest", earliest["message_id"])
      |> Map.put("inclusive", false)

    thread_pages(batch, connect, params, opts, @max_thread_pages, [])
  end

  defp thread_pages(_batch, _connect, _params, _opts, 0, _kept), do: []

  defp thread_pages(batch, connect, params, opts, pages_left, kept) do
    case page(call(batch, connect, "conversations.replies", params, opts)) do
      {:ok, messages, ""} ->
        Enum.take(kept ++ messages, -@thread_page)

      {:ok, messages, cursor} ->
        thread_pages(
          batch,
          connect,
          Map.put(params, "cursor", cursor),
          opts,
          pages_left - 1,
          Enum.take(kept ++ messages, -@thread_page)
        )

      :unreadable ->
        []
    end
  end

  # One page of `conversations.*`: its messages and the next page's cursor.
  defp page({:ok, messages}) when is_list(messages),
    do: {:ok, Enum.filter(messages, &is_map/1), ""}

  defp page({:ok, %{"messages" => messages} = page}) when is_list(messages),
    do: {:ok, Enum.filter(messages, &is_map/1), text(page["next_cursor"])}

  defp page(_unreadable), do: :unreadable

  defp context_message(message) do
    ts = text(message["ts"])

    sent_at_ms =
      case ts_ms(ts) do
        {:ok, ms} -> ms
        :error -> 0
      end

    profile = if is_map(message["user_profile"]), do: message["user_profile"], else: %{}

    sender_name =
      Enum.find_value(
        [profile["display_name"], profile["real_name"], message["username"]],
        "",
        &if(text(&1) != "", do: text(&1))
      )
      |> then(&if(&1 == "", do: bot_name(message), else: &1))

    %{
      "message_id" => ts,
      "sender_name" => sender_name,
      "text" => message |> message_text() |> Store.redact() |> bounded(@max_context_text_bytes),
      "sent_at_ms" => sent_at_ms
    }
  end

  @impl true
  def expression_context(batch, connect, _recent_context, opts) do
    catalog =
      case call(batch, connect, "emoji.list", %{}, opts) do
        {:ok, %{} = emoji} -> {:ok, emoji}
        _unavailable -> {:error, :unavailable}
      end

    case ExpressionContext.build("social", catalog) do
      {:ok, context} -> context
      _invalid -> default_expression_context()
    end
  rescue
    _exception -> default_expression_context()
  catch
    _kind, _reason -> default_expression_context()
  end

  defp default_expression_context do
    {:ok, context} = ExpressionContext.build("social", {:error, :unavailable})
    context
  end

  @impl true
  def resolve_emoji(expression_context, raw) when is_map(expression_context) do
    candidate = raw |> text() |> String.trim(":") |> String.downcase()
    allowed = ExpressionContext.allowed_emojis(expression_context)
    if candidate != "" and candidate in allowed, do: {:ok, candidate}, else: :error
  end

  def resolve_emoji(_context, _raw), do: :error

  # Read live: only a channel `ConversationAudience` proves internal counts
  # as inside (not shared, every member of the workspace, no guest); a direct
  # message never does.
  @impl true
  def external_chat?(batch, connect, opts) do
    ConversationAudience.verify_slack_channel(
      connect,
      batch.chat_id,
      [channels_only: true] ++ audience_reads(batch, connect, opts)
    ) != :internal_only
  rescue
    _exception -> true
  catch
    _kind, _reason -> true
  end

  @doc false
  def operator_audience(batch, connect, opts) do
    case extract_operator_human_senders(List.wrap(batch.messages_json)) do
      {:ok, [_ | _] = human_ids} ->
        SalixIM.OperatorAudience.classify_slack_users(
          connect,
          Enum.uniq(human_ids),
          audience_reads(batch, connect, opts)
        )

      _invalid_or_bot_only ->
        :unknown
    end
  rescue
    _exception -> :unknown
  catch
    _kind, _reason -> :unknown
  end

  defp extract_operator_human_senders([]), do: :error

  defp extract_operator_human_senders(messages) do
    Enum.reduce_while(messages, {:ok, []}, fn
      %{} = msg, {:ok, acc} ->
        sender_id = text(msg["sender_id"])
        sender_type = text(msg["sender_type"])

        cond do
          sender_type == "app" ->
            {:cont, {:ok, acc}}

          sender_type == "" and sender_id != "" and not Regex.match?(@user_id, sender_id) ->
            {:cont, {:ok, acc}}

          Regex.match?(@user_id, sender_id) ->
            {:cont, {:ok, [sender_id | acc]}}

          true ->
            {:halt, :error}
        end

      _non_map, _acc ->
        {:halt, :error}
    end)
  end

  @doc """
  Reads the target's channel or thread again, live: the target must still be
  there, neither deleted nor edited, with no person or bot (this one
  included) writing after it, in its own thread included. An unreadable
  page answers `false`.
  """
  @impl true
  def current?(batch, connect, opts) do
    with {:ok, target_order} <- order_of(batch.target_message_id) do
      if batch.thread_key != "" do
        with {:ok, page} <- live(batch, connect, "conversations.replies", batch.thread_key, opts) do
          unchanged_and_last?(page, batch, target_order)
        else
          _unreadable -> false
        end
      else
        with {:ok, page} <- live(batch, connect, "conversations.history", nil, opts),
             true <- unchanged_and_last?(page, batch, target_order) do
          # A top-level target answered in its own thread is answered.
          target = Enum.find(page, &(text(&1["ts"]) == batch.target_message_id))

          if (is_integer(target["reply_count"]) and target["reply_count"] > 0) or
               text(target["latest_reply"]) != "" do
            # Read again in its thread: the target is still unchanged there too.
            case live(batch, connect, "conversations.replies", batch.target_message_id, opts) do
              {:ok, thread} -> unchanged_and_last?(thread, batch, target_order)
              _unreadable -> false
            end
          else
            true
          end
        else
          _changed_or_unreadable -> false
        end
      end
    else
      _invalid -> false
    end
  rescue
    _exception -> false
  catch
    _kind, _reason -> false
  end

  # The target and everything after it: a channel page newest first, a
  # thread page oldest first (its root always leads it).
  defp live(batch, connect, operation, root, opts) do
    params =
      %{
        "channel" => batch.chat_id,
        "oldest" => batch.target_message_id,
        "inclusive" => true,
        "limit" => @live_page
      }
      |> put_present("ts", root)

    case page(call(batch, connect, operation, params, opts)) do
      {:ok, messages, _cursor} -> {:ok, messages}
      :unreadable -> :unreadable
    end
  end

  # Slack marks a person's edit `edited`, but an app may rewrite its message
  # (an alert turned resolved) without it: the text, read as it was stored,
  # must still be the one the batch holds.
  defp unchanged_and_last?(page, batch, target_order) do
    stored = Enum.find(batch.messages_json, &(&1["message_id"] == batch.target_message_id))

    case Enum.find(page, &(text(&1["ts"]) == batch.target_message_id)) do
      %{} = target when is_map(stored) ->
        not changed?(target) and stored_text(target) == stored["text"] and
          not written_after?(page, batch, target_order)

      _gone ->
        false
    end
  end

  defp stored_text(message), do: message |> message_text() |> Store.stored_text()

  defp changed?(message),
    do: message["edited"] != nil or text(message["subtype"]) in ["tombstone", "message_deleted"]

  defp written_after?(page, batch, target_order) do
    Enum.any?(page, fn message ->
      ts = text(message["ts"])

      ts not in List.wrap(batch.message_ids) and
        match?({:ok, order} when order > target_order, order_of(ts))
    end)
  end

  # A `ts` as one number, the order of Slack messages
  # (`SalixStore.SlackGroupTriage.message_order/2`).
  defp order_of(ts) do
    case Store.message_order("slack", %{"message_id" => ts}) do
      {_ms, {1, order}} -> {:ok, order}
      _invalid -> :error
    end
  end

  # The audience reads are `ConversationAudience`'s own, but each member is
  # read live (`users.info`), never from its one-minute cache: a member made
  # a guest a moment ago already makes the channel external. `:provider_call`
  # replaces the reads in tests.
  defp audience_reads(batch, connect, opts) do
    if is_function(Keyword.get(opts, :provider_call), 5) do
      [
        fetch_channel: fn ->
          case call(batch, connect, "conversations.info", %{"channel" => batch.chat_id}, opts) do
            {:ok, %{} = channel} -> Map.put_new(channel, "id", batch.chat_id)
            _unreadable -> nil
          end
        end,
        fetch_members: fn ->
          call(batch, connect, "conversations.members", %{"channel" => batch.chat_id}, opts)
        end,
        lookup_user: fn user_id ->
          case call(batch, connect, "users.info", %{"user" => user_id}, opts) do
            {:ok, %{} = user} -> AudiencePlacement.classify_user(connect, user)
            _unreadable -> nil
          end
        end
      ]
    else
      [lookup_user: &live_placement(connect, &1)]
    end
  end

  defp live_placement(connect, user_id) do
    AudiencePlacement.read_user(connect, user_id)
  rescue
    _exception -> nil
  end

  ## Effects

  @impl true
  def react(batch, connect, emoji, opts),
    do:
      call(
        batch,
        connect,
        "reactions.add",
        %{"channel" => batch.chat_id, "timestamp" => batch.target_message_id, "name" => emoji},
        opts
      )

  @impl true
  def reply(batch, connect, reply, opts) do
    thread = if batch.thread_key == "", do: batch.target_message_id, else: batch.thread_key

    call(
      batch,
      connect,
      "chat.postMessage",
      %{"channel" => batch.chat_id, "thread_ts" => thread, "text" => reply},
      opts
    )
  end

  @impl true
  def escalate(batch, connect, decision, opts) do
    delegator = Keyword.get(opts, :task_delegator, TaskDelegator)
    delegator.delegate(batch, connect, decision, opts)
  end

  @doc "The Router input metadata of the batch's newest message, as Slack ingress sends it."
  @impl true
  def router_metadata(batch, connect) do
    target =
      Enum.find(batch.messages_json, List.last(batch.messages_json) || %{}, fn message ->
        message["message_id"] == batch.target_message_id
      end)

    %{
      "provider" => "slack",
      "connect_id" => batch.connect_id,
      "workspace_id" => text(connect["workspace_id"]),
      "channel_id" => batch.chat_id,
      "channel_type" => "channel",
      "thread_ts" =>
        if(batch.thread_key == "", do: batch.target_message_id, else: batch.thread_key),
      "message_ts" => batch.target_message_id,
      "event_ts" => batch.target_message_id,
      "event_type" => "message",
      "event_id" => "triage:" <> batch.id
    }
    |> Map.merge(author(text(target["sender_id"])))
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
    |> Map.new()
    |> ProviderRecipientIdentity.put(connect)
  end

  # A person is a Slack user id; an alert's author is an app or bot, which
  # Slack ingress marks `app_authored` and never passes as a person.
  defp author(""), do: %{}

  defp author("A" <> _ = app_id), do: %{"app_authored" => true, "source_app_id" => app_id}

  defp author(sender_id) do
    if Regex.match?(@user_id, sender_id),
      do: %{"user_id" => sender_id},
      else: %{"app_authored" => true, "source_bot_id" => sender_id}
  end

  @impl true
  def router_allowed?(_batch, _connect), do: true

  @impl true
  def router_reacts?, do: true

  # One live Slack Web API call; `:provider_call` replaces it in tests.
  defp call(batch, connect, operation, params, opts) do
    case Keyword.get(opts, :provider_call) do
      fun when is_function(fun, 5) ->
        fun.("slack", batch.router_agent_id, connect, operation, params)

      nil ->
        api(connect, operation, params)
    end
  end

  defp api(connect, "reactions.add", params),
    do: Provider.react(connect, params["channel"], params["timestamp"], params["name"], :add)

  defp api(connect, "chat.postMessage", params),
    do: Provider.post_triage_reply(nil, connect, params)

  defp api(connect, operation, params) do
    token = API.installation(connect)

    result =
      case operation do
        "users.info" ->
          API.user_info(token, params["user"])

        "emoji.list" ->
          API.request_form(token, "emoji.list", %{})["emoji"]

        "conversations.info" ->
          API.conversation_info(token, params["channel"])

        "conversations.history" ->
          token
          |> API.conversation_history(params["channel"], page_opts(params))
          |> page_map()

        "conversations.replies" ->
          token
          |> API.conversation_replies(params["channel"], params["ts"], page_opts(params))
          |> page_map()
      end

    {:ok, result}
  rescue
    error in [API.Error, ArgumentError] -> {:error, Exception.message(error)}
  end

  defp page_map({messages, cursor}), do: %{"messages" => messages, "next_cursor" => cursor}

  defp page_opts(params) do
    [
      cursor: params["cursor"],
      oldest: params["oldest"],
      latest: params["latest"],
      inclusive: params["inclusive"],
      limit: params["limit"]
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp put_present(map, _key, value) when value in [nil, ""], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  ## Admin

  # A channel the bot is in, read live: an id of no channel, an archived or
  # direct conversation, or one the bot has not joined is not taken.
  @impl true
  def valid_chat_id?(connect, chat_id),
    do: Regex.match?(@channel_id, chat_id) and joined_channel(connect, chat_id) != nil

  @impl true
  def bot_identity(connect), do: connect["bot_user_id"]

  @impl true
  def overview_fields(_connect), do: %{}

  # The channels the bot is in (`users.conversations`), one page.
  @impl true
  def list_chats(connect) do
    page =
      connect
      |> API.installation()
      |> API.list_user_conversation_page(
        limit: 200,
        types: ["public_channel", "private_channel"],
        exclude_archived: true
      )

    {:ok,
     %{
       chats:
         for(
           %{"id" => id} = channel <- page["channels"],
           Regex.match?(@channel_id, to_string(id)),
           channel["is_archived"] != true,
           do: %{chat_id: id, chat_name: text(channel["name"])}
         ),
       complete: text(page["next_cursor"]) == ""
     }}
  rescue
    _exception -> {:error, :provider_unavailable}
  end

  @impl true
  def one_chat(connect, chat_id) do
    with true <- Regex.match?(@channel_id, chat_id) || {:error, :invalid_request},
         %{} = channel <- joined_channel(connect, chat_id) || {:error, :not_found} do
      {:ok, %{chats: [%{chat_id: chat_id, chat_name: text(channel["name"])}], complete: true}}
    end
  end

  @impl true
  def chat_name(connect, chat_id) do
    case joined_channel(connect, chat_id) do
      %{"name" => name} when is_binary(name) -> name
      _not_joined -> nil
    end
  end

  defp joined_channel(connect, chat_id) do
    case connect |> API.installation() |> API.conversation_info(chat_id) do
      %{"is_member" => true} = channel ->
        if channel["is_archived"] == true or channel["is_im"] == true or
             channel["is_mpim"] == true,
           do: nil,
           else: channel

      _not_joined ->
        nil
    end
  rescue
    _exception -> nil
  end
end
