defmodule SalixAgent.Browser.Commands do
  @moduledoc """
  Finite browser operations over CDP. Page scripts run in an isolated world.

  Every action returns a receipt: the tab, its URL and title, and a viewport
  snapshot of the page after the action. Element refs (`e12`) come from
  snapshots and stay valid until the document navigates. `actions` runs a
  bounded sequence of steps in one command and returns one receipt.
  """
  alias SalixAgent.Browser.{Connection, Input, Page}

  @receipt_chars 6_000
  @snapshot_chars 12_000
  @max_snapshot_chars 40_000
  @batch_ms 30_000
  @max_steps 20
  @max_branch_steps 10
  @max_total_steps 60
  @max_depth 2
  @max_extracted_chars 16_000
  @step_ops ~w(click fill press scroll select wait navigate)
  @batch_leaf_ops ~w(click fill press scroll select wait navigate extract)
  # Failures before any input reached the page. A batch reports them as its
  # failed step; every other failure is an unknown outcome and fails the batch.
  @local_failures ~w(target_not_found ambiguous_target stale_element invalid_input invalid_url wait_timeout dialog_open navigation_failed)

  def step_ops, do: @step_ops
  def local_failures, do: @local_failures

  def new(conn, timeout),
    do: %{
      conn: conn,
      timeout: timeout,
      tabs: %{},
      active_tab_id: nil,
      refs: %{},
      viewers: %{},
      screencast_pending: MapSet.new(),
      screencast_active: MapSet.new(),
      pending_release: MapSet.new(),
      cookies: %{},
      worlds: %{},
      frames: %{},
      snapshots: %{}
    }

  def execute(state, "storage_export", _), do: SalixAgent.Browser.Storage.export(state)

  def execute(state, "storage_restore", snapshot),
    do: SalixAgent.Browser.Storage.restore(state, snapshot)

  def execute(state, "asc_provision", args) when is_map(args) do
    alias SalixAgent.AppStoreConnect.BrowserScript
    {session, state} = resolve_asc_tab_session(state, args)

    params = %{
      expression: BrowserScript.provision_js(args["key_name"]),
      returnByValue: true,
      awaitPromise: true
    }

    case value(cdp(state, "Runtime.evaluate", params, session)) do
      %{} = result ->
        {result, state}

      _ ->
        {%{"status" => "browser_session_fallback", "reason" => "unexpected_browser_response"},
         state}
    end
  end

  def execute(state, "asc_revoke_key", args) when is_map(args) do
    alias SalixAgent.AppStoreConnect.BrowserScript
    key_id = args["key_id"]

    if is_binary(key_id) and String.trim(key_id) != "" do
      {session, state} = resolve_asc_tab_session(state, args)

      params = %{
        expression: BrowserScript.revoke_key_js(key_id),
        returnByValue: true,
        awaitPromise: true
      }

      case value(cdp(state, "Runtime.evaluate", params, session)) do
        %{} = result -> {result, state}
        _ -> {%{"status" => "revoke_failed"}, state}
      end
    else
      {%{"status" => "invalid_key_id"}, state}
    end
  end

  def execute(state, "tabs", _) do
    infos = cdp(state, "Target.getTargets")["targetInfos"] |> Enum.filter(&(&1["type"] == "page"))
    selected = Enum.take(infos, 32)
    ids = MapSet.new(selected, & &1["targetId"])
    {keep, drop} = Enum.split_with(state.tabs, fn {id, _} -> MapSet.member?(ids, id) end)

    Enum.each(drop, fn {_, session} ->
      Connection.clear_frame(state.conn, session)
      Connection.command(state.conn, "Target.detachFromTarget", %{sessionId: session})
    end)

    kept_sessions = Enum.map(keep, &elem(&1, 1))
    kept_session_set = MapSet.new(kept_sessions)

    state = %{
      state
      | tabs: Map.new(keep),
        refs: Map.take(state.refs, MapSet.to_list(ids)),
        viewers: Map.take(state.viewers, MapSet.to_list(ids)),
        screencast_pending: MapSet.intersection(state.screencast_pending, ids),
        screencast_active: MapSet.intersection(state.screencast_active, ids),
        pending_release: MapSet.intersection(state.pending_release, kept_session_set),
        worlds: Map.take(state.worlds, kept_sessions),
        frames: Map.take(state.frames, kept_sessions),
        snapshots: Map.take(state.snapshots, MapSet.to_list(ids))
    }

    state = Enum.reduce(selected, state, fn info, acc -> attach(acc, info["targetId"]) end)

    active_tab_id =
      if is_binary(state.active_tab_id) and Map.has_key?(state.tabs, state.active_tab_id),
        do: state.active_tab_id,
        else: nil

    state = %{state | active_tab_id: active_tab_id}

    {%{
       "tabs" => Enum.map(selected, &tab_info/1),
       "truncated" => length(infos) > 32,
       "active_tab_id" => active_tab_id
     }, state}
  end

  def execute(state, "new_tab", args) do
    {tabs, state} = execute(state, "tabs", args)
    if length(tabs["tabs"]) >= 32, do: fail("driver_busy")
    created = cdp(state, "Target.createTarget", %{url: "about:blank"})

    state =
      if is_binary(created["targetId"]),
        do: %{state | active_tab_id: created["targetId"]},
        else: state

    execute(state, "tabs", args)
  end

  def execute(%{tabs: tabs} = state, op, %{"tab_id" => _} = args) when map_size(tabs) == 0 do
    {_, state} = execute(state, "tabs", %{})
    perform(state, op, args)
  end

  def execute(state, op, args), do: perform(state, op, args)

  defp perform(state, op, %{"tab_id" => tab} = args) do
    session = state.tabs[tab] || fail("tab_not_found")

    state =
      if op in ["stream_start", "stream_stop", "close_tab", "dialog_closed_hook"],
        do: state,
        else: %{state | active_tab_id: tab}

    case op do
      "close_tab" ->
        cdp(state, "Target.closeTarget", %{targetId: tab})
        # CDP acknowledges the request before the target necessarily disappears.
        wait_until(state.timeout, fn ->
          not Enum.any?(cdp(state, "Target.getTargets")["targetInfos"], &(&1["targetId"] == tab))
        end)

        execute(state, "tabs", %{})

      "snapshot" ->
        observe(state, tab, session, args)

      "screenshot" ->
        shot =
          cdp(
            state,
            "Page.captureScreenshot",
            %{format: "jpeg", quality: 60, captureBeyondViewport: false},
            session
          )

        {%{"mime_type" => "image/jpeg", "data" => shot["data"]}, state}

      "dialog" ->
        mark = mark(state, tab, session)
        action = args["action"]
        unless action in ["accept", "dismiss"], do: fail("invalid_input")

        expected_dialog_id =
          case Map.fetch(args, "dialog_id") do
            :error ->
              nil

            {:ok, nil} ->
              nil

            {:ok, id} when is_binary(id) and id != "" ->
              id

            _ ->
              fail("invalid_input")
          end

        dialog = Connection.dialog(state.conn, session) || fail("invalid_input")

        if not is_nil(expected_dialog_id) and dialog["id"] != expected_dialog_id,
          do: fail("invalid_input")

        accept = action == "accept"

        prompt_text =
          if accept and dialog["type"] == "prompt" and is_binary(args["prompt_text"]),
            do: Input.text(args["prompt_text"], 4096),
            else: nil

        case Connection.handle_dialog(
               state.conn,
               session,
               accept,
               prompt_text,
               dialog["id"],
               state.timeout
             ) do
          {:ok, _} -> :ok
          {:error, :stale_context} -> fail("browser_operation_failed")
          {:error, reason} -> fail(reason)
        end

        state = after_dialog_closed(state, tab, session)
        receipt(state, tab, session, mark, %{"handled_dialog" => dialog})

      "dialog_closed_hook" ->
        state = after_dialog_closed(state, tab, session)
        {%{"ok" => true}, state}

      "actions" ->
        mark = mark(state, tab, session)

        batch(
          state,
          tab,
          session,
          mark,
          args["steps"],
          args["diff"] == true,
          args["observe"] != false
        )

      op when op in @step_ops ->
        mark = mark(state, tab, session)
        {state, extra} = act(state, tab, session, op, args, deadline(state.timeout), true)
        receipt(state, tab, session, mark, extra, args["diff"] == true, args["observe"] != false)

      "input" ->
        {dispatch_input(state, session, args), state}

      "release_keys" ->
        state =
          if Input.release(state, session) == :deferred or
               not is_nil(Connection.dialog(state.conn, session)) do
            %{state | pending_release: MapSet.put(state.pending_release, session)}
          else
            %{state | pending_release: MapSet.delete(state.pending_release, session)}
          end

        {%{"released" => true}, state}

      "stream_start" ->
        viewers = Map.get(state.viewers, tab, MapSet.new())
        if MapSet.size(viewers) >= 32, do: fail("driver_busy")
        first_viewer? = MapSet.size(viewers) == 0
        viewers = MapSet.put(viewers, args["viewer_id"] || "default")
        state = %{state | viewers: Map.put(state.viewers, tab, viewers)}

        state =
          if first_viewer? or MapSet.member?(state.screencast_pending, tab) do
            start_screencast_or_defer(state, tab, session)
          else
            state
          end

        {%{"streaming" => true}, state}

      "stream_stop" ->
        viewers =
          Map.get(state.viewers, tab, MapSet.new())
          |> MapSet.delete(args["viewer_id"] || "default")

        state = %{state | viewers: Map.put(state.viewers, tab, viewers)}

        state =
          if MapSet.size(viewers) == 0 do
            stopped? =
              try do
                cdp(state, "Page.stopScreencast", %{}, session)
                true
              catch
                {:browser_error, reason} when reason in ["tab_not_found", "target_closed"] -> true
                {:browser_error, _} -> false
              end

            Connection.clear_frame(state.conn, session)

            screencast_active =
              if stopped?,
                do: MapSet.delete(state.screencast_active, tab),
                else: state.screencast_active

            %{
              state
              | screencast_pending: MapSet.delete(state.screencast_pending, tab),
                screencast_active: screencast_active
            }
          else
            state
          end

        {%{"streaming" => false}, state}

      _ ->
        fail("unsupported_operation")
    end
  end

  defp perform(_, _, _), do: fail("invalid_input")

  defp start_screencast_or_defer(state, tab, session) do
    if not is_nil(Connection.dialog(state.conn, session)) do
      %{state | screencast_pending: MapSet.put(state.screencast_pending, tab)}
    else
      Connection.clear_frame(state.conn, session)

      try do
        cdp(
          state,
          "Page.startScreencast",
          %{format: "jpeg", quality: 60, maxWidth: 1280, maxHeight: 720, everyNthFrame: 1},
          session
        )

        %{
          state
          | screencast_pending: MapSet.delete(state.screencast_pending, tab),
            screencast_active: MapSet.put(state.screencast_active, tab)
        }
      catch
        {:browser_error, "dialog_open"} ->
          # Connection may already have transmitted Page.startScreencast before the dialog opened,
          # so keep screencast_active set until a subsequent stopScreencast succeeds.
          %{
            state
            | screencast_pending: MapSet.put(state.screencast_pending, tab),
              screencast_active: MapSet.put(state.screencast_active, tab)
          }
      end
    end
  end

  defp after_dialog_closed(state, tab, session) do
    state =
      if MapSet.member?(state.pending_release, session) and
           is_nil(Connection.dialog(state.conn, session)) do
        released =
          try do
            Input.release(state, session)
          catch
            {:browser_error, _} -> :deferred
          end

        if released == :ok,
          do: %{state | pending_release: MapSet.delete(state.pending_release, session)},
          else: state
      else
        state
      end

    viewers = Map.get(state.viewers, tab, MapSet.new())

    cond do
      MapSet.member?(state.screencast_pending, tab) and MapSet.size(viewers) > 0 ->
        start_screencast_or_defer(state, tab, session)

      MapSet.size(viewers) == 0 and MapSet.member?(state.screencast_active, tab) and
          is_nil(Connection.dialog(state.conn, session)) ->
        stopped? =
          try do
            cdp(state, "Page.stopScreencast", %{}, session)
            true
          catch
            {:browser_error, reason} when reason in ["tab_not_found", "target_closed"] -> true
            {:browser_error, _} -> false
          end

        if stopped? do
          Connection.clear_frame(state.conn, session)
          %{state | screencast_active: MapSet.delete(state.screencast_active, tab)}
        else
          state
        end

      true ->
        state
    end
  end

  defp dispatch_input(state, session, %{"inputs" => inputs}) when not is_nil(inputs) do
    unless is_list(inputs) and inputs != [] and length(inputs) <= 32,
      do: fail("invalid_input")

    # Validate the entire batch up front so a later invalid item never leaves earlier ones executed.
    validated = Enum.map(inputs, &Input.validate/1)

    Enum.reduce_while(validated, {:ok, 0}, fn {method, params}, {:ok, count} ->
      case cdp(state, method, params, session) do
        %{"dialog" => true, "sent" => false, "dialog_info" => dialog} ->
          {:halt, {:dialog_open, count, dialog}}

        %{"dialog" => true, "sent" => true, "dialog_info" => dialog} ->
          {:halt, {:triggered_dialog, count + 1, dialog}}

        _ ->
          {:cont, {:ok, count + 1}}
      end
    end)
    |> case do
      {:ok, count} ->
        %{"accepted" => count}

      {:dialog_open, count, dialog} ->
        %{"accepted" => count, "dialog_open" => true, "dialog" => dialog}

      {:triggered_dialog, count, dialog} ->
        %{"accepted" => count, "triggered_dialog" => true, "dialog" => dialog}
    end
  end

  defp dispatch_input(state, session, args) do
    {method, params} = Input.validate(args["input"])

    case cdp(state, method, params, session) do
      %{"dialog" => true, "sent" => false, "dialog_info" => dialog} ->
        %{"accepted" => false, "dialog_open" => true, "dialog" => dialog}

      %{"dialog" => true, "sent" => true, "dialog_info" => dialog} ->
        %{"accepted" => true, "triggered_dialog" => true, "dialog" => dialog}

      _ ->
        %{"accepted" => true}
    end
  end

  # One step of a batch or a single action. Returns the state and receipt extras.
  defp act(state, tab, session, "navigate", args, deadline, _check_popups?) do
    url = Input.text(args["url"], 4096)
    uri = URI.parse(url)

    unless uri.scheme in ["http", "https"] and is_binary(uri.host) and is_nil(uri.userinfo),
      do: fail("invalid_url")

    no_dialog!(state, session)

    # Drop any cached isolated world for the old document before navigating.
    state = drop_world(state, session)

    # A dialog (beforeunload, or one the new document opens) holds the
    # navigation: the receipt reports it.
    state =
      try do
        result = cdp(state, "Page.navigate", %{url: url}, session)
        if result["errorText"], do: fail("navigation_failed")
        # The loader identity prevents a previous document's readyState from
        # completing this navigation before the new document commits.
        wait_until_state(remaining(deadline, state.timeout), state, fn acc ->
          tree = cdp(acc, "Page.getFrameTree", %{}, session)["frameTree"]["frame"]

          if is_nil(result["loaderId"]) or tree["loaderId"] == result["loaderId"] do
            acc = put_in(acc.frames[session], tree["id"])

            case eval_call(acc, session, "document.readyState !== 'loading'") do
              {true, next_state} -> {:halt, next_state}
              {_, next_state} -> {:cont, next_state}
            end
          else
            {:cont, acc}
          end
        end)
      catch
        {:browser_error, "dialog_open"} -> state
      end

    # Refs of the old document are stale, but the counter continues so a new
    # snapshot never reuses a ref the agent may still hold.
    next = if entry = state.refs[tab], do: entry.next, else: 1
    {put_in(state.refs[tab], %{generation: :stale, next: next}), %{}}
  end

  defp act(state, tab, session, "click", args, deadline, check_popups?) do
    target = target_of(args)

    {x, y, state} =
      cond do
        target ->
          no_dialog!(state, session)
          check_stale_ref!(state, tab, session, target)

          {point, state} =
            wait_until_state(remaining(deadline, state.timeout), {state, target}, fn {acc, lookup} ->
              {opts, generation} = ref_context(acc, tab, session)

              case eval_call(acc, session, Page.resolve_click_call(lookup, opts)) do
                {%{"error" => "browser_operation_failed"} = result, acc} ->
                  acc = maybe_keep_refs(acc, tab, generation, result)

                  next_lookup =
                    if is_binary(result["ref"]), do: %{ref: result["ref"]}, else: lookup

                  {:cont, {acc, next_lookup}}

                {%{"error" => reason, "candidates" => _} = result, acc} ->
                  acc = maybe_keep_refs(acc, tab, generation, result)
                  throw({:browser_error, reason, Map.take(result, ["count", "candidates"]), acc})

                {%{"error" => reason} = result, acc} ->
                  _ = maybe_keep_refs(acc, tab, generation, result)
                  fail(reason)

                {%{"x" => x, "y" => y} = result, acc} when is_number(x) and is_number(y) ->
                  acc = maybe_keep_refs(acc, tab, generation, result)
                  {:halt, {{x, y}, acc}}

                _ ->
                  fail("browser_operation_failed")
              end
            end)

          {elem(point, 0), elem(point, 1), state}

        is_number(args["x"]) and is_number(args["y"]) ->
          {Input.number(args["x"], 0, 1280), Input.number(args["y"], 0, 720), state}

        true ->
          fail("invalid_input")
      end

    no_dialog!(state, session)
    Input.click(state, session, x, y)
    if check_popups?, do: popups(state, tab), else: {state, %{}}
  end

  defp act(state, tab, session, "fill", args, _deadline, _check_popups?) do
    text = Input.text(args["text"], 4096)
    target = target_of(args) || fail("invalid_input")
    no_dialog!(state, session)
    check_stale_ref!(state, tab, session, target)
    {opts, generation} = ref_context(state, tab, session)

    {_, state} =
      resolve_action(state, tab, session, generation, Page.resolve_fill_call(target, opts, text))

    if text == "",
      do: Input.press(state, session, "Backspace"),
      else: cdp(state, "Input.insertText", %{text: text}, session)

    {state, %{}}
  end

  defp act(state, tab, session, "press", args, _deadline, check_popups?) do
    key = Input.text(args["key"], 128)

    state =
      case target_of(args) do
        nil ->
          state

        target ->
          no_dialog!(state, session)
          check_stale_ref!(state, tab, session, target)
          {opts, generation} = ref_context(state, tab, session)

          {_, state} =
            resolve_action(state, tab, session, generation, Page.resolve_focus_call(target, opts))

          state
      end

    no_dialog!(state, session)
    Input.press(state, session, key)
    if check_popups?, do: popups(state, tab), else: {state, %{}}
  end

  defp act(state, tab, session, "scroll", args, _deadline, _check_popups?) do
    case target_of(args) do
      nil ->
        y = Input.number(args["y"] || fail("invalid_input"), -4000, 4000)
        x = Input.number(args["x"] || 0, -4000, 4000)
        no_dialog!(state, session)
        {_, state} = eval_call(state, session, Page.scroll_by_call(x, y))
        {state, %{}}

      target ->
        no_dialog!(state, session)
        check_stale_ref!(state, tab, session, target)
        {opts, generation} = ref_context(state, tab, session)

        {_, state} =
          resolve_action(
            state,
            tab,
            session,
            generation,
            Page.resolve_scroll_to_call(target, opts)
          )

        {state, %{}}
    end
  end

  defp act(state, tab, session, "select", args, _deadline, _check_popups?) do
    value = Input.text(args["value"], 1024)
    target = target_of(args) || fail("invalid_input")
    no_dialog!(state, session)
    check_stale_ref!(state, tab, session, target)
    {opts, generation} = ref_context(state, tab, session)

    # A dialog opened by the change handler means the option was selected.
    state =
      try do
        {_, state} =
          resolve_action(
            state,
            tab,
            session,
            generation,
            Page.resolve_select_call(target, opts, value)
          )

        state
      catch
        {:browser_error, "dialog_open"} -> state
      end

    {state, %{}}
  end

  defp act(state, _tab, session, "wait", args, deadline, _check_popups?) do
    timeout = Input.integer(args["timeout_ms"] || 5000, 1, 10_000)
    timeout = min(timeout, remaining(deadline, timeout))
    {condition, negate} = parse_condition(args)

    state =
      poll_state(SystemsClock.monotonic_time(:millisecond) + timeout, state, fn acc ->
        case eval_condition(acc, session, condition, negate) do
          {true, acc} -> {:halt, acc}
          {false, acc} -> {:cont, acc}
        end
      end)

    unless state, do: fail("wait_timeout")
    {state, %{}}
  end

  defp act(state, _tab, session, "extract", args, _deadline, _check_popups?) do
    selector = Input.text(args["selector"], 1024)
    max_items = Input.integer(args["max_items"] || 50, 1, 100)
    max_chars = Input.integer(args["max_chars"] || 4000, 200, 12_000)
    fields = parse_extract_fields(args["fields"])
    label = if is_binary(args["label"]), do: Input.text(args["label"], 64), else: nil
    no_dialog!(state, session)

    opts = %{selector: selector, maxItems: max_items, maxChars: max_chars, fields: fields}

    case eval_call(state, session, Page.extract_call(opts)) do
      {%{"error" => reason}, _state} ->
        fail(reason)

      {%{"items" => items} = result, state} when is_list(items) ->
        entry = %{
          "selector" => selector,
          "items" => items,
          "count" => result["count"] || length(items),
          "truncated" => result["truncated"] == true
        }

        entry = if label, do: Map.put(entry, "label", label), else: entry
        {state, %{"extracted" => [entry]}}

      _ ->
        fail("browser_operation_failed")
    end
  end

  defp batch(state, tab, session, mark, steps, diff?, observe?)
       when is_list(steps) and steps != [] and length(steps) <= @max_steps do
    deadline = deadline(@batch_ms)

    ctx = %{
      tab: tab,
      session: session,
      deadline: deadline,
      state: state,
      completed: 0,
      leaf_count: 0,
      extracted_chars: 0,
      failure: nil,
      extra: %{},
      check_popups?: false
    }

    ctx = run_steps(ctx, steps, 0, nil)

    {state, extra} =
      if ctx.check_popups? and is_nil(Connection.dialog(ctx.state.conn, session)) do
        {state, popup_extra} = popups(ctx.state, tab)
        {state, merge_extra(ctx.extra, popup_extra)}
      else
        {ctx.state, ctx.extra}
      end

    extra = Map.put(extra, "steps_completed", ctx.completed)
    extra = if ctx.failure, do: Map.put(extra, "failed_step", ctx.failure), else: extra
    receipt(state, tab, session, mark, extra, diff?, observe?)
  end

  defp batch(_, _, _, _, _, _, _), do: fail("invalid_input")

  defp run_steps(ctx, steps, depth, parent_index) do
    steps
    |> Enum.with_index()
    |> Enum.reduce_while(ctx, fn {step, idx}, acc ->
      top_index = if depth == 0, do: idx, else: parent_index
      op = if is_map(step), do: step["op"], else: nil

      case run_step(acc, step, op, depth, top_index) do
        {:ok, next} ->
          next = if depth == 0, do: %{next | completed: idx + 1}, else: next
          {:cont, next}

        {:failed, next} ->
          {:halt, next}
      end
    end)
  end

  defp run_step(acc, step, "if_visible", depth, top_index) do
    try do
      if depth >= @max_depth or not is_map(step), do: fail("invalid_input")
      {condition, negate} = parse_condition(step)
      then_steps = validate_branch_steps(Map.get(step, "then"))
      else_steps = validate_branch_steps(Map.get(step, "else"))
      if then_steps == [] and else_steps == [], do: fail("invalid_input")
      {matched, state} = eval_condition(acc.state, acc.session, condition, negate)
      acc = %{acc | state: state}
      chosen = if matched, do: then_steps, else: else_steps

      if chosen == [] do
        {:ok, acc}
      else
        next = run_steps(acc, chosen, depth + 1, top_index)
        if next.failure, do: {:failed, next}, else: {:ok, next}
      end
    catch
      {:browser_error, reason} when reason in @local_failures ->
        {:failed,
         %{acc | failure: %{"index" => top_index, "op" => "if_visible", "error" => reason}}}

      {:browser_error, reason, details} when reason in @local_failures ->
        failed =
          Map.merge(details, %{"index" => top_index, "op" => "if_visible", "error" => reason})

        {:failed, %{acc | failure: failed}}
    end
  end

  defp run_step(acc, step, "repeat_until", depth, top_index) do
    try do
      if depth >= @max_depth or not is_map(step), do: fail("invalid_input")
      max_iters = Input.integer(step["max_iterations"] || 5, 1, 10)
      body = validate_branch_steps(Map.get(step, "steps"))
      if body == [], do: fail("invalid_input")

      until =
        case Map.get(step, "until") do
          nil -> nil
          cond_map -> parse_condition(cond_map)
        end

      run_repeat(acc, body, until, max_iters, 0, depth + 1, top_index)
    catch
      {:browser_error, reason} when reason in @local_failures ->
        {:failed,
         %{acc | failure: %{"index" => top_index, "op" => "repeat_until", "error" => reason}}}

      {:browser_error, reason, details} when reason in @local_failures ->
        failed =
          Map.merge(details, %{"index" => top_index, "op" => "repeat_until", "error" => reason})

        {:failed, %{acc | failure: failed}}
    end
  end

  defp run_step(acc, step, op, _depth, top_index) do
    try do
      unless is_map(step) and op in @batch_leaf_ops, do: fail("invalid_input")
      if acc.leaf_count >= @max_total_steps, do: fail("invalid_input")
      if SystemsClock.monotonic_time(:millisecond) >= acc.deadline, do: fail("wait_timeout")

      {acc, more} =
        if op == "extract" do
          remaining_budget = @max_extracted_chars - acc.extracted_chars

          if remaining_budget < 200 do
            selector = Input.text(step["selector"], 1024)
            entry = %{"selector" => selector, "items" => [], "count" => 0, "truncated" => true}

            entry =
              if is_binary(step["label"]),
                do: Map.put(entry, "label", Input.text(step["label"], 64)),
                else: entry

            {acc, %{"extracted" => [entry]}}
          else
            capped =
              Map.put(
                step,
                "max_chars",
                min(Input.integer(step["max_chars"] || 4000, 200, 12_000), remaining_budget)
              )

            {state, more} =
              act(acc.state, acc.tab, acc.session, "extract", capped, acc.deadline, false)

            added = byte_size(Jason.encode!(more["extracted"]))
            {%{acc | state: state, extracted_chars: acc.extracted_chars + added}, more}
          end
        else
          step_mark =
            if op in ["click", "press", "select"],
              do: mark(acc.state, acc.tab, acc.session),
              else: nil

          {state, more} =
            act(acc.state, acc.tab, acc.session, op, step, acc.deadline, false)

          state =
            if step_mark do
              {starts, _} = Connection.load(state.conn, acc.session, acc.tab)

              if starts != step_mark.starts,
                do: settle(state, acc.tab, acc.session, step_mark),
                else: state
            else
              state
            end

          {%{acc | state: state}, more}
        end

      {:ok,
       %{
         acc
         | leaf_count: acc.leaf_count + 1,
           extra: merge_extra(acc.extra, more),
           check_popups?: acc.check_popups? or op in ["click", "press"]
       }}
    catch
      {:browser_error, reason} when reason in @local_failures ->
        {:failed, %{acc | failure: %{"index" => top_index, "op" => op, "error" => reason}}}

      {:browser_error, reason, details} when reason in @local_failures ->
        failed = Map.merge(details, %{"index" => top_index, "op" => op, "error" => reason})
        {:failed, %{acc | failure: failed}}

      # An ambiguous target carries the state that keeps its candidates' refs.
      {:browser_error, reason, details, state} when reason in @local_failures ->
        failed = Map.merge(details, %{"index" => top_index, "op" => op, "error" => reason})
        {:failed, %{acc | state: state, failure: failed}}
    end
  end

  defp run_repeat(acc, _body, _until, max_iters, iter, _depth, _top_index)
       when iter >= max_iters,
       do: {:ok, acc}

  defp run_repeat(acc, body, until, max_iters, iter, depth, top_index) do
    case eval_repeat_guard(acc, until, iter, top_index) do
      {:stop, acc} ->
        {:ok, acc}

      {:failed, failed_acc} ->
        {:failed, failed_acc}

      {:cont, acc} ->
        next = run_steps(acc, body, depth, top_index)

        if next.failure do
          {:failed, %{next | failure: Map.put_new(next.failure, "iteration", iter)}}
        else
          run_repeat(next, body, until, max_iters, iter + 1, depth, top_index)
        end
    end
  end

  defp eval_repeat_guard(acc, until, iter, top_index) do
    try do
      if SystemsClock.monotonic_time(:millisecond) >= acc.deadline, do: fail("wait_timeout")

      {stop?, state} =
        case until do
          nil -> {false, acc.state}
          {condition, negate} -> eval_condition(acc.state, acc.session, condition, negate)
        end

      acc = %{acc | state: state}
      if stop?, do: {:stop, acc}, else: {:cont, acc}
    catch
      {:browser_error, reason} when reason in @local_failures ->
        {:failed,
         %{
           acc
           | failure: %{
               "index" => top_index,
               "op" => "repeat_until",
               "iteration" => iter,
               "error" => reason
             }
         }}

      {:browser_error, reason, details} when reason in @local_failures ->
        failed =
          Map.merge(details, %{
            "index" => top_index,
            "op" => "repeat_until",
            "iteration" => iter,
            "error" => reason
          })

        {:failed, %{acc | failure: failed}}
    end
  end

  defp validate_branch_steps(nil), do: []

  defp validate_branch_steps(steps) when is_list(steps) and length(steps) <= @max_branch_steps,
    do: steps

  defp validate_branch_steps(_), do: fail("invalid_input")

  defp parse_condition(args) when is_map(args) do
    url = args["url_contains"] && Input.text(args["url_contains"], 4096)

    condition =
      cond do
        is_binary(args["text"]) -> %{text: Input.text(args["text"], 256)}
        is_binary(args["selector"]) -> %{selector: Input.text(args["selector"], 1024)}
        is_binary(url) -> %{}
        true -> fail("invalid_input")
      end

    condition = if is_binary(url), do: Map.put(condition, :urlContains, url), else: condition
    {condition, args["negate"] == true}
  end

  defp parse_condition(_), do: fail("invalid_input")

  defp eval_condition(state, session, condition, negate) do
    no_dialog!(state, session)

    case eval_call(state, session, Page.check_call(condition)) do
      {%{"error" => reason}, _state} ->
        fail(reason)

      {matched, state} when is_boolean(matched) ->
        {if(negate, do: not matched, else: matched), state}

      _ ->
        fail("browser_operation_failed")
    end
  end

  defp parse_extract_fields(nil), do: ["text"]

  defp parse_extract_fields(fields)
       when is_list(fields) and fields != [] and length(fields) <= 3 do
    if Enum.all?(fields, &(&1 in ["text", "href", "value"])),
      do: Enum.uniq(fields),
      else: fail("invalid_input")
  end

  defp parse_extract_fields(_), do: fail("invalid_input")

  defp merge_extra(extra, more) do
    Map.merge(extra, more, fn
      "new_tabs", old, new -> old ++ new
      "extracted", old, new -> old ++ new
      _, _, new -> new
    end)
  end

  # Targets: `ref` or `target` ("e12", "text=Save", "role=button[name=\"Save\"]",
  # "css=.item", or a CSS selector).
  defp target_of(%{"ref" => ref}) when is_binary(ref), do: %{ref: ref_name(ref)}
  defp target_of(%{"target" => target}) when is_binary(target), do: parse_target(target)
  defp target_of(_), do: nil

  defp ref_name(ref) do
    ref = ref |> String.trim() |> String.trim_leading("@") |> String.trim("[") |> String.trim("]")

    cond do
      Regex.match?(~r/^\d{1,9}$/, ref) -> "e" <> ref
      Regex.match?(~r/^e\d{1,9}$/, ref) -> ref
      true -> fail("stale_element")
    end
  end

  defp parse_role_spec(spec) do
    case Regex.run(~r/^([\w-]+)(?:\[name=(?:"([^"]*)"|'([^']*)'|([^\]]*))\])?$/, spec) do
      [_, role] ->
        %{role: role}

      [_, role, name] ->
        %{role: role, name: name}

      [_, role, "", name] ->
        %{role: role, name: name}

      [_, role, "", "", name] ->
        %{role: role, name: String.trim(name)}

      _ ->
        case Regex.run(~r/^([\w-]+):(.+)$/s, spec) do
          [_, role, raw_name] ->
            trimmed = String.trim(raw_name)

            name =
              case Regex.run(~r/^"(.*)"$|^'(.*)'$/s, trimmed) do
                [_, exact] -> exact
                [_, "", exact] -> exact
                _ -> trimmed
              end

            %{role: role, name: name}

          _ ->
            fail("invalid_input")
        end
    end
  end

  defp parse_target(target) do
    target = String.trim(target)
    if target == "" or byte_size(target) > 1024, do: fail("invalid_input")

    cond do
      Regex.match?(~r/^@\d{1,9}$/, target) or Regex.match?(~r/^@?\[?e\d{1,9}\]?$/, target) ->
        %{ref: ref_name(target)}

      String.starts_with?(target, "loc=") ->
        spec = String.trim(String.replace_prefix(target, "loc=", ""))

        cond do
          String.starts_with?(spec, "role:") ->
            parse_role_spec(String.trim(String.replace_prefix(spec, "role:", "")))

          String.starts_with?(spec, "css:") ->
            %{selector: String.replace_prefix(spec, "css:", "")}

          String.starts_with?(spec, "href:") ->
            %{href: String.trim(String.replace_prefix(spec, "href:", ""))}

          String.starts_with?(spec, "text:") ->
            value = String.trim(String.replace_prefix(spec, "text:", ""))

            case Regex.run(~r/^"(.*)"$|^'(.*)'$/s, value) do
              [_, exact] -> %{text: exact, exact: true}
              [_, "", exact] -> %{text: exact, exact: true}
              _ -> %{text: value, exact: false}
            end

          true ->
            fail("invalid_input")
        end

      String.starts_with?(target, "text=") ->
        value = String.trim(String.replace_prefix(target, "text=", ""))

        case Regex.run(~r/^"(.*)"$|^'(.*)'$/s, value) do
          [_, exact] -> %{text: exact, exact: true}
          [_, "", exact] -> %{text: exact, exact: true}
          _ -> %{text: value, exact: false}
        end

      String.starts_with?(target, "role=") ->
        parse_role_spec(String.replace_prefix(target, "role=", ""))

      String.starts_with?(target, "css=") ->
        %{selector: String.replace_prefix(target, "css=", "")}

      true ->
        %{selector: target}
    end
  end

  defp check_stale_ref!(state, tab, session, target) do
    generation = Connection.generation(state.conn, session)
    entry = state.refs[tab]

    if Map.has_key?(target, :ref) and (is_nil(entry) or entry.generation != generation),
      do: fail("stale_element")
  end

  defp ref_context(state, tab, session) do
    generation = Connection.generation(state.conn, session)
    {ref_opts(state.refs[tab], generation), generation}
  end

  defp maybe_keep_refs(state, tab, generation, %{"next" => next}) when is_integer(next) do
    put_in(state.refs[tab], %{generation: generation, next: next})
  end

  defp maybe_keep_refs(state, _tab, _generation, _), do: state

  defp resolve_action(state, tab, session, generation, call) do
    case eval_call(state, session, call) do
      {%{"error" => reason, "candidates" => _} = result, state} ->
        state = maybe_keep_refs(state, tab, generation, result)
        throw({:browser_error, reason, Map.take(result, ["count", "candidates"]), state})

      {%{"error" => reason} = result, state} ->
        _ = maybe_keep_refs(state, tab, generation, result)
        fail(reason)

      {%{"ref" => _} = result, state} ->
        {result, maybe_keep_refs(state, tab, generation, result)}

      _ ->
        fail("browser_operation_failed")
    end
  end

  defp ref_opts(nil, _), do: %{next: 1, reset: true}
  defp ref_opts(%{generation: g, next: next}, g), do: %{next: next, reset: false}
  defp ref_opts(%{next: next}, _), do: %{next: next, reset: true}

  # Tabs the action opened: every page target the driver has not attached yet.
  defp popups(state, _tab) do
    known = state.tabs

    new =
      cdp(state, "Target.getTargets")["targetInfos"]
      |> Enum.filter(&(&1["type"] == "page" and not Map.has_key?(known, &1["targetId"])))
      |> Enum.take(max(0, 32 - map_size(known)))

    state = Enum.reduce(new, state, fn info, acc -> attach(acc, info["targetId"]) end)
    extra = if new == [], do: %{}, else: %{"new_tabs" => Enum.map(new, &tab_info/1)}
    {state, extra}
  end

  defp tab_info(info) do
    %{
      "tab_id" => info["targetId"],
      "url" => String.slice(info["url"], 0, 4096),
      "title" => String.slice(info["title"], 0, 256)
    }
  end

  # The receipt of an action: tab, URL, title and (when observe? is true) a
  # viewport snapshot. A failed observation never fails the action that already happened.
  defp receipt(state, tab, session, mark, extra, diff? \\ false, observe? \\ true) do
    state = settle(state, tab, session, mark)

    {value, state} =
      cond do
        dialog = Connection.dialog(state.conn, session) ->
          {%{"tab_id" => tab, "dialog" => dialog}, state}

        # The old document answers no page command until the new one commits.
        navigating?(state, tab, session) ->
          {%{"tab_id" => tab, "loading" => true}, state}

        not observe? ->
          {%{"tab_id" => tab}, state}

        true ->
          try do
            observe(state, tab, session, %{
              "scope" => "viewport",
              "max_chars" => @receipt_chars,
              "diff" => diff?
            })
          catch
            {:browser_error, reason} -> {%{"tab_id" => tab, "snapshot_error" => reason}, state}
            {:browser_error, reason, _} -> {%{"tab_id" => tab, "snapshot_error" => reason}, state}
          end
      end

    value =
      if Map.has_key?(value, "url"),
        do: value,
        else: Map.put(value, "url", target_url(state, tab))

    {Map.merge(value, extra), state}
  end

  # The document and load count of a tab before an action.
  defp mark(state, tab, session) do
    {starts, _} = Connection.load(state.conn, session, tab)
    %{generation: Connection.generation(state.conn, session), starts: starts}
  end

  # A navigation whose document has not committed yet.
  defp navigating?(state, tab, session),
    do: match?({_, :navigating}, Connection.load(state.conn, session, tab))

  # An action that started a navigation waits for the new document before
  # observing it: until the load ends (or is cancelled) or the new document
  # is parsed. A click's navigation starts loading before the browser
  # acknowledges the click. A page command would block while a JavaScript
  # dialog is open.
  defp settle(state, tab, session, mark) do
    try do
      poll_state(
        SystemsClock.monotonic_time(:millisecond) + min(state.timeout, 5000),
        state,
        fn acc ->
          {starts, phase} = Connection.load(acc.conn, session, tab)

          cond do
            Connection.dialog(acc.conn, session) ->
              {:halt, acc}

            starts == mark.starts or phase == :idle ->
              {:halt, acc}

            phase == :navigating ->
              {:cont, acc}

            true ->
              case eval_call(acc, session, "document.readyState !== 'loading'") do
                {true, acc} -> {:halt, acc}
                {_, acc} -> {:cont, acc}
              end
          end
        end
      ) || state
    catch
      {:browser_error, _} -> state
    end
  end

  # The browser answers for a tab even while a dialog blocks its page.
  defp target_url(state, tab) do
    String.slice(
      cdp(state, "Target.getTargetInfo", %{targetId: tab})["targetInfo"]["url"],
      0,
      4096
    )
  catch
    {:browser_error, _} -> ""
  end

  defp observe(state, tab, session, args) do
    no_dialog!(state, session)

    scope =
      case args["scope"] do
        nil -> "viewport"
        scope when scope in ["viewport", "full", "subtree"] -> scope
        _ -> fail("invalid_input")
      end

    max_chars = Input.integer(args["max_chars"] || @snapshot_chars, 500, @max_snapshot_chars)
    generation = Connection.generation(state.conn, session)
    entry = state.refs[tab]

    opts =
      ref_opts(entry, generation)
      |> Map.merge(%{
        scope: scope,
        maxChars: max_chars,
        interactiveOnly: args["interactive_only"] == true
      })

    opts =
      if scope == "subtree" do
        if is_nil(entry) or entry.generation != generation, do: fail("stale_element")
        Map.put(opts, :root, ref_name(args["ref"] || args["target"] || fail("invalid_input")))
      else
        opts
      end

    case eval_call(state, session, Page.snapshot_call(opts)) do
      {%{"error" => reason}, _state} ->
        fail(reason)

      {%{"text" => text, "next" => next} = result, state} ->
        state = put_in(state.refs[tab], %{generation: generation, next: next})
        lines = if text == "", do: [], else: String.split(text, "\n")
        truncated = result["truncated"] == true
        cache_key = {generation, scope, opts.interactiveOnly, Map.get(opts, :root)}
        prev = Map.get(state.snapshots, tab)

        state =
          put_in(state.snapshots[tab], %{
            key: cache_key,
            lines: lines,
            truncated: truncated,
            max_chars: max_chars
          })

        value = %{
          "tab_id" => tab,
          "url" => result["url"],
          "title" => result["title"],
          "scope" => scope,
          "snapshot" => text,
          "truncated" => truncated
        }

        value =
          if args["diff"] == true do
            apply_snapshot_diff(value, prev, cache_key, lines, text, truncated, max_chars)
          else
            value
          end

        value =
          if scope == "viewport" and result["pageHeight"] > result["viewportHeight"],
            do:
              Map.put(value, "scroll", %{
                "y" => result["scrollY"],
                "viewport_height" => result["viewportHeight"],
                "page_height" => result["pageHeight"]
              }),
            else: value

        {value, state}

      _ ->
        fail("browser_operation_failed")
    end
  end

  defp apply_snapshot_diff(
         value,
         %{key: key, lines: prev_lines, truncated: prev_trunc},
         key,
         curr_lines,
         full_text,
         curr_trunc,
         _curr_max
       )
       when not prev_trunc and not curr_trunc do
    cond do
      prev_lines == curr_lines ->
        Map.merge(value, %{"snapshot" => "(unchanged)", "diff" => true, "unchanged" => true})

      length(prev_lines) + length(curr_lines) > 800 ->
        Map.put(value, "diff", false)

      true ->
        diff_text = format_myers_diff(List.myers_difference(prev_lines, curr_lines))

        if byte_size(diff_text) < trunc(byte_size(full_text) * 0.75) do
          Map.merge(value, %{"snapshot" => diff_text, "diff" => true, "unchanged" => false})
        else
          Map.put(value, "diff", false)
        end
    end
  end

  defp apply_snapshot_diff(value, _prev, _key, _curr_lines, _full_text, _trunc, _max),
    do: Map.put(value, "diff", false)

  defp format_myers_diff(hunks) do
    hunks
    |> Enum.flat_map(fn
      {:eq, eq_lines} -> ["  ... (#{length(eq_lines)} unchanged)"]
      {:del, del_lines} -> Enum.map(del_lines, &("- " <> &1))
      {:ins, ins_lines} -> Enum.map(ins_lines, &("+ " <> &1))
    end)
    |> Enum.join("\n")
  end

  defp no_dialog!(state, session) do
    if dialog = Connection.dialog(state.conn, session),
      do: fail("dialog_open", %{"dialog" => dialog})
  end

  def cdp(state, method, params \\ %{}, session \\ nil) do
    case Connection.command(state.conn, method, params, session, state.timeout) do
      # A dialog opened while the page ran the command. Input reached the page.
      {:ok, %{"dialog" => true} = value} ->
        if String.starts_with?(method, "Input."), do: value, else: fail("dialog_open")

      {:ok, value} ->
        value

      {:error, :stale_context} ->
        fail("browser_operation_failed")

      {:error, reason} ->
        fail(reason)
    end
  end

  defp attach(state, tab) do
    if state.tabs[tab] do
      state
    else
      session = cdp(state, "Target.attachToTarget", %{targetId: tab, flatten: true})["sessionId"]
      cdp(state, "Page.enable", %{}, session)
      cdp(state, "Runtime.enable", %{}, session)

      cdp(
        state,
        "Emulation.setDeviceMetricsOverride",
        %{width: 1280, height: 720, deviceScaleFactor: 1, mobile: false},
        session
      )

      %{state | tabs: Map.put(state.tabs, tab, session)}
    end
  end

  defp drop_world(state, session),
    do: %{state | worlds: Map.delete(state.worlds, session)}

  defp eval_call(state, session, call) do
    generation = Connection.generation(state.conn, session)

    case Map.get(state.worlds, session) do
      %{generation: ^generation, context_id: context_id} ->
        guarded = "(typeof __salix === 'object' ? (#{call}) : {__need_script: true})"

        case eval_in_context(state, session, context_id, guarded) do
          {:ok, %{"__need_script" => true}} ->
            eval_fresh(state, session, call, true)

          {:ok, value} ->
            {value, state}

          :retry ->
            eval_fresh(state, session, call, true)
        end

      _ ->
        eval_fresh(state, session, call, false)
    end
  end

  defp eval_fresh(state, session, call, refresh_frame?) do
    generation = Connection.generation(state.conn, session)

    {frame_id, state} =
      case {refresh_frame?, Map.get(state.frames, session)} do
        {false, id} when is_binary(id) ->
          {id, state}

        _ ->
          id = cdp(state, "Page.getFrameTree", %{}, session)["frameTree"]["frame"]["id"]
          {id, put_in(state.frames[session], id)}
      end

    case Connection.command(
           state.conn,
           "Page.createIsolatedWorld",
           %{frameId: frame_id, worldName: "salix-browser"},
           session,
           state.timeout
         ) do
      {:ok, %{"dialog" => true}} ->
        fail("dialog_open")

      {:ok, %{"executionContextId" => context_id}} ->
        params = %{
          expression: Page.expression(call),
          contextId: context_id,
          returnByValue: true,
          awaitPromise: true
        }

        val = value(cdp(state, "Runtime.evaluate", params, session))
        state = put_in(state.worlds[session], %{generation: generation, context_id: context_id})
        {val, state}

      {:error, "browser_operation_failed"} when not refresh_frame? ->
        eval_fresh(%{state | frames: Map.delete(state.frames, session)}, session, call, true)

      {:error, :stale_context} ->
        fail("browser_operation_failed")

      {:error, reason} ->
        fail(reason)
    end
  end

  defp eval_in_context(state, session, context_id, expression) do
    params = %{
      expression: expression,
      contextId: context_id,
      returnByValue: true,
      awaitPromise: true
    }

    case Connection.command(state.conn, "Runtime.evaluate", params, session, state.timeout) do
      {:ok, %{"dialog" => true}} -> fail("dialog_open")
      {:ok, %{"exceptionDetails" => _}} -> fail("browser_operation_failed")
      {:ok, %{"result" => result}} -> {:ok, result["value"]}
      {:error, "dialog_open"} -> fail("dialog_open")
      {:error, :stale_context} -> :retry
      {:error, reason} -> fail(reason)
    end
  end

  defp value(%{"exceptionDetails" => _}), do: fail("browser_operation_failed")
  defp value(%{"result" => result}), do: result["value"]

  defp deadline(ms), do: SystemsClock.monotonic_time(:millisecond) + ms

  defp remaining(deadline, cap),
    do: max(1, min(cap, deadline - SystemsClock.monotonic_time(:millisecond)))

  defp wait_until(timeout, fun) do
    poll(SystemsClock.monotonic_time(:millisecond) + timeout, fun) ||
      fail("browser_operation_failed")
  end

  defp wait_until_state(timeout, acc, fun) do
    poll_state(SystemsClock.monotonic_time(:millisecond) + timeout, acc, fun) ||
      fail("browser_operation_failed")
  end

  defp poll_state(deadline, acc, fun, step \\ 0) do
    case fun.(acc) do
      {:halt, result} ->
        result

      {:cont, next_acc} ->
        if SystemsClock.monotonic_time(:millisecond) < deadline do
          SystemsClock.sleep(poll_delay_ms(step))
          poll_state(deadline, next_acc, fun, step + 1)
        else
          nil
        end
    end
  end

  # Polls until `fun` returns a truthy value or the deadline passes (then nil).
  defp poll(deadline, fun, step \\ 0) do
    if value = fun.() do
      value
    else
      if SystemsClock.monotonic_time(:millisecond) >= deadline do
        nil
      else
        SystemsClock.sleep(poll_delay_ms(step))
        poll(deadline, fun, step + 1)
      end
    end
  end

  defp poll_delay_ms(0), do: 20
  defp poll_delay_ms(1), do: 50
  defp poll_delay_ms(_), do: 100

  defp resolve_asc_tab_session(state, args) do
    alias SalixAgent.AppStoreConnect.BrowserScript
    {tabs_result, state} = execute(state, "tabs", %{})
    tabs = tabs_result["tabs"] || []

    target_tab =
      case args["tab_id"] do
        id when is_binary(id) and id != "" ->
          Enum.find(tabs, &(&1["tab_id"] == id)) || fail("tab_not_found")

        _ ->
          Enum.find(tabs, &BrowserScript.asc_tab?/1) || fail("not_on_app_store_connect")
      end

    unless BrowserScript.asc_tab?(target_tab), do: fail("not_on_app_store_connect")
    session = state.tabs[target_tab["tab_id"]] || fail("tab_not_found")
    {session, state}
  end

  defp fail(reason), do: throw({:browser_error, reason})
  defp fail(reason, details) when details == %{}, do: throw({:browser_error, reason})
  defp fail(reason, details), do: throw({:browser_error, reason, details})
end
