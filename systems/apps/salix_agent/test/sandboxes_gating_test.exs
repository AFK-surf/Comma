defmodule SalixAgent.SandboxesGatingTest do
  @moduledoc """
  What changes for the agents where sandboxes are set up (`SalixAgent.Sandboxes`):
  the Cloud VM's tool is retired and not offered, a Worker's prompt sends its
  machine work to a sandbox Task, and the Router's prompt sends machine work
  to a sandbox Task instead of the Cloud VM. A Worker is offered the creation
  of a child Task everywhere.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{Sandboxes, ToolDisclosure, ToolPolicy}

  defmodule SandboxesOn do
    @moduledoc false
    def enabled?, do: true
  end

  @task_create "im_api.internal.task.create"

  # The Worker prompt's machine-work recipe names the callable tool and sandbox input.
  @worker_sandbox_machine_work ~r/im_api\.internal\.task\.create:\s*runs_on \{"kind":"sandbox"\}/

  # A Worker's dynamic entry for the Task creation, as the IM router discloses it.
  @task_create_entry %{
    "name" => @task_create,
    "summary" => "Create one distinct durable Task.",
    "manual" => "Create one distinct durable Task.",
    "input_schema" => %{"type" => "object"},
    "manual_available" => true,
    "helpable" => true,
    "callable" => true,
    "safety" => "write"
  }

  setup do
    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :sandboxes_mod)
      SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired)
    end)

    :ok
  end

  defp sandboxes_on!, do: SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, SandboxesOn)

  defp cloud_vm_retired! do
    sandboxes_on!()
    SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, true)
  end

  defp names(role, im_entries \\ []) do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "gating-agent"})

    role
    |> ToolDisclosure.materialize_prepared(:internal, ctx, im_entries, [])
    |> Map.fetch!("tools")
    |> Enum.map(& &1["name"])
  end

  test "a Responses API key on a workspace account has no sandbox runtime" do
    assert Sandboxes.account_runtime(%{
             "credential" => "api_key",
             "source" => "openai",
             "protocol" => "responses"
           }) == nil
  end

  test "the Cloud VM's tool is offered only where the Cloud VM is a place" do
    assert "cloud_vm.start" in names("router")
    assert "cloud_vm.start" in names("worker")

    # Sandboxes set up alone retire nothing.
    sandboxes_on!()
    assert "cloud_vm.start" in names("router")

    assert {:tool_failure, _, code, _, _, _} =
             SalixAgent.Tools.CloudVM.start(%{}, %{agent_id: "gating-agent"})

    refute code == "cloud_vm_retired"

    cloud_vm_retired!()
    refute "cloud_vm.start" in names("router")
    refute "cloud_vm.start" in names("worker")

    assert {:tool_failure, encoded, "cloud_vm_retired", "user_reportable", message, []} =
             SalixAgent.Tools.CloudVM.start(%{}, %{agent_id: "gating-agent"})

    assert %{"code" => "cloud_vm_retired", "steps" => []} = Jason.decode!(encoded)
    assert message =~ "sandbox Task"
  end

  test "retirement still refuses Cloud VM tools when the sandbox provider is unavailable" do
    cloud_vm_retired!()
    SystemsRuntime.delete_env(:salix_agent, :sandboxes_mod)

    refute SalixAgent.Sandboxes.enabled?()
    assert SalixAgent.Sandboxes.cloud_vm_retired?(nil)
    refute "cloud_vm.start" in names("router")

    assert {:tool_failure, _, "cloud_vm_retired", _, _, []} =
             SalixAgent.Tools.CloudVM.start(%{}, %{agent_id: "gating-agent"})

    SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired)
    assert SalixAgent.Sandboxes.cloud_vm_retired?(%{"cloud_vm_retired" => true})
  end

  test "a Worker is offered the creation of a child Task whether or not the Cloud VM is retired" do
    assert @task_create in names("worker", [@task_create_entry])
    assert @task_create in names(nil, [@task_create_entry])
    assert @task_create in names("router", [@task_create_entry])

    sandboxes_on!()
    assert @task_create in names("worker", [@task_create_entry])

    cloud_vm_retired!()
    assert @task_create in names("worker", [@task_create_entry])
    assert @task_create in names("router", [@task_create_entry])
  end

  test "the Router's prompt sends machine work to the Cloud VM or to a sandbox Task, with no placeholder left" do
    cloud_vm = session_prompt("router")
    refute cloud_vm =~ "{{"
    assert cloud_vm =~ ~s({"kind":"cloud_vm"})
    refute session_prompt("worker") =~ @worker_sandbox_machine_work

    # Sandboxes set up, the Cloud VM not retired: both prompts keep the Cloud VM.
    sandboxes_on!()
    assert session_prompt("router") =~ ~s({"kind":"cloud_vm"})
    refute session_prompt("worker") =~ @worker_sandbox_machine_work

    cloud_vm_retired!()
    sandbox = session_prompt("router")
    refute sandbox =~ "{{"
    refute sandbox =~ "Cloud VM images include"
    assert sandbox =~ "retired here"
    assert session_prompt("worker") =~ @worker_sandbox_machine_work
  end

  test "a Group created where sandboxes are set up gets the sandbox tools and prompt; an older Group keeps the Cloud VM" do
    start_supervised!(SalixStore.S3.Fake)
    tenant = SalixAgent.TestSupport.new_tenant_id()
    created = SalixStore.Ids.new_group_id(tenant)
    older = SalixStore.Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(created, %{"cloud_vm_retired" => true})
    SalixAgent.TestSupport.create_control_group!(older)
    sandboxes_on!()

    group_names = fn role, group ->
      ctx =
        SalixAgent.TestSupport.with_plugin_projection(%{
          agent_id: "gating-agent",
          group_id: group
        })

      role
      |> ToolDisclosure.materialize_prepared(:internal, ctx, [@task_create_entry], [])
      |> Map.fetch!("tools")
      |> Enum.map(& &1["name"])
    end

    refute "cloud_vm.start" in group_names.("router", created)
    assert @task_create in group_names.("worker", created)
    assert "cloud_vm.start" in group_names.("router", older)
    assert @task_create in group_names.("worker", older)

    # A round reads the Group once and its disclosure carries the answer
    # (`SalixAgent.RoundConfig`).
    prompt = fn role, retired ->
      ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "gating-agent"})

      disclosure =
        role
        |> ToolDisclosure.materialize(:internal, ctx)
        |> Map.put("cloud_vm_retired", retired)

      ToolPolicy.session_prompt(role, %{}, nil, :internal, disclosure)
    end

    assert prompt.("router", true) =~ "retired here"
    refute prompt.("router", true) =~ "Cloud VM images include"
    assert prompt.("worker", true) =~ @worker_sandbox_machine_work
    assert prompt.("router", false) =~ ~s({"kind":"cloud_vm"})
    refute prompt.("worker", false) =~ @worker_sandbox_machine_work
  end

  # What the prompts offer a sandbox Task, as the Router and a Worker read it.
  defp sandbox_providers(prompt) do
    refute prompt =~ "{{"

    ~r/"provider":((?:"[a-z]+"\|?)+)\}/
    |> Regex.scan(prompt, capture: :all_but_first)
    |> Enum.map(fn [providers] -> providers end)
    |> Enum.uniq()
  end

  test "a sandbox Task is offered only the runtimes the workspace's sandbox runs" do
    cloud_vm_retired!()

    prompt = fn role, runtimes ->
      ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "gating-agent"})

      disclosure =
        role
        |> ToolDisclosure.materialize(:internal, ctx)
        |> Map.put("cloud_vm_retired", true)
        |> Map.put("sandbox_runtimes", runtimes)

      ToolPolicy.session_prompt(role, %{}, nil, :internal, disclosure)
    end

    for role <- ["router", "worker"] do
      assert sandbox_providers(prompt.(role, ["codex"])) == [~s("codex")]
      assert sandbox_providers(prompt.(role, ["claude", "codex"])) == [~s("codex"|"claude")]
      # Not read: both, and placement refuses the one the sandbox cannot run.
      assert sandbox_providers(prompt.(role, nil)) == [~s("codex"|"claude")]
      # Read and none: the prompt says no sandbox can run a Task.
      refute prompt.(role, []) == prompt.(role, nil)
    end
  end

  test "a warm round follows an account lent or removed in Settings" do
    start_supervised!(SalixStore.S3.Fake)
    cloud_vm_retired!()
    agent = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent, %{"role" => "router"})

    tenant =
      agent |> SalixStore.Ids.group_id_from_agent!() |> SalixStore.Ids.tenant_id_from_group!()

    lend(tenant, "codex-team", "codex")
    {:ok, cold} = SalixAgent.RoundConfig.build_round_snapshot(agent, %{})
    assert sandbox_providers(cold.session_config.system_prompt) == [~s("codex")]

    # A normal Responses API key cannot be lent to a sandbox.
    assert {:ok, _} =
             SalixAgent.SubscriptionStore.create(tenant, %{
               "id" => "responses-key",
               "credential" => "api_key",
               "source" => "openai",
               "protocol" => "responses",
               "disabled" => false
             })

    assert {:ok, ^cold} = SalixAgent.RoundConfig.refresh_round_snapshot(agent, cold, %{})

    lend(tenant, "claude-team", "claude")
    {:ok, warm} = SalixAgent.RoundConfig.refresh_round_snapshot(agent, cold, %{})
    assert sandbox_providers(warm.session_config.system_prompt) == [~s("codex"|"claude")]
  end

  test "a subscription that needs a new sign-in is not lent to a station" do
    tenant = SalixStore.Ids.new_tenant_id()
    # Ordered first by id, as the expired account was in production.
    lend(tenant, "a-claude-expired", "claude", "login")
    lend(tenant, "b-claude-ok", "claude")

    assert {:ok, [%{"id" => "b-claude-ok"}]} =
             SalixAgent.SubscriptionStore.station_accounts(tenant)
  end

  defp lend(tenant, id, source, status \\ "ok") do
    {:ok, _account} =
      SalixAgent.SubscriptionStore.create(tenant, %{
        "id" => id,
        "credential" => "subscription",
        "source" => source,
        "status" => status,
        "disabled" => false
      })
  end

  defp session_prompt(role) do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "gating-agent"})
    disclosure = ToolDisclosure.materialize(role, :internal, ctx)
    ToolPolicy.session_prompt(role, %{}, nil, :internal, disclosure)
  end
end
