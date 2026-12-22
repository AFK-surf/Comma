defmodule SalixIM.GroupTriageAdapterConformanceTest do
  @moduledoc """
  The group triage adapters that read their chat, Slack and Feishu/Lark,
  checked against one contract (`SalixIM.TestSupport.GroupTriageAdapterConformance`).
  Telegram reads no chat history; its chats are always external.
  """

  use SystemsClock.Case, async: true

  alias SalixIM.GroupTriage
  alias SalixIM.Provider.LarkSuite.Message
  alias SalixIM.TestSupport.GroupTriageAdapterConformance, as: Conformance

  defp batch(provider, target, thread_root) do
    %{
      id: "batch_1",
      provider: provider,
      tenant_id: "tnt_1",
      group_id: "grp_1",
      connect_id: "con_1",
      router_agent_id: "agt_router",
      chat_id: if(provider == "slack", do: "C0RD", else: "oc_rd"),
      chat_name: "platform",
      thread_key: thread_root || "",
      target_message_id: target.id,
      message_ids: [target.id],
      messages_json: [
        %{
          "message_id" => target.id,
          "sender_id" => "u1",
          "sender_name" => "",
          "text" => stored_text(target.text),
          "sent_at_ms" => target.ms
        }
      ]
    }
  end

  defp stored_text(text), do: SalixStore.GroupTriage.stored_text(text)

  ## Slack

  defp slack_spec do
    %{
      adapter: GroupTriage.Slack,
      connect: %{"provider" => "slack", "workspace_id" => "T0RD", "bot_user_id" => "U0BOT"},
      batch: fn target, _earlier, root -> batch("slack", target, root) end,
      id: fn ms, n ->
        "#{div(ms, 1_000)}." <>
          String.pad_leading(Integer.to_string(rem(ms, 1_000) * 1_000 + n), 6, "0")
      end,
      message: fn id, _ms, attrs ->
        %{"type" => "message", "user" => "U0LIN", "text" => attrs[:text], "ts" => id}
        |> then(&if(attrs[:edited], do: Map.put(&1, "edited", %{"ts" => id}), else: &1))
        |> then(&if(attrs[:deleted], do: Map.put(&1, "subtype", "tombstone"), else: &1))
        |> then(
          &if(attrs[:replies], do: Map.put(&1, "reply_count", length(attrs[:replies])), else: &1)
        )
      end,
      provider: &slack_provider/1,
      preserves_thread_root: true,
      skip: %{}
    }
  end

  defp order(ts) do
    [seconds, micros] = String.split(ts, ".")
    {String.to_integer(seconds), String.to_integer(micros)}
  end

  defp slack_provider(world) do
    fn "slack", _agent, _connect, operation, params ->
      case operation do
        "conversations.history" ->
          chat = Map.get(world, :chat, [])

          page =
            cond do
              params["oldest"] -> Enum.filter(chat, &(order(&1["ts"]) >= order(params["oldest"])))
              params["latest"] -> Enum.filter(chat, &(order(&1["ts"]) < order(params["latest"])))
              true -> chat
            end

          {:ok, page |> Enum.reverse() |> Enum.take(params["limit"] || 100)}

        "conversations.replies" ->
          thread =
            world
            |> Map.get(:threads, %{})
            |> Map.get(params["ts"], [])
            |> Enum.filter(
              &(is_nil(params["oldest"]) or order(&1["ts"]) >= order(params["oldest"]))
            )
            |> Enum.filter(
              &(is_nil(params["latest"]) or order(&1["ts"]) < order(params["latest"]))
            )

          # Oldest first, 100 to a page.
          offset = String.to_integer(params["cursor"] || "0")
          page = Enum.slice(thread, offset, 100)
          next = if offset + 100 < length(thread), do: Integer.to_string(offset + 100), else: ""
          {:ok, %{"messages" => page, "next_cursor" => next}}

        "conversations.info" ->
          shared = world[:audience] == :shared

          {:ok,
           %{
             "id" => "C0RD",
             "is_shared" => shared,
             "is_ext_shared" => shared,
             "is_org_shared" => false
           }}

        "conversations.members" ->
          {:ok, ["U0LIN"]}

        "users.info" ->
          {:ok, %{"team_id" => "T0RD", "is_restricted" => world[:audience] == :guest}}

        _other ->
          {:error, :unrouted}
      end
    end
  end

  ## Feishu and Lark

  defp lark_spec do
    %{
      adapter: GroupTriage.LarkSuite,
      connect: %{"provider" => "feishu", "bot_open_id" => "ou_bot"},
      batch: fn target, _earlier, root -> batch("feishu", target, root && "omt_" <> root) end,
      id: fn ms, n -> "om_#{ms}_#{n}" end,
      message: fn id, ms, attrs ->
        %{
          "message_id" => id,
          "chat_id" => "oc_rd",
          "msg_type" => "text",
          "create_time" => Integer.to_string(ms),
          "deleted" => attrs[:deleted] == true,
          "updated" => attrs[:edited] == true,
          "sender" => %{"id" => "ou_lin", "id_type" => "open_id", "sender_type" => "user"},
          "body" => %{"content" => Jason.encode!(%{"text" => attrs[:text]})}
        }
        |> then(&if(attrs[:replies], do: Map.put(&1, "thread_id", "omt_" <> id), else: &1))
        |> Message.normalize()
      end,
      provider: &lark_provider/1,
      skip: %{
        unmarked_rewrite:
          "the open platform marks every change of a message `updated`, which current?/3 reads"
      },
      skip_audience: %{guest: "a Feishu or Lark chat has no guests apart from `external`"}
    }
  end

  # Newest first, 20 to a page, as `sort_type: ByCreateTimeDesc` lists.
  defp lark_provider(world) do
    fn _provider, _agent, _connect, operation, params ->
      case operation do
        "get_chat_history" ->
          {:ok, %{"messages" => world |> Map.get(:chat, []) |> Enum.reverse() |> Enum.take(20)}}

        "get_thread_replies" ->
          "omt_" <> root = params["thread_id"]
          thread = world |> Map.get(:threads, %{}) |> Map.get(root, [])
          {:ok, %{"messages" => thread |> Enum.reverse() |> Enum.take(20)}}

        "get_chat" ->
          {:ok, %{"external" => world[:audience] != :internal}}

        _other ->
          {:error, :unrouted}
      end
    end
  end

  for {name, spec} <- [slack: :slack_spec, lark: :lark_spec],
      check <- SalixIM.TestSupport.GroupTriageAdapterConformance.checks() do
    @spec_fun spec
    @check check
    test "#{name}: #{check}" do
      spec = apply(__MODULE__, :spec, [@spec_fun])

      case Map.fetch(spec.skip, @check) do
        {:ok, why} -> assert is_binary(why)
        :error -> Conformance.check(@check, spec)
      end
    end
  end

  @doc false
  def spec(:slack_spec), do: slack_spec()
  def spec(:lark_spec), do: lark_spec()

  test "telegram: every chat is external" do
    batch = batch("telegram", %{id: "1", ms: 1_795_080_000_000, text: "x"}, nil)
    assert GroupTriage.Telegram.external_chat?(batch, %{}, [])
  end
end
