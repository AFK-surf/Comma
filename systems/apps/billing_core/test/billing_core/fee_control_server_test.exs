defmodule BillingCore.FeeControl.ServerTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: true

  alias BillingCore.FeeControl.Server
  @moduletag :capture_log

  setup do
    %{server: start_supervised!({Server, name: __MODULE__})}
  end

  @tag billing_isolation: true
  test "a held account query does not block another account's cached or enforced checks", %{
    server: server
  } do
    owner = SystemsRuntime.Proc.self()
    cached = attrs("cached", fn -> %{balance_snapshot: 100} end)
    assert {:ok, _} = Server.check(cached, server: server)

    slow =
      SystemsRuntime.Task.async(fn ->
        Server.check(attrs("slow", held_query(owner)), server: server)
      end)

    worker =
      SystemsRuntime.Proc.receive do
        {:query_held, worker} -> worker
      end

    try do
      assert {:ok, %{cache_hit: true, query_performed: false}} =
               Server.check(cached, server: server, timeout: 500)

      # Real enforcement must still query and reject insufficient credits.
      enforce =
        attrs("other", fn -> %{balance_snapshot: 0, account_status: "active"} end)
        |> Map.put(:mode, :enforce)

      assert {:ok, %{allowed?: false, query_performed: true, reason: "insufficient_credits"}} =
               Server.check(enforce, server: server, timeout: 500)
    after
      SystemsRuntime.Proc.send(worker, :release)
      SystemsRuntime.Task.await(slow, :infinity)
    end
  end

  test "an older refresh cannot overwrite a newer result for the same cache key", %{
    server: server
  } do
    owner = SystemsRuntime.Proc.self()
    cached = Map.put(attrs("shared", fn -> %{balance_snapshot: 0} end), :now, 100)
    assert {:ok, _} = Server.check(cached, server: server)
    refresh = Map.put(cached, :force_refresh, true)

    slow =
      SystemsRuntime.Task.async(fn ->
        Server.check(%{refresh | query_fun: held_query(owner)}, server: server)
      end)

    worker =
      SystemsRuntime.Proc.receive do
        {:query_held, worker} -> worker
      end

    try do
      assert {:ok, %{balance_snapshot: 0}} =
               Server.check(refresh,
                 server: server,
                 timeout: 500
               )
    after
      SystemsRuntime.Proc.send(worker, :release)
      SystemsRuntime.Task.await(slow, :infinity)
    end

    assert {:ok, %{cache_hit: true, balance_snapshot: 0}} =
             Server.check(%{cached | query_fun: fn -> flunk("cache miss") end}, server: server)
  end

  test "query failure is isolated and does not erase another account's cache", %{server: server} do
    cached = attrs("cached", fn -> %{balance_snapshot: 100} end)
    assert {:ok, _} = Server.check(cached, server: server)

    assert {:error, :fee_control_check_failed} =
             Server.check(attrs("broken", fn -> raise "query failed" end), server: server)

    assert {:ok, %{cache_hit: true}} = Server.check(cached, server: server)
  end

  test "a timed-out query worker retires while other checks remain available", %{server: server} do
    owner = SystemsRuntime.Proc.self()

    caller =
      SystemsRuntime.Task.async(fn ->
        try do
          Server.check(attrs("slow", held_query(owner)), server: server, timeout: 100)
        catch
          :exit, {:timeout, _} -> :caller_timeout
        end
      end)

    worker =
      SystemsRuntime.Proc.receive do
        {:query_held, worker} -> worker
      end

    monitor = SystemsRuntime.Proc.monitor(worker)

    assert SystemsRuntime.Task.await(caller, :infinity) in [
             :caller_timeout,
             {:error, :fee_control_check_timeout}
           ]

    SystemsRuntime.Proc.receive do
      {:DOWN, ^monitor, :process, ^worker, _} -> :ok
    end

    assert {:ok, _} =
             Server.check(attrs("other", fn -> %{balance_snapshot: 100} end), server: server)
  end

  defp attrs(account, query) do
    %{
      billing_account_id: account,
      provider: "test",
      sku: "tokens",
      estimated_credits: 1,
      query_fun: query
    }
  end

  defp held_query(owner) do
    fn ->
      owner_ref = SystemsRuntime.Proc.monitor(owner)
      SystemsRuntime.Proc.send(owner, {:query_held, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.receive do
        :release ->
          SystemsRuntime.Proc.demonitor(owner_ref, [:flush])
          %{balance_snapshot: 100}

        {:DOWN, ^owner_ref, :process, _, _} ->
          exit(:shutdown)
      end
    end
  end
end
