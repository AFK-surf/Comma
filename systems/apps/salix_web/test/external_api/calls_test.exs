defmodule SalixWeb.ExternalAPI.CallsTest do
  @moduledoc "How many external model API calls a node runs, and for how long."
  use SystemsClock.Case, async: false

  require SystemsRuntime.Proc

  alias SalixWeb.ExternalAPI.Calls
  alias SystemsRuntime.Registry

  setup do
    keys = [:external_api_max_in_flight, :external_api_deadline_ms]
    previous = for key <- keys, do: {key, SystemsRuntime.fetch_env(:salix_web, key)}

    on_exit(fn ->
      Registry.put_meta(Calls, :draining, false)

      for {key, value} <- previous do
        case value do
          {:ok, value} -> SystemsRuntime.put_env(:salix_web, key, value)
          :error -> SystemsRuntime.delete_env(:salix_web, key)
        end
      end
    end)
  end

  test "a full node refuses a call, and serves again when one ends" do
    SystemsRuntime.put_env(:salix_web, :external_api_max_in_flight, 1)

    other = fn -> Calls.admit(fn -> :served end) end

    assert {:ok, {:error, :overloaded}} = Calls.admit(other)
    assert {:ok, :served} = other.()
  end

  test "a stream is told to end at its deadline, and the message does not outlive the call" do
    SystemsRuntime.put_env(:salix_web, :external_api_deadline_ms, 1)
    stop = Calls.stop_message()

    wait = fn ->
      SystemsRuntime.Proc.receive do
        ^stop -> :stopped
      end
    end

    assert {:ok, :stopped} = Calls.admit(fn -> Calls.stream(wait) end)
    assert {:ok, :done} = Calls.admit(fn -> SystemsRuntime.Proc.send(self(), stop) && :done end)
    refute_received ^stop
  end

  test "a call that is not a stream is given up at its deadline" do
    SystemsRuntime.put_env(:salix_web, :external_api_deadline_ms, 1)
    never = fn -> SystemsClock.sleep(:infinity) end
    assert {:error, %{"category" => "transport_error"}} = Calls.complete(never)
  end
end
