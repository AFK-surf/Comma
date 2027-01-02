defmodule BridgeForTeams.ProactiveReflectionTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Orgs, ProactiveReflection, Repo}
  alias BridgeForTeams.Schema.Project

  # 2026-12-25 04:30:00Z — UTC hour >= 1 so daily slot is eligible unless tested earlier.
  @now ~U[2026-12-25 04:30:00.000000Z]
  @now_ms DateTime.to_unix(@now, :millisecond)

  defmodule FakeSalixClient do
    @state_key {__MODULE__, :state}

    def configure(state) do
      init_state =
        state
        |> Map.put_new(:created, [])
        |> Map.put_new(:create_requests, %{})
        |> Map.put_new(:lookup_error, nil)
        |> Map.put_new(:task_loops, %{})
        |> Map.put_new(:task_loops_error, nil)
        |> Map.put_new(:loop_lookups, [])
        |> Map.put_new(:get_group_calls, [])
        |> Map.put_new(:raise_on_groups, MapSet.new())

      {:ok, agent} = Agent.start_link(fn -> init_state end)
      SystemsRuntime.PersistentTerm.put(@state_key, agent)
      agent
    end

    def cleanup(agent) do
      SystemsRuntime.PersistentTerm.erase(@state_key)
      if Process.alive?(agent), do: Agent.stop(agent)
    end

    def created_tasks do
      Agent.get(agent!(), &Enum.reverse(&1.created))
    end

    def loop_lookups do
      Agent.get(agent!(), &Enum.reverse(&1.loop_lookups))
    end

    def get_group_calls do
      Agent.get(agent!(), &Enum.reverse(&1.get_group_calls))
    end

    def create_request(group_id, request_identity) do
      Agent.get(agent!(), &Map.get(&1.create_requests, {group_id, request_identity}))
    end

    def task_loop(group_id, conv_id) do
      Agent.get(agent!(), &Map.get(&1.task_loops, {group_id, conv_id}))
    end

    def put_conversations(group_id, conversations) do
      Agent.update(agent!(), fn state ->
        put_in(state, [:conversations, group_id], conversations)
      end)
    end

    def put_create_result(result) do
      Agent.update(agent!(), &Map.put(&1, :create_result, result))
    end

    def create_preset_reflection_task(%{
          "group_id" => group,
          "router_id" => router,
          "task" => task
        }) do
      case SystemsRuntime.get_env(:bridge_for_teams_core, :preset_create_error) do
        nil -> create_placed_task_conversation(group, router, task)
        reason -> {:error, reason}
      end
    end

    def install_calls, do: Agent.get(agent!(), &Map.get(&1, :install_calls, 0))

    def coordinate_preset_reflection_loop(%{
          "group_id" => group,
          "router_id" => router,
          "cadence" => cadence,
          "name" => name,
          "trigger" => trigger,
          "mode" => "seed"
        }) do
      key = "cft-preset-loop-#{cadence}:#{group}"

      attrs = %{
        "client_request_id" => key,
        "title" => name,
        "content" => name,
        "conversation_metadata" => %{
          "proactive_reflection" => %{"preset" => true, "cadence" => cadence}
        },
        "loop" => %{"cadence" => trigger}
      }

      with {:ok, request} <- lookup_task_create_request(group, key) do
        case request do
          %{"disposition" => "not_created"} ->
            with {:ok, %{"conversation_id" => id} = created} <-
                   create_preset_reflection_task(%{
                     "group_id" => group,
                     "router_id" => router,
                     "task" => attrs
                   }),
                 {:ok, :installed} <-
                   install_reflection_loop(group, id, cadence, %{
                     "name" => name,
                     "worker_id" => created["worker_agent_id"]
                   }) do
              {:ok,
               %{"status" => "installed", "conversation_id" => id, "client_request_id" => key}}
            end

          %{"disposition" => "reserved_task_unavailable"} ->
            {:ok, %{"status" => "skipped", "reason" => "already_attempted"}}

          %{"disposition" => "created", "conversation_id" => id} = created ->
            case install_reflection_loop(group, id, cadence, %{
                   "name" => name,
                   "worker_id" => created["worker_agent_id"]
                 }) do
              {:ok, :installed} ->
                {:ok,
                 %{"status" => "installed", "conversation_id" => id, "client_request_id" => key}}

              {:ok, :unchanged} ->
                {:ok, %{"status" => "skipped", "reason" => "already_exists"}}

              other ->
                other
            end

          %{"disposition" => other} ->
            {:error, {:unexpected_disposition, other}}
        end
      end
    end

    def install_reflection_loop(group, id, cadence, %{"name" => name}) do
      Agent.get_and_update(agent!(), fn state ->
        state = Map.update(state, :install_calls, 1, &(&1 + 1))

        case state.task_loops[{group, id}] do
          %{"status" => "pending"} ->
            view = %{"status" => "active", "name" => name, "cadence" => cadence}
            {{:ok, :installed}, put_in(state, [:task_loops, {group, id}], view)}

          _ ->
            {{:ok, :unchanged}, state}
        end
      end)
    end

    def status(group, id, status) do
      Agent.update(agent!(), &put_in(&1, [:task_loops, {group, id}], %{"status" => status}))
    end

    def put_task_loops_error(error) do
      Agent.update(agent!(), &Map.put(&1, :task_loops_error, error))
    end

    def put_lookup_error(error) do
      Agent.update(agent!(), &Map.put(&1, :lookup_error, error))
    end

    def clear_create_requests do
      Agent.update(agent!(), &%{&1 | create_requests: %{}})
    end

    def get_group(group_id) do
      Agent.get_and_update(agent!(), fn state ->
        state = %{state | get_group_calls: [group_id | state.get_group_calls]}

        result =
          if MapSet.member?(state.raise_on_groups, group_id) do
            :raise
          else
            case Map.get(state.groups, group_id) do
              nil -> {:error, :not_found}
              router_id -> {:ok, %{"group_id" => group_id, "router_agent_id" => router_id}}
            end
          end

        {result, state}
      end)
      |> case do
        :raise -> raise "simulated get_group failure for #{group_id}"
        other -> other
      end
    end

    def list_group_conversations(group_id, opts) do
      limit = Keyword.get(opts, :limit, 200)

      Agent.get(agent!(), fn state ->
        convs = state.conversations |> Map.get(group_id, []) |> Enum.take(limit)
        {:ok, %{"data" => convs, "has_more" => false}}
      end)
    end

    def get_task_loops(group_id, conversation_ids) do
      Agent.get_and_update(agent!(), fn state ->
        result =
          case state.task_loops_error do
            nil ->
              found =
                Enum.reduce(conversation_ids, %{}, fn conv_id, acc ->
                  case Map.get(state.task_loops, {group_id, conv_id}) do
                    nil -> acc
                    view -> Map.put(acc, conv_id, view)
                  end
                end)

              {:ok, found}

            err ->
              err
          end

        {result, %{state | loop_lookups: [{group_id, conversation_ids} | state.loop_lookups]}}
      end)
    end

    def lookup_task_create_request(group_id, request_identity) do
      Agent.get(agent!(), fn state ->
        case state.lookup_error do
          nil ->
            case Map.get(state.create_requests, {group_id, request_identity}) do
              nil -> {:ok, %{"disposition" => "not_created"}}
              disposition -> {:ok, disposition}
            end

          err ->
            err
        end
      end)
    end

    def create_placed_task_conversation(group_id, router_agent_id, attrs) do
      Agent.get_and_update(agent!(), fn state ->
        record = %{group_id: group_id, router_agent_id: router_agent_id, attrs: attrs}

        case Map.get(state, :create_result, :ok) do
          :ok ->
            conv_id = "cnv1_#{length(state.created) + 1}"

            conv = %{
              "conversation_id" => conv_id,
              "kind" => "agent_task",
              "status" => "active",
              "updated_at" => Map.get(state, :now_ms, 0),
              "metadata" => attrs["conversation_metadata"] || %{}
            }

            updated_convs =
              Map.update(state.conversations, group_id, [conv], fn existing ->
                [conv | existing]
              end)

            req_id = attrs["client_request_id"]

            updated_reqs =
              if is_binary(req_id) and req_id != "" do
                Map.put(state.create_requests, {group_id, req_id}, %{
                  "disposition" => "created",
                  "conversation_id" => conv_id
                })
              else
                state.create_requests
              end

            {{:ok, conv},
             %{
               state
               | created: [record | state.created],
                 task_loops:
                   if(attrs["loop"],
                     do: Map.put(state.task_loops, {group_id, conv_id}, %{"status" => "pending"}),
                     else: state.task_loops
                   ),
                 create_requests: updated_reqs,
                 conversations: updated_convs
             }}

          {:ok, _} = ok_override ->
            {ok_override, %{state | created: [record | state.created]}}

          {:error, _} = err ->
            {err, %{state | created: [record | state.created]}}
        end
      end)
    end

    defp agent!, do: SystemsRuntime.PersistentTerm.get(@state_key)
  end

  defmodule FakeContextStore do
    @state_key {__MODULE__, :state}

    def configure(entries_by_project \\ %{}) do
      {:ok, agent} = Agent.start_link(fn -> %{entries: entries_by_project, calls: []} end)
      SystemsRuntime.PersistentTerm.put(@state_key, agent)
      agent
    end

    def cleanup(agent) do
      SystemsRuntime.PersistentTerm.erase(@state_key)
      if Process.alive?(agent), do: Agent.stop(agent)
    end

    def calls do
      Agent.get(SystemsRuntime.PersistentTerm.get(@state_key), &Enum.reverse(&1.calls))
    end

    def list_active_context(project_id, opts) do
      raw =
        Agent.get_and_update(SystemsRuntime.PersistentTerm.get(@state_key), fn state ->
          calls = [{project_id, opts} | state.calls]
          {Map.get(state.entries, project_id, {:ok, []}), %{state | calls: calls}}
        end)

      case raw do
        {:exit, reason} -> exit(reason)
        {:raw, entries} when is_list(entries) -> {:ok, entries}
        {:ok, entries} when is_list(entries) -> {:ok, apply_due_filters(entries, opts)}
        other -> other
      end
    end

    defp apply_due_filters(entries, opts) do
      due_before = Keyword.get(opts, :due_before)
      due_after = Keyword.get(opts, :due_after)
      limit = Keyword.get(opts, :limit, 50)

      entries
      |> Enum.filter(fn entry ->
        ts = Map.get(entry, :next_check_at) || Map.get(entry, "next_check_at")

        cond do
          is_nil(due_before) and is_nil(due_after) ->
            true

          not match?(%DateTime{}, ts) ->
            false

          true ->
            before_ok = is_nil(due_before) or DateTime.compare(ts, due_before) != :gt
            after_ok = is_nil(due_after) or DateTime.compare(ts, due_after) != :lt
            before_ok and after_ok
        end
      end)
      |> Enum.sort_by(fn entry ->
        case Map.get(entry, :next_check_at) || Map.get(entry, "next_check_at") do
          %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
          _ -> 0
        end
      end)
      |> Enum.take(limit)
    end
  end

  setup do
    for key <- [ProactiveReflection, ProactiveReflection.Worker] do
      previous = SystemsRuntime.fetch_env(:bridge_for_teams_core, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> SystemsRuntime.put_env(:bridge_for_teams_core, key, value)
          :error -> SystemsRuntime.delete_env(:bridge_for_teams_core, key)
        end
      end)
    end

    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    on_exit(fn ->
      if is_nil(prev_client) do
        SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
      else
        SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, prev_client)
      end
    end)

    :ok
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive, :monotonic])

  defp insert_org!(attrs \\ %{}) do
    attrs = Map.new(attrs)
    n = uniq()

    {:ok, org} =
      Orgs.create_org(%{
        name: Map.get(attrs, :name, "Org #{n}"),
        slug: Map.get(attrs, :slug, "org-#{n}")
      })

    case Map.get(attrs, :status) do
      nil ->
        org

      status ->
        org
        |> Ecto.Changeset.change(status: status)
        |> Repo.update!()
    end
  end

  defp insert_project!(org, attrs \\ %{}) do
    attrs = Map.new(attrs)
    n = uniq()
    group_id = Map.get(attrs, :salix_group_id, "grp_reflect_#{n}")

    %Project{
      org_id: org.id,
      name: Map.get(attrs, :name, "Swarm #{n}"),
      slug: if(Map.get(attrs, :archived_at), do: nil, else: "swarm-#{n}"),
      kind: Map.get(attrs, :kind, "standard"),
      status: Map.get(attrs, :status, "active"),
      salix_group_id: group_id,
      archived_at: Map.get(attrs, :archived_at),
      execution_mode: Map.get(attrs, :execution_mode, "cloud"),
      cmft_workspace_device_id: Map.get(attrs, :cmft_workspace_device_id),
      cmft_workspace_mode: Map.get(attrs, :cmft_workspace_mode)
    }
    |> Repo.insert!()
  end

  defp with_fakes(groups, conversations, follow_ups, opts \\ [], fun) do
    salix_agent =
      FakeSalixClient.configure(%{
        groups: groups,
        conversations: conversations,
        now_ms: @now_ms,
        create_requests: Keyword.get(opts, :create_requests, %{}),
        task_loops: Keyword.get(opts, :task_loops, %{}),
        task_loops_error: Keyword.get(opts, :task_loops_error),
        raise_on_groups: Keyword.get(opts, :raise_on_groups, MapSet.new())
      })

    store_agent = FakeContextStore.configure(follow_ups)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, FakeSalixClient)

    try do
      fun.()
    after
      FakeSalixClient.cleanup(salix_agent)
      FakeContextStore.cleanup(store_agent)
    end
  end

  test "preset seeding isolates per-swarm exceptions across a batch" do
    org = insert_org!()
    first = insert_project!(org)
    second = insert_project!(org)

    with_fakes(
      %{first.salix_group_id => "agt_r1", second.salix_group_id => "agt_r2"},
      %{},
      %{},
      [raise_on_groups: MapSet.new([first.salix_group_id])],
      fn ->
        assert {:ok, %{checked: 2, started: 1, results: results}} =
                 BridgeForTeams.PresetReflectionLoops.ensure_seeded(now: @now)

        by_pid = Map.new(results)
        assert by_pid[first.id] == [{:error, :swarm_failed}]
        assert [{:started, "2h", _}] = by_pid[second.id]

        assert [%{group_id: gid}] = FakeSalixClient.created_tasks()
        assert gid == second.salix_group_id
      end
    )
  end

  test "a deleted Task stays unavailable and an unknown disposition is logged" do
    group = insert_project!(insert_org!()).salix_group_id
    group2 = insert_project!(insert_org!()).salix_group_id
    key = "cft-preset-loop-2h:#{group}"
    key2 = "cft-preset-loop-2h:#{group2}"

    requests = %{
      {group, key} => %{"disposition" => "reserved_task_unavailable"},
      {group2, key2} => %{"disposition" => "unknown"}
    }

    with_fakes(
      %{group => "agt_router", group2 => "agt_router2"},
      %{},
      %{},
      [create_requests: requests],
      fn ->
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            for _ <- 1..2 do
              assert {:ok, %{started: 0}} = BridgeForTeams.PresetReflectionLoops.ensure_seeded([])
            end
          end)

        assert log =~ "unexpected_disposition"
        assert FakeSalixClient.created_tasks() == []
        assert FakeSalixClient.install_calls() == 0
      end
    )
  end

  test "an older Salix node cannot fall back to an ordinary Task" do
    group = insert_project!(insert_org!()).salix_group_id

    with_fakes(%{group => "agt_router"}, %{}, %{}, fn ->
      try do
        for failure <- [:undef, {:exception, %UndefinedFunctionError{}}] do
          SystemsRuntime.put_env(:bridge_for_teams_core, :preset_create_error, failure)
          assert {:ok, %{started: 0}} = BridgeForTeams.PresetReflectionLoops.ensure_seeded([])
          assert FakeSalixClient.created_tasks() == []
        end
      after
        SystemsRuntime.delete_env(:bridge_for_teams_core, :preset_create_error)
      end

      assert {:ok, %{started: 1}} = BridgeForTeams.PresetReflectionLoops.ensure_seeded([])
    end)
  end

  test "preset mode seeds once, repairs a pending install, respects admin decisions, and is a no-op when disabled" do
    project = insert_project!(insert_org!())
    group = project.salix_group_id
    worker = ProactiveReflection.Worker

    with_fakes(%{group => "agt_router"}, %{}, %{}, fn ->
      SystemsRuntime.put_env(:bridge_for_teams_core, worker, enabled: true)
      assert {:ok, %{started: 1}} = worker.tick(now: @now)
      assert {:ok, %{started: 0}} = worker.tick(now: @now)

      attrs =
        Map.new(FakeSalixClient.created_tasks(), fn %{attrs: a} ->
          {a["client_request_id"], a["loop"]["cadence"]}
        end)

      assert attrs == %{
               "cft-preset-loop-2h:#{group}" => %{"every_minutes" => 120}
             }

      FakeSalixClient.status(group, "cnv1_1", "paused")
      assert {:ok, %{started: 0}} = worker.tick(now: @now)
      FakeSalixClient.status(group, "cnv1_1", "pending")
      assert {:ok, %{started: 1}} = worker.tick(now: @now)
      assert length(FakeSalixClient.created_tasks()) == 1

      calls_before = length(FakeSalixClient.get_group_calls())
      SystemsRuntime.put_env(:bridge_for_teams_core, worker, enabled: false)
      assert {:skip, :disabled} = BridgeForTeams.PresetReflectionLoops.wake(group, "2h")

      assert {:ok, %{checked: 0, started: 0, next_cursor: nil, results: []}} =
               worker.tick(now: @now)

      assert length(FakeSalixClient.get_group_calls()) == calls_before
    end)
  end

  test "eligibility is checked again at each wake, including unsupported cadence, first-of-day, billing and bound workspace" do
    org = insert_org!()
    project = insert_project!(org)
    group = project.salix_group_id

    SystemsRuntime.put_env(:bridge_for_teams_core, ProactiveReflection,
      context_store: FakeContextStore
    )

    with_fakes(
      %{},
      %{},
      %{
        project.id =>
          {:ok,
           [
             %{
               entry_id: "fu_old",
               next_check_at: DateTime.add(@now, -9000, :second),
               payload: %{"subject" => "Old follow-up", "follow_up_basis" => "agent_owned"}
             }
           ]}
      },
      fn ->
        assert {:skip, :unsupported_cadence} =
                 ProactiveReflection.preset_prompt(group, "unknown", @now)

        # Already woke after today's 01:00Z -> not first_of_day, old follow-up >2h ago stays idle.
        same_day_wake_ms = DateTime.to_unix(~U[2026-12-25 02:30:00Z], :millisecond)

        assert {:skip, :idle} =
                 ProactiveReflection.preset_prompt(group, "2h", @now, %{
                   last_wake_at_ms: same_day_wake_ms
                 })

        # No prior wake today -> first_of_day wakes on overdue follow-up.
        assert {:deliver, cloud} = ProactiveReflection.preset_prompt(group, "2h", @now)
        assert cloud =~ "fu_old"

        FakeSalixClient.put_conversations(group, [
          %{
            "conversation_id" => "cnv1_router",
            "kind" => "user_chat",
            "status" => "active",
            "title" => "Team Router",
            "updated_at" => @now_ms
          }
        ])

        assert {:deliver, first} =
                 ProactiveReflection.preset_prompt(group, "2h", @now, %{
                   last_wake_at_ms: same_day_wake_ms
                 })

        assert first =~ "cnv1_router"

        assert {:deliver, second} =
                 ProactiveReflection.preset_prompt(
                   group,
                   "2h",
                   DateTime.add(@now, 60, :second),
                   %{last_wake_at_ms: same_day_wake_ms + 60_000}
                 )

        refute first == second

        # Same conversations and timestamp across all 3 execution/workspace modes x 2 wake kinds.
        assert {:deliver, cloud_first} = ProactiveReflection.preset_prompt(group, "2h", @now)

        assert {:deliver, cloud_same} =
                 ProactiveReflection.preset_prompt(group, "2h", @now, %{
                   last_wake_at_ms: same_day_wake_ms
                 })

        Repo.update!(
          Ecto.Changeset.change(project,
            execution_mode: "cmft",
            cmft_workspace_device_id: nil,
            cmft_workspace_mode: nil
          )
        )

        assert {:deliver, cmft_unbound_first} =
                 ProactiveReflection.preset_prompt(group, "2h", @now)

        assert {:deliver, cmft_unbound_same} =
                 ProactiveReflection.preset_prompt(group, "2h", @now, %{
                   last_wake_at_ms: same_day_wake_ms
                 })

        Repo.update!(
          Ecto.Changeset.change(project,
            execution_mode: "cmft",
            cmft_workspace_device_id: "dev_bound",
            cmft_workspace_mode: "full"
          )
        )

        assert {:deliver, cmft_bound_first} =
                 ProactiveReflection.preset_prompt(group, "2h", @now)

        assert {:deliver, cmft_bound_same} =
                 ProactiveReflection.preset_prompt(group, "2h", @now, %{
                   last_wake_at_ms: same_day_wake_ms
                 })

        assert byte_size(cloud_first) > byte_size(cloud_same)
        assert byte_size(cmft_unbound_first) > byte_size(cmft_unbound_same)
        assert byte_size(cmft_bound_first) > byte_size(cmft_unbound_first)
        refute cmft_unbound_same == cloud_same
        refute cmft_unbound_first == cloud_first
        assert cmft_bound_same == cmft_unbound_same

        assert MapSet.size(
                 MapSet.new([
                   cloud_first,
                   cloud_same,
                   cmft_unbound_first,
                   cmft_unbound_same,
                   cmft_bound_first
                 ])
               ) == 5

        Ecto.Adapters.SQL.query!(
          BillingCore.Repo,
          "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
          [org.billing_account_id]
        )

        assert {:skip, :unentitled} = ProactiveReflection.preset_prompt(group, "2h", @now)
      end
    )
  end

  test "first_of_day_wake? and render_wake_digest enforce 01:00Z boundary, credential redaction, and 2048B UTF-8 cap" do
    refute ProactiveReflection.first_of_day_wake?(~U[2026-12-25 00:59:00Z], nil)
    assert ProactiveReflection.first_of_day_wake?(~U[2026-12-25 01:00:00Z], nil)

    assert ProactiveReflection.first_of_day_wake?(
             ~U[2026-12-25 03:00:00Z],
             DateTime.to_unix(~U[2026-12-25 00:45:00Z], :millisecond)
           )

    refute ProactiveReflection.first_of_day_wake?(
             ~U[2026-12-25 03:00:00Z],
             DateTime.to_unix(~U[2026-12-25 01:00:00Z], :millisecond)
           )

    now_ms = @now_ms
    since_ms = now_ms - 7_200_000

    convs =
      [
        %{
          "conversation_id" => "cnv1_router",
          "kind" => "user_chat",
          "status" => "active",
          "title" => "Main Router",
          "updated_at" => now_ms
        },
        %{
          "conversation_id" => "cnv1_secret",
          "kind" => "agent_task",
          "status" => "active",
          "title" => "Bearer example_token_1234567890abcdef",
          "updated_at" => now_ms - 1_000
        }
      ] ++
        for i <- 1..12 do
          %{
            "conversation_id" => "cnv1_task_#{i}",
            "kind" => "agent_task",
            "status" => "active",
            "title" => String.duplicate("中文任务标题", 15) <> " #{i}",
            "updated_at" => now_ms - i * 2_000
          }
        end

    follow_ups =
      for i <- 1..10 do
        %{
          entry_id: "fu_#{i}",
          next_check_at: DateTime.add(@now, (i - 3) * 3600, :second),
          payload: %{
            "subject" => String.duplicate("跟进主题", 25) <> " #{i}",
            "follow_up_basis" => "agent_owned"
          }
        }
      end

    digest =
      ProactiveReflection.render_wake_digest(
        convs,
        follow_ups,
        %{last_handoff: %{at_ms: now_ms - 3_600_000, preview: String.duplicate("交接摘要", 80)}},
        %{now_ms: now_ms, since_ms: since_ms}
      )

    assert String.valid?(digest)
    assert byte_size(digest) <= 2_048
    assert digest =~ "cnv1_router"
    refute digest =~ "example_token_1234567890abcdef"
    refute digest =~ "cnv1_secret"

    # 00:55Z wake stays before 01:00Z boundary so 02:55Z wake still triggers first_of_day.
    assert ProactiveReflection.first_of_day_wake?(
             ~U[2026-12-25 02:55:00Z],
             DateTime.to_unix(~U[2026-12-25 00:55:00Z], :millisecond)
           )

    # Malformed follow-up entries and out-of-range millisecond timestamps degrade safely.
    dirty_only_digest =
      ProactiveReflection.render_wake_digest(
        [
          %{
            "conversation_id" => "cnv1_router",
            "kind" => "user_chat",
            "status" => "active",
            "title" => "Main Router",
            "updated_at" => 999_999_999_999_999_999
          }
        ],
        [
          nil,
          "not_a_map",
          %{
            entry_id: %{"bad" => 1},
            next_check_at: 999_999_999_999_999_999,
            payload: "not_a_map"
          }
        ],
        %{},
        %{now_ms: now_ms, since_ms: since_ms}
      )

    assert dirty_only_digest =~ "unknown"

    nested_fields_digest =
      ProactiveReflection.render_wake_digest(
        [],
        [
          %{
            entry_id: "fu_valid",
            next_check_at: @now,
            payload: %{
              "subject" => %{"nested" => "ignored"},
              "follow_up_basis" => %{"nested" => "ignored"}
            }
          }
        ],
        %{},
        %{now_ms: now_ms, since_ms: since_ms}
      )

    assert nested_fields_digest =~ "fu_valid"
    assert nested_fields_digest =~ "basis=agent_owned"

    # Full-load regression: 8 active 60-hanzi agent_task conversations must not evict the triggering follow-up.
    heavy_convs =
      [
        %{
          "conversation_id" => "cnv1_router_heavy",
          "kind" => "user_chat",
          "status" => "active",
          "title" => "Main Router",
          "updated_at" => now_ms
        }
      ] ++
        for i <- 1..8 do
          %{
            "conversation_id" => "cnv1_heavy_#{i}",
            "kind" => "agent_task",
            "status" => "active",
            "title" => String.duplicate("长标题任务", 12),
            "updated_at" => now_ms - i * 1_000
          }
        end

    heavy_digest =
      ProactiveReflection.render_wake_digest(
        heavy_convs,
        [
          %{
            entry_id: "fu_trigger_priority",
            next_check_at: DateTime.add(@now, -60, :second),
            payload: %{"subject" => "Must not be evicted", "follow_up_basis" => "agent_owned"}
          }
        ],
        %{},
        %{now_ms: now_ms, since_ms: since_ms}
      )

    assert String.valid?(heavy_digest)
    assert byte_size(heavy_digest) <= 2_048
    assert heavy_digest =~ "fu_trigger_priority"

    # Full-load regression: 8 long CJK follow-ups with 79B triage-context IDs must not starve
    # the Router pointer, last handoff preview, or moved conversation pointers.
    # Place the Router conversation outside [since_ms, now_ms] so its ID only appears via the Router header.
    heavy_convs_stale_router =
      List.update_at(heavy_convs, 0, &Map.put(&1, "updated_at", since_ms - 60_000))

    long_cjk_follow_ups =
      for i <- 1..8 do
        hex = String.duplicate(Integer.to_string(i), 64)

        %{
          entry_id: "triage-context-" <> hex,
          next_check_at: DateTime.add(@now, -i * 3600, :second),
          payload: %{
            "subject" => "预发环境反思跟进项与跨渠道状态核对主题编号#{i}" <> String.duplicate("详情", 20),
            "follow_up_basis" => "agent_owned"
          }
        }
      end

    balanced_digest =
      ProactiveReflection.render_wake_digest(
        heavy_convs_stale_router,
        long_cjk_follow_ups,
        %{
          last_handoff: %{
            at_ms: now_ms - 3_600_000,
            preview: "上次反思已向路由同步跟进摘要并确认待办项状态"
          }
        },
        %{now_ms: now_ms, since_ms: since_ms}
      )

    assert String.valid?(balanced_digest)
    assert byte_size(balanced_digest) <= 2_048
    assert balanced_digest =~ "cnv1_router_heavy"
    assert balanced_digest =~ "上次反思已向路由同步跟进摘要"
    assert balanced_digest =~ "triage-context-1111"
    assert balanced_digest =~ "cnv1_heavy_1"

    # When total size fits within 2,048 bytes, all 3 long CJK DUE follow-ups and the moved
    # conversation must be preserved without premature per-section truncation.
    three_due_digest =
      ProactiveReflection.render_wake_digest(
        [
          %{
            "conversation_id" => "cnv1_router_fit",
            "kind" => "user_chat",
            "status" => "active",
            "title" => "Main Router",
            "updated_at" => since_ms - 60_000
          },
          %{
            "conversation_id" => "cnv1_moved_fit",
            "kind" => "agent_task",
            "status" => "active",
            "title" => "活跃任务",
            "updated_at" => now_ms - 1_000
          }
        ],
        Enum.take(long_cjk_follow_ups, 3),
        %{},
        %{now_ms: now_ms, since_ms: since_ms}
      )

    assert String.valid?(three_due_digest)
    assert byte_size(three_due_digest) <= 2_048
    assert three_due_digest =~ "triage-context-1111"
    assert three_due_digest =~ "triage-context-2222"
    assert three_due_digest =~ "triage-context-3333"
    assert three_due_digest =~ "cnv1_moved_fit"

    # Exact 2,048-byte boundary preserves every line without truncation.
    boundary_convs = [
      %{
        "conversation_id" => "cnv1_boundary_moved",
        "kind" => "agent_task",
        "status" => "active",
        "title" => "T",
        "updated_at" => now_ms - 1_000
      }
    ]

    boundary_fus =
      for i <- 1..8 do
        hex = String.duplicate(Integer.to_string(i), 64)

        %{
          entry_id: "triage-context-" <> hex,
          next_check_at: DateTime.add(@now, -i * 60, :second),
          payload: %{
            "subject" => String.duplicate("a", 80),
            "follow_up_basis" => "agent_owned"
          }
        }
      end

    base_boundary_digest =
      ProactiveReflection.render_wake_digest(
        boundary_convs,
        boundary_fus,
        %{last_handoff: %{at_ms: now_ms - 60_000, preview: "p"}},
        %{now_ms: now_ms, since_ms: since_ms}
      )

    pad_needed = 2_048 - byte_size(base_boundary_digest)
    assert pad_needed > 0 and pad_needed <= 199

    expected_preview = "p" <> String.duplicate("x", pad_needed)

    exact_boundary_digest =
      ProactiveReflection.render_wake_digest(
        boundary_convs,
        boundary_fus,
        %{
          last_handoff: %{
            at_ms: now_ms - 60_000,
            preview: expected_preview
          }
        },
        %{now_ms: now_ms, since_ms: since_ms}
      )

    assert byte_size(exact_boundary_digest) == 2_048
    assert exact_boundary_digest =~ expected_preview
    assert exact_boundary_digest =~ "triage-context-1111"
    assert exact_boundary_digest =~ "triage-context-8888"
    assert exact_boundary_digest =~ "cnv1_boundary_moved"
  end

  test "B2: old overdue entries stay quiet alone, due entries appear on activity wake, and upcoming future follow-ups never enter digest" do
    project = insert_project!(insert_org!())
    group = project.salix_group_id
    now = ~U[2026-12-25 09:26:00Z]
    wake = %{last_wake_at_ms: DateTime.to_unix(~U[2026-12-25 07:26:00Z], :millisecond)}
    old = %{entry_id: "fu_overdue", next_check_at: ~U[2026-12-25 06:00:00Z]}
    window = %{entry_id: "fu_window", next_check_at: now}
    upcoming_91s = %{entry_id: "fu_upcoming_91s", next_check_at: DateTime.add(now, 91, :second)}
    upcoming = %{entry_id: "fu_next", next_check_at: DateTime.add(now, 86_400, :second)}
    later = %{entry_id: "fu_later", next_check_at: DateTime.add(now, 86_401, :second)}

    SystemsRuntime.put_env(:bridge_for_teams_core, ProactiveReflection,
      context_store: FakeContextStore
    )

    for fresh <- [[], [window]] do
      with_fakes(
        %{},
        %{},
        %{project.id => {:ok, [old, upcoming_91s, upcoming, later] ++ fresh}},
        fn ->
          if fresh == [] do
            assert {:skip, :idle} = ProactiveReflection.preset_prompt(group, "2h", now, wake)
          end

          FakeSalixClient.put_conversations(group, [
            %{
              "conversation_id" => "cnv1_active",
              "kind" => "user_chat",
              "status" => "active",
              "updated_at" => DateTime.to_unix(now, :millisecond)
            }
          ])

          assert {:deliver, prompt} = ProactiveReflection.preset_prompt(group, "2h", now, wake)
          expected = Enum.map(fresh ++ [old], & &1.entry_id)
          assert List.flatten(Regex.scan(~r/fu_[a-z0-9_]+/, prompt)) == expected
          refute "fu_upcoming_91s" in List.flatten(Regex.scan(~r/fu_[a-z0-9_]+/, prompt))
          refute "fu_next" in List.flatten(Regex.scan(~r/fu_[a-z0-9_]+/, prompt))

          # Context store queries never request future upcoming windows (due_after > now).
          assert Enum.all?(FakeContextStore.calls(), fn {_pid, opts} ->
                   due_after = Keyword.get(opts, :due_after)
                   is_nil(due_after) or DateTime.compare(due_after, now) != :gt
                 end)
        end
      )
    end

    # Direct render_wake_digest also excludes any future (not-yet-due) follow-up IDs.
    digest =
      ProactiveReflection.render_wake_digest(
        [],
        [window, upcoming_91s],
        %{},
        %{now: now, now_ms: DateTime.to_unix(now, :millisecond), since_ms: wake.last_wake_at_ms}
      )

    assert List.flatten(Regex.scan(~r/fu_[a-z0-9_]+/, digest)) == ["fu_window"]
  end

  test "non-first-of-day wake queries [since, now] so newly due follow-up behind >12 older overdue items wakes and appears first" do
    org = insert_org!()
    project = insert_project!(org)
    group = project.salix_group_id
    same_day_wake_ms = DateTime.to_unix(~U[2026-12-25 02:30:00Z], :millisecond)

    SystemsRuntime.put_env(:bridge_for_teams_core, ProactiveReflection,
      context_store: FakeContextStore
    )

    old_overdue =
      for i <- 1..15 do
        %{
          entry_id: "fu_old_#{i}",
          next_check_at: DateTime.add(@now, -(20_000 + i * 60), :second),
          payload: %{"subject" => "Old overdue #{i}", "follow_up_basis" => "agent_owned"}
        }
      end

    newly_due = %{
      entry_id: "fu_newly_due",
      next_check_at: DateTime.add(@now, -300, :second),
      payload: %{"subject" => "Window due item", "follow_up_basis" => "agent_owned"}
    }

    upcoming_1h = %{
      entry_id: "fu_upcoming_1h",
      next_check_at: DateTime.add(@now, 3_600, :second),
      payload: %{"subject" => "Upcoming 1h item", "follow_up_basis" => "agent_owned"}
    }

    too_far_30h = %{
      entry_id: "fu_too_far_30h",
      next_check_at: DateTime.add(@now, 30 * 3_600, :second),
      payload: %{"subject" => "Out of 24h window item", "follow_up_basis" => "agent_owned"}
    }

    with_fakes(
      %{},
      %{},
      %{project.id => {:ok, old_overdue ++ [newly_due, upcoming_1h, too_far_30h]}},
      fn ->
        assert {:deliver, prompt} =
                 ProactiveReflection.preset_prompt(group, "2h", @now, %{
                   last_wake_at_ms: same_day_wake_ms
                 })

        assert [{_, trigger_opts}, {_, overdue_opts}] = FakeContextStore.calls()
        assert trigger_opts[:due_after] == DateTime.from_unix!(same_day_wake_ms, :millisecond)
        assert trigger_opts[:due_before] == @now
        assert overdue_opts[:due_before] == @now
        refute overdue_opts[:due_after]

        expected =
          ~w(fu_newly_due fu_old_15 fu_old_14 fu_old_13 fu_old_12 fu_old_11 fu_old_10 fu_old_9)

        assert List.flatten(Regex.scan(~r/fu_[a-z0-9_]+/, prompt)) == expected
        assert {:deliver, daily} = ProactiveReflection.preset_prompt(group, "2h", @now)
        assert List.flatten(Regex.scan(~r/fu_[a-z0-9_]+/, daily)) == expected
      end
    )
  end

  test "context store errors, exits, and all-invalid entries skip with :context_store_error when idle and degrade when active" do
    org = insert_org!()
    project = insert_project!(org)
    group = project.salix_group_id

    SystemsRuntime.put_env(:bridge_for_teams_core, ProactiveReflection,
      context_store: FakeContextStore
    )

    for failure <- [{:error, :timeout}, {:exit, :down}, {:raw, [nil]}] do
      with_fakes(%{}, %{}, %{project.id => failure}, fn ->
        assert {:skip, :context_store_error} =
                 ProactiveReflection.preset_prompt(group, "2h", @now)

        FakeSalixClient.put_conversations(group, [
          %{
            "conversation_id" => "cnv1_active",
            "kind" => "user_chat",
            "status" => "active",
            "title" => "Active Router",
            "updated_at" => @now_ms
          }
        ])

        assert {:deliver, prompt} = ProactiveReflection.preset_prompt(group, "2h", @now)
        assert prompt =~ "cnv1_active"
      end)
    end
  end

  test "production stays disabled and staging seeds only the 2h preset" do
    env = %{
      "COMMA_ENVIRONMENT" => "prod",
      "COMMA_SUBSYSTEMS" => "alert_router",
      "COMMA_RELEASE_JOB" => nil,
      "ALERT_ROUTER_DATABASE_URL" => "ecto://unused:unused@localhost/unused",
      "CFT_PROACTIVE_REFLECTION_ENABLED" => nil
    }

    previous = Map.new(env, fn {key, _} -> {key, System.get_env(key)} end)
    on_exit(fn -> System.put_env(previous) end)
    System.put_env(env)

    read = fn ->
      Path.expand("../../../../config/runtime.exs", __DIR__)
      |> Config.Reader.read!(env: :prod, target: :host)
      |> get_in([:bridge_for_teams_core, ProactiveReflection.Worker])
    end

    project = insert_project!(insert_org!())
    group = project.salix_group_id
    worker = ProactiveReflection.Worker

    with_fakes(
      %{group => "agt_router"},
      %{group => [%{"kind" => "user_chat", "updated_at" => @now_ms}]},
      %{},
      fn ->
        prod_cfg = read.()
        refute prod_cfg[:enabled]
        SystemsRuntime.put_env(:bridge_for_teams_core, worker, prod_cfg)
        assert {:ok, %{checked: 0, started: 0}} = worker.tick(now: @now)
        assert FakeSalixClient.get_group_calls() == []
        assert FakeSalixClient.created_tasks() == []

        System.put_env("COMMA_ENVIRONMENT", "staging")
        staging_cfg = read.()
        assert staging_cfg[:enabled]
        SystemsRuntime.put_env(:bridge_for_teams_core, worker, staging_cfg)
        assert {:ok, %{started: 1}} = worker.tick(now: @now)

        assert [%{attrs: %{"client_request_id" => "cft-preset-loop-2h:" <> ^group}}] =
                 FakeSalixClient.created_tasks()

        System.put_env("CFT_PROACTIVE_REFLECTION_ENABLED", "false")
        refute read.()[:enabled]
      end
    )
  end
end
