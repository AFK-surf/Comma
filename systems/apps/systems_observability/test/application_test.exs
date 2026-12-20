defmodule SystemsObservability.ApplicationTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.SystemsObservability"]

  test "an unavailable metrics port does not prevent the application from starting" do
    previous_port = Application.get_env(:systems_observability, :port, 9568)

    assert :ok = Application.stop(:systems_observability)
    {:ok, listener} = :gen_tcp.listen(0, active: false, reuseaddr: true)
    {:ok, {_address, occupied_port}} = :inet.sockname(listener)
    Application.put_env(:systems_observability, :port, occupied_port)

    on_exit(fn ->
      :gen_tcp.close(listener)
      Application.stop(:systems_observability)
      Application.put_env(:systems_observability, :port, previous_port)
      {:ok, _} = Application.ensure_all_started(:systems_observability)
      await_reporter(20)
    end)

    assert {:ok, _} = Application.ensure_all_started(:systems_observability)
    assert SystemsRuntime.Proc.alive?(SystemsRuntime.Proc.whereis(SystemsObservability.Runtime))
    refute SystemsRuntime.Proc.whereis(SystemsObservability.Prometheus)
    refute SystemsRuntime.Proc.whereis(SystemsObservability.Histograms)
  end

  test "a fresh node exposes sandbox and station Task counters at zero, and counts the first event" do
    assert :ok = Application.stop(:systems_observability)
    assert {:ok, _} = Application.ensure_all_started(:systems_observability)
    await_reporter(20)

    scrape = SystemsObservability.scrape()

    for series <- [
          ~s(salix_sandbox_start_duration_seconds_count{kind="create",outcome="failed"} 0),
          ~s(salix_sandbox_start_duration_seconds_count{kind="wake",outcome="failed"} 0),
          ~s(salix_sandbox_start_duration_seconds_bucket{kind="wake",outcome="ok",le="120"} 0),
          ~s(salix_sandbox_ends_total{state="lost"} 0),
          ~s(salix_sandbox_start_timeouts_total{reason="station_not_connected"} 0),
          ~s(salix_station_tasks_stalled_total{kind="sandbox",phase="vm_not_ready"} 0),
          ~s(salix_station_tasks_first_reply_seconds_count{kind="sandbox"} 0),
          ~s(salix_station_tasks_lost_thread_total{kind="sandbox"} 0),
          ~s(salix_tasks_interrupted_total{kind="sandbox",reason="sandbox_lost"} 0),
          ~s(salix_tasks_interrupted_total{kind="worker",reason="model_failed"} 0)
        ] do
      assert scrape =~ series
    end

    SystemsRuntime.Telemetry.execute([:salix_web, :sandbox, :end], %{}, %{state: "lost"})

    SystemsRuntime.Telemetry.execute([:salix_web, :sandbox, :start], %{duration: 300_000}, %{
      kind: :wake,
      outcome: :failed
    })

    for reason <- [:sandbox_lost, "cnv_1 lost its disk"] do
      SystemsRuntime.Telemetry.execute([:salix, :task, :interrupted], %{count: 1}, %{
        kind: :sandbox,
        reason: reason
      })
    end

    scrape = SystemsObservability.scrape()
    assert scrape =~ ~s(salix_tasks_interrupted_total{kind="sandbox",reason="sandbox_lost"} 1)
    assert scrape =~ ~s(salix_tasks_interrupted_total{kind="sandbox",reason="other"} 1)
    refute scrape =~ "cnv_1"
    assert scrape =~ ~s(salix_sandbox_ends_total{state="lost"} 1)
    refute scrape =~ ~s(salix_sandbox_ends_total{state="lost"} 0)

    assert scrape =~
             ~s(salix_sandbox_start_duration_seconds_count{kind="wake",outcome="failed"} 1)

    refute scrape =~
             ~s(salix_sandbox_start_duration_seconds_count{kind="wake",outcome="failed"} 0)
  end

  test "the Agent VMM worker's facts reach the scrape under finite labels" do
    assert :ok = Application.stop(:systems_observability)
    assert {:ok, _} = Application.ensure_all_started(:systems_observability)
    await_reporter(20)

    sample = %{connections: 3, sessions: 2}
    SystemsRuntime.Telemetry.execute([:salix, :agent_vmm, :worker, :sample], sample, %{})

    for event <- ["control_error", "registration-7/secret"] do
      SystemsRuntime.Telemetry.execute([:salix, :agent_vmm, :worker, :event], %{count: 1}, %{
        event: event
      })
    end

    SystemsRuntime.Telemetry.execute(
      [:salix, :agent_vmm, :image_import, :stop],
      %{duration: 2_000, bytes: 4_096},
      %{outcome: "success"}
    )

    scrape = SystemsObservability.scrape()

    for series <- [
          "salix_agent_vmm_worker_connections 3",
          "salix_agent_vmm_worker_sessions 2",
          ~s(salix_agent_vmm_worker_events_total{kind="control_error"} 1),
          # A name the worker never defined is counted, not labelled.
          ~s(salix_agent_vmm_worker_events_total{kind="other"} 1),
          ~s(salix_agent_vmm_image_import_total{outcome="success"} 1),
          ~s(salix_agent_vmm_image_import_bytes_total{outcome="success"} 4096),
          ~s(salix_agent_vmm_image_import_duration_seconds_count{outcome="success"} 1),
          ~s(salix_agent_vmm_image_import_duration_seconds_bucket{outcome="success",le="2.5"} 1),
          ~s(salix_agent_vmm_image_import_duration_seconds_bucket{outcome="success",le="1"} 0)
        ] do
      assert scrape =~ series
    end

    refute scrape =~ "registration-7"
  end

  test "release telemetry applications can terminate without terminating the VM" do
    systems_root = Path.expand("../../..", __DIR__)
    releases = Keyword.get(Mix.Project.config(), :releases, [])

    isolation_check = ~S"""
    Application.put_env(:comma, :enabled_subsystems, [])
    Application.put_env(:systems_observability, :port, 0)

    {:ok, _} =
      Application.ensure_all_started(:opentelemetry_exporter, type: exporter_mode)

    {:ok, _} =
      Application.ensure_all_started(:systems_observability, type: observability_mode)

    sentinel = spawn(fn -> SystemsClock.sleep(:infinity) end)
    Process.exit(Process.whereis(SystemsObservability.Supervisor), :kill)
    SystemsClock.sleep(200)

    true = Process.alive?(sentinel)
    false = :systems_observability in Enum.map(Application.started_applications(), &elem(&1, 0))

    :ok = Application.stop(:opentelemetry_exporter)
    SystemsClock.sleep(100)
    true = Process.alive?(sentinel)

    :temporary = observability_mode
    :temporary = exporter_mode
    IO.puts("telemetry-apps-isolated")
    """

    {output, status} =
      if Keyword.has_key?(releases, :comma) do
        release = Mix.Release.from_config!(:comma, Mix.Project.config(), [])

        mode = fn application ->
          release.applications
          |> Map.fetch!(application)
          |> Keyword.fetch!(:mode)
        end

        exporter_mode = mode.(:opentelemetry_exporter)
        observability_mode = mode.(:systems_observability)

        paths =
          :code.get_path()
          |> Enum.map(&(&1 |> List.to_string() |> Path.expand()))
          |> Enum.uniq()
          |> Enum.reverse()
          |> Enum.flat_map(&["-pa", &1])

        script =
          """
          base = Config.Reader.read!("config/config.exs", env: :test, target: :host)
          Enum.each(base, fn {app, _} -> _ = Application.load(app) end)
          Application.put_all_env(base, persistent: false)

          runtime = Config.Reader.read!("config/runtime.exs", env: :test, target: :host)
          Enum.each(runtime, fn {app, _} -> _ = Application.load(app) end)
          Application.put_all_env(Config.Reader.merge(base, runtime), persistent: false)

          exporter_mode = #{inspect(exporter_mode)}
          observability_mode = #{inspect(observability_mode)}
          """ <> isolation_check

        System.cmd(
          System.find_executable("elixir"),
          ["--erl", "+S 2:2"] ++ paths ++ ["-e", script],
          cd: systems_root,
          env: [{"ERL_CRASH_DUMP", "/dev/null"}, {"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )
      else
        script =
          ~S"""
          release = Mix.Release.from_config!(:comma, Mix.Project.config(), [])

          mode = fn application ->
            release.applications
            |> Map.fetch!(application)
            |> Keyword.fetch!(:mode)
          end

          exporter_mode = mode.(:opentelemetry_exporter)
          observability_mode = mode.(:systems_observability)
          """ <> isolation_check

        System.cmd("mix", ["run", "--no-start", "--no-compile", "--no-deps-check", "-e", script],
          cd: systems_root,
          env: [{"ERL_CRASH_DUMP", "/dev/null"}, {"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )
      end

    assert status == 0, output
    assert output =~ "telemetry-apps-isolated"
  end

  defp await_reporter(0), do: flunk("observability reporter did not restart")

  defp await_reporter(attempts) do
    if SystemsRuntime.Proc.whereis(SystemsObservability.Prometheus) &&
         SystemsRuntime.Proc.whereis(SystemsObservability.Histograms) do
      :ok
    else
      if pid = SystemsRuntime.Proc.whereis(SystemsObservability.Runtime),
        do: SystemsRuntime.Proc.send(pid, :retry)

      SystemsClock.sleep(25)
      await_reporter(attempts - 1)
    end
  end
end
