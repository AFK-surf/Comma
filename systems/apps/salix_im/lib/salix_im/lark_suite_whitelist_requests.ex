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

  Each request is graded once, after its claim and before its cards go out,
  and the grade is kept on the request (`level`, `reason`) for the card and
  the Data policy page's pending list (`pending/1`):

    * `"high"`: the directory does not know the person or their department,
      or they asked in a group marked external, or whether it is could not
      be read (the read failing grades high, and the cards still go out);
    * `"attention"`: a member of the tenant outside every department the
      Swarm selected (`inbound_whitelist.departments`, a sub-department
      counting for a rule that includes children);
    * `"normal"`: a member of a selected department not synced into the list
      yet, or any member when the Swarm selected no department.

  The card's header takes the grade's color and name, and its first line the
  reason; it says the person is a member of the connect's own tenant and
  names their first department when the directory gives one. A person from
  another tenant is never asked about, whether the Group's
  `inbound_whitelist.deny_external` is on or off: the sender's tenant key
  must be present and match the app's (`SalixIM.LarkSuiteInboundGate.external?/3`).

  Nothing is asked for a `"cxo"` or `"privacy"` Group, for a Group whose
  whitelist is off, for a group message that does not mention the bot, for
  a person from another tenant, or for a connect with no lead. One person has one request per connect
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
  marks it rejected. Each decision is handed to CFT's audit
  (`SalixIM.Ports.InboundWhitelist.record_decision/2`). The answer replaces the pressed card, and the other
  leads' cards are changed the same way. Each state change is a conditional
  write on the request, so a second press, a lead racing another, or the
  platform sending the press again changes nothing twice.
  """

  require Logger

  alias SalixIM.GroupDirectory
  alias SalixIM.Ports.InboundWhitelist
  alias SalixIM.Provider.LarkSuite.Addressee
  alias SalixStore.{CasRecord, Keys, S3}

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

  # A pending card's header color is its grade; a decided one's its outcome.
  @level_templates %{"high" => "red", "attention" => "orange", "normal" => "grey"}
  @status_templates %{"approved" => "green", "rejected" => "grey", "expired" => "grey"}

  @labels %{
    "zh-CN" => %{
      title: "白名单申请",
      asks: "%{who} 请求和「%{swarm}」对话，但不在它的白名单里。",
      via_p2p: "方式：私聊机器人",
      via_mention: "方式：在群聊中 @ 机器人",
      hint: "批准后，此人会被加入白名单，可以直接和这个 Swarm 对话。",
      member: "身份：本企业成员",
      department: "部门：%{name}",
      reason: "原因：%{reason}",
      levels: %{"high" => "高风险", "attention" => "需留意", "normal" => "常规"},
      reasons: %{
        "no_directory" => "通讯录里读不到这个人",
        "no_department" => "通讯录里查不到这个人的部门",
        "external_chat" => "申请所在的群是外部群",
        "chat_unknown" => "没能确认申请所在的群是不是外部群",
        "other_department" => "不在这个 Swarm 选中的部门里（跨部门申请）",
        "in_department" => "在选中的部门里，只是还没同步进名单",
        "no_rules" => "本企业员工，还没被加进名单"
      },
      approve: "批准加入白名单",
      reject: "拒绝",
      approved: "已批准 · %{who} · %{at}",
      rejected: "已拒绝 · %{who} · %{at}",
      expired: "这个申请已过期",
      done_approved: "已批准",
      done_rejected: "已拒绝",
      expired_title: "已过期",
      not_yours: "这张卡片不是发给你的，不能由你处理。",
      not_lead: "你已不是这个 Swarm 的负责人，不能处理这个申请。",
      locked: "这个 Swarm 的白名单不能在这里修改。",
      full: "白名单已满（500 人），请先在数据策略里移除成员。",
      failed: "没能处理这个申请，请稍后再试。",
      notice: "你还不在「%{swarm}」的白名单里，已请负责人 %{leads} 审批，通过后就可以直接对话。着急的话可以直接私聊负责人。"
    },
    "en" => %{
      title: "Whitelist request",
      asks: "%{who} wants to talk to \"%{swarm}\" but is not on its whitelist.",
      via_p2p: "How: a private message to the bot",
      via_mention: "How: mentioned the bot in a group",
      hint: "Approve to add them to the whitelist so they can talk to this Swarm.",
      member: "Who: a member of your organization",
      department: "Department: %{name}",
      reason: "Why: %{reason}",
      levels: %{"high" => "High risk", "attention" => "Needs a look", "normal" => "Routine"},
      reasons: %{
        "no_directory" => "the directory does not know this person",
        "no_department" => "the directory has no department for this person",
        "external_chat" => "they asked in an external group",
        "chat_unknown" => "could not check whether the group is external",
        "other_department" => "outside the departments this Swarm selected",
        "in_department" => "in a selected department, not synced into the list yet",
        "no_rules" => "a member of your organization not on the list yet"
      },
      approve: "Approve",
      reject: "Reject",
      approved: "Approved · %{who} · %{at}",
      rejected: "Rejected · %{who} · %{at}",
      expired: "This request expired",
      done_approved: "Approved",
      done_rejected: "Rejected",
      expired_title: "Expired",
      not_yours: "This card was sent to someone else. You cannot decide it.",
      not_lead: "You no longer lead this Swarm. You cannot decide this request.",
      locked: "This Swarm's whitelist cannot be changed here.",
      full: "The whitelist is full (500 people). Remove someone in the data policy first.",
      failed: "The request could not be handled. Try again later.",
      notice:
        "You are not on the whitelist of \"%{swarm}\" yet. We asked its lead %{leads} to approve you; after that you can talk to it. If it is urgent, message the lead directly."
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
         :ok <- same_tenant(provider, connect, envelope),
         {:ok, group} <- group(connect),
         :ok <- askable_group(group),
         {:ok, recipients} <- recipients(connect, group),
         {:ok, record} <- claim(connect, ask, group, recipients) do
      record = Map.merge(record, assess(provider, connect, ask, group))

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
        {:ok, %{open_id: open_id, via: "p2p", chat_id: ""}}

      Addressee.mentions_self?(connect, message) ->
        {:ok, %{open_id: open_id, via: "mention", chat_id: text(message["chat_id"])}}

      true ->
        {:skip, :not_for_bot}
    end
  end

  # A person from another tenant is never asked about: the card would make
  # their way in one press, which is the path a deceived lead could open.
  defp same_tenant(provider, connect, envelope) do
    if SalixIM.LarkSuiteInboundGate.external?(provider, connect, envelope),
      do: {:skip, :external_applicant},
      else: :ok
  end

  # The request's grade (see the module doc), from the directory and the
  # chat, read with the app's own token. Any read that fails grades high;
  # none stops the cards.
  @max_department_walk 10

  defp assess(provider, connect, ask, group) do
    case user_departments(provider, connect, ask.open_id) do
      :unknown ->
        grade("high", "no_directory", nil)

      {:ok, []} ->
        grade("high", "no_department", nil)

      {:ok, department_ids} ->
        {name, lineage} = lineage(provider, connect, department_ids)

        chat =
          if ask.via == "mention", do: external_chat(provider, connect, ask.chat_id), else: false

        case {chat, department_rules(connect, group)} do
          {true, _rules} -> grade("high", "external_chat", name)
          {:unknown, _rules} -> grade("high", "chat_unknown", name)
          {false, []} -> grade("normal", "no_rules", name)
          {false, rules} -> grade(rule_level(rules, department_ids, lineage), nil, name)
        end
    end
  end

  defp grade(level, reason, department) do
    reason = reason || if(level == "normal", do: "in_department", else: "other_department")

    %{"level" => level, "reason" => reason}
    |> put_present("department", department)
  end

  defp rule_level(rules, department_ids, lineage) do
    direct = MapSet.new(department_ids)

    in_selected? =
      Enum.any?(rules, fn rule ->
        id = rule["department_id"]
        MapSet.member?(direct, id) or (rule["include_children"] != false and id in lineage)
      end)

    if in_selected?, do: "normal", else: "attention"
  end

  defp department_rules(connect, group) do
    connect_id = text(connect["connect_id"])

    for %{"connect_id" => ^connect_id, "department_id" => id} = rule <-
          List.wrap(get_in(group, ["inbound_whitelist", "departments"])),
        is_binary(id) and id != "",
        do: rule
  end

  defp user_departments(provider, connect, open_id) do
    case api(provider).get(
           connect,
           "/contact/v3/users/#{URI.encode_www_form(open_id)}",
           %{"user_id_type" => "open_id", "department_id_type" => "open_department_id"}
         ) do
      {:ok, %{"user" => %{} = user}} ->
        {:ok, for(id <- List.wrap(user["department_ids"]), is_binary(id) and id != "", do: id)}

      _unknown ->
        :unknown
    end
  end

  # The first department's name, and every ancestor of the person's
  # departments (at most #{@max_department_walk} reads), for rules that include
  # sub-departments.
  defp lineage(provider, connect, department_ids) do
    {name, _parent} = department(provider, connect, hd(department_ids))

    {ancestors, _reads} =
      Enum.reduce(department_ids, {[], 0}, fn id, acc -> walk_up(provider, connect, id, acc) end)

    {name, Enum.uniq(ancestors)}
  end

  defp walk_up(_provider, _connect, _id, {acc, reads}) when reads >= @max_department_walk,
    do: {acc, reads}

  defp walk_up(provider, connect, id, {acc, reads}) do
    case department(provider, connect, id) do
      {_name, parent} when parent in [nil, "", "0"] -> {acc, reads + 1}
      {_name, parent} -> walk_up(provider, connect, parent, {[parent | acc], reads + 1})
    end
  end

  defp department(provider, connect, id) do
    case api(provider).get(
           connect,
           "/contact/v3/departments/#{URI.encode_www_form(id)}",
           %{"user_id_type" => "open_id", "department_id_type" => "open_department_id"}
         ) do
      {:ok, %{"department" => %{} = dept}} ->
        name =
          case dept["name"] do
            name when is_binary(name) and name != "" ->
              name |> String.trim() |> String.slice(0, 60)

            _none ->
              nil
          end

        {name, text(dept["parent_department_id"])}

      _unknown ->
        {nil, nil}
    end
  end

  # `true` for a group marked external, `false` for one that is not, and
  # `:unknown` when it could not be read.
  defp external_chat(_provider, _connect, ""), do: :unknown

  defp external_chat(provider, connect, chat_id) do
    case api(provider).get(connect, "/im/v1/chats/#{URI.encode_www_form(chat_id)}", %{}) do
      {:ok, %{"external" => external}} when is_boolean(external) -> external
      _unknown -> :unknown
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
               |> put_present("department", record["department"])
               |> put_present("level", record["level"])
               |> put_present("reason", record["reason"])
               |> promote()

             current ->
               {:unchanged, current}
           end) do
        {:ok, _record} ->
          notify_applicant(provider, connect, record, Map.keys(cards), group, locale)

        {:error, reason} ->
          Logger.warning("whitelist request not kept", reason: inspect(reason))
      end
    end
  end

  # The applicant learns who was asked, by mention, so they know whom to
  # turn to.
  defp notify_applicant(provider, connect, %{"via" => "p2p"} = record, leads, group, locale) do
    mentions = Enum.map_join(leads, " ", &"<at user_id=\"#{escape(&1)}\"></at>")
    text = label(locale, :notice, swarm: swarm_name(group), leads: mentions)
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

  defp notify_applicant(_provider, _connect, _record, _leads, _group, _locale), do: :ok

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
  # Pending list
  # ---------------------------------------------------------------------------

  # A record untouched this long is past any claim, pending deadline and
  # cooldown: it can no longer be pending, nor hold anyone's place.
  @stale_ms @pending_ms + @cooldown_ms
  @list_pages 10
  @max_reads 200
  @max_deletes 200

  @doc """
  The Group's requests still waiting for a lead (`sending`, `pending` or
  `approving`, less than seven days from their claim), newest first: whom,
  through which connect and how, with the grade, reason and department kept
  on the request. A request a lead decided is gone from it at once.

  It lists the Group's request records by their last write: one untouched
  for eight days cannot be pending and is not read. Up to #{@max_deletes} of
  those are deleted, each only if unchanged since the listing; a delete that
  fails is logged and the list answers anyway. At most #{@list_pages} pages
  of keys are listed and #{@max_reads} recent records read.
  """
  @spec pending(String.t()) :: {:ok, [map()]} | {:error, term()}
  def pending(group_id) when is_binary(group_id) do
    now = now()

    with {:ok, objects} <- list_requests(Keys.ctl_im_whitelist_requests_prefix(group_id)) do
      {recent, stale} =
        Enum.split_with(objects, fn object ->
          case modified_ms(object) do
            nil -> true
            ms -> ms > now - @stale_ms
          end
        end)

      prune(stale)

      requests =
        recent
        |> Enum.sort_by(&(modified_ms(&1) || now), :desc)
        |> Enum.take(@max_reads)
        |> Enum.flat_map(&open_request(&1, now))
        |> Enum.sort_by(& &1["created_at"], :desc)

      {:ok, requests}
    end
  end

  defp list_requests(prefix), do: list_requests(prefix, nil, @list_pages, [])

  defp list_requests(_prefix, _token, 0, acc), do: {:ok, acc}

  defp list_requests(prefix, token, pages, acc) do
    opts = if token, do: [continuation_token: token], else: []

    case S3.list(prefix, opts) do
      {:ok, %{objects: objects, next: nil}} ->
        {:ok, acc ++ objects}

      {:ok, %{objects: objects, next: next}} ->
        list_requests(prefix, next, pages - 1, acc ++ objects)

      {:error, _reason} = error ->
        error
    end
  end

  defp modified_ms(%{last_modified: modified}) when is_binary(modified) do
    case DateTime.from_iso8601(modified) do
      {:ok, at, _offset} -> DateTime.to_unix(at, :millisecond)
      _invalid -> nil
    end
  end

  defp modified_ms(_object), do: nil

  # Best effort: a delete that fails, or finds the record changed, is logged.
  defp prune(stale) do
    for %{key: key, etag: etag} <- Enum.take(stale, @max_deletes) do
      case S3.delete(key, if_match: etag) do
        {:error, reason} -> Logger.info("whitelist request not pruned", reason: inspect(reason))
        _deleted -> :ok
      end
    end

    :ok
  rescue
    exception ->
      Logger.warning("whitelist requests not pruned", reason: Exception.message(exception))
      :ok
  end

  defp open_request(%{key: key}, now) do
    case CasRecord.get(key) do
      {:ok, %{"status" => status} = record}
      when status in ["sending", "pending", "approving"] ->
        if deadline(record) > now, do: [public_request(record)], else: []

      _other ->
        []
    end
  end

  defp public_request(record) do
    %{
      "connect_id" => text(record["connect_id"]),
      "id" => text(record["applicant_open_id"]),
      "via" => text(record["via"]),
      "level" =>
        if(record["level"] in ["high", "attention", "normal"], do: record["level"], else: "high"),
      "reason" => text(record["reason"]),
      "department" => record["department"],
      "created_at" => int(record["created_at"])
    }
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
          else: expire_cards(provider, connect, record, group, operator, locale)

      # An approval that stopped half way is finished by the next approve,
      # while the request has not expired.
      {"approving", "approve"} ->
        if deadline(record) > now,
          do: approve(provider, connect, record, group, locale),
          else: expire_cards(provider, connect, record, group, operator, locale)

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
        record_decision(provider, rejected)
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
            record_decision(provider, approved)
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

  defp record_decision(provider, record),
    do:
      InboundWhitelist.record_decision(record["group_id"], %{
        "decision" => record["status"],
        "provider" => provider,
        "connect_id" => record["connect_id"],
        "via" => record["via"]
      })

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

  defp expire_cards(provider, connect, record, group, operator, locale) do
    response = decided(locale, record, group, "expired")
    update_other_cards(provider, connect, record, operator, response)
    {:ok, response}
  end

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

    level = if Map.has_key?(@level_templates, record["level"]), do: record["level"]

    document(
      locale,
      header(locale, level && @labels[locale][:levels][level], @level_templates[level] || "blue"),
      summary(locale, record, group) ++
        [button.(:approve, "approve", "primary_filled"), button.(:reject, "reject", "danger")]
    )
  end

  defp decided(locale, record, group, status) do
    who = "<at id=#{escape(text(record["decided_by"]))}></at>"
    # The reader's own time zone: Feishu and Lark render the instant locally.
    at =
      "<local_datetime millisecond='#{int(record["decided_at"])}' format_type='date_num'></local_datetime>"

    {line, toast_key, outcome} =
      case status do
        "approved" -> {label(locale, :approved, who: who, at: at), :done_approved, "approved"}
        "rejected" -> {label(locale, :rejected, who: who, at: at), :done_rejected, "rejected"}
        _expired -> {label(locale, :expired), :expired, "expired"}
      end

    title =
      case outcome do
        "approved" -> label(locale, :done_approved)
        "rejected" -> label(locale, :done_rejected)
        _expired -> label(locale, :expired_title)
      end

    card =
      document(
        locale,
        header(locale, title, @status_templates[outcome]),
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
              reason_line(locale, record),
              label(locale, :asks, who: who, swarm: escape(swarm_name(group))),
              label(locale, :member),
              department_line(locale, record["department"]),
              label(locale, via),
              label(locale, :hint)
            ]
            |> Enum.reject(&is_nil/1),
            "\n"
          )
      }
    ]
  end

  defp reason_line(locale, %{"reason" => reason}) when is_binary(reason) do
    case @labels[locale][:reasons][reason] do
      nil -> nil
      text -> label(locale, :reason, reason: text)
    end
  end

  defp reason_line(_locale, _record), do: nil

  defp department_line(locale, name) when is_binary(name) and name != "",
    do: label(locale, :department, name: escape(name))

  defp department_line(_locale, _name), do: nil

  defp header(locale, nil, template),
    do: %{"title" => plain(label(locale, :title)), "template" => template}

  defp header(locale, tag, template),
    do: %{"title" => plain(label(locale, :title) <> " · " <> tag), "template" => template}

  defp document(_locale, header, elements),
    do: %{
      "schema" => "2.0",
      "config" => %{"update_multi" => true, "enable_forward" => false},
      "header" => header,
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

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
