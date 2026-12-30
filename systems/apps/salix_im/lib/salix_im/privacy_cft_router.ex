defmodule SalixIM.PrivacyCftRouter do
  @moduledoc """
  Inbound routing of the chats that are answered on their own, never by a
  Group's Router:

    * `handle/3`: every chat of the global privacy Feishu / Lark bot, the
      connects of a `privacy` Group (`SalixIM.LarkSuiteInboundGate` answers
      `{:privacy, _}`). `SalixIM.ProviderHTTP` (Feishu) and
      `SalixIM.LarkInbound` (Lark) hand it the same events on the request URL
      and the long connection.
    * `take/4`: the external Feishu, Lark and Telegram chats of any other
      Group. `SalixIM.ProviderConnects.enqueue_group_router_im_provider_message/5`
      asks it before a control command or the Router can take an input, so what
      an external chat says never enters the Router's Session and the Router's
      memory never answers there.

  Each `(group, connect, chat)`, and in Telegram each forum topic of a chat,
  has its own binding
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

  ## External chats of other Groups

  `take/4` decides again for each input. A Feishu or Lark group is internal
  only when a live read says `external: false`; a private chat when its sender
  is of the app's own tenant, or the live read says so. A Telegram group is
  always external, and a private Telegram chat too, unless an admin named it in
  the connect's `allowed_chat_ids`. Internal chats go on to the Router.

  An external chat's message goes to that chat's own binding, always an
  `external` one. Context that asks for no answer, a bot-join event and a menu
  tap that names no chat are ignored, and so is everything external in a Group
  of another kind (`"cxo"`). Attachments are not read. Not taken: a personal
  connect (`owner_only`, or managed by the Comma product), an AI colleague's
  Group, whose senders `SalixIM.OperatorAudience` decides, and the server's own
  inputs (`source_actor_type` `provider_system`, and the `meeting.*` events).

  `authorize_delivery/1` checks each send, and each retry of one: an answer
  leaves only while its Task is still the chat's active binding, and an
  internal binding's only while the chat has not turned external. A shared
  Task's answer to a Feishu or Lark group leaves only while that group is
  inside (`shared_chat/2`).
  """

  require Logger

  alias SalixIM.{
    ConversationAudience,
    ConversationServer,
    GroupDirectory,
    LarkAudience,
    ProviderConnects,
    ProviderConversationInput,
    TaskPlacement
  }

  alias SalixIM.Ports.PrivacyCftWorkers
  alias SalixIM.Provider.LarkSuite.{Addressee, Message}
  alias SalixIM.ProviderRecipientIdentity
  alias SalixStore.{CasRecord, Ids, Keys, PrivacyCftBindings}

  @idle_ms 7 * 24 * 60 * 60 * 1000
  @touch_ms 60 * 60 * 1000
  @sweep_retire_limit 5
  @attachment_only "[a message with an attachment]"
  @no_text "[a message with no text]"
  @max_quoted_bytes 2_000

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

  # ---- external chats of other Groups ----

  @doc """
  Decides one Router input of a Group that is not `privacy`. `:none` means it
  goes on to the Router; `{:ok, :queued}` that the external chat's own Task took
  it; `{:error, {:ignored, :external_chat}}` that nobody does. Any other error
  took nothing, and the provider's own retry sends it again.

  `opts` are those of the funnel: `:trusted_source_text` is what the person
  wrote, and `:sender_tenant_key` the Feishu or Lark tenant of the sender.
  """
  @spec take(map(), map(), String.t(), keyword()) :: :none | {:ok, :queued} | {:error, term()}
  def take(group, metadata, source_message_id, opts \\ [])

  def take(%{"operator" => true}, _metadata, _source_message_id, _opts), do: :none

  def take(group, %{"provider" => provider} = metadata, source_message_id, opts)
      when provider in ["feishu", "lark", "telegram"] do
    if chat_input?(metadata) do
      with {:ok, connect} <-
             ProviderConnects.get_active_connect_by_id(
               group["group_id"],
               text(metadata["connect_id"]),
               provider
             ) do
        if personal_connect?(connect) or internal_input?(provider, connect, metadata, opts),
          do: :none,
          else: take_external(group, provider, connect, metadata, source_message_id, opts)
      end
    else
      :none
    end
  end

  def take(_group, _metadata, _source_message_id, _opts), do: :none

  # What someone of a chat did: it names the chat, or it is a menu tap, which
  # names only the person.
  defp chat_input?(metadata) do
    metadata["source_actor_type"] != "provider_system" and
      not String.starts_with?(text(metadata["event_type"]), "meeting.") and
      (text(metadata["chat_id"]) != "" or menu_tap?(metadata))
  end

  defp menu_tap?(metadata), do: text(metadata["menu_event_key"]) != ""

  defp personal_connect?(connect),
    do: connect["owner_only"] == true or connect["managed_by"] == "comma_product"

  defp internal_input?("telegram", connect, metadata, _opts) do
    chat_id = text(metadata["chat_id"])
    allowed = connect["allowed_chat_ids"]

    ConversationAudience.trusted_internal_chat?(connect, chat_id) or
      (text(metadata["chat_type"]) == "private" and is_list(allowed) and chat_id in allowed)
  end

  defp internal_input?(_provider, connect, metadata, opts) do
    chat_id = text(metadata["chat_id"])
    sender_open_id = text(metadata["sender_open_id"])
    home = text(metadata["tenant_key"])

    cond do
      chat_id == "" ->
        ConversationAudience.trusted_external_user?(connect, sender_open_id) or
          LarkAudience.reader().person_external(connect, sender_open_id) == false

      ConversationAudience.trusted_internal_chat?(connect, chat_id) ->
        true

      text(metadata["chat_type"]) == "p2p" and
          ConversationAudience.trusted_external_user?(connect, sender_open_id) ->
        true

      text(metadata["chat_type"]) == "p2p" and home != "" and
          text(opts[:sender_tenant_key]) == home ->
        true

      true ->
        LarkAudience.reader().chat_external(connect, chat_id) == false
    end
  end

  defp take_external(group, provider, connect, metadata, source_message_id, opts) do
    if group["project_kind"] in [nil, "standard"] and message_for_bot?(metadata) do
      chat = %{
        "chat_id" => text(metadata["chat_id"]),
        "chat_type" => if(private?(metadata), do: "p2p", else: "group"),
        "message_thread_id" => text(get_in(opts, [:thread_context, :topic_id]))
      }

      sender = Enum.find_value(~w(sender_open_id from_user_id), "", &present(metadata[&1]))

      with {:ok, binding} <- ensure_binding(provider, connect, chat, fn -> true end),
           {:ok, _appended} <-
             append(provider, connect, binding, %{
               "chat_type" => chat["chat_type"],
               "message_id" => text(metadata["message_id"]),
               "source_message_id" => source_message_id,
               "sender_id" => sender,
               "text" => external_text(opts),
               "created_at" => metadata["source_sent_at_ms"] || now()
             }) do
        {:ok, :queued}
      end
    else
      {:error, {:ignored, :external_chat}}
    end
  end

  defp private?(metadata), do: text(metadata["chat_type"]) in ["p2p", "private"]

  # An input that asks the bot for an answer in a chat it names. Ambient text,
  # the bot's own joining and a triage batch ask for none.
  defp message_for_bot?(metadata) do
    text(metadata["chat_id"]) != "" and text(metadata["message_id"]) != "" and
      metadata["router_activation_mode"] != "context_only" and
      not Map.has_key?(metadata, "triage_contains_app")
  end

  # What the person wrote, and what they quote: nobody but them can read back
  # a Telegram chat.
  defp external_text(opts) do
    written =
      case text(opts[:trusted_source_text]) do
        "" -> if List.wrap(opts[:attachments]) == [], do: @no_text, else: @attachment_only
        written -> written
      end

    case get_in(opts, [:thread_context, :quoted]) do
      %{text: quoted, sender_name: name} ->
        reply_to = %{"text" => quoted, "sender_name" => name}
        written <> SalixIM.GroupTriage.quoted_line(%{"reply_to" => reply_to}, @max_quoted_bytes)

      _none ->
        written
    end
  end

  defp present(value), do: if(text(value) != "", do: text(value))

  @doc """
  Forgets a chat of a Group that is not `privacy` when the bot leaves it: its
  external binding is retired. The Group's other state is not touched. A
  failure is logged; the idle sweep finishes it.
  """
  @spec forget(map(), map()) :: :ok
  def forget(connect, envelope) do
    case left(connect, text(at(envelope, ["event", "chat_id"])), event_ms(envelope)) do
      {:error, reason} when reason != :invalid_envelope ->
        Logger.warning("external chat binding not retired", reason: inspect(reason))

      _done ->
        :ok
    end

    :ok
  end

  # ---- sending ----

  @doc """
  Whether a delivery of a bound chat's Task may still go out. `:ok` for any
  other delivery. `{:error, reason, false}` ends it; `true` tries it again.
  """
  @spec authorize_delivery(map()) :: :ok | {:error, term(), boolean()}
  def authorize_delivery(
        %{"conversation_privacy_cft" => %{"connect_id" => connect_id, "chat_id" => _} = chat} =
          rec
      ) do
    conversation_id = rec["conversation_id"]

    case PrivacyCftBindings.get(
           rec["agent_group_id"],
           connect_id,
           PrivacyCftBindings.place(chat)
         ) do
      {:ok, %{"status" => "active", "conversation_id" => ^conversation_id} = binding} ->
        still_internal(binding)

      {:error, reason} ->
        {:error, reason, true}

      _retired_or_replaced ->
        {:error, :chat_binding_retired, false}
    end
  end

  def authorize_delivery(%{"participant_provider" => provider} = rec)
      when provider in ["feishu", "lark"] do
    payload = rec["participant_payload"] || %{}
    chat_id = text(payload["chat_id"])

    if chat_id == "" or private?(payload) do
      :ok
    else
      case ProviderConnects.get_active_connect_by_id(
             rec["agent_group_id"],
             text(payload["connect_id"]),
             provider
           ) do
        {:ok, connect} ->
          case shared_chat(connect, chat_id) do
            :ok -> :ok
            {:error, :external_chat} -> {:error, :external_chat, false}
            {:error, reason} -> {:error, reason, reason != :not_found}
          end

        # The send itself refuses a connect that is gone.
        {:error, _reason} ->
          :ok
      end
    end
  end

  def authorize_delivery(_rec), do: :ok

  @doc """
  Whether a Feishu or Lark group chat may still share a Task of its Group, in
  either direction: `:ok` while a live read says the chat is inside,
  `{:error, :external_chat}` once it has outside members, and
  `{:error, :audience_unknown}` when it cannot be read. A thread bound to a
  Task (`SalixIM.ProviderThreadTaskBinding`) and a Task's Participants outlive
  the audience they were made for, so each message and each send asks again.

  `:ok` without a read for the chats `take/4` leaves to the Group: those of a
  personal connect, of an AI colleague's Group and of a Group of another kind.
  """
  @spec shared_chat(map(), String.t()) :: :ok | {:error, term()}
  def shared_chat(connect, chat_id) do
    if personal_connect?(connect) do
      :ok
    else
      case GroupDirectory.get_group(connect["group_id"]) do
        {:ok, %{"operator" => true}} ->
          :ok

        {:ok, %{"project_kind" => kind}} when kind not in [nil, "standard"] ->
          :ok

        {:ok, _standard} ->
          if ConversationAudience.trusted_internal_chat?(connect, chat_id),
            do: :ok,
            else: inside(LarkAudience.reader().chat_external(connect, chat_id))

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp inside(false), do: :ok
  defp inside(true), do: {:error, :external_chat}
  defp inside(_unknown), do: {:error, :audience_unknown}

  defp still_internal(%{"external" => false, "chat_type" => "group"} = binding) do
    case ProviderConnects.get_active_connect_by_id(
           binding["group_id"],
           binding["connect_id"],
           binding["provider"]
         ) do
      {:ok, connect} ->
        if turned_external?(connect, binding),
          do: {:error, :external_chat, false},
          else: :ok

      {:error, :not_found} ->
        {:error, :connect_not_found, false}

      {:error, reason} ->
        {:error, reason, true}
    end
  end

  defp still_internal(_binding), do: :ok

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
        external? = fn -> external?(provider, connect, envelope, message, sender) end

        with {:ok, binding} <- ensure_binding(provider, connect, message, external?),
             {:ok, _appended} <-
               append(provider, connect, binding, %{
                 "chat_type" => text(message["chat_type"]),
                 "message_id" => message_id,
                 # Feishu or Lark sends an event again when it got no answer;
                 # the Task takes one message ID once.
                 "source_message_id" => message_id,
                 "sender_id" => text(at(sender, ["sender_id", "open_id"])),
                 "text" => message_text(connect, message),
                 "created_at" => created_at(message)
               }) do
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

  defp append(provider, connect, binding, message) do
    sender_key = if provider == "telegram", do: "from_user_id", else: "sender_open_id"

    with {:ok, participant} <- ensure_participant(provider, connect, binding) do
      ConversationServer.append_group_conversation_message(
        binding["group_id"],
        binding["conversation_id"],
        %{
          "kind" => "message",
          "participant_id" => participant["participant_id"],
          "actor_type" => "provider_user",
          "provider" => provider,
          "user_id" => message["sender_id"],
          "role_label" => provider <> "_user",
          "content" =>
            ProviderConversationInput.content_with_attachments(
              [],
              message["text"],
              []
            ),
          "metadata" =>
            %{
              "provider" => provider,
              "connect_id" => binding["connect_id"],
              "chat_id" => binding["chat_id"],
              "chat_type" => message["chat_type"],
              "message_id" => message["message_id"],
              sender_key => message["sender_id"]
            }
            |> Map.merge(Map.take(binding, ["message_thread_id"])),
          "source_message_id" => message["source_message_id"],
          "created_at" => message["created_at"]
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

    # The answer goes back to the topic the Task is of.
    target = Map.merge(target, Map.take(binding, ["message_thread_id"]))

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
      Message.attachments(message) != [] -> @attachment_only
      true -> @no_text
    end
  end

  defp created_at(message) do
    case Integer.parse(text(message["create_time"])) do
      {ms, ""} when ms > 0 -> ms
      _ -> now()
    end
  end

  # ---- bindings ----

  # `external?` is asked only when the chat has no binding yet.
  defp ensure_binding(provider, connect, message, external?) do
    group_id = text(connect["group_id"])
    connect_id = text(connect["connect_id"])
    place = PrivacyCftBindings.place(message)

    case PrivacyCftBindings.get(group_id, connect_id, place) do
      {:ok, %{"status" => status} = binding} when status in ["active", "provisioning"] ->
        # An internal group that turned external is forgotten before its next
        # message: its Session may hold what it read of `/org`.
        if turned_external?(connect, binding) do
          with :ok <- retire(binding),
               do: ensure_binding(provider, connect, message, external?)
        else
          if status == "active",
            do: with({:ok, binding} <- touch(binding), do: refresh_scope(binding)),
            else: provision(binding)
        end

      {:ok, %{"status" => "retiring"} = binding} ->
        with :ok <- retire(binding),
             do: ensure_binding(provider, connect, message, external?)

      {:ok, _invalid} ->
        {:error, :invalid_privacy_binding}

      :none ->
        external = external?.()

        with {:ok, binding} <-
               PrivacyCftBindings.update(group_id, connect_id, place, fn
                 nil ->
                   new_binding(provider, group_id, connect_id, message, external)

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

  defp new_binding(provider, group_id, connect_id, message, external) do
    timestamp = now()

    %{
      "version" => 1,
      "status" => "provisioning",
      "provider" => provider,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "chat_id" => text(message["chat_id"]),
      "chat_type" => if(text(message["chat_type"]) == "p2p", do: "p2p", else: "group"),
      "external" => external,
      "nonce" => Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false),
      "created_at" => timestamp,
      "last_active_at" => timestamp
    }
    |> Map.merge(topic(message))
  end

  # Only a message of a Telegram forum topic names one (`take_external/6`): a
  # Feishu or Lark event's own `message` has no such field.
  defp topic(%{"message_thread_id" => topic}) when is_binary(topic) and topic != "",
    do: %{"message_thread_id" => topic}

  defp topic(_message), do: %{}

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
                 "privacy_cft" =>
                   Map.take(binding, ~w(provider connect_id chat_id message_thread_id external))
               }
             }
           ),
         conversation_id when conversation_id != "" <- text(created["conversation_id"]) do
      nonce = binding["nonce"]

      PrivacyCftBindings.update(
        binding["group_id"],
        binding["connect_id"],
        PrivacyCftBindings.place(binding),
        fn
          %{"nonce" => ^nonce, "status" => "provisioning"} = current ->
            current
            |> Map.put("status", "active")
            |> Map.put("worker_agent_id", worker_agent_id)
            |> Map.put("conversation_id", conversation_id)

          %{"nonce" => ^nonce} = current ->
            {:unchanged, current}

          _replaced ->
            {:error, :privacy_binding_replaced}
        end
      )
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
             PrivacyCftBindings.place(binding),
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

  # Telegram has no chat history to read.
  defp history_prompt(%{"provider" => "telegram"}), do: ""

  defp history_prompt(binding),
    do:
      "To read earlier messages of this chat, call im_api.#{binding["provider"]}.get_chat_history with this connect_id and chat_id."

  defp worker_prompt(binding) do
    """
    You are the organization's privacy assistant in one #{label(binding)} chat.
    You serve this chat only: connect_id #{binding["connect_id"]}, chat_id #{binding["chat_id"]}.
    Each message of this chat that is for you comes into your Task; your answer in the Task goes back to the chat.
    You keep no long-term memory, and nothing of this chat reaches any other chat or Agent.
    #{history_prompt(binding)}
    #{if binding["external"] == false, do: "This is an internal chat: you may read the organization's public files under /org.", else: "This chat may include people outside the organization: of the organization's files, you may read only those under /org/external."}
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
  defp label(%{"provider" => "telegram"}), do: "Telegram"
  defp label(_binding), do: "Lark"

  # ---- external ----

  defp external?(_provider, _connect, envelope, %{"chat_type" => "p2p"}, sender) do
    app_tenant = text(at(envelope, ["header", "tenant_key"]))
    sender_tenant = text(sender["tenant_key"])
    not (app_tenant != "" and sender_tenant == app_tenant)
  end

  defp external?(_provider, connect, _envelope, message, _sender) do
    LarkAudience.reader().chat_external(
      strip_audience_exemptions(connect),
      text(message["chat_id"])
    ) != false
  end

  # Read again for each taken message of an internal group. A read that fails
  # keeps the last answer: a passing error never downgrades a group for good.
  defp turned_external?(connect, %{"chat_type" => "group", "external" => false} = binding) do
    LarkAudience.reader().chat_external(
      strip_audience_exemptions(connect),
      binding["chat_id"]
    ) == true
  end

  defp turned_external?(_connect, _binding), do: false

  defp strip_audience_exemptions(connect) when is_map(connect),
    do: Map.drop(connect, ["trusted_internal_chat_ids", "trusted_external_user_ids"])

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
           PrivacyCftBindings.update(
             group_id,
             binding["connect_id"],
             PrivacyCftBindings.place(binding),
             fn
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
             end
           ),
         :ok <- delete_task(group_id, text(binding["conversation_id"])),
         :ok <- PrivacyCftWorkers.archive_worker(worker_agent_id),
         :ok <- PrivacyCftBindings.delete_worker_scope(worker_agent_id) do
      PrivacyCftBindings.delete(
        group_id,
        binding["connect_id"],
        PrivacyCftBindings.place(binding)
      )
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
