defmodule Comma.ReleaseTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.Comma"]
  import ExUnit.CaptureIO

  test "completed Group handoff still finishes late Cloudflare profile conversion" do
    # The Task search stage opens its index; without a configured generation it has
    # nothing to open.
    search_generation =
      SystemsRuntime.get_env(:salix_store, :conversation_search_writer_generation)

    SystemsRuntime.delete_env(:salix_store, :conversation_search_writer_generation)

    on_exit(fn ->
      SystemsRuntime.put_env(
        :salix_store,
        :conversation_search_writer_generation,
        search_generation
      )
    end)

    tenant = SalixStore.Ids.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)
    resource = SalixStore.RuntimeIds.cloud_vm_provider_resource_name(group)

    assert {:ok, %{"phase" => "complete"}} = SalixStore.ComputeMigration.state()

    assert {:ok, _, :created} =
             SalixStore.Compute.ensure_group_workload(%{
               "tenant_id" => tenant,
               "group_id" => group,
               "provider" => "cloudflare",
               "provider_resource_id" => resource,
               "provider_resource_name" => resource,
               "provider_spec" => %{},
               "status" => "ready",
               "created_at" => 1_000
             })

    output = capture_io(fn -> assert :ok = Comma.Release.transfer_agent_configuration_page() end)
    cursor = transfer_cursor(output)
    assert %{"stage" => "cloudflare_profile", "source" => nil} = decode_transfer_cursor(cursor)

    cursor =
      transfer_cursor(
        capture_io(fn ->
          assert :ok = Comma.Release.transfer_agent_configuration_page(cursor)
        end)
      )

    assert %{"stage" => "cloudflare_profile", "source" => "claims"} =
             decode_transfer_cursor(cursor)

    # The last page closes the station roster's rollout window: core rollout
    # has succeeded, so no server of the release before writes Comma's tables.
    SalixStore.Repo.query!(
      "UPDATE salix_cutover_markers SET evidence = '{\"phase\":\"window\"}' WHERE name = 'station_roster_v1'"
    )

    on_exit(fn ->
      SalixStore.Repo.query!(
        "UPDATE salix_cutover_markers SET evidence = '{\"phase\":\"complete\"}' WHERE name = 'station_roster_v1'"
      )
    end)

    cursor =
      transfer_cursor(
        capture_io(fn ->
          assert :ok = Comma.Release.transfer_agent_configuration_page(cursor)
        end)
      )

    assert %{"stage" => "station_roster"} = decode_transfer_cursor(cursor)
    assert Comma.Stations.SalixCopy.phase() == {:ok, :window}

    cursor =
      transfer_cursor(
        capture_io(fn ->
          assert :ok = Comma.Release.transfer_agent_configuration_page(cursor)
        end)
      )

    assert Comma.Stations.SalixCopy.phase() == {:ok, :complete}

    # Then Task search opens and its titles get one-character grams, the Task
    # file index opens, the Cloud VM cutover runs where the deployment retires
    # the Cloud VM, the Tenant directory is filled, failed Workspace
    # provisioning is requeued, and AI colleague prompt refreshes are queued.
    assert %{"stage" => "conversation_search"} = decode_transfer_cursor(cursor)
    assert finish_transfer(cursor, 0) == "operator_prompt_refresh"

    # A later run of the job finds them done and runs no page: Task search has
    # no generation to open.
    search_cursor = cursor

    output =
      capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(search_cursor)
      end)

    [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
    assert %{"processed" => 0, "next_cursor" => titles_cursor} = Jason.decode!(body)
    assert %{"stage" => "conversation_search_titles"} = decode_transfer_cursor(titles_cursor)

    # Without a generation no title needs one-character grams.
    output =
      capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(titles_cursor)
      end)

    [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
    assert %{"processed" => 0, "next_cursor" => files_cursor} = Jason.decode!(body)
    assert %{"stage" => "task_files"} = decode_transfer_cursor(files_cursor)

    # The test database's Task file index is complete: the stage opens nothing.
    output =
      capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(files_cursor)
      end)

    [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
    assert %{"processed" => 0, "next_cursor" => feed_cursor} = Jason.decode!(body)
    assert %{"stage" => "task_feed"} = decode_transfer_cursor(feed_cursor)

    # The test database's Task Feed backfill is complete: the stage opens nothing.
    output =
      capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(feed_cursor)
      end)

    [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
    assert %{"processed" => 0, "next_cursor" => cutover_cursor} = Jason.decode!(body)
    assert %{"stage" => "cloud_vm_cutover"} = decode_transfer_cursor(cutover_cursor)

    # The Cloud VM cutover drains its stages on the empty test database and advances.
    directory_cursor =
      Enum.reduce_while(1..10, cutover_cursor, fn _, cursor ->
        output =
          capture_io(fn ->
            assert :ok = Comma.Release.transfer_agent_configuration_page(cursor)
          end)

        [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
        assert %{"processed" => 0, "next_cursor" => next_cursor} = Jason.decode!(body)

        case decode_transfer_cursor(next_cursor) do
          %{"stage" => "cloud_vm_cutover"} -> {:cont, next_cursor}
          _ -> {:halt, next_cursor}
        end
      end)

    assert %{"stage" => "tenant_directory"} = decode_transfer_cursor(directory_cursor)

    # The Tenant directory backfill ran in the first pass: it runs no page.
    output =
      capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(directory_cursor)
      end)

    [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
    assert %{"processed" => 0, "next_cursor" => stillfail_cursor} = Jason.decode!(body)
    assert %{"stage" => "stillfail_stations"} = decode_transfer_cursor(stillfail_cursor)

    # The still.fail station directory backfill ran in the first pass: it runs no page.
    output =
      capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(stillfail_cursor)
      end)

    [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
    assert %{"processed" => 0, "next_cursor" => workspace_cursor} = Jason.decode!(body)
    assert %{"stage" => "group_ownership_markers"} = decode_transfer_cursor(workspace_cursor)

    markers_output =
      capture_io(fn ->
        assert :ok = Comma.Release.transfer_agent_configuration_page(workspace_cursor)
      end)

    assert %{"next_cursor" => workspace_cursor} =
             markers_output
             |> String.trim()
             |> String.replace_prefix("COMMA_AGENT_TRANSFER_RESULT:", "")
             |> Jason.decode!()

    assert %{"stage" => "workspace_provisioning"} = decode_transfer_cursor(workspace_cursor)

    assert %{"processed" => 0, "next_cursor" => refresh_cursor} =
             run_transfer_page(workspace_cursor)

    assert %{"stage" => "operator_prompt_refresh", "source" => nil} =
             decode_transfer_cursor(refresh_cursor)

    assert run_transfer_page(refresh_cursor) == %{
             "processed" => 0,
             "next_cursor" => nil,
             "cmft_protocol_activation_required" => true
           }

    assert {:ok, rec} = SalixStore.Compute.group_workload(group)
    assert get_in(rec, ["provider_spec", "profile_key"]) == "cf-standard-2"
  end

  test "stage executor receives only authorized ids when another migration becomes pending" do
    manifest = "sha256:test"
    calls = start_supervised!({Agent, fn -> 0 end})

    plan = fn ->
      n = Agent.get_and_update(calls, &{&1, &1 + 1})

      %{
        manifestDigest: manifest,
        pendingSteps:
          if n == 0 do
            [plan_step("billing-1", "expand")]
          else
            [plan_step("billing-2", "expand")]
          end,
        providerPendingIDs: []
      }
    end

    parent = SystemsRuntime.Proc.self()

    assert :ok =
             Comma.Release.execute_plan_stage("online", manifest, ["billing-1"],
               plan: plan,
               online_executor: fn ids ->
                 SystemsRuntime.Proc.send(parent, {:executed, ids})
                 :ok
               end
             )

    assert_received {:executed, ["billing-1"]}
    refute_received {:executed, ["billing-2"]}
  end

  test "stage authorization preserves manifest dependency order" do
    manifest = "sha256:test"

    pending_plan = fn ->
      %{
        manifestDigest: manifest,
        pendingSteps: [
          plan_step("comma-20260723000014", "expand"),
          plan_step("comma-20260723000007", "expand")
        ],
        providerPendingIDs: []
      }
    end

    assert_raise RuntimeError, ~r/authorized pending ids drift/, fn ->
      Comma.Release.execute_plan_stage(
        "online",
        manifest,
        ["comma-20260723000007", "comma-20260723000014"],
        plan: pending_plan
      )
    end

    parent = SystemsRuntime.Proc.self()
    calls = start_supervised!({Agent, fn -> 0 end})

    converging_plan = fn ->
      n = Agent.get_and_update(calls, &{&1, &1 + 1})

      if n == 0 do
        pending_plan.()
      else
        %{pending_plan.() | pendingSteps: []}
      end
    end

    assert :ok =
             Comma.Release.execute_plan_stage(
               "online",
               manifest,
               ["comma-20260723000014", "comma-20260723000007"],
               plan: converging_plan,
               online_executor: fn ids ->
                 SystemsRuntime.Proc.send(parent, {:executed_in_order, ids})
                 :ok
               end
             )

    assert_received {:executed_in_order, ["comma-20260723000014", "comma-20260723000007"]}
  end

  test "an already-applied authorized step is adopted, not treated as drift" do
    # Lost-completion / Job-GC recovery: the controller re-authorizes the salix
    # cutover after its own completion bookkeeping was lost and the Job aged
    # out. The migration ledger already records the step, so the plan shows it
    # no longer pending. execute_plan_stage must adopt it (idempotent no-op via
    # the executor), not raise "authorized pending ids drift".
    manifest = "sha256:test"
    parent = SystemsRuntime.Proc.self()

    applied_plan = fn ->
      %{manifestDigest: manifest, pendingSteps: [], providerPendingIDs: []}
    end

    assert :ok =
             Comma.Release.execute_plan_stage(
               "cutover",
               manifest,
               ["salix-20260724000102"],
               plan: applied_plan,
               cutover_executor: fn ids ->
                 SystemsRuntime.Proc.send(parent, {:adopted_cutover, ids})
                 :ok
               end
             )

    assert_received {:adopted_cutover, ["salix-20260724000102"]}
  end

  test "a pending step that is not authorized still raises drift" do
    manifest = "sha256:test"

    plan = fn ->
      %{
        manifestDigest: manifest,
        pendingSteps: [plan_step("salix-20260724000102", "exclusive")],
        providerPendingIDs: []
      }
    end

    # Authorizing only an already-applied step while a real step is pending must
    # NOT be adopted away — pending work cannot be skipped.
    assert_raise RuntimeError, ~r/authorized pending ids drift/, fn ->
      Comma.Release.execute_plan_stage("cutover", manifest, ["salix-20991231000001"],
        plan: plan,
        cutover_executor: fn _ids -> :ok end
      )
    end
  end

  test "the authorized-step entrypoint resolves migrations from either directory" do
    # Regression for the hardcoded per-version migration-dir routing: an
    # exclusive salix cutover step lives in priv/release_migrations, an expand
    # step in priv/repo/migrations. The real entrypoint (run_ecto_migration ->
    # authorized_migration_path) must find each in its own directory instead of
    # raising "authorized migration file missing" at zero replicas.
    assert Comma.Release.authorized_migration_path(:salix_store, 20_260_727_000_003) =~
             "priv/release_migrations/20260727000003_provider_credentials_cutover.exs"

    assert Comma.Release.authorized_migration_path(:salix_store, 20_260_724_000_102) =~
             "priv/release_migrations/"

    assert Comma.Release.authorized_migration_path(:salix_store, 20_260_727_000_001) =~
             "priv/repo/migrations/20260727000001_create_composio_settings.exs"

    assert Comma.Release.authorized_migration_path(:alert_router, 20_260_821_000_003) =~
             "priv/repo/migrations/20260821000003_create_alert_router_state.exs"

    assert_raise RuntimeError, ~r/authorized migration file missing/, fn ->
      Comma.Release.authorized_migration_path(:salix_store, 99_999_999_999_999)
    end

    # A :migration_dir override (as with_release_sources sets for the shared
    # ledger tests) redirects the expand base but must NOT hide the app's
    # release-migration directory: an exclusive cutover step still resolves
    # from priv/release_migrations.
    assert Comma.Release.authorized_migration_path(
             :salix_store,
             20_260_727_000_003,
             Application.app_dir(:salix_store, "priv/repo/migrations")
           ) =~ "priv/release_migrations/20260727000003_provider_credentials_cutover.exs"
  end

  test "exclusive Ecto and analytics classifications execute only inside cutover" do
    parent = SystemsRuntime.Proc.self()
    schema_ids = ["billing-20991231000001", "analytics-20991231000002"]

    assert :ok =
             Comma.Release.execute_cutover_steps(schema_ids,
               schema_runner: fn ids ->
                 SystemsRuntime.Proc.send(parent, {:exclusive_schema, ids})
                 :ok
               end
             )

    assert_received {:exclusive_schema, ^schema_ids}

    assert_raise RuntimeError, ~r/unsupported cutover release steps/, fn ->
      Comma.Release.execute_cutover_steps(["comma-local-seed"])
    end
  end

  test "cutover executes the terminal PostgreSQL marker in the authorized schema batch" do
    parent = SystemsRuntime.Proc.self()

    assert :ok =
             Comma.Release.execute_cutover_steps(["comma-20260723000003"],
               schema_runner: fn ids ->
                 SystemsRuntime.Proc.send(parent, {:marker_migration, ids})
                 :ok
               end
             )

    assert_received {:marker_migration, ["comma-20260723000003"]}
  end

  defmodule StubOperatorRetirement do
    def retire_page(after_id, remaining_ms),
      do: SystemsRuntime.get_env(:comma, :operator_retire_stub_fn).(after_id, remaining_ms)
  end

  test "operator_prompt_refresh retires colleagues page by page on a BFT node, within a duration it hands on" do
    keys = [
      {:comma, :operator_prompt_refresh_module},
      {:comma, :operator_retire_stub_fn},
      {:comma, :deployed_subsystems},
      {:comma, :group_ownership_markers_bft_peer_fn},
      {:comma_core, :cmft_control_bft_repo}
    ]

    orig = Enum.map(keys, fn {app, k} -> {app, k, SystemsRuntime.get_env(app, k)} end)

    on_exit(fn ->
      Enum.each(orig, fn
        {app, k, nil} -> SystemsRuntime.delete_env(app, k)
        {app, k, val} -> SystemsRuntime.put_env(app, k, val)
      end)
    end)

    parent = SystemsRuntime.Proc.self()
    all_subsystems = [:bridge_for_teams, :comma_product, :salix]
    SystemsRuntime.put_env(:comma, :operator_prompt_refresh_module, StubOperatorRetirement)
    SystemsRuntime.put_env(:comma, :deployed_subsystems, all_subsystems)

    SystemsRuntime.put_env(:comma, :operator_retire_stub_fn, fn after_id, remaining_ms ->
      SystemsRuntime.Proc.send(parent, {:retire_page, after_id, remaining_ms})

      case after_id do
        nil -> {:ok, %{processed: 2, next: "proj_2"}}
        "proj_2" -> {:ok, %{processed: 1, next: nil}}
      end
    end)

    cursor =
      Base.encode64(Jason.encode!(%{"stage" => "operator_prompt_refresh", "source" => nil}))

    # Run where BFT's repo runs: each page gets the whole 20 s.
    assert %{"processed" => 2, "next_cursor" => next} = run_transfer_page(cursor)
    assert_received {:retire_page, nil, 20_000}

    assert %{"stage" => "operator_prompt_refresh", "source" => "proj_2"} =
             decode_transfer_cursor(next)

    assert %{"processed" => 1, "next_cursor" => nil} = run_transfer_page(next)
    assert_received {:retire_page, "proj_2", 20_000}

    # Elsewhere, on a BFT peer, with what is left of the 20 s.
    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :absent_bft_repo_for_retire_test)
    SystemsRuntime.put_env(:comma, :group_ownership_markers_bft_peer_fn, fn -> node() end)
    assert %{"processed" => 2} = run_transfer_page(cursor)
    assert_received {:retire_page, nil, remaining_ms}
    assert remaining_ms > 0 and remaining_ms <= 20_000

    # Finding the peer took the whole budget: nothing is asked of it.
    SystemsRuntime.put_env(:comma, :group_ownership_markers_bft_peer_fn, fn ->
      SystemsClock.advance(20_000)
      node()
    end)

    assert_raise RuntimeError, ~r/\{:operator_prompt_refresh, :page_budget_exhausted\}/, fn ->
      Comma.Release.transfer_agent_configuration_page(cursor)
    end

    refute_received {:retire_page, _, _}

    # No BFT node to run it on fails closed; BFT not deployed skips it.
    SystemsRuntime.put_env(:comma, :group_ownership_markers_bft_peer_fn, fn -> nil end)

    assert_raise RuntimeError, ~r/\{:operator_prompt_refresh, :bft_repo_unavailable\}/, fn ->
      Comma.Release.transfer_agent_configuration_page(cursor)
    end

    SystemsRuntime.put_env(:comma, :deployed_subsystems, [:comma_product, :salix])
    assert %{"processed" => 0, "next_cursor" => nil} = run_transfer_page(cursor)
    refute_received {:retire_page, _, _}

    # A page that finished no colleague in time is an error, never a last page.
    SystemsRuntime.put_env(:comma, :deployed_subsystems, all_subsystems)
    SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo)

    SystemsRuntime.put_env(:comma, :operator_retire_stub_fn, fn _after, _remaining ->
      {:error, :page_budget_exhausted}
    end)

    assert_raise RuntimeError, ~r/\{:operator_prompt_refresh, :page_budget_exhausted\}/, fn ->
      Comma.Release.transfer_agent_configuration_page(cursor)
    end
  end

  test "open_task_feed reconciles channel_context_table_v1 per deployed_subsystems without disturbing cloud_vm_cutover or ownership markers" do
    prev_enabled = SystemsRuntime.fetch_env(:comma, :enabled_subsystems)
    prev_deployed = SystemsRuntime.fetch_env(:comma, :deployed_subsystems)

    on_exit(fn ->
      case prev_enabled do
        {:ok, v} -> SystemsRuntime.put_env(:comma, :enabled_subsystems, v)
        :error -> SystemsRuntime.delete_env(:comma, :enabled_subsystems)
      end

      case prev_deployed do
        {:ok, v} -> SystemsRuntime.put_env(:comma, :deployed_subsystems, v)
        :error -> SystemsRuntime.delete_env(:comma, :deployed_subsystems)
      end

      SalixStore.Repo.query!(
        "DELETE FROM salix_cutover_markers WHERE name IN ('channel_context_table_v1', 'group_ownership_markers_bft_v1', 'cmft_generation_protocol_v1')"
      )
    end)

    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name IN ('channel_context_table_v1', 'group_ownership_markers_bft_v1', 'cmft_generation_protocol_v1')"
    )

    feed_cursor = Base.encode64(Jason.encode!(%{"stage" => "task_feed"}))

    # 1. Split deployment (enabled: [:salix] != deployed: [:salix, :bridge_for_teams]) -> still opens running
    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:salix])
    SystemsRuntime.put_env(:comma, :deployed_subsystems, [:salix, :bridge_for_teams])
    result = run_transfer_page(feed_cursor)
    assert %{"stage" => "cloud_vm_cutover"} = decode_transfer_cursor(result["next_cursor"])

    %{rows: [[ev_open]]} =
      SalixStore.Repo.query!(
        "SELECT evidence FROM salix_cutover_markers WHERE name = 'channel_context_table_v1'"
      )

    assert ev_open["phase"] == "running"
    assert ev_open["family"] == "lark_suite"

    # Untouched markers
    %{rows: untouched} =
      SalixStore.Repo.query!(
        "SELECT name FROM salix_cutover_markers WHERE name IN ('group_ownership_markers_bft_v1', 'cmft_generation_protocol_v1')"
      )

    assert untouched == []

    # 2. Real Salix-only handoff (BFT absent from both enabled & deployed) -> marks skipped_not_deployed
    assert {:ok, :paused} = SalixStore.ChannelContextBackfill.pause_writes(require_rescan: true)
    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:salix])
    SystemsRuntime.put_env(:comma, :deployed_subsystems, [:salix])
    result_absent = run_transfer_page(feed_cursor)
    assert %{"stage" => "cloud_vm_cutover"} = decode_transfer_cursor(result_absent["next_cursor"])

    %{rows: [[ev_skipped]]} =
      SalixStore.Repo.query!(
        "SELECT evidence FROM salix_cutover_markers WHERE name = 'channel_context_table_v1'"
      )

    assert ev_skipped["phase"] == "skipped_not_deployed"
    assert ev_skipped["manual_pause"] === true
    assert ev_skipped["requires_rescan"] === true

    # 2b. Salix-only handoff propagates reset failure loudly (lock timeout) without emitting next_cursor
    parent = SystemsRuntime.Proc.self()

    holder =
      Task.async(fn ->
        SalixStore.Repo.transaction(fn ->
          SalixStore.Repo.query!(
            "SELECT evidence FROM salix_cutover_markers WHERE name = 'channel_context_table_v1' FOR UPDATE"
          )

          send(parent, :marker_locked)

          receive do
            :release_marker -> :ok
          end
        end)
      end)

    receive do
      :marker_locked -> :ok
    end

    output =
      capture_io(fn ->
        assert_raise RuntimeError, ~r/channel_context_backfill_reset_failed/, fn ->
          Comma.Release.transfer_agent_configuration_page(feed_cursor)
        end
      end)

    refute output =~ "COMMA_AGENT_TRANSFER_RESULT"
    send(holder.pid, :release_marker)
    assert {:ok, :ok} = Task.await(holder, :infinity)

    # 3. Explicit ops entrypoint opens marker on demand
    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name = 'channel_context_table_v1'"
    )

    assert {:ok, :opened} = Comma.Release.open_channel_context_backfill()
  end

  defp run_transfer_page(cursor) do
    output =
      capture_io(fn -> assert :ok = Comma.Release.transfer_agent_configuration_page(cursor) end)

    [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
    Jason.decode!(body)
  end

  defp plan_step(id, phase) do
    %{
      "id" => id,
      "owner" => "test",
      "store" => "postgres",
      "version" => 1,
      "source" => "test",
      "checksum" => "sha256:test",
      "phase" => phase,
      "compatibility" => %{},
      "execution" => %{},
      "safety" => %{},
      "postconditions" => ["test"],
      "repair" => "retry"
    }
  end

  # Runs the handoff pages from `cursor` until the last; answers the stage of the last page.
  defp finish_transfer(cursor, pages) when pages < 1_000 do
    stage = decode_transfer_cursor(cursor)["stage"]

    case transfer_cursor(
           capture_io(fn ->
             assert :ok = Comma.Release.transfer_agent_configuration_page(cursor)
           end)
         ) do
      nil -> stage
      next -> finish_transfer(next, pages + 1)
    end
  end

  defp transfer_cursor(output) do
    [_, body] = Regex.run(~r/COMMA_AGENT_TRANSFER_RESULT:(\{[^\n]+\})/, output)
    Jason.decode!(body)["next_cursor"]
  end

  defp decode_transfer_cursor(cursor), do: cursor |> Base.decode64!() |> Jason.decode!()
end
