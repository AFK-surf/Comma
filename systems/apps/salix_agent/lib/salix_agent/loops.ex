defmodule SalixAgent.Loops do
  @moduledoc """
  Background Loops: durable, Agent-owned eBPF programs that spinfoam runs on
  the node holding the Agent's lease (docs/salix/tasks-background-execution.md,
  "Background loops").

  This module owns the domain rules over `SalixStore.Loops` rows:

    * quotas (`max_active_per_agent/0`, `max_active_per_group/0`);
    * the closed capability allowlist every Loop may call (`SalixAgent.Loops.Capabilities`);
    * the incarnation fence: every load bumps `incarnation`, and a host call
      whose object does not carry the current incarnation is refused;
    * the notification budget (`admit_notification/2`), a fixed window per
      Loop that turns a chatty Loop into `paused(budget)` instead of a
      round storm;
    * the read budget (`admit_im_read/2`), the same kind of window over the
      conversation and provider message reads a Loop makes, so a program
      that polls in a tight loop pauses instead of spending its tenant's
      provider quota;
    * the restart budget (`record_failure/3`), which reloads a faulted Loop
      from its checkpoint a bounded number of times before marking it
      `failed`;
    * archive pause and unarchive resume, mirroring Schedules;
    * a pause that waits for a device (`pause_until_device/3`), ended by the
      device connecting (`device_connected/1`).

  Programs come from exactly one place: spinfoam's embedded compiler
  (`build/4`). The source is the Agent's own or a bundled program a product
  compiles through the same call (`CommaWeb.ProactiveWatch` builds
  `proactive/scripts/watch.c`); nothing loads a prebuilt ELF. The compiled ELF is stored
  once, as a file in the Agent's workspace (VFS); the durable Loop row
  records only that path and the file's SHA-256, and every load reads the
  file back and verifies the hash (`artifact/1`).

  Placement, loading and unloading are `SalixAgent.Loops.Reconciler`'s;
  the spinfoam process is `SalixAgent.Loops.Host`'s. This module never
  talks to the child process directly except through those two.

  ## Trigger, limits and runs

  A Loop may declare its trigger (`every_minutes`, `cron` with an IANA
  `timezone`, or an `events` label) and its limits (`max_runs`, `ends_at`,
  `stop_condition`). The row is the only record of them and of the Loop's
  runs: a run is one `agent.notify` wake newly delivered (`record_run/3`),
  counted in `run_count`. The runtime ends the Loop itself (`ended`, with
  `ended_reason`) at `max_runs`, and at `ends_at` when a wake, `loop.next_run`,
  a load or the Reconciler's sweep finds it past. The program asks for its
  next timed run with `loop.next_run` (`next_run/3`), which computes it from
  the declared trigger and records it as `next_run_at`; there is no
  server-side timer.

  ## Task Loops

  A Worker holds one Session per Task, so a Loop that a Worker creates while
  it works a Task belongs to that Task (`task_conversation_id`, in the
  Loop's own Group, never changed). A Task has at most one Loop: the row
  (id, trigger, limits, runs, checkpoint) is the Task's, and `loop.create`
  in the Task again replaces its program and restarts it (`create/2`).
  Tool calls from that Task's rounds manage only that Loop; every other
  round manages only the Agent's Loops that belong to no Task (`scope/1`).

  A Loop Task is a Loop that a Task requested: `request_task_loop/1` writes
  it `pending` with its trigger and limits before the Task exists, and the
  Task's Worker binds its program with `loop.create`. The Task shows the
  Loop; the Loop never follows the Task's status. The Task layer ends a
  Task's Loops (`end_task_loops/3`), deletes them (`delete_task_loops/2`)
  and reads them (`task_loops/2`). A Loop that ends on its own tells its
  Task once (`SalixAgent.Loops.TaskOwner`), retried by the Reconciler until
  the Task takes it (`task_settle_pending`).
  """

  require Logger

  alias SalixAgent.Control
  alias SalixAgent.{AgentWorkspace, EnvDispatch, FileBackend}
  alias SalixAgent.Loops.{Capabilities, Host, Reconciler, TaskOwner, WebhookCompactor}
  alias SalixAgent.Spinfoam.Build
  alias SalixStore.Ids
  alias SalixStore.Loops, as: Store

  @default_max_active_per_agent 20
  @default_max_active_per_group 100
  @max_config_bytes 16 * 1024
  @max_checkpoint_bytes 16 * 1024
  @max_name_chars 80
  @max_elf_bytes 64 * 1024
  @store_retry_delays_ms [100, 300, 1_000]

  # Notification budget: a fixed window of `@notify_window_ms` admits at most
  # `@notify_window_limit` wakes; a Loop that keeps hitting the limit for
  # `@notify_limited_pause_ms` is paused with reason `budget`.
  @notify_window_ms :timer.minutes(10)
  @notify_window_limit 6
  @notify_limited_pause_ms :timer.hours(1)

  # Read budget: at most `@im_read_window_limit` conversation and provider
  # message reads (`im_api.*`) per `@im_read_window_ms`, so one Loop makes at
  # most 1,200 such reads an hour, and a Group's Loops at most that times
  # their quota (`max_active_per_group/0`). That covers a sweep of a few dozen
  # threads with paging every window. A Loop that exhausts every window for
  # `@im_read_limited_pause_ms` is paused with reason `budget`. The window
  # lives in the row's `ifc` map (`"im_read"`), next to the creator: no column.
  @im_read_window_ms :timer.minutes(15)
  @im_read_window_limit 300
  @im_read_limited_pause_ms :timer.hours(1)

  # Restart budget: at most `@restart_limit` automatic reloads per
  # `@restart_window_ms` after a guest fault, then `failed`.
  @restart_window_ms :timer.hours(1)
  @restart_limit 3

  @type ctx :: %{required(:agent_id) => String.t(), optional(atom()) => term()}

  @typedoc """
  Whose Loops a call may manage: an Agent id manages every Loop of the
  Agent; a `scope/1` result manages only the Loops of its Task (`task`), or
  only the Agent's Loops that belong to no Task (`task: nil`).
  """
  @type owner ::
          String.t()
          | %{agent_id: String.t(), task: String.t() | nil, session_id: String.t() | nil}

  @max_fact_tasks 50

  # ---- limits ---------------------------------------------------------------

  def max_active_per_agent,
    do:
      SystemsRuntime.get_env(
        :salix_agent,
        :loops_max_active_per_agent,
        @default_max_active_per_agent
      )

  def max_active_per_group,
    do:
      SystemsRuntime.get_env(
        :salix_agent,
        :loops_max_active_per_group,
        @default_max_active_per_group
      )

  def max_config_bytes, do: @max_config_bytes
  def max_checkpoint_bytes, do: @max_checkpoint_bytes
  def notify_window_limit, do: @notify_window_limit
  def notify_window_ms, do: @notify_window_ms
  def im_read_window_limit, do: @im_read_window_limit
  def im_read_window_ms, do: @im_read_window_ms
  def restart_limit, do: @restart_limit

  # ---- build ----------------------------------------------------------------

  @doc """
  Compile agent-authored C through spinfoam's embedded compiler on this
  node and stage the resulting ELF as the workspace file `path`.

  Returns the terminal build report and, on success, the `vfs_write` event
  that lands the file: the caller's round commits it like any other file
  write, with the round's own audience label. The compile itself is
  `SalixAgent.Spinfoam.Build`, shared with `script.run`; there is no other
  compile path.
  """
  @spec build(ctx(), %{String.t() => String.t()}, String.t(), String.t()) ::
          {:ok, map(), map() | nil} | {:error, term()}
  def build(ctx, files, entry, path)
      when is_map(ctx) and is_map(files) and is_binary(entry) and is_binary(path) do
    with :ok <- valid_artifact_path(path) do
      case Build.compile(files, entry) do
        {:ok, report} -> finish_build(ctx, report, path)
        {:error, {:build_failed, failure}} -> failed_build(failure)
        {:error, _} = error -> error
      end
    end
  end

  defp finish_build(ctx, %{elf: elf} = report, path) do
    with {:ok, event} <-
           FileBackend.prepare_write(ctx, path, elf) do
      emit("loop_build", "ok")

      {:ok,
       %{
         "state" => "succeeded",
         "path" => path,
         "artifact_sha256" => sha256_hex(elf),
         "elf_bytes" => byte_size(elf),
         "diagnostics" => report.diagnostics,
         "diagnostics_truncated" => report.diagnostics_truncated,
         "sdk_version" => report.sdk_version
       }, event}
    end
  end

  # A failed build is a bounded report with the compiler's diagnostics, not
  # an error: the agent reads it and fixes its program.
  defp failed_build(failure) do
    emit("loop_build", "error")

    {:ok,
     %{
       "state" => failure.state,
       "error" => failure.error,
       "kind" => failure.kind,
       "diagnostics" => failure.diagnostics,
       "diagnostics_truncated" => failure.diagnostics_truncated
     }, nil}
  end

  # The ELF is an ordinary workspace file: any writable path the Agent can
  # see, never a runtime, skill or mount path.
  defp valid_artifact_path(path) do
    cond do
      not String.starts_with?(path, "/") -> {:error, {:invalid, "path"}}
      byte_size(path) > 512 -> {:error, {:invalid, "path"}}
      not FileBackend.normal_path?(path) -> {:error, {:invalid, "path"}}
      true -> :ok
    end
  end

  # ---- create / list / get / pause / resume / delete ------------------------

  @doc """
  Create a Loop from a built artifact and start it on this node.

  `attrs` keys: `path` (required: the workspace file `build/4` wrote),
  `name`, `config` (JSON object <= 16 KiB), and an optional trigger for
  `loop.next_run`: `every_minutes`, or `cron` with `timezone` (an IANA name;
  without one, the timezone of the request the round serves, else UTC).
  The row records the path and the file's SHA-256; the bytes stay in the
  workspace. There is no per-Loop capability list: the program may call the
  whole Loop allowlist (`SalixAgent.Loops.Capabilities`) under its
  creator's authority.

  A Worker round that works a Task binds the Loop to that Task
  (`round_task/1`). A Task has one Loop: the row (id, trigger, limits, run
  count, checkpoint) belongs to the Task, and its program is replaceable.
  When the Task requested its Loop, the program binds to that `pending`
  row, which keeps the requested trigger and limits. When the Task's Loop
  already has a program (`active`, `paused` for any reason except `archive`,
  `user`, or `admin`, or `failed`), `create` replaces it (`replace/2`) and
  restarts the Loop at a new incarnation. A trigger argument is refused in both
  cases (`{:invalid, "trigger"}`: the Loop keeps its trigger); an `ended` Loop
  is refused with `{:error, {:not_active, "ended"}}`, one paused by archive
  with `{:error, :agent_archived}`, and one paused by a person with
  `{:error, :user_paused}`. Outside a Task every call makes a new Loop.
  """
  @spec create(ctx(), map()) :: {:ok, map()} | {:error, term()}
  def create(%{agent_id: agent_id} = ctx, attrs) when is_map(attrs) do
    now = now_ms()

    with {:ok, agent} <- Control.get(agent_id),
         {:ok, session_id} <- require_session_id(ctx),
         {:ok, path} <- required_text(attrs, "path"),
         :ok <- valid_artifact_path(path),
         {:ok, elf} <- read_artifact(ctx, path),
         {:ok, name} <- optional_name(attrs["name"]),
         {:ok, config} <- validate_config(attrs["config"]),
         {:ok, read_only} <- optional_read_only(Map.get(attrs, "read_only", attrs[:read_only])),
         {:ok, trigger} <- trigger(attrs, ctx),
         {:ok, task} <- round_task(ctx),
         {:ok, existing} <- task_loop(agent, task),
         {:ok, target_widget_id} <-
           resolve_create_widget_target(
             Map.get(attrs, "target_widget_id", attrs[:target_widget_id]),
             existing,
             task,
             ctx,
             agent["group_id"]
           ),
         ownership_stamp = widget_ownership_stamp(target_widget_id, agent["group_id"]),
         supports_widget_refresh? =
           elf_supports_widget_refresh?(elf) and
             Map.get(config, "supports_widget_refresh") != false,
         config = Map.put(config, "supports_widget_refresh", supports_widget_refresh?),
         {:ok, config} <- apply_widget_ownership(config, ownership_stamp) do
      program = %{
        "session_id" => session_id,
        "name" => name,
        "elf_sha256" => sha256_hex(elf),
        "elf_path" => path,
        "config" => config,
        # The person this Loop acts for, recorded at creation because at run
        # time there is no activation to ask. Verified personal-Workspace owner
        # 1:1 DM turns stamp `"comma_user|<owner_uid>"` via
        # `verified_personal_owner_principal/1`; group chats, stranger DMs, and
        # Team/CFT turns return `nil` there and fall through to
        # `Principal.creator/1` and then `verified_sole_owner_principal/1` (for
        # verified sole-owner Router turns such as owner-requested `agent_task`
        # reports or mixed batches). Unverified, `proactive_handoff`, or
        # external-origin turns keep `nil` and grant no authority. The column
        # keeps its stored name.
        "ifc" =>
          %{}
          |> put_present(
            "creator",
            SalixAgent.Tools.PersonalIMSend.verified_personal_owner_principal(ctx) ||
              SalixAgent.Principal.creator(ctx) ||
              SalixAgent.Tools.PersonalIMSend.verified_sole_owner_principal(ctx)
          )
          # The chat it was asked in, for the CFT dashboard (`SalixAgent.OriginChat`).
          |> put_present("origin_chat", SalixAgent.OriginChat.from_ctx(ctx))
          |> then(&if(read_only, do: Map.put(&1, "read_only", true), else: &1))
      }

      # A replacement keeps the name and config the call leaves out.
      replacement =
        program
        |> then(&if(is_nil(attrs["name"]), do: Map.delete(&1, "name"), else: &1))
        |> then(&if(is_nil(attrs["config"]), do: Map.delete(&1, "config"), else: &1))

      expected_owner_widget_id =
        if is_map(existing) and is_map(existing["config"]) do
          case existing["config"]["owned_by_widget_id"] do
            id when is_binary(id) and id != "" -> id
            _ -> nil
          end
        else
          nil
        end

      {owner_for_admit, precheck, mutation} =
        case existing do
          %{} = row ->
            {row, task_program(row, agent_id, trigger),
             {:update, row["id"],
              &put_task_program(
                &1,
                agent_id,
                trigger,
                program,
                replacement,
                ownership_stamp,
                supports_widget_refresh?,
                expected_owner_widget_id,
                now
              )}}

          nil ->
            record =
              Map.merge(program, %{
                "id" => Ids.new_loop_id(),
                "tenant_id" => agent["tenant_id"],
                "group_id" => agent["group_id"],
                "agent_id" => agent_id,
                "task_conversation_id" => task,
                "trigger" => trigger,
                "status" => "active",
                "started_at" => now,
                "created_at" => now,
                "updated_at" => now
              })

            {agent, :ok, {:create, record}}
        end

      worker_role? = Map.get(ctx, :role) == "worker" or Map.get(ctx, "role") == "worker"
      allow_replace_owned = not worker_role? and is_nil(existing)

      result =
        with :ok <- precheck do
          if is_binary(target_widget_id) do
            SalixStore.HomeWidgets.bind_or_restart_loop(
              agent["group_id"],
              target_widget_id,
              fn ->
                Store.admit_active_in_tx(
                  owner_for_admit["agent_id"],
                  owner_for_admit["group_id"],
                  {max_active_per_agent(), max_active_per_group()},
                  mutation
                )
              end,
              task_conversation_id: task,
              allow_replace_owned: allow_replace_owned,
              now: now
            )
          else
            with {:ok, created} <- admit(owner_for_admit, mutation) do
              {:ok, %{loop: created, ended_old_loop: nil}}
            end
          end
        end

      case result do
        {:ok, %{loop: created, ended_old_loop: ended_old_loop}} ->
          settle_replaced_loop(ended_old_loop)

          # A replaced program may still run here: its object goes the way
          # a pause retires one before the new incarnation loads. The
          # incarnation bump already fences its host calls and late notices.
          if match?(%{"status" => status} when status != "pending", existing),
            do: Reconciler.release_loop(agent_id, created["id"])

          Reconciler.adopt(agent_id)
          {:ok, public(created)}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc "Bind the built-in reflection program only while the requested Loop is pending."
  def install_preset_task_loop(group, task, cadence, name, opts \\ [])

  def install_preset_task_loop(group, task, cadence, name, opts) when cadence == "2h" do
    detailed? = Keyword.get(opts, :detailed, false)

    with {:ok, [%{"status" => "pending"} = row]} <- Store.list_by_tasks(group, [task]),
         :ok <- preset_capacity(row),
         {:ok, session} <- TaskOwner.worker_session(row),
         ctx = %{
           agent_id: row["agent_id"],
           group_id: group,
           tenant_id: row["tenant_id"],
           session_id: session
         },
         path = "/loops/cft-preset-reflection-#{cadence}.elf",
         {:ok, %{"state" => "succeeded"} = report, event} <-
           build(ctx, %{"main.c" => SalixAgent.Loops.Reflection.program()}, "main.c", path),
         {:ok, committed} <-
           SalixAgent.AgentActor.commit_workspace_operation(
             ctx.agent_id,
             "reflection:" <> row["id"],
             report,
             [event],
             billing_context: %{},
             actor_type: "system"
           ),
         program = %{
           "session_id" => session,
           "name" => name,
           "elf_path" => path,
           "elf_sha256" => committed["artifact_sha256"],
           "config" => %{"preset" => true, "cadence" => cadence},
           "ifc" => %{"creator" => SalixAgent.Principal.encode!(:system), "read_only" => true}
         },
         {:ok, _} <-
           admit(
             row,
             {:update, row["id"],
              fn
                %{"status" => "pending"} = current ->
                  if Store.live_preset_exists?(group, cadence, current["id"]) do
                    {:error, :preset_already_exists}
                  else
                    put_task_program(
                      current,
                      ctx.agent_id,
                      nil,
                      program,
                      %{},
                      nil,
                      false,
                      nil,
                      now_ms()
                    )
                  end

                _ ->
                  {:error, :already_bound}
              end}
           ) do
      wake_owner(ctx.agent_id)
      {:ok, :installed}
    else
      {:ok, [%{"status" => status}]} when status in ["active", "paused", "failed"] ->
        if detailed?, do: {:ok, :already_active}, else: {:ok, :unchanged}

      {:ok, [%{"status" => "ended"}]} ->
        if detailed?, do: {:error, :loop_ended}, else: {:ok, :unchanged}

      {:ok, []} ->
        if detailed?, do: {:error, :task_loop_missing}, else: {:ok, :unchanged}

      {:ok, rows} when is_list(rows) ->
        {:ok, :unchanged}

      {:error, :already_bound} ->
        if detailed?, do: {:ok, :already_active}, else: {:ok, :unchanged}

      {:error, :preset_already_exists} ->
        {:error, :preset_already_exists}

      {:ok, _, _} ->
        {:error, :build_failed}

      error ->
        error
    end
  end

  def install_preset_task_loop(_group, _task, cadence, _name, _opts),
    do: {:error, {:unsupported_cadence, cadence}}

  # Admission checks again under the Group lock after compilation.
  defp preset_capacity(row) do
    with {:ok, {agent, group}} <- Store.active_counts(row["agent_id"], row["group_id"]) do
      if agent >= max_active_per_agent() or group >= max_active_per_group() do
        require Logger
        Logger.warning("preset reflection install deferred reason=quota")
        {:error, :quota}
      else
        :ok
      end
    end
  end

  # The round's Task's Loop, or nil. A Task has one Loop (the Store's unique
  # Task index).
  defp task_loop(_agent, nil), do: {:ok, nil}

  defp task_loop(agent, task) do
    with {:ok, rows} <- store().list_by_tasks(agent["group_id"], [task]) do
      {:ok, List.first(rows)}
    end
  end

  # Whether a program may go onto the Task's Loop `row`: bound to a pending
  # request, or replacing the program of a Loop that has one. Checked before
  # the quota and again under the row's lock.
  defp task_program(%{"agent_id" => agent_id} = row, agent_id, trigger) do
    cond do
      row["status"] == "ended" ->
        {:error, {:not_active, "ended"}}

      row["status"] == "paused" and row["paused_by"] == "archive" ->
        {:error, :agent_archived}

      row["status"] == "paused" and row["paused_by"] == "widget_archived" ->
        {:error, :widget_archived}

      row["status"] == "paused" and row["paused_by"] in ["user", "admin"] ->
        {:error, :user_paused}

      not is_nil(trigger) ->
        {:error, {:invalid, "trigger"}}

      true ->
        :ok
    end
  end

  defp task_program(_row, _agent_id, _trigger), do: {:error, :not_found}

  defp put_task_program(
         current,
         agent_id,
         trigger,
         program,
         replacement,
         ownership_stamp,
         supports_widget_refresh?,
         expected_owner_widget_id,
         now
       ) do
    case {task_program(current, agent_id, trigger), current["status"]} do
      {:ok, "pending"} ->
        with :ok <-
               verify_expected_widget_ownership(
                 current,
                 expected_owner_widget_id,
                 ownership_stamp
               ),
             {:ok, merged_changes} <-
               merge_task_program_ownership(
                 current,
                 preserve_read_only(current, program),
                 ownership_stamp,
                 supports_widget_refresh?
               ) do
          {:ok,
           current
           |> Map.merge(merged_changes)
           |> Map.merge(%{"status" => "active", "started_at" => now, "updated_at" => now})}
        end

      {:ok, _has_program} ->
        with :ok <-
               verify_expected_widget_ownership(
                 current,
                 expected_owner_widget_id,
                 ownership_stamp
               ),
             {:ok, merged_changes} <-
               merge_task_program_ownership(
                 current,
                 preserve_read_only(current, replacement),
                 ownership_stamp,
                 supports_widget_refresh?
               ) do
          replace(current, merged_changes)
        end

      {{:error, _} = error, _status} ->
        error
    end
  end

  defp verify_expected_widget_ownership(current, expected_owner_widget_id, ownership_stamp) do
    current_owner =
      case current["config"] do
        %{"owned_by_widget_id" => id} when is_binary(id) and id != "" -> id
        _ -> nil
      end

    stamp_owner =
      case ownership_stamp do
        %{"owned_by_widget_id" => id} when is_binary(id) and id != "" -> id
        _ -> nil
      end

    cond do
      is_binary(expected_owner_widget_id) and current_owner != expected_owner_widget_id ->
        {:error, :stale_widget_ownership}

      is_binary(stamp_owner) and is_binary(current_owner) and current_owner != stamp_owner ->
        {:error, :stale_widget_ownership}

      true ->
        :ok
    end
  end

  defp merge_task_program_ownership(current, changes, ownership_stamp, supports_widget_refresh?) do
    current_cfg = if is_map(current["config"]), do: current["config"], else: %{}
    has_new_cfg? = Map.has_key?(changes, "config")
    base_cfg = if has_new_cfg?, do: changes["config"], else: current_cfg
    base_cfg = Map.put(base_cfg, "supports_widget_refresh", supports_widget_refresh?)

    cond do
      is_map(ownership_stamp) ->
        with {:ok, merged} <- apply_widget_ownership(base_cfg, ownership_stamp) do
          {:ok, Map.put(changes, "config", merged)}
        end

      has_new_cfg? ->
        preserved = Map.take(current_cfg, ["owned_by_widget_id", "owned_by_workspace_id"])

        if map_size(preserved) > 0 do
          with {:ok, merged} <- apply_widget_ownership(base_cfg, preserved) do
            {:ok, Map.put(changes, "config", merged)}
          end
        else
          {:ok, Map.put(changes, "config", base_cfg)}
        end

      true ->
        {:ok, Map.put(changes, "config", base_cfg)}
    end
  end

  defp elf_supports_widget_refresh?(elf) when is_binary(elf) do
    :binary.match(elf, "home_widget.refresh") != :nomatch and
      :binary.match(elf, "home.widget.refresh") != :nomatch
  end

  defp preserve_read_only(current, changes) do
    if read_only?(current),
      do: Map.put(changes, "ifc", Map.put(changes["ifc"] || %{}, "read_only", true)),
      else: changes
  end

  # A new program for the Task's Loop. The row keeps its id, trigger,
  # limits, runs and checkpoint; the program, its Session and authority are
  # the new call's. The Loop runs again at a new incarnation, with the
  # previous program's outcome and restart budget cleared.
  defp replace(current, replacement) do
    activate(
      current,
      :ok,
      Map.merge(replacement, %{
        "failure" => nil,
        "exit_code" => nil,
        "restart_count" => 0,
        "restart_window_start_ms" => nil
      })
    )
  end

  @doc """
  The Loops a tool call manages (`t:owner/0`): a Worker round that works a
  Task manages only that Task's Loop, every other round only the Agent's
  Loops that belong to no Task. A Loop that the Task's own Session created
  before Loops recorded their Task belongs to no Task, yet stays with the
  rounds of that Session: a Worker Session serves one Task.
  """
  @spec scope(ctx()) :: {:ok, owner()} | {:error, term()}
  def scope(%{agent_id: agent_id} = ctx) do
    with {:ok, task} <- round_task(ctx) do
      {:ok,
       %{
         agent_id: agent_id,
         task: task,
         session_id: Map.get(ctx, :session_id) || Map.get(ctx, :task_worker_session_id)
       }}
    end
  end

  @doc """
  The Task the round of `ctx` works, or nil. A Worker holds one Session per
  Task (`SalixIM.AgentDeliveryPayload`), so a Worker round works the Task
  that Session serves. The round names it through a source Message of that
  Task Conversation, or through the Task-bound Loop whose wake started the
  round; failing both, a Task-bound Loop that this Session already runs
  names it. Router and other rounds work no Task: their Session is not a
  Task's.
  """
  @spec round_task(ctx()) :: {:ok, String.t() | nil} | {:error, term()}
  def round_task(%{agent_id: _} = ctx) do
    with true <- Map.get(ctx, :role) == "worker",
         {:ok, nil} <- origin_task(ctx),
         {:ok, nil} <- station_task(ctx) do
      session_task(ctx)
    else
      false -> {:ok, nil}
      result -> result
    end
  end

  defp station_task(%{task_conversation_id: id}) when is_binary(id) and id != "",
    do: {:ok, id}

  defp station_task(_ctx), do: {:ok, nil}

  defp origin_task(ctx) do
    [SalixStore.ActingPerson.origin(ctx) | List.wrap(Map.get(ctx, :trusted_origins))]
    |> Enum.filter(&is_map/1)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, nil}, fn origin, acc ->
      case origin_task(origin, ctx.agent_id) do
        {:ok, nil} -> {:cont, acc}
        result -> {:halt, result}
      end
    end)
  end

  defp origin_task(
         %{
           "provider" => provider,
           "conversation_kind" => "agent_task",
           "conversation_id" => id
         },
         _agent_id
       )
       when provider in ["internal", "loop"] and is_binary(id) and id != "",
       do: {:ok, id}

  defp origin_task(%{"provider" => "loop", "loop_id" => loop_id}, agent_id)
       when is_binary(loop_id) do
    case Store.get_agent_owned(loop_id, agent_id) do
      {:ok, row} -> {:ok, row["task_conversation_id"]}
      {:error, :not_found} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  defp origin_task(_origin, _agent_id), do: {:ok, nil}

  defp session_task(%{agent_id: agent_id} = ctx) do
    case Map.get(ctx, :session_id) do
      session_id when is_binary(session_id) -> Store.session_task(agent_id, session_id)
      _ -> {:ok, nil}
    end
  end

  @spec list(owner()) :: {:ok, [map()]} | {:error, term()}
  def list(owner) do
    with {:ok, records} <- list_records(owner), do: {:ok, Enum.map(records, &public/1)}
  end

  defp list_records(owner) do
    with {:ok, records} <- Store.list_by_agent(owner_agent(owner)),
         do: {:ok, Enum.filter(records, &in_scope?(&1, owner))}
  end

  @doc """
  All Loops of one Swarm, for its admin dashboard: the Loops owned by any
  of `agent_ids` or held by `group_id` (Task Loops, the Agents' own Loops
  and proactive watches alike), via the owner indexes with no artificial
  truncation cap so callers can page through every Loop.

  Each view carries the Loop's identity, Task, trigger, limits, runs and
  lifecycle, plus `kind` (`task`, `proactive` or `agent`), `creator` (the
  encoded principal it acts for, or nil), `created_by`
  (`%{"kind" => "person" | "agent" | "system", ...}`, or nil when the row
  names nobody) and `origin_chat` (`SalixAgent.OriginChat`, or nil). Live
  Loops come first, then ended ones. No program config, checkpoint or
  secret leaves Salix.
  """
  @spec list_for_owners(
          [String.t()],
          String.t() | nil,
          pos_integer() | keyword() | nil
        ) :: {:ok, [map()]} | {:error, term()}
  def list_for_owners(agent_ids, group_id, limit_or_opts \\ nil)
      when is_list(agent_ids) and (is_binary(group_id) or is_nil(group_id)) and
             (is_nil(limit_or_opts) or is_list(limit_or_opts) or
                (is_integer(limit_or_opts) and limit_or_opts > 0 and limit_or_opts <= 500)) do
    with {:ok, rows} <- Store.list_for_owners(agent_ids, group_id, limit_or_opts),
         do: {:ok, Enum.map(rows, &owner_view/1)}
  end

  defp owner_view(row) do
    kind =
      cond do
        is_binary(row["task_conversation_id"]) -> "task"
        row["proactive"] == true -> "proactive"
        true -> "agent"
      end

    row
    |> Map.drop(["proactive"])
    |> Map.merge(%{
      "loop_id" => row["id"],
      "kind" => kind,
      "run_count" => row["run_count"] || 0,
      "created_by" => created_by(row["creator"])
    })
    |> Map.delete("id")
  end

  defp created_by(encoded) when is_binary(encoded) do
    case SalixAgent.Principal.decode(encoded) do
      {:ok, principal} ->
        case SalixAgent.Principal.key(principal) do
          {:agent, id} -> %{"kind" => "agent", "agent_id" => id}
          :system -> %{"kind" => "system"}
          _person -> %{"kind" => "person"}
        end

      :error ->
        nil
    end
  end

  defp created_by(_encoded), do: nil

  @doc """
  End the Loop `loop_id` of `owner` by hand: the Loop ends with reason
  `cancelled`, keeps its row and runs no more. A Loop Task hears of the end
  and is cancelled with it (`TaskOwner`). An ended Loop stays ended.
  """
  @spec end_owned(owner(), String.t()) :: {:ok, map()} | {:error, term()}
  def end_owned(owner, loop_id) when is_binary(loop_id) do
    with {:ok, _current} <- owned(loop_id, owner),
         {:ok, record} <- end_loop(loop_id, "cancelled"),
         do: {:ok, public(record)}
  end

  @doc """
  The person a Loop acts for, encoded (`SalixAgent.Principal`), from its row
  or loop ref, or `nil` when nobody asked for it. The row stores it in its
  `ifc` column.
  """
  @spec creator(map()) :: String.t() | nil
  def creator(%{creator: creator}), do: creator
  def creator(%{"creator" => creator}), do: creator

  def creator(%{} = record) do
    case record["ifc"] || record[:ifc] do
      %{"creator" => creator} when is_binary(creator) -> creator
      _none -> nil
    end
  end

  def creator(_record), do: nil

  @doc "Whether the Loop row or ref is restricted to read-only capabilities."
  @spec read_only?(map() | nil) :: boolean()
  def read_only?(%{read_only: true}), do: true
  def read_only?(%{"read_only" => true}), do: true
  def read_only?(%{"ifc" => %{"read_only" => true}}), do: true
  def read_only?(_record), do: false

  @spec get(owner(), String.t()) :: {:ok, map()} | {:error, term()}
  def get(owner, loop_id) when is_binary(loop_id) do
    with {:ok, record} <- owned(loop_id, owner),
         do: {:ok, record |> public() |> Map.merge(runtime_view(record))}
  end

  @spec pause(owner(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def pause(owner, loop_id, paused_by \\ "user") do
    with {:ok, _current} <- owned(loop_id, owner),
         {:ok, record} <-
           Store.update(loop_id, fn row ->
             cond do
               row["status"] in ["pending", "ended"] ->
                 {:error, {:not_active, row["status"]}}

               row["paused_by"] == "archive" ->
                 {:ok, row}

               row["status"] == "paused" and row["paused_by"] == "widget_archived" and
                   paused_by != "archive" ->
                 {:error, :widget_archived}

               row["status"] == "paused" and row["paused_by"] in ["user", "admin"] and
                   paused_by not in ["user", "admin", "archive"] ->
                 {:error, :user_paused}

               row["status"] == "paused" and row["paused_by"] == "admin" and paused_by == "user" ->
                 {:ok, row}

               true ->
                 {:ok,
                  Map.merge(row, %{
                    "status" => "paused",
                    "paused_by" => paused_by,
                    "updated_at" => now_ms()
                  })}
             end
           end) do
      Reconciler.release_loop(record["agent_id"], loop_id)
      {:ok, public(record)}
    end
  end

  @doc """
  Pause a Loop until `device_id` connects (`device_connected/1`). The device's
  status is read after the row commits: a device that connected earlier found
  no waiting Loop, so the Loop resumes here instead.
  """
  @spec pause_until_device(owner(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def pause_until_device(owner, loop_id, device_id) do
    paused_by = device_wait(device_id)

    with {:ok, %{"agent_id" => agent_id} = current} <- owned(loop_id, owner),
         :ok <-
           if(current["status"] == "paused" and current["paused_by"] == "widget_archived",
             do: {:error, :widget_archived},
             else: :ok
           ),
         {:ok, _device} <- EnvDispatch.get_device(agent_id, device_id),
         {:ok, _paused} <- pause(owner, loop_id, paused_by) do
      case EnvDispatch.get_device(agent_id, device_id) do
        {:ok, %{"status" => "connected"}} ->
          if resume_waiting(current, paused_by), do: Reconciler.adopt(agent_id)

        _ ->
          :ok
      end

      get(owner, loop_id)
    end
  end

  @doc "The `SalixEnv` device-connect observer: resume the Loops waiting for this device."
  def device_connected(%{"group_id" => group_id, "device_id" => device_id})
      when is_binary(group_id) and is_binary(device_id) do
    resume_device_waits(group_id, device_wait(device_id), "")
  end

  def device_connected(_device), do: :ok

  defp resume_device_waits(group_id, paused_by, after_id) do
    page = SystemsRuntime.get_env(:salix_agent, :loops_device_wait_page, 100)

    case Store.list_paused_by(group_id, paused_by, after_id, page) do
      {:ok, records} ->
        records
        |> Enum.filter(&resume_waiting(&1, paused_by))
        |> Enum.uniq_by(& &1["agent_id"])
        |> Enum.each(&Reconciler.adopt(&1["agent_id"]))

        if length(records) == page,
          do: resume_device_waits(group_id, paused_by, List.last(records)["id"]),
          else: :ok

      {:error, _reason} ->
        :ok
    end
  end

  # The people told it would continue on its own hear when the quota stops it.
  defp resume_waiting(record, paused_by) do
    readmit(record, paused_by)
    |> tap(fn
      false ->
        with {:ok, %{"paused_by" => "quota"} = current} <- Store.get(record["id"]) do
          notify_lifecycle(
            current,
            "device-quota:#{current["incarnation"]}",
            "paused: the active Loop quota is full"
          )
        end

      true ->
        :ok
    end)
  end

  defp device_wait(device_id), do: "device:" <> device_id

  # Resume bumps the incarnation itself: a late notice from the object the
  # pause or fault retired can then never match the resumed row, even before
  # adoption records the next load.
  @spec resume(owner(), String.t()) :: {:ok, map()} | {:error, term()}
  def resume(owner, loop_id) do
    with {:ok, current} <- owned(loop_id, owner),
         :ok <- resumable(current),
         {:ok, record} <-
           admit(current, {:update, loop_id, &resume_record/1}) do
      wake_owner(current["agent_id"])
      {:ok, public(record)}
    end
  end

  defp resume_record(current) do
    with :ok <- resumable(current) do
      activate(current, :ok, %{"failure" => nil})
    end
  end

  @doc """
  Update the timed trigger (`every_minutes` 5..1440 or 5-field `cron` + IANA `timezone`)
  of an existing timed Loop.

  Re-checks ownership, timed trigger, and lifecycle under the row lock. For an
  active Loop, computes the next strictly future run window from
  `max(now, last_run_at || 0)`, bumps `incarnation`, releases any local object,
  and wakes the owner node so the new schedule takes effect immediately without
  firing at the old time or catching up stale windows. Consistent with
  `replace/2` and `resume/2`, bumping `incarnation` fences subsequent
  host calls (`next_run`, `admit_notification`, `record_run`) from the retired
  guest; any notification already admitted before commit follows the existing
  best-effort boundary without an out-of-band reservation ledger. For a
  paused/failed Loop, stores the new trigger, clears `next_run_at`, and marks
  `ifc["reschedule_on_resume"] = true` so any activation path (`resume/2`,
  `readmit/2`, or direct `activate_record` followed by `next_run/3`) schedules
  cleanly from the activation time.
  """
  @spec update_trigger(owner(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def update_trigger(owner, loop_id, attrs) when is_binary(loop_id) and is_map(attrs) do
    with {:ok, new_trigger} <- require_timed_trigger(attrs),
         {:ok, _current} <- owned(loop_id, owner),
         {:ok, record} <-
           Store.update(loop_id, fn current ->
             apply_trigger_update(current, owner, new_trigger)
           end) do
      if record["status"] == "active" do
        Reconciler.release_loop(record["agent_id"], loop_id)
        wake_owner(record["agent_id"])
      end

      {:ok, Map.put(public(record), "previous_trigger", record["previous_trigger"])}
    end
  end

  defp require_timed_trigger(attrs) do
    with {:ok, %{} = valid} <- require_timed_trigger_shape(attrs),
         :ok <- validate_five_field_cron(valid),
         {:ok, _next} <- next_strictly_after(valid, now_ms()) do
      {:ok, valid}
    end
  end

  defp require_timed_trigger_shape(attrs) do
    case trigger(attrs, %{}) do
      {:ok, %{} = valid} -> {:ok, valid}
      {:ok, nil} -> {:error, {:invalid, "trigger"}}
      {:error, _} = error -> error
    end
  end

  defp validate_five_field_cron(%{"cron" => cron}) when is_binary(cron) do
    fields = String.split(cron)

    if length(fields) == 5 and
         Enum.all?(fields, &Regex.match?(~r/\A[0-9A-Za-z*,\/\-?#]+\z/, &1)),
       do: :ok,
       else: {:error, {:invalid, "cron"}}
  end

  defp validate_five_field_cron(_trigger), do: :ok

  defp apply_trigger_update(current, owner, new_trigger) do
    cond do
      current["agent_id"] != owner_agent(owner) or not in_scope?(current, owner) ->
        {:error, :not_found}

      current["status"] in ["pending", "ended"] ->
        {:error, {:not_active, current["status"]}}

      current["paused_by"] == "archive" ->
        {:error, :agent_archived}

      not timed?(current["trigger"]) ->
        {:error, :no_timed_trigger}

      current["status"] == "active" ->
        now = now_ms()
        anchor = max(now, current["last_run_at"] || 0)

        with {:ok, new_next} <- next_strictly_after(new_trigger, anchor) do
          ifc = Map.delete(current["ifc"] || %{}, "reschedule_on_resume")

          {:ok,
           Map.merge(current, %{
             "trigger" => new_trigger,
             "next_run_at" => new_next,
             "incarnation" => (current["incarnation"] || 0) + 1,
             "object_id" => nil,
             "ifc" => ifc,
             "updated_at" => now,
             "previous_trigger" => current["trigger"]
           })}
        end

      true ->
        ifc = Map.put(current["ifc"] || %{}, "reschedule_on_resume", true)

        {:ok,
         Map.merge(current, %{
           "trigger" => new_trigger,
           "next_run_at" => nil,
           "ifc" => ifc,
           "updated_at" => now_ms(),
           "previous_trigger" => current["trigger"]
         })}
    end
  end

  defp resumable(%{"status" => "active"}), do: {:error, :already_active}
  defp resumable(%{"status" => "paused", "paused_by" => "archive"}), do: {:error, :agent_archived}

  defp resumable(%{"status" => "paused", "paused_by" => "widget_archived"}),
    do: {:error, :widget_archived}

  defp resumable(%{"status" => status}) when status in ["pending", "ended"],
    do: {:error, {:not_active, status}}

  defp resumable(_), do: :ok

  # Every transition into `active` goes through `Store.admit_active/4`: the
  # count and the write commit under one Group lock, so create, resume and
  # unarchive cannot exceed the quota by interleaving.
  defp admit(%{"agent_id" => agent_id, "group_id" => group_id}, mutation) do
    Store.admit_active(
      agent_id,
      group_id,
      {max_active_per_agent(), max_active_per_group()},
      mutation
    )
  end

  defp schedules_mod, do: SystemsRuntime.fetch_env!(:salix_agent, :schedules_mod)

  @doc "The Loop row `loop_id` when `owner` manages it; any other row reads as missing."
  @spec fetch(owner(), String.t()) :: {:ok, map()} | {:error, term()}
  def fetch(owner, loop_id) when is_binary(loop_id), do: owned(loop_id, owner)

  defp owned(loop_id, owner) do
    with {:ok, record} <- Store.get_agent_owned(loop_id, owner_agent(owner)) do
      if in_scope?(record, owner), do: {:ok, record}, else: {:error, :not_found}
    end
  end

  defp owner_agent(agent_id) when is_binary(agent_id), do: agent_id
  defp owner_agent(%{agent_id: agent_id}), do: agent_id

  defp in_scope?(_record, agent_id) when is_binary(agent_id), do: true
  defp in_scope?(record, %{task: nil}), do: is_nil(record["task_conversation_id"])

  defp in_scope?(record, %{task: task, session_id: session_id}) do
    case record["task_conversation_id"] do
      nil -> record["session_id"] == session_id
      bound -> bound == task
    end
  end

  # The row is re-read under the lock; the caller's precondition is
  # re-checked there so a concurrent change cannot slip through. Retiring
  # the old incarnation keeps a late exit or fault notice of the previous
  # object from landing on the resumed Loop.
  # A Loop that runs again starts with fresh notification and read windows:
  # one paused for its budget would otherwise be paused again by its first
  # call.
  defp activate(current, :ok, extra) do
    now = now_ms()
    ifc = current["ifc"] || %{}

    with {:ok, merged_extra} <- maybe_reschedule_on_resume(current, ifc, now, extra) do
      activated = Store.activate_record(current, now, merged_extra)

      {:ok,
       Map.put(activated, "ifc", Map.delete(activated["ifc"] || %{}, "reschedule_on_resume"))}
    end
  end

  defp activate(_current, {:error, _} = error, _extra), do: error

  defp maybe_reschedule_on_resume(current, %{"reschedule_on_resume" => true}, now, extra) do
    if timed?(current["trigger"]) and not Map.has_key?(extra, "next_run_at") do
      anchor = max(now, current["last_run_at"] || 0)

      with {:ok, next} <- next_strictly_after(current["trigger"], anchor) do
        {:ok, Map.put(extra, "next_run_at", next)}
      end
    else
      {:ok, extra}
    end
  end

  defp maybe_reschedule_on_resume(_current, _ifc, _now, extra), do: {:ok, extra}

  @doc "Stop and delete one Loop with its acknowledgements."
  @spec delete(owner(), String.t()) :: :ok | {:error, term()}
  def delete(owner, loop_id) do
    with {:ok, record} <- owned(loop_id, owner), do: delete_record(record)
  end

  defp delete_record(record) do
    with :ok <- Store.delete_agent_owned(record["id"], record["agent_id"]) do
      Reconciler.release_loop(record["agent_id"], record["id"])
      :ok
    end
  end

  # ---- the Loops of a Task (the Task layer's port) ---------------------------

  @doc """
  Write the Loop that a Task requests, `pending` until its Worker binds a
  program (`create/2`). `attrs`: `tenant_id`, `group_id`, the Worker's
  `agent_id`, `task_conversation_id`, `trigger` and the optional limits
  `max_runs`, `ends_at` and `stop_condition`. A Task whose Loop ended gets a
  new Loop with a new id and no runs; a Task whose Loop is still pending
  keeps it. A Task whose Loop runs is refused with `{:error,
  {:task_loop_exists, loop_id}}`.
  """
  @spec request_task_loop(map()) :: {:ok, map()} | {:error, term()}
  def request_task_loop(%{"task_conversation_id" => task, "trigger" => %{} = trigger} = attrs)
      when is_binary(task) do
    now = now_ms()
    group_id = attrs["group_id"]
    detach_widget? = attrs["detach_widget"] == true
    strict_pending? = attrs["strict_pending_match"] == true

    with :ok <- valid_trigger(trigger),
         {:ok, target_widget_id} <-
           normalize_request_target_widget_id(attrs["target_widget_id"], group_id) do
      ownership_stamp = widget_ownership_stamp(target_widget_id, group_id)

      record = %{
        "id" => Ids.new_loop_id(),
        "tenant_id" => attrs["tenant_id"],
        "group_id" => group_id,
        "agent_id" => attrs["agent_id"],
        "task_conversation_id" => task,
        "trigger" => trigger,
        "max_runs" => attrs["max_runs"],
        "ends_at" => attrs["ends_at"],
        "stop_condition" => attrs["stop_condition"],
        "config" => ownership_stamp || %{},
        "status" => "pending",
        "created_at" => now,
        "updated_at" => now
      }

      if store() == Store and is_binary(group_id) and group_id != "" do
        case SalixStore.HomeWidgets.bind_or_restart_loop(
               group_id,
               target_widget_id,
               fn ->
                 Store.put_task_request_in_tx(record,
                   detach_widget: detach_widget?,
                   strict_pending_match: strict_pending?
                 )
               end,
               task_conversation_id: task,
               allow_replace_owned: false,
               detach_widget: detach_widget?,
               now: now
             ) do
          {:ok, %{loop: row, ended_old_loop: ended_old_loop}} ->
            settle_replaced_loop(ended_old_loop)
            {:ok, task_view(row)}

          {:error, _} = error ->
            error
        end
      else
        case store().put_task_request(record,
               detach_widget: detach_widget?,
               strict_pending_match: strict_pending?
             ) do
          {:ok, row} ->
            {:ok, task_view(row)}

          {:error, _} = error ->
            error
        end
      end
    end
  end

  defp settle_replaced_loop(%{"id" => old_id, "agent_id" => agent_id} = old_loop)
       when is_binary(old_id) and is_binary(agent_id) do
    Reconciler.release_loop_async(agent_id, old_id)
    TaskOwner.settle_soon(old_loop)
    :ok
  end

  defp settle_replaced_loop(_), do: :ok

  defp valid_trigger(%{"cron" => cron, "timezone" => timezone}) do
    if schedules_mod().valid_cron?(cron, timezone), do: :ok, else: {:error, {:invalid, "cron"}}
  end

  defp valid_trigger(_trigger), do: :ok

  @doc """
  The Loops of at most #{@max_fact_tasks} Tasks of one Group, for read models
  and the Task layer: `%{conversation_id => view}`. A Task without a Loop is
  absent. One indexed read.
  """
  @spec task_loops(String.t(), [String.t()]) :: {:ok, %{String.t() => map()}} | {:error, term()}
  def task_loops(group_id, conversation_ids)
      when is_binary(group_id) and is_list(conversation_ids) and
             length(conversation_ids) <= @max_fact_tasks do
    with {:ok, records} <- Store.list_by_tasks(group_id, conversation_ids) do
      {:ok, Map.new(records, &{&1["task_conversation_id"], task_view(&1)})}
    end
  end

  @task_view_fields ~w(status paused_by trigger max_runs ends_at stop_condition run_count last_run_at next_run_at started_at ended_at ended_reason exit_code)

  defp task_view(record) do
    owned_by_widget_id =
      case record["config"] do
        %{"owned_by_widget_id" => id} when is_binary(id) and id != "" -> id
        _ -> nil
      end

    record
    |> Map.take(@task_view_fields)
    |> Map.put("loop_id", record["id"])
    |> Map.put("run_count", record["run_count"] || 0)
    |> then(fn view ->
      if is_binary(owned_by_widget_id),
        do: Map.put(view, "owned_by_widget_id", owned_by_widget_id),
        else: view
    end)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc """
  The Task ended with `reason` (`completed`, `cancelled` or `failed`): its
  requested Loop ends with that reason and stays readable; a Loop that the
  Task did not request is deleted. An `archived` Task cancels its requested
  Loop and keeps any other. Idempotent: the Task repeats it at each status
  publication.
  """
  @spec end_task_loops(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def end_task_loops(group_id, conversation_id, reason)
      when is_binary(group_id) and is_binary(conversation_id) and is_binary(reason) do
    with {:ok, records} <- Store.list_by_tasks(group_id, [conversation_id]) do
      Enum.reduce_while(records, :ok, fn record, :ok ->
        result =
          cond do
            is_nil(record["trigger"]) and reason == "archived" ->
              :ok

            is_nil(record["trigger"]) ->
              delete_record(record)

            record["status"] == "ended" ->
              :ok

            reason == "archived" ->
              with({:ok, _} <- end_loop(record["id"], "cancelled", false), do: :ok)

            true ->
              with({:ok, _} <- end_loop(record["id"], reason, false), do: :ok)
          end

        case result do
          :ok -> {:cont, :ok}
          {:error, :not_found} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc """
  Delete the Task's Loops with their acknowledgements.
  Returns how many Loops were deleted.
  """
  @spec delete_task_loops(String.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def delete_task_loops(group_id, conversation_id)
      when is_binary(group_id) and is_binary(conversation_id) do
    with {:ok, records} <- Store.list_by_tasks(group_id, [conversation_id]) do
      Enum.reduce_while(records, {:ok, 0}, fn record, {:ok, count} ->
        case delete_record(record) do
          :ok -> {:cont, {:ok, count + 1}}
          {:error, :not_found} -> {:cont, {:ok, count}}
          error -> {:halt, error}
        end
      end)
    end
  end

  # ---- runs and the end of a Loop ---------------------------------------------

  @doc """
  The next timed run of the Loop after `after_ms`, from its declared
  trigger, recorded as `next_run_at`. When windows after `after_ms` already
  passed, the latest of them is the answer, so a Loop that was down runs
  once, not once per missed window.

  Without `after_ms` the row keeps the schedule, so a program that restarts
  (a new incarnation after a node move or a release) keeps its time: a
  recorded `next_run_at` that no run has reached yet is the answer again
  (the latest missed window when it already passed); otherwise the next
  window after the recorded one, or after the Loop started.

  A next run at or after `ends_at` ends the Loop: `{:ok, :ended}`. A Loop
  without a timed trigger is refused with `{:error, :no_timed_trigger}`.
  """
  @spec next_run(String.t(), integer(), integer() | nil) ::
          {:ok, integer() | :ended} | {:error, term()}
  def next_run(loop_id, incarnation, after_ms) do
    retry_store_unavailable(fn ->
      now = now_ms()

      with {:ok, record} <- store().get(loop_id),
           :ok <- current(record, incarnation),
           {:ok, next, clear_reschedule?} <- scheduled_next(record, after_ms, now) do
        if is_integer(record["ends_at"]) and next >= record["ends_at"] do
          case end_loop_if(loop_id, "ends_at", true, fn current ->
                 current["incarnation"] == incarnation and
                   current["status"] == "active" and
                   is_integer(current["ends_at"]) and
                   next >= current["ends_at"]
               end) do
            {:ok, :ended, _record} -> {:ok, :ended}
            {:ok, :unchanged} -> {:error, :stale_incarnation}
            {:error, _} = error -> error
          end
        else
          store().update(loop_id, fn current ->
            valid_current? =
              current["incarnation"] == incarnation and
                current["status"] == "active" and
                (not clear_reschedule? or
                   get_in(current, ["ifc", "reschedule_on_resume"]) == true)

            if valid_current? do
              updated = Map.merge(current, %{"next_run_at" => next, "updated_at" => now})

              updated =
                if clear_reschedule? do
                  Map.put(
                    updated,
                    "ifc",
                    Map.delete(updated["ifc"] || %{}, "reschedule_on_resume")
                  )
                else
                  updated
                end

              {:ok, updated}
            else
              {:error, :stale_incarnation}
            end
          end)
          |> case do
            {:ok, _} -> {:ok, next}
            {:error, _} = error -> error
          end
        end
      end
    end)
  end

  defp scheduled_next(%{"ifc" => %{"reschedule_on_resume" => true}} = record, _after_ms, now) do
    anchor = max(now, record["last_run_at"] || 0)

    with {:ok, next} <- next_strictly_after(record["trigger"], anchor) do
      {:ok, next, true}
    end
  end

  defp scheduled_next(record, after_ms, now) do
    with {:ok, next} <- scheduled(record, after_ms, now) do
      {:ok, next, false}
    end
  end

  defp current(%{"incarnation" => incarnation, "status" => "active"}, incarnation), do: :ok
  defp current(_record, _incarnation), do: {:error, :stale_incarnation}

  defp scheduled(record, after_ms, now) when is_integer(after_ms),
    do: next_window(record["trigger"], after_ms, now)

  defp scheduled(%{"next_run_at" => pending} = record, nil, now)
       when is_integer(pending) do
    cond do
      is_integer(record["last_run_at"]) and record["last_run_at"] >= pending ->
        next_window(record["trigger"], pending, now)

      pending > now ->
        if timed?(record["trigger"]), do: {:ok, pending}, else: {:error, :no_timed_trigger}

      true ->
        latest_window(record["trigger"], pending, now)
    end
  end

  defp scheduled(record, nil, now),
    do: next_window(record["trigger"], record["started_at"] || record["created_at"] || now, now)

  defp timed?(%{"every_minutes" => minutes}) when is_integer(minutes), do: true
  defp timed?(%{"cron" => _, "timezone" => _}), do: true
  defp timed?(_trigger), do: false

  # The latest window at or before `now`, given `pending`, a window at or
  # before `now`.
  defp latest_window(%{"every_minutes" => minutes}, pending, now) when is_integer(minutes) do
    step = minutes * 60_000
    {:ok, pending + div(now - pending, step) * step}
  end

  defp latest_window(%{"cron" => cron, "timezone" => timezone}, _pending, now),
    do: schedules_mod().cron_latest_at_or_before(cron, now, timezone)

  defp latest_window(_trigger, _pending, _now), do: {:error, :no_timed_trigger}

  defp next_window(%{"every_minutes" => minutes}, after_ms, now) when is_integer(minutes) do
    step = minutes * 60_000
    next = after_ms + step
    if next > now, do: {:ok, next}, else: {:ok, after_ms + div(now - after_ms, step) * step}
  end

  defp next_window(%{"cron" => cron, "timezone" => timezone}, after_ms, now) do
    with {:ok, next} <- schedules_mod().cron_next_after(cron, after_ms, timezone) do
      if next > now,
        do: {:ok, next},
        else: schedules_mod().cron_latest_at_or_before(cron, now, timezone)
    end
  end

  defp next_window(_trigger, _after_ms, _now), do: {:error, :no_timed_trigger}

  @max_dst_fallback_steps 8

  @doc false
  def next_strictly_after(%{"every_minutes" => minutes}, anchor) when is_integer(minutes) do
    {:ok, anchor + minutes * 60_000}
  end

  def next_strictly_after(%{"cron" => cron, "timezone" => timezone}, anchor) do
    cron_next_strictly_after(cron, timezone, anchor, anchor, @max_dst_fallback_steps)
  end

  def next_strictly_after(_trigger, _anchor), do: {:error, :no_timed_trigger}

  defp cron_next_strictly_after(_cron, _timezone, _anchor, _cursor, 0),
    do: {:error, {:invalid, "cron"}}

  defp cron_next_strictly_after(cron, timezone, anchor, cursor, remaining) do
    case schedules_mod().cron_next_after(cron, cursor, timezone) do
      {:ok, next} when is_integer(next) and next > anchor ->
        {:ok, next}

      {:ok, _not_after_anchor} ->
        # During a DST fall-back overlap (e.g. America/New_York 2026-11-01
        # 01:15 second pass = 06:15Z, cron 01:30 resolves to the earlier
        # ambiguous instant 05:30Z <= 06:15Z), step the cursor to the next
        # half-hour-minus-1-minute boundary so the first post-overlap tick
        # (including :00 / :30) is never skipped.
        next_cursor = next_dst_step_cursor(cursor)
        cron_next_strictly_after(cron, timezone, anchor, next_cursor, remaining - 1)

      {:error, _} ->
        {:error, {:invalid, "cron"}}
    end
  end

  defp next_dst_step_cursor(cursor) do
    half_hour = 1_800_000
    boundary = (div(cursor, half_hour) + 1) * half_hour - 60_000
    if boundary > cursor, do: boundary, else: boundary + half_hour
  end

  @max_recorded_run_sources 32

  @doc """
  Count one run: a wake that `agent.notify` newly delivered as `source`. The
  same source counts once even when the guest repeats the call after another
  intervening wake. The run that reaches `max_runs` is counted and ends the
  Loop in the same transaction.
  """
  @spec record_run(String.t(), integer(), String.t()) :: :ok | {:error, term()}
  def record_run(loop_id, incarnation, source) do
    now = now_ms()

    retry_store_unavailable(fn ->
      store().update(loop_id, fn current ->
        ifc = current["ifc"] || %{}

        recent =
          [current["last_run_source"] | List.wrap(ifc["run_sources"])]
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        cond do
          current["incarnation"] != incarnation ->
            {:error, :stale_incarnation}

          current["status"] == "ended" ->
            {:error, :ended}

          source in recent ->
            {:unchanged, current}

          true ->
            runs = (current["run_count"] || 0) + 1
            updated_recent = Enum.take([source | recent], @max_recorded_run_sources)
            updated_ifc = Map.put(ifc, "run_sources", updated_recent)

            updated =
              Map.merge(current, %{
                "run_count" => runs,
                "last_run_at" => max(current["last_run_at"] || 0, now),
                "last_run_source" => source,
                "ifc" => updated_ifc,
                "updated_at" => now
              })

            if is_integer(current["max_runs"]) and runs >= current["max_runs"] do
              {:ok,
               updated
               |> ended_loop_record("max_runs", true, now)
               |> Map.put("__ended_now__", true)}
            else
              {:ok, updated}
            end
        end
      end)
    end)
    |> case do
      {:ok, %{"__ended_now__" => true} = record} ->
        Reconciler.release_loop(record["agent_id"], loop_id)
        TaskOwner.settle_soon(record)
        :ok

      {:ok, _} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc """
  End the Loop with `reason`: `max_runs` and `ends_at` from the runtime, or
  the end of its Task. An ended Loop keeps its row, runs no program and
  takes no events. A Task Loop that ends on its own tells its Task once
  (`TaskOwner.settle/1`); `tell_task?` is false when the Task ended it.
  """
  @spec end_loop(String.t(), String.t(), boolean()) :: {:ok, map()} | {:error, term()}
  def end_loop(loop_id, reason, tell_task? \\ true) when is_binary(reason) do
    now = now_ms()

    store().update(loop_id, fn
      %{"status" => "ended"} = current ->
        {:unchanged, current}

      current ->
        {:ok, ended_loop_record(current, reason, tell_task?, now)}
    end)
    |> case do
      {:ok, record} ->
        Reconciler.release_loop(record["agent_id"], loop_id)
        TaskOwner.settle_soon(record)
        {:ok, record}

      error ->
        error
    end
  end

  defp end_loop_if(loop_id, reason, tell_task?, predicate)
       when is_binary(loop_id) and is_binary(reason) and is_function(predicate, 1) do
    now = now_ms()

    store().update(loop_id, fn current ->
      if predicate.(current) do
        {:ok, ended_loop_record(current, reason, tell_task?, now)}
      else
        {:error, :unchanged}
      end
    end)
    |> case do
      {:ok, record} ->
        Reconciler.release_loop(record["agent_id"], loop_id)
        TaskOwner.settle_soon(record)
        {:ok, :ended, record}

      {:error, :unchanged} ->
        {:ok, :unchanged}

      error ->
        error
    end
  end

  defp ended_loop_record(current, reason, tell_task?, now) do
    Map.merge(current, %{
      "status" => "ended",
      "paused_by" => nil,
      "ended_at" => now,
      "ended_reason" => reason,
      "next_run_at" => nil,
      "object_id" => nil,
      "task_settle_pending" => tell_task? and is_binary(current["task_conversation_id"]),
      "updated_at" => now
    })
  end

  # A Loop past its `ends_at` ends at the first wake, run question or load
  # that finds it so.
  defp past_end?(%{"ends_at" => ends_at}, now) when is_integer(ends_at), do: now >= ends_at
  defp past_end?(_record, _now), do: false

  @doc "End one bounded page of active Loops past their `ends_at` (the Reconciler's sweep)."
  @spec end_past_due(pos_integer()) :: :ok
  def end_past_due(limit \\ 20) do
    case Store.past_end(now_ms(), limit) do
      {:ok, rows} -> Enum.each(rows, &end_loop(&1["id"], "ends_at"))
      {:error, _} -> :ok
    end

    :ok
  end

  @doc """
  Release the live spinfoam actor of a Loop that was atomically paused in
  Postgres when its owning HomeWidget was archived (`SalixStore.HomeWidgets`).
  """
  @spec release_after_pause(String.t(), String.t()) :: :ok
  def release_after_pause(agent_id, loop_id)
      when is_binary(agent_id) and is_binary(loop_id) do
    Reconciler.release_loop_async(agent_id, loop_id)
  end

  @doc """
  Trigger idempotent adoption after a widget-archived Loop was atomically
  resumed by HomeWidget Undo (`SalixStore.HomeWidgets.create/2`).
  """
  @spec adopt_after_resume(String.t()) :: :ok
  def adopt_after_resume(agent_id) when is_binary(agent_id) do
    Reconciler.adopt(agent_id)
  end

  @default_widget_archived_grace_ms :timer.minutes(10)

  @doc """
  Reap one bounded page of widget-owned Loops and Schedules whose owning
  HomeWidget has been archived past the Undo grace period (default 10 minutes)
  with zero remaining active widget references:
  - Loops are formally ended (`ended_reason = "widget_archived"`) and their
    exclusive Loop Task is settled via `TaskOwner.settle_soon/1`, freeing the
    per-Agent 20-Loop quota.
  - Exclusive Schedules still paused by `widget_archived` are deleted.
  """
  @spec reap_widget_archived_sources(pos_integer()) :: :ok
  def reap_widget_archived_sources(limit \\ 20) when is_integer(limit) and limit > 0 do
    grace_ms =
      SystemsRuntime.get_env(
        :salix_agent,
        :widget_archived_grace_ms,
        @default_widget_archived_grace_ms
      )

    cutoff_ms = now_ms() - grace_ms

    {loop_failures, loop_reasons} =
      case Store.list_widget_archived_expired(cutoff_ms, limit) do
        {:ok, loops} ->
          Enum.reduce(loops, {0, []}, fn loop, {fail_count, reasons} ->
            case SalixStore.HomeWidgets.reap_widget_archived_loop(
                   loop["group_id"],
                   loop["id"],
                   cutoff_ms
                 ) do
              {:ok, :ended, record} ->
                Reconciler.release_loop(record["agent_id"], record["id"])
                TaskOwner.settle_soon(record)
                {fail_count, reasons}

              {:ok, :unchanged} ->
                {fail_count, reasons}

              {:error, reason} ->
                {fail_count + 1, [{loop["id"], reason} | reasons]}
            end
          end)

        {:error, reason} ->
          {1, [{:list_loops, reason}]}
      end

    {sched_failures, sched_reasons} =
      case SalixStore.Schedules.list_widget_archived_expired(cutoff_ms, limit) do
        {:ok, schedules} ->
          Enum.reduce(schedules, {0, []}, fn sched, {fail_count, reasons} ->
            case SalixStore.HomeWidgets.reap_widget_archived_schedule(
                   sched["owned_by_workspace_id"],
                   sched["id"],
                   cutoff_ms
                 ) do
              :ok ->
                {fail_count, reasons}

              {:error, reason} ->
                {fail_count + 1, [{sched["id"], reason} | reasons]}
            end
          end)

        {:error, reason} ->
          {1, [{:list_schedules, reason}]}
      end

    if loop_failures > 0 or sched_failures > 0 do
      Logger.warning(
        "reap_widget_archived_sources encountered failures: " <>
          "loop_failures=#{loop_failures} sched_failures=#{sched_failures} " <>
          "details=#{inspect(Enum.reverse(loop_reasons) ++ Enum.reverse(sched_reasons))}"
      )
    end

    :ok
  end

  @doc "Enable, rotate, or revoke the owning Agent's secret inbound URL."
  def configure_webhook(owner, loop_id, action)
      when action in ["enable", "rotate", "revoke"] do
    agent_id = owner_agent(owner)

    with {:ok, record} <-
           Store.update(loop_id, fn record ->
             if record["agent_id"] == agent_id and in_scope?(record, owner) do
               secret =
                 case action do
                   "revoke" -> nil
                   "enable" -> record["webhook_secret"] || new_webhook_secret()
                   "rotate" -> new_webhook_secret()
                 end

               {:ok, Map.merge(record, %{"webhook_secret" => secret, "updated_at" => now_ms()})}
             else
               {:error, :not_found}
             end
           end) do
      {:ok, public(record)}
    end
  end

  def configure_webhook(_owner, _loop_id, _action), do: {:error, {:invalid, "action"}}

  defp new_webhook_secret,
    do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

  defp webhook_url(%{"webhook_secret" => secret}) when is_binary(secret) do
    case SystemsRuntime.get_env(:salix_agent, :loop_webhook_url_builder) do
      builder when is_function(builder, 1) -> builder.(secret)
      _ -> nil
    end
  end

  defp webhook_url(_record), do: nil

  @doc "Deliver data to the Loop selected by a secret URL."
  def deliver_webhook_event(secret, event) when is_map(event) do
    started = SystemsClock.monotonic_time()

    result =
      with {:ok, record} <- Store.get_by_webhook_secret(secret),
           {:ok, normalized} <- normalize_event(compact_webhook_event(event)) do
        deliver_to_owner(record, normalized)
      end

    emit("loop_event", event_outcome(result), SystemsClock.monotonic_time() - started)
    result
  end

  @doc "Deliver an event from the owning Agent itself (the `loop.send` tool)."
  @spec send_event(owner(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def send_event(owner, loop_id, event) when is_map(event) do
    with {:ok, record} <- owned(loop_id, owner),
         {:ok, normalized} <- normalize_event(event) do
      deliver_to_owner(record, normalized)
    end
  end

  @doc "Deliver an event from an external system authenticated for `group_id`."
  @spec deliver_external_event(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def deliver_external_event(group_id, loop_id, event) when is_map(event) do
    started = SystemsClock.monotonic_time()

    result =
      with {:ok, record} <- Store.get_group_owned(loop_id, group_id),
           {:ok, normalized} <- normalize_event(event) do
        deliver_to_owner(record, normalized)
      end

    emit("loop_event", event_outcome(result), SystemsClock.monotonic_time() - started)
    result
  end

  @doc """
  Deliver an ephemeral, best-effort control poke directly to the resident Loop
  object without persisting to `pending_events` or arming the 15-minute ack
  deadline. Zero Postgres writes, O(1) resident lookup, safe against unhandled
  events and pod restarts.
  """
  @spec poke_event(String.t(), String.t(), map()) :: {:ok, :poked} | {:error, term()}
  def poke_event(group_id, loop_id, event)
      when is_binary(group_id) and is_binary(loop_id) and is_map(event) do
    started = SystemsClock.monotonic_time()

    result =
      with {:ok, record} <- Store.get_group_owned(loop_id, group_id),
           :ok <- ensure_active_for_poke(record),
           {:ok, normalized} <- normalize_event(event) do
        poke_resident_owner(record, normalized)
      end

    emit("loop_poke", event_outcome(result), SystemsClock.monotonic_time() - started)
    result
  end

  defp ensure_active_for_poke(%{"status" => "active"}), do: :ok
  defp ensure_active_for_poke(%{"status" => status}), do: {:error, {:not_active, status}}

  @doc """
  Self-heals a Loop that was marked `failed` solely because of unacknowledged
  legacy `home_widget.refresh` events in `pending_events`. Clears those stale
  events, restores `status: "active"`, and wakes the owner so scheduled
  auto-refresh resumes. Never resumes Loops that failed for any other reason.
  """
  @spec recover_stale_widget_refresh_failure(String.t(), String.t()) ::
          {:ok, :recovered} | :noop
  def recover_stale_widget_refresh_failure(group_id, loop_id)
      when is_binary(group_id) and is_binary(loop_id) do
    result =
      Store.update(loop_id, fn current ->
        pending = current["pending_events"] || %{}

        if current["group_id"] == group_id and
             current["status"] == "failed" and
             is_nil(current["ended_at"]) and
             map_size(pending) > 0 and
             Enum.all?(pending, fn {_id, ev} ->
               is_map(ev) and ev["topic"] == "home_widget.refresh"
             end) do
          {:ok,
           Map.merge(current, %{
             "status" => "active",
             "failure" => nil,
             "pending_events" => %{},
             "updated_at" => now_ms()
           })}
        else
          {:error, :not_recoverable}
        end
      end)

    case result do
      {:ok, recovered} ->
        wake_owner(recovered["agent_id"])
        {:ok, :recovered}

      _ ->
        :noop
    end
  end

  def recover_stale_widget_refresh_failure(_group_id, _loop_id), do: :noop

  defp poke_resident_owner(record, event) do
    loop_id = record["id"]
    incarnation = record["incarnation"]
    local_node = Atom.to_string(node())
    inc_node = record["incarnation_node"]

    delivery =
      cond do
        inc_node == local_node or
            (is_nil(inc_node) and locally_owned_and_served?(record["agent_id"])) ->
          Host.deliver_loop_event(loop_id, event, incarnation)

        is_binary(inc_node) and inc_node != "" ->
          case resolve_resident_node(inc_node) do
            {:ok, target_node} ->
              try do
                :erpc.call(
                  target_node,
                  Host,
                  :deliver_loop_event,
                  [loop_id, event, incarnation],
                  2_000
                )
              catch
                :error, {:erpc, :timeout} -> {:error, :unavailable}
                :error, {:erpc, :noconnection} -> {:error, :not_resident}
                :exit, {:noproc, _} -> {:error, :not_resident}
                :exit, {:timeout, _} -> {:error, :unavailable}
                _, _ -> {:error, :not_resident}
              end

            :error ->
              {:error, :not_resident}
          end

        true ->
          {:error, :not_resident}
      end

    case delivery do
      {:ok, _} -> {:ok, :poked}
      {:error, _} = error -> error
    end
  end

  defp resolve_resident_node(node_name) when is_binary(node_name) and node_name != "" do
    local = Atom.to_string(node())

    if node_name == local do
      :error
    else
      case Enum.find(Node.list(), &(Atom.to_string(&1) == node_name)) do
        nil -> :error
        peer -> {:ok, peer}
      end
    end
  end

  defp resolve_resident_node(_), do: :error

  @doc "Deliver only while the current Loop still owns the captured Composio binding."
  def deliver_composio_event(id, binding, event) do
    started = SystemsClock.monotonic_time()

    result =
      with {:ok, row} <- Store.get(id),
           true <- row["composio_trigger"] == binding,
           {:ok, normalized} <- normalize_event(compact_webhook_event(event)) do
        deliver_to_owner(row, normalized)
      else
        false -> {:error, :binding_changed}
        error -> error
      end

    emit("loop_event", event_outcome(result), SystemsClock.monotonic_time() - started)
    result
  end

  # Product events a Loop may subscribe to with `loop.subscribe`. A product
  # source publishes one with `deliver_product_event/3`.
  @product_events ["meeting.completed"]

  @doc "The product events a Loop may subscribe to."
  @spec product_events() :: [String.t()]
  def product_events, do: @product_events

  @doc "Subscribe the owner's Loop to one product event. Nil removes the subscription."
  @spec subscribe_product_event(owner(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def subscribe_product_event(owner, loop_id, event)
      when is_nil(event) or event in @product_events do
    agent_id = owner_agent(owner)

    with {:ok, record} <-
           Store.update(loop_id, fn record ->
             if record["agent_id"] == agent_id and in_scope?(record, owner),
               do:
                 {:ok, Map.merge(record, %{"product_event" => event, "updated_at" => now_ms()})},
               else: {:error, :not_found}
           end) do
      {:ok, public(record)}
    end
  end

  def subscribe_product_event(_owner, _loop_id, _event), do: {:error, {:invalid, "event"}}

  @doc """
  Deliver one product event to every active Loop of `group_id` subscribed to
  `topic`. `:ok` when each subscriber accepted it, already had it, or is no
  longer subscribed or active; `{:error, reason}` when a delivery failed and the
  publisher must retry. The event_id makes a retry a duplicate.
  """
  @spec deliver_product_event(String.t(), String.t(), map()) :: :ok | {:error, term()}
  def deliver_product_event(group_id, topic, event)
      when is_binary(group_id) and topic in @product_events and is_map(event) do
    with {:ok, normalized} <- normalize_event(Map.put(event, "topic", topic)),
         {:ok, rows} <- Store.product_event_subscribers(group_id, topic) do
      # At most 100 active Loops per Group. Each batch has 20 workers, and
      # each admission is one row-locked transaction.
      rows
      |> SystemsClock.async_stream(&deliver_subscribed(&1, normalized),
        max_concurrency: 20,
        timeout: 6_000,
        on_timeout: :kill_task
      )
      |> Enum.find_value(:ok, fn
        {:ok, {:ok, _reply}} -> nil
        {:ok, {:error, reason}} when reason in [:not_found, :binding_changed] -> nil
        {:ok, {:error, {:not_active, _}}} -> nil
        {:ok, {:error, reason}} -> {:error, reason}
        {:exit, reason} -> {:error, {:delivery_exit, reason}}
      end)
    end
  end

  def deliver_product_event(_group_id, _topic, _event), do: {:error, {:invalid, "event"}}

  defp deliver_subscribed(row, event) do
    started = SystemsClock.monotonic_time()
    result = deliver_to_owner(row, event)
    emit("loop_event", event_outcome(result), SystemsClock.monotonic_time() - started)
    result
  end

  # The PostgreSQL receipt owns accepted work. Placement/runtime failure after
  # this commit cannot turn it back into an unaccepted event.
  @max_pending_events 32
  @event_deadline_ms :timer.minutes(15)
  defp deliver_to_owner(%{"status" => "active"} = record, event) do
    with {:ok, reply} <-
           Store.admit_event(record, event, now_ms(), @max_pending_events, @event_deadline_ms) do
      if reply["duplicate"] != true or reply["pending"] == true do
        wake_owner(record["agent_id"])
      end

      {:ok, reply}
    end
  end

  defp deliver_to_owner(%{"status" => status}, _event), do: {:error, {:not_active, status}}

  defp wake_owner(agent_id) when is_binary(agent_id) do
    if locally_owned_and_served?(agent_id) do
      Reconciler.adopt(agent_id)
    else
      wake_remote_owner_async(agent_id)
    end
  end

  defp locally_owned_and_served?(agent_id) do
    match?({:ok, _}, SalixAgent.OwnershipCell.fetch(agent_id)) and
      case SystemsRuntime.Registry.lookup(SalixAgent.Registry, agent_id) do
        [{pid, _}] -> SystemsRuntime.Proc.alive?(pid)
        [] -> false
      end
  end

  @max_owner_wake_runs 3

  defp wake_remote_owner_async(agent_id) do
    if SystemsRuntime.Proc.whereis(SalixAgent.Loops.OwnerWakeTaskSup) do
      case lookup_owner_wake(agent_id) do
        [{pid, _}] ->
          SystemsRuntime.Proc.send(pid, :again)

        [] ->
          _ =
            SystemsRuntime.TaskSupervisor.start_child(
              SalixAgent.Loops.OwnerWakeTaskSup,
              fn -> wake_remote_owner(agent_id) end
            )
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp lookup_owner_wake(agent_id) do
    if SystemsRuntime.Proc.whereis(SalixAgent.Loops.OwnerWakeRegistry) do
      SystemsRuntime.Registry.lookup(SalixAgent.Loops.OwnerWakeRegistry, agent_id)
    else
      []
    end
  end

  defp wake_remote_owner(agent_id) do
    case register_owner_wake(agent_id) do
      :claimed ->
        run_owner_wake_loop(agent_id, @max_owner_wake_runs)

      {:already, pid} ->
        SystemsRuntime.Proc.send(pid, :again)
        :ok
    end
  end

  defp register_owner_wake(agent_id) do
    case SystemsRuntime.Proc.whereis(SalixAgent.Loops.OwnerWakeRegistry) do
      nil ->
        :claimed

      _pid ->
        case SystemsRuntime.Registry.register(
               SalixAgent.Loops.OwnerWakeRegistry,
               agent_id,
               :wake
             ) do
          {:ok, _} -> :claimed
          {:error, {:already_registered, pid}} -> {:already, pid}
        end
    end
  end

  defp run_owner_wake_loop(_agent_id, 0), do: :ok

  defp run_owner_wake_loop(agent_id, remaining) do
    _ = run_owner_wake_once(agent_id)

    if remaining > 1 and drain_again() do
      run_owner_wake_loop(agent_id, remaining - 1)
    else
      :ok
    end
  end

  defp run_owner_wake_once(agent_id) do
    try do
      case SalixAgent.Placement.ensure_started(agent_id, create: false) do
        {:ok, _pid} ->
          _ =
            SalixAgent.Placement.run_on_owner(
              agent_id,
              {Reconciler, :adopt, [agent_id]},
              5_000
            )

          :ok

        _ ->
          :ok
      end
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end
  end

  defp drain_again(seen \\ false) do
    receive do
      :again -> drain_again(true)
    after
      0 -> seen
    end
  end

  defp compact_webhook_event(%{"compacted" => true} = event), do: event

  defp compact_webhook_event(event) when is_map(event) do
    payload = Map.get(event, "payload", Map.get(event, :payload, %{}))
    headers = Map.get(event, "headers", Map.get(event, :headers, %{}))
    topic = text(event["topic"] || event[:topic])
    event_id = text(event["event_id"] || event[:event_id])

    if is_map(payload) or is_list(payload) or is_binary(payload) or is_number(payload) or
         is_boolean(payload) do
      compacted =
        WebhookCompactor.compact(payload, headers, event_id: event_id, topic: topic)

      Map.put(event, "payload", compacted)
    else
      event
    end
  end

  @max_event_id_bytes 128
  @max_topic_bytes 128
  @max_event_bytes 16 * 1024

  defp normalize_event(event) do
    topic = text(event["topic"] || event[:topic])
    payload = event["payload"] || event[:payload] || %{}
    supplied = text(event["event_id"] || event[:event_id])

    valid_payload? =
      is_map(payload) or is_list(payload) or is_binary(payload) or is_number(payload) or
        is_boolean(payload)

    if not valid_payload? do
      {:error, {:invalid_event, "payload"}}
    else
      case Jason.encode(payload) do
        {:error, _} ->
          {:error, {:invalid_event, "payload"}}

        {:ok, encoded_payload} ->
          event_id =
            if supplied == "",
              do: "sha256:" <> sha256_hex(encoded_payload),
              else: supplied

          envelope = %{"event_id" => event_id, "topic" => topic, "payload" => payload}

          cond do
            topic == "" or byte_size(topic) > @max_topic_bytes ->
              {:error, {:invalid_event, "topic"}}

            byte_size(event_id) > @max_event_id_bytes ->
              {:error, {:invalid_event, "event_id"}}

            byte_size(encoded_payload) > @max_event_bytes ->
              {:error, {:invalid_event, "payload_too_large"}}

            true ->
              {:ok, envelope}
          end
      end
    end
  end

  # Finite `Salix.Telemetry` outcomes: a duplicate is `already`, a full
  # mailbox is `dropped`, a malformed event is `rejected`, an unknown Loop is
  # `unroutable`.
  defp event_outcome({:ok, %{"duplicate" => true}}), do: "already"
  defp event_outcome({:ok, _}), do: "ok"
  defp event_outcome({:error, :mailbox_full}), do: "dropped"
  defp event_outcome({:error, {:invalid_event, _}}), do: "rejected"
  defp event_outcome({:error, :not_found}), do: "unroutable"
  defp event_outcome({:error, _}), do: "error"

  # ---- runtime callbacks (Host / Reconciler / Capabilities) -----------------

  @doc """
  Record a new incarnation for `loop_id` on `node` in spinfoam session
  `host_session`. Bumps `incarnation` and clears the object; the object is
  attached once loaded (`attach_object/3`). Refused for a Loop that is not
  active.
  """
  @spec begin_incarnation(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def begin_incarnation(loop_id, node, host_session) do
    with {:ok, record} <- Store.get(loop_id) do
      if record["status"] == "active" and past_end?(record, now_ms()) do
        _ = end_loop(loop_id, "ends_at")
        {:error, :not_active}
      else
        begin_checked_incarnation(loop_id, node, host_session)
      end
    end
  end

  defp begin_checked_incarnation(loop_id, node, host_session) do
    Store.update(loop_id, fn current ->
      if current["status"] == "active" do
        {:ok,
         Map.merge(current, %{
           "incarnation" => (current["incarnation"] || 0) + 1,
           "incarnation_node" => node,
           "incarnation_session" => host_session,
           "object_id" => nil,
           "updated_at" => now_ms()
         })}
      else
        {:error, :not_active}
      end
    end)
  end

  @doc "Attach the loaded object to `incarnation`; a newer incarnation refuses."
  @spec attach_object(String.t(), integer(), String.t()) :: :ok | {:error, term()}
  def attach_object(loop_id, incarnation, object_id) do
    Store.update(loop_id, fn current ->
      if current["incarnation"] == incarnation,
        do: {:ok, Map.merge(current, %{"object_id" => object_id, "updated_at" => now_ms()})},
        else: {:error, :stale_incarnation}
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "Forget the object of `incarnation`; a newer incarnation is left alone."
  @spec end_incarnation(String.t(), integer()) :: :ok
  def end_incarnation(loop_id, incarnation) do
    _ =
      Store.update(loop_id, fn current ->
        if current["incarnation"] == incarnation,
          do: {:ok, Map.merge(current, %{"object_id" => nil, "updated_at" => now_ms()})},
          else: {:unchanged, current}
      end)

    :ok
  end

  @doc """
  Check that `incarnation` is still the active row's current one, distinguishing
  a real incarnation/status mismatch (`:stale_incarnation`) from a transient
  store outage (`:unavailable`).
  """
  @spec check_incarnation(String.t(), integer()) :: :ok | {:error, :stale_incarnation | term()}
  def check_incarnation(loop_id, incarnation) do
    retry_store_unavailable(fn ->
      case store().get(loop_id) do
        {:ok, %{"incarnation" => ^incarnation, "status" => "active"}} -> :ok
        {:ok, _other} -> {:error, :stale_incarnation}
        {:error, :not_found} -> {:error, :stale_incarnation}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc "Whether `incarnation` is still the row's current one."
  @spec current_incarnation?(String.t(), integer()) :: boolean()
  def current_incarnation?(loop_id, incarnation) do
    check_incarnation(loop_id, incarnation) == :ok
  end

  @spec put_checkpoint(String.t(), integer(), term()) :: :ok | {:error, term()}
  def put_checkpoint(loop_id, incarnation, state) do
    with :ok <-
           bounded_json(
             state,
             @max_checkpoint_bytes,
             :checkpoint_too_large,
             :checkpoint_not_encodable
           ) do
      retry_store_unavailable(fn ->
        store().update(loop_id, fn current ->
          if current["incarnation"] == incarnation and current["status"] == "active",
            do: {:ok, Map.merge(current, %{"checkpoint" => state, "updated_at" => now_ms()})},
            else: {:error, :stale_incarnation}
        end)
        |> case do
          {:ok, _} -> :ok
          {:error, _} = error -> error
        end
      end)
    end
  end

  @spec get_checkpoint(String.t()) :: {:ok, term()} | {:error, term()}
  def get_checkpoint(loop_id) do
    retry_store_unavailable(fn ->
      with {:ok, record} <- store().get(loop_id), do: {:ok, record["checkpoint"]}
    end)
  end

  @spec ack_event(String.t(), integer(), String.t()) :: :ok | {:error, term()}
  def ack_event(loop_id, incarnation, event_id) when is_binary(event_id) and event_id != "" do
    retry_store_unavailable(fn ->
      store().settle_event(loop_id, incarnation, event_id, now_ms())
    end)
  end

  def ack_event(_loop_id, _incarnation, _event_id), do: {:error, :invalid_event_id}

  @doc """
  Admit one `agent.notify`. A fixed window of #{@notify_window_limit} per
  #{div(@notify_window_ms, 60_000)} minutes; past it the call is rate limited,
  and after #{div(@notify_limited_pause_ms, 60_000)} minutes of continuous
  limiting the Loop is paused with reason `budget`.
  """
  @spec admit_notification(String.t(), integer()) ::
          :ok | {:error, :rate_limited} | {:error, :budget_paused} | {:error, term()}
  def admit_notification(loop_id, incarnation) do
    admit_window(loop_id, incarnation, %{
      limit: @notify_window_limit,
      window_ms: @notify_window_ms,
      pause_ms: @notify_limited_pause_ms,
      get: fn row ->
        {row["notify_window_start_ms"] || 0, row["notify_window_count"] || 0,
         row["notify_limited_since_ms"]}
      end,
      put: fn row, {start, count, since}, now, admitted? ->
        row
        |> Map.merge(%{
          "notify_window_start_ms" => start,
          "notify_window_count" => count,
          "notify_limited_since_ms" => since
        })
        |> then(&if(admitted?, do: Map.put(&1, "last_notified_at", now), else: &1))
      end,
      notice: "paused: notification budget exhausted"
    })
  end

  @doc """
  Admit one conversation or provider message read (`im_api.*`) of a Loop. A
  fixed window of #{@im_read_window_limit} per #{div(@im_read_window_ms, 60_000)}
  minutes; past it the read is rate limited, and after
  #{div(@im_read_limited_pause_ms, 60_000)} minutes of continuous limiting the
  Loop is paused with reason `budget` and its guest released.
  """
  @spec admit_im_read(String.t(), integer()) ::
          :ok | {:error, :rate_limited} | {:error, :budget_paused} | {:error, term()}
  def admit_im_read(loop_id, incarnation) do
    admit_window(loop_id, incarnation, %{
      limit: @im_read_window_limit,
      window_ms: @im_read_window_ms,
      pause_ms: @im_read_limited_pause_ms,
      get: fn row ->
        window = (row["ifc"] || %{})["im_read"] || %{}
        {window["window_start_ms"] || 0, window["window_count"] || 0, window["limited_since_ms"]}
      end,
      put: fn row, {start, count, since}, _now, _admitted? ->
        window = %{
          "window_start_ms" => start,
          "window_count" => count,
          "limited_since_ms" => since
        }

        Map.put(row, "ifc", Map.put(row["ifc"] || %{}, "im_read", window))
      end,
      notice: "paused: read budget exhausted"
    })
  end

  # One fixed-window budget of a Loop row, under its row lock. A window
  # admits `limit` calls. A call past it is refused, and the first refusal
  # marks when limiting began. That mark survives into the next window only
  # when the window before was exhausted too: a Loop that exhausts every
  # window is limited continuously, and after `pause_ms` of it the Loop is
  # paused with reason `budget`, its guest released and its Session told
  # once. A window that ends with room to spare clears the mark.
  defp admit_window(loop_id, incarnation, budget) do
    now = now_ms()

    # Budget increments are not idempotent when a commit ack is lost as
    # `:unavailable`, so surface store unavailability rather than blind-retrying.
    store().update(loop_id, fn current ->
      cond do
        current["incarnation"] != incarnation ->
          {:error, :stale_incarnation}

        current["status"] != "active" ->
          {:error, :not_active}

        past_end?(current, now) ->
          {:error, :past_end}

        true ->
          {start, count, since} = budget.get.(current)

          {start, count, since} =
            cond do
              now - start < budget.window_ms -> {start, count, since}
              # The window that just ended ran out: the limiting goes on.
              count >= budget.limit and now - start < 2 * budget.window_ms -> {now, 0, since}
              # It had room, or a whole window passed without a call.
              true -> {now, 0, nil}
            end

          cond do
            count < budget.limit ->
              row = budget.put.(current, {start, count + 1, since}, now, true)
              {:ok, Map.merge(row, %{"updated_at" => now, "admission" => :admitted})}

            now - (since || now) >= budget.pause_ms ->
              row = budget.put.(current, {start, count, since}, now, false)

              {:ok,
               Map.merge(row, %{
                 "status" => "paused",
                 "paused_by" => "budget",
                 "updated_at" => now,
                 "admission" => :paused
               })}

            # A refusal while limiting already began changes nothing: a
            # program that polls in a tight loop costs no write per call.
            is_integer(since) ->
              {:unchanged, Map.put(current, "admission", :rate_limited)}

            true ->
              row = budget.put.(current, {start, count, now}, now, false)
              {:ok, Map.merge(row, %{"updated_at" => now, "admission" => :rate_limited})}
          end
      end
    end)
    |> case do
      {:ok, %{"admission" => :admitted}} ->
        :ok

      {:ok, %{"admission" => :rate_limited}} ->
        {:error, :rate_limited}

      {:ok, %{"admission" => :paused} = record} ->
        # The call may run inside the guest's own host call, which the
        # release cancels: the Session is told first.
        notify_lifecycle(record, "budget", budget.notice)
        Reconciler.release_loop(record["agent_id"], loop_id)
        {:error, :budget_paused}

      {:error, :past_end} ->
        _ = end_loop(loop_id, "ends_at")
        {:error, :ended}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  The guest returned from `main`: pause with reason `exited` and tell the
  Session once. A non-zero exit after a failed host call
  (`%{"capability", "message"}`, from the Host) records that call as the
  Loop's `failure` and names it in the notice: the guest itself saw only
  `SF_HOST_ERROR`.
  """
  @spec record_exit(String.t(), integer(), integer() | nil, map() | nil) :: :ok
  def record_exit(loop_id, incarnation, exit_code, last_host_error \\ nil) do
    failure = exit_failure(exit_code, last_host_error)

    case Store.update(loop_id, fn current ->
           if current["incarnation"] == incarnation and current["status"] == "active" do
             {:ok,
              current
              |> Map.merge(%{
                "status" => "paused",
                "paused_by" => "exited",
                "exit_code" => exit_code,
                "object_id" => nil,
                "updated_at" => now_ms()
              })
              |> then(&if(failure, do: Map.put(&1, "failure", failure), else: &1))}
           else
             {:error, :stale_incarnation}
           end
         end) do
      {:ok, record} ->
        notify_lifecycle(
          record,
          "exited:#{incarnation}",
          "exited with code #{inspect(exit_code)}" <> if(failure, do: "; " <> failure, else: "")
        )

        :ok

      {:error, _} ->
        :ok
    end
  end

  defp exit_failure(0, _last_host_error), do: nil

  defp exit_failure(_code, %{"capability" => capability, "message" => message})
       when is_binary(capability) and is_binary(message),
       do: "last failed host call #{capability}: #{message}"

  defp exit_failure(_code, _last_host_error), do: nil

  @doc """
  The guest faulted. Within the restart budget the Loop is reloaded from its
  checkpoint (`{:ok, :restart}`); past it the Loop is `failed` and the
  Session is told once (`{:ok, :failed}`).
  """
  @spec record_failure(String.t(), integer(), String.t()) ::
          {:ok, :restart | :failed} | {:error, term()}
  def record_failure(loop_id, incarnation, diagnostic) do
    now = now_ms()
    diagnostic = diagnostic |> text() |> String.slice(0, 2_000)

    Store.update(loop_id, fn current ->
      cond do
        current["incarnation"] != incarnation or current["status"] != "active" ->
          {:error, :stale_incarnation}

        true ->
          window_start = current["restart_window_start_ms"] || 0
          count = current["restart_count"] || 0

          {window_start, count} =
            if now - window_start >= @restart_window_ms, do: {now, 0}, else: {window_start, count}

          if count < @restart_limit do
            {:ok,
             Map.merge(current, %{
               "restart_window_start_ms" => window_start,
               "restart_count" => count + 1,
               "failure" => diagnostic,
               "object_id" => nil,
               "updated_at" => now
             })}
          else
            {:ok,
             Map.merge(current, %{
               "status" => "failed",
               "paused_by" => nil,
               "failure" => diagnostic,
               "object_id" => nil,
               "updated_at" => now
             })}
          end
      end
    end)
    |> case do
      {:ok, %{"status" => "failed"} = record} ->
        notify_lifecycle(
          record,
          "failed:#{incarnation}",
          "failed and will not restart: " <> diagnostic
        )

        {:ok, :failed}

      {:ok, _} ->
        {:ok, :restart}

      {:error, _} = error ->
        error
    end
  end

  @doc "Replay retained events on the owning node, or retain them in an actionable failed Loop."
  def reconcile_events(loop_id) do
    with {:ok, record} <- Store.get(loop_id),
         true <- live_incarnation?(record),
         events = prune_legacy_widget_refresh_events(loop_id, record["pending_events"] || %{}) do
      if Enum.any?(events, fn {_id, event} -> event["deadline_ms"] <= now_ms() end) do
        fail_pending_events(record)
      else
        events
        |> Enum.sort_by(fn {id, event} -> {event["deadline_ms"], id} end)
        |> Enum.reduce_while(:ok, fn {_id, event}, _ ->
          case Host.deliver_loop_event(loop_id, Map.take(event, ~w(event_id topic payload))) do
            {:ok, _} -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
          end
        end)
      end
    else
      _ -> :ok
    end
  end

  # Legacy pre-#9789 manual widget refreshes persisted `topic: "home_widget.refresh"`
  # in `pending_events`. Prune them so they never expire and fail healthy active Loops.
  defp prune_legacy_widget_refresh_events(loop_id, events) when map_size(events) > 0 do
    if Enum.any?(events, fn {_id, ev} -> is_map(ev) and ev["topic"] == "home_widget.refresh" end) do
      case Store.update(loop_id, fn current ->
             pending = current["pending_events"] || %{}

             cleaned =
               Map.reject(pending, fn {_id, ev} ->
                 is_map(ev) and ev["topic"] == "home_widget.refresh"
               end)

             {:ok, Map.merge(current, %{"pending_events" => cleaned, "updated_at" => now_ms()})}
           end) do
        {:ok, updated} ->
          updated["pending_events"] || %{}

        _ ->
          Map.reject(events, fn {_id, ev} ->
            is_map(ev) and ev["topic"] == "home_widget.refresh"
          end)
      end
    else
      events
    end
  end

  defp prune_legacy_widget_refresh_events(_loop_id, events), do: events

  defp live_incarnation?(record) do
    record["status"] == "active" and
      match?({:ok, _}, SalixAgent.OwnershipCell.fetch(record["agent_id"]))
  end

  defp fail_pending_events(record) do
    Store.update(record["id"], fn current ->
      if current["status"] == "active" and current["incarnation"] == record["incarnation"] and
           Enum.any?(current["pending_events"] || %{}, fn {_id, event} ->
             event["deadline_ms"] <= now_ms()
           end) do
        {:ok,
         Map.merge(current, %{
           "status" => "failed",
           "failure" =>
             "Event acknowledgement deadline exceeded; pending events retained. Resume to retry, or delete the Loop to discard.",
           "updated_at" => now_ms()
         })}
      else
        {:error, :stale_incarnation}
      end
    end)
    |> case do
      {:ok, failed} ->
        _ = Host.object_unload(record["object_id"])
        notify_lifecycle(failed, "event-deadline:#{record["incarnation"]}", failed["failure"])
        emit("loop_event", "error", 0)
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  The notification target Session cannot be resolved: pause with reason
  `undeliverable`. Only a Loop that was running is reported as stopped: a
  lifecycle notice that cannot be delivered follows a stop already reported.
  With `notify: true`, for a pause that no failed delivery caused, the Loop's
  Task or Session is told once, off the caller's process.
  """
  @spec mark_undeliverable(String.t(), keyword()) :: :ok
  def mark_undeliverable(loop_id, opts \\ []) do
    result =
      Store.update(loop_id, fn current ->
        if current["status"] == "active" do
          {:ok,
           current
           |> Map.merge(%{
             "status" => "paused",
             "paused_by" => "undeliverable",
             "updated_at" => now_ms()
           })}
        else
          {:error, :not_active}
        end
      end)

    case result do
      {:ok, record} ->
        Reconciler.release_loop(record["agent_id"], loop_id)

        if opts[:notify] == true do
          {:ok, _pid} =
            SystemsRuntime.Task.start(fn ->
              notify_lifecycle(record, "undeliverable", "paused: its Agent cannot host it")
            end)
        end

      _ ->
        :ok
    end

    :ok
  end

  @doc """
  A Task Loop follows its Task's Worker into the Session that took the Task
  up (a switch of the Task's model or place gives the Worker a new Session,
  `SalixIM.TaskRun`). Only the Loop of a Task moves: any other Loop's Session
  is its target.
  """
  @spec follow_task_worker(String.t(), String.t()) :: :ok | {:error, term()}
  def follow_task_worker(loop_id, session_id) when is_binary(session_id) do
    case Store.update(loop_id, fn current ->
           cond do
             not is_binary(current["task_conversation_id"]) ->
               {:error, :not_task_loop}

             current["session_id"] == session_id ->
               {:unchanged, current}

             true ->
               {:ok, Map.merge(current, %{"session_id" => session_id, "updated_at" => now_ms()})}
           end
         end) do
      {:ok, _record} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  One bounded page of Task Loops paused as `undeliverable` (the Reconciler's
  sweep): each whose Task has its Worker again follows that Worker's Session
  and runs again. A Task still without its Worker keeps its Loop paused. The
  page after `cursor` is taken; the answer is the cursor of the next sweep,
  nil once the set is exhausted.
  """
  @spec recover_undeliverable_tasks(String.t() | nil, pos_integer()) :: String.t() | nil
  def recover_undeliverable_tasks(cursor, limit \\ 20) do
    case Store.undeliverable_task_loops(cursor, limit) do
      {:ok, rows} ->
        Enum.each(rows, &recover_undeliverable_task/1)
        if length(rows) < limit, do: nil, else: List.last(rows)["id"]

      {:error, _} ->
        cursor
    end
  end

  # An archived Agent cannot host the Loop however its Task stands: its Loop
  # would be stranded and paused again.
  defp recover_undeliverable_task(record) do
    with {:ok, agent} <- Control.get(record["agent_id"]),
         false <- Control.archived?(agent),
         {:ok, session} when is_binary(session) <- TaskOwner.worker_session(record),
         :ok <- follow_task_worker(record["id"], session),
         true <- readmit(record, "undeliverable") do
      Reconciler.adopt(record["agent_id"])
    end
  end

  @doc "Archive: every active Loop of the Agent becomes `paused(archive)`."
  @spec pause_for_archive(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def pause_for_archive(agent_id) do
    Reconciler.release(agent_id)
    Store.transition_by_agent(agent_id, "active", nil, "paused", "archive", now_ms())
  end

  @doc """
  Unarchive: every `paused(archive)` Loop of the Agent becomes active again,
  oldest first, each admitted against the quota. A Loop the quota no longer
  admits stays paused with reason `quota` until `loop.resume` finds room.
  """
  @spec resume_for_unarchive(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def resume_for_unarchive(agent_id) do
    with {:ok, records} <- Store.list_by_agent(agent_id) do
      count =
        records
        |> Enum.filter(&(&1["status"] == "paused" and &1["paused_by"] == "archive"))
        |> Enum.count(&readmit(&1, "archive"))

      if count > 0, do: Reconciler.adopt(agent_id)
      {:ok, count}
    end
  end

  # Re-admit a Loop that `paused_by` paused. The quota may refuse it: it then
  # stays paused with reason `quota`, which only `loop.resume` leaves.
  defp readmit(record, paused_by) do
    precondition = fn current ->
      if current["status"] == "paused" and current["paused_by"] == paused_by,
        do: :ok,
        else: {:error, :not_paused}
    end

    case admit(record, {:update, record["id"], &activate(&1, precondition.(&1), %{})}) do
      {:ok, _} ->
        true

      # Under the row's lock: a Loop someone else resumed counts against the
      # quota it was refused by, and must stay active.
      {:error, {:quota, _, _}} ->
        _ =
          Store.update(record["id"], fn current ->
            with :ok <- precondition.(current) do
              {:ok, Map.merge(current, %{"paused_by" => "quota", "updated_at" => now_ms()})}
            end
          end)

        false

      {:error, _} ->
        false
    end
  end

  @doc """
  Whether the Agent's Server must stay resident: an active Loop runs only
  while its Agent's lease is held here, so the idle park timeout renews the
  lease instead of passivating while any Loop is active.
  """
  @spec retains_owner?(String.t()) :: boolean()
  def retains_owner?(agent_id) when is_binary(agent_id), do: Store.any_active?(agent_id)

  # ---- projections ----------------------------------------------------------

  @doc """
  The ELF of a Loop, read back from the Agent's workspace and verified
  against the hash recorded at `create/2`. A file that is gone or changed
  is a load failure, never a silent substitution.
  """
  @spec artifact(map()) ::
          {:ok, binary()} | {:error, :artifact_missing | :artifact_changed | term()}
  def artifact(%{"agent_id" => agent_id, "elf_path" => path, "elf_sha256" => sha}) do
    case AgentWorkspace.read(agent_id, path) do
      {:ok, elf} -> if sha256_hex(elf) == sha, do: {:ok, elf}, else: {:error, :artifact_changed}
      {:error, :not_found} -> {:error, :artifact_missing}
      {:error, _} = error -> error
    end
  end

  @doc "The reader projection: everything but the budget counters."
  @spec public(map()) :: map()
  def public(record) when is_map(record) do
    %{
      "loop_id" => record["id"],
      "webhook_url" => webhook_url(record),
      "composio_trigger" => record["composio_trigger"],
      "product_event" => record["product_event"],
      "trigger" => record["trigger"],
      "max_runs" => record["max_runs"],
      "ends_at" => record["ends_at"],
      "stop_condition" => record["stop_condition"],
      "run_count" => record["run_count"] || 0,
      "last_run_at" => record["last_run_at"],
      "next_run_at" => record["next_run_at"],
      "ended_at" => record["ended_at"],
      "ended_reason" => record["ended_reason"],
      "task_conversation_id" => record["task_conversation_id"],
      "agent_id" => record["agent_id"],
      "session_id" => record["session_id"],
      "name" => record["name"],
      "path" => record["elf_path"],
      "artifact_sha256" => record["elf_sha256"],
      "config" => record["config"] || %{},
      "status" => record["status"],
      "paused_by" => record["paused_by"],
      "failure" => record["failure"],
      "exit_code" => record["exit_code"],
      "incarnation" => record["incarnation"] || 0,
      "node" => record["incarnation_node"],
      "restart_count" => record["restart_count"] || 0,
      "created_at" => record["created_at"],
      "updated_at" => record["updated_at"],
      "last_notified_at" => record["last_notified_at"]
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
    |> put_present("read_only", if(read_only?(record), do: true, else: nil))
  end

  defp runtime_view(%{"object_id" => object_id, "incarnation_node" => node} = record)
       when is_binary(object_id) do
    checkpoint = %{"checkpoint" => record["checkpoint"]}

    if node == Atom.to_string(node()) do
      case Host.object_get(object_id) do
        {:ok, status} ->
          status =
            case Host.last_host_error(object_id) do
              %{} = error -> Map.put(status, "last_host_error", error)
              nil -> status
            end

          Map.merge(checkpoint, %{"runtime" => status})

        {:error, _} ->
          Map.merge(checkpoint, %{"runtime" => %{"state" => "detached"}})
      end
    else
      Map.merge(checkpoint, %{"runtime" => %{"state" => "remote", "node" => node}})
    end
  end

  defp runtime_view(record), do: %{"checkpoint" => record["checkpoint"]}

  # ---- helpers --------------------------------------------------------------

  defp notify_lifecycle(record, dedup_suffix, text) do
    label =
      if record["name"] in [nil, ""],
        do: record["id"],
        else: "#{record["name"]} (#{record["id"]})"

    Capabilities.deliver_notification(
      record,
      "Background loop #{label} #{text}.",
      "lifecycle:" <> dedup_suffix,
      lifecycle: true
    )
  end

  # `create/2` reads the file the way the Agent sees it (visibility rules
  # included) and checks it is an ELF of the size the runtime accepts.
  defp read_artifact(ctx, path) do
    case FileBackend.read(ctx, path) do
      {:ok, <<0x7F, "ELF", _::binary>> = elf, _} when byte_size(elf) <= @max_elf_bytes ->
        {:ok, elf}

      {:ok, _, _} ->
        {:error, :invalid_artifact}

      {:error, :not_found} ->
        {:error, :artifact_not_found}

      {:error, _} = error ->
        error
    end
  end

  defp require_session_id(ctx) do
    case Map.get(ctx, :session_id) || Map.get(ctx, "session_id") ||
           Map.get(ctx, :task_worker_session_id) do
      sid when is_binary(sid) ->
        sid = String.trim(sid)
        if Ids.valid_session_id?(sid), do: {:ok, sid}, else: {:error, :invalid_session_id}

      _ ->
        {:error, :missing_session_id}
    end
  end

  defp required_text(attrs, key) do
    case text(attrs[key] || attrs[String.to_atom(key)]) do
      "" -> {:error, {:missing, key}}
      value -> {:ok, value}
    end
  end

  # A trigger is optional: `every_minutes` (5 to 1440), or `cron` with an
  # IANA `timezone` that defaults to the timezone of the request the round
  # serves (sealed on the source), else UTC. The resolved zone is stored, so
  # later runs never depend on the round.
  defp trigger(attrs, ctx) do
    cron = (attrs["cron"] || attrs[:cron]) |> text() |> String.trim()
    timezone = (attrs["timezone"] || attrs[:timezone]) |> text() |> String.trim()
    minutes = attrs["every_minutes"] || attrs[:every_minutes]

    cond do
      cron == "" and timezone == "" and is_nil(minutes) ->
        {:ok, nil}

      not is_nil(minutes) and (cron != "" or timezone != "") ->
        {:error, {:invalid, "trigger"}}

      not is_nil(minutes) ->
        if is_integer(minutes) and minutes in 5..1440,
          do: {:ok, %{"every_minutes" => minutes}},
          else: {:error, {:invalid, "every_minutes"}}

      cron == "" ->
        {:error, {:missing, "cron"}}

      true ->
        timezone = if timezone == "", do: source_timezone(ctx), else: timezone

        if schedules_mod().valid_cron?(cron, timezone),
          do: {:ok, %{"cron" => cron, "timezone" => timezone}},
          else: {:error, {:invalid, "cron"}}
    end
  end

  defp source_timezone(ctx) do
    [SalixStore.ActingPerson.origin(ctx) | List.wrap(Map.get(ctx, :trusted_origins))]
    |> Enum.find_value("UTC", fn
      %{"source_timezone" => zone} when is_binary(zone) and zone != "" -> zone
      _ -> nil
    end)
  end

  defp optional_read_only(nil), do: {:ok, false}
  defp optional_read_only(value) when is_boolean(value), do: {:ok, value}
  defp optional_read_only(_value), do: {:error, {:invalid, "read_only"}}

  defp optional_name(nil), do: {:ok, nil}

  defp optional_name(value) do
    name = value |> text() |> String.trim()

    cond do
      name == "" -> {:ok, nil}
      String.length(name) > @max_name_chars -> {:error, {:invalid, "name"}}
      true -> {:ok, name}
    end
  end

  defp validate_config(nil), do: {:ok, %{}}

  defp validate_config(config) when is_map(config) do
    sanitized = Map.drop(config, ["owned_by_widget_id", "owned_by_workspace_id"])

    with :ok <-
           bounded_json(
             sanitized,
             @max_config_bytes,
             {:invalid, "config_too_large"},
             {:invalid, "config_not_encodable"}
           ) do
      {:ok, sanitized}
    end
  end

  defp validate_config(_), do: {:error, {:invalid, "config"}}

  defp widget_ownership_stamp(widget_id, group_id)
       when is_binary(widget_id) and widget_id != "" and is_binary(group_id) and group_id != "" do
    %{"owned_by_widget_id" => widget_id, "owned_by_workspace_id" => group_id}
  end

  defp widget_ownership_stamp(_widget_id, _group_id), do: nil

  defp normalize_request_target_widget_id(nil, _group_id), do: {:ok, nil}

  defp normalize_request_target_widget_id(val, group_id) when is_binary(val) do
    trimmed = String.trim(val)

    cond do
      trimmed == "" -> {:ok, nil}
      is_binary(group_id) and group_id != "" -> {:ok, trimmed}
      true -> {:error, {:invalid, "target_widget_id"}}
    end
  end

  defp normalize_request_target_widget_id(_other, _group_id),
    do: {:error, {:invalid, "target_widget_id"}}

  defp parse_explicit_target_widget_id(nil), do: {:ok, :none}

  defp parse_explicit_target_widget_id(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: {:ok, :none}, else: {:ok, {:explicit, trimmed}}
  end

  defp parse_explicit_target_widget_id(_other), do: {:error, {:invalid, "target_widget_id"}}

  defp resolve_create_widget_target(raw_explicit, existing, task, ctx, group_id) do
    with {:ok, parsed} <- parse_explicit_target_widget_id(raw_explicit),
         :ok <- ensure_widget_pin_policy_for_loop(parsed, ctx) do
      existing_widget =
        if is_map(existing) and is_map(existing["config"]) do
          case existing["config"]["owned_by_widget_id"] do
            id when is_binary(id) and id != "" -> id
            _ -> nil
          end
        else
          nil
        end

      case {existing_widget, parsed} do
        {w_task, :none} when is_binary(w_task) ->
          {:ok, w_task}

        {w_task, {:explicit, w_task}} when is_binary(w_task) ->
          {:ok, w_task}

        {w_task, {:explicit, _other}} when is_binary(w_task) ->
          {:error, :forbidden}

        {nil, {:explicit, widget_id}} ->
          if is_binary(group_id) and group_id != "" do
            with :ok <- authorize_worker_loop_target(ctx, group_id, widget_id) do
              {:ok, widget_id}
            end
          else
            {:error, {:invalid, "target_widget_id"}}
          end

        {nil, :none} ->
          resolve_sealed_worker_widget_target(ctx, group_id, task, existing)
      end
    end
  end

  defp ensure_widget_pin_policy_for_loop({:explicit, _}, ctx) do
    if SalixAgent.CollaborationPolicy.allowed_tool?(ctx, "home.widget.pin") do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp ensure_widget_pin_policy_for_loop(:none, _ctx), do: :ok

  defp authorize_worker_loop_target(ctx, group_id, widget_id) do
    if Map.get(ctx, :role) == "worker" or Map.get(ctx, "role") == "worker" do
      case SalixAgent.Tools.HomeWidgets.authorize_widget_write(group_id, widget_id, ctx) do
        {:ok, _widget} -> :ok
        {:error, _} = error -> error
      end
    else
      :ok
    end
  end

  defp resolve_sealed_worker_widget_target(ctx, group_id, task, _existing) do
    if (Map.get(ctx, :role) == "worker" or Map.get(ctx, "role") == "worker") and
         is_binary(group_id) and group_id != "" and
         SalixAgent.CollaborationPolicy.allowed_tool?(ctx, "home.widget.pin") do
      case SalixAgent.Tools.HomeWidgets.resolve_sealed_worker_widget_target(ctx, task) do
        {:ok, widget_id, :full} -> {:ok, widget_id}
        {:ok, _widget_id, :content_only} -> {:error, :forbidden}
        :none -> {:ok, nil}
      end
    else
      {:ok, nil}
    end
  end

  defp apply_widget_ownership(config, nil), do: {:ok, config}

  defp apply_widget_ownership(config, stamp) when is_map(config) and is_map(stamp) do
    stamped = Map.merge(config, stamp)

    with :ok <-
           bounded_json(
             stamped,
             @max_config_bytes,
             {:invalid, "config_too_large"},
             {:invalid, "config_not_encodable"}
           ) do
      {:ok, stamped}
    end
  end

  # A value that Jason cannot encode (a string that is not valid UTF-8, for
  # example) is refused before it is stored: a stored value is encoded again
  # on every load, so it must never fail there.
  defp bounded_json(value, limit, too_large, not_encodable) do
    case Jason.encode(value) do
      {:ok, encoded} when byte_size(encoded) <= limit -> :ok
      {:ok, _} -> {:error, too_large}
      {:error, _} -> {:error, not_encodable}
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp sha256_hex(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  defp store, do: SystemsRuntime.get_env(:salix_agent, :loops_store_mod, Store)

  defp retry_store_unavailable(fun), do: retry_store_unavailable(fun, @store_retry_delays_ms)

  defp retry_store_unavailable(fun, delays) do
    case fun.() do
      {:error, :unavailable} ->
        case delays do
          [delay | rest] ->
            SystemsClock.sleep(delay)
            retry_store_unavailable(fun, rest)

          [] ->
            {:error, :unavailable}
        end

      other ->
        other
    end
  end

  defp now_ms, do: SystemsClock.system_time(:millisecond)

  defp emit(operation, outcome, duration \\ 0) do
    Salix.Telemetry.emit_operation("salix_agent", operation, "loop", outcome, duration)
  end
end
