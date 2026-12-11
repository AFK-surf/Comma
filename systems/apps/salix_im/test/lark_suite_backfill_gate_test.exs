defmodule SalixIM.LarkSuiteBackfillGateTest do
  @moduledoc """
  The Feishu mirror and Lark message record backfill read no history of a
  connect whose Group's `project_kind` is `"privacy"` or `"cxo"`
  (`SalixIM.LarkSuiteInboundGate.admit_connect/1`): discovery does not
  record it, a claimed one is dropped, and a pass asked for it directly
  reads and writes nothing. A `"standard"` Group, and one from before
  `project_kind`, are walked as before.
  """
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:feishu_mirror_backfill, :lark_mirror_backfill]

  @moduletag :capture_log

  alias SalixStore.{FeishuMirrorBackfillLedger, Ids, LarkMirrorBackfillLedger, Repo}

  @providers %{
    "feishu" => %{
      runner: SalixIM.FeishuMessageMirror.BackfillRunner,
      backfill: SalixIM.FeishuMessageMirror.Backfill,
      ledger: FeishuMirrorBackfillLedger,
      table: "feishu_mirror_backfill_connects",
      mod: :feishu_message_mirror_mod
    },
    "lark" => %{
      runner: SalixIM.LarkMessageRecord.BackfillRunner,
      backfill: SalixIM.LarkMessageRecord.Backfill,
      ledger: LarkMirrorBackfillLedger,
      table: "lark_mirror_backfill_connects",
      mod: :lark_message_record_mod
    }
  }

  defmodule Connects do
    @moduledoc "The connects the scan finds, from the test's process dictionary binding."
    def list_feishu_mirror_backfill_connects(_limit, _cursor), do: page()
    def list_lark_message_record_backfill_connects(_limit, _cursor), do: page()

    def get_active_connect_by_id(_group, id, _provider) do
      case Enum.find(connects(), &(&1["connect_id"] == id)) do
        nil -> {:error, :not_found}
        connect -> {:ok, connect}
      end
    end

    defp page, do: {:ok, %{candidates: connects(), next_cursor: nil, scan_complete: true}}
    defp connects, do: SystemsRuntime.get_env(:salix_im, :gate_backfill_connects, [])
  end

  defmodule Reader do
    @moduledoc "Provider history: each read is reported to the test."
    def list_chats(connect, _token) do
      report({:read, connect["connect_id"]})
      {:ok, %{"items" => [], "has_more" => false}}
    end

    def list_messages(connect, container, _token, _end_time) do
      chat_id = container["chat_id"] || "oc_chat"
      report({:read, connect["connect_id"], chat_id})

      {:ok,
       %{
         "items" => [
           %{
             "message_id" =>
               "om_" <>
                 connect["connect_id"] <> if(chat_id == "oc_chat", do: "", else: "_" <> chat_id),
             "chat_id" => chat_id,
             "msg_type" => "text",
             "create_time" => "1000",
             "body" => %{"content" => Jason.encode!(%{"text" => "history"})},
             "sender" => %{"id" => "ou_sender", "sender_type" => "user"}
           }
         ],
         "has_more" => false
       }}
    end

    def report(message),
      do: SystemsRuntime.Proc.send(SystemsRuntime.get_env(:salix_im, :gate_test_pid), message)
  end

  defmodule Writer do
    @moduledoc "The mirror store: each written batch is reported to the test."
    def record_batch(_rows), do: :ok

    def write_batch(rows) do
      Reader.report({:rows, Enum.map(rows, & &1["message_id"])})
      :ok
    end
  end

  setup do
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend) end)

    Repo.query!(
      "WITH _f AS (DELETE FROM feishu_mirror_containers) DELETE FROM lark_mirror_containers"
    )

    SystemsRuntime.Test.put_env(:salix_im, :gate_test_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.Test.put_env(:salix_im, :feishu_message_mirror_mod, Writer)
    SystemsRuntime.Test.put_env(:salix_im, :lark_message_record_mod, Writer)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()

    groups =
      Map.new([privacy: "privacy", cxo: "cxo", standard: "standard", legacy: nil], fn {name, kind} ->
        group_id = Ids.new_group_id(tenant_id)
        SalixAgent.TestSupport.create_control_group!(group_id)

        if kind,
          do: SalixAgent.TestSupport.create_control_group!(group_id, %{"project_kind" => kind})

        {name, group_id}
      end)

    %{tenant_id: tenant_id, groups: groups}
  end

  defp connects(ctx, provider) do
    connects =
      Map.new(ctx.groups, fn {name, group_id} ->
        id = "imc_#{provider}_#{name}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

        {name,
         %{
           "provider" => provider,
           "connect_id" => id,
           "tenant_id" => ctx.tenant_id,
           "group_id" => group_id,
           "app_id" => "app_" <> id,
           "app_secret" => "secret",
           "status" => "connected"
         }}
      end)

    SystemsRuntime.Test.put_env(:salix_im, :gate_backfill_connects, Map.values(connects))
    connects
  end

  defp recorded(table) do
    Repo.query!("SELECT connect_id FROM #{table}").rows |> List.flatten() |> MapSet.new()
  end

  defp seed_container(ledger, connect, chat_ids \\ ["oc_chat"]) do
    scope = Map.take(connect, ~w(tenant_id app_id))

    containers =
      for chat_id <- chat_ids,
          do: %{"container_type" => "chat", "container_id" => chat_id, "chat_id" => chat_id}

    :ok = ledger.upsert_containers(scope, containers)

    _ =
      if function_exported?(ledger, :commit_discovery, 2), do: ledger.commit_discovery(scope, nil)

    :ok
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: discovery records only connects their Group admits", ctx do
      p = @providers[@provider]
      c = connects(ctx, @provider)

      assert {:ok, %{scan_complete: true}} = p.runner.discover_once(nil, connects: Connects)

      assert recorded(p.table) ==
               MapSet.new([c.standard["connect_id"], c.legacy["connect_id"]])
    end

    test "#{provider}: a restricted connect's history is neither read nor written", ctx do
      p = @providers[@provider]
      c = connects(ctx, @provider)

      for name <- [:privacy, :cxo, :standard, :legacy], do: seed_container(p.ledger, c[name])

      # Asked directly, a pass for a restricted Group reads nothing.
      for name <- [:privacy, :cxo] do
        assert {:error, :restricted_project} =
                 p.backfill.run_pass(c[name],
                   reader: Reader,
                   writer: Writer,
                   sleep: fn _ -> :ok end
                 )
      end

      refute_received {:read, _, _}
      refute_received {:rows, _}

      # A restricted connect that was recorded before is dropped when claimed.
      :ok =
        p.ledger.upsert_connects(
          Enum.map([c.privacy, c.cxo], &Map.take(&1, ~w(connect_id tenant_id group_id)))
        )

      for _claim <- 1..2 do
        assert {:ok, :idle} =
                 p.runner.run_once(connects: Connects, reader: Reader, writer: Writer, pace_ms: 0)
      end

      assert recorded(p.table) == MapSet.new()
      refute_received {:read, _, _}
      refute_received {:rows, _}

      # Standard and legacy Groups are walked as before.
      for name <- [:standard, :legacy] do
        id = c[name]["connect_id"]

        assert {:ok, _outcome} =
                 p.backfill.run_pass(c[name],
                   reader: Reader,
                   writer: Writer,
                   sleep: fn _ -> :ok end
                 )

        assert_received {:read, ^id, "oc_chat"}
        assert_received {:rows, ["om_" <> ^id]}
      end
    end

    # Strict Swarm governance (`SalixIM.SwarmGovernance`): a chat a non-lead
    # brought the bot into is neither read nor kept; the connect's other chats
    # are walked as before.
    test "#{provider}: a blocked chat's history is neither read nor kept", ctx do
      p = @providers[@provider]
      c = connects(ctx, @provider)
      connect = c.standard
      id = connect["connect_id"]

      SalixAgent.TestSupport.create_control_group!(connect["group_id"], %{
        "strict_governance" => true
      })

      :ok = SalixIM.SwarmGovernance.block(connect, "oc_chat", "ou_outsider")
      seed_container(p.ledger, connect, ["oc_chat", "oc_open"])

      assert {:ok, _outcome} =
               p.backfill.run_pass(connect,
                 reader: Reader,
                 writer: Writer,
                 sleep: fn _ -> :ok end
               )

      assert_received {:read, ^id, "oc_open"}
      assert_received {:rows, ["om_" <> rest]}
      assert rest == id <> "_oc_open"
      refute_received {:read, ^id, "oc_chat"}
      refute_received {:rows, _}

      # Unblocked and listed again, the chat's history from while it was
      # blocked is still never read or kept.
      :ok = SalixIM.SwarmGovernance.unblock(connect, "oc_chat")
      seed_container(p.ledger, connect, ["oc_chat", "oc_open"])

      assert {:ok, _outcome} =
               p.backfill.run_pass(connect,
                 reader: Reader,
                 writer: Writer,
                 sleep: fn _ -> :ok end
               )

      refute_received {:read, ^id, "oc_chat"}
      refute_received {:rows, ["om_" <> ^id]}
    end
  end
end
