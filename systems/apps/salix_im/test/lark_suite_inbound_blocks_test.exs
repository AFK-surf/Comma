defmodule SalixIM.LarkSuiteInboundBlocksTest do
  @moduledoc """
  What the Feishu and Lark inbound gate keeps of the events it refused or
  only observed (`SalixIM.LarkSuiteInboundBlocks`): metadata of each
  whitelist, external tenant and chat authorization refusal, never what the
  event said; one entry per actor and reason; a bounded, throttled record.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{LarkSuiteInboundBlocks, LarkSuiteInboundGate}
  alias SalixStore.{CasRecord, Ids, Keys}

  @tenant_key "tk_blocks"
  @secret "a secret question"
  @fields ~w(at first_at count provider connect_id open_id external chat_type chat_id reason decision)

  setup ctx do
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend) end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    provider = ctx[:provider] || "feishu"

    SalixAgent.TestSupport.create_control_group!(
      group_id,
      %{"inbound_whitelist" => %{"restricted" => true, "members" => []}}
      |> then(&if(ctx[:kind], do: Map.put(&1, "project_kind", ctx.kind), else: &1))
    )

    connect = %{
      "provider" => provider,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => "con_#{provider}_#{suffix}",
      "tenant_key" => @tenant_key,
      "bot_open_id" => "ou_bot"
    }

    %{group_id: group_id, connect: connect, provider: provider}
  end

  defp message(open_id, opts \\ []) do
    %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => "ev_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "event_type" => "im.message.receive_v1",
        "tenant_key" => @tenant_key
      },
      "event" => %{
        "sender" => %{
          "sender_id" => %{"open_id" => open_id},
          "sender_type" => "user",
          "tenant_key" => Keyword.get(opts, :tenant_key, @tenant_key)
        },
        "message" => %{
          "message_id" => "om_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "chat_id" => Keyword.get(opts, :chat_id, "oc_p2p_#{open_id}"),
          "chat_type" => Keyword.get(opts, :chat_type, "p2p"),
          "message_type" => "text",
          "content" => Jason.encode!(%{"text" => @secret})
        }
      }
    }
  end

  defp recent(group_id) do
    {:ok, entries} = LarkSuiteInboundBlocks.recent(group_id)
    entries
  end

  defp stored(group_id) do
    case CasRecord.get(Keys.ctl_im_inbound_blocks(group_id)) do
      {:ok, record} -> record
      {:error, :not_found} -> nil
    end
  end

  for provider <- ~w(feishu lark) do
    @tag provider: provider
    test "#{provider}: each refusal is kept as metadata, never what was said", ctx do
      %{connect: connect, group_id: group_id, provider: provider} = ctx

      # Not on the whitelist: a private message is refused, a group message
      # only observed.
      assert {:deny, :not_in_inbound_whitelist} =
               LarkSuiteInboundGate.admit(provider, connect, message("ou_private"))

      assert {:observe_only, :not_in_inbound_whitelist} =
               LarkSuiteInboundGate.admit(
                 provider,
                 connect,
                 message("ou_group", chat_id: "oc_team", chat_type: "group")
               )

      # Another tenant, refused before the whitelist.
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "inbound_whitelist" => %{"restricted" => true, "members" => [], "deny_external" => true}
      })

      assert {:deny, :external_sender} =
               LarkSuiteInboundGate.admit(
                 provider,
                 connect,
                 message("ou_outsider", tenant_key: "tk_other")
               )

      # A chat a non-lead brought the bot into, under strict governance.
      SalixAgent.TestSupport.create_control_group!(group_id, %{
        "strict_governance" => true,
        "inbound_whitelist" => %{"restricted" => false, "members" => []}
      })

      :ok = SalixIM.SwarmGovernance.block(connect, "oc_blocked", "ou_adder")

      assert {:deny, :chat_not_authorized} =
               LarkSuiteInboundGate.admit(
                 provider,
                 connect,
                 message("ou_member", chat_id: "oc_blocked", chat_type: "group")
               )

      entries = recent(group_id)

      assert entries |> Enum.map(&{&1["open_id"], &1["reason"], &1["decision"]}) |> Enum.sort() ==
               [
                 {"ou_group", "not_in_inbound_whitelist", "observe_only"},
                 {"ou_member", "chat_not_authorized", "deny"},
                 {"ou_outsider", "external_sender", "deny"},
                 {"ou_private", "not_in_inbound_whitelist", "deny"}
               ]

      for entry <- entries do
        assert entry |> Map.keys() |> Enum.sort() == Enum.sort(@fields)
        assert entry["provider"] == provider
        assert entry["connect_id"] == connect["connect_id"]
        assert entry["external"] == (entry["open_id"] == "ou_outsider")
      end

      by_id = Map.new(entries, &{&1["open_id"], &1})
      assert by_id["ou_private"]["chat_type"] == "p2p"
      assert by_id["ou_group"]["chat_type"] == "group"
      assert by_id["ou_member"]["chat_id"] == "oc_blocked"

      refute Jason.encode!(stored(group_id)) =~ @secret
    end
  end

  @tag kind: "privacy"
  test "a privacy Group's events are not kept", %{connect: connect, group_id: group_id} do
    assert {:privacy, :message} = LarkSuiteInboundGate.admit("feishu", connect, message("ou_a"))

    assert {:deny, :restricted_project} =
             LarkSuiteInboundGate.admit("feishu", connect, %{
               "header" => %{"event_type" => "card.action.trigger"},
               "event" => %{"operator" => %{"open_id" => "ou_a"}}
             })

    assert recent(group_id) == []
    assert stored(group_id) == nil
  end

  test "a flood from one person is one entry whose count adds up", ctx do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    %{connect: connect, group_id: group_id} = ctx

    for _ <- 1..30, do: LarkSuiteInboundGate.admit("feishu", connect, message("ou_flood"))

    # One write for the first; the rest wait for the next.
    assert [%{"count" => 1}] = recent(group_id)

    SystemsClock.advance(10 * 60 * 1000 + 1)
    LarkSuiteInboundGate.admit("feishu", connect, message("ou_flood"))

    assert [%{"count" => 31, "open_id" => "ou_flood"} = entry] = recent(group_id)
    assert entry["first_at"] < entry["at"]
  end

  test "a Group's record is written a few times a minute, holds 100 entries and 7 days", ctx do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    %{connect: connect, group_id: group_id} = ctx

    for n <- 1..25, do: LarkSuiteInboundGate.admit("feishu", connect, message("ou_burst_#{n}"))
    assert length(recent(group_id)) == 20

    # Over the following minutes the record keeps the newest 100.
    for n <- 1..120 do
      if rem(n, 20) == 1, do: SystemsClock.advance(60_001)
      LarkSuiteInboundGate.admit("feishu", connect, message("ou_many_#{n}"))
    end

    entries = recent(group_id)
    assert length(entries) == 100
    assert hd(entries)["open_id"] == "ou_many_120"

    # Seven days later only what came since is read.
    SystemsClock.advance(7 * 24 * 60 * 60 * 1000 + 1)
    LarkSuiteInboundGate.admit("feishu", connect, message("ou_late"))
    assert [%{"open_id" => "ou_late"}] = recent(group_id)
  end
end
