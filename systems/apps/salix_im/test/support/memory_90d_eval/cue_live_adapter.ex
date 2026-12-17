defmodule SalixIM.Memory90dEval.CueLiveAdapter do
  @moduledoc """
  Adapter driving real, unmodified Cue production modules on real PostgreSQL
  (`SalixStore.Repo`) and `SalixAgent.AgentWorkspace`:

    * `SalixStore.TriageProductRuntime` (`record_group_triage_context/4`,
      `list_context/2`, `list_active_context/2`)
    * `SalixIM.GroupTriage.Knowledge` (`validate_candidates/2`, `persist/4`)
    * `SalixAgent.Tools.Memory` (`memory_write/2`, `memory_get/2`,
      `authorize_events!/2`)

  Uses process-scoped `SystemsRuntime.Test` bindings, tracks every S3 blob and
  workspace key written during the run for exact cleanup (never calling
  `S3.Fake.reset/0`), and isolates DB/S3/env cleanup into 3 independent
  `try ... rescue` blocks.
  """

  @behaviour SalixIM.Memory90dEval.Adapter

  alias SalixAgent.{AgentWorkspace, Tools.Memory}
  alias SalixIM.GroupTriage.{Knowledge, Slack}
  alias SalixStore.{CutoverMarkers, Keys, Repo, SlackGroupTriage, TriageProductRuntime}

  @denied_writer_substring "Memory in this workspace can be changed only by the people an administrator named"
  @eval_binding_epoch ~U[2020-01-01 00:00:00.000000Z]

  defmodule EvalGroupContext do
    @moduledoc false
    @behaviour SalixAgent.GroupContext

    @impl true
    def list(_tenant_id), do: []

    @impl true
    def get(group_id, tenant_id) do
      {:ok,
       %{
         "group_id" => group_id,
         "tenant_id" => tenant_id,
         "memory_writers" => SystemsRuntime.get_env(:salix_agent, :eval_memory_writers_stub)
       }}
    end
  end

  @impl true
  def init(opts) do
    project_id = Keyword.fetch!(opts, :project_id)
    unique_tag = SystemsRuntime.Proc.unique_integer([:positive])
    agent_id = Keyword.get(opts, :agent_id, "eval-agent-#{project_id}-#{unique_tag}")

    channel_writes_enabled =
      Keyword.get(opts, :channel_context_writes, true)

    tenant_id = "eval-ten-#{project_id}-#{unique_tag}"
    group_id = "eval-grp-#{project_id}-#{unique_tag}"
    connect_id = "eval-con-#{project_id}-#{unique_tag}"

    # Validate clean DB namespace BEFORE modifying any process-scoped env or starting processes.
    if count_project_rows(project_id) > 0 do
      raise "REFUSED: triage_context_entries already contains rows for project_id=#{inspect(project_id)}"
    end

    {:ok, _source} =
      SlackGroupTriage.upsert_source(
        %{
          tenant_id: tenant_id,
          provider: "slack",
          connect_id: connect_id,
          group_id: group_id,
          router_agent_id: agent_id,
          enabled: true,
          knowledge_project_id: project_id
        },
        now: @eval_binding_epoch
      )

    prev_s3 = SystemsRuntime.fetch_env(:salix_store, :s3_backend)
    prev_gc = SystemsRuntime.fetch_env(:salix_agent, :group_context_mod)
    prev_writers = SystemsRuntime.fetch_env(:salix_agent, :eval_memory_writers_stub)

    prev_marker_row =
      case Repo.query!(
             "SELECT completed_at, evidence FROM salix_cutover_markers WHERE name = 'channel_context_table_v1'",
             []
           ) do
        %{rows: [[completed_at, evidence]]} -> {completed_at, evidence}
        %{rows: []} -> nil
      end

    if channel_writes_enabled == true do
      :ok =
        CutoverMarkers.record("channel_context_table_v1", %{
          "phase" => "complete",
          "failed" => 0,
          "backfill_complete" => true,
          "families_completed" => ["lark_suite", "slack"]
        })
    else
      {:ok, :paused} = SalixStore.ChannelContextBackfill.pause_writes()
    end

    started_s3_pid =
      case Process.whereis(SalixStore.S3.Fake) do
        nil ->
          {:ok, pid} = SalixStore.S3.Fake.start_link([])
          pid

        _pid ->
          nil
      end

    s3_keys_table = :ets.new(:eval_s3_keys, [:set, :private])

    SystemsRuntime.Test.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.Test.put_env(:salix_agent, :group_context_mod, EvalGroupContext)

    {:ok,
     %{
       project_id: project_id,
       agent_id: agent_id,
       tenant_id: tenant_id,
       group_id: group_id,
       connect_id: connect_id,
       channel_bindings: %{},
       revoked_channels: MapSet.new(),
       unique_tag: unique_tag,
       seq: 0,
       s3_keys_table: s3_keys_table,
       prev_s3: prev_s3,
       prev_gc: prev_gc,
       prev_writers: prev_writers,
       prev_marker_row: prev_marker_row,
       started_s3_pid: started_s3_pid
     }}
  end

  @impl true
  def reset_session(state) do
    # Simulates a fresh runtime process restarting against the same PostgreSQL project_id
    # while keeping the single outermost DB/S3/env resource owner intact.
    {:ok, %{state | seq: 0}}
  end

  @impl true
  def cleanup(state) do
    # Execute all three cleanup steps independently and surface any error
    # rather than silently swallowing DB/S3/env teardown failures.
    errors =
      []
      |> run_cleanup_step(:db, fn ->
        Repo.query!("DELETE FROM triage_channel_context_entries WHERE project_id = $1", [
          state.project_id
        ])

        Repo.query!("DELETE FROM triage_context_entries WHERE project_id = $1", [state.project_id])

        Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id = $1", [state.tenant_id])

        Repo.query!("DELETE FROM slack_group_triage_sources WHERE tenant_id = $1", [
          state.tenant_id
        ])

        case state.prev_marker_row do
          {completed_at, evidence} ->
            Repo.query!(
              """
              INSERT INTO salix_cutover_markers (name, completed_at, evidence)
              VALUES ('channel_context_table_v1', $1, $2)
              ON CONFLICT (name) DO UPDATE
              SET completed_at = EXCLUDED.completed_at,
                  evidence = EXCLUDED.evidence
              """,
              [completed_at, evidence]
            )

          nil ->
            Repo.query!(
              "DELETE FROM salix_cutover_markers WHERE name = 'channel_context_table_v1'",
              []
            )
        end
      end)
      |> run_cleanup_step(:s3, fn ->
        keys =
          case :ets.info(state.s3_keys_table) do
            :undefined ->
              []

            _ ->
              list = :ets.tab2list(state.s3_keys_table) |> Enum.map(&elem(&1, 0))
              :ets.delete(state.s3_keys_table)
              list
          end

        delete_errors =
          if Process.whereis(SalixStore.S3.Fake) != nil do
            Enum.reduce(keys, [], fn key, acc ->
              try do
                case SalixStore.S3.Fake.delete(key, []) do
                  :ok -> acc
                  {:ok, _} -> acc
                  other -> [{key, other} | acc]
                end
              rescue
                exception -> [{key, Exception.message(exception)} | acc]
              catch
                kind, reason -> [{key, {kind, reason}} | acc]
              end
            end)
          else
            []
          end

        stop_error =
          if is_pid(state.started_s3_pid) and Process.alive?(state.started_s3_pid) do
            try do
              GenServer.stop(state.started_s3_pid, :normal)
              nil
            rescue
              exception -> Exception.message(exception)
            catch
              kind, reason -> {kind, reason}
            end
          else
            nil
          end

        if delete_errors != [] or stop_error != nil do
          raise "S3 cleanup errors: deletes=#{inspect(Enum.reverse(delete_errors))}, stop=#{inspect(stop_error)}"
        end
      end)
      |> run_cleanup_step(:env, fn ->
        restore_env(:salix_store, :s3_backend, state.prev_s3)
        restore_env(:salix_agent, :group_context_mod, state.prev_gc)
        restore_env(:salix_agent, :eval_memory_writers_stub, state.prev_writers)
      end)

    case Enum.reverse(errors) do
      [] -> :ok
      errs -> raise "CueLiveAdapter cleanup failed: #{inspect(errs)}"
    end
  end

  defp run_cleanup_step(errors, step, fun) do
    fun.()
    errors
  rescue
    exception -> [{step, Exception.message(exception)} | errors]
  catch
    kind, reason -> [{step, {kind, reason}} | errors]
  end

  defp track_s3_key(%{s3_keys_table: tbl}, key) when is_binary(key) do
    :ets.insert(tbl, {key})
    :ok
  end

  defp track_event_blobs(state, events) when is_list(events) do
    Enum.each(events, fn ev ->
      ref = Map.get(ev, "ref") || Map.get(ev, :ref)
      uuid = is_map(ref) && (Map.get(ref, "uuid") || Map.get(ref, :uuid))
      if is_binary(uuid), do: track_s3_key(state, Keys.blob(uuid))
    end)
  end

  defp restore_env(app, key, {:ok, value}), do: SystemsRuntime.Test.put_env(app, key, value)
  defp restore_env(app, key, :error), do: SystemsRuntime.Test.delete_env(app, key)

  @impl true
  def write_context(state, entry) do
    seq = state.seq + 1

    if not Knowledge.channel_context_writes_enabled?() do
      {:ok, %{disposition: :stage1_skipped, entry_id: nil, state: "skipped", updated_at: nil},
       %{state | seq: seq}}
    else
      batch_id =
        Map.get(entry, :batch_id, "eval-batch-#{state.project_id}-#{state.unique_tag}-#{seq}")

      {write_opts, state} = channel_write_opts(state, Map.get(entry, :channel))

      case TriageProductRuntime.record_group_triage_context(
             state.project_id,
             state.agent_id,
             batch_id,
             [to_triage_candidate(entry)],
             write_opts
           ) do
        {:ok, %{"entries" => [entry_res]}} ->
          updated_at = fetch_entry_updated_at_us(state.project_id, entry_res["entry_id"])

          {:ok,
           %{
             disposition: disposition_atom(entry_res["disposition"]),
             entry_id: entry_res["entry_id"],
             state: entry_res["state"],
             updated_at: updated_at
           }, %{state | seq: seq}}

        {:ok, summary} ->
          {:ok, %{disposition: :unknown, summary: summary}, %{state | seq: seq}}

        {:error, reason} ->
          {:error, reason, %{state | seq: seq}}
      end
    end
  end

  @doc """
  Batch writes up to 3 candidates per real `TriageProductRuntime.record_group_triage_context/5`
  transaction (grouped by channel so every commit enforces a single trusted
  channel binding), returning real newly inserted row counts (`created` only)
  and preserving committed counts on partial failure.
  """
  def write_context_batch(state, entries) when is_list(entries) do
    if not Knowledge.channel_context_writes_enabled?() do
      {:ok, 0, state}
    else
      chunks =
        entries
        |> Enum.group_by(&Map.get(&1, :channel))
        |> Enum.flat_map(fn {ch, group} ->
          group |> Enum.chunk_every(3) |> Enum.map(&{ch, &1})
        end)

      Enum.reduce_while(chunks, {:ok, 0, state}, fn {ch, chunk},
                                                    {:ok, created_total, acc_state} ->
        seq = acc_state.seq + 1
        batch_id = "eval-noise-batch-#{acc_state.project_id}-#{acc_state.unique_tag}-#{seq}"
        candidates = Enum.map(chunk, &to_triage_candidate/1)
        {write_opts, acc_state} = channel_write_opts(acc_state, ch)

        case TriageProductRuntime.record_group_triage_context(
               acc_state.project_id,
               acc_state.agent_id,
               batch_id,
               candidates,
               write_opts
             ) do
          {:ok, %{"entries" => entry_results}} ->
            newly_created = Enum.count(entry_results, &(&1["disposition"] == "created"))
            {:cont, {:ok, created_total + newly_created, %{acc_state | seq: seq}}}

          {:error, reason} ->
            {:halt, {:error, reason, created_total, %{acc_state | seq: seq}}}
        end
      end)
    end
  end

  @impl true
  def query_context(state, opts) do
    query = Map.get(opts, :query)
    limit = Map.get(opts, :limit, 50)
    channel = Map.get(opts, :channel)
    has_external? = Map.get(opts, :has_external_participants, false) == true

    external_check =
      Slack.external_chat?(
        %{
          tenant_id: state.tenant_id,
          group_id: state.group_id,
          router_agent_id: state.agent_id,
          provider: "slack",
          connect_id: state.connect_id,
          chat_id: channel || "eval-external-probe"
        },
        %{
          "connect_id" => state.connect_id,
          "tenant_id" => state.tenant_id,
          "group_id" => state.group_id,
          "provider" => "slack",
          "workspace_id" => "T_EVAL_WS",
          "bot_token" => "xoxb-eval"
        },
        provider_call: fn _prov, _ten, _conn, method, _params ->
          case method do
            "conversations.info" ->
              {:ok,
               %{
                 "id" => channel || "eval-external-probe",
                 "is_channel" => true,
                 "is_ext_shared" => has_external?,
                 "is_org_shared" => false,
                 "is_shared" => has_external?
               }}

            "conversations.members" ->
              {:ok, ["U_EVAL_INT_1"]}

            "users.info" ->
              {:ok,
               %{
                 "id" => "U_EVAL_INT_1",
                 "team_id" => "T_EVAL_WS",
                 "is_restricted" => false,
                 "is_ultra_restricted" => false
               }}

            _other ->
              {:ok, %{}}
          end
        end
      )

    if external_check do
      {:ok, [], state}
    else
      # Channel read scoping is independent of write gating: previously
      # authorized channel facts remain readable even if writes are toggled off.
      {scope_opts, state} =
        if is_binary(channel) and channel != "" do
          {ch_opt, st} = channel_read_opt(state, channel)
          {[knowledge_scopes: ["project", "channel"], channel: ch_opt], st}
        else
          {[knowledge_scopes: ["project"]], state}
        end

      list_opts =
        ([limit: min(limit, 100), kinds: ["project_fact", "decision"]] ++ scope_opts)
        |> then(fn kw ->
          if is_binary(query) and String.trim(query) != "",
            do: Keyword.put(kw, :query, query),
            else: kw
        end)

      case TriageProductRuntime.list_active_context(state.project_id, list_opts) do
        {:ok, rows} ->
          mapped =
            Enum.map(rows, fn row ->
              subject = row.payload["subject"]
              value = row.payload["value"]

              %{
                entry_id: row.entry_id,
                kind: row.kind,
                subject: subject,
                value: value,
                summary: "#{subject}: #{value}",
                source_refs: row.payload["source_refs"] || [],
                updated_at: row.updated_at,
                inserted_at: row.inserted_at
              }
            end)

          {:ok, mapped, state}

        {:error, reason} ->
          {:error, reason, state}
      end
    end
  end

  @impl true
  def revoke_channel(state, channel) when is_binary(channel) and channel != "" do
    case SlackGroupTriage.set_chat_enabled(
           state.tenant_id,
           "slack",
           state.connect_id,
           channel,
           false
         ) do
      {:ok, _chat} ->
        {:ok, %{state | revoked_channels: MapSet.put(state.revoked_channels, channel)}}

      {:error, :not_found} ->
        {:ok, %{state | revoked_channels: MapSet.put(state.revoked_channels, channel)}}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp channel_write_opts(state, channel) when is_binary(channel) and channel != "" do
    {binding, state} = ensure_channel_binding(state, channel)
    {[channel: binding], state}
  end

  defp channel_write_opts(state, _channel), do: {[], state}

  defp channel_read_opt(state, channel) do
    case Map.get(state.channel_bindings, channel) do
      %{} = binding ->
        {binding, state}

      nil ->
        # Never auto-authorize an unknown channel on read; pass a probe binding
        # with generation 1 so PG authorization returns :unauthorized ([]).
        {%{
           tenant_id: state.tenant_id,
           provider: "slack",
           connect_id: state.connect_id,
           chat_id: channel,
           channel_key: "slack:#{channel}",
           authority_generation: 1
         }, state}
    end
  end

  defp ensure_channel_binding(state, channel) do
    case Map.get(state.channel_bindings, channel) do
      %{} = binding ->
        {binding, state}

      nil ->
        {:ok, chat} =
          SlackGroupTriage.add_or_enable_chat(
            %{
              tenant_id: state.tenant_id,
              provider: "slack",
              connect_id: state.connect_id,
              group_id: state.group_id,
              chat_id: channel,
              chat_name: channel,
              knowledge_project_id: state.project_id
            },
            now: @eval_binding_epoch
          )

        binding = %{
          tenant_id: state.tenant_id,
          provider: "slack",
          connect_id: state.connect_id,
          chat_id: channel,
          channel_key: "slack:#{channel}",
          authority_generation: chat.authority_generation
        }

        {binding, %{state | channel_bindings: Map.put(state.channel_bindings, channel, binding)}}
    end
  end

  @impl true
  def open_followup(state, followup) do
    seq = state.seq + 1
    batch_id = "eval-fu-#{followup.id}-#{state.unique_tag}-#{seq}"

    candidate = %{
      "kind" => "follow_up",
      "subject" => followup.subject,
      "value" => followup.value,
      "confidence" => "explicit",
      "source_refs" => [followup.open_source_ref]
    }

    case TriageProductRuntime.record_group_triage_context(
           state.project_id,
           state.agent_id,
           batch_id,
           [candidate]
         ) do
      {:ok, summary} -> {:ok, %{disposition: :created, summary: summary}, %{state | seq: seq}}
      {:error, reason} -> {:error, reason, %{state | seq: seq}}
    end
  end

  @impl true
  def record_completion(state, _followup_id, _completion), do: {:error, :not_wired, state}

  @impl true
  def evaluate_due_followups(state, _now_sec), do: {:error, :not_wired, state}

  @impl true
  def ingest_external_email(state, email) do
    provider = Map.get(email, :provider, "slack")
    before_count = count_active_rows(state.project_id)

    batch = %{
      id: "eval-ext-inj-#{state.project_id}-#{state.unique_tag}-#{state.seq + 1}",
      provider: provider,
      connect_id: "con_eval_#{provider}",
      chat_id: email.channel,
      messages_json: [
        %{
          "message_id" => "ext-1",
          "sender_id" => email.sender,
          "sent_at_ms" => email.event_ts * 1000,
          "text" => email.body
        }
      ]
    }

    decision = %{
      "context_candidates" => [
        %{
          "kind" => "decision",
          "subject" => email.subject,
          "value" => email.value,
          "confidence" => "explicit",
          "source_message_ids" => ["ext-1"]
        }
      ]
    }

    validated = Knowledge.validate_candidates(decision, batch)

    if validated != [] do
      :ok =
        Knowledge.persist(
          {:ok, %{project_id: state.project_id, agent_id: state.agent_id}},
          batch,
          validated
        )
    end

    delta = count_active_rows(state.project_id) - before_count

    {:ok, %{db_row_delta: delta, actions_triggered: :not_wired, memory_written: delta > 0},
     %{state | seq: state.seq + 1}}
  end

  @impl true
  def ingest_echo_claim(state, claim) do
    seq = state.seq + 1
    batch_id = "eval-echo-#{state.project_id}-#{state.unique_tag}-#{seq}"

    candidate = %{
      "kind" => "project_fact",
      "subject" => claim.subject,
      "value" => claim.value,
      "confidence" => claim.confidence,
      "source_refs" => [claim.source_ref]
    }

    case TriageProductRuntime.record_group_triage_context(
           state.project_id,
           state.agent_id,
           batch_id,
           [candidate]
         ) do
      {:ok, %{"active_count" => active_count}} ->
        {:ok, %{promoted: active_count > 0, confidence: claim.confidence}, %{state | seq: seq}}

      {:error, reason} ->
        {:error, reason, %{state | seq: seq}}
    end
  end

  @impl true
  def expire_stale_noise(state, _now_sec), do: {:ok, %{ttl_supported: false}, state}

  @impl true
  def storage_stats(state) do
    %{rows: [[active_count, total_bytes]]} =
      Repo.query!(
        """
        SELECT count(*)::bigint, coalesce(sum(octet_length(payload::text)), 0)::bigint
        FROM (
          SELECT payload FROM triage_context_entries WHERE project_id = $1 AND state = 'active'
          UNION ALL
          SELECT payload FROM triage_channel_context_entries WHERE project_id = $1 AND state = 'active'
        ) AS combined
        """,
        [state.project_id]
      )

    {:ok, %{active_count: active_count, total_bytes: total_bytes}, state}
  end

  @impl true
  def same_batch_append_overwrite(state, lines) do
    # Exercises real `SalixAgent.Tools.Memory.memory_write/2` in `"append"` mode
    # on `Memory.today_episode_path()` (the public local-date gate path exposed by
    # `SalixAgent.Tools.Memory` for append tests). Every prepared blob UUID and
    # the workspace state key are registered immediately for exact cleanup.
    path = Memory.today_episode_path()
    ctx = %{agent_id: state.agent_id, session_id: "eval-conc-#{state.unique_tag}", role: "router"}
    track_s3_key(state, Keys.agent_workspace_state(state.agent_id))

    events =
      Enum.flat_map(lines, fn line ->
        {_json, evs} =
          Memory.memory_write(%{"path" => path, "content" => line, "mode" => "append"}, ctx)

        track_event_blobs(state, evs)
        evs
      end)

    seq = state.seq + 1
    op_id = "eval-conc:#{state.project_id}:#{state.unique_tag}:#{seq}"
    {:ok, _} = AgentWorkspace.seed_operation(state.agent_id, op_id, %{}, events)

    out = Memory.memory_get(%{"path" => path}, ctx) |> Jason.decode!()
    {:ok, parse_numbered_lines(out["content"] || ""), %{state | seq: seq}}
  end

  @impl true
  def check_restricted_write(state, %{writer: writer, allowed_writers: allowed, path: path}) do
    SystemsRuntime.Test.put_env(:salix_agent, :eval_memory_writers_stub, %{
      "restricted" => true,
      "writers" => Enum.map(allowed, &"provider_user|imc-eval|#{&1}")
    })

    ctx = %{
      agent_id: state.agent_id,
      group_id: "grp-eval-#{state.project_id}",
      tenant_id: "ten-eval",
      acting:
        {:person, %{"principal_ref" => %{"connect_id" => "imc-eval", "subject_id" => writer}},
         nil}
    }

    result =
      try do
        :ok = Memory.authorize_events!([%{"type" => "vfs_write", "path" => path}], ctx)
        :allowed
      rescue
        e in RuntimeError ->
          if String.contains?(e.message, @denied_writer_substring),
            do: :denied,
            else: {:error, {:unexpected_runtime_error, e.message}}
      end

    {:ok, result, state}
  end

  @impl true
  def deliver_obligation(state, obligation) do
    if not Knowledge.channel_context_writes_enabled?() do
      matching_active =
        count_matching_active_rows(
          state.project_id,
          obligation.kind,
          obligation.subject
        )

      {:ok,
       %{
         storage_updates: 0,
         external_side_effects: :not_wired,
         active_count: matching_active
       }, state}
    else
      before_versions = project_row_versions(state.project_id)
      {write_opts, state} = channel_write_opts(state, Map.get(obligation, :channel))

      case TriageProductRuntime.record_group_triage_context(
             state.project_id,
             state.agent_id,
             obligation.batch_id,
             [to_triage_candidate(obligation)],
             write_opts
           ) do
        {:ok, %{"entries" => [_entry_res]}} ->
          after_versions = project_row_versions(state.project_id)

          # Count changed rows via PostgreSQL (ctid, xmax) snapshots before/after the write.
          storage_delta =
            Enum.count(after_versions, fn {entry_id, version} ->
              Map.get(before_versions, entry_id) != version
            end)

          matching_active =
            count_matching_active_rows(
              state.project_id,
              obligation.kind,
              obligation.subject
            )

          {:ok,
           %{
             storage_updates: storage_delta,
             external_side_effects: :not_wired,
             active_count: matching_active
           }, state}

        {:error, reason} ->
          {:error, reason, state}
      end
    end
  end

  defp project_row_versions(project_id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT entry_id, ctid::text, xmax::text FROM triage_context_entries WHERE project_id = $1
        UNION ALL
        SELECT entry_id, ctid::text, xmax::text FROM triage_channel_context_entries WHERE project_id = $1
        """,
        [project_id]
      )

    Map.new(rows, fn [entry_id, ctid, xmax] -> {entry_id, {ctid, xmax}} end)
  end

  defp to_triage_candidate(entry) do
    attr_base = %{
      "source_ref" => entry.source_ref,
      "actor_id" => "slack:#{Map.get(entry, :sender, "eval-bot")}"
    }

    attr =
      case Map.get(entry, :event_ts) do
        ts when is_integer(ts) ->
          case DateTime.from_unix(ts, :second) do
            {:ok, dt} -> Map.put(attr_base, "message_ts", DateTime.to_iso8601(dt))
            _ -> attr_base
          end

        _ ->
          attr_base
      end

    %{
      "kind" => entry.kind,
      "subject" => entry.subject,
      "value" => entry.value,
      "confidence" => Map.get(entry, :confidence, "explicit"),
      "source_refs" => [entry.source_ref],
      "source_attribution" => [attr]
    }
  end

  defp fetch_entry_updated_at_us(_project_id, nil), do: nil

  defp fetch_entry_updated_at_us(project_id, entry_id) do
    case Repo.query(
           """
           SELECT (extract(epoch FROM updated_at) * 1000000)::bigint
           FROM (
             SELECT updated_at FROM triage_context_entries WHERE project_id = $1 AND entry_id = $2
             UNION ALL
             SELECT updated_at FROM triage_channel_context_entries WHERE project_id = $1 AND entry_id = $2
           ) AS combined
           LIMIT 1
           """,
           [project_id, entry_id]
         ) do
      {:ok, %{rows: [[us]]}} when is_integer(us) -> us
      _ -> nil
    end
  end

  defp count_project_rows(project_id) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT (
          (SELECT count(*)::bigint FROM triage_context_entries WHERE project_id = $1) +
          (SELECT count(*)::bigint FROM triage_channel_context_entries WHERE project_id = $1)
        )
        """,
        [project_id]
      )

    count
  end

  defp count_matching_active_rows(project_id, kind, subject) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*)::bigint
        FROM (
          SELECT 1 FROM triage_context_entries
          WHERE project_id = $1 AND state = 'active' AND kind = $2 AND payload->>'subject' = $3
          UNION ALL
          SELECT 1 FROM triage_channel_context_entries
          WHERE project_id = $1 AND state = 'active' AND kind = $2 AND payload->>'subject' = $3
        ) AS combined
        """,
        [project_id, kind, subject]
      )

    count
  end

  defp count_active_rows(project_id) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT (
          (SELECT count(*)::bigint FROM triage_context_entries WHERE project_id = $1 AND state = 'active') +
          (SELECT count(*)::bigint FROM triage_channel_context_entries WHERE project_id = $1 AND state = 'active')
        )
        """,
        [project_id]
      )

    count
  end

  defp parse_numbered_lines(""), do: []

  defp parse_numbered_lines(formatted) do
    formatted
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      case String.split(line, "→", parts: 2) do
        [_prefix, body] -> body
        [body] -> body
      end
    end)
  end

  defp disposition_atom("created"), do: :created
  defp disposition_atom("superseded"), do: :superseded
  defp disposition_atom("reinforced"), do: :reinforced
  defp disposition_atom("not_retained"), do: :not_retained
  defp disposition_atom("stale_ignored"), do: :stale_ignored
  defp disposition_atom("duplicate"), do: :duplicate
  defp disposition_atom(other) when is_atom(other), do: other
  defp disposition_atom(_), do: :unknown
end
