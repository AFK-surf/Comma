defmodule SalixIM.FeishuMessageMirrorBackfillRunnerTest do
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:feishu_mirror_backfill]
  use SalixAgent.TestSupport.Settle

  @moduletag :capture_log

  alias SalixIM.FeishuMessageMirror.BackfillRunner
  alias SalixStore.{FeishuMirrorBackfillLedger, Repo, ULID}

  defmodule Script do
    use Agent

    def start_link(_opts),
      do:
        Agent.start_link(
          fn -> %{connects: [], claims: 0, claim: :normal, pass: :idle, rows: [], pages: []} end,
          name: __MODULE__
        )

    def get(key), do: Agent.get(__MODULE__, &Map.fetch!(&1, key))
    def put(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))

    def claim do
      Agent.get_and_update(__MODULE__, fn state ->
        {state.claim, %{state | claims: state.claims + 1}}
      end)
    end

    def page do
      Agent.get_and_update(__MODULE__, fn %{pages: [page | rest]} = state ->
        {page, %{state | pages: rest}}
      end)
    end

    def write(rows), do: Agent.update(__MODULE__, &%{&1 | rows: &1.rows ++ rows})
  end

  defmodule Connects do
    def list_feishu_mirror_backfill_connects(_limit, _cursor),
      do: {:ok, %{candidates: Script.get(:connects), next_cursor: nil, scan_complete: true}}

    def get_active_connect_by_id(_group, id, "feishu") do
      case Enum.find(Script.get(:connects), &(&1["connect_id"] == id)) do
        nil -> {:error, :not_found}
        connect -> {:ok, connect}
      end
    end
  end

  defmodule Ledger do
    require SystemsRuntime.Proc

    def claim_due_connect(ttl) do
      case Script.claim() do
        :normal ->
          FeishuMirrorBackfillLedger.claim_due_connect(ttl)

        :crash ->
          raise "claim unavailable"

        :park ->
          park()
          FeishuMirrorBackfillLedger.claim_due_connect(ttl)

        # Reads the ledger first, then holds the answer.
        :read_then_park ->
          result = FeishuMirrorBackfillLedger.claim_due_connect(ttl)
          park()
          result
      end
    end

    defp park do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :feishu_runner_parent),
        {:claim, SystemsRuntime.Proc.self()}
      )

      SystemsRuntime.Proc.receive do
        :continue -> :ok
      end
    end

    defdelegate upsert_connects(connects), to: FeishuMirrorBackfillLedger
    defdelegate finish_connect(id, delay, error), to: FeishuMirrorBackfillLedger
    defdelegate delete_connect(id), to: FeishuMirrorBackfillLedger
    defdelegate next_containers(scope, budget), to: FeishuMirrorBackfillLedger
    defdelegate upsert_containers(scope, containers), to: FeishuMirrorBackfillLedger
    defdelegate commit_page(scope, container, page), to: FeishuMirrorBackfillLedger
    defdelegate fail_container(scope, container, reason), to: FeishuMirrorBackfillLedger
    defdelegate close_refused_container(scope, container, refusal), to: FeishuMirrorBackfillLedger
  end

  defmodule Reader do
    require SystemsRuntime.Proc

    def list_chats(connect, _token) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :feishu_runner_parent),
        {:pass, SystemsRuntime.Proc.self(), connect["connect_id"]}
      )

      case Script.get(:pass) do
        :idle ->
          :ok

        :crash ->
          raise "pass unavailable"

        :park ->
          SystemsRuntime.Proc.receive do
            :continue -> :ok
          end
      end

      {:ok, %{"items" => [], "has_more" => false}}
    end

    def list_messages(_connect, _container, _token, _end_time), do: Script.page()
  end

  defmodule Writer do
    def record_batch(_rows), do: :ok
    def write_batch(rows), do: Script.write(rows)
  end

  setup do
    Repo.query!("DELETE FROM feishu_mirror_containers")
    SystemsRuntime.Test.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    start_supervised!(Script)
    SystemsRuntime.Test.put_env(:salix_im, :feishu_message_mirror_mod, Writer)
    SystemsRuntime.Test.put_env(:salix_im, :feishu_runner_parent, SystemsRuntime.Proc.self())
    :ok
  end

  test "the pump drains real pages and retries a failed page from its watermark" do
    connect = connect()
    scope = Map.take(connect, ~w(tenant_id app_id))
    container = %{"container_type" => "chat", "container_id" => "oc_chat", "chat_id" => "oc_chat"}
    Script.put(:connects, [connect])
    :ok = FeishuMirrorBackfillLedger.upsert_containers(scope, [container])

    Script.put(:pages, [
      page("om_new", "2000", "older"),
      {:error, :unavailable},
      page("om_new", "2000", "older"),
      page("om_old", "1000", nil)
    ])

    _runner = runner(page_budget: 1)
    settle()
    assert {:ok, {:incomplete, 2_000_000}} = FeishuMirrorBackfillLedger.coverage(scope, nil, 0)
    assert Enum.map(Script.get(:rows), & &1["message_id"]) == ["om_new"]
    settle_after(60_000)
    assert {:ok, :complete} = FeishuMirrorBackfillLedger.coverage(scope, nil, 0)
    assert Enum.map(Script.get(:rows), & &1["message_id"]) == ~w(om_new om_new om_old)
    assert Script.get(:pages) == []
  end

  test "a chat refused as external waits for the next listing and leaves the rest walking" do
    connect = connect()
    scope = Map.take(connect, ~w(tenant_id app_id))

    container = %{
      "container_type" => "chat",
      "container_id" => "oc_external",
      "chat_id" => "oc_external"
    }

    Script.put(:connects, [connect])
    :ok = FeishuMirrorBackfillLedger.upsert_containers(scope, [container])

    Script.put(:pages, [
      {:error,
       "Feishu API error 230027 (HTTP 400): Lack of necessary permissions, ext=no permission to operate external chats."}
    ])

    _runner = runner()
    settle()
    settle_after(60_000)

    # One refused request: the chat is out of the walk, not retried each minute.
    assert Script.get(:pages) == []
    assert {:ok, []} = FeishuMirrorBackfillLedger.next_containers(scope, 1)

    assert {:ok, {:incomplete, nil}} =
             FeishuMirrorBackfillLedger.coverage(scope, "oc_external", 0)

    # The next listing puts it back.
    :ok = FeishuMirrorBackfillLedger.upsert_containers(scope, [container])

    assert {:ok, [%{"container_id" => "oc_external"}]} =
             FeishuMirrorBackfillLedger.next_containers(scope, 1)
  end

  test "a chat refused for want of a scope waits for the next listing and leaves the rest walking" do
    connect = connect()
    scope = Map.take(connect, ~w(tenant_id app_id))

    container = %{
      "container_type" => "chat",
      "container_id" => "oc_scope",
      "chat_id" => "oc_scope"
    }

    Script.put(:connects, [connect])
    :ok = FeishuMirrorBackfillLedger.upsert_containers(scope, [container])

    Script.put(:pages, [
      {:error,
       "Feishu API error 230027 (HTTP 400): Lack of necessary permissions, ext=need scope: im:message.group_msg."}
    ])

    _runner = runner()
    settle()
    settle_after(60_000)

    # Asking again cannot succeed until a person gives the app the scope.
    assert Script.get(:pages) == []
    assert {:ok, []} = FeishuMirrorBackfillLedger.next_containers(scope, 1)

    assert {:ok, {:incomplete, nil}} =
             FeishuMirrorBackfillLedger.coverage(scope, "oc_scope", 0)

    # The next listing puts it back.
    :ok = FeishuMirrorBackfillLedger.upsert_containers(scope, [container])

    assert {:ok, [%{"container_id" => "oc_scope"}]} =
             FeishuMirrorBackfillLedger.next_containers(scope, 1)
  end

  defp runner(opts \\ []) do
    supervisor = start_supervised!({SystemsRuntime.TaskSupervisor, name: __MODULE__.Tasks})

    start_supervised!(
      {BackfillRunner,
       Keyword.merge(
         [
           name: nil,
           task_supervisor: supervisor,
           ledger: Ledger,
           connects: Connects,
           reader: Reader,
           writer: Writer,
           pace_ms: 0,
           start_delay_ms: 0,
           max_concurrent_passes: 2,
           discover_interval_ms: 10_000_000
         ],
         opts
       )}
    )
  end

  defp connect do
    id = ULID.generate()
    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)

    {:ok, _} =
      SalixStore.CasRecord.create(SalixStore.Keys.ctl_group(group_id), %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "name" => "Feishu Backfill Swarm",
        "router_conversation_id" => "cnv1_router_" <> group_id
      })

    %{
      "connect_id" => "imc_" <> id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "app_id" => "app_" <> id,
      "app_secret" => "secret",
      "status" => "connected"
    }
  end

  defp page(id, time, token) do
    {:ok,
     %{
       "items" => [
         %{
           "message_id" => id,
           "chat_id" => "oc_chat",
           "msg_type" => "text",
           "create_time" => time,
           "body" => %{"content" => Jason.encode!(%{"text" => id})},
           "sender" => %{"id" => "ou_sender", "sender_type" => "user"}
         }
       ],
       "has_more" => token != nil,
       "page_token" => token
     }}
  end
end
