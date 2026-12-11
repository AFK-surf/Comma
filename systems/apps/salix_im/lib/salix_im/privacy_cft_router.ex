defmodule SalixIM.PrivacyCftRouter do
  @moduledoc """
  Inbound routing of the global privacy Feishu / Lark bot: the connects of a
  `privacy` Group (`SalixIM.LarkSuiteInboundGate` answers `{:privacy, _}`).
  `SalixIM.ProviderHTTP` (Feishu) and `SalixIM.LarkInbound` (Lark) hand it the
  same events on the request URL and the long connection.

  Each `(group, connect, chat)` has its own binding
  (`SalixStore.PrivacyCftBindings`): one Worker (`purpose`
  `privacy_cft_worker`, `SalixAgent.PrivacyCftPolicy`) and one Task. Two chats
  never share a Worker, a Task or a Session. The Group's Router is never an
  input: it is the Task's delegator in name only and receives nothing of it.

  A message is taken only when it is for the bot: any message of a private
  chat, and a group message that mentions the bot or replies to a message of
  the bot. Any other group message is answered as ignored and kept nowhere.
  A taken message enters the chat's Task through the chat's provider
  Participant; the Worker's answer goes back the same way. Nothing is
  mirrored or recorded: no message mirror or record, no observation, no
  triage, no receipt, no thread mark. The Worker reads earlier messages of
  its own chat from Feishu or Lark when it needs them.

  When the bot leaves a chat (it is removed, or the chat is disbanded) the
  binding is retired: the Task is deleted (a tombstone), the Worker archived,
  its scope and the binding deleted. A message after that starts a new
  binding with a new Worker and a new Task. A binding idle for seven days is
  retired the same way by `sweep/2`, which runs a bounded step each time a
  binding is created.

  The binding's `external` flag decides what the Worker may read. A group is
  internal only when Feishu or Lark says `external: false` for it; a private
  chat only when its sender is of the app's own tenant. Anything else,
  including a failed read, is external.
  """

  require Logger

  alias SalixIM.{ConversationServer, GroupDirectory, ProviderConversationInput, TaskPlacement}
  alias SalixIM.Ports.PrivacyCftWorkers
  alias SalixIM.Provider.LarkSuite.{Addressee, Message}
  alias SalixIM.ProviderRecipientIdentity
  alias SalixStore.{CasRecord, Ids, Keys, PrivacyCftBindings}

  @idle_ms 7 * 24 * 60 * 60 * 1000
  @touch_ms 60 * 60 * 1000
  @sweep_retire_limit 5

  @type result :: {:ok, atom()} | {:ignored, atom()} | {:error, term()}

  @doc "Handles one admitted event of a `privacy` Group's connect."
  @spec handle(String.t(), map(), map()) :: result()
  def handle(provider, connect, envelope)
      when provider in ["feishu", "lark"] and is_map(connect) and is_map(envelope) do
    event_type = text(at(envelope, ["header", "event_type"]))

    cond do
      event_type == "im.message.receive_v1" ->
        message(provider, connect, envelope)

      event_type in SalixIM.ChatPresence.LarkSuite.leave_events() ->
        left(connect, text(at(envelope, ["event", "chat_id"])), event_ms(envelope))

      # Being added means the bot was not in the chat: whatever binding is left
      # from before (a leave event that never came) is retired, so the next
      # message starts afresh.
      event_type == SalixIM.LarkChatJoin.event_type() ->
        left(connect, text(at(envelope, ["event", "chat_id"])), event_ms(envelope))

      true ->
        {:ignored, :event_not_routed}
    end
  end

  # ---- messages ----

  defp message(provider, connect, envelope) do
    message = map(at(envelope, ["event", "message"]))
    sender = map(at(envelope, ["event", "sender"]))
    message_id = text(message["message_id"])
    chat_id = text(message["chat_id"])

    cond do
      message_id == "" or chat_id == "" ->
        {:error, :invalid_envelope}

      own_message?(connect, sender) ->
        {:ignored, :own_message}

      not from_owner?(connect, text(at(sender, ["sender_id", "open_id"]))) ->
        {:ignored, :not_owner}

      not for_bot?(provider, connect, message) ->
        {:ignored, :not_for_bot}

      true ->
        with {:ok, binding} <- ensure_binding(provider, connect, envelope, message, sender),
             {:ok, _appended} <- append(provider, connect, binding, message, sender) do
          {:ok, :queued}
        end
    end
  end

  defp for_bot?(provider, connect, message) do
    text(message["chat_type"]) == "p2p" or Addressee.mentions_self?(connect, message) or
      reply_to_bot?(provider, connect, text(message["parent_id"]))
  end

  # A reply names the message it answers; whether that is the bot's is read
  # from Feishu or Lark. An unreadable parent is not the bot's.
  defp reply_to_bot?(_provider, _connect, ""), do: false

  defp reply_to_bot?(provider, connect, parent_id) do
    case api(provider).get(connect, "/im/v1/messages/#{URI.encode_www_form(parent_id)}") do
      {:ok, %{"items" => [%{"sender" => %{} = sender} | _]}} ->
        text(sender["sender_type"]) in ["app", "bot"] and
          text(sender["id"]) in Enum.reject(
            [text(connect["bot_open_id"]), text(connect["app_id"])],
            &(&1 == "")
          )

      _unreadable ->
        false
    end
  end

  defp own_message?(connect, sender) do
    ids = map(sender["sender_id"])
    id = [text(ids["open_id"]), text(ids["app_id"])] |> Enum.find("", &(&1 != ""))

    text(sender["sender_type"]) in ["app", "bot"] and id != "" and
      id in [text(connect["bot_open_id"]), text(connect["app_id"])]
  end

  # As every Feishu and Lark connect: one person's bot takes its owner only.
  defp from_owner?(%{"owner_only" => true} = connect, open_id) do
    owner = text(connect["owner_open_id"])
    owner != "" and open_id == owner
  end

  defp from_owner?(connect, open_id) do
    case text(connect["owner_open_id"]) do
      "" -> true
      owner -> open_id == owner
    end
  end

  defp append(provider, connect, binding, message, sender) do
    open_id = text(at(sender, ["sender_id", "open_id"]))

    with {:ok, participant} <- ensure_participant(provider, connect, binding) do
      ConversationServer.append_group_conversation_message(
        binding["group_id"],
        binding["conversation_id"],
        %{
          "kind" => "message",
          "participant_id" => participant["participant_id"],
          "actor_type" => "provider_user",
          "provider" => provider,
          "user_id" => open_id,
          "role_label" => provider <> "_user",
          "content" =>
            ProviderConversationInput.content_with_attachments(
              [],
              message_text(connect, message),
              []
            ),
          "metadata" => %{
            "provider" => provider,
            "connect_id" => binding["connect_id"],
            "chat_id" => binding["chat_id"],
            "chat_type" => text(message["chat_type"]),
            "message_id" => text(message["message_id"]),
            "sender_open_id" => open_id
          },
          # Feishu or Lark sends an event again when it got no answer; the
          # Task takes one message ID once.
          "source_message_id" => text(message["message_id"]),
          "created_at" => created_at(message)
        }
        |> ProviderRecipientIdentity.mark_trusted_provider_message()
      )
    end
  end

  # The chat's Participant: the Task's answers go to the chat, never to a
  # person on their own. It is ensured again by every message.
  defp ensure_participant(provider, connect, binding) do
    target = %{
      "provider" => provider,
      "connect_id" => text(connect["connect_id"]),
      "chat_id" => binding["chat_id"]
    }

    attrs =
      ProviderConversationInput.provider_participant(target, %{
        "role_label" => provider <> "_chat",
        "notification_filter" => %{"messages" => "all", "statuses" => "none"},
        "payload" => %{"chat_type" => binding["chat_type"]}
      })

    ConversationServer.ensure_group_conversation_provider_participant(
      binding["group_id"],
      binding["conversation_id"],
      attrs
    )
  end

  defp message_text(connect, message) do
    bot = text(connect["bot_open_id"])

    rendered =
      message["mentions"]
      |> List.wrap()
      |> Enum.filter(&(is_map(&1) and text(&1["key"]) != ""))
      |> Enum.reduce(Message.text(message), fn mention, acc ->
        own? = bot != "" and text(at(mention, ["id", "open_id"])) == bot
        name = text(mention["name"])

        if own? or name == "",
          do: String.replace(acc, text(mention["key"]), ""),
          else: String.replace(acc, text(mention["key"]), "@" <> name)
      end)
      |> String.trim()

    cond do
      rendered != "" -> rendered
      Message.attachments(message) != [] -> "[a message with an attachment]"
      true -> "[a message with no text]"
    end
  end

  defp created_at(message) do
    case Integer.parse(text(message["create_time"])) do
      {ms, ""} when ms > 0 -> ms
      _ -> now()
    end
  end

  # ---- bindings ----

  defp ensure_binding(provider, connect, envelope, message, sender) do
    group_id = text(connect["group_id"])
    connect_id = text(connect["connect_id"])
    chat_id = text(message["chat_id"])

    case PrivacyCftBindings.get(group_id, connect_id, chat_id) do
      {:ok, %{"status" => status} = binding} when status in ["active", "provisioning"] ->
        # An internal group that turned external is forgotten before its next
        # message: its Session may hold what it read of `/org`.
        if turned_external?(provider, connect, binding) do
          with :ok <- retire(binding),
               do: ensure_binding(provider, connect, envelope, message, sender)
        else
          if status == "active",
            do: with({:ok, binding} <- touch(binding), do: refresh_scope(binding)),
            else: provision(binding)
        end

      {:ok, %{"status" => "retiring"} = binding} ->
        with :ok <- retire(binding),
             do: ensure_binding(provider, connect, envelope, message, sender)

      {:ok, _invalid} ->
        {:error, :invalid_privacy_binding}

      :none ->
        external = external?(provider, connect, envelope, message, sender)

        with {:ok, binding} <-
               PrivacyCftBindings.update(group_id, connect_id, chat_id, fn
                 nil ->
                   new_binding(provider, group_id, connect_id, chat_id, message, external)

                 current ->
                   {:unchanged, current}
               end),
             {:ok, binding} <- provision(binding) do
          sweep(group_id)
          {:ok, binding}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp new_binding(provider, group_id, connect_id, chat_id, message, external) do
    timestamp = now()

    %{
      "version" => 1,
      "status" => "provisioning",
      "provider" => provider,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "chat_id" => chat_id,
      "chat_type" => if(text(message["chat_type"]) == "p2p", do: "p2p", else: "group"),
      "external" => external,
      "nonce" => Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false),
      "created_at" => timestamp,
      "last_active_at" => timestamp
    }
  end

  # Every step is idempotent: the Worker and Task IDs follow from the binding's
  # nonce, so two deliveries at once make one Worker and one Task.
  defp provision(%{"status" => "active"} = binding), do: {:ok, binding}

  defp provision(binding) do
    worker_agent_id = worker_agent_id(binding)

    with {:ok, group} <- GroupDirectory.get_group(binding["group_id"]),
         router_agent_id when router_agent_id != "" <- text(group["router_agent_id"]),
         {:ok, _scope} <-
           PrivacyCftBindings.put_worker_scope(
             worker_agent_id,
             worker_scope(binding, worker_agent_id)
           ),
         {:ok, _worker} <-
           PrivacyCftWorkers.ensure_worker(
             group["tenant_id"],
             binding["group_id"],
             worker_agent_id,
             %{"name" => worker_name(binding), "system_prompt" => worker_prompt(binding)}
           ),
         {:ok, created} <-
           TaskPlacement.create_privacy_task_conversation(
             binding["group_id"],
             router_agent_id,
             worker_agent_id,
             %{
               "client_request_id" => "privacy-cft:" <> binding["nonce"],
               "title" => worker_name(binding),
               "content" => opening(binding),
               "conversation_metadata" => %{
                 "privacy_cft" => Map.take(binding, ~w(provider connect_id chat_id))
               }
             }
           ),
         conversation_id when conversation_id != "" <- text(created["conversation_id"]) do
      nonce = binding["nonce"]

      PrivacyCftBindings.update(binding["group_id"], binding["connect_id"], binding["chat_id"], fn
        %{"nonce" => ^nonce, "status" => "provisioning"} = current ->
          current
          |> Map.put("status", "active")
          |> Map.put("worker_agent_id", worker_agent_id)
          |> Map.put("conversation_id", conversation_id)

        %{"nonce" => ^nonce} = current ->
          {:unchanged, current}

        _replaced ->
          {:error, :privacy_binding_replaced}
      end)
    else
      "" -> {:error, :privacy_router_missing}
      {:error, _reason} = error -> error
      other -> {:error, {:privacy_provision_failed, other}}
    end
  end

  # The scope of the binding's Worker (`SalixAgent.PrivacyCftPolicy`). Its
  # `chat_type` is `p2p` only for a binding of a private chat; anything else,
  # a missing one too, is `group`, which unlocks nothing.
  defp worker_scope(binding, worker_agent_id) do
    %{
      "version" => 1,
      "agent_id" => worker_agent_id,
      "group_id" => binding["group_id"],
      "provider" => binding["provider"],
      "connect_id" => binding["connect_id"],
      "chat_id" => binding["chat_id"],
      "chat_type" => if(binding["chat_type"] == "p2p", do: "p2p", else: "group"),
      "external" => binding["external"] != false
    }
  end

  # A Worker scope written before it carried `chat_type` gets it, from the
  # binding, on the chat's next message: one read, and a write only when the
  # scope differs. Until then the Worker has no personal document reads. A
  # failed read or write leaves the scope as it was; the message still goes
  # to the binding's Task.
  defp refresh_scope(%{"worker_agent_id" => agent_id} = binding)
       when is_binary(agent_id) and agent_id != "" do
    wanted = worker_scope(binding, agent_id)

    case PrivacyCftBindings.worker_scope(agent_id) do
      {:ok, ^wanted} ->
        :ok

      {:ok, %{"agent_id" => ^agent_id} = current} ->
        if Map.take(current, Map.keys(wanted)) != wanted,
          do: PrivacyCftBindings.put_worker_scope(agent_id, Map.merge(current, wanted))

      _none_or_error ->
        :ok
    end

    {:ok, binding}
  end

  defp refresh_scope(binding), do: {:ok, binding}

  defp touch(binding) do
    if now() - (binding["last_active_at"] || 0) < @touch_ms do
      {:ok, binding}
    else
      nonce = binding["nonce"]

      case PrivacyCftBindings.update(
             binding["group_id"],
             binding["connect_id"],
             binding["chat_id"],
             fn
               %{"nonce" => ^nonce} = current -> Map.put(current, "last_active_at", now())
               _other -> {:error, :privacy_binding_replaced}
             end
           ) do
        {:ok, touched} -> {:ok, touched}
        # The message is still for this binding's Task.
        {:error, _reason} -> {:ok, binding}
      end
    end
  end

  # A Worker ID of the binding's Group, derived from its nonce.
  defp worker_agent_id(binding) do
    <<number::unsigned-64, _::binary>> =
      :crypto.hash(:sha256, "privacy-cft:" <> binding["nonce"])

    body =
      "9" <>
        String.pad_leading(Integer.to_string(rem(number, 1_000_000_000_000_000_000)), 18, "0")

    Ids.agent_id_prefix_for_group!(binding["group_id"]) <> body
  end

  defp worker_name(%{"chat_type" => "p2p"}), do: "Privacy chat (private)"
  defp worker_name(_binding), do: "Privacy chat (group)"

  defp worker_prompt(binding) do
    read_tool = "im_api.#{binding["provider"]}.get_chat_history"

    """
    You are the organization's privacy assistant in one #{label(binding)} chat.
    You serve this chat only: connect_id #{binding["connect_id"]}, chat_id #{binding["chat_id"]}.
    Each message of this chat that is for you comes into your Task; your answer in the Task goes back to the chat.
    You keep no long-term memory, and nothing of this chat reaches any other chat or Agent.
    To read earlier messages of this chat, call #{read_tool} with this connect_id and chat_id.
    #{if binding["external"] == false, do: "This is an internal chat: you may read the organization's public files under /org.", else: "This chat may include people outside the organization: you have no organization files."}
    """ <> personal_docs_prompt(binding)
  end

  # Only an internal private chat's Worker reads the person's own documents
  # (`SalixAgent.PrivacyCftPolicy.personal_docs?/1`).
  defp personal_docs_prompt(%{"chat_type" => "p2p", "external" => false} = binding) do
    provider = binding["provider"]

    """
    When the person asks about their own #{label(binding)} documents, wiki, Base, spreadsheets, Minutes or cloud space, read them as that person, read-only: call the im_api.#{provider} read operations (such as im_api.#{provider}.search_docs and im_api.#{provider}.fetch_doc) with connect_id #{binding["connect_id"]}. They run only with the person's own read-only sign-in, never as the bot.
    If a read says the person is not signed in, or their sign-in expired, call privacy_im.sign_in with action start, send them the link to confirm in #{label(binding)}, then call it with action status. Never ask anyone for a token, a password or to run a command.
    You may also search and read the public web.
    """
  end

  defp personal_docs_prompt(_binding), do: ""

  defp opening(binding) do
    "Privacy chat opened for #{label(binding)} chat #{binding["chat_id"]}. " <>
      "Its messages for you follow."
  end

  defp label(%{"provider" => "feishu"}), do: "Feishu"
  defp label(_binding), do: "Lark"

  # ---- external ----

  defp external?(_provider, _connect, envelope, %{"chat_type" => "p2p"}, sender) do
    app_tenant = text(at(envelope, ["header", "tenant_key"]))
    sender_tenant = text(sender["tenant_key"])
    not (app_tenant != "" and sender_tenant == app_tenant)
  end

  defp external?(provider, connect, _envelope, message, _sender),
    do: chat_external(provider, connect, text(message["chat_id"])) != false

  # `true`, `false`, or `:unknown` when the chat cannot be read.
  defp chat_external(provider, connect, chat_id) do
    case api(provider).get(connect, "/im/v1/chats/#{URI.encode_www_form(chat_id)}") do
      {:ok, %{"external" => false}} -> false
      {:ok, %{"external" => true}} -> true
      _unreadable -> :unknown
    end
  end

  # Read again for each taken message of an internal group. A read that fails
  # keeps the last answer: a passing error never downgrades a group for good.
  defp turned_external?(provider, connect, %{"chat_type" => "group", "external" => false} = b),
    do: chat_external(provider, connect, b["chat_id"]) == true

  defp turned_external?(_provider, _connect, _binding), do: false

  # ---- leaving ----

  defp left(_connect, "", _event_ms), do: {:error, :invalid_envelope}

  defp left(connect, chat_id, event_ms) do
    case PrivacyCftBindings.get(text(connect["group_id"]), text(connect["connect_id"]), chat_id) do
      # Feishu and Lark deliver an event at least once, and the privacy path
      # keeps no receipt: a membership event from before the binding was made
      # (a late or repeated delivery) leaves the binding as it is. An event
      # without a readable time retires it.
      {:ok, %{"created_at" => created_at}} when is_integer(event_ms) and event_ms < created_at ->
        {:ignored, :stale_membership_event}

      {:ok, binding} ->
        with :ok <- retire(binding), do: {:ok, :handled}

      :none ->
        {:ignored, :bot_left_chat}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Retires one binding: marks it `retiring`, deletes its Task, archives its
  Worker, deletes the Worker's scope and then the binding. Every step is
  idempotent; a binding left `retiring` is finished by its next event or
  sweep.
  """
  @spec retire(map(), keyword()) :: :ok | {:error, term()}
  def retire(binding, opts \\ []) do
    nonce = binding["nonce"]
    idle_before = Keyword.get(opts, :idle_before)
    group_id = binding["group_id"]
    worker_agent_id = text(binding["worker_agent_id"])

    worker_agent_id =
      if worker_agent_id == "" and is_binary(nonce),
        do: worker_agent_id(binding),
        else: worker_agent_id

    with {:ok, _marked} <-
           PrivacyCftBindings.update(group_id, binding["connect_id"], binding["chat_id"], fn
             %{"nonce" => ^nonce} = current ->
               # The sweep read an idle binding; a message since then keeps it.
               if is_integer(idle_before) and current["status"] != "retiring" and
                    (current["last_active_at"] || 0) >= idle_before,
                  do: {:error, :active},
                  else: Map.put(current, "status", "retiring")

             nil ->
               {:error, :gone}

             _other ->
               {:error, :privacy_binding_replaced}
           end),
         :ok <- delete_task(group_id, text(binding["conversation_id"])),
         :ok <- PrivacyCftWorkers.archive_worker(worker_agent_id),
         :ok <- PrivacyCftBindings.delete_worker_scope(worker_agent_id) do
      PrivacyCftBindings.delete(group_id, binding["connect_id"], binding["chat_id"])
    else
      {:error, :gone} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp delete_task(_group_id, ""), do: :ok

  defp delete_task(group_id, conversation_id) do
    case ConversationServer.delete_group_conversation(group_id, conversation_id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      {:error, {:not_found, _}} -> :ok
      {:error, _reason} = error -> error
    end
  end

  # ---- idle sweep ----

  @doc """
  One bounded step of the idle sweep of a Group: one page of its bindings
  after the stored key, retiring at most #{@sweep_retire_limit} that were
  idle for #{div(@idle_ms, 24 * 60 * 60 * 1000)} days (or stuck being made or
  retired that long). Errors are logged, never raised.
  """
  @spec sweep(String.t(), keyword()) :: :ok
  def sweep(group_id, opts \\ []) do
    cutoff = Keyword.get(opts, :now, now()) - @idle_ms
    key = Keys.ctl_privacy_cft_sweep(group_id)

    cursor =
      case CasRecord.get(key) do
        {:ok, %{"cursor" => cursor}} when is_binary(cursor) -> cursor
        _none -> nil
      end

    case PrivacyCftBindings.page(group_id, after: cursor) do
      {:ok, bindings, next} ->
        bindings
        |> Enum.filter(&((&1["last_active_at"] || 0) < cutoff))
        |> Enum.take(@sweep_retire_limit)
        |> Enum.each(fn binding ->
          case retire(binding, idle_before: cutoff) do
            :ok ->
              :ok

            {:error, :active} ->
              :ok

            {:error, reason} ->
              Logger.warning("privacy chat binding not retired", reason: inspect(reason))
          end
        end)

        CasRecord.update(key, fn _current -> %{"cursor" => next} end)
        :ok

      # A cursor that no longer lists starts the next step from the first key.
      {:error, reason} ->
        Logger.warning("privacy chat sweep failed", reason: inspect(reason))
        CasRecord.update(key, fn _current -> %{"cursor" => nil} end)
        :ok
    end
  end

  # ---- helpers ----

  # The event's time in milliseconds (`header.create_time`, a string or an
  # integer), or `nil`. A value in seconds is scaled.
  defp event_ms(envelope) do
    case at(envelope, ["header", "create_time"]) do
      value when is_integer(value) and value > 0 ->
        scale_ms(value)

      value when is_binary(value) ->
        case Integer.parse(String.trim(value)) do
          {int, ""} when int > 0 -> scale_ms(int)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp scale_ms(value) when value < 100_000_000_000, do: value * 1_000
  defp scale_ms(value), do: value

  defp api("feishu"), do: SalixIM.Provider.Feishu.API
  defp api("lark"), do: SalixIM.Provider.Lark.API

  defp now, do: SystemsClock.system_time(:millisecond)

  defp at(value, []), do: value
  defp at(%{} = map, [key | rest]), do: at(Map.get(map, key), rest)
  defp at(_value, _path), do: nil

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
