defmodule Salix.Bindings.MeetingMemory do
  @moduledoc """
  Projects a finished meeting's summary into the group's user-facing agent
  memory so it is recalled when people later talk to that agent.

  Salix memory has no automatic preload; it is retrieved through the
  `memory.search`/`memory.get` tools. Writing the summary into the group's
  router agent memory makes it searchable by the agent users actually converse
  with — the Salix equivalent of a shared team memory. The meeting agent itself
  is hidden and never chatted with, so writing there would silo the memory.

  Each meeting gets its own file at `/memory/meetings/<meeting-id>.md`
  (mirroring commaboard's `memory/team/meetings/meeting-<id>.md`). One file per
  meeting means the write is a pure overwrite — no read-modify-write over a
  shared episode file, so concurrent projections (or the agent's own
  `memory.write`) cannot lose each other's updates. Re-delivery overwrites the
  same file idempotently.

  The Router's glossary (`Salix.Bindings.MeetingGlossary`) corrects each
  projection. When the glossary changed since the last projection, the
  earlier meeting files are corrected in the same workspace operation, at
  most 200 of them, and `/memory/meetings/.glossary` records the glossary
  version that was applied.
  """

  @behaviour SalixMeet.Ports.Memory

  require Logger
  alias Salix.Bindings.{MeetingGlossary, MeetingHistory}
  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixAgent.Ports.WorkspaceKnowledgeScope
  alias SalixIM.ProviderConnects
  alias SalixStore.{CredentialRedaction, Crypto, TriageProductRuntime}

  @dir "/memory/meetings/"
  @marker "/memory/meetings/.glossary"
  @max_corrected_files 200
  @max_knowledge_decisions 3
  @max_subject_chars 160
  @max_title_chars 120
  @max_value_chars 2_000
  @max_future_skew_sec 300

  @impl true
  def project(state) when is_map(state) do
    summary = state["summary"]
    group_id = present(state["group_id"])
    tenant_id = present(state["tenant_id"])

    cond do
      not enabled?() -> :skip
      not (is_map(summary) and map_size(summary) > 0) -> :skip
      is_nil(group_id) or is_nil(tenant_id) -> :skip
      true -> do_project(state, summary, group_id, tenant_id)
    end
  rescue
    e ->
      Logger.warning("meeting memory projection crashed: #{Exception.message(e)}")
      :skip
  end

  defp do_project(state, summary, group_id, tenant_id) do
    mid = present(state["meeting_id"]) || "unknown"

    with {:ok, agent_id} <- MeetingGlossary.router_agent(group_id, tenant_id),
         path <- meeting_path(mid),
         corrections <- MeetingGlossary.load(agent_id),
         content <- MeetingGlossary.apply_to(build_content(state, summary, mid), corrections),
         {:ok, event} <- AgentWorkspace.prepare_write(agent_id, path, content),
         {:ok, earlier} <- correct_earlier(agent_id, path, corrections),
         {:ok, _} <- commit(agent_id, [event | earlier], mid, content) do
      project_decisions_to_knowledge(
        state,
        summary,
        group_id,
        tenant_id,
        agent_id,
        mid,
        corrections
      )

      Logger.info("[meeting_memory] #{mid} projected to agent=#{agent_id} #{path}")
      :ok
    else
      other ->
        Logger.info("[meeting_memory] #{mid} projection skipped: #{inspect(other)}")
        :skip
    end
  end

  defp meeting_path(mid), do: "/memory/meetings/#{slug(mid)}.md"

  defp build_content(state, summary, mid) do
    title = present(summary["title"]) || present(state["title"]) || "Meeting"
    date = state |> meeting_date() |> Date.to_iso8601()

    sections =
      [
        section("Decisions", list_lines(summary["decisions"])),
        section("Actions", action_lines(summary["action_items"])),
        section("Key points", list_lines(summary["key_points"])),
        section("Open questions", list_lines(summary["open_questions"]))
      ]
      |> Enum.reject(&(&1 == ""))

    header = "# #{title}\nDate: #{date}\nMeeting: #{mid}"
    Enum.join([header | sections], "\n\n") <> "\n"
  end

  defp section(_label, []), do: ""

  defp section(label, lines) do
    "## #{label}\n" <> Enum.map_join(lines, "\n", &("- " <> &1))
  end

  defp list_lines(value) do
    value
    |> List.wrap()
    |> Enum.map(&trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp action_lines(items) do
    items
    |> List.wrap()
    |> Enum.map(&action_line/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp action_line(%{} = item) do
    desc = trim(item["description"])
    owner = trim(item["owner"])
    deadline = trim(item["deadline"])

    cond do
      desc == "" -> ""
      owner != "" and deadline != "" -> "#{desc} — #{owner} (#{deadline})"
      owner != "" -> "#{desc} — #{owner}"
      deadline != "" -> "#{desc} (#{deadline})"
      true -> desc
    end
  end

  defp action_line(other), do: trim(other)

  # Earlier projections took the glossary of their time. Rewrite those the
  # current glossary changes, once per glossary version.
  defp correct_earlier(_agent_id, _current_path, []), do: {:ok, []}

  defp correct_earlier(agent_id, current_path, corrections) do
    version = "#{:erlang.phash2(corrections)}\n"

    case AgentWorkspace.read(agent_id, @marker) do
      {:ok, ^version} ->
        {:ok, []}

      _ ->
        events =
          agent_id
          |> AgentWorkspace.list(@dir)
          |> Enum.filter(&(String.ends_with?(&1, ".md") and &1 != current_path))
          |> Enum.take(@max_corrected_files)
          |> Enum.flat_map(&corrected_event(agent_id, &1, corrections))

        with {:ok, marker} <- AgentWorkspace.prepare_write(agent_id, @marker, version) do
          {:ok, [marker | events]}
        end
    end
  end

  defp corrected_event(agent_id, path, corrections) do
    with {:ok, content} when is_binary(content) <- AgentWorkspace.read(agent_id, path),
         corrected when corrected != content <- MeetingGlossary.apply_to(content, corrections),
         {:ok, event} <- AgentWorkspace.prepare_write(agent_id, path, corrected) do
      [event]
    else
      _ -> []
    end
  end

  defp commit(agent_id, events, mid, content) do
    paths = Enum.map(events, & &1["path"])
    op = "meeting-memory:#{mid}:#{:erlang.phash2({content, paths})}"

    AgentActor.commit_workspace_operation(agent_id, op, %{}, events,
      storage_authorized: true,
      actor_type: "system",
      entrypoint: "meeting_memory"
    )
  end

  defp meeting_date(state) do
    case state["created_at"] do
      ts when is_integer(ts) ->
        case DateTime.from_unix(ts) do
          {:ok, dt} -> DateTime.to_date(dt)
          _ -> Date.utc_today()
        end

      _ ->
        Date.utc_today()
    end
  end

  defp slug(id) do
    id
    |> String.replace(~r/[^A-Za-z0-9_-]/, "-")
    |> String.slice(0, 128)
  end

  defp enabled?, do: SystemsRuntime.get_env(:salix_meet, :meeting_memory_enabled, true)

  defp present(value) do
    case trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim(nil), do: ""
  defp trim(v) when is_binary(v), do: String.trim(v)
  defp trim(v) when is_atom(v) or is_number(v), do: v |> to_string() |> String.trim()
  defp trim(_v), do: ""

  defp project_decisions_to_knowledge(state, summary, group_id, tenant_id, agent_id, mid, corr) do
    with [_ | _] = decisions <- list_lines(summary["decisions"]),
         true <- shared_public_meeting_channel?(state, tenant_id, group_id),
         {:ok, verified_dt} <- verified_meeting_dt(state),
         {:ok, %{project_id: pid, agent_id: bft_aid}} <-
           WorkspaceKnowledgeScope.resolve(tenant_id, group_id, agent_id),
         [_ | _] = cands <-
           build_decision_candidates(verified_dt, state, summary, mid, decisions, corr) do
      batch_id = "meeting:" <> Crypto.hex(["meeting-decisions-v1", <<0>>, pid, <<0>>, slug(mid)])

      case TriageProductRuntime.record_group_triage_context(pid, bft_aid, batch_id, cands) do
        {:ok, _} -> :ok
        {:error, r} -> Logger.warning("[meeting_memory] #{mid} knowledge failed: #{inspect(r)}")
      end
    else
      {:error, :unavailable} ->
        Logger.warning("[meeting_memory] #{mid} knowledge scope temporarily unavailable")
        :unavailable

      _ ->
        :skip
    end
  rescue
    e -> Logger.warning("[meeting_memory] #{mid} knowledge crashed: #{Exception.message(e)}")
  catch
    k, r -> Logger.warning("[meeting_memory] #{mid} knowledge failed (#{k}): #{inspect(r)}")
  end

  defp shared_public_meeting_channel?(state, tid, gid) do
    checker =
      SystemsRuntime.get_env(:salix_web, :meeting_memory_public_channel_checker) ||
        (&MeetingHistory.public_channel/2)

    with {:ok, p, cid, ch} <- meeting_target_channel(state),
         {:ok, conn} <- ProviderConnects.get_active_connect_by_id(gid, cid),
         true <- conn["tenant_id"] == tid and conn["group_id"] == gid and conn["provider"] == p,
         {:ok, channel} <- checker.(conn, ch),
         true <- eligible_public_channel?(p, channel),
         do: true,
         else: (_ -> false)
  end

  @slack_excluded_flags ~w(is_archived is_im is_mpim is_shared is_ext_shared is_org_shared is_pending_ext_shared)

  defp eligible_public_channel?("slack", %{"is_private" => false, "is_member" => true} = ch),
    do: Enum.all?(@slack_excluded_flags, &(ch[&1] != true))

  defp eligible_public_channel?(p, %{} = _ch) when p in ~w(feishu lark), do: true
  defp eligible_public_channel?(_, _), do: false

  defp meeting_target_channel(%{"provider" => "slack", "connect_id" => cid} = state) do
    with c when not is_nil(c) <- present(cid),
         ch when not is_nil(ch) <- present(get_in(state, ["slack_ref", "channel_id"])),
         false <- String.starts_with?(String.upcase(ch), ["D", "G"]),
         do: {:ok, "slack", c, ch},
         else: (_ -> :error)
  end

  defp meeting_target_channel(%{"provider" => p, "connect_id" => cid} = state)
       when p in ~w(feishu lark) do
    ref = state["#{p}_ref"]

    with c when not is_nil(c) <- present(cid),
         true <- is_map(ref) and ref["chat_type"] != "p2p",
         ch when not is_nil(ch) <- present(ref["chat_id"]),
         do: {:ok, p, c, ch},
         else: (_ -> :error)
  end

  defp meeting_target_channel(_state), do: :error

  defp build_decision_candidates(verified_dt, state, summary, mid, decisions, corr) do
    title =
      (present(summary["title"]) || present(state["title"]) || "Meeting")
      |> MeetingGlossary.apply_to(corr)
      |> String.trim()
      |> String.slice(0, @max_title_chars)

    date = verified_dt |> DateTime.to_date() |> Date.to_iso8601()
    mslug = slug(mid)
    ref = "meeting://#{mslug}"
    ts = DateTime.to_iso8601(verified_dt)

    attr = [
      %{
        "source_ref" => ref,
        "actor_id" => "meeting:" <> mslug,
        "message_ts" => ts,
        "ts_verified" => true
      }
    ]

    decisions
    |> Enum.reduce({[], MapSet.new()}, fn raw, {acc, seen} ->
      d = raw |> MeetingGlossary.apply_to(corr) |> String.trim()
      s = decision_subject(d)
      v = "[#{title}, #{date}] #{d}" |> String.slice(0, @max_value_chars) |> String.trim()
      k = String.downcase(s)

      if d == "" or s == "" or v == "" or MapSet.member?(seen, k) or
           CredentialRedaction.contains_credential?([d, s, v, "#{s}: #{v}"]) do
        {acc, seen}
      else
        cand = %{
          "kind" => "decision",
          "subject" => s,
          "value" => v,
          "confidence" => "explicit",
          "source_refs" => [ref],
          "source_attribution" => attr
        }

        {[cand | acc], MapSet.put(seen, k)}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.take(@max_knowledge_decisions)
  end

  defp decision_subject(decision) do
    with [lhs, rhs] <-
           Regex.run(
             ~r/\A([^:\r\n：]+)(?::(?!\/\/)\s+|(?<!\d):(?!\/\/)(?!\d)|：\s*)(.+)\z/su,
             decision,
             capture: :all_but_first
           ),
         lhs = String.trim(lhs),
         true <- String.trim(rhs) != "" and String.length(lhs) in 2..80,
         do: String.slice(lhs, 0, @max_subject_chars),
         else: (_ -> decision |> String.slice(0, 80) |> String.trim())
  end

  defp verified_meeting_dt(state) do
    cutoff = DateTime.add(SystemsClock.utc_now(), @max_future_skew_sec, :second)

    with %DateTime{} = dt <- Enum.find_value(~w(left_at ended_at), &parse_meeting_dt(state[&1])),
         true <- DateTime.compare(dt, cutoff) != :gt,
         do: {:ok, dt},
         else: (_ -> :error)
  end

  defp parse_meeting_dt(%DateTime{} = dt), do: dt

  defp parse_meeting_dt(ts) when is_integer(ts) and ts > 0 do
    unit = if ts >= 10_000_000_000, do: :millisecond, else: :second
    with {:ok, dt} <- DateTime.from_unix(ts, unit), do: dt, else: (_ -> nil)
  end

  defp parse_meeting_dt(ts) when is_binary(ts) do
    t = String.trim(ts)

    cond do
      t == "" -> nil
      Regex.match?(~r/\A[0-9]{9,15}\z/, t) -> t |> String.to_integer() |> parse_meeting_dt()
      true -> with {:ok, dt, _} <- DateTime.from_iso8601(t), do: dt, else: (_ -> nil)
    end
  end

  defp parse_meeting_dt(_other), do: nil
end
