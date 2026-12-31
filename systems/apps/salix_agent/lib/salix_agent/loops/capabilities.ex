defmodule SalixAgent.Loops.Capabilities do
  @moduledoc """
  The host-call surface of a background Loop, and its execution.

  A spinfoam guest reaches the outside world only through `host.call`. There
  is no per-Loop grant: the program is the Agent's own, so a Loop may call
  every capability on this closed allowlist that its creating Agent may call
  itself, and nothing else. The allowlist is:

    * `agent.notify` — wake the Loop's target Session through the ordinary
      delivery path (`SalixAgent.deliver/3`). Requires `dedup_key`; the
      per-Loop notification budget applies.
    * `loop.state.put` / `loop.state.get` — the bounded checkpoint the Loop
      is reloaded from. `put` is fenced by incarnation.
    * `loop.ack` — record that an external event was processed.
    * `loop.log` — a bounded diagnostic line.
    * `loop.next_run` — the next timed run of the Loop's declared trigger
      (`SalixAgent.Loops.next_run/3`).
    * every registry tool classified `safety: "read"`, every external
      environment tool (`env.*`, `device.*`: `env.exec`, `env.copy`, the
      process tools, computer use, Android), every SSH tool (`ssh.*`), and the HTTP API request tool
      `web.http_request` and `composio.execute`, plus `decide` for typed decisions — executed through
      `SalixAgent.SessionToolDispatch`, the same authorization boundary an
      internal round and the JavaScript host use, with the Loop's Agent,
      Session and sealed origin as the context. That dispatch applies the
      Agent's own tool disclosure, so a Loop cannot reach further than the
      Agent that wrote it. Journal events a tool returns are discarded: a
      Loop owns no Session revision.
    * `im_api.internal.read_conversation`, and, where the Group's Cloud VM is retired
      (`SalixAgent.Sandboxes.cloud_vm_retired?/1`), `im_api.internal.task.create`: a Task Loop's
      Worker creates a sandbox Task for a run that needs a machine, in
      place of the Group's Cloud VM that `env.exec` reached. The Task of the
      Loop is the new Task's parent, and the Group's Router takes its result
      (`SalixIM.Provider.Internal`).
    * the provider message reads whose manual marks them `"loop_read" => true`
      (`SalixAgent.Tools.ImRouter.loop_read_tool_names/0`): the Feishu and
      Lark history, thread, single-message and search reads, and the Slack
      channel history and thread replies reads, which serve only a
      non-archived channel the bot is still a member of (never a DM or group
      DM). A call is
      disclosed only when the Agent's own provider manual still lists that one
      operation for it (role, Task scope, plugins, purpose), and it runs with
      the Loop's sealed creator origin, so a signed-in `account` is the
      creator's or none. Other provider operations, reads that stage files
      included, stay out.

  Every conversation or provider message read is admitted by the Loop's
  read budget first (`SalixAgent.Loops.admit_im_read/2`). A tool reply is
  one JSON value of at most 16 KiB encoded: a larger reply keeps a valid
  UTF-8 prefix of its content that fits and gains `"truncated": true`
  (`SalixAgent.ScriptRun.bounded_envelope/4`).

  Environment tools, SSH tools, `composio.execute`, and `web.http_request` are the Loop's hands on the
  outside world: a Loop can run a command on a connected device, tail or
  feed a process, copy files, and poll or post to an HTTP JSON API, on its
  own schedule and without a model round. Other write tools (messaging,
  memory, the workspace, schedules) stay off the allowlist: a Loop that
  needs one notifies the model, which performs it in a normal round under
  the usual tool authorization.

  spinfoam receives the complete Loop allowlist and rejects other names.
  This module rechecks that allowlist and the current incarnation before
  dispatch. The Agent's tool disclosure remains authoritative.
  """

  require Logger

  alias SalixAgent.{Loops, Principal, SessionToolDispatch, ToolDisclosure, Tools}
  alias SalixAgent.Tools.ImRouter
  alias SalixAgent.Loops.{Reconciler, TaskOwner}

  # `arguments` was the exact-equality pin spinfoam applied per capability;
  # without grants every entry is unconstrained.
  @unconstrained %{}

  @notify "agent.notify"
  @state_put "loop.state.put"
  @state_get "loop.state.get"
  @ack "loop.ack"
  @log "loop.log"
  @next_run "loop.next_run"
  @store_builtins [@state_put, @state_get, @ack, @next_run]
  @builtin [@notify, @state_put, @state_get, @ack, @log, @next_run]

  # The external environment surface (`SalixAgent.Tools.Peers`): every tool
  # that acts on a connected device or its environments.
  @environment_prefixes ~w(env. device.)

  # External calls admitted alongside environment tools.
  # decide returns typed judgments without granting access to the selected source.
  @external_request_tools ~w(web.http_request decide composio.execute)

  # Generalized Dynamic Island / Live Activity controls so background Loops can
  # update live status directly without waking the LLM on every poll.
  @live_activity_tools ~w(live_activity.upsert live_activity.end live_activity.list)

  # Scoped in-place refresh and read-only state access for Home Widgets bound
  # strictly to this Loop's own `loop_id`, allowing zero-LLM updates and
  # stateful monitoring without exposing general Home write or cross-Loop reads.
  @home_widget_refresh "home.widget.refresh"
  @home_widget_read_state "home.widget.read_state"

  @read_conversation "im_api.internal.read_conversation"
  @internal_operations [@read_conversation, "im_api.internal.task.create"]

  @max_notify_bytes 8 * 1024
  @max_dedup_bytes 128
  @max_log_bytes 1024
  @default_result_bytes 16 * 1024

  @type loop_ref :: %{
          required(:loop_id) => String.t(),
          required(:incarnation) => integer(),
          required(:agent_id) => String.t(),
          required(:session_id) => String.t(),
          required(:tenant_id) => String.t(),
          required(:group_id) => String.t(),
          # The person the Loop acts for, encoded (`SalixAgent.Principal`).
          optional(:creator) => String.t() | nil,
          optional(:name) => String.t() | nil,
          optional(:task_conversation_id) => String.t() | nil,
          optional(:read_only) => boolean()
        }

  @doc "The built-in capability names."
  @spec builtin() :: [String.t()]
  def builtin, do: @builtin

  @doc false
  @spec transient_store_error?(map() | nil) :: boolean()
  def transient_store_error?(%{"capability" => capability, "message" => message})
      when capability in @store_builtins and is_binary(message),
      do: String.ends_with?(message, "unavailable: :unavailable")

  def transient_store_error?(_other), do: false

  @transient_builtin_messages [
    "dependency admission is saturated",
    "capability deadline exceeded",
    "the AI colleague's pause cannot be read now"
  ]

  @transient_builtin_prefixes [
    "capability crashed: {%DBConnection.ConnectionError{",
    "capability crashed: %DBConnection.ConnectionError{",
    "capability crashed: {{:timeout,",
    "capability crashed: {:timeout,"
  ]

  @transient_notify_messages [
    "notification refused: :unavailable",
    "run not recorded: :unavailable",
    "delivery failed: :proactive_authorization_unavailable",
    "delivery failed: :unavailable",
    "delivery failed: :timeout",
    "delivery failed: :checkout_timeout",
    "delivery failed: :queue_timeout",
    "delivery failed: :mail_operation_pending",
    "delivery failed: :mail_source_changed"
  ]

  @transient_notify_prefixes [
    "delivery failed: {%DBConnection.ConnectionError{",
    "delivery failed: %DBConnection.ConnectionError{",
    "delivery failed: {:exit, {:timeout,",
    "delivery failed: {{:timeout,"
  ]

  @doc false
  @spec transient_exit_error?(map() | nil) :: boolean()
  def transient_exit_error?(%{"capability" => capability, "message" => message} = error)
      when capability in @builtin and is_binary(message) do
    if capability == @notify and
         String.starts_with?(message, "delivery failed: {:owner_unreachable, ") do
      transient_owner_unreachable?(message)
    else
      transient_store_error?(error) or
        String.ends_with?(message, "unavailable: :unavailable") or
        message in @transient_builtin_messages or
        Enum.any?(@transient_builtin_prefixes, &String.starts_with?(message, &1)) or
        (capability == @notify and transient_notify_error?(message))
    end
  end

  def transient_exit_error?(_other), do: false

  @owner_unreachable_reason_pattern ~r/\Adelivery failed: \{:owner_unreachable, (?:"[^"]*"|:[A-Za-z0-9_]+), (.+)\z/s

  @transient_owner_unreachable_reasons [
    ":timeout}",
    ":not_connected}",
    ":noconnection}",
    ":noproc}",
    ":shutdown}",
    "{:erpc, :timeout}}",
    "{:erpc, :noconnection}}",
    "{:erpc, :node_down}}"
  ]

  @transient_owner_unreachable_prefixes [
    "%ErlangError{original: {:erpc, :timeout}",
    "%ErlangError{original: {:erpc, :noconnection}",
    "%ErlangError{original: {:erpc, :node_down}",
    ":timeout,",
    "{:timeout,",
    "{{:timeout,",
    "{:noproc,",
    "{{:noproc,",
    "%DBConnection.ConnectionError{",
    "{%DBConnection.ConnectionError{",
    "{{%DBConnection.ConnectionError{",
    "{{%RuntimeError{message: \"Finch was unable to provide a connection within the timeout",
    "{%RuntimeError{message: \"Finch was unable to provide a connection within the timeout",
    "%RuntimeError{message: \"Finch was unable to provide a connection within the timeout"
  ]

  defp transient_notify_error?(message) do
    message in @transient_notify_messages or
      Enum.any?(@transient_notify_prefixes, &String.starts_with?(message, &1))
  end

  defp transient_owner_unreachable?(message) do
    case Regex.run(@owner_unreachable_reason_pattern, message, capture: :all_but_first) do
      [reason] ->
        reason in @transient_owner_unreachable_reasons or
          String.starts_with?(reason, @transient_owner_unreachable_prefixes)

      _ ->
        false
    end
  end

  @doc false
  @spec product_adapter_pending?(map() | nil) :: boolean()
  def product_adapter_pending?(row) when is_map(row) do
    product_loop?(row) and
      is_nil(SystemsRuntime.get_env(:salix_agent, :loop_authorization_adapter))
  end

  def product_adapter_pending?(_row), do: false

  defp product_loop?(%{"config" => config}) when is_map(config) do
    is_map(config["comma_proactive"]) or is_map(config["comma_mail"])
  end

  defp product_loop?(_row), do: false

  @doc "Every registry tool a Loop may call as a read."
  @spec read_tool_names() :: [String.t()]
  def read_tool_names do
    Tools.registry()
    |> Enum.filter(&(Tools.entry_safety(&1) == "read"))
    |> Enum.map(&Tools.entry_name/1)
    |> Enum.reject(&(&1 in ["help"]))
  end

  @doc "Every external environment tool a Loop may call: the `env.*` and `device.*` entries."
  @spec environment_tool_names() :: [String.t()]
  def environment_tool_names do
    Tools.registry()
    |> Enum.map(&Tools.entry_name/1)
    |> Enum.filter(fn name ->
      Enum.any?(@environment_prefixes, &String.starts_with?(name, &1))
    end)
  end

  @doc "The external request tools a Loop may call, including all registered `ssh.*` tools."
  @spec external_request_tool_names() :: [String.t()]
  def external_request_tool_names do
    registered = Tools.registry() |> Enum.map(&Tools.entry_name/1)
    Enum.filter(registered, &(&1 in @external_request_tools or String.starts_with?(&1, "ssh.")))
  end

  @doc "The generalized Live Activity tools a Loop may call without waking the LLM."
  @spec live_activity_tool_names() :: [String.t()]
  def live_activity_tool_names do
    registered = Tools.registry() |> Enum.map(&Tools.entry_name/1)
    Enum.filter(registered, &(&1 in @live_activity_tools))
  end

  # A Loop's Worker creates child Tasks for a run, in a sandbox or inside
  # Salix, as any Worker does from within its own Task
  # (`SalixIM.Provider.Internal`), in every Group.

  @doc "The complete allowlist."
  @spec allowed_names() :: [String.t()]
  def allowed_names,
    do:
      Enum.uniq(
        @builtin ++
          read_tool_names() ++
          environment_tool_names() ++
          external_request_tool_names() ++
          live_activity_tool_names() ++
          [@home_widget_refresh, @home_widget_read_state] ++
          @internal_operations ++ ImRouter.loop_read_tool_names()
      )

  @doc "The closed allowlist for a read-only Loop."
  @spec read_only_allowed_names() :: [String.t()]
  def read_only_allowed_names do
    (@builtin ++
       read_tool_names() ++
       [@home_widget_read_state, @read_conversation] ++ ImRouter.loop_read_tool_names())
    |> Enum.uniq()
    |> Enum.reject(&excluded_from_read_only?/1)
  end

  defp excluded_from_read_only?(name) do
    Enum.any?(@environment_prefixes, &String.starts_with?(name, &1)) or
      String.starts_with?(name, "ssh.") or
      name in @external_request_tools or
      name in @live_activity_tools or
      name == @home_widget_refresh or
      name == "im_api.internal.task.create"
  end

  @doc """
  The whole Loop allowlist plus the tools the Loop's product binding pins,
  constrained by the Agent's authorization at dispatch.
  """
  @spec load_capabilities(map() | nil) :: [map()]
  def load_capabilities(row \\ nil) do
    names =
      if Loops.read_only?(row),
        do: read_only_allowed_names(),
        else: Enum.uniq(allowed_names() ++ pinned_tools(row))

    Enum.map(names, &%{"name" => &1, "arguments" => @unconstrained})
  end

  # A product that owns a Loop may pin dynamic tools (a plugin MCP read) that
  # are not on the closed allowlist. The adapter's `authorize/3` still checks
  # the exact arguments of every call.
  defp pinned_tools(row) when is_map(row) do
    module = SystemsRuntime.get_env(:salix_agent, :loop_authorization_adapter)

    if is_atom(module) and not is_nil(module) and Code.ensure_loaded?(module) and
         function_exported?(module, :pinned_tools, 1),
       do: module.pinned_tools(row),
       else: []
  end

  defp pinned_tools(_row), do: []

  # The product owning a Loop may bound a pinned dynamic or web read before the
  # guest sees it, so a full provider object or Markdown page fits the program's
  # JSON evidence limits.
  defp project_result(loop, "mcp." <> _ = tool_name, content),
    do: project_via_adapter(loop, tool_name, content)

  defp project_result(loop, tool_name, content) when tool_name in ~w(web.search web.read_pages),
    do: project_via_adapter(loop, tool_name, content)

  defp project_result(_loop, _tool_name, content), do: content

  defp project_via_adapter(loop, tool_name, content) do
    module = SystemsRuntime.get_env(:salix_agent, :loop_authorization_adapter)

    with true <-
           is_atom(module) and not is_nil(module) and Code.ensure_loaded?(module) and
             function_exported?(module, :project_result, 3),
         {:ok, row} <- loops_store().get(loop.loop_id) do
      module.project_result(row, tool_name, content)
    else
      _ -> content
    end
  end

  defp pinned_row_tools(loop_id) do
    case loops_store().get(loop_id) do
      {:ok, row} -> pinned_tools(row)
      _ -> []
    end
  end

  # ---- execution -----------------------------------------------------------

  @doc """
  Execute one capability for a running Loop. Returns the JSON result spinfoam
  hands the guest, or an error message.
  """
  @spec call(loop_ref(), String.t(), map(), pos_integer() | nil) ::
          {:ok, term()} | {:error, String.t()}
  def call(loop, capability, arguments, max_result_bytes \\ nil) do
    started = SystemsClock.monotonic_time()
    arguments = if is_map(arguments), do: arguments, else: %{}

    result =
      with :ok <- check_allowed(loop, capability),
           :ok <- check_incarnation(loop) do
        execute(loop, capability, arguments, max_result_bytes || @default_result_bytes)
      end

    emit("loop_host_call", result_outcome(result), SystemsClock.monotonic_time() - started)
    log_builtin_failure(loop, capability, result)
    result
  end

  # A failed built-in is usually what makes a guest give up (a lost
  # checkpoint, a dropped wake), and the guest's own exit code does not say
  # why. Tool failures are the tool's business, and an over-budget notify is
  # the budget working; both stay out of the log.
  defp log_builtin_failure(_loop, _capability, {:error, "rate_limited"}), do: :ok

  defp log_builtin_failure(loop, capability, {:error, message}) when capability in @builtin do
    Logger.warning(
      "loop #{loop.loop_id} incarnation #{loop.incarnation} #{capability} failed: " <>
        String.slice(message, 0, 512)
    )
  end

  defp log_builtin_failure(_loop, _capability, _result), do: :ok

  # Every capability, read or write, is refused once the Loop has moved to a
  # newer incarnation or left `active`: a stale object on a superseded node
  # sees nothing and changes nothing. Mutations keep their own atomic guard
  # on top of this check.
  defp check_incarnation(loop) do
    case Loops.check_incarnation(loop.loop_id, loop.incarnation) do
      :ok ->
        :ok

      {:error, :stale_incarnation} ->
        {:error, "loop incarnation #{loop.incarnation} is no longer current"}

      {:error, reason} ->
        {:error, "incarnation check unavailable: #{inspect(reason)}"}
    end
  end

  # Salix's own check of the closed allowlist; spinfoam applies the same list
  # in the guest. A tool on the list still passes the Agent's disclosure in
  # `SessionToolDispatch`.
  defp check_allowed(loop, capability) do
    with {:ok, read_only?} <- read_only_loop(loop) do
      allowed? =
        if read_only?,
          do: capability in read_only_allowed_names(),
          else: capability in allowed_names() or capability in pinned_row_tools(loop.loop_id)

      if allowed?,
        do: :ok,
        else: {:error, "capability not available to loops: " <> capability}
    end
  end

  defp read_only_loop(%{read_only: value}) when is_boolean(value), do: {:ok, value}

  defp read_only_loop(%{loop_id: loop_id}) do
    case loops_store().get(loop_id) do
      {:ok, row} -> {:ok, Loops.read_only?(row)}
      {:error, reason} -> {:error, "loop capability check unavailable: #{inspect(reason)}"}
    end
  end

  defp execute(loop, @notify, arguments, _max) do
    content = to_string(arguments["content"] || arguments["text"] || "")
    dedup = to_string(arguments["dedup_key"] || "")

    cond do
      content == "" ->
        {:error, "content is required"}

      byte_size(content) > @max_notify_bytes ->
        {:error, "content exceeds #{@max_notify_bytes} bytes"}

      dedup == "" ->
        {:error, "dedup_key is required"}

      byte_size(dedup) > @max_dedup_bytes ->
        {:error, "dedup_key exceeds #{@max_dedup_bytes} bytes"}

      true ->
        notify(loop, content, dedup)
    end
  end

  defp execute(loop, @state_put, arguments, _max) do
    state = Map.get(arguments, "state", arguments)

    case Loops.put_checkpoint(loop.loop_id, loop.incarnation, state) do
      :ok ->
        {:ok, %{"status" => "stored"}}

      {:error, :stale_incarnation} ->
        {:error, "stale incarnation"}

      {:error, :checkpoint_too_large} ->
        {:error, "checkpoint exceeds #{Loops.max_checkpoint_bytes()} bytes"}

      {:error, :checkpoint_not_encodable} ->
        {:error, "checkpoint is not JSON-encodable: strings must be valid UTF-8"}

      {:error, reason} ->
        {:error, "checkpoint unavailable: #{inspect(reason)}"}
    end
  end

  defp execute(loop, @state_get, _arguments, _max) do
    case Loops.get_checkpoint(loop.loop_id) do
      {:ok, state} -> {:ok, %{"state" => state}}
      {:error, reason} -> {:error, "checkpoint unavailable: #{inspect(reason)}"}
    end
  end

  defp execute(loop, @ack, arguments, _max) do
    event_id = to_string(arguments["event_id"] || "")

    case Loops.ack_event(loop.loop_id, loop.incarnation, event_id) do
      :ok -> {:ok, %{"status" => "acked", "event_id" => event_id}}
      {:error, :invalid_event_id} -> {:error, "event_id is required"}
      {:error, reason} -> {:error, "ack unavailable: #{inspect(reason)}"}
    end
  end

  defp execute(loop, @next_run, arguments, _max) do
    case arguments["after_ms"] do
      after_ms when is_integer(after_ms) or is_nil(after_ms) ->
        case Loops.next_run(loop.loop_id, loop.incarnation, after_ms) do
          {:ok, :ended} ->
            {:ok, %{"ended" => true}}

          {:ok, next} ->
            {:ok, %{"next_run_at" => next}}

          {:error, :no_timed_trigger} ->
            {:error, "this loop has no every_minutes or cron trigger"}

          {:error, :stale_incarnation} ->
            {:error, "stale incarnation"}

          {:error, reason} ->
            {:error, "next run unavailable: #{inspect(reason)}"}
        end

      _other ->
        {:error, "after_ms must be an integer of unix milliseconds"}
    end
  end

  defp execute(loop, @log, arguments, _max) do
    message = arguments["message"] || arguments["text"] || arguments
    encoded = if is_binary(message), do: message, else: Jason.encode!(message)

    CommaLog.log("loop_log", %{
      agent_id: loop.agent_id,
      loop_id: loop.loop_id,
      incarnation: loop.incarnation,
      message: String.slice(encoded, 0, @max_log_bytes)
    })

    {:ok, %{"status" => "logged"}}
  end

  defp execute(loop, @home_widget_refresh, arguments, _max) do
    with :ok <- authorize_source(loop.loop_id, @home_widget_refresh, arguments),
         {:ok, workspace_id} <- require_loop_scope(loop[:group_id], "workspace"),
         {:ok, loop_id} <- require_loop_scope(loop[:loop_id], "loop_id") do
      intelligent_ui? = SalixStore.IntelligentUI.enabled?(%{group_id: workspace_id})

      case build_home_widget_refresh_payload(arguments, intelligent_ui?) do
        {:ok, :data_only, data, resolved_title} ->
          case parse_optional_expected_ui_ref(arguments) do
            {:error, reason} ->
              {:error, reason}

            {:ok, expected_ui_ref} ->
              refresh_opts =
                [data: data, expected_incarnation: loop.incarnation]
                |> then(fn o ->
                  if is_binary(expected_ui_ref),
                    do: Keyword.put(o, :expected_ui_ref, expected_ui_ref),
                    else: o
                end)

              case SalixStore.HomeWidgets.refresh_by_source(
                     workspace_id,
                     %{loop_id: loop_id},
                     nil,
                     nil,
                     resolved_title,
                     refresh_opts
                   ) do
                {:ok, 0} ->
                  {:ok, %{"status" => "no_bound_widget", "updated" => 0}}

                {:ok, count} when is_integer(count) and count > 0 ->
                  {:ok, %{"status" => "refreshed", "updated" => count, "mode" => "data_only"}}

                {:error, {:invalid_field, field, message}} ->
                  {:error, "invalid #{field}: #{message}"}

                {:error, reason} ->
                  {:error, "home widget refresh failed: #{inspect(reason)}"}
              end
          end

        {:ok, payload, resolved_title} ->
          ui_ref = new_uuid_v4()

          case SalixStore.HomeWidgets.refresh_by_source(
                 workspace_id,
                 %{loop_id: loop_id},
                 ui_ref,
                 payload,
                 resolved_title,
                 register_ui_view: true,
                 expected_loop_incarnation: loop.incarnation
               ) do
            {:ok, 0} ->
              {:ok, %{"status" => "no_bound_widget", "updated" => 0}}

            {:ok, count} when is_integer(count) and count > 0 ->
              {:ok, %{"status" => "refreshed", "updated" => count, "ui_ref" => ui_ref}}

            {:error, {:invalid_field, field, message}} ->
              {:error, "invalid #{field}: #{message}"}

            {:error, reason} ->
              {:error, "home widget refresh failed: #{inspect(reason)}"}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp execute(loop, @home_widget_read_state, arguments, max) do
    with :ok <- authorize_source(loop.loop_id, @home_widget_read_state, arguments),
         {:ok, workspace_id} <- require_loop_scope(loop[:group_id], "workspace"),
         {:ok, loop_id} <- require_loop_scope(loop[:loop_id], "loop_id") do
      widget_id =
        case arguments do
          %{"widget_id" => id} when is_binary(id) ->
            trimmed = String.trim(id)
            if trimmed == "", do: nil, else: trimmed

          _ ->
            nil
        end

      arg_max =
        case arguments do
          %{"max" => m} when is_integer(m) and m > 0 -> m
          _ -> @default_result_bytes
        end

      budget =
        [max, arg_max, @default_result_bytes]
        |> Enum.filter(&(is_integer(&1) and &1 > 0))
        |> Enum.min()

      case SalixStore.HomeWidgets.read_state_for_loop(workspace_id, loop_id, widget_id) do
        {:ok, nil} ->
          {:ok,
           %{
             "status" => "no_bound_widget",
             "widget_id" => nil,
             "state_json" => %{},
             "records" => []
           }}

        {:ok, widget} ->
          payload = %{
            "status" => "ok",
            "widget_id" => widget["id"],
            "ui_ref" => widget["ui_ref"],
            "title" => widget["title"],
            "view_rev" => widget["view_rev"],
            "state_json" => widget["state_json"] || %{},
            "records" => widget["records"] || [],
            "updated_at" => widget["updated_at"]
          }

          {:ok, fit_widget_read_state_budget(payload, budget)}

        {:error, :not_found} ->
          {:error, "widget not bound to this loop"}

        {:error, reason} ->
          {:error, "home widget read_state failed: #{inspect(reason)}"}
      end
    end
  end

  defp execute(loop, tool_name, arguments, max_result_bytes) do
    with :ok <- check_tool_destination(tool_name, arguments),
         {:ok, row} <- loops_store().get(loop.loop_id),
         :ok <- authorize_row(row, tool_name, arguments),
         :ok <- admit_im_read(loop, tool_name) do
      execute_tool(loop, row, tool_name, arguments, max_result_bytes)
    end
  end

  defp fit_widget_read_state_budget(payload, budget) do
    if byte_size(Jason.encode!(payload)) <= budget do
      payload
    else
      # First trim records from the tail to fit within budget while keeping valid JSON.
      trimmed_records = trim_records_to_budget(payload, payload["records"] || [], budget)
      candidate = payload |> Map.put("records", trimmed_records) |> Map.put("truncated", true)

      if byte_size(Jason.encode!(candidate)) <= budget do
        candidate
      else
        # If state_json itself exceeds budget, return a bounded summary envelope.
        minimal =
          candidate
          |> Map.put("records", [])
          |> Map.put("state_json", %{})

        if byte_size(Jason.encode!(minimal)) <= budget do
          minimal
        else
          %{"status" => "ok", "widget_id" => payload["widget_id"], "truncated" => true}
        end
      end
    end
  end

  defp trim_records_to_budget(payload, records, budget) do
    base = payload |> Map.put("records", []) |> Map.put("truncated", true)
    base_bytes = byte_size(Jason.encode!(base))

    if base_bytes >= budget do
      []
    else
      records
      |> Enum.reduce_while({[], base_bytes}, fn rec, {acc, used} ->
        rec_bytes = byte_size(Jason.encode!(rec)) + 1

        if used + rec_bytes <= budget do
          {:cont, {[rec | acc], used + rec_bytes}}
        else
          {:halt, {acc, used}}
        end
      end)
      |> elem(0)
      |> Enum.reverse()
    end
  end

  # Every conversation or provider message read a Loop makes counts against
  # the Loop's read budget (`Loops.admit_im_read/2`) before it is dispatched,
  # so a program that polls in a tight loop cannot spend its tenant's
  # provider quota.
  defp admit_im_read(loop, tool_name) do
    if tool_name == @read_conversation or loop_read?(tool_name) do
      case Loops.admit_im_read(loop.loop_id, loop.incarnation) do
        :ok -> :ok
        {:error, :rate_limited} -> {:error, "rate_limited"}
        {:error, :budget_paused} -> {:error, "read budget exhausted; loop paused"}
        {:error, :ended} -> {:error, "the loop ended at its end time"}
        {:error, :stale_incarnation} -> {:error, "stale incarnation"}
        {:error, reason} -> {:error, "read refused: #{inspect(reason)}"}
      end
    else
      :ok
    end
  end

  # Only an `im_api.*` name can be a provider read: other calls skip building
  # the provider manuals.
  defp loop_read?("im_api." <> _ = tool_name), do: tool_name in ImRouter.loop_read_tool_names()
  defp loop_read?(_tool_name), do: false

  # A provider read revoked while it ran (the Agent's role, Task scope,
  # plugin or purpose no longer discloses it) returns nothing to the guest.
  defp still_disclosed(loop, tool_name) do
    if loop_read?(tool_name) do
      disclosed = loop |> tool_ctx(tool_name) |> Map.get(:tool_disclosure, %{})
      tools = disclosed["tools"] || []

      if Enum.any?(tools, &(&1["name"] == tool_name and &1["callable"] != false)),
        do: :ok,
        else: {:error, "tool not available to this loop: " <> tool_name}
    else
      :ok
    end
  end

  # Workspace and skill writes need a Session journal commit, which Loops do not own.
  defp check_tool_destination("ssh.download", arguments) do
    if SalixAgent.DriveMount.matches?(arguments["destination"]),
      do: :ok,
      else:
        {:error,
         "Loop SSH downloads require a /drive destination. Use a normal round for workspace downloads."}
  end

  defp check_tool_destination(_tool_name, _arguments), do: :ok

  defp execute_tool(loop, row, tool_name, arguments, max_result_bytes) do
    # Watch checkpoints compare bytes. Keep the original arguments for both consent checks.
    args =
      if tool_name == "web.search" and product_loop?(row),
        do: Map.put(arguments, "provider", "exa"),
        else: arguments

    call = %{
      id:
        "loop:" <>
          loop.loop_id <>
          ":" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      name: tool_name,
      args: args
    }

    # `Loops.Host` runs this call inside the Loop's own `:tool` dependency
    # job, which already holds a Tenant slot: the tool runs under it.
    ctx = loop |> tool_ctx(tool_name) |> SalixAgent.Tools.admitted_dependency()

    case SessionToolDispatch.execute([call], ctx) do
      [result] ->
        content = to_string(result[:content] || result["content"] || "")

        cond do
          result[:error] == true or result["error"] == true ->
            {:error, "tool failed: " <> String.slice(content, 0, 512)}

          # The Agent's disclosure no longer lists the tool (a revoked role,
          # scope, plugin or purpose): the call did not run, and a guest
          # cannot act on the help a model round gets in its place.
          refused_guidance?(result, content) ->
            {:error, "tool not available to this loop: " <> tool_name}

          true ->
            # A Loop owns no Session revision, so journal events the tool
            # returned are dropped here, deliberately.
            payload =
              bounded_payload(
                tool_name,
                project_result(loop, tool_name, content),
                max_result_bytes
              )

            # Revocation during a read must not return its result to the guest.
            with :ok <- authorize_source(loop.loop_id, tool_name, arguments),
                 :ok <- still_disclosed(loop, tool_name),
                 do: {:ok, payload}
        end

      other ->
        {:error, "tool dispatch returned #{inspect(other) |> String.slice(0, 256)}"}
    end
  rescue
    exception -> {:error, "tool raised: " <> Exception.message(exception)}
  catch
    kind, value -> {:error, "tool #{kind}: #{inspect(value) |> String.slice(0, 256)}"}
  end

  defp refused_guidance?(result, content) do
    reason =
      result[:guidance_reason] ||
        with true <- result[:status] == "guidance",
             {:ok, %{"guidance_reason" => reason}} <- Jason.decode(content),
             do: reason,
             else: (_ -> nil)

    reason in ["not_callable", "not_disclosed"]
  end

  # spinfoam hands the guest one JSON value of at most 16 KiB. The bound is
  # the whole encoded reply: tool text full of quotes or escapes grows when
  # it is encoded again as the `content` string. A reply over it keeps a
  # valid UTF-8 prefix of the content that fits and says
  # `"truncated": true`; a reply that fits is unchanged. A typed decision is
  # all or nothing: a cut decision is no decision.
  defp bounded_payload("decide", content, max_result_bytes) do
    payload = %{"tool" => "decide", "error" => false, "content" => content}

    if byte_size(Jason.encode!(payload)) > max_result_bytes,
      do: %{payload | "content" => Jason.encode!(%{"error" => %{"code" => "result_too_large"}})},
      else: payload
  end

  defp bounded_payload(tool_name, content, max_result_bytes) do
    SalixAgent.ScriptRun.bounded_envelope(
      %{"tool" => tool_name, "error" => false},
      "content",
      content,
      min(max_result_bytes, @default_result_bytes)
    )
  end

  defp tool_ctx(loop, tool_name) do
    origin = origin(loop)
    agent = loop_agent(loop.agent_id)
    role = agent && agent["role"]

    base =
      %{
        agent_id: loop.agent_id,
        session_id: loop.session_id,
        tenant_id: loop.tenant_id,
        group_id: loop.group_id,
        role: role,
        runtime_kind: :internal,
        loop_id: loop.loop_id,
        task_conversation_id: loop[:task_conversation_id],
        round_id: "loop:" <> loop.loop_id <> ":" <> Integer.to_string(loop.incarnation),
        defer_tool_observations: true
      }
      # A Loop calls tools as its Agent's rounds do, under the same purpose and
      # group policies: a Collaborative Task's or Privacy Group's Loop reaches
      # no more than its Agent. A missing or unreadable Agent or Group fails
      # closed.
      |> Map.merge(loop_round_policies(loop, agent))

    base
    |> Map.put(
      :tool_disclosure,
      ToolDisclosure.materialize_prepared(
        role,
        :internal,
        base,
        ImRouter.internal_task_disclosure_entries(base) ++
          ImRouter.loop_read_disclosure_entries(base, tool_name),
        pinned_mcp_entries(loop, tool_name, base)
      )
    )
    |> then(fn ctx ->
      if origin,
        do:
          ctx
          |> Map.put(:trusted_origins, [origin])
          |> SalixAgent.ToolCallProvenance.act_for(origin),
        else: SalixAgent.ToolCallProvenance.act_for(ctx, nil)
    end)
  end

  @doc false
  def loop_round_policies(_loop, nil) do
    {policies, _scope} = SalixAgent.PolicyDecoder.resolve_agent_policies(nil)
    policies
  end

  def loop_round_policies(loop, agent) when is_map(agent) do
    # A Loop's row always names its Group, so a Group record that is gone is
    # refused as one that cannot be read, not taken as an ordinary Group.
    {policies, _scope} =
      SalixAgent.PolicyDecoder.resolve_agent_policies(
        %{
          agent_id: loop.agent_id,
          tenant_id: loop[:tenant_id],
          group_id: loop[:group_id],
          purpose: agent["purpose"]
        },
        group: SalixAgent.GroupContext.get(loop[:group_id], loop[:tenant_id])
      )

    policies
  end

  # A pinned MCP read is the one dynamic MCP tool this call may use.
  defp pinned_mcp_entries(loop, "mcp." <> _ = tool_name, ctx) do
    if tool_name in pinned_row_tools(loop.loop_id),
      do: Enum.filter(Tools.MCP.dynamic_disclosure_entries(ctx), &(&1["name"] == tool_name)),
      else: []
  end

  defp pinned_mcp_entries(_loop, _tool_name, _ctx), do: []

  defp loop_agent(agent_id) do
    case SalixAgent.Control.get(agent_id) do
      {:ok, agent} -> agent
      _ -> nil
    end
  end

  # ---- notification --------------------------------------------------------

  # A delivered wake is one run of the Loop (`Loops.record_run/3`). A wake
  # the delivery ledger already held counts once: the run keeps its source.
  defp notify(loop, content, dedup) do
    case Loops.admit_notification(loop.loop_id, loop.incarnation) do
      :ok ->
        with {:ok, %{"status" => status}} = delivered when status != "skipped" <-
               deliver_notification(loop_record(loop), content, dedup) do
          case Loops.record_run(loop.loop_id, loop.incarnation, "loop:#{loop.loop_id}:#{dedup}") do
            :ok -> delivered
            {:error, reason} -> {:error, "run not recorded: #{inspect(reason)}"}
          end
        end

      {:error, :ended} ->
        {:error, "the loop ended at its end time"}

      {:error, :rate_limited} ->
        {:error, "rate_limited"}

      {:error, :budget_paused} ->
        {:error, "notification budget exhausted; loop paused"}

      {:error, :stale_incarnation} ->
        {:error, "stale incarnation"}

      {:error, reason} ->
        {:error, "notification refused: #{inspect(reason)}"}
    end
  end

  @doc """
  Deliver a Loop notification into its target Session. `record` is the Loop
  row (or a loop ref). The source id is `loop:<id>:<dedup_key>`, so a retry
  after a timeout dedupes on the delivery ledger.
  """
  @spec deliver_notification(map(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def deliver_notification(record, content, dedup, opts \\ []) do
    started = SystemsClock.monotonic_time()
    loop_id = record["id"] || record[:loop_id]
    agent_id = record["agent_id"] || record[:agent_id]
    session_id = record["session_id"] || record[:session_id]
    name = record["name"] || record[:name]
    label = if name in [nil, ""], do: loop_id, else: "#{name} (#{loop_id})"

    incarnation = record["incarnation"] || record[:incarnation]

    origin =
      case Principal.loop_origin(loop_id, Loops.creator(record)) do
        %{} = map when is_integer(incarnation) -> Map.put(map, "loop_incarnation", incarnation)
        other -> other
      end

    payload =
      %{
        content: "Background loop #{label}:\n" <> content,
        session_id: session_id,
        kind: "loop",
        role: "user",
        source_sent_at_ms: SystemsClock.system_time(:millisecond)
      }
      |> put_origin(origin)
      |> then(fn map ->
        if is_integer(incarnation), do: Map.put(map, :loop_incarnation, incarnation), else: map
      end)

    result =
      with :ok <- authorize_source(loop_id) do
        # A product that owns this Loop's wakes records them as its own matters
        # and hands them to the agent through its one delivery path. Every
        # other Loop wakes its Session directly.
        # A lifecycle notice (paused, exited, failed) is about the Loop
        # itself: it reaches a Task Loop's Worker in its Task, and any other
        # Loop's Session directly.
        delivered =
          if opts[:lifecycle] == true,
            do: task_wake(record, payload, "loop:" <> loop_id <> ":" <> dedup),
            else: task_or_product_delivery(record, loop_id, content, dedup, payload)

        case delivered do
          :default ->
            SalixAgent.deliver(agent_id, Map.delete(payload, :loop_incarnation),
              source_message_id: "loop:" <> loop_id <> ":" <> dedup,
              create: false,
              session_check: :staging,
              surface: "loop"
            )

          result ->
            result
        end
      end

    outcome =
      case result do
        {:ok, :created} -> "ok"
        {:ok, :duplicate} -> "already"
        {:ok, :skipped} -> "ok"
        {:error, :missing_session_id} -> "unroutable"
        {:error, _} -> "error"
      end

    emit("loop_notify", outcome, SystemsClock.monotonic_time() - started)

    case result do
      {:ok, :skipped} ->
        {:ok, %{"status" => "skipped"}}

      {:ok, :created} ->
        {:ok, %{"status" => "queued"}}

      {:ok, :duplicate} ->
        {:ok, %{"status" => "duplicate"}}

      {:error, reason} when reason in [:missing_session_id, :invalid_session_id] ->
        Loops.mark_undeliverable(loop_id)
        {:error, "target session is not deliverable"}

      {:error, reason} ->
        if undeliverable_target?(reason), do: Loops.mark_undeliverable(loop_id)
        {:error, "delivery failed: " <> (inspect(reason) |> String.slice(0, 256))}
    end
  end

  # A Task Loop's Worker that took its Task up in a new Session is woken
  # there: the Loop follows it first, once per wake.
  defp task_wake(record, payload, source_id) do
    case TaskOwner.wake(record, payload, source_id) do
      {:error, {:task_worker_moved, session}} ->
        loop_id = record["id"] || record[:loop_id]

        case Loops.follow_task_worker(loop_id, session) do
          :ok -> TaskOwner.wake(put_session(record, session), payload, source_id)
          {:error, _} = error -> error
        end

      result ->
        result
    end
  end

  defp put_session(record, session) do
    if Map.has_key?(record, "session_id"),
      do: Map.put(record, "session_id", session),
      else: Map.put(record, :session_id, session)
  end

  defp task_or_product_delivery(record, loop_id, content, dedup, payload) do
    case task_wake(record, payload, "loop:" <> loop_id <> ":" <> dedup) do
      :default -> product_delivery(loop_id, content, dedup, payload[:trusted_origin])
      result -> result
    end
  end

  defp product_delivery(loop_id, content, dedup, origin) do
    module = SystemsRuntime.get_env(:salix_agent, :loop_authorization_adapter)

    with true <-
           is_atom(module) and not is_nil(module) and Code.ensure_loaded?(module) and
             function_exported?(module, :deliver, 4),
         {:ok, row} <- loops_store().get(loop_id) do
      module.deliver(row, content, dedup, origin)
    else
      false -> :default
      {:error, _} = error -> error
    end
  end

  defp authorize_source(loop_id, capability \\ "agent.notify", args \\ %{}) do
    with {:ok, row} <- loops_store().get(loop_id), do: authorize_row(row, capability, args)
  end

  defp authorize_row(row, capability, args) do
    case SystemsRuntime.get_env(:salix_agent, :loop_authorization_adapter) do
      nil ->
        if product_loop?(row),
          do: {:error, :proactive_authorization_unavailable},
          else: :ok

      module ->
        module.authorize(row, capability, args)
    end
  end

  defp loops_store, do: SystemsRuntime.get_env(:salix_agent, :loops_store_mod, SalixStore.Loops)

  # The archived-target refusal and a retired session are permanent for
  # this Loop; storage trouble and timeouts are not.
  defp undeliverable_target?({:bad_request, "agent is archived"}), do: true
  defp undeliverable_target?(:not_found), do: true
  # The Task Loop's Worker left its Task: no run reaches anyone.
  defp undeliverable_target?(:task_worker_missing), do: true
  defp undeliverable_target?(_), do: false

  defp put_origin(payload, nil), do: payload
  defp put_origin(payload, origin), do: Map.put(payload, :trusted_origin, origin)

  defp origin(loop), do: Principal.loop_origin(loop.loop_id, loop[:creator])

  defp loop_record(loop) do
    %{
      "id" => loop.loop_id,
      "group_id" => loop[:group_id],
      "agent_id" => loop.agent_id,
      "session_id" => loop.session_id,
      "task_conversation_id" => loop[:task_conversation_id],
      "name" => loop[:name],
      "creator" => loop[:creator],
      "incarnation" => loop[:incarnation]
    }
  end

  @doc false
  def release_after_pause(agent_id, loop_id), do: Reconciler.release_loop(agent_id, loop_id)

  defp result_outcome({:ok, _}), do: "ok"
  defp result_outcome({:error, "rate_limited"}), do: "over_budget"
  defp result_outcome({:error, "stale incarnation"}), do: "rejected"
  defp result_outcome({:error, "capability not available to loops: " <> _}), do: "rejected"
  defp result_outcome({:error, _}), do: "error"

  defp require_loop_scope(value, _label) when is_binary(value) and value != "", do: {:ok, value}
  defp require_loop_scope(_value, label), do: {:error, "missing #{label} scope"}

  defp parse_optional_expected_ui_ref(arguments) when is_map(arguments) do
    case Map.fetch(arguments, "expected_ui_ref") do
      :error ->
        {:ok, nil}

      {:ok, value} when is_binary(value) ->
        trimmed = String.trim(value)

        if trimmed != "" do
          {:ok, trimmed}
        else
          {:error, "invalid expected_ui_ref: must be a non-empty string"}
        end

      {:ok, _other} ->
        {:error, "invalid expected_ui_ref: must be a non-empty string"}
    end
  end

  defp build_home_widget_refresh_payload(arguments, intelligent_ui?) when is_map(arguments) do
    code = arguments["code"]
    view = arguments["view"]
    data = Map.get(arguments, "data")
    state = Map.get(arguments, "state")
    title = arguments["title"]
    summary = arguments["summary"]

    cond do
      Map.has_key?(arguments, "html") or Map.has_key?(arguments, "script") ->
        {:error, "html/script markup is not permitted"}

      is_binary(code) and is_map(view) ->
        {:error, "provide either code or view, not both"}

      not (is_nil(title) or is_binary(title)) ->
        {:error, "title must be a string"}

      not (is_nil(summary) or is_binary(summary)) ->
        {:error, "summary must be a string"}

      # Pure data refresh mode for PR 25 Spinfoam eBPF Loop (reuses CIR v1 program in place)
      is_nil(code) and is_nil(view) and is_map(data) ->
        cond do
          not intelligent_ui? ->
            {:error, "Intelligent UI (CIR v1) is not enabled for this workspace"}

          SalixStore.IntelligentUI.Compiler.contains_forbidden_key?(data) ->
            {:error, "invalid data: contains forbidden prototype key"}

          true ->
            case Jason.encode(data) do
              {:ok, encoded} when byte_size(encoded) <= 64 * 1024 ->
                resolved_title =
                  if is_binary(title) and String.trim(title) != "",
                    do: String.trim(title),
                    else: nil

                {:ok, :data_only, data, resolved_title}

              {:ok, _} ->
                {:error, "invalid data: exceeds 64 KiB"}

              {:error, _} ->
                {:error, "invalid data: must be JSON-encodable"}
            end
        end

      # Restricted JSX code compilation mode -> CIR v1
      is_binary(code) ->
        cond do
          not intelligent_ui? ->
            {:error, "Intelligent UI (CIR v1) is not enabled for this workspace"}

          not (is_nil(data) or is_map(data)) ->
            {:error, "data must be an object"}

          true ->
            case SalixStore.IntelligentUI.Compiler.compile(code,
                   data: data,
                   title: title,
                   summary: summary,
                   home_widget: true
                 ) do
              {:ok, cir} ->
                resolved_title =
                  case title do
                    t when is_binary(t) ->
                      trimmed = String.trim(t)

                      if trimmed != "",
                        do: trimmed,
                        else: SalixStore.IntelligentUI.Compiler.extract_title(cir)

                    _ ->
                      SalixStore.IntelligentUI.Compiler.extract_title(cir)
                  end

                {:ok, cir, resolved_title}

              {:error, field, message, _hint} ->
                {:error, "invalid code (#{field}): #{message}"}
            end
        end

      not is_map(view) ->
        {:error, "code, view, or data must be provided"}

      not (is_nil(state) or is_map(state)) ->
        {:error, "state must be an object"}

      true ->
        normalized_state = state || %{}
        completed_view = SalixStore.DynamicUIView.complete(view)

        case SalixStore.DynamicUIView.validate(completed_view, normalized_state) do
          :ok ->
            payload =
              %{
                "version" => 5,
                "view" => completed_view,
                "state" => normalized_state
              }
              |> then(fn map ->
                trimmed = if is_binary(summary), do: String.trim(summary), else: ""
                if trimmed != "", do: Map.put(map, "summary", trimmed), else: map
              end)

            resolved_title =
              case title do
                t when is_binary(t) ->
                  trimmed = String.trim(t)

                  if trimmed != "",
                    do: trimmed,
                    else: SalixStore.DynamicUIView.extract_title(completed_view)

                _ ->
                  SalixStore.DynamicUIView.extract_title(completed_view)
              end

            {:ok, payload, resolved_title}

          {:error, field, message, _hint} ->
            {:error, "invalid view (#{field}): #{message}"}
        end
    end
  end

  defp new_uuid_v4 do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = SystemsRuntime.Proc.random_bytes(16)

    <<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>
    |> Base.encode16(case: :lower)
    |> then(fn <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> ->
      "#{p1}-#{p2}-#{p3}-#{p4}-#{p5}"
    end)
  end

  defp emit(operation, outcome, duration) do
    Salix.Telemetry.emit_operation("salix_agent", operation, "loop", outcome, duration)
  end
end
