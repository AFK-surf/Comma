defmodule SalixAgent.StationToolCalls do
  @moduledoc """
  Salix registry tools called back from a Task's own station (`task.tools`,
  `task.tool_call`, `SalixWeb.StationTasks`): the agent in a Task's sandbox
  reaches Salix through the station's connection, as the Task's Worker.

  There is no grant of its own. A call is executed as the Task's Worker Agent
  through `SalixAgent.SessionToolDispatch`, the authorization boundary an
  internal round and a Loop use, with the Worker's own tool disclosure: the
  station calls what the Worker could call in Salix, as a Worker running on
  the Group's Cloud VM or a Station does, and nothing more: `env.*` (with
  `credential_env`), `preview.*` and the rest. `im_api.internal.task.create` makes one
  sandbox Task, with this Task as its parent and the Group's Router taking
  its result; a Task a Worker created creates none
  (`SalixIM.Provider.Internal`).

  The call carries a sealed origin (`SalixAgent.Principal.station_origin/2`):
  the delegated-principal wrapper around the Task's requester (the person
  whose Task it is), keyed `station:` and the device, so a tool that acts for
  a person and its archive row say which station acted for whom.

  Bounds: at most #{4} calls in flight per station, arguments at most 1 MiB,
  a result at most 1 MiB (cut, and said so). The connection answers a call
  within the tool's own timeout (`deadline_ms/2`, at most 19 minutes), so a
  long `env.exec` returns its output; one it did not answer is reported to
  the station as timed out, and may still have taken effect. Every call is
  archived as the Worker's tool call (`SalixAgent.Tools`) and logged with its
  Task, session, tool, duration and result size. A write to the Worker's
  files (`fs.*`) is committed to its workspace as a round would commit it
  (`SalixAgent.WorkspaceEvents`); a Drive write (`/drive/...`) takes effect as
  the tool runs.
  """

  require Logger

  alias SalixAgent.{Principal, SessionToolDispatch, ToolDisclosure, Tools}

  @registry SalixAgent.StationToolCalls.Registry
  @max_in_flight 4
  @max_args_bytes 1024 * 1024
  @max_result_bytes 1024 * 1024
  # The station waits 20 minutes for a call (`SALIX_TOOL_CALL_TIMEOUT`); the
  # connection answers before that.
  @answer_slop_ms 5_000
  @max_call_ms 19 * 60_000

  @type ref :: %{
          required(:tenant_id) => String.t(),
          required(:group_id) => String.t(),
          required(:agent_id) => String.t(),
          required(:conversation_id) => String.t(),
          required(:device_id) => String.t(),
          required(:session) => String.t(),
          # The person whose Task it is: its Comma owner (`owner_user_id`),
          # else the provider user who asked for it (an encoded principal).
          optional(:task_worker_session_id) => String.t() | nil,
          optional(:requester) => String.t() | nil,
          optional(:principal) => String.t() | nil
        }

  @doc "The Registry that counts a station's calls in flight (a child of `SalixAgent.Application`)."
  def registry, do: @registry

  @doc "How many calls one station may have in flight."
  def max_in_flight, do: @max_in_flight

  @doc """
  How long the station's connection gives a call of `tool` with `args`: the
  tool's own timeout (`SalixAgent.Tools.tool_timeout_ms/2`, an `env.exec`'s
  `timeout` included) and a margin, at most 19 minutes.
  """
  @spec deadline_ms(term(), term()) :: pos_integer()
  def deadline_ms(tool, args) when is_binary(tool) do
    args = if is_map(args), do: args, else: %{}
    min(Tools.tool_timeout_ms(tool, args) + @answer_slop_ms, @max_call_ms)
  end

  def deadline_ms(_tool, _args), do: @answer_slop_ms + 30_000

  @doc """
  The tools the station's agent may call: the Worker's callable disclosure,
  each with its name, description and input schema.
  """
  @spec tools(ref()) :: [map()]
  def tools(ref) do
    ctx = tool_ctx(ref)

    (get_in(ctx, [:tool_disclosure, "tools"]) || [])
    |> Enum.filter(&(&1["callable"] == true))
    |> Enum.map(fn entry ->
      name = entry["name"]

      %{
        "name" => name,
        "description" => description(entry, ctx),
        "input_schema" => ToolDisclosure.entry_schema(entry) || %{}
      }
    end)
  end

  # A registry tool's full description, plus what the Worker's disclosure
  # appended to its summary for this Group (`ToolDisclosure`: the authorized
  # target Groups of `group.search_conversations`, an Inspector policy), so the
  # station's agent reads what a round in Salix reads.
  defp description(%{"name" => "ui.create"}, ctx),
    do: SalixAgent.Tools.DynamicUI.description(SalixAgent.HomeSpaces.enabled?(ctx))

  defp description(%{"name" => name} = entry, _ctx) do
    summary = to_string(entry["summary"] || "")

    case Tools.find_entry(name) do
      nil ->
        summary

      found ->
        base = Tools.entry_summary(found)

        if String.starts_with?(summary, base) do
          Tools.entry_description(found) <>
            binary_part(summary, byte_size(base), byte_size(summary) - byte_size(base))
        else
          Tools.entry_description(found)
        end
    end
  end

  @doc """
  Calls `tool` with `args` as the Task's Worker. `{:ok, result}` with the tool's
  answer (`tool`, `error`, `content`, and `truncated` when cut), or
  `{:refused, error, message}` when the call is not made at all.
  """
  @spec call(ref(), String.t(), map()) :: {:ok, map()} | {:refused, String.t(), String.t()}
  def call(ref, tool, args) when is_binary(tool) and is_map(args) do
    started = SystemsClock.monotonic_time()

    result =
      with :ok <- check_args(args),
           {:ok, slot} <- take_slot(ref.device_id) do
        execute(ref, tool, args, slot)
      end

    duration = SystemsClock.monotonic_time() - started

    Salix.Telemetry.emit_operation(
      "salix_agent",
      "station_tool_call",
      "station",
      outcome(result),
      duration
    )

    Logger.info("station tool call",
      station_tool_call: tool,
      task: ref.conversation_id,
      session: ref.session,
      device_id: ref.device_id,
      outcome: outcome(result),
      duration_ms: System.convert_time_unit(duration, :native, :millisecond),
      result_bytes: result_bytes(result)
    )

    result
  end

  defp check_args(args) do
    if byte_size(Jason.encode!(args)) <= @max_args_bytes,
      do: :ok,
      else:
        {:refused, "args_too_large",
         "arguments are at most 1 MiB; give larger content as a file of a post"}
  end

  # The calling process holds a duplicate-key registration (its own slot, a
  # ref) while the call runs; one killed on timeout releases its slot with its
  # process. It registers first and counts after, so two calls admitted at
  # once cannot both pass a count taken before either registered.
  defp take_slot(device_id) do
    slot = SystemsRuntime.Proc.make_ref()

    with {:ok, _} <- SystemsRuntime.Registry.register(@registry, device_id, slot),
         true <- length(SystemsRuntime.Registry.lookup(@registry, device_id)) <= @max_in_flight do
      {:ok, slot}
    else
      _over_or_failed ->
        release_slot(device_id, slot)

        {:refused, "too_many_calls",
         "this station has #{@max_in_flight} calls in flight; wait for one to answer"}
    end
  end

  defp release_slot(device_id, slot),
    do: SystemsRuntime.Registry.unregister_match(@registry, device_id, slot)

  defp execute(ref, tool, args, slot) do
    call = %{
      id:
        "station:" <>
          ref.device_id <>
          ":" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      name: tool,
      args: args
    }

    with [result] <- SessionToolDispatch.execute([call], tool_ctx(ref)),
         {:ok, result} <- commit(ref, result) do
      content = to_string(result[:content] || result["content"] || "")
      error? = result[:error] == true or result["error"] == true
      {content, truncated?} = bounded(content)

      {:ok,
       %{"tool" => tool, "error" => error?, "content" => content}
       |> then(&if(truncated?, do: Map.put(&1, "truncated", true), else: &1))}
    else
      {:error, reason} ->
        {:ok,
         %{
           "tool" => tool,
           "error" => true,
           "content" => "the result was not kept: #{inspect(reason) |> String.slice(0, 256)}"
         }}

      other ->
        {:ok,
         %{
           "tool" => tool,
           "error" => true,
           "content" => "tool dispatch returned #{inspect(other) |> String.slice(0, 256)}"
         }}
    end
  rescue
    exception ->
      {:ok,
       %{
         "tool" => tool,
         "error" => true,
         "content" => "tool raised: " <> Exception.message(exception)
       }}
  catch
    kind, value ->
      {:ok,
       %{
         "tool" => tool,
         "error" => true,
         "content" => "tool #{kind}: #{inspect(value) |> String.slice(0, 256)}"
       }}
  after
    release_slot(ref.device_id, slot)
  end

  # A tool's workspace events (`vfs_write`...) are committed to the Worker's
  # workspace as a round commits them (`SalixAgent.WorkspaceEvents`), behind an
  # operation id of this station session's; session events are dropped, since
  # the Worker of a station Task has no Session here.
  defp commit(ref, result) do
    SalixAgent.WorkspaceEvents.commit_result(
      ref.agent_id,
      "station:" <> ref.device_id <> ":" <> ref.session,
      result,
      "station-tool-call"
    )
  end

  # The cut lands on a character boundary: a byte cut inside a multi-byte
  # character makes the reply unencodable.
  defp bounded(content) when byte_size(content) <= @max_result_bytes, do: {content, false}

  defp bounded(content) do
    cut = binary_part(content, 0, @max_result_bytes)
    {trim_partial_char(cut), true}
  end

  defp trim_partial_char(binary) do
    if String.valid?(binary),
      do: binary,
      else: trim_partial_char(binary_part(binary, 0, byte_size(binary) - 1))
  end

  # The Worker's context, as its own round builds it (`SalixAgent.RoundConfig`):
  # its tool disclosure, plugin projection and skills, and the sealed station
  # origin.
  defp origin(ref), do: Principal.station_origin(ref.device_id, person(ref))

  @doc "The sealed origin a call from `ref` carries: who it acts for."
  def origin_of(ref), do: origin(ref)

  # The person the Task belongs to: its Comma owner, else the person who asked
  # for it in a provider chat (`principal`, encoded).
  defp person(ref) do
    cond do
      is_binary(ref[:requester]) and ref[:requester] != "" ->
        {:comma_user, ref[:requester]}

      is_binary(ref[:principal]) ->
        case Principal.decode(ref[:principal]) do
          {:ok, {:provider_user, _connect, _user} = person} -> person
          {:ok, {:comma_user, _user} = person} -> person
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp tool_ctx(ref) do
    origin = origin(ref)
    role = agent_role(ref.agent_id)

    station = %{
      station_device_id: ref.device_id,
      task_conversation_id: ref.conversation_id
    }

    %{
      agent_id: ref.agent_id,
      tenant_id: ref.tenant_id,
      group_id: ref.group_id,
      role: role,
      runtime_kind: :internal,
      round_id: "station:" <> ref.device_id <> ":" <> ref.session,
      defer_tool_observations: true
    }
    |> Map.merge(station)
    |> then(fn ctx ->
      if is_binary(ref[:task_worker_session_id]) and ref[:task_worker_session_id] != "",
        do: Map.put(ctx, :task_worker_session_id, ref[:task_worker_session_id]),
        else: ctx
    end)
    |> Map.merge(worker_config(ref, role, station))
    |> then(fn ctx ->
      if origin,
        do:
          ctx
          |> Map.put(:trusted_origins, [origin])
          |> SalixAgent.ToolCallProvenance.act_for(origin),
        else: SalixAgent.ToolCallProvenance.act_for(ctx, nil)
    end)
  end

  # What the Worker's own internal round discloses and projects. Without its
  # configuration the station has no tools (fail closed).
  defp worker_config(ref, role, station) do
    case SalixAgent.RoundConfig.build_runtime_session_config(ref.agent_id, role, %{
           session_context: station
         }) do
      {:ok, config} ->
        Map.take(config, [
          :tool_disclosure,
          :plugin_projection,
          :plugin_projection_revision,
          :skill_projection_revision
        ])

      {:error, reason} ->
        Logger.warning("station tool call: no Worker configuration",
          task: ref.conversation_id,
          device_id: ref.device_id,
          reason: inspect(reason)
        )

        %{tool_disclosure: %{"tools" => []}}
    end
  end

  defp agent_role(agent_id) do
    case SalixAgent.Control.get(agent_id) do
      {:ok, agent} -> agent["role"]
      _ -> nil
    end
  end

  defp outcome({:ok, %{"error" => true}}), do: "error"
  defp outcome({:ok, _}), do: "ok"
  defp outcome({:refused, _, _}), do: "refused"

  defp result_bytes({:ok, %{"content" => content}}), do: byte_size(content)
  defp result_bytes(_), do: 0
end
