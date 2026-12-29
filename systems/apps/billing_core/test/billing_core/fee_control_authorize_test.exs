defmodule BillingCore.FeeControlAuthorizeTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{Accounts, Credits, FeeControl, Repo}

  @moduletag :capture_log

  defmodule RaisingSQL do
    def query!(_repo, _statement, _params), do: raise(DBConnection.ConnectionError, "down")
  end

  defmodule ExitingSQL do
    def query!(_repo, _statement, _params), do: exit({:noproc, :connection_pool})
  end

  # Reads the real balance, then answers after the check's 5 seconds.
  defmodule LateSQL do
    def query!(repo, statement, params) do
      result = Ecto.Adapters.SQL.query!(repo, statement, params)
      SystemsClock.advance(5_001)
      result
    end
  end

  defmodule DownRepo do
    use Ecto.Repo, otp_app: :billing_core, adapter: Ecto.Adapters.Postgres
  end

  # The check runs in the calling process, so its row reaches that process.
  defmodule Sink do
    def enqueue(rows, opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:fee_rows, rows, opts})
      :ok
    end
  end

  defmodule RaisingSink do
    def enqueue(_rows, _opts), do: raise("analytics sink down")
  end

  defmodule ExitingSink do
    def enqueue(_rows, _opts), do: exit(:analytics_sink_down)
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    Ecto.Migrator.run(Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    account_id = "ba_authorize_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      Accounts.ensure_account(%{
        repo: Repo,
        billing_account_id: account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: account_id
      })

    %{account_id: account_id}
  end

  test "blocks an account without credits and allows it once credits are granted", %{
    account_id: account_id
  } do
    assert {:ok,
            %{allowed?: false, reason: "insufficient_credits", balance_snapshot: 0} = blocked} =
             FeeControl.authorize(request(account_id))

    assert blocked.entitlement_mode == :metered
    assert blocked.entitlement_policy["vm_concurrency"]["mode"] == "unrestricted"

    grant!(account_id, 10)

    assert {:ok, %{allowed?: true, reason: "allowed", balance_snapshot: 10}} =
             FeeControl.authorize(request(account_id))

    assert {:ok, %{allowed?: false, reason: "insufficient_credits"}} =
             FeeControl.authorize(%{request(account_id) | estimated_credits: 11})
  end

  test "an unlimited entitlement allows work without credits until it expires", %{
    account_id: account_id
  } do
    grant!(account_id, 0, %{
      policy_snapshot: %{"usage_credits" => %{"mode" => "unlimited_metered"}},
      expires_at: ~U[2026-07-01 00:00:00Z]
    })

    request = Map.put(request(account_id), :checked_at, ~U[2026-06-30 23:59:59Z])

    assert {:ok, decision} = FeeControl.authorize(request)
    assert decision.allowed?
    refute decision.would_block
    assert decision.reason == "allowed_unlimited"
    assert decision.entitlement_mode == :unlimited_metered
    assert decision.balance_snapshot == 0

    assert {:ok, expired} =
             FeeControl.authorize(%{request | checked_at: ~U[2026-07-01 00:00:00Z]})

    refute expired.allowed?
    assert expired.reason == "insufficient_credits"
    assert expired.entitlement_mode == :metered
  end

  test "a failed read never allows the work", %{account_id: account_id} do
    grant!(account_id, 10)

    for sql <- [RaisingSQL, ExitingSQL] do
      assert {:error, :fee_control_check_failed} =
               account_id |> request() |> Map.put(:sql_runner, sql) |> FeeControl.authorize()
    end

    # Without a database connection for this process.
    Ecto.Adapters.SQL.Sandbox.checkin(Repo)
    assert {:error, :fee_control_check_failed} = FeeControl.authorize(request(account_id))
  end

  test "an answer after 5 seconds never allows the work", %{account_id: account_id} do
    grant!(account_id, 10)
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    watch_outcomes!()

    request = account_id |> request() |> Map.put(:typed_sink, Sink)

    answer_after = fn ms ->
      fn ->
        SystemsClock.advance(ms)
        %{balance_snapshot: 10, account_status: "active"}
      end
    end

    for late <- [%{sql_runner: LateSQL}, %{query_fun: answer_after.(5_001)}] do
      assert {:error, :fee_control_check_failed} =
               request |> Map.merge(late) |> FeeControl.authorize()

      assert_received {:fee_control_outcome, "error"}
      refute_received {:fee_rows, _rows, _opts}
    end

    assert {:ok, %{allowed?: true}} =
             request |> Map.put(:query_fun, answer_after.(5_000)) |> FeeControl.authorize()

    assert_received {:fee_control_outcome, "ok"}
    assert_received {:fee_rows, [%{"allowed" => true}], _opts}
  end

  test "a configured Repo that is down is a failed check, not a missing account", %{
    account_id: account_id
  } do
    for {key, value} <- [repo: DownRepo, start_repo: true] do
      previous = SystemsRuntime.fetch_env(:billing_core, key)
      SystemsRuntime.put_env(:billing_core, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> SystemsRuntime.put_env(:billing_core, key, value)
          :error -> SystemsRuntime.delete_env(:billing_core, key)
        end
      end)
    end

    watch_outcomes!()

    assert {:error, :fee_control_check_failed} =
             account_id
             |> request()
             |> Map.delete(:repo)
             |> Map.put(:typed_sink, Sink)
             |> FeeControl.authorize()

    assert_received {:fee_control_outcome, "error"}
    refute_received {:fee_rows, _rows, _opts}
  end

  test "writes one analytics row for each decision", %{account_id: account_id} do
    assert {:ok, decision} =
             account_id
             |> request()
             |> Map.merge(%{typed_sink: Sink, source: "test", source_key: "fee:test:1"})
             |> FeeControl.authorize()

    assert_received {:fee_rows, [row], [server: SalixAnalytics.AgentObservabilitySinkWorker]}

    assert %{
             "resource_kind" => "fee_control",
             "source" => "test",
             "source_key" => "fee:test:1",
             "billing_account_id" => ^account_id,
             "allowed" => false,
             "would_block" => true,
             "reason" => "insufficient_credits",
             "query_performed" => true,
             "result_source" => "pg",
             "cache_hit" => false
           } = row

    assert row["decision_id"] == decision.decision_id
    refute_received {:fee_rows, _rows, _opts}
  end

  test "a failed analytics write does not change the decision", %{account_id: account_id} do
    for sink <- [RaisingSink, ExitingSink] do
      assert {:ok, %{allowed?: false, reason: "insufficient_credits"}} =
               account_id |> request() |> Map.put(:typed_sink, sink) |> FeeControl.authorize()
    end

    grant!(account_id, 10)

    for sink <- [RaisingSink, ExitingSink] do
      assert {:ok, %{allowed?: true}} =
               account_id |> request() |> Map.put(:typed_sink, sink) |> FeeControl.authorize()
    end
  end

  defp watch_outcomes! do
    test = SystemsRuntime.Proc.self()
    id = {__MODULE__, test}

    :ok =
      SystemsRuntime.Telemetry.attach(
        id,
        [:billing, :operation, :stop],
        fn _event, _measurements, metadata, _config ->
          if metadata.operation == :fee_control,
            do: SystemsRuntime.Proc.send(test, {:fee_control_outcome, metadata.outcome})
        end,
        nil
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(id) end)
  end

  defp request(account_id) do
    %{
      repo: Repo,
      billing_account_id: account_id,
      resource_kind: :llm,
      action: :start,
      provider: "openai",
      sku: "gpt-x",
      mode: :enforce,
      estimated_credits: 1,
      row_context: %{
        "billing_account_id" => account_id,
        "surface" => "comma",
        "product_owner_type" => "workspace",
        "product_owner_id" => account_id,
        "tenant_id" => "tenant_1",
        "group_id" => "group_1",
        "entrypoint" => "conversation_send",
        "actor_type" => "user"
      }
    }
  end

  defp grant!(account_id, credits, attrs \\ %{}) do
    {:ok, _grant} =
      %{
        repo: Repo,
        billing_account_id: account_id,
        credits: credits,
        valid_from: ~U[2026-01-01 00:00:00Z],
        expires_at: ~U[2100-01-01 00:00:00Z],
        source_type: "manual_grant",
        source_id: "authorize_test",
        source_event_id: "authorize_test:#{account_id}",
        idempotency_key: "authorize_test:#{account_id}"
      }
      |> Map.merge(attrs)
      |> Credits.issue_grant()
  end
end
