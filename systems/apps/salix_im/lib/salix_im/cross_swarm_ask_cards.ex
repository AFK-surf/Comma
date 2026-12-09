defmodule SalixIM.CrossSwarmAskCards do
  @moduledoc """
  Approval cards for a cross-Swarm ask's answer, on the target Swarm's
  Feishu and Lark connects (request URL and long connection alike).

  CFT owns the ask (`BridgeForTeams.CrossSwarmAsks`). It picks the
  recipients (the target Swarm's leads on its connects), stores them, and
  then calls `send/5` once per recipient. A card shows the asking Swarm's
  name, the question and the draft answer, all as plain text, so no link,
  mention or Markdown in them renders. A draft longer than 1,500 characters
  (`"draft_limit"` in the view, which CFT also approves by) is shown cut, and
  the card has no approve button.

  `decide/3` takes a press. The button names only the ask and the decision.
  CFT decides through `SalixIM.Ports.CrossSwarmAsks` from the stored ask and
  the live memberships, with the operator from the verified callback, so a
  forwarded card or a former lead decides nothing. The answer replaces the
  pressed card; the other recipients' cards change the same way, best
  effort. A repeated press changes nothing. Nothing reaches a Router.
  """

  require Logger

  alias SalixIM.ConnectPeople
  alias SalixIM.Ports.CrossSwarmAsks

  @marker "cft_cross_swarm_ask"
  @ask_id ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  # CFT sends the limit with the view (`"draft_limit"`); this is the floor
  # when a view has none.
  @default_draft_limit 1_500
  @max_question 500

  @labels %{
    "zh-CN" => %{
      title: "跨部门提问回复审批",
      asks: "部门「%{source}」向本部门提问：",
      draft: "本部门 Agent 起草的回复：",
      hint: "批准后这段回复会发回提问的部门；拒绝则不发回任何内容。",
      approve: "批准回传",
      reject: "拒绝",
      approved: "%{who} 已批准回传",
      rejected: "%{who} 已拒绝",
      expired: "这条提问已不能处理",
      done_approved: "已批准回传",
      done_rejected: "已拒绝",
      not_yours: "这张卡片不是发给你的，不能由你处理。",
      not_lead: "你已不是这个 Swarm 的负责人，不能处理这条提问。",
      failed: "没能处理这条提问，请稍后再试。",
      too_long: "这段回复太长，卡片显示不全，不能在卡片上批准。请在后台或 API 看完全文后再批准。"
    },
    "en" => %{
      title: "Cross-department answer approval",
      asks: "The department \"%{source}\" asks this department:",
      draft: "The answer this department's Agent drafted:",
      hint:
        "Approve to send this answer back to the department that asked. Reject to send nothing back.",
      approve: "Approve and send",
      reject: "Reject",
      approved: "Approved by %{who}",
      rejected: "Rejected by %{who}",
      expired: "This question can no longer be decided",
      done_approved: "Approved and sent",
      done_rejected: "Rejected",
      not_yours: "This card was sent to someone else. You cannot decide it.",
      not_lead: "You no longer lead this Swarm. You cannot decide this.",
      failed: "The question could not be handled. Try again later.",
      too_long:
        "This answer is too long to show in full on the card, so it cannot be approved here. Read all of it and approve it in the dashboard or the API."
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
      uuid = binary_part(hash(text(view["ask_id"]) <> ":" <> open_id), 0, 32)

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
    ask_id = text(value["ask_id"])
    decision = text(value["decision"])

    if Regex.match?(@ask_id, ask_id) and decision in ["approve", "reject"] and operator != "" and
         message_id != "" do
      request = %{
        "tenant_id" => text(connect["tenant_id"]),
        "group_id" => text(connect["group_id"]),
        "connect_id" => text(connect["connect_id"]),
        "operator_open_id" => operator,
        "message_id" => message_id,
        "ask_id" => ask_id,
        "decision" => decision
      }

      case CrossSwarmAsks.decide(request) do
        {:ok, %{"view" => view} = result} ->
          update_other_cards(connect, message_id, result["cards"], view)
          {:ok, decided(locale, view)}

        {:refused, reason} when reason in [:not_yours, :not_lead, :expired, :too_long] ->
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

  # Best effort: the other leads' cards say what was decided.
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
          Logger.info("cross swarm ask card not updated", reason: inspect(reason))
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
        "name" => "cft_cross_swarm_ask_" <> decision,
        "text" => plain(label(locale, name)),
        "type" => type,
        "behaviors" => [
          %{
            "type" => "callback",
            "value" => %{
              @marker => true,
              "ask_id" => text(view["ask_id"]),
              "decision" => decision
            }
          }
        ]
      }
    end

    # CFT approves on a card only a draft the card shows in full
    # (`card_approvable`); it refuses such a press itself as well.
    buttons =
      if view["card_approvable"] == true,
        do: [button.(:approve, "approve", "primary_filled"), button.(:reject, "reject", "danger")],
        else: [plain_block(label(locale, :too_long)), button.(:reject, "reject", "danger")]

    document(locale, summary(locale, view) ++ buttons, "blue")
  end

  defp decided_card(locale, view) do
    who =
      case text(view["decided_by_open_id"]) do
        "" -> "Lead"
        open_id -> "<at id=#{escape(open_id)}></at>"
      end

    {line, template} =
      case text(view["status"]) do
        "delivered" -> {label(locale, :approved, who: who), "green"}
        "rejected" -> {label(locale, :rejected, who: who), "grey"}
        _other -> {label(locale, :expired), "grey"}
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
        "delivered" -> :done_approved
        "rejected" -> :done_rejected
        _other -> :expired
      end

    Map.put(toast("success", label(locale, toast_key)), "card", %{
      "type" => "raw",
      "data" => decided_card(locale, view)
    })
  end

  # Everything the ask holds is shown as plain text.
  defp summary(locale, view) do
    [
      plain_block(
        label(locale, :asks, source: text(view["source_name"])) <>
          "\n" <> excerpt(text(view["question"]), @max_question)
      ),
      %{"tag" => "hr"},
      plain_block(
        label(locale, :draft) <> "\n" <> excerpt(text(view["draft"]), draft_limit(view))
      ),
      plain_block(label(locale, :hint))
    ]
  end

  defp plain_block(content), do: %{"tag" => "div", "text" => plain(content)}

  defp draft_limit(%{"draft_limit" => limit}) when is_integer(limit) and limit > 0, do: limit
  defp draft_limit(_view), do: @default_draft_limit

  defp excerpt(body, max) do
    if String.length(body) > max, do: String.slice(body, 0, max) <> "…", else: body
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

  defp at(value, []), do: value
  defp at(%{} = map, [key | rest]), do: at(Map.get(map, key), rest)
  defp at(_value, _path), do: nil

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
