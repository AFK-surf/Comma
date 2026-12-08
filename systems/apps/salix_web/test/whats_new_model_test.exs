defmodule Salix.Bindings.WhatsNewModelTest do
  @moduledoc """
  The What's new call runs on the platform's model and is archived under the
  platform tenant and the dashboard version (systems/AGENTS.md, Agent event
  archive).
  """
  use SystemsClock.Case, async: false

  alias Salix.Bindings.WhatsNewModel
  alias SalixAgent.AccountPool

  defmodule Recorder do
    @moduledoc false
    @behaviour SalixAgent.EventArchive

    @impl true
    def record(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_agent, :archive_test_pid),
        {:archived, fact}
      )

      :ok
    end
  end

  defmodule Model do
    @moduledoc false
    def complete(_messages, _tools), do: {:final, ~s(Here: {"items":[]})}
    def complete(messages, tools, _opts), do: complete(messages, tools)
  end

  setup do
    previous =
      for key <- [:event_archive_mod, :llm], do: {key, SystemsRuntime.get_env(:salix_agent, key)}

    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, Recorder)
    SystemsRuntime.put_env(:salix_agent, :archive_test_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :llm, Model)
    SalixAgent.EventArchive.Accumulator.create_table()

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_agent, key)
        {key, value} -> SystemsRuntime.put_env(:salix_agent, key, value)
      end)

      SystemsRuntime.delete_env(:salix_agent, :archive_test_pid)
    end)

    :ok
  end

  test "the call is archived under the platform tenant and the version" do
    SalixAgent.TestSupport.configure_platform_tier!("summary", "http://127.0.0.1:1", "mock")

    assert {:ok, %{"items" => []}} = WhatsNewModel.write("abc123", "=== a.ts\n+ new\n")

    assert_received {:archived, request}
    assert_received {:archived, response}

    for fact <- [request, response] do
      assert fact.tenant_id == AccountPool.platform_tenant()
      assert fact.session_id == "whats_new:abc123"
      assert fact.round_id == "abc123"
    end
  end
end
