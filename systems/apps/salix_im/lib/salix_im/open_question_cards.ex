defmodule SalixIM.OpenQuestionCards do
  @moduledoc """
  The question cards (`SalixIM.QuestionCard`) still open in one Slack,
  Feishu or Lark thread, so that a plain reply in the thread closes its card
  as a press would.

  A card is a send parameter of an Agent Message, not an entity. This is a
  disposable projection of the cards the runtime posted: their address, who
  decides, and the words to show again once answered. It holds no authority:
  the provider receipt keyed by the card (`question:<card>`, the one a press
  takes) stays the only record that a card was answered.

    * Posting a card records it here, and on Slack marks the card with
      `:bell:` while it waits.
    * A press that is taken removes it, and on Slack swaps `:bell:` for
      `:white_check_mark:`.
    * A delivered reply in the card's thread, after the card, by the person
      who decides (by any person, when the card names nobody), takes the
      card's receipt like a press, changes the card to say who answered what,
      and removes it. A later press is then told the card was answered. Only
      the newest such card of the thread closes; others stay open.

  One record per thread (`SalixStore.Keys.ctl_im_question_cards/2`) holds at
  most 5 open cards; a card is forgotten 7 days after it was recorded, and
  then closes only by a press. Each step is best effort: a failure never
  blocks the send, the delivery or the press, and only leaves a card open.
  """

  require Logger

  alias SalixIM.{ConnectPeople, ProviderReceipts, QuestionCard}
  alias SalixIM.Provider.{Feishu, Lark, Slack}
  alias SalixIM.Provider.LarkSuite.Message, as: LarkSuiteMessage
  alias SalixIM.Provider.Slack.QuestionCard, as: SlackQuestionCard
  alias SalixStore.{CasRecord, Keys}

  @max_per_thread 5
  @ttl_ms 7 * 24 * 60 * 60 * 1000
  @max_card_bytes 32_000
  @said_chars 200
  @task_supervisor SalixIM.QuestionCardTasks
  @waiting "bell"
  @answered "white_check_mark"

  @type provider :: :slack | :feishu | :lark

  # ---------------------------------------------------------------------------
  # Who decides
  # ---------------------------------------------------------------------------

  @doc """
  The send's `params` with its question's decider resolved to a user ID of
  the provider: an email is looked up once in the provider's directory; no
  decider is the sender of the message the call answers, when that message
  is of this connect and of `chat` (the Slack channel or the Feishu or Lark
  chat the card goes to). A question that does not normalize is left as it
  is, for the send to refuse it.
  """
  @spec resolve_assignee(provider(), map(), map(), String.t() | {:reply_to, String.t()} | nil) ::
          {:ok, map()} | {:error, String.t()}
  def resolve_assignee(provider, connect, %{"question" => raw} = params, chat)
      when is_map(raw) do
    case QuestionCard.normalize(raw) do
      {:ok, question} ->
        with {:ok, assignee} <- decider(provider, connect, question["assignee"], chat) do
          question =
            if assignee,
              do: Map.put(question, "assignee", assignee),
              else: Map.delete(question, "assignee")

          {:ok, Map.put(params, "question", question)}
        end

      {:error, _reason} ->
        {:ok, params}
    end
  end

  def resolve_assignee(_provider, _connect, params, _chat), do: {:ok, params}

  defp decider(provider, connect, nil, chat), do: {:ok, sender(provider, connect, chat)}

  defp decider(provider, connect, assignee, _chat) do
    cond do
      QuestionCard.user_id?(provider, assignee) ->
        {:ok, assignee}

      QuestionCard.email?(assignee) ->
        connect = Map.put(connect, "provider", Atom.to_string(provider))

        case ConnectPeople.user_id_for_email(connect, assignee) do
          {:ok, id} -> {:ok, id}
          :error -> {:error, "question.assignee #{assignee} is nobody this app can see"}
        end

      true ->
        {:error, "question.assignee is not a #{provider_name(provider)} user ID"}
    end
  end

  defp provider_name(:slack), do: "Slack"
  defp provider_name(:feishu), do: "Feishu"
  defp provider_name(:lark), do: "Lark"

  # The person whose message this call answers, when it is of this connect
  # and of the chat (or exact message) the card goes to.
  defp sender(provider, connect, {:reply_to, message_id}) do
    origin = SalixStore.ActingPerson.person(SalixIM.Provider.current_tool_context()) || %{}
    context = if is_map(origin["provider_context"]), do: origin["provider_context"], else: %{}
    user = context["sender_open_id"]

    if origin["provider"] == Atom.to_string(provider) and
         present(context["connect_id"]) == present(connect["connect_id"]) and
         present(message_id) != nil and present(context["message_id"]) == present(message_id) and
         QuestionCard.user_id?(provider, user),
       do: user
  end

  defp sender(provider, connect, chat) do
    origin = SalixStore.ActingPerson.person(SalixIM.Provider.current_tool_context()) || %{}
    context = if is_map(origin["provider_context"]), do: origin["provider_context"], else: %{}

    {chat_key, user_key} =
      if provider == :slack, do: {"channel_id", "user_id"}, else: {"chat_id", "sender_open_id"}

    user = context[user_key]

    if origin["provider"] == Atom.to_string(provider) and
         present(context["connect_id"]) == present(connect["connect_id"]) and
         present(chat) != nil and present(context[chat_key]) == present(chat) and
         QuestionCard.user_id?(provider, user),
       do: user
  end

  defp reply_origin_chat(provider, connect, message_id) do
    origin = SalixStore.ActingPerson.person(SalixIM.Provider.current_tool_context()) || %{}
    context = if is_map(origin["provider_context"]), do: origin["provider_context"], else: %{}

    if origin["provider"] == Atom.to_string(provider) and
         present(context["connect_id"]) == present(connect["connect_id"]) and
         present(message_id) != nil and present(context["message_id"]) == present(message_id),
       do: present(context["chat_id"])
  end

  # ---------------------------------------------------------------------------
  # Posted, pressed
  # ---------------------------------------------------------------------------

  @doc """
  Records a card the runtime just posted. `card` holds `"chat"`, `"thread"`
  (the Slack thread_ts, or the Feishu or Lark thread ID, blank for the chat
  itself), `"id"` (the card's Slack ts or message ID), `"posted_at_ms"`,
  the normalized `"question"`, and the words to show again: `"text"` and,
  on Slack, `"blocks"`.
  """
  @spec opened(provider(), map(), map()) :: :ok
  def opened(provider, connect, card) do
    question = card["question"] || %{}

    entry =
      %{
        "id" => card["id"],
        "assignee" => question["assignee"],
        "locale" => question["locale"],
        "posted_at_ms" => card["posted_at_ms"] || now(),
        "expires_at_ms" => now() + @ttl_ms,
        "text" => card["text"] || "",
        "blocks" => card["blocks"]
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
      |> bounded()

    with true <- present(card["id"]) != nil and present(card["chat"]) != nil,
         {:ok, _record} <-
           CasRecord.update(key(provider, connect, card["chat"], card["thread"]), fn current ->
             cards =
               current
               |> cards()
               |> Enum.reject(&(&1["id"] == entry["id"]))
               |> Kernel.++([entry])
               |> Enum.take(-@max_per_thread)

             %{"cards" => cards}
           end) do
      if provider == :slack, do: react(connect, card["chat"], card["id"], [{:add, @waiting}])
      :ok
    else
      _failed -> :ok
    end
  rescue
    error ->
      Logger.warning("question card not recorded: #{Exception.message(error)}")
      :ok
  end

  @doc """
  Records a Feishu or Lark question card from its send: the request body
  `rendered` (an interactive card this runtime drew) and the sent message.
  Anything else is not a question card and is left alone.
  """
  @spec lark_suite_opened(:feishu | :lark, map(), map(), map(), term()) :: :ok
  def lark_suite_opened(provider, connect, params, rendered, sent)
      when provider in [:feishu, :lark] do
    with %{"question" => %{} = question} <- params,
         %{"msg_type" => "interactive", "content" => content} <- rendered,
         {:ok, card} <- Jason.decode(content),
         {:ok, text, _locale} <- QuestionCard.feishu_card_question(card),
         %{"message_id" => id} = sent when is_binary(id) <- sent do
      opened(provider, connect, %{
        "chat" =>
          present(sent["chat_id"]) || present(params["receive_id"]) ||
            reply_origin_chat(provider, connect, params["message_id"]),
        "thread" => present(sent["thread_id"]) || present(params["thread_id"]),
        "id" => id,
        "posted_at_ms" =>
          case Integer.parse(to_string(sent["create_time"] || "")) do
            {at, ""} -> at
            _none -> nil
          end,
        "question" => question,
        "text" => text
      })
    else
      _other -> :ok
    end
  rescue
    _error -> :ok
  end

  # A card too big to keep closes without its words shown again.
  defp bounded(entry) do
    if byte_size(Jason.encode!(entry)) <= @max_card_bytes,
      do: entry,
      else: Map.drop(entry, ["text", "blocks"])
  end

  @doc """
  A press on the card was taken: it is no longer open, and on Slack it no
  longer waits.
  """
  @spec pressed(provider(), map(), String.t(), String.t() | nil, String.t()) :: :ok
  def pressed(provider, connect, chat, thread, id) do
    _ = forget(provider, connect, chat, thread, id)
    if provider == :slack, do: react(connect, chat, id, closed_reactions())
    :ok
  rescue
    error ->
      Logger.warning("question card not settled: #{Exception.message(error)}")
      :ok
  end

  # ---------------------------------------------------------------------------
  # A reply in the thread
  # ---------------------------------------------------------------------------

  @doc """
  After ingress delivered a message (`outcome` is what the delivery
  answered), closes the card it answers, off the callback process. Never
  changes the delivery.
  """
  @spec observe_reply(provider(), map(), map(), term()) :: :ok
  def observe_reply(provider, connect, envelope, outcome) do
    with true <- delivered?(provider, outcome),
         {:ok, reply} <- reply(provider, connect, envelope) do
      case SystemsRuntime.TaskSupervisor.start_child(@task_supervisor, fn ->
             close_on_reply(provider, connect, reply)
           end) do
        {:ok, _pid} -> :ok
        {:error, reason} -> Logger.warning("question card reply not observed: #{inspect(reason)}")
      end
    end

    :ok
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Whether a message answers a card still open in its thread, as
  `close_on_reply/3` would take it. Ingress reads it before the delivery, so
  before `observe_reply/4` closes that card. Any failure reads as `false`.
  """
  @spec answers_open_card?(provider(), map(), map()) :: boolean()
  def answers_open_card?(provider, connect, envelope) do
    case reply(provider, connect, envelope) do
      {:ok, reply} ->
        provider
        |> open(connect, reply["chat"], reply["thread"])
        |> Enum.any?(&answers?(&1, reply))

      :ignore ->
        false
    end
  rescue
    _error -> false
  catch
    :exit, _reason -> false
  end

  defp delivered?(:slack, {:ok, :accepted}), do: true
  defp delivered?(:feishu, {:ok, %{status: "queued"}}), do: true
  defp delivered?(:lark, {:ok, :queued}), do: true
  defp delivered?(_provider, _outcome), do: false

  @doc """
  Thread key for a Slack question card. A top-level card in a DM (`D...`) is
  stored at the DM level (`nil`) so a plain unthreaded DM reply closes it; a
  top-level card in a channel uses its own `ts` as the thread root.
  """
  @spec slack_thread(String.t() | nil, String.t() | nil, String.t() | nil) :: String.t() | nil
  def slack_thread(channel, thread_ts, card_ts) do
    case present(thread_ts) do
      nil ->
        if is_binary(channel) and String.starts_with?(channel, "D"),
          do: nil,
          else: present(card_ts)

      thread ->
        thread
    end
  end

  @doc """
  What a delivered message is as a reply that may close a card: `"chat"`,
  `"thread"`, `"user"`, `"at"` (when it was sent, comparable with a card's)
  and `"said"`. `:ignore` for a message of no person, of the bot, or with
  no words.
  """
  @spec reply(provider(), map(), map()) :: {:ok, map()} | :ignore
  def reply(:slack, connect, %{"event" => %{} = event}) do
    channel = present(event["channel"])
    user = present(event["user"])
    thread = present(event["thread_ts"])

    direct? =
      event["channel_type"] == "im" or (is_binary(channel) and String.starts_with?(channel, "D"))

    bot = present(connect["bot_user_id"])

    said =
      (event["text"] || "")
      |> to_string()
      |> then(&if(bot, do: String.replace(&1, "<@#{bot}>", ""), else: &1))
      |> String.trim()

    with true <- event["type"] in ["message", "app_mention"],
         true <- event["subtype"] in [nil, "thread_broadcast", "file_share"],
         true <- is_nil(event["bot_id"]) and user != nil and user != bot,
         true <- channel != nil and (thread != nil or direct?) and said != "",
         {:ok, at} <- slack_at(event["ts"]) do
      {:ok,
       %{
         "chat" => channel,
         "thread" => thread,
         "user" => user,
         "at" => at,
         "said" => said
       }}
    else
      _other -> :ignore
    end
  end

  def reply(provider, _connect, %{"header" => %{"event_type" => "im.message.receive_v1"}} = env)
      when provider in [:feishu, :lark] do
    event = map(env["event"])
    message = map(event["message"])
    sender = map(event["sender"])
    open_id = present(map(sender["sender_id"])["open_id"])

    said =
      message
      |> LarkSuiteMessage.text()
      |> String.replace(~r/@_user_\d+/, "")
      |> String.trim()

    with true <- sender["sender_type"] == "user" and open_id != nil,
         chat when is_binary(chat) <- present(message["chat_id"]),
         true <- said != "",
         {at, ""} <- Integer.parse(to_string(message["create_time"] || "")) do
      {:ok,
       %{
         "chat" => chat,
         "thread" => present(message["thread_id"]),
         # Outside a thread, a group message answers a card only as a reply
         # to it; in a private chat the next message does.
         "reply_to" =>
           if(present(message["thread_id"]) == nil and message["chat_type"] != "p2p",
             do: present(message["parent_id"]) || present(message["root_id"]) || "",
             else: nil
           ),
         "user" => open_id,
         "at" => at,
         "said" => said
       }}
    else
      _other -> :ignore
    end
  rescue
    _error -> :ignore
  end

  def reply(_provider, _connect, _envelope), do: :ignore

  @doc """
  Closes the newest open card of the reply's thread that the reply answers:
  posted before it, and naming its sender as the decider, or nobody. Takes
  the card's receipt first; a card a press answered meanwhile is only
  forgotten. Returns the closed card's ID, or `:none`.
  """
  @spec close_on_reply(provider(), map(), map()) :: {:ok, String.t()} | :none
  def close_on_reply(provider, connect, reply) do
    key = key(provider, connect, reply["chat"], reply["thread"])

    case CasRecord.get(key) do
      {:ok, record} ->
        record
        |> cards()
        |> Enum.filter(&answers?(&1, reply))
        |> Enum.reverse()
        |> close_first(provider, connect, reply)

      _none ->
        :none
    end
  rescue
    error ->
      Logger.warning("question card not closed: #{Exception.message(error)}")
      :none
  end

  defp close_first([], _provider, _connect, _reply), do: :none

  defp close_first([card | older], provider, connect, reply) do
    case take_receipt(provider, connect, reply["chat"], card["id"]) do
      {:ok, true} ->
        # Forget first: once the card shows its answer, it is no longer open.
        _ = forget(provider, connect, reply["chat"], reply["thread"], card["id"])
        rewrite(provider, connect, reply, card)
        if provider == :slack, do: react(connect, reply["chat"], card["id"], closed_reactions())
        {:ok, card["id"]}

      # A press answered it meanwhile: the next older card may still wait.
      {:ok, false} ->
        _ = forget(provider, connect, reply["chat"], reply["thread"], card["id"])
        close_first(older, provider, connect, reply)

      _failed ->
        :none
    end
  end

  defp answers?(card, reply) do
    posted_before? =
      case card["posted_at_ms"] do
        at when is_integer(at) -> at < reply["at"]
        _unknown -> false
      end

    posted_before? and card["assignee"] in [nil, reply["user"]] and
      reply["reply_to"] in [nil, card["id"]]
  end

  # The receipt a press of the card takes (`SalixIM.ProviderHTTP`,
  # `SalixIM.LarkInbound`).
  defp take_receipt(:slack, connect, chat, id),
    do: ProviderReceipts.record_slack(connect["connect_id"], "question:" <> chat <> ":" <> id)

  defp take_receipt(:feishu, connect, _chat, id),
    do: ProviderReceipts.record_feishu(connect["connect_id"], "question:" <> id)

  defp take_receipt(:lark, connect, _chat, id),
    do: ProviderReceipts.record_lark(connect["connect_id"], "question:" <> id)

  # The same change a press makes; presentation only.
  defp rewrite(:slack, connect, reply, %{"blocks" => blocks} = card) when is_list(blocks) do
    said = String.slice(reply["said"], 0, @said_chars)
    answered = SlackQuestionCard.answered_blocks(blocks, reply["user"], said, card["locale"])
    text = if (card["text"] || "") == "", do: said, else: card["text"]
    _ = Slack.update_surface(nil, connect, reply["chat"], card["id"], text, answered)
    :ok
  end

  defp rewrite(provider, connect, reply, %{"text" => text} = card)
       when provider in [:feishu, :lark] and is_binary(text) do
    said = String.slice(reply["said"], 0, @said_chars)
    answered = QuestionCard.feishu_answered_card(text, card["locale"], reply["user"], said)
    module = if provider == :lark, do: Lark, else: Feishu
    _ = module.update_card(connect, card["id"], answered)
    :ok
  end

  defp rewrite(_provider, _connect, _reply, _card), do: :ok

  # ---------------------------------------------------------------------------

  @doc "The cards still open in one thread, newest last; for tests and reads."
  @spec open(provider(), map(), String.t(), String.t() | nil) :: [map()]
  def open(provider, connect, chat, thread) do
    case CasRecord.get(key(provider, connect, chat, thread)) do
      {:ok, record} -> cards(record)
      _none -> []
    end
  end

  defp forget(provider, connect, chat, thread, id) do
    key = key(provider, connect, chat, thread)

    case CasRecord.get(key) do
      {:ok, _record} ->
        CasRecord.update(
          key,
          fn current ->
            cards = cards(current)

            if Enum.any?(cards, &(&1["id"] == id)),
              do: %{"cards" => Enum.reject(cards, &(&1["id"] == id))},
              else: {:unchanged, current}
          end,
          create: false
        )

      _none ->
        :ok
    end
  end

  # The open cards of a record, without the expired ones.
  defp cards(%{"cards" => cards}) when is_list(cards) do
    now = now()

    Enum.filter(cards, fn
      %{"id" => id, "expires_at_ms" => expires} when is_binary(id) and is_integer(expires) ->
        expires > now

      _other ->
        false
    end)
  end

  defp cards(_record), do: []

  defp key(provider, connect, chat, thread) do
    Keys.ctl_im_question_cards(
      to_string(connect["connect_id"] || ""),
      Enum.join([Atom.to_string(provider), to_string(chat || ""), to_string(thread || "")], "\0")
    )
  end

  defp closed_reactions, do: [{:remove, @waiting}, {:add, @answered}]

  # Off the caller's process: a reaction never delays a send or a press.
  defp react(connect, channel, ts, changes) do
    case SystemsRuntime.TaskSupervisor.start_child(@task_supervisor, fn ->
           Enum.each(changes, fn {action, name} ->
             case Slack.react(connect, channel, ts, name, action) do
               {:ok, _result} -> :ok
               {:error, reason} -> Logger.warning("question card mark failed: #{inspect(reason)}")
             end
           end)
         end) do
      {:ok, _pid} -> :ok
      {:error, reason} -> Logger.warning("question card mark not started: #{inspect(reason)}")
    end
  catch
    :exit, reason -> Logger.warning("question card mark not started: #{inspect(reason)}")
  end

  # A Slack ts in milliseconds, comparable with a card's `posted_at_ms`.
  defp slack_at(ts) do
    case SalixIM.SlackMessageMirror.Row.slack_ts_micros(to_string(ts || "")) do
      {:ok, micros} -> {:ok, div(micros, 1_000)}
      :error -> :error
    end
  end

  @doc false
  def slack_posted_at_ms(ts) do
    case slack_at(ts) do
      {:ok, at} -> at
      :error -> nil
    end
  end

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp present(_value), do: nil

  defp now, do: SystemsClock.system_time(:millisecond)
end
