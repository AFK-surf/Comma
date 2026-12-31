defmodule SalixIM.DreamingSkillCards do
  @moduledoc """
  Approval cards for a Dreaming Skill proposal on the `"cxo"` Agent Swarm's
  Feishu and Lark connects (request URL and long connection alike).

  CFT owns the proposal (`BridgeForTeams.DreamingSkillProposals`). It picks
  the recipients (the Organization owners on the `"cxo"` Swarm's connects),
  stores them, and then calls `send/5` once per recipient. A card shows the
  Skill name, its description, its text up to the view's `"body_limit"`
  (CFT decides it, and approves on a card only a Skill that fits) and the
  names of the target Swarms, with an approve and a reject button. It never shows a message or
  conversation: the proposal holds none.

  `decide/3` takes a press. The button names only the proposal and the
  decision. CFT decides through `SalixIM.Ports.DreamingSkillProposals`
  from the stored proposal and the live memberships, with the operator from
  the verified callback, so a forwarded card or a demoted owner decides
  nothing. The answer replaces the pressed card at once, before the Skill
  reaches its targets (CFT delivers it afterwards and changes the cards to
  show the result). The other recipients' cards are changed the same way,
  best effort. A repeated press changes nothing.
  """

  require Logger

  alias SalixIM.ConnectPeople
  alias SalixIM.Ports.DreamingSkillProposals

  @marker "cft_dreaming_skill"
  @proposal_id ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @max_targets 20

  @labels %{
    "zh-CN" => %{
      title: "Skill 下发审批",
      asks: "CXO 提议把 Skill“%{name}”下发给以下部门 Swarm：%{targets}",
      description: "说明：%{description}",
      hint: "批准后 Skill 只会加到没有同名 Skill 的 Swarm；部门已有的同名 Skill 保持不变。",
      approve: "批准下发",
      reject: "拒绝下发",
      approved: "%{who} 已批准",
      rejected: "%{who} 已拒绝",
      revoked: "%{who} 已撤回",
      delivery: "已下发 %{distributed} 个，同名跳过 %{skipped}，失败 %{failed}",
      delivering: "正在下发…",
      expired: "这个提案已不能处理",
      done_approved: "已批准",
      done_rejected: "已拒绝",
      not_yours: "这张卡片不是发给你的，不能由你处理。",
      not_owner: "你已不是组织 Owner，不能处理这个提案。",
      failed: "无法处理这个提案，稍后重试。",
      too_long: "这个 Skill 正文太长，卡片显示不全，不能在卡片上批准。前往后台或通过 API 看完全文后再批准。"
    },
    "en" => %{
      title: "Skill delivery approval",
      asks: "The CXO proposes the Skill \"%{name}\" for these Swarms: %{targets}",
      description: "Description: %{description}",
      hint:
        "Approve to add the Skill to each Swarm that has no Skill of that name. A Swarm's own Skill of that name stays as it is.",
      approve: "Approve delivery",
      reject: "Reject delivery",
      approved: "Approved by %{who}",
      rejected: "Rejected by %{who}",
      revoked: "Revoked by %{who}",
      delivery: "Delivered: %{distributed}, skipped (same name): %{skipped}, failed: %{failed}",
      delivering: "Delivering…",
      expired: "This proposal can no longer be decided",
      done_approved: "Approved",
      done_rejected: "Rejected",
      not_yours: "This card was sent to someone else. You cannot decide it.",
      not_owner: "You are no longer an owner of the organization. You cannot decide this.",
      failed: "The proposal could not be handled. Try again later.",
      too_long:
        "This Skill is too long to show in full on the card, so it cannot be approved here. Read all of it and approve it in the dashboard or the API."
    }
  }

  # ---------------------------------------------------------------------------
  # Sending
  # ---------------------------------------------------------------------------

  @doc """
  Sends the approval card of `view` to `open_id` in its private chat with the
  bot of `connect_id`. `{:ok, message_id}` or `{:error, reason}`.
  """
  @spec send(String.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def send(tenant_id, group_id, connect_id, open_id, view)
      when is_binary(open_id) and open_id != "" and is_map(view) do
    with {:ok, connect} <- lark_suite_connect(tenant_id, group_id, connect_id) do
      provider = connect["provider"]
      card = pending_card(locale(provider), view)
      uuid = binary_part(hash(text(view["proposal_id"]) <> ":" <> open_id), 0, 32)

      case api(provider).post(connect, "/im/v1/messages?receive_id_type=open_id", %{
             "receive_id" => open_id,
             "msg_type" => "interactive",
             "content" => Jason.encode!(card),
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
  end

  def send(_tenant_id, _group_id, _connect_id, _open_id, _view), do: {:error, :invalid_request}

  @doc """
  Changes a card sent by `send/5` to show `view` as decided. Best effort:
  `:ok` or `{:error, reason}`.
  """
  @spec update(String.t(), String.t(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def update(tenant_id, group_id, connect_id, message_id, view)
      when is_binary(message_id) and message_id != "" and is_map(view) do
    with {:ok, connect} <- lark_suite_connect(tenant_id, group_id, connect_id) do
      card = decided_card(locale(connect["provider"]), view)

      case api(connect["provider"]).patch(
             connect,
             "/im/v1/messages/#{URI.encode_www_form(message_id)}",
             %{"content" => Jason.encode!(card)}
           ) do
        {:ok, _data} -> :ok
        {:error, _reason} = error -> error
      end
    end
  end

  def update(_tenant_id, _group_id, _connect_id, _message_id, _view),
    do: {:error, :invalid_request}

  # ---------------------------------------------------------------------------
  # Deciding
  # ---------------------------------------------------------------------------

  @doc "Whether a Feishu or Lark `card.action.trigger` envelope presses an approval card."
  @spec action?(map()) :: boolean()
  def action?(envelope) when is_map(envelope) do
    text(at(envelope, ["header", "event_type"])) == "card.action.trigger" and
      value(envelope)[@marker] == true
  end

  def action?(_envelope), do: false

  @doc """
  Decides a press on an approval card of `connect`. Answers `{:ok, response}`,
  the toast and card the platform shows the presser, or `{:error, reason}`
  when CFT could not answer, so the press can come again.
  """
  @spec decide(String.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def decide(provider, connect, envelope) when provider in ["feishu", "lark"] do
    locale = locale(provider)
    value = value(envelope)
    operator = text(at(envelope, ["event", "operator", "open_id"]))
    message_id = text(at(envelope, ["event", "context", "open_message_id"]))
    proposal_id = text(value["proposal_id"])
    decision = text(value["decision"])

    if Regex.match?(@proposal_id, proposal_id) and decision in ["approve", "reject"] and
         operator != "" and message_id != "" do
      request = %{
        "tenant_id" => text(connect["tenant_id"]),
        "group_id" => text(connect["group_id"]),
        "connect_id" => text(connect["connect_id"]),
        "operator_open_id" => operator,
        "message_id" => message_id,
        "proposal_id" => proposal_id,
        "decision" => decision
      }

      case DreamingSkillProposals.decide(request) do
        {:ok, %{"view" => view} = result} ->
          update_other_cards(connect, message_id, result["cards"], view)
          {:ok, decided(locale, view)}

        {:refused, reason} when reason in [:not_yours, :not_owner, :expired, :too_long] ->
          {:ok, toast("error", label(locale, reason))}

        {:refused, _reason} ->
          {:ok, toast("info", label(locale, :failed))}

        {:error, _reason} = error ->
          error
      end
    else
      {:ok, toast("info", label(locale, :failed))}
    end
  end

  # Best effort: the other owners' cards say what was decided.
  defp update_other_cards(connect, pressed, cards, view) do
    for %{"connect_id" => connect_id, "message_id" => message_id} = card <- List.wrap(cards),
        message_id != pressed do
      # An open_id names the person only on its own connect.
      view = Map.put(view, "decided_by_open_id", text(card["decided_by_open_id"]))

      case update(
             text(connect["tenant_id"]),
             text(connect["group_id"]),
             connect_id,
             message_id,
             view
           ) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.info("dreaming skill card not updated", reason: inspect(reason))
      end
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Cards
  # ---------------------------------------------------------------------------

  defp pending_card(locale, view) do
    button = fn name, decision, type ->
      %{
        "tag" => "button",
        "name" => "cft_dreaming_skill_" <> decision,
        "text" => plain(label(locale, name)),
        "type" => type,
        "behaviors" => [
          %{
            "type" => "callback",
            "value" => %{
              @marker => true,
              "proposal_id" => text(view["proposal_id"]),
              "decision" => decision
            }
          }
        ]
      }
    end

    # CFT approves on a card only a Skill the card shows in full
    # (`card_approvable`); it refuses such a press itself as well.
    buttons =
      if view["card_approvable"] == true,
        do: [button.(:approve, "approve", "primary_filled"), button.(:reject, "reject", "danger")],
        else: [plain_block(label(locale, :too_long)), button.(:reject, "reject", "danger")]

    document(locale, summary(locale, view) ++ buttons, "violet")
  end

  defp decided_card(locale, view) do
    who =
      case text(view["decided_by_open_id"]) do
        "" -> "Owner"
        open_id -> "<at id=#{escape(open_id)}></at>"
      end

    {line, template} =
      case text(view["status"]) do
        "approved" ->
          {label(locale, :approved, who: who) <> "\n" <> delivery(locale, view), "green"}

        "rejected" ->
          {label(locale, :rejected, who: who), "grey"}

        "revoked" ->
          {label(locale, :revoked, who: who), "grey"}

        _other ->
          {label(locale, :expired), "grey"}
      end

    document(
      locale,
      summary(locale, view) ++
        [%{"tag" => "markdown", "content" => "<font color='grey'>#{line}</font>"}],
      template
    )
  end

  defp decided(locale, view) do
    toast_key =
      case text(view["status"]) do
        "approved" -> :done_approved
        "rejected" -> :done_rejected
        _other -> :expired
      end

    Map.put(toast("success", label(locale, toast_key)), "card", %{
      "type" => "raw",
      "data" => decided_card(locale, view)
    })
  end

  defp delivery(locale, %{"delivery_pending" => true}), do: label(locale, :delivering)

  defp delivery(locale, view) do
    counts = map(view["delivery"])

    label(locale, :delivery,
      distributed: to_string(int(counts["distributed"])),
      skipped: to_string(int(counts["skipped_conflict"])),
      failed: to_string(int(counts["error"]))
    )
  end

  # Everything the proposal or a Swarm name holds is shown as plain text:
  # no link or mention in it renders or can be clicked.
  defp summary(locale, view) do
    targets =
      view["targets"]
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> Enum.take(@max_targets)
      |> Enum.join("、")

    lines =
      [
        label(locale, :asks, name: text(view["skill_name"]), targets: targets),
        case text(view["skill_description"]) do
          "" -> nil
          description -> label(locale, :description, description: description)
        end,
        label(locale, :hint)
      ]
      |> Enum.reject(&is_nil/1)

    [
      plain_block(Enum.join(lines, "\n")),
      %{"tag" => "hr"},
      plain_block(excerpt(text(view["skill_body"]), view["body_limit"]))
    ]
  end

  defp plain_block(content), do: %{"tag" => "div", "text" => plain(content)}

  # CFT sends the limit with the view; without one, no text is shown.
  defp excerpt(body, limit) do
    limit = if is_integer(limit) and limit > 0, do: limit, else: 0
    if String.length(body) > limit, do: String.slice(body, 0, limit) <> "…", else: body
  end

  defp document(locale, elements, template),
    do: %{
      "schema" => "2.0",
      "config" => %{"update_multi" => true, "enable_forward" => false},
      "header" => %{"title" => plain(label(locale, :title)), "template" => template},
      "body" => %{"elements" => elements}
    }

  defp label(locale, key, bindings \\ []) do
    Enum.reduce(bindings, @labels[locale][key], fn {name, value}, acc ->
      String.replace(acc, "%{#{name}}", value)
    end)
  end

  defp locale("feishu"), do: "zh-CN"
  defp locale("lark"), do: "en"

  defp toast(type, content), do: %{"toast" => %{"type" => type, "content" => content}}
  defp plain(content), do: %{"tag" => "plain_text", "content" => content}

  defp escape(text), do: text |> String.replace("<", "&#60;") |> String.replace(">", "&#62;")

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp lark_suite_connect(tenant_id, group_id, connect_id) do
    case ConnectPeople.connect(text(tenant_id), text(group_id), text(connect_id)) do
      {:ok, %{"provider" => provider} = connect} when provider in ["feishu", "lark"] ->
        {:ok, connect}

      {:ok, _other} ->
        {:error, :connect_not_found}

      {:error, _reason} = error ->
        error
    end
  end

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

  defp hash(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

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
