defmodule SalixAgent.Tools.Loops do
  @moduledoc """
  Background Loop tools for the calling Agent
  (docs/salix/tasks-background-execution.md, "Background loops").

  A Loop is a small C program the Agent writes itself, compiled by the
  compiler embedded in spinfoam on this node (`loop.build`), then created
  from the built artifact (`loop.create`) and run for as long as the Agent
  exists. It waits on timers, events and host capabilities and wakes the
  current Session through `agent.notify` only when its condition holds, so
  no model round is spent while nothing happens. There is no grant step: the
  program is the Agent's own, so it may call the whole Loop allowlist under
  the Agent's authorization (`SalixAgent.Loops.Capabilities`).

  Registry shape follows `SalixAgent.Tools.InboundApi`: each entry carries
  its own input schema. Tool functions receive `(args, ctx)` with
  `ctx = %{agent_id, session_id, ...}`; every target is the calling Agent
  and the current Session, never an argument.

  A Worker round that works a Task creates that Task's one Loop and manages
  only it; `loop.create` again in the Task replaces that Loop's program.
  Every other round manages only the Agent's Loops that belong to no Task
  (`SalixAgent.Loops.scope/1`). Another scope's Loop reads as missing.
  """

  alias SalixAgent.{FileBackend, Loops}
  alias SalixAgent.Loops.TaskOwner
  alias SalixAgent.Spinfoam.Build

  @default_artifact_path "/loops/main.elf"

  @normal_auto_wait_seconds SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @build_auto_wait_seconds 60
  @write [safety: "write"]
  @read [safety: "read"]

  @sdk_description "Read this before writing a background loop: the exact spinfoam.h header loop.build compiles against, the eBPF target constraints (4 KiB stack, no heap or libc, handle limits), the handle and error model, and the host capability contract with argument and result shapes, plus a minimal example."

  @build_description "Compile C for a background Loop and write the ELF to path (default /loops/main.elf). Pass source or source_path. For timed watches, commands and reports, build /.runtime/skills/loop-tasks/scripts/poll.c (poll_slack.c for Slack sources) with source_path and pass the config to loop.create. A skill source_path also builds with the .h files beside it. For a custom Loop read loop.sdk and pass optional headers in files."

  @create_description "Create a background loop from an ELF file loop.build wrote into your workspace (`path`) and start it.\n\nThe loop records the file's path and hash; keep the file as long as the loop exists. Give it a name and a JSON config the program reads. The program may call every loop capability by name with no grant step: agent.notify (the only way it wakes this session), the loop.* checkpoint and ack calls, read tools, the external environment tools (env.exec and the other env.*/device.* tools) to act on a connected device, ssh.* tools for remote SSH hosts, decide for typed runtime judgments, composio.execute for connected provider reads and writes, and web.http_request to poll or post to an HTTP JSON API, each under your own tool authorization; never Salix messaging, memory, workspace or schedule writes. Set `read_only: true` to restrict the guest to `agent.notify`, `loop.*`, `safety: read` tools (excluding `env.*`, `device.*`, `ssh.*`, `live_activity.*`, `home.widget.refresh`), `im_api.internal.read_conversation`, and `loop_read` reads (with no pinned dynamic tools); it cannot be downgraded when replacing a Task loop, and does not restrict the woken Worker's own turn permissions. It persists across restarts and node moves, resuming from its last loop.state.put checkpoint. Limits: 20 active loops per agent, 100 per group.\n\nOptional trigger: `every_minutes` (5 to 1440), or `cron` (5 fields: minute hour day-of-month month day-of-week) with `timezone` (an IANA name such as Asia/Shanghai; default: the timezone of the request you are serving). The program asks loop.next_run for the time of its next run and waits until then; the host does the clock and timezone math.\n\nInside a Task the loop belongs to that Task: a Task has one loop, and from the Task you manage only that loop. When the Task requested its loop (a Loop Task), the loop already has the requested trigger and limits: pass no trigger, and the server stops the loop at its run limit or end time. Inside a Task, loop.create again replaces the program of the Task's loop and restarts it, keeping its trigger, limits, run count and checkpoint (name and config too when you leave them out): when the loop exits or fails, read loop.get for the reason, fix the program, loop.build and loop.create again in the same Task."

  @list_description "List the background loops owned by this agent with their status (active, paused with a reason, failed), node and secret webhook URL when enabled. Treat webhook URLs as credentials."

  @get_description "Show one background loop: its config, capabilities, checkpoint, runtime state and last failure. While the program runs, runtime.last_host_error names its last failed host call (capability and message: the reason behind SF_HOST_ERROR); after a non-zero exit, failure and the exit notice name it."

  @pause_description "Pause one background loop: it is stopped and stays paused until loop.resume.\n\nWhen it cannot run because a device is disconnected, pass that device as until_device_id: the loop resumes by itself the moment the device connects, and at once if it is already connected. Tell people it will continue on its own; do not ask them to report that the device is back."

  @resume_description "Resume a paused or failed background loop; it restarts from its last checkpoint."

  @delete_description "Stop and delete one background loop."

  @send_description "Deliver an event to one of this agent's background loops (the program receives it through sf_event_next). Use event_id for idempotent retries."

  @subscribe_description "Subscribe one of your background loops to a product event, such as meeting.completed when a meeting of this workspace ends with its notes. The program receives each event through sf_event_next with that topic. Omit event to remove the subscription. A loop has one product event, besides any webhook URL or Composio trigger. A product event carries only ids, times and counts, never meeting text: read the meeting with meeting.get."

  @quiet_description "External runtime Worker only: end this turn without a reply after you verified that your Task's background Loop run wakes changed nothing. Call it as the last step of the turn, and only when this turn holds only unchanged Loop run wakes (or a faultless runtime reminder for unchanged Loop run wakes with no other open delegations). A scheduled report, a Loop lifecycle notice, a fault reminder, a Router message, or a person's message needs a result Message. The server checks the inputs reported on this call and records only signed wakes. Check all earlier run wakes first; recording a later wake can suppress reminders for earlier run wakes."

  @not_quiet "this turn cannot end quietly: it answers more than your Task's unchanged background Loop run wakes (a person, a Router message, a fault reminder, an open non-Loop delegation, or a Loop lifecycle notice). Send the result Message in the Task"

  @doc "Tool defs in stable registration order."
  def defs do
    [
      {"loop.sdk", @sdk_description, empty_schema(), &__MODULE__.sdk/2, @normal_auto_wait_seconds,
       @read},
      {"loop.build", @build_description, build_schema(), &__MODULE__.build/2,
       @build_auto_wait_seconds, @write},
      {"loop.create", @create_description, create_schema(), &__MODULE__.create/2,
       @normal_auto_wait_seconds, @write},
      {"loop.list", @list_description, empty_schema(), &__MODULE__.list/2,
       @normal_auto_wait_seconds, @read},
      {"loop.get", @get_description, loop_id_schema(), &__MODULE__.get/2,
       @normal_auto_wait_seconds, @read},
      {"loop.pause", @pause_description, pause_schema(), &__MODULE__.pause/2,
       @normal_auto_wait_seconds, @write},
      {"loop.resume", @resume_description, loop_id_schema(), &__MODULE__.resume/2,
       @normal_auto_wait_seconds, @write},
      {"loop.delete", @delete_description, loop_id_schema(), &__MODULE__.delete/2,
       @normal_auto_wait_seconds, @write},
      {"loop.webhook",
       "Enable, rotate or revoke this loop's secret inbound URL. Anyone with the URL can POST a JSON object on topic webhook without an Authorization header. Enable preserves an existing URL. loop.list and loop.get return the saved URL.",
       webhook_schema(), &__MODULE__.webhook/2, @normal_auto_wait_seconds, @write},
      {"loop.send", @send_description, send_schema(), &__MODULE__.send_event/2,
       @normal_auto_wait_seconds, @write},
      {"loop.subscribe", @subscribe_description, subscribe_schema(), &__MODULE__.subscribe/2,
       @normal_auto_wait_seconds, @write},
      {"loop.quiet", @quiet_description, empty_schema(), &__MODULE__.quiet/2,
       @normal_auto_wait_seconds, [roles: ["worker"], safety: "write"]}
    ]
  end

  # ---- schemas ---------------------------------------------------------------

  def build_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "source" => %{
          "type" => "string",
          "description" =>
            "The C source of the entry translation unit (main.c). Include \"spinfoam.h\"."
        },
        "source_path" => %{
          "type" => "string",
          "description" =>
            "Absolute skill or workspace path of the C entry file. Omit source when passing source_path."
        },
        "files" => %{
          "type" => "object",
          "description" =>
            "Optional additional headers: a map of relative file name to UTF-8 content (at most 32 files, 128 KiB in total). Never name a file spinfoam.h.",
          "additionalProperties" => %{"type" => "string"}
        },
        "path" => %{
          "type" => "string",
          "description" =>
            "Workspace path to write the compiled ELF to (default /loops/main.elf). Use one path per loop."
        }
      },
      "required" => [],
      "oneOf" => [%{"required" => ["source"]}, %{"required" => ["source_path"]}]
    }
  end

  def create_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "Workspace path of the ELF written by loop.build (its `path`)."
        },
        "name" => %{
          "type" => "string",
          "description" => "A short name for the loop (at most 80 characters)."
        },
        "config" => %{
          "type" => "object",
          "description" =>
            "JSON the program reads through sf_config (at most 16 KiB). The runtime adds loop_id, incarnation and state (the last checkpoint)."
        },
        "every_minutes" => %{
          "type" => "integer",
          "minimum" => 5,
          "maximum" => 1440,
          "description" => "Optional interval trigger for loop.next_run. Not with cron."
        },
        "cron" => %{
          "type" => "string",
          "description" => "Optional 5-field cron trigger for loop.next_run."
        },
        "timezone" => %{
          "type" => "string",
          "description" =>
            "IANA timezone of `cron`, for example Asia/Shanghai. Default: the timezone of the request."
        },
        "read_only" => %{
          "type" => "boolean",
          "description" =>
            "Restrict the loop to read-only capabilities, agent.notify, and loop.* built-ins. Once enabled on a Task loop, it cannot be downgraded."
        },
        "target_widget_id" => %{
          "type" => "string",
          "description" =>
            "Optional HomeWidget ID in the same workspace that exclusively owns this loop. When set, the server stamps owned_by_widget_id on the loop so deleting the widget atomically pauses and later reaps it."
        }
      },
      "required" => ["path"]
    }
  end

  def empty_schema,
    do: %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{},
      "required" => []
    }

  defp pause_schema do
    update_in(loop_id_schema()["properties"], fn properties ->
      Map.put(properties, "until_device_id", %{
        "type" => "string",
        "description" =>
          "device_id from device.list. The loop resumes by itself when this device connects."
      })
    end)
  end

  @doc false
  def loop_id_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "loop_id" => %{"type" => "string", "description" => "Loop ID from loop.list."}
      },
      "required" => ["loop_id"]
    }
  end

  def webhook_schema do
    loop_id_schema()
    |> put_in(["properties", "action"], %{
      "type" => "string",
      "enum" => ["enable", "rotate", "revoke"]
    })
    |> Map.put("required", ["loop_id", "action"])
  end

  def send_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "loop_id" => %{"type" => "string", "description" => "Loop ID from loop.list."},
        "topic" => %{
          "type" => "string",
          "description" => "Event topic the program matches on (at most 128 bytes)."
        },
        "payload" => %{"description" => "JSON payload (at most 16 KiB encoded)."},
        "event_id" => %{
          "type" => "string",
          "description" =>
            "Optional idempotency key (at most 128 bytes); defaults to a hash of the payload."
        }
      },
      "required" => ["loop_id", "topic"]
    }
  end

  def subscribe_schema do
    loop_id_schema()
    |> put_in(["properties", "event"], %{
      "type" => "string",
      "enum" => Loops.product_events(),
      "description" => "The product event. Omit to remove the subscription."
    })
  end

  # ---- actions --------------------------------------------------------------

  @doc false
  def build(args, ctx) do
    SalixAgent.CollaborationPolicy.host_command!(ctx)
    {source, headers} = build_source(args, ctx)

    extra = args["files"] || args[:files] || %{}
    unless is_map(extra), do: raise("'files' must be an object of file name to content")

    extra = Map.new(extra, fn {k, v} -> {to_string(k), to_string(v)} end)
    headers = Map.drop(headers, ["main.c" | Map.keys(extra)])

    if map_size(headers) + map_size(Map.put(extra, "main.c", "")) > Build.max_files(),
      do: raise("at most #{Build.max_files()} source files")

    files =
      headers
      |> Map.new(fn {name, file} -> {name, read_header!(ctx, file)} end)
      |> Map.merge(extra)
      |> Map.put("main.c", source)

    with {:error, reason} <- Build.validate_sources(files, "main.c"), do: raise(reason)

    path = args["path"] || args[:path] || @default_artifact_path

    case Loops.build(ctx, files, "main.c", path) do
      {:ok, report, nil} ->
        Jason.encode!(report)

      {:ok, report, event} ->
        {Jason.encode!(report), [event]}

      {:error, {:invalid, "path"}} ->
        raise "path must be an absolute workspace path (not a runtime, skill or mount path)"

      {:error, {:host_unavailable, reason}} ->
        raise "background loops unavailable on this node: #{inspect(reason)}"

      {:error, :host_unavailable} ->
        raise "background loops unavailable on this node"

      {:error, :build_timeout} ->
        raise "build did not finish within the budget"

      {:error, reason} ->
        raise "loop.build failed: #{inspect(reason)}"
    end
  end

  defp build_source(args, ctx) do
    case {arg(args, "source"), arg(args, "source_path")} do
      {"", ""} ->
        raise "provide source or source_path"

      {source, ""} ->
        {source, %{}}

      {"", path} ->
        unless String.starts_with?(path, "/") and
                 (FileBackend.skill_path?(path) or FileBackend.normal_path?(path)) do
          raise "source_path must be an absolute skill or workspace path"
        end

        case FileBackend.read(ctx, path) do
          {:ok, source, false} when is_binary(source) and byte_size(source) > 0 ->
            if String.valid?(source),
              do: {source, skill_headers(ctx, path)},
              else: raise("source_path must contain UTF-8 C")

          {:error, :not_found} ->
            raise "no file at source_path #{path}"

          _ ->
            raise "could not read complete C source at source_path #{path}"
        end

      {_source, _path} ->
        raise "provide only one of source and source_path"
    end
  end

  # A skill entry builds with the headers beside it (`#include "name.h"`).
  defp skill_headers(ctx, path) do
    dir = Path.dirname(path)

    case FileBackend.skill_path?(path) && FileBackend.list(ctx, dir <> "/") do
      false ->
        %{}

      files when is_list(files) ->
        for file <- files,
            Path.dirname(file) == dir and Path.extname(file) == ".h" and
              Path.basename(file) != "spinfoam.h",
            into: %{},
            do: {Path.basename(file), file}

      other ->
        raise "could not list #{dir}: #{inspect(other)}"
    end
  end

  defp read_header!(ctx, file) do
    case FileBackend.read(ctx, file) do
      {:ok, body, false} when is_binary(body) ->
        if String.valid?(body), do: body, else: raise("#{file} must contain UTF-8 C")

      _ ->
        raise "could not read complete header #{file}"
    end
  end

  @doc false
  def create(args, ctx) do
    SalixAgent.CollaborationPolicy.host_command!(ctx)
    args = if is_map(args), do: args, else: %{}
    path = arg(args, "path")

    attrs =
      create_schema()["properties"]
      |> Map.keys()
      |> Enum.reduce(%{}, fn key, acc ->
        case fetch_schema_arg(args, key) do
          {:ok, val} -> Map.put(acc, key, val)
          :error -> acc
        end
      end)
      |> Map.put("path", path)

    case Loops.create(ctx, attrs) do
      {:ok, loop} ->
        Jason.encode!(loop)

      {:error, :artifact_not_found} ->
        raise "no file at #{path} in the workspace; run loop.build with that path first (a file written this turn is visible from the next tool call once its write has landed)"

      {:error, :invalid_artifact} ->
        raise "#{path} is not an ELF object loop.build produced (or exceeds 64 KiB)"

      {:error, {:quota, :agent, limit}} ->
        raise "this agent already has #{limit} active loops; delete or pause one first"

      {:error, {:quota, :group, limit}} ->
        raise "this group already has #{limit} active loops"

      {:error, {:task_loop_exists, loop_id}} ->
        raise "this Task's background loop #{loop_id} was created at the same time; " <>
                "call loop.create again to replace its program"

      {:error, {:not_active, "ended"}} ->
        raise "this Task's loop has ended and does not run again"

      {:error, :agent_archived} ->
        raise "this Task's loop is paused by archive; unarchive the agent instead"

      {:error, :widget_archived} ->
        raise "this loop's target widget is archived; restore the widget before starting its loop"

      {:error, :already_bound} ->
        raise "target_widget_id is already bound to another active loop"

      {:error, {:conflict, :already_bound}} ->
        raise "this Task's loop is already bound to a different widget"

      {:error, :forbidden} ->
        raise "forbidden"

      {:error, :not_found} ->
        raise "invalid target_widget_id"

      {:error, {:invalid_field, "target_widget_id", message}} ->
        raise "invalid target_widget_id: #{message}"

      {:error, :user_paused} ->
        raise "this Task's loop was paused by a person; do not replace or restart it until explicitly resumed"

      {:error, :stale_widget_ownership} ->
        raise "this loop's target widget ownership changed concurrently; re-read and retry"

      {:error, {:invalid, "trigger"}} ->
        raise "give either every_minutes or cron with timezone, and none inside a Task that has a loop: the loop keeps its trigger"

      {:error, {:invalid, "cron"}} ->
        raise "invalid cron or timezone: use 5 cron fields (minute hour day-of-month month day-of-week) and an IANA timezone such as Asia/Shanghai"

      {:error, {:invalid, field}} ->
        raise "invalid #{field}"

      {:error, {:missing, field}} ->
        raise "'#{field}' is required"

      {:error, :missing_session_id} ->
        raise "ctx.session_id is required"

      {:error, reason} ->
        raise "loop.create failed: #{inspect(reason)}"
    end
  end

  defp fetch_schema_arg(args, key) when is_map(args) and is_binary(key) do
    case Map.fetch(args, key) do
      {:ok, val} ->
        {:ok, val}

      :error ->
        try do
          Map.fetch(args, String.to_existing_atom(key))
        rescue
          ArgumentError -> :error
        end
    end
  end

  @doc false
  def sdk(_args, _ctx) do
    case Loops.Sdk.document() do
      {:ok, document} -> document
      {:error, reason} -> raise "loop.sdk unavailable on this node: #{inspect(reason)}"
    end
  end

  @doc false
  def list(_args, ctx) do
    case Loops.list(scope!(ctx)) do
      {:ok, loops} -> Jason.encode!(loops)
      {:error, reason} -> raise "loop.list failed: #{inspect(reason)}"
    end
  end

  @doc false
  def get(args, ctx) do
    case Loops.get(scope!(ctx), loop_id!(args)) do
      {:ok, loop} -> Jason.encode!(loop)
      {:error, :not_found} -> raise "loop not found"
      {:error, reason} -> raise "loop.get failed: #{inspect(reason)}"
    end
  end

  @doc false
  def pause(args, ctx) do
    SalixAgent.CollaborationPolicy.host_command!(ctx)

    result =
      case arg(args, "until_device_id") do
        "" -> Loops.pause(scope!(ctx), loop_id!(args))
        device_id -> Loops.pause_until_device(scope!(ctx), loop_id!(args), device_id)
      end

    case result do
      {:ok, loop} ->
        Jason.encode!(loop)

      {:error, :not_found} ->
        raise "loop not found, or the device is not in this workspace"

      {:error, :user_paused} ->
        raise "loop was paused by a person and cannot be switched to waiting for a device until explicitly resumed"

      {:error, :widget_archived} ->
        raise "loop is paused because its widget was archived; restore the widget before changing its pause state"

      {:error, reason} ->
        raise "loop.pause failed: #{inspect(reason)}"
    end
  end

  @doc false
  def resume(args, ctx) do
    SalixAgent.CollaborationPolicy.host_command!(ctx)

    case Loops.resume(scope!(ctx), loop_id!(args)) do
      {:ok, loop} ->
        Jason.encode!(loop)

      {:error, :not_found} ->
        raise "loop not found"

      {:error, :already_active} ->
        raise "loop is already active"

      {:error, :agent_archived} ->
        raise "loop is paused by archive; unarchive the agent instead"

      {:error, :widget_archived} ->
        raise "loop is paused because its widget was archived; restore the widget to resume it"

      {:error, {:not_active, "ended"}} ->
        raise "loop has ended and does not run again"

      {:error, {:not_active, "pending"}} ->
        raise "loop has no program yet; create it with loop.create"

      {:error, reason} ->
        raise "loop.resume failed: #{inspect(reason)}"
    end
  end

  @doc false
  def delete(args, ctx) do
    SalixAgent.CollaborationPolicy.host_command!(ctx)
    loop_id = loop_id!(args)

    case Loops.delete(scope!(ctx), loop_id) do
      :ok -> Jason.encode!(%{"status" => "deleted", "loop_id" => loop_id})
      {:error, :not_found} -> raise "loop not found"
      {:error, reason} -> raise "loop.delete failed: #{inspect(reason)}"
    end
  end

  @doc false
  def webhook(args, ctx) do
    unless arg(args, "action") == "revoke" or
             is_function(SystemsRuntime.get_env(:salix_agent, :loop_webhook_url_builder), 1),
           do: raise("loop webhook URL is not configured")

    case Loops.configure_webhook(scope!(ctx), loop_id!(args), arg(args, "action")) do
      {:ok, loop} -> Jason.encode!(loop)
      {:error, :not_found} -> raise "loop not found"
      {:error, reason} -> raise "loop.webhook failed: #{inspect(reason)}"
    end
  end

  @doc false
  def send_event(args, ctx) do
    event = %{
      "topic" => arg(args, "topic"),
      "payload" => args["payload"] || args[:payload] || %{},
      "event_id" => arg(args, "event_id")
    }

    case Loops.send_event(scope!(ctx), loop_id!(args), event) do
      {:ok, reply} ->
        Jason.encode!(%{"status" => "accepted", "duplicate" => reply["duplicate"] == true})

      {:error, :not_found} ->
        raise "loop not found"

      {:error, :not_resident} ->
        raise "loop is not running on its owner node yet; retry shortly"

      {:error, :mailbox_full} ->
        raise "loop mailbox is full; retry later"

      {:error, {:not_active, status}} ->
        raise "loop is #{status}"

      {:error, {:invalid_event, field}} ->
        raise "invalid event #{field}"

      {:error, reason} ->
        raise "loop.send failed: #{inspect(reason)}"
    end
  end

  @doc false
  def subscribe(args, ctx) do
    event =
      case arg(args, "event") do
        "" -> nil
        event -> event
      end

    case Loops.subscribe_product_event(scope!(ctx), loop_id!(args), event) do
      {:ok, loop} -> Jason.encode!(loop)
      {:error, :not_found} -> raise "loop not found"
      {:error, {:invalid, "event"}} -> raise "unknown product event #{inspect(event)}"
      {:error, reason} -> raise "loop.subscribe failed: #{inspect(reason)}"
    end
  end

  @doc """
  An external runtime Worker settled its Task's Loop run wakes without a
  reply: the Task owner records the quiet run (`TaskOwner.quiet/4`), as a
  Round does for `end_turn(outcome: "done", no_reply: true)`. Only a call
  bound to a signed wake runs (`requester_source_message_ids`, which a cloud
  round never sets). Every input of the call must be a run wake of one
  Task's Loop (or a faultless runtime reminder for unchanged Loop run wakes
  with no other open delegations); only the signed wakes (or the reminder's
  original wake `seq`) are recorded, so a later wake the token does not sign
  still owes a result.
  """
  def quiet(_args, ctx) do
    requester = quiet_ids(ctx[:requester_source_message_ids])
    source_ids = quiet_ids(ctx[:source_message_ids])
    origins = List.wrap(ctx[:trusted_origins])

    with true <-
           ctx[:role] == "worker" and present?(ctx[:agent_id]) and present?(ctx[:session_id]),
         true <- Map.has_key?(ctx, :requester_source_message_ids) and requester != [],
         true <- ctx[:source_message_ids_truncated] != true,
         true <- source_ids != [] and requester -- source_ids == [],
         true <-
           not Map.has_key?(ctx, :admitted_source_message_ids) or
             source_ids -- quiet_ids(ctx[:admitted_source_message_ids]) == [],
         true <- length(origins) == length(source_ids),
         false <- Enum.any?(source_ids, &lifecycle_notice?/1),
         true <-
           Enum.all?(origins, fn origin ->
             origin["provider"] == "loop" or
               (origin["provider"] == "internal" and origin["source_actor_type"] == "system")
           end),
         %{"conversation_id" => conversation_id} = task_loop <-
           TaskOwner.task_from_origins(origins) do
      case TaskOwner.quiet(task_loop, ctx.agent_id, ctx.session_id, requester) do
        {:ok, seq} ->
          Jason.encode!(%{
            "status" => "quiet",
            "conversation_id" => conversation_id,
            "seq" => seq
          })

        {:error, :task_owner_unavailable} ->
          raise "the Task could not record the quiet run now; retry loop.quiet, or send the result Message"

        {:error, _not_quiet} ->
          raise @not_quiet
      end
    else
      _ -> raise @not_quiet
    end
  end

  # ---- helpers ---------------------------------------------------------------

  defp quiet_ids(ids) do
    ids
    |> List.wrap()
    |> Enum.flat_map(&if(is_binary(&1), do: [String.trim(&1)], else: []))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp lifecycle_notice?(id),
    do: match?(["loop", _loop_id, "lifecycle:" <> _], String.split(id, ":", parts: 3))

  defp scope!(ctx) do
    case Loops.scope(ctx) do
      {:ok, scope} -> scope
      {:error, reason} -> raise "background loops unavailable: #{inspect(reason)}"
    end
  end

  defp loop_id!(args) do
    case arg(args, "loop_id") do
      "" -> raise "'loop_id' is required"
      id -> id
    end
  end

  defp arg(args, key), do: to_string(args[key] || args[String.to_atom(key)] || "")
end
