defmodule SalixIM.LarkSuiteWhitelistRequests do
  @moduledoc """
  Join requests for a `"standard"` Agent Swarm's inbound whitelist, on its
  Feishu and Lark connects (request URL and long connection alike).

  While the Group's whitelist is on (`SalixIM.LarkSuiteInboundGate`), a
  person outside it who writes to the bot in a private chat, or mentions the
  bot in a group, is refused. `request/3` then asks the Swarm's leads on that
  connect (`lead_principals`) once: each lead gets a card in their private
  chat with the bot, which names the person, the Swarm and how they wrote,
  with an approve and a reject button. The person's words are never read or
  kept: the refused message still goes nowhere but where the gate sends it.
  A person who wrote in a private chat is told once that a lead was asked.

  Nothing is asked for a `"cxo"` or `"privacy"` Group, for a Group whose
  whitelist is off, for a group message that does not mention the bot, or
  for a connect with no lead. One person has one request per connect
  (`SalixStore.Keys.ctl_im_whitelist_request/2`), claimed `sending` for two
  minutes before any card goes out. It becomes `pending` (seven days from
  the claim) once a card went out and the cards are kept, or `unsent` for
  five minutes when no card went out. While it is `sending`, `pending` or
  `unsent`, and for a day after a lead decided it, writing again asks
  nobody.

  `decide/3` takes a press on the card. The press names only the request id
  and the request's slot; everything else is read from the stored request
  and the Group now. A press decides only when the person who pressed is
  one of the request's recipients (and, once the cards are kept, pressed
  the card kept under their open_id), is a lead of the Group on this
  connect now, the Group is `"standard"`, and the request is `sending` or
  `pending` (or `approving`) and less than seven days old. Approving adds the person's key to the
  Group's `inbound_whitelist.members` (`SalixIM.Ports.InboundWhitelist`,
  at most 500, nobody removed), then marks the request approved; rejecting
  marks it rejected. The answer replaces the pressed card, and the other
  leads' cards are changed the same way. Each state change is a conditional
  write on the request, so a second press, a lead racing another, or the
  platform sending the press again changes nothing twice.
  """

  require Logger

  alias SalixIM.GroupDirectory
  alias SalixIM.Ports.InboundWhitelist
  alias SalixIM.Provider.LarkSuite.Addressee
  alias SalixStore.{CasRecord, Keys}

  @marker "cft_whitelist_request"
  @pending_ms 7 * 24 * 60 * 60 * 1000
  @cooldown_ms 24 * 60 * 60 * 1000
  # The claim holds its place while the cards go out.
  @sending_ms 2 * 60 * 1000
  # No card went out: the next message asks again after this.
  @unsent_ms 5 * 60 * 1000
  # A connect's leads are a few people; a card each, in one callback.
  @max_recipients 10
  @slot ~r/\A[0-9a-f]{64}\z/
  @request_id ~r/\A[0-9a-f]{32}\z/

  @labels %{
    "zh-CN" => %{
      title: "白名单申请",
      asks: "%{who} 请求和「%{swarm}」对话，但不在它的白名单里。",
      via_p2p: "方式：私聊机器人",
      via_mention: "方式：在群聊中 @ 机器人",
      hint: "批准后，此人会被加入白名单，可以直接和这个 Swarm 对话。",
      approve: "批准加入白名单",
      reject: "拒绝",
      approved: "%{who} 已批准",
      rejected: "%{who} 已拒绝",
      expired: "这个申请已过期",
      done_approved: "已批准",
      done_rejected: "已拒绝",
      not_yours: "这张卡片不是发给你的，不能由你处理。",
      not_lead: "你已不是这个 Swarm 的负责人，不能处理这个申请。",
      locked: "这个 Swarm 的白名单不能在这里修改。",
      full: "白名单已满（500 人），请先在数据策略里移除成员。",
      failed: "没能处理这个申请，请稍后再试。",
      notice: "你还不在「%{swarm}」的白名单里，已请负责人审批，通过后就可以直接对话。"
    },
    "en" => %{
      title: "Whitelist request",
      asks: "%{who} wants to talk to \"%{swarm}\" but is not on its whitelist.",
      via_p2p: "How: a private message to the bot",
      via_mention: "How: mentioned the bot in a group",
      hint: "Approve to add them to the whitelist so they can talk to this Swarm.",
      approve: "Approve",
      reject: "Reject",
      approved: "Approved by %{who}",
      rejected: "Rejected by %{who}",
      expired: "This request expired",
      done_approved: "Approved",
      done_rejected: "Rejected",
      not_yours: "This card was sent to someone else. You cannot decide it.",
      not_lead: "You no longer lead this Swarm. You cannot decide this request.",
      locked: "This Swarm's whitelist cannot be changed here.",
      full: "The whitelist is full (500 people). Remove someone in the data policy first.",
      failed: "The request could not be handled. Try again later.",
      notice:
        "You are not on the whitelist of \"%{swarm}\" yet. A lead was asked to approve you; after that you can talk to it."
    }
  }

  # ---------------------------------------------------------------------------
  # Asking
  # ---------------------------------------------------------------------------

  @doc """
  Asks the connect's leads about the sender of a refused message, when the
  message is one that asks (see the module doc). Best effort and always
  `:ok`: the refused callback is answered as before whatever happens here.
  """
  @spec request(String.t(), map(), map()) :: :ok
  def request(provider, connect, envelope)
      when provider in ["feishu", "lark"] and is_map(connect) and is_map(envelope) do
    with {:ok, ask} <- asking_message(connect, envelope),
         {:ok, group} <- group(connect),
         :ok <- askable_group(group),
         {:ok, recipients} <- recipients(connect, group),
         {:ok, record} <- claim(connect, ask, group, recipients) do
      send_cards(provider, connect, record, group)
    else
      {:skip, reason} ->
        Logger.info("whitelist request not sent", reason: reason, provider: provider)

      {:error, reason} ->
        Logger.warning("whitelist request failed", reason: inspect(reason), provider: provider)
    end

    :ok
  end

  def request(_provider, _connect, _envelope), do: :ok

  # A person's message in a private chat, or a group message that mentions
  # the bot. Nothing of the message is kept but how it reached the bot.
  defp asking_message(connect, envelope) do
    message = map(at(envelope, ["event", "message"]))
    sender = map(at(envelope, ["event", "sender"]))
    open_id = text(at(sender, ["sender_id", "open_id"]))

    cond do
      text(at(envelope, ["header", "event_type"])) != "im.message.receive_v1" ->
        {:skip, :not_a_message}

      text(sender["sender_type"]) not in ["", "user"] or open_id == "" ->
        {:skip, :not_a_person}

      open_id == text(connect["bot_open_id"]) ->
        {:skip, :not_a_person}

      text(message["chat_type"]) == "p2p" ->
        {:ok, %{open_id: open_id, via: "p2p"}}

      Addressee.mentions_self?(connect, message) ->
        {:ok, %{open_id: open_id, via: "mention"}}

      true ->
        {:skip, :not_for_bot}
    end
  end

  defp askable_group(group) do
    cond do
      group["project_kind"] not in [nil, "standard"] -> {:skip, :restricted_project}
      not match?(%{"restricted" => true}, group["inbound_whitelist"]) -> {:skip, :whitelist_off}
      true -> :ok
    end
  end

  # The open_ids of the Group's leads on this connect, from `lead_principals`.
  defp recipients(connect, group) do
    case lead_open_ids(connect, group) do
      [] -> {:skip, :no_lead}
      leads -> {:ok, Enum.take(leads, @max_recipients)}
    end
  end

  defp lead_open_ids(connect, group) do
    connect_id = text(connect["connect_id"])

    group["lead_principals"]
    |> List.wrap()
    |> Enum.flat_map(fn key ->
      case SalixAgent.Principal.decode(key) do
        {:ok, {:provider_user, ^connect_id, open_id}} when open_id != "" -> [open_id]
        _other -> []
      end
    end)
    |> Enum.uniq()
  end

  # One request per person and connect. A request still going out, pending
  # and not expired, unsent within five minutes, or decided within the last
  # day keeps its place; anything else is replaced by a new request, in one
  # conditional write, so two messages at once ask the leads once.
  defp claim(connect, ask, group, recipients) do
    now = now()
    slot = Keys.whitelist_request_slot(text(connect["connect_id"]), ask.open_id)

    fresh = %{
      "request_id" => random_id(),
      "slot" => slot,
      "group_id" => group["group_id"],
      "connect_id" => text(connect["connect_id"]),
      "applicant_open_id" => ask.open_id,
      "via" => ask.via,
      "status" => "sending",
      "recipients" => recipients,
      "cards" => %{},
      "created_at" => now,
      "expires_at" => now + @sending_ms
    }

    case CasRecord.update(key(connect, slot), fn current ->
           if open?(current, now), do: {:error, :already_asked}, else: fresh
         end) do
      {:ok, record} -> {:ok, record}
      {:error, :already_asked} -> {:skip, :already_asked}
      {:error, _reason} = error -> error
    end
  end

  defp open?(nil, _now), do: false

  defp open?(%{"status" => status} = record, now)
       when status in ["sending", "unsent"],
       do: int(record["expires_at"]) > now

  defp open?(%{"status" => status} = record, now) when status in ["pending", "approving"],
    do: deadline(record) > now

  defp open?(%{"status" => status} = record, now) when status in ["approved", "rejected"],
    do: int(record["decided_at"]) + @cooldown_ms > now

  defp open?(_record, _now), do: false

  # A request a card went out for lasts seven days from its claim.
  defp deadline(record), do: int(record["created_at"]) + @pending_ms

  defp promote(%{"status" => "sending"} = record),
    do: record |> Map.put("status", "pending") |> Map.put("expires_at", deadline(record))

  defp promote(record), do: record

  defp send_cards(provider, connect, record, group) do
    locale = locale(provider)
    card = pending_card(locale, record, group)

    sent =
      Enum.flat_map(record["recipients"], fn open_id ->
        uuid = binary_part(record["request_id"], 0, 16) <> binary_part(hash(open_id), 0, 16)

        case post_message(provider, connect, open_id, "interactive", card, uuid) do
          {:ok, message_id} ->
            [{open_id, message_id}]

          {:error, reason} ->
            Logger.warning("whitelist request card not sent", reason: inspect(reason))
            []
        end
      end)

    request_id = record["request_id"]

    if sent == [] do
      # Nobody was asked: a message after five minutes asks again.
      _ =
        update(connect, record, fn
          %{"request_id" => ^request_id, "status" => "sending"} = current ->
            current
            |> Map.put("status", "unsent")
            |> Map.put("expires_at", now() + @unsent_ms)

          current ->
            {:unchanged, current}
        end)
    else
      cards = Map.new(sent)

      # A lead may have decided already: only the cards are added then.
      case update(connect, record, fn
             %{"request_id" => ^request_id} = current ->
               current
               |> Map.put("cards", cards)
               |> promote()

             current ->
               {:unchanged, current}
           end) do
        {:ok, _record} -> notify_applicant(provider, connect, record, group, locale)
        {:error, reason} -> Logger.warning("whitelist request not kept", reason: inspect(reason))
      end
    end
  end

  defp notify_applicant(provider, connect, %{"via" => "p2p"} = record, group, locale) do
    text = label(locale, :notice, swarm: swarm_name(group))
    uuid = binary_part(record["request_id"], 0, 16) <> "notice"

    case post_message(
           provider,
           connect,
           record["applicant_open_id"],
           "text",
           %{"text" => text},
           uuid
         ) do
      {:ok, _message_id} ->
        :ok

      {:error, reason} ->
        Logger.info("whitelist request notice not sent", reason: inspect(reason))
    end
  end

  defp notify_applicant(_provider, _connect, _record, _group, _locale), do: :ok

  defp post_message(provider, connect, open_id, msg_type, content, uuid) do
    case api(provider).post(connect, "/im/v1/messages?receive_id_type=open_id", %{
           "receive_id" => open_id,
           "msg_type" => msg_type,
           "content" => Jason.encode!(content),
           "uuid" => uuid
         }) do
      {:ok, %{"message_id" => message_id}} when is_binary(message_id) and message_id != "" ->
        {:ok, message_id}

      {:ok, _unexpected} ->
        {:error, :unexpected_response}

      {:error, _reason} = error ->
        error
    end
  end

  # ---------------------------------------------------------------------------
  # Deciding
  # ---------------------------------------------------------------------------

  @doc "Whether a Feishu or Lark `card.action.trigger` envelope presses a request card."
  @spec action?(map()) :: boolean()
  def action?(envelope) when is_map(envelope) do
    text(at(envelope, ["header", "event_type"])) == "card.action.trigger" and
      value(envelope)[@marker] == true
  end

  def action?(_envelope), do: false

  @doc """
  Decides a press on a request card of `connect`. Answers `{:ok, response}`,
  the toast and card the platform shows the presser, or `{:error, reason}`
  when the request or the Group could not be read, so the press can come
  again.
  """
  @spec decide(String.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def decide(provider, connect, envelope) when provider in ["feishu", "lark"] do
    locale = locale(provider)
    value = value(envelope)
    operator = text(at(envelope, ["event", "operator", "open_id"]))
    message_id = text(at(envelope, ["event", "context", "open_message_id"]))
    slot = text(value["slot"])
    request_id = text(value["request_id"])
    decision = text(value["decision"])

    if Regex.match?(@slot, slot) and Regex.match?(@request_id, request_id) and
         decision in ["approve", "reject"] and operator != "" and message_id != "" do
      with {:ok, record} <- read(connect, slot),
           :ok <- same_request(record, connect, request_id),
           :ok <- card_of(record, operator, message_id),
           {:ok, group} <- group(connect),
           :ok <- deciding_lead(connect, group, operator) do
        settle(provider, connect, record, group, operator, decision, locale)
      else
        {:toast, type, key} -> {:ok, toast(type, label(locale, key))}
        {:skip, _reason} -> {:ok, toast("info", label(locale, :expired))}
        {:error, _reason} = error -> error
      end
    else
      {:ok, toast("info", label(locale, :failed))}
    end
  end

  defp read(connect, slot) do
    case CasRecord.get(key(connect, slot)) do
      {:ok, record} -> {:ok, record}
      {:error, :not_found} -> {:toast, "info", :expired}
      {:error, _reason} = error -> error
    end
  end

  defp same_request(record, connect, request_id) do
    if record["request_id"] == request_id and record["connect_id"] == text(connect["connect_id"]),
      do: :ok,
      else: {:toast, "info", :expired}
  end

  # The press must come from a lead the request was sent to. Once the cards
  # are kept, it must be the card kept under that lead; before then (the
  # cards were not written back) the recipient list decides. The operator
  # comes from the verified callback, so a forwarded card is refused.
  defp card_of(record, operator, message_id) do
    cond do
      operator not in List.wrap(record["recipients"]) -> {:toast, "error", :not_yours}
      map(record["cards"])[operator] in [nil, message_id] -> :ok
      true -> {:toast, "error", :not_yours}
    end
  end

  defp deciding_lead(connect, group, operator) do
    cond do
      group["project_kind"] not in [nil, "standard"] -> {:toast, "error", :locked}
      operator not in lead_open_ids(connect, group) -> {:toast, "error", :not_lead}
      true -> :ok
    end
  end

  defp settle(provider, connect, record, group, operator, decision, locale) do
    now = now()

    case {record["status"], decision} do
      {status, _decision} when status in ["sending", "pending"] ->
        if deadline(record) > now,
          do: transition(provider, connect, record, group, operator, decision, locale),
          else: {:ok, decided(locale, record, group, "expired")}

      # An approval that stopped half way is finished by the next approve,
      # while the request has not expired.
      {"approving", "approve"} ->
        if deadline(record) > now,
          do: approve(provider, connect, record, group, locale),
          else: {:ok, decided(locale, record, group, "expired")}

      {"approving", "reject"} ->
        {:ok, toast("info", label(locale, :failed))}

      {status, _decision} when status in ["approved", "rejected"] ->
        {:ok, decided(locale, record, group, status)}

      _other ->
        {:ok, decided(locale, record, group, "expired")}
    end
  end

  defp transition(provider, connect, record, group, operator, "approve", locale) do
    case move(connect, record, ["sending", "pending"], "approving", operator) do
      {:ok, approving} -> approve(provider, connect, approving, group, locale)
      {:moved, current} -> settle(provider, connect, current, group, operator, "approve", locale)
      {:error, _reason} = error -> error
    end
  end

  defp transition(provider, connect, record, group, operator, "reject", locale) do
    case move(connect, record, ["sending", "pending"], "rejected", operator) do
      {:ok, rejected} ->
        response = decided(locale, rejected, group, "rejected")
        update_other_cards(provider, connect, rejected, operator, response)
        {:ok, response}

      {:moved, current} ->
        settle(provider, connect, current, group, operator, "reject", locale)

      {:error, _reason} = error ->
        error
    end
  end

  # The key is added before the request says approved: a write that stops
  # between the two leaves `approving`, which the next approve finishes.
  defp approve(provider, connect, record, group, locale) do
    key = "provider_user|#{record["connect_id"]}|#{record["applicant_open_id"]}"

    case InboundWhitelist.add_member(record["group_id"], key) do
      :ok ->
        case move(connect, record, ["approving"], "approved", record["decided_by"]) do
          {:ok, approved} ->
            response = decided(locale, approved, group, "approved")
            update_other_cards(provider, connect, approved, approved["decided_by"], response)
            {:ok, response}

          {:moved, current} ->
            {:ok, decided(locale, current, group, current["status"])}

          {:error, _reason} = error ->
            error
        end

      {:error, reason} ->
        _ = move(connect, record, ["approving"], "pending", nil)

        key =
          case reason do
            :inbound_whitelist_full -> :full
            :inbound_whitelist_locked -> :locked
            _other -> :failed
          end

        Logger.warning("whitelist request not approved", reason: inspect(reason))
        {:ok, toast("error", label(locale, key))}
    end
  end

  # One conditional write from a status in `from` to `to`. A request that is
  # no longer in `from` is `{:moved, current}`.
  defp move(connect, record, from, to, operator) do
    request_id = record["request_id"]

    case update(connect, record, fn current ->
           cond do
             current["request_id"] != request_id or current["status"] not in from ->
               {:error, {:moved, current}}

             to == "pending" ->
               current
               |> Map.put("status", "pending")
               |> Map.put("expires_at", deadline(current))
               |> Map.drop(["decided_by", "decided_at"])

             true ->
               current
               |> Map.put("status", to)
               |> Map.put("decided_by", operator)
               |> Map.put("decided_at", now())
           end
         end) do
      {:ok, updated} -> {:ok, updated}
      {:error, {:moved, current}} -> {:moved, current}
      {:error, _reason} = error -> error
    end
  end

  defp update(connect, record, fun),
    do:
      CasRecord.update(key(connect, record["slot"]), fn
        nil -> {:error, {:moved, %{}}}
        current -> fun.(current)
      end)

  # Best effort: the other leads' cards say what was decided.
  defp update_other_cards(provider, connect, record, operator, %{"card" => %{"data" => card}}) do
    for {open_id, message_id} <- map(record["cards"]), open_id != operator do
      case api(provider).patch(connect, "/im/v1/messages/#{URI.encode_www_form(message_id)}", %{
             "content" => Jason.encode!(card)
           }) do
        {:ok, _data} ->
          :ok

        {:error, reason} ->
          Logger.info("whitelist request card not updated", reason: inspect(reason))
      end
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Cards
  # ---------------------------------------------------------------------------

  defp pending_card(locale, record, group) do
    button = fn name, decision, type ->
      %{
        "tag" => "button",
        "name" => "cft_whitelist_" <> decision,
        "text" => plain(label(locale, name)),
        "type" => type,
        "behaviors" => [
          %{
            "type" => "callback",
            "value" => %{
              @marker => true,
              "request_id" => record["request_id"],
              "slot" => record["slot"],
              "decision" => decision
            }
          }
        ]
      }
    end

    document(
      locale,
      summary(locale, record, group) ++
        [button.(:approve, "approve", "primary_filled"), button.(:reject, "reject", "danger")]
    )
  end

  defp decided(locale, record, group, status) do
    who = "<at id=#{escape(text(record["decided_by"]))}></at>"

    {line, toast_key} =
      case status do
        "approved" -> {label(locale, :approved, who: who), :done_approved}
        "rejected" -> {label(locale, :rejected, who: who), :done_rejected}
        _expired -> {label(locale, :expired), :expired}
      end

    card =
      document(
        locale,
        summary(locale, record, group) ++
          [%{"tag" => "markdown", "content" => "<font color='grey'>#{line}</font>"}]
      )

    Map.put(toast("success", label(locale, toast_key)), "card", %{"type" => "raw", "data" => card})
  end

  defp summary(locale, record, group) do
    who = "<at id=#{escape(text(record["applicant_open_id"]))}></at>"
    via = if record["via"] == "p2p", do: :via_p2p, else: :via_mention

    [
      %{
        "tag" => "markdown",
        "content" =>
          Enum.join(
            [
              label(locale, :asks, who: who, swarm: escape(swarm_name(group))),
              label(locale, via),
              label(locale, :hint)
            ],
            "\n"
          )
      }
    ]
  end

  defp document(locale, elements),
    do: %{
      "schema" => "2.0",
      "config" => %{"update_multi" => true, "enable_forward" => false},
      "header" => %{"title" => plain(label(locale, :title)), "template" => "blue"},
      "body" => %{"elements" => elements}
    }

  defp label(locale, key, bindings \\ []) do
    Enum.reduce(bindings, @labels[locale][key], fn {name, value}, acc ->
      String.replace(acc, "%{#{name}}", value)
    end)
  end

  defp locale("feishu"), do: "zh-CN"
  defp locale("lark"), do: "en"

  defp swarm_name(group) do
    case text(group["name"]) do
      "" -> "Swarm"
      name -> name
    end
  end

  defp toast(type, content), do: %{"toast" => %{"type" => type, "content" => content}}
  defp plain(content), do: %{"tag" => "plain_text", "content" => content}

  defp escape(text), do: text |> String.replace("<", "&#60;") |> String.replace(">", "&#62;")

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # The connect's Group, as the gate read it in this callback.
  defp group(connect) do
    case GroupDirectory.get_group(text(connect["group_id"])) do
      {:ok, group} -> {:ok, group}
      {:error, :not_found} -> {:skip, :group_not_found}
      {:error, _reason} = error -> error
    end
  end

  defp key(connect, slot), do: Keys.ctl_im_whitelist_request(text(connect["group_id"]), slot)

  # A button's `value` comes back as an object, or as the JSON string of one.
  defp value(envelope) do
    case at(envelope, ["event", "action", "value"]) do
      %{} = value ->
        value

      value when is_binary(value) ->
        case Jason.decode(value) do
          {:ok, %{} = decoded} -> decoded
          _other -> %{}
        end

      _other ->
        %{}
    end
  end

  defp api("feishu"), do: SalixIM.Provider.Feishu.API
  defp api("lark"), do: SalixIM.Provider.Lark.API

  defp random_id, do: SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower)
  defp hash(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
  defp now, do: SystemsClock.system_time(:millisecond)

  defp int(value) when is_integer(value), do: value
  defp int(_value), do: 0

  defp at(value, []), do: value
  defp at(%{} = map, [key | rest]), do: at(Map.get(map, key), rest)
  defp at(_value, _path), do: nil

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
