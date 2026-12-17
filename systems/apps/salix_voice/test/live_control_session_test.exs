defmodule SalixVoice.LiveControl.SessionTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixVoice"]

  alias SalixVoice.LiveControl.{Protocol, Session, Supervisor}
  alias SystemsRuntime.{Atomics, Proc}

  @frame %{
    "frame_seq" => 11,
    "capture_ts_ms" => 100,
    "geom_gen" => 7,
    "active_window" => %{"window_id" => 42},
    "crop_origin_pt" => %{"x" => -120, "y" => 80},
    "crop_size_pt" => %{"width" => 1600, "height" => 900},
    "image_width" => 1280,
    "image_height" => 720,
    "secure_input" => false,
    "jpeg_base64" => "ZnJhbWU="
  }
  @click %{"type" => "click", "x" => 500, "y" => 250}
  @terminal_click Map.merge(@click, %{"done" => true, "say" => "Clicked"})
  @handoff %{"type" => "handoff", "reason" => "complex", "summary" => "Review"}
  @done %{"type" => "done", "say" => "Finished"}
  @posted %{"outcome" => "posted", "post_action_ts_ms" => 99}

  defmodule FakeDevicePort do
    require SystemsRuntime.Proc
    @behaviour SalixVoice.LiveControl.DevicePort
    @impl true
    def open(s, opts) do
      if s[:standing_memory] not in [nil, []], do: Proc.send(s.test, :preference_leak)
      Proc.send(s.test, {:open, opts})
      {:ok, s}
    end

    @impl true
    def frame_req(s, opts) do
      if s[:latency], do: SystemsClock.sleep(7)
      Proc.send(s.test, {:frame, opts})

      n = Atomics.add_get(s.index, 3, 1)

      result =
        cond do
          is_list(s[:frames]) -> Enum.at(s.frames, n - 1, s.frame)
          n == 1 -> Map.get(s, :prefetch, s.frame)
          true -> s.frame
        end

      case result do
        :hold ->
          Proc.send(s.test, {:holding_frame, Proc.self()})

          SystemsRuntime.Proc.receive do
            {:release_frame, frame} -> frame
          end

        :raise ->
          raise "no frame"

        {:ok, frame} when is_map_key(opts, :min_frame_seq) ->
          {:ok, Map.put(frame, "frame_seq", opts.min_frame_seq)}

        frame ->
          frame
      end
    end

    @impl true
    def act(s, payload) do
      if s[:latency], do: SystemsClock.sleep(13)
      Proc.send(s.test, {:act, payload})

      case Enum.at(s.receipts, Atomics.add_get(s.index, 2, 1) - 1) do
        :hold ->
          Proc.send(s.test, {:holding, Proc.self()})

          SystemsRuntime.Proc.receive do
            {:release, receipt} -> {:ok, Map.put(receipt, "action_id", payload.action_id)}
          end

        :lost ->
          {:error, :disconnected}

        {:error, _} = error ->
          error

        r ->
          {:ok, Map.put(r, "action_id", payload.action_id)}
      end
    end

    @impl true
    def heartbeat(s) do
      Proc.send(s.test, :beat)
      if s[:heartbeat] == :hold, do: SystemsClock.sleep(5000)
      s[:heartbeat] || :ok
    end

    @impl true
    def close(s) do
      Atomics.add_get(s.index, 4, 1)
      Proc.send(s.test, :closed)
      Map.get(s, :close_result, :ok)
    end
  end

  defmodule FakeHandoffPort do
    @behaviour SalixVoice.LiveControl.HandoffPort
    require SystemsRuntime.Proc

    @impl true
    def delegate(%{target: nil, worker: nil, timer: nil} = s, req) do
      if s[:standing_memory] not in [nil, []], do: Proc.send(s.test, :preference_leak)
      Proc.send(s.test, {:delegate, Proc.self(), Atomics.get(s.index, 4), req})

      case s[:reply] do
        :hold ->
          SystemsRuntime.Proc.receive do
            :accept -> {:ok, :queued}
          end

        :raise ->
          raise "unavailable"

        nil ->
          :ok

        result ->
          result
      end
    end
  end

  defmodule FakeModelAdapter do
    @behaviour SalixVoice.LiveControl.ModelAdapter
    require SystemsRuntime.Proc
    @impl true
    def model_id(_), do: "fake"
    @impl true
    def coord_space(_), do: :normalized_1000
    @impl true
    def next_action(s, text, %{"jpeg_base64" => _} = f, history) do
      if Map.has_key?(s, :typed_inputs), do: raise("input values reached model")
      action = Enum.at(s.actions, Atomics.add_get(s.index, 1, 1) - 1)

      if s[:trace_ax] do
        Proc.send(s.test, {:ax, s[:ax_state], s.stuck, List.last(history)})
        Proc.send(s.test, {:hints, f["device_context"], f["ax_controls"], f["ax"]})
      end

      Proc.send(s.test, {:model, Proc.self(), text, history})

      if action == :block,
        do: block(s.test),
        else: {:ok, action, s[:meta] || %{ttft_ms: 2, elapsed_ms: 5}}
    end

    defp block(test) do
      SystemsRuntime.Proc.receive do
        {:watch, ref} ->
          Proc.send(test, {:watching, ref})
          block(test)

        {:return, action} ->
          {:ok, action, %{model_ms: 17}}

        :resume ->
          {:error, :cancelled}
      end
    end
  end

  defp start(opts) do
    config = %{
      test: Proc.self(),
      owner: Proc.self(),
      crop: "active_window",
      device: FakeDevicePort,
      model: FakeModelAdapter,
      actions: [@click, @done],
      receipts: [@posted],
      frame: {:ok, @frame},
      handoff: FakeHandoffPort,
      index: Atomics.new(4, [])
    }

    {:ok, pid} = Supervisor.start(Map.merge(config, opts))
    settle_receive({:open, %{watchdog_ms: 5000, max_width: 1280} = open})
    if opts[:trace_ax], do: assert(open[:ax_mode] == Map.get(opts, :ax_mode, "delta"))
    pid
  end

  defp run_command(opts) do
    pid = start(opts)
    settle_receive({:event, ^pid, %{type: "session.started"}})
    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.command(pid, "first", "Open")
    pid
  end

  defp stop(pid) do
    Session.stop(pid)
    settle_receive(:closed)
    settle_receive({:event, ^pid, %{state: "stopped"}})
  end

  test "preferences stay out of device context, history, logs and handoff" do
    note = "private-preference"
    typed = %{"type" => "type", "text" => note}
    handoff = %{@handoff | "summary" => note, "reason" => note}

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        pid = start(%{standing_memory: [note], actions: [typed, handoff]})
        settle_receive({:event, ^pid, %{type: "session.started"} = started})
        Session.prefetch(pid, "Open")
        settle_receive({:model, _, "Open", []})
        Session.command(pid, "cmd", "Open")
        settle_receive({:event, ^pid, %{type: "step", speculated: true} = step})
        settle_receive({:model, _, "Open", history})
        settle_receive({:delegate, _, 1, req})
        settle_receive({:event, ^pid, %{type: "handoff"} = event})
        assert req.reason == "complex"
        assert req.summary == "Handed off to Worker"
        refute inspect({started, step, history, req, event}, limit: :infinity) =~ note
        refute_received :preference_leak
      end)

    assert log =~ "live_control.step"
    refute log =~ note
  end

  test "device actions accept a completion flag and optional confirmation" do
    click = %{"type" => "click", "x" => 10, "y" => 20}
    terminal = Map.merge(click, %{"done" => true, "say" => "Clicked"})
    assert {:ok, ^terminal} = Protocol.action(Jason.encode!(terminal))

    actions = [
      click,
      %{click | "type" => "double_click"},
      %{click | "type" => "right_click"},
      Map.merge(click, %{"type" => "drag", "x2" => 30, "y2" => 40}),
      Map.merge(click, %{"type" => "scroll", "dx" => 0, "dy" => 2}),
      %{"type" => "type", "text" => "hello", "submit" => true},
      %{"type" => "key", "key" => "cmd+k"},
      %{"type" => "open_app", "name" => "Notes"},
      %{"type" => "open_url", "url" => "https://example.com"}
    ]

    for a <- actions,
        fields <- [%{"done" => true}, %{"done" => false}, %{"done" => true, "say" => "Done"}] do
      expected = Map.merge(a, fields)
      assert {:ok, ^expected} = Protocol.action(Jason.encode!(expected))
    end

    for fields <- [
          %{"done" => "yes"},
          %{"say" => "Clicked"},
          %{"done" => false, "say" => "Clicked"},
          %{"done" => true, "say" => " "},
          %{"done" => true, "say" => String.duplicate("é", 2049)}
        ] do
      assert {:error, :invalid_action} = Protocol.action(Jason.encode!(Map.merge(click, fields)))
    end

    zoom = %{"type" => "zoom", "x" => 0, "y" => 0, "x2" => 1, "y2" => 1}

    for a <- [%{"type" => "wait", "ms" => 10}, zoom, @handoff],
        field <- [%{"done" => true}, %{"say" => "Done"}] do
      assert {:error, :invalid_action} = Protocol.action(Jason.encode!(Map.merge(a, field)))
    end

    assert {:error, :invalid_action} =
             Protocol.action(Jason.encode!(Map.put(@done, "done", true)))
  end

  test "a posted terminal click finishes in one model call and one frame" do
    for {action, say} <- [
          {@terminal_click, "Clicked"},
          {Map.delete(@terminal_click, "say"), "Done"}
        ] do
      pid = run_command(%{actions: [action]})
      settle_receive({:frame, _})
      settle_receive({:model, _, "Open", []})
      settle_receive({:act, payload})
      device_action = %{"type" => "click", "x" => 680.0, "y" => 305.0}
      assert payload.action == device_action
      refute Map.has_key?(payload, :return_frame_after_ms)

      settle_receive(
        {:event, ^pid, %{type: "step", action: ^device_action, receipt: %{"outcome" => "posted"}}}
      )

      settle_receive({:event, ^pid, %{type: "say", command_id: "first", text: ^say}})
      settle_receive({:event, ^pid, %{type: "done", command_id: "first", steps: 1, say: ^say}})
      stop(pid)
      refute_received {:model, _, _, _}
      refute_received {:frame, _}
    end
  end

  test "a posted click fences the next frame and shares only action summaries" do
    pid = run_command(%{})
    settle_receive({:frame, %{crop: "active_window"}})
    settle_receive({:model, _, "Open", []})

    settle_receive(
      {:act,
       %{
         return_frame_after_ms: 80,
         expected_frame_seq: 11,
         expected_geom_gen: 7,
         anchor_window_id: 42,
         action_id: id,
         action: %{"x" => 680.0, "y" => 305.0}
       }}
    )

    settle_receive({:event, ^pid, %{type: "step", action_id: ^id, ttft_ms: 2}})
    settle_receive({:frame, %{min_frame_seq: 12, min_capture_ts_ms: 99}})
    settle_receive({:model, _, "Open", history})
    assert history == [%{action: "click", outcome: "posted", at: [500, 250]}]
    settle_receive({:event, ^pid, %{type: "done", steps: 1, command_id: "first"}})
    stop(pid)
  end

  test "step timings separate cached frames, observations and device round trips" do
    receipt = Map.put(@posted, "next_frame", Map.put(@frame, "frame_seq", 12))
    wait = %{"type" => "wait", "ms" => 20}
    meta = %{model: "gpt-6.1-terra", fallback: true, model_ms: 9, elapsed_ms: 12, ttft_ms: 3}

    pid =
      run_command(%{
        actions: [@click, wait, @click, @done],
        receipts: [receipt, @posted],
        latency: true,
        meta: meta
      })

    settle_receive({:event, ^pid, %{type: "step", step: 1} = first})

    assert %{
             frame_source: "prefetch",
             queue_ms: 7,
             observe_ms: 7,
             elapsed_ms: 20,
             act_ms: 13,
             model: "gpt-6.1-terra",
             coord_space: :normalized_1000,
             fallback: true,
             model_ms: 9,
             ttft_ms: 3
           } = first

    settle_receive(
      {:event, ^pid,
       %{
         type: "step",
         step: 2,
         frame_source: "piggyback",
         observe_ms: 0,
         act_ms: nil,
         elapsed_ms: 20
       }}
    )

    settle_receive(
      {:event, ^pid,
       %{type: "step", step: 3, frame_source: "fetch", observe_ms: 7, act_ms: 13, elapsed_ms: 20}}
    )

    settle_receive({:event, ^pid, %{type: "done", steps: 3}})
    stop(pid)
    refute_received {:event, ^pid, %{type: "step"}}
  end

  test "logs only bounded step fields, including local, terminal and failed steps" do
    typed = %{"type" => "type", "text" => "private-input"}
    url = %{"type" => "open_url", "url" => "https://example.com"}
    zoom = %{"type" => "zoom", "x" => 0, "y" => 0, "x2" => 500, "y2" => 500}
    wait = %{"type" => "wait", "ms" => 10}
    handoff = %{"type" => "handoff", "reason" => "private-reason", "summary" => "private-summary"}
    posted = Map.merge(@posted, %{"elapsed_ms" => 4, "reason" => "private-receipt"})

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        pid = start(%{actions: [typed, url, zoom, wait, @done], receipts: [posted, @posted]})
        Session.prefetch(pid, "private-command!")
        settle_receive({:model, _, _, []})
        Session.command(pid, "cmd", " private-command! ")

        settle_receive(
          {:event, ^pid,
           %{
             type: "step",
             action: action,
             model: "fake",
             model_ms: 5,
             fallback: false,
             receipt: %{"reason" => "private-receipt"}
           }}
        )

        assert action == %{"type" => "type"}
        settle_receive({:event, ^pid, %{type: "done"}})
        stop(pid)
        pid = run_command(%{actions: [handoff]})
        settle_receive({:event, ^pid, %{type: "handoff"}})
        settle_receive(:closed)
        settle()
        refute_received {:event, ^pid, %{state: "stopped"}}

        pid = run_command(%{frame: {:error, "private-error"}})
        settle_receive({:event, ^pid, %{code: "step_failed"}})
        stop(pid)
        start(%{prefetch: {:error, :lease_lost}})
        settle_receive(:closed)
      end)

    assert length(Regex.scan(~r/live_control\.step /, log)) == 6
    for type <- ~w(type open_url zoom wait done handoff), do: assert(log =~ "action=#{type} ")
    assert log =~ "queue_ms=0"
    assert log =~ "speculated=true"
    assert log =~ "speculated=false"
    assert log =~ "mac_act_ms=4"
    assert log =~ "frame_source=fetch"
    assert length(Regex.scan(~r/live_control\.error /, log)) == 2
    assert log =~ "code=step_failed"
    assert log =~ "code=lease_lost"
    refute log =~ ~r/private-|Finished|example\.com|ZnJhbWU=/
  end

  defp warm(actions, draft) do
    # End the loop after one device call to count first-step model requests precisely.
    pid = start(%{actions: actions, receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]})
    settle_receive({:event, ^pid, %{type: "session.started"}})
    settle_receive({:event, ^pid, %{state: "idle"}})
    settle_receive({:frame, _})
    settle_after(100)
    Session.prefetch(pid, draft)
    pid
  end

  test "a draft upgrades startup capture, deduplicates and stays read-only until confirmation" do
    pid = warm([@terminal_click], "ÉDIT   Notes")
    settle_receive({:model, _, "ÉDIT   Notes", []})
    Session.prefetch(pid, "édit notes!")
    settle_after(100)
    refute_received {:frame, _}
    refute_received {:act, _}
    refute_received {:event, ^pid, _}

    Session.command(pid, "c", "  … Édit\tNotes？！ ")
    settle_receive({:act, %{action: %{"x" => 680.0, "y" => 305.0}}})

    settle_receive(
      {:event, ^pid,
       %{
         type: "step",
         command_id: "c",
         speculated: true,
         frame_source: "prefetch",
         observe_ms: 0,
         model_ms: 5
       }}
    )

    stop(pid)
    refute_received {:model, _, _, _}
    refute_received {:frame, _}
    refute_received {:act, _}
  end

  test "only an exact command can reuse text from a draft" do
    typed = %{"type" => "type", "text" => "ABC!", "done" => true}

    for {text, draft} <- [{"Type abc!", typed}, {"Type ABC", :block}] do
      pid = warm([draft, @click], "Type ABC!")
      settle_receive({:model, worker, _, []})
      Session.command(pid, "c", text)
      settle_receive({:event, ^pid, %{state: "observing"}})
      if draft == :block, do: Proc.send(worker, {:return, typed})
      settle_receive({:act, %{action: action}})
      assert action["type"] == "click"
      assert_received {:model, _, ^text, []}
      settle_receive({:event, ^pid, %{type: "step", speculated: false, frame_source: "prefetch"}})
      stop(pid)
      refute_received {:frame, _}
    end
  end

  test "the frame deadline interrupts a joined prediction without waiting for its return" do
    pid = warm([:block, @click], "Open")
    settle_receive({:model, model, _, []})
    Session.command(pid, "c", "Open")
    settle_receive({:event, ^pid, %{state: "observing"}})
    settle_after(2900)
    refute Proc.alive?(model)
    assert_received {:frame, _}
    assert_received {:event, ^pid, %{type: "step", speculated: false, frame_source: "fetch"}}
    stop(pid)
  end

  test "a late successful prediction cannot act on the expired frame" do
    pid = warm([:block, @click], "Open")
    settle_receive({:model, model, _, []})
    Session.command(pid, "c", "Open")
    settle_receive({:event, ^pid, %{state: "observing"}})
    settle_after(3001)
    Proc.send(model, {:return, %{"type" => "type", "text" => "stale"}})
    settle_receive({:act, %{action: action}})
    assert action["type"] == "click"
    assert_received {:frame, _}
    stop(pid)
  end

  test "a fresh inference on a hot frame must also finish before expiry" do
    pid = warm([:block, @click], nil)
    Session.command(pid, "c", "Open")
    settle_receive({:model, model, _, []})
    settle_after(3001)
    Proc.send(model, {:return, %{"type" => "type", "text" => "stale"}})
    settle_receive({:act, %{action: action}})
    assert action["type"] == "click"
    assert_received {:frame, _}
    stop(pid)
  end

  test "idle cancellation drops the draft and its frame" do
    pid = warm([:block, @done], "Open")
    settle_receive({:model, model, _, []})
    Session.cancel_command(pid)
    settle()
    refute Proc.alive?(model)
    Session.command(pid, "c", "Open")
    settle_receive({:frame, _})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "confirmation joins in-flight inference and keeps the full model duration" do
    pid = warm([:block], "Open")
    settle_receive({:model, model, _, []})
    Session.command(pid, "c", "OPEN！")
    settle_receive({:event, ^pid, %{state: "observing"}})
    refute_received {:act, _}
    Proc.send(model, {:return, @click})
    settle_receive({:act, _})
    settle_receive({:event, ^pid, %{type: "step", speculated: true, model_ms: 17, observe_ms: 0}})
    stop(pid)
    refute_received {:model, _, _, _}
  end

  test "a correction drops either a ready action or a stalled request and keeps the frame" do
    for first <- [@click, :block] do
      pid = warm([first, @done], "Click")
      settle_receive({:model, model, _, []})
      ref = if first == :block, do: watch_worker(model)
      Session.command(pid, "c", "Wait")
      if ref, do: settle_receive({:DOWN, ^ref, :process, ^model, :killed})
      settle_receive({:model, _, "Wait", []})
      settle_receive({:event, ^pid, %{type: "done"}})
      stop(pid)
      refute_received {:act, _}
      refute_received {:frame, _}
    end
  end

  test "failed or mismatched predictions use normal first-step timing without another capture" do
    for text <- ["Open", "Different"] do
      pid = warm([:block, @click], "Open")
      settle_receive({:model, model, _, []})
      Session.command(pid, "c", text)
      settle_receive({:event, ^pid, %{state: "observing"}})
      if text == "Open", do: Proc.send(model, :resume)
      settle_receive({:model, _, ^text, []})
      settle_receive({:event, ^pid, %{type: "step", speculated: false, observe_ms: 0}})
      stop(pid)
      refute_received {:frame, _}
    end
  end

  test "a speculative process exit cannot take down a confirmed command" do
    pid = warm([:block, @done], "Open")
    settle_receive({:model, model, _, []})
    Session.command(pid, "c", "Open")
    settle_receive({:event, ^pid, %{state: "observing"}})
    Proc.exit(model, :kill)
    settle_receive({:model, _, "Open", []})
    settle_receive({:event, ^pid, %{type: "done", command_id: "c"}})
    stop(pid)
    refute_received {:frame, _}
    refute_received {:act, _}
  end

  test "a new draft within 500 ms replaces stale work and expires with its frame" do
    pid = warm([:block, :block, @done], "First")

    for next <- ["Second", nil] do
      settle_receive({:model, model, _, []})
      ref = watch_worker(model)
      if next, do: Session.prefetch(pid, next), else: settle_after(3000)
      settle_receive({:DOWN, ^ref, :process, ^model, :killed})
    end

    Session.command(pid, "c", "Second")
    settle_receive({:frame, _})
    settle_receive({:model, _, "Second", []})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "cancel stops a joined model, preserves the lease and accepts the next command" do
    pid = warm([:block, @done], "Open")
    settle_receive({:model, model, _, []})
    ref = watch_worker(model)
    Session.command(pid, "c", "Open")
    settle_receive({:event, ^pid, %{state: "observing"}})
    Session.cancel_command(pid)
    settle_receive({:DOWN, ^ref, :process, ^model, :killed})
    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.cancel_command(pid)
    Session.prefetch(pid, " …  ！？")
    settle_receive({:frame, _})
    settle_after(2500)
    assert_received :beat
    refute_received {:event, ^pid, _}
    refute_received {:model, _, _, _}
    refute_received :closed
    Session.command(pid, "next", "Next")
    settle_receive({:event, ^pid, %{type: "done", command_id: "next"}})
    stop(pid)
    refute_received {:act, _}
  end

  test "a fresh prefetch and a causal receipt avoid both extra frame requests" do
    frame =
      Map.merge(@frame, %{
        "capture_ts_ms" => 100,
        "frame_seq" => 12
      })

    pid = start(%{receipts: [Map.put(@posted, "next_frame", frame)]})
    settle_receive({:frame, _})
    Session.command(pid, "cmd", "Open")
    settle_receive({:act, %{return_frame_after_ms: 80}})
    settle_receive({:event, ^pid, %{type: "step", receipt: receipt}})
    refute Map.has_key?(receipt, "next_frame")
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
    refute_received {:frame, _}
  end

  test "a transient, unsafe or invalid prefetch cannot poison the first command" do
    for initial <- [
          :raise,
          {:error, :capture_failed},
          {:error, "secure_input"},
          {:ok, Map.put(@frame, "secure_input", true)},
          {:ok, Map.delete(@frame, "image_width")}
        ] do
      pid = start(%{prefetch: initial, actions: [@done]})
      settle_receive({:frame, _})
      settle_after(10)
      refute_received {:event, ^pid, %{type: "error"}}
      Session.command(pid, "cmd", "Open")
      settle_receive({:frame, _})
      settle_receive({:event, ^pid, %{type: "done"}})
      stop(pid)
      refute_received {:event, ^pid, %{type: "error"}}
    end
  end

  test "loss of control during prefetch closes without waiting for a command" do
    for initial <- [
          {:error, :lease_lost},
          {:error, "user_takeover"},
          {:ok, Map.put(@frame, "user_takeover", true)}
        ] do
      pid = start(%{prefetch: initial})
      settle_receive({:frame, _})

      if initial == {:error, :lease_lost} do
        settle_receive({:event, ^pid, %{code: "lease_lost"}})
      else
        settle_receive({:event, ^pid, %{state: "paused_user_takeover"}})
      end

      settle_receive(:closed)
      settle_receive({:event, ^pid, %{state: "stopped"}})
      refute_received {:frame, _}
      refute_received {:model, _, _, _}
    end
  end

  test "command errors keep the device code and a locked screen stops capture" do
    for code <-
          ~w(permission_denied capture_failed unsupported_action transport_error screen_locked lease_lost) do
      pid = run_command(%{prefetch: {:error, :capture_failed}, frame: {:error, code}})
      settle_receive({:frame, _})
      settle_receive({:frame, _})
      settle_receive({:event, ^pid, %{code: ^code}})

      if code in ["screen_locked", "lease_lost"] do
        settle_receive(:closed)
        settle_receive({:event, ^pid, %{state: "stopped"}})
      else
        settle_receive({:event, ^pid, %{state: "idle"}})
        stop(pid)
      end

      refute_received {:frame, _}
      refute_received {:model, _, _, _}
    end
  end

  test "an expired prefetch and an old receipt require fresh observations" do
    frame = Map.merge(@frame, %{"frame_seq" => 12, "capture_ts_ms" => 98})
    pid = start(%{receipts: [Map.put(@posted, "next_frame", frame)]})
    settle_receive({:frame, _})
    settle_after(3000)
    Session.command(pid, "cmd", "Open")
    settle_receive({:frame, %{crop: "active_window"}})
    settle_receive({:frame, %{min_frame_seq: 12, min_capture_ts_ms: 99}})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "a pause replaces an expired frame and the new TTL starts after capture" do
    pid = start(%{latency: true})
    settle_receive({:frame, _})
    settle_after(3000)
    Session.prefetch(pid)
    settle_receive({:frame, _})
    # Capture took 7 ms. Only the time since it finished counts.
    settle_after(2999)
    Session.command(pid, "first", "Open")
    settle_receive({:event, ^pid, %{step: 1, frame_source: "prefetch", observe_ms: 0}})
    settle_receive({:event, ^pid, %{type: "done"}})
    settle_receive({:frame, %{min_frame_seq: 12}})
    stop(pid)
    refute_received {:frame, _}
  end

  test "the next command reuses a pause capture already in flight after idle" do
    pid = run_command(%{actions: [@done, @click, @done], latency: true})
    settle_receive({:frame, _})
    settle_receive({:event, ^pid, %{type: "done", command_id: "first"}})
    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.prefetch(pid)
    settle()
    refute_received {:frame, _}
    Session.command(pid, "second", "Next")
    settle_receive({:frame, _})

    settle_receive({:event, ^pid, %{step: 1, frame_source: "prefetch"} = step})
    assert %{observe_ms: 7, queue_ms: 7, elapsed_ms: 20} = step
    settle_receive({:frame, %{min_frame_seq: 12}})
    settle_receive({:event, ^pid, %{type: "done", command_id: "second"}})
    stop(pid)
    refute_received {:frame, _}
  end

  test "pause hints share one capture for 800 ms and never interrupt a command" do
    pid = start(%{actions: [:block]})
    settle_receive({:frame, _})
    settle_after(799)
    Session.prefetch(pid)
    settle()
    refute_received {:frame, _}
    settle_after(1)
    Session.prefetch(pid)
    settle_receive({:frame, _})
    settle_after(799)
    Session.prefetch(pid)
    settle()
    refute_received {:frame, _}
    Session.command(pid, "first", "Open")
    settle_receive({:model, worker, _, _})
    settle_after(1500)
    Session.prefetch(pid)
    settle()
    Proc.send(worker, :resume)
    settle_receive({:event, ^pid, %{code: "step_failed"}})
    stop(pid)
    refute_received {:frame, _}
  end

  test "an idle capture worker exit is silent and permits an immediate retry" do
    pid = start(%{actions: [@done], latency: true})
    obs = SystemsRuntime.Server.get_state(pid, :infinity).obs
    Proc.exit(obs, :kill)
    settle()
    Session.prefetch(pid)
    settle_receive({:frame, _})
    Session.command(pid, "first", "Open")
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
    refute_received {:event, ^pid, %{type: "error"}}
  end

  test "a receipt cannot reuse the pre-action sequence even when its time passes" do
    pid = run_command(%{receipts: [Map.put(@posted, "next_frame", @frame)]})
    settle_receive({:frame, %{min_frame_seq: 12, min_capture_ts_ms: 99}})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "a fresh sequence with invalid image geometry still requires a causal observation" do
    frame = Map.merge(@frame, %{"frame_seq" => 12, "image_height" => 0})
    pid = run_command(%{receipts: [Map.put(@posted, "next_frame", frame)]})
    settle_receive({:frame, %{min_frame_seq: 12, min_capture_ts_ms: 99}})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "an explicit device refusal differs from a lost action receipt" do
    pid = run_command(%{receipts: [{:error, "unsupported_action"}]})
    settle_receive({:frame, _})
    settle_receive({:event, ^pid, %{type: "step", receipt: %{"outcome" => "rejected"}}})
    settle_receive({:event, ^pid, %{code: "unsupported_action"}})
    settle_receive({:event, ^pid, %{state: "idle"}})
    stop(pid)
    refute_received {:frame, _}
  end

  test "a receipt with secure input cannot reach another model call" do
    frame =
      Map.merge(@frame, %{
        "capture_ts_ms" => 100,
        "frame_seq" => 12,
        "secure_input" => true
      })

    pid = run_command(%{receipts: [Map.put(@posted, "next_frame", frame)]})
    settle_receive({:model, _, _, []})
    settle_receive({:event, ^pid, %{code: "secure_input"}})
    stop(pid)
    refute_received {:model, _, _, _}
  end

  test "a prose prefix can precede one complete action but never a second candidate" do
    json = Jason.encode!(@click)
    assert {:ok, @click} = Protocol.action("The target is visible. I will select it.\n" <> json)
    assert {:ok, @click} = Protocol.action("Coordinates use [0, 1000].\n" <> json)
    assert {:ok, @click} = Protocol.action("Click here: " <> Jason.encode!(@click, pretty: true))
    typed = %{"type" => "type", "text" => ~S(Use {"a":1})}
    assert {:ok, ^typed} = Protocol.action("OK\n" <> Jason.encode!(typed))

    for invalid <- [
          nil,
          json <> json,
          "Plan: {} then " <> json,
          "Plan: [#{json}]",
          "Oops { " <> json,
          "Plan: " <> json <> " trailing",
          "Plan: " <> Jason.encode!(Map.put(@click, "extra", 1)),
          ~s(Plan: {"type":"wait","ms":1,"ms":2})
        ] do
      assert {:error, :invalid_action} = Protocol.action(invalid)
    end
  end

  test "inverse projection uses the final crop on a negative-origin 5K display" do
    frame = %{
      @frame
      | "crop_origin_pt" => %{"x" => -4800, "y" => -800},
        "crop_size_pt" => %{"width" => 2560, "height" => 1440}
    }

    for {space, point} <- [pixel: {320, 540}, normalized_1000: {250, 750}] do
      assert {:ok, ^point} = Protocol.from_screen_point(-4160, 280, space, frame)
      {x, y} = point
      assert {:ok, {-4160.0, 280.0}} = Protocol.to_screen_point(x, y, space, frame)
      assert {:error, :bounds} = Protocol.from_screen_point(-4801, 0, space, frame)
      assert {:error, :bounds} = Protocol.from_screen_point(-4160, 641, space, frame)
    end
  end

  @button %{
    "id" => 1,
    "role" => "button",
    "enabled" => true,
    "focused" => false,
    "label" => "private-label",
    "rect_pt" => %{"x" => 0, "y" => 100, "width" => 20, "height" => 40}
  }
  defp ax_frame(seq, mode, base, upsert \\ [], remove \\ []) do
    ax = %{
      "v" => 1,
      "mode" => mode,
      "base_seq" => base,
      "upsert" => upsert,
      "remove" => remove,
      "truncated" => false
    }

    Map.merge(@frame, %{
      "frame_seq" => seq,
      "ax" => ax,
      "jpeg_base64" => Base.encode64("private-frame-#{seq}")
    })
  end

  test "only matched AX updates advance the baseline and record ax_change without false stuck on JPEG change" do
    full = ax_frame(11, "full", nil, [@button, %{@button | "id" => 2}])
    delta = ax_frame(12, "delta", 11, [%{@button | "focused" => true}], [2])

    frames = [
      full,
      ax_frame(13, "unchanged", 12),
      ax_frame(14, "unchanged", 13),
      ax_frame(15, "delta", 11, [@button]),
      ax_frame(16, "full", nil, [@button]),
      ax_frame(17, "clear", nil)
    ]

    receipt =
      Map.merge(@posted, %{
        "next_frame" => delta,
        "snapped_ax" => %{"role" => "button", "label" => "private-label"}
      })

    receipts = [receipt | List.duplicate(@posted, 5)]
    handoff = %{@handoff | "summary" => "private-label", "reason" => "private-app"}

    opts = %{
      trace_ax: true,
      device_context: %{"running_apps" => ["private-app"]},
      actions: List.duplicate(@click, 6) ++ [handoff],
      frames: Enum.map(frames, &{:ok, &1}),
      receipts: receipts
    }

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        pid = run_command(opts)
        settle_receive({:ax, %{seq: 11, nodes: %{1 => _, 2 => _}}, 0, nil})
        settle_receive({:ax, %{seq: 12, nodes: nodes}, 0, %{ax_change: "+1/-1"}})
        assert %{1 => %{"focused" => true}} = nodes
        assert map_size(nodes) == 1
        settle_receive({:hints, %{"running_apps" => ["private-app"]}, [_, _], nil})
        settle_receive({:hints, _, [%{"focused" => true, "label" => "private-label"}], nil})
        settle_receive({:ax, %{seq: 13}, 0, %{ax_change: "unchanged"}})
        settle_receive({:ax, %{seq: 14}, 0, %{ax_change: "unchanged"}})
        settle_receive({:ax, nil, 0, _})
        settle_receive({:ax, %{seq: 16}, 0, _})
        settle_receive({:ax, nil, 0, %{ax_change: "clear"}})

        for seq <- [11, 12, 13, 14, nil, 16] do
          settle_receive({:act, payload})
          assert Map.fetch(payload, :ax_base_seq) == if(seq, do: {:ok, seq}, else: :error)
          settle_receive({:event, ^pid, %{type: "step"} = event})
          refute inspect(event) =~ "private-"
        end

        for seq <- [nil, 12, 13, 14, nil, 16] do
          settle_receive({:frame, req})
          assert Map.fetch(req, :ax_base_seq) == if(seq, do: {:ok, seq}, else: :error)
        end

        for _ <- 1..7 do
          settle_receive({:model, _, _, history})
          refute inspect(history) =~ ~r/private-|cHJpdmF0Z/
        end

        settle_receive({:delegate, _, 1, req})
        refute inspect(req) =~ "private-"
        settle_receive({:event, ^pid, %{type: "handoff"} = event})
        refute inspect(event) =~ "private-"
      end)

    refute log =~ "private-"
  end

  test "local waits do not count as stuck actions and malformed AX drops the baseline" do
    wait = %{"type" => "wait", "ms" => 1}
    full = ax_frame(11, "full", nil, [@button])
    bad = ax_frame(13, "delta", 12, [%{@button | "rect_pt" => nil}])
    frames = [full, ax_frame(12, "unchanged", 11), bad]

    pid =
      run_command(%{
        trace_ax: true,
        actions: [wait, wait, @done],
        frames: Enum.map(frames, &{:ok, &1})
      })

    settle_receive({:ax, %{seq: 11}, 0, nil})
    settle_receive({:ax, %{seq: 12}, 0, nil})
    settle_receive({:ax, nil, 0, nil})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "AX stays bounded across updates and strips input labels" do
    buttons = for id <- 1..50, do: %{@button | "id" => id}
    field = %{@button | "id" => 51, "role" => "text_field"}
    delta = ax_frame(12, "delta", 11, [field])

    pid =
      run_command(%{
        trace_ax: true,
        frame: {:ok, ax_frame(11, "full", nil, buttons)},
        receipts: [Map.put(@posted, "next_frame", delta)]
      })

    settle_receive({:ax, %{seq: 12, nodes: nodes}, 0, _})
    assert map_size(nodes) == 50
    refute Map.has_key?(Map.fetch!(nodes, 51), "label")
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "spoken completion preserves app names that also appear in preferences or AX labels" do
    button = %{@button | "label" => "I"}

    pid =
      start(%{
        frame: {:ok, ax_frame(11, "full", nil, [button])},
        standing_memory: ["Spotify"],
        device_context: %{"running_apps" => ["Spotify"]},
        actions: [%{@done | "say" => "Opened Spotify"}]
      })

    Session.command(pid, "music", "Open Spotify")
    settle_receive({:event, ^pid, %{type: "say", text: text}})
    settle_receive({:event, ^pid, %{type: "done", say: say}})
    assert text == "Opened Spotify"
    assert say == text
    stop(pid)
  end

  test "a truncated unchanged receipt advances the complete baseline without AX stuck credit" do
    buttons = for id <- 1..50, do: %{@button | "id" => id}
    full = put_in(ax_frame(11, "full", nil, buttons), ["ax", "truncated"], true)
    same = put_in(ax_frame(12, "unchanged", 11), ["ax", "truncated"], true)

    pid =
      run_command(%{
        trace_ax: true,
        frames: [{:ok, full}, {:ok, ax_frame(13, "clear", nil)}],
        actions: [@click, @click, @done],
        receipts: [Map.put(@posted, "next_frame", same), @posted]
      })

    settle_receive({:ax, %{seq: 11, nodes: nodes}, 0, nil})
    assert map_size(nodes) == 50
    settle_receive({:act, %{ax_base_seq: 11}})
    settle_receive({:ax, state, stuck, last})
    assert state == %{seq: 12, nodes: nodes}
    assert stuck == 0
    assert last.ax_change == "unchanged_truncated"
    settle_receive({:act, %{ax_base_seq: 12}})
    settle_receive({:frame, %{min_frame_seq: 13, ax_base_seq: 12}})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "confirmed speculation retains the AX baseline for the next receipt delta" do
    full = ax_frame(11, "full", nil, [@button])
    delta = ax_frame(12, "delta", 11, [%{@button | "id" => 2, "focused" => true}])

    pid =
      start(%{
        trace_ax: true,
        frame: {:ok, full},
        receipts: [Map.put(@posted, "next_frame", delta)]
      })

    Session.prefetch(pid, "Open")
    settle_receive({:model, _, "Open", []})
    Session.command(pid, "confirmed", "Open")
    settle_receive({:act, %{ax_base_seq: 11}})
    settle_receive({:event, ^pid, %{type: "step", speculated: true}})
    settle_receive({:ax, %{seq: 12, nodes: nodes}, 0, %{ax_change: "+1/-0"}})
    assert %{1 => %{"focused" => false}, 2 => %{"focused" => true}} = nodes
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "full and clear accept an omitted base sequence" do
    full = update_in(ax_frame(11, "full", nil, [@button]), ["ax"], &Map.delete(&1, "base_seq"))
    clear = update_in(ax_frame(12, "clear", nil), ["ax"], &Map.delete(&1, "base_seq"))

    pid =
      run_command(%{
        trace_ax: true,
        frame: {:ok, full},
        receipts: [Map.put(@posted, "next_frame", clear)]
      })

    settle_receive({:act, payload})
    settle_receive({:ax, nil, 0, summary})
    assert payload[:ax_base_seq] == 11
    assert summary.ax_change == "clear"
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "one unknown role invalidates the entire update and prior baseline" do
    delta = ax_frame(12, "delta", 11, [@button, %{@button | "id" => 2, "role" => "unknown"}])

    pid =
      run_command(%{
        trace_ax: true,
        frame: {:ok, ax_frame(11, "full", nil, [@button])},
        receipts: [Map.put(@posted, "next_frame", delta)]
      })

    settle_receive({:ax, %{seq: 11}, 0, nil})
    settle_receive({:ax, nil, 0, _})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "an unsolicited AX snapshot cannot opt an off session into AX" do
    pid =
      run_command(%{
        trace_ax: true,
        ax_mode: "off",
        frame: {:ok, ax_frame(11, "full", nil, [@button])}
      })

    settle_receive({:ax, nil, 0, nil})
    settle_receive({:hints, nil, [], nil})
    settle_receive({:act, payload})
    refute Map.has_key?(payload, :ax_base_seq)
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "cancel drops the speculative frame and its AX baseline" do
    pid =
      start(%{
        trace_ax: true,
        ax_mode: "snapshot",
        actions: [@click, @done],
        frames: [
          {:ok, ax_frame(11, "full", nil, [@button])},
          {:ok, ax_frame(12, "unchanged", 11)}
        ]
      })

    Session.prefetch(pid, "Open")
    settle_receive({:ax, %{seq: 11}, 0, nil})
    Session.cancel_command(pid)
    Session.command(pid, "fresh", "New")
    settle_receive({:frame, _})
    settle_receive({:frame, opts})
    refute Map.has_key?(opts, :ax_base_seq)
    settle_receive({:ax, nil, 0, nil})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "Retina and cropped 5K frames use the same logical screen points" do
    assert {:ok, {680.0, 305.0}} = Protocol.to_screen_point(640, 180, :pixel, @frame)
    assert {:ok, {680.0, 305.0}} = Protocol.to_screen_point(500, 250, :normalized_1000, @frame)
    retina = Map.merge(@frame, %{"image_width" => 3200, "image_height" => 1800})
    assert {:ok, {680.0, 305.0}} = Protocol.to_screen_point(1600, 450, :pixel, retina)
    assert {:error, :bounds} = Protocol.to_screen_point(1001, 100, :normalized_1000, @frame)

    assert {:error, :bounds} =
             Protocol.to_screen_point(0, 0, :pixel, Map.put(@frame, "image_width", 0))

    assert {:error, :bounds} = Protocol.to_screen_point("NaN", 0, :pixel, @frame)
  end

  test "an unsafe URL, extra field or partial coordinate cannot reach input" do
    for url <- ["file:///tmp/demo", "javascript:alert(1)", "https:///"] do
      assert {:error, :invalid_action} =
               Protocol.action(Jason.encode!(%{type: "open_url", url: url}))
    end

    assert {:ok, _} = Protocol.action(~s({"type":"open_url","url":"https://example.com"}))
    assert {:error, _} = Protocol.action(~s({"type":"click","x":1,"y":2,"foo":3}))
    assert {:error, _} = Protocol.action(~s({"type":"type","text":"ok","x":1}))

    assert {:ok, %{"ms" => 2000}} =
             Protocol.action("```json\n" <> ~s({"type":"wait","ms":5000}) <> "\n```")
  end

  test "secure input prevents inference and user takeover closes the device" do
    for frame <- [{:ok, Map.put(@frame, "secure_input", true)}, {:error, :secure_input}] do
      pid = run_command(%{frame: frame})
      settle_receive({:event, ^pid, %{state: "paused_secure_input"}})
      settle_receive({:event, ^pid, %{code: "secure_input"}})
      stop(pid)
      refute_received {:event, ^pid, %{state: "idle"}}
    end

    pid = run_command(%{frame: {:error, :user_takeover}})
    settle_receive({:event, ^pid, %{state: "paused_user_takeover"}})
    settle_receive(:closed)
    refute_received {:model, _, _, _}
    refute_received {:act, _}
  end

  test "stale targets are observed again, the third rejection stops the loop" do
    receipts =
      for reason <- ~w(stale_target geom_changed stale_target),
          do: %{"outcome" => "rejected", "reason" => reason}

    pid = run_command(%{receipts: receipts, actions: List.duplicate(@terminal_click, 4)})

    ids =
      for _ <- 1..3 do
        settle_receive({:frame, _})
        settle_receive({:act, %{action_id: id}})
        id
      end

    assert length(Enum.uniq(ids)) == 3
    settle_receive({:event, ^pid, %{code: "too_many_rejections"}})
    stop(pid)
    refute_received {:frame, _}
    refute_received {:event, ^pid, %{command_id: "first", type: "done"}}
    refute_received {:event, ^pid, %{command_id: "first", type: "say"}}
  end

  defp holding_act(first_action \\ @click) do
    pid = run_command(%{actions: [first_action, @click, @done], receipts: [:hold, @posted]})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    settle_receive({:act, %{action_id: id}})
    settle_receive({:holding, worker})
    {pid, worker, id}
  end

  test "a heartbeat error or timeout during dispatch makes the outcome unknown" do
    for heartbeat <- [{:error, :lease_lost}, :hold] do
      pid = run_command(%{receipts: [:hold], heartbeat: heartbeat})
      settle_receive({:act, _})
      Session.command(pid, "next", "Next")
      settle_receive(:beat)
      settle_receive(:closed)
      assert_received {:event, ^pid, %{code: "outcome_unknown"}}
      refute_received {:act, _}
    end
  end

  test "a command ID cannot replace pending work or replay after completion" do
    {pid, worker, _} = holding_act()
    Session.command(pid, "c2", "Next")
    Session.command(pid, "c2", "Replay")
    settle()
    assert_received {:event, ^pid, %{code: "duplicate_command_id", command_id: "c2"}}
    Proc.send(worker, {:release, @posted})
    settle_receive({:model, _, "Next", []})
    settle_receive({:act, _})
    settle_receive({:event, ^pid, %{type: "done", command_id: "c2"}})
    Session.command(pid, "first", "Open")
    settle()
    assert_received {:event, ^pid, %{code: "duplicate_command_id", command_id: "first"}}
    refute_received {:act, _}
    stop(pid)
  end

  test "a full session rejects new commands without evicting the oldest ID" do
    {pid, worker, _} = holding_act()
    for i <- 2..257, do: Session.command(pid, "c#{i}", "Next #{i}")
    Session.command(pid, "first", "Replay")
    settle()
    assert_received {:event, ^pid, %{code: "command_limit", command_id: "c257"}}
    assert_received {:event, ^pid, %{code: "duplicate_command_id", command_id: "first"}}
    Proc.send(worker, {:release, @posted})
    settle_receive({:model, _, "Next 256", []})
    settle_receive({:event, ^pid, %{type: "done", command_id: "c256"}})
    stop(pid)
  end

  test "cancel waits for the actual posted receipt before returning to idle" do
    {pid, worker, id} = holding_act(@terminal_click)
    Session.command(pid, "unused", "Unused")
    Session.cancel_command(pid)
    settle()
    refute_received {:event, ^pid, %{state: "idle"}}
    assert Proc.alive?(worker)
    Proc.send(worker, {:release, @posted})

    settle_receive(
      {:event, ^pid,
       %{
         type: "step",
         action_id: ^id,
         command_id: "first",
         receipt: %{"outcome" => "posted", "post_action_ts_ms" => 99}
       }}
    )

    settle_receive({:event, ^pid, %{state: "idle"}})
    stop(pid)
    refute_received {:model, _, _, _}
    refute_received {:act, _}
    refute_received {:event, ^pid, %{command_id: "first", type: "done"}}
    refute_received {:event, ^pid, %{command_id: "first", type: "say"}}
  end

  test "cancel cannot hide an unknown receipt or let a replacement run" do
    {pid, worker, id} = holding_act(@terminal_click)
    Session.cancel_command(pid)
    settle()
    assert Proc.alive?(worker)
    Proc.send(worker, {:release, %{"outcome" => "unknown"}})

    settle_receive(
      {:event, ^pid, %{type: "step", action_id: ^id, receipt: %{"outcome" => "unknown"}}}
    )

    settle_receive({:event, ^pid, %{code: "outcome_unknown"}})
    settle_receive(:closed)
    refute_received {:event, ^pid, %{state: "idle"}}
    refute_received {:act, _}
    refute_received {:event, ^pid, %{command_id: "first", type: "done"}}
    refute_received {:event, ^pid, %{command_id: "first", type: "say"}}
  end

  test "a replacement waits for the posted step and inherits its observation barrier" do
    {pid, worker, id} = holding_act(@terminal_click)
    Session.cancel_command(pid)
    Session.command(pid, "c2", "Next")
    settle()
    settle_after(37)
    refute_received {:act, _}
    refute_received {:frame, _}
    assert Proc.alive?(worker)
    Proc.send(worker, {:release, @posted})

    settle_receive(
      {:event, ^pid,
       %{type: "step", command_id: "first", action_id: ^id, receipt: %{"outcome" => "posted"}}}
    )

    settle_receive({:frame, %{min_capture_ts_ms: 99, min_frame_seq: 12}})
    settle_receive({:model, _, "Next", []})
    settle_receive({:act, %{expected_frame_seq: 12}})

    settle_receive({:event, ^pid, %{type: "step", command_id: "c2"} = step})
    assert %{queue_ms: 37, observe_ms: 0, elapsed_ms: 37} = step
    settle_receive({:event, ^pid, %{type: "done", command_id: "c2"}})
    stop(pid)
    refute_received {:event, ^pid, %{command_id: "first", type: "done"}}
    refute_received {:event, ^pid, %{command_id: "first", type: "say"}}
  end

  test "takeover on a posted frame overrides a pending command" do
    {pid, worker, _} = holding_act()
    Session.command(pid, "c2", "Next")
    settle()
    assert Proc.alive?(worker)
    frame = Map.put(@frame, "user_takeover", true)
    Proc.send(worker, {:release, Map.put(@posted, "next_frame", frame)})
    settle_receive({:event, ^pid, %{state: "paused_user_takeover"}})
    settle_receive(:closed)
    refute_received {:model, _, _, _}
    refute_received {:act, _}
  end

  test "the command deadline still stops a blocked action and drops its replacement" do
    {pid, worker, _} = holding_act()
    Session.command(pid, "c2", "Next")
    settle_after(45_000)
    refute Proc.alive?(worker)
    assert_received {:event, ^pid, %{code: "outcome_unknown"}}
    assert_received :closed
    refute_received {:act, _}
  end

  test "a command already queued during capture skips speculative inference" do
    pid = start(%{latency: true, actions: [@click, @done]})
    Session.prefetch(pid, "Open")
    Session.command(pid, "second", "OPEN!")
    settle_receive({:frame, _})
    settle_receive({:model, _, text, []})
    assert text == "OPEN!"
    settle_receive({:event, ^pid, %{type: "step", speculated: false} = step})
    assert %{observe_ms: 7, queue_ms: 7} = step
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "an unknown receipt queued by the replaced worker still stops the session" do
    pid = run_command(%{actions: [:block, :block]})
    settle_receive({:model, old, _, []})
    Session.command(pid, "next", "Next")
    settle_receive({:model, _, "Next", []})
    receipt = %{"outcome" => "unknown"}
    event = %{type: "step", command_id: "first", receipt: receipt}
    Proc.send(pid, {:event, old, event})
    settle_receive({:event, ^pid, ^event})
    settle_receive({:event, ^pid, %{code: "outcome_unknown"}})
    settle_receive(:closed)
    refute_received {:act, _}
  end

  test "an ambiguous dispatch is never replayed" do
    for r <- [%{"outcome" => "unknown"}, :lost] do
      pid = run_command(%{receipts: [r]})
      settle_receive({:frame, _})
      settle_receive({:event, ^pid, %{type: "step", receipt: receipt}})

      assert %{
               "outcome" => "unknown",
               "post_action_ts_ms" => nil,
               "snapped_ax" => nil,
               "cursor_pt" => nil
             } = receipt

      if r == :lost, do: assert(receipt["reason"] == "transport_error")
      settle_receive({:event, ^pid, %{code: "outcome_unknown"}})
      settle_receive(:closed)
      settle_receive({:event, ^pid, %{state: "stopped"}})
      refute_received {:event, ^pid, %{state: "idle"}}
      refute_received {:frame, _}
    end
  end

  test "input rejection for secure input and takeover stops immediately" do
    for reason <- ~w(secure_input user_takeover) do
      pid =
        run_command(%{
          actions: [@terminal_click],
          receipts: [%{"outcome" => "rejected", "reason" => reason}]
        })

      settle_receive({:frame, _})
      state = "paused_" <> reason
      settle_receive({:event, ^pid, %{state: ^state}})
      if reason == "secure_input", do: stop(pid), else: settle_receive(:closed)
      refute_received {:event, ^pid, %{type: "done"}}
      refute_received {:frame, _}
    end
  end

  test "zero or inverted zoom never emits a step" do
    for {x2, y2} <- [{100, 300}, {300, 50}] do
      zoom = %{"type" => "zoom", "x" => 100, "y" => 100, "x2" => x2, "y2" => y2}
      pid = run_command(%{actions: [zoom]})
      settle_receive({:event, ^pid, %{code: "bounds"}})
      stop(pid)
      refute_received {:event, ^pid, %{type: "step"}}
      refute_received {:act, _}
    end
  end

  test "geometry changes invalidate the previous zoom" do
    zoom = %{"type" => "zoom", "x" => 0, "y" => 0, "x2" => 500, "y2" => 500}
    rejection = %{"outcome" => "rejected", "reason" => "geom_changed"}
    pid = run_command(%{actions: [zoom, @click, @done], receipts: [rejection]})
    settle_receive({:frame, _})
    settle_receive({:frame, %{zoom_rect: %{}}})
    settle_receive({:frame, opts})
    refute Map.has_key?(opts, :zoom_rect)
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "zoom changes the next crop and handoff emits a signal without input" do
    zoom = %{"type" => "zoom", "x" => 0, "y" => 0, "x2" => 500, "y2" => 500}
    pid = run_command(%{actions: [zoom, @handoff], reply: :hold})
    settle_receive({:frame, %{zoom_rect: %{x: -120.0, y: 80.0, width: 800.0, height: 450.0}}})

    settle_receive(
      {:event, ^pid, %{type: "step", action: %{type: "zoom"}, action_id: nil, receipt: nil}}
    )

    settle_receive({:delegate, worker, 1, %{confirmed_steps: [], step: 2}})
    assert_received :closed
    refute_received {:event, ^pid, %{state: "handed_off"}}
    refute_received {:event, ^pid, %{type: "handoff"}}
    ref = Proc.monitor(pid)
    Session.prefetch(pid)
    Session.cancel_command(pid)
    settle_after(2500)
    refute_received :beat
    Session.command(pid, "cmd2", "Ignore")
    settle_receive({:event, ^pid, %{type: "error", code: "step_failed", command_id: "cmd2"}})
    assert Proc.alive?(worker)
    Proc.send(worker, :accept)
    settle_receive({:event, ^pid, %{state: "handed_off", step: 2}})

    settle_receive(
      {:event, ^pid,
       %{type: "handoff", command_id: "first", reason: "complex", summary: "Review"}}
    )

    settle_receive({:DOWN, ^ref, :process, ^pid, :normal})
    refute_received {:event, ^pid, %{state: "stopped"}}
    refute_received {:event, ^pid, %{state: "idle"}}
    refute_received :closed
    refute_received {:model, _, "Ignore", _}
    refute_received {:act, _}
  end

  test "confirmed steps contain only the step number, action and outcome" do
    typed = %{"type" => "type", "text" => "private-input"}
    rejected = %{"outcome" => "rejected", "reason" => "stale_target"}
    pid = run_command(%{actions: [@click, typed, @handoff], receipts: [rejected, @posted]})
    settle_receive({:delegate, _, 1, req})

    assert req == %{
             command_id: "first",
             text: "Open",
             reason: "complex",
             summary: "Review",
             step: 3,
             typed_inputs: ["private-input"],
             confirmed_steps: [%{step: 2, action: "type", outcome: "posted"}]
           }

    settle_receive({:event, ^pid, %{type: "handoff"}})
    settle()
    refute_received {:event, ^pid, %{state: "stopped"}}
  end

  test "posted inputs stay private across the model and terminal notification" do
    actions = [
      %{"type" => "type", "text" => "secret-pin-9912"},
      %{"type" => "open_url", "url" => "https://example.org/private"},
      %{"type" => "open_app", "name" => "Private App"},
      %{@handoff | "summary" => "Entered SECRET-PIN-9912", "reason" => "Private App"}
    ]

    pid = run_command(%{actions: actions, receipts: List.duplicate(@posted, 3)})
    settle_receive({:delegate, _, 1, req})

    assert Enum.sort(req.typed_inputs) == [
             "Private App",
             "https://example.org/private",
             "secret-pin-9912"
           ]

    settle_receive({:event, ^pid, %{type: "handoff"} = event})

    assert event == %{
             type: "handoff",
             command_id: "first",
             reason: "complex",
             summary: "Handed off to Worker"
           }
  end

  test "stop during delegation terminates the outstanding task" do
    pid = run_command(%{actions: [@handoff], reply: :hold})
    settle_receive({:delegate, worker, 1, _})
    ref = Proc.monitor(worker)
    stop(pid)
    settle_receive({:DOWN, ^ref, :process, ^worker, :killed})
    refute_received {:event, ^pid, %{type: "handoff"}}
  end

  test "a lost delegation task fails once and stops the session" do
    pid = run_command(%{actions: [@handoff], reply: :hold})
    settle_receive({:delegate, worker, 1, _})
    Proc.exit(worker, :kill)
    settle_receive({:event, ^pid, %{code: "transport_error", command_id: "first"}})
    settle_receive({:event, ^pid, %{state: "stopped"}})
    refute_received {:delegate, _, _, _}
    refute_received {:event, ^pid, %{type: "handoff"}}
  end

  test "failed handoffs stop without retry or acceptance" do
    for {reply, code} <- [
          {{:error, :unauthorized}, "permission_denied"},
          {{:error, {:ignored, :policy}}, "permission_denied"},
          {{:error, :disconnected}, "transport_error"},
          {:raise, "transport_error"},
          {:hold, "transport_error"}
        ] do
      pid = run_command(%{actions: [@handoff], reply: reply})
      settle_receive({:delegate, worker, 1, _})

      if reply == :hold do
        ref = Proc.monitor(worker)
        settle_after(5000)
        settle_receive({:DOWN, ^ref, :process, ^worker, :killed})
      end

      settle_receive({:event, ^pid, %{code: ^code, command_id: "first"}})
      settle_receive({:event, ^pid, %{state: "stopped"}})
      assert_received :closed
      refute_received :closed
      refute_received {:delegate, _, _, _}
      refute_received {:event, ^pid, %{type: "handoff"}}
      refute_received {:event, ^pid, %{state: "handed_off"}}
    end
  end

  test "no delegation without a confirmed release and a port" do
    for opts <- [%{close_result: {:error, :lost}}, %{handoff: nil}] do
      pid = run_command(Map.put(opts, :actions, [@handoff]))
      settle_receive({:event, ^pid, %{code: "transport_error", command_id: "first"}})
      settle_receive({:event, ^pid, %{state: "stopped"}})
      assert_received :closed
      refute_received :closed
      refute_received {:delegate, _, _, _}
    end
  end

  test "a cancelled decision cannot release the lease or delegate" do
    pid = run_command(%{actions: [:block, @done]})
    settle_receive({:model, worker, _, _})
    Session.cancel_command(pid)
    settle_receive({:event, ^pid, %{state: "idle"}})
    Proc.send(pid, {worker, {:handoff, %{command_id: "first"}}})
    Session.command(pid, "next", "Next")
    settle_receive({:event, ^pid, %{type: "done", command_id: "next"}})
    refute_received {:delegate, _, _, _}
    refute_received :closed
    stop(pid)
  end

  test "wait is a local timed step and never invokes device input" do
    pid = run_command(%{actions: [%{"type" => "wait", "ms" => 350}, @done]})

    settle_receive(
      {:event, ^pid, %{type: "step", action_id: nil, receipt: nil, elapsed_ms: elapsed}}
    )

    assert elapsed >= 350
    settle_receive({:event, ^pid, %{type: "done", steps: 1}})
    stop(pid)
    refute_received {:act, _}
  end

  test "step budget and history are bounded even if the model never finishes" do
    pid =
      run_command(%{actions: List.duplicate(@click, 13), receipts: List.duplicate(@posted, 13)})

    for i <- 1..12 do
      settle_receive({:model, _, _, history})
      assert length(history) == min(6, i - 1)
    end

    settle_receive({:event, ^pid, %{code: "max_steps"}})
    stop(pid)
    refute_received {:model, _, _, _}
  end

  # The worker must receive our monitor before the session sends its exit signal.
  defp watch_worker(pid) do
    ref = Proc.monitor(pid)
    Proc.send(pid, {:watch, ref})
    settle_receive({:watching, ^ref})
    ref
  end

  test "a new command replaces stalled inference, and stop interrupts its successor" do
    pid = run_command(%{actions: [:block, :block]})
    settle_receive({:model, old, _, _})
    ref = watch_worker(old)
    settle_after(2500)
    assert_received :beat
    Session.command(pid, "next", "Next")
    settle_receive({:DOWN, ^ref, :process, ^old, :killed})
    settle_receive({:model, new, "Next", []})
    ref = watch_worker(new)
    stop(pid)
    settle_receive({:DOWN, ^ref, :process, ^new, :killed})
    refute_received {:act, _}
  end

  test "a stalled model cannot exceed the command deadline" do
    pid = run_command(%{actions: [:block]})
    settle_receive({:model, _, _, _})
    settle_after(45_000)
    assert_received {:event, ^pid, %{code: "command_timeout"}}
    stop(pid)
  end

  test "a crashed socket releases its lease" do
    require SystemsRuntime.Proc

    owner =
      Proc.spawn(fn ->
        SystemsRuntime.Proc.receive do
          :finish -> :ok
        end
      end)

    pid = start(%{owner: owner})
    ref = Proc.monitor(pid)
    # Let the session process our monitor before the owner's DOWN can overtake it.
    _ = SystemsRuntime.Server.get_state(pid, :infinity)
    Proc.exit(owner, :kill)
    settle_receive(:closed)
    settle_receive({:DOWN, ^ref, :process, ^pid, :normal})
  end

  test "live and Worker leases exclude each other for a physical device" do
    alias SalixAgent.DirectScreenComputerUse, as: Lease
    id = Proc.uuid()
    target = %{device_id: id, environment_id: "desktop"}

    begin = fn ->
      Lease.begin_call("agent", "session", target, :activating, actor_pid: Proc.self())
    end

    assert :ok = Lease.live_control(id, :open)
    assert {:error, :session_closing} = begin.()
    assert :ok = Lease.live_control(id, :close)
    assert {:ok, _, token} = begin.()
    assert {:error, :lease_lost} = Lease.live_control(id, :open)
    assert :ok = Lease.finish_call(token, :not_started)
    assert :ok = Lease.live_control(id, :open)
    assert :ok = Lease.live_control(id, :close)
  end

  test "prefetch draft within 1500 ms upgrades hot frame in place with a single frame_req" do
    pid =
      start(%{actions: [@click], receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]})

    settle_receive({:frame, _})
    settle_after(200)
    Session.prefetch(pid, "Open")
    settle_receive({:model, _, "Open", []})
    refute_received {:frame, _}
    Session.command(pid, "c", "Open")

    settle_receive(
      {:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid)
    refute_received {:frame, _}
  end

  test "prefetch draft arriving during in-flight observe speculates after the single frame_req" do
    pid =
      start(%{
        latency: true,
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:event, ^pid, %{state: "idle"}})
    refute_received {:frame, _}
    Session.prefetch(pid, "Open")
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    refute_received {:frame, _}
    Session.command(pid, "c", "Open")

    settle_receive(
      {:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid)
    refute_received {:frame, _}
  end

  test "prefetch draft reuses hot frame at 2000 ms and refreshes at 2600 ms" do
    scroll = %{"type" => "scroll", "x" => 500, "y" => 500, "dx" => 0, "dy" => 400}

    pid =
      start(%{actions: [scroll], receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]})

    settle_receive({:frame, _})
    settle_after(2000)
    Session.prefetch(pid, "Scroll down")
    settle_receive({:model, _, "Scroll down", []})
    refute_received {:frame, _}
    Session.command(pid, "c", "Scroll down")

    settle_receive(
      {:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid)
    refute_received {:frame, _}

    pid2 =
      start(%{actions: [scroll], receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]})

    settle_receive({:frame, _})
    settle_after(2600)
    Session.prefetch(pid2, "Scroll down")
    settle_receive({:frame, _})
    settle_receive({:model, _, "Scroll down", []})
    Session.command(pid2, "c", "Scroll down")

    settle_receive(
      {:event, ^pid2, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid2)
  end

  test "normalized-duplicate draft does not interrupt or rerun in-flight speculation" do
    pid =
      start(%{actions: [:block], receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]})

    settle_receive({:frame, _})
    settle_after(100)
    Session.prefetch(pid, "Open")
    settle_receive({:model, model, "Open", []})
    Session.prefetch(pid, "  OPEN! ")
    settle()
    assert Proc.alive?(model)
    refute_received {:model, _, _, _}
    refute_received {:frame, _}
    Session.command(pid, "c", "open")
    Proc.send(model, {:return, @click})
    settle_receive({:event, ^pid, %{type: "step", speculated: true, model_ms: 17}})
    stop(pid)
  end

  test "control-only typed inputs do not redact normal handoff reason or summary" do
    notice =
      SalixVoice.LiveControl.HandoffPort.notice(%{
        command_id: "c1",
        reason: "needs_worker",
        summary: "Organize files",
        typed_inputs: ["\n\t"]
      })

    assert notice == %{command_id: "c1", reason: "needs_worker", summary: "Organize files"}
  end

  test "draft prefetch after a failed startup capture refreshes within 1500 ms and speculates read-only" do
    pid =
      start(%{
        prefetch: {:error, :capture_failed},
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_after(200)
    Session.prefetch(pid, "Open")
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    refute_received {:act, _}
    Session.command(pid, "c", "Open")

    settle_receive(
      {:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid)
  end

  test "in-flight draft triggers a single retry when startup observe fails non-fatally" do
    pid =
      start(%{
        latency: true,
        prefetch: {:error, :capture_failed},
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.prefetch(pid, "Open")
    settle_receive({:frame, _})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    refute_received {:act, _}
    Session.command(pid, "c", "Open")

    settle_receive(
      {:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid)
  end

  test "failed in-flight speculation reuses the frame within 3000 ms and refetches once expired" do
    f1 = Map.put(@frame, "frame_seq", 1)
    f2 = Map.put(@frame, "frame_seq", 2)

    for {wait_ms, expected_seq, extra_frame?} <- [{200, 1, false}, {3000, 2, true}] do
      pid =
        start(%{
          prefetch: {:ok, f1},
          frame: {:ok, f2},
          actions: [:block, @click],
          receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
        })

      settle_receive({:frame, _})
      settle_after(100)
      Session.prefetch(pid, "Open")
      settle_receive({:model, model, "Open", []})
      Session.command(pid, "c", "Open")
      settle_receive({:event, ^pid, %{state: "observing"}})
      settle_after(wait_ms)
      Proc.send(model, :resume)

      if extra_frame? do
        settle_receive({:frame, _})
      else
        settle()
        refute_received {:frame, _}
      end

      settle_receive({:model, _, "Open", []})
      settle_receive({:act, %{expected_frame_seq: ^expected_seq}})
      expected_source = if extra_frame?, do: "fetch", else: "prefetch"

      settle_receive(
        {:event, ^pid, %{type: "step", speculated: false, frame_source: ^expected_source}}
      )

      stop(pid)
    end
  end

  test "retry capture for A succeeds and subsequent draft B reuses frame 2 without a third capture" do
    pid =
      start(%{
        latency: true,
        frames: [{:error, :capture_failed}, {:ok, @frame}],
        actions: [:block, @click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.prefetch(pid, "A")
    settle_receive({:frame, _})
    settle_receive({:frame, _})
    settle_receive({:model, model_a, "A", []})
    ref = watch_worker(model_a)
    settle_after(100)
    Session.prefetch(pid, "B")
    settle_receive({:DOWN, ^ref, :process, ^model_a, :killed})
    settle_receive({:model, _, "B", []})
    refute_received {:frame, _}
    refute_received {:act, _}
    Session.command(pid, "c", "B")

    settle_receive(
      {:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid)
    refute_received {:frame, _}
  end

  test "retry capture for A failing still retries for newer draft B and stops without infinite loops" do
    pid =
      start(%{
        latency: true,
        frames: [{:error, :capture_failed}, {:error, :capture_failed}, {:ok, @frame}],
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.prefetch(pid, "A")
    settle_receive({:frame, _})
    Session.prefetch(pid, "B")
    settle_receive({:frame, _})
    settle_receive({:frame, _})
    settle_receive({:model, _, "B", []})
    refute_received {:act, _}
    Session.command(pid, "c", "B")

    settle_receive(
      {:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid)

    # When #3 also fails with no newer draft, observe stops cleanly without looping.
    pid2 =
      start(%{
        latency: true,
        frames: [
          {:error, :capture_failed},
          {:error, :capture_failed},
          {:error, :capture_failed}
        ],
        actions: [@done]
      })

    settle_receive({:event, ^pid2, %{state: "idle"}})
    Session.prefetch(pid2, "A")
    settle_receive({:frame, _})
    Session.prefetch(pid2, "B")
    settle_receive({:frame, _})
    settle_receive({:frame, _})
    settle_after(500)
    refute_received {:frame, _}
    refute_received {:model, _, _, _}
    stop(pid2)
  end

  test "in-flight observe merges draft at 1499 ms and restarts capture at 1500 ms" do
    f1 = Map.put(@frame, "frame_seq", 1)
    f2 = Map.put(@frame, "frame_seq", 2)

    # 1499 ms: merges into in-flight observe #1 (1 frame_req total, frame_seq: 1)
    pid1 =
      start(%{
        frames: [:hold, {:ok, f2}],
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_receive({:holding_frame, obs1})
    settle_after(1499)
    Session.prefetch(pid1, "B")
    settle()
    refute_received {:frame, _}
    Proc.send(obs1, {:release_frame, {:ok, f1}})
    settle_receive({:model, _, "B", []})
    refute_received {:frame, _}
    Session.command(pid1, "c", "B")
    settle_receive({:act, %{expected_frame_seq: 1}})
    settle_receive({:event, ^pid1, %{type: "step", speculated: true, frame_source: "prefetch"}})
    stop(pid1)

    # 1500 ms: cancels old observe #1 and fetches frame 2 (2 frame_reqs total, frame_seq: 2)
    pid2 =
      start(%{
        frames: [:hold, {:ok, f2}],
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_receive({:holding_frame, obs2})
    ref = Proc.monitor(obs2)
    settle_after(1500)
    Session.prefetch(pid2, "B")
    settle_receive({:DOWN, ^ref, :process, ^obs2, :killed})
    settle_receive({:frame, _})
    settle_receive({:model, _, "B", []})
    Session.command(pid2, "c", "B")
    settle_receive({:act, %{expected_frame_seq: 2}})
    settle_receive({:event, ^pid2, %{type: "step", speculated: true, frame_source: "prefetch"}})
    stop(pid2)
  end

  test "an observe result delayed 3000 ms in mailbox is discarded and refetched on command" do
    f1 = Map.put(@frame, "frame_seq", 1)
    f2 = Map.put(@frame, "frame_seq", 2)

    pid =
      start(%{
        frames: [:hold, {:ok, f2}],
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_receive({:holding_frame, obs1})
    captured_at = SystemsClock.monotonic_time(:millisecond)
    Session.command(pid, "c", "Open")
    settle_after(3000)
    Proc.send(pid, {:obs, obs1, {:ok, f1}, captured_at})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    settle_receive({:act, %{expected_frame_seq: 2}})
    settle_receive({:event, ^pid, %{type: "step", speculated: false, frame_source: "fetch"}})
    Proc.exit(obs1, :kill)
    stop(pid)

    # Idle case: delayed observe result >= 3000 ms is not cached and does not trigger speculation.
    pid2 =
      start(%{
        frames: [:hold, {:ok, f2}],
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_receive({:holding_frame, obs2})
    captured_at2 = SystemsClock.monotonic_time(:millisecond)
    Session.prefetch(pid2, "Open")
    settle_after(3000)
    Proc.send(pid2, {:obs, obs2, {:ok, f1}, captured_at2})
    settle()
    refute_received {:model, _, _, _}
    Session.command(pid2, "c", "Open")
    settle_receive({:frame, _})
    settle_receive({:act, %{expected_frame_seq: 2}})
    Proc.exit(obs2, :kill)
    stop(pid2)
  end

  test "history records safe structured action details and rejections without leaking input or labels" do
    long_url =
      "https://user:secret@example.com/private/" <>
        String.duplicate("a", 120) <> "?token=tok#frag"

    rejected = %{"outcome" => "rejected", "reason" => "stale_target"}

    snapped =
      Map.put(@posted, "snapped_ax", %{"role" => "button", "label" => "private-label"})

    actions = [
      @click,
      @click,
      %{"type" => "type", "x" => 250, "y" => 500, "text" => "secret-pin", "submit" => true},
      %{"type" => "key", "key" => "cmd+k"},
      %{"type" => "open_app", "name" => "Safari"},
      %{"type" => "open_url", "url" => long_url},
      %{"type" => "scroll", "x" => 500, "y" => 500, "dx" => 0, "dy" => 200},
      @handoff
    ]

    receipts = [rejected, snapped | List.duplicate(@posted, 5)]

    frames = [
      {:ok, ax_frame(11, "full", nil, [@button])},
      {:ok, ax_frame(12, "unchanged", 11)}
      | Enum.map(13..18, &{:ok, Map.put(@frame, "frame_seq", &1)})
    ]

    pid =
      run_command(%{
        trace_ax: true,
        actions: actions,
        receipts: receipts,
        frames: frames
      })

    settle_receive({:ax, %{seq: 11}, 0, nil})
    settle_receive({:model, _, "Open", []})

    settle_receive(
      {:ax, %{seq: 12}, 0, %{action: "click", outcome: "rejected", reason: "stale_target"} = rej}
    )

    refute Map.has_key?(rej, :ax_change)
    settle_receive({:model, _, "Open", [^rej]})

    histories =
      for _ <- 3..8 do
        settle_receive({:model, _, "Open", h})
        h
      end

    final = List.last(histories)
    refute inspect(final) =~ ~r/secret-pin|private-label|user:secret|private|token=tok|frag/

    assert final == [
             %{action: "click", outcome: "posted", target: "button", at: [500, 250]},
             %{action: "type", outcome: "posted", at: [250, 500], typed_len: 10, submit: true},
             %{action: "key", outcome: "posted", key: "cmd+k"},
             %{action: "open_app", outcome: "posted", name: "Safari"},
             %{action: "open_url", outcome: "posted", url: "https://example.com"},
             %{action: "scroll", outcome: "posted", at: [500, 500], dx: 0, dy: 200}
           ]

    settle_receive({:delegate, _, 1, req})

    assert req.confirmed_steps == [
             %{step: 2, action: "click", outcome: "posted"},
             %{step: 3, action: "type", outcome: "posted"},
             %{step: 4, action: "key", outcome: "posted"},
             %{step: 5, action: "open_app", outcome: "posted"},
             %{step: 6, action: "open_url", outcome: "posted"},
             %{step: 7, action: "scroll", outcome: "posted"}
           ]

    settle_receive({:event, ^pid, %{type: "handoff"}})
  end

  test "transient missing AX retains baseline on same geometry and window" do
    nil_ax = fn seq, geom, win ->
      Map.merge(@frame, %{
        "frame_seq" => seq,
        "geom_gen" => geom,
        "active_window" => %{"window_id" => win},
        "jpeg_base64" => Base.encode64("frame-#{seq}")
      })
    end

    full = fn seq, geom, win ->
      ax_frame(seq, "full", nil, [@button])
      |> Map.merge(%{"geom_gen" => geom, "active_window" => %{"window_id" => win}})
    end

    delta =
      ax_frame(13, "delta", 11, [%{@button | "id" => 2, "focused" => true}])
      |> Map.merge(%{"geom_gen" => 7, "active_window" => %{"window_id" => 42}})

    clear =
      ax_frame(18, "clear", nil)
      |> Map.merge(%{"geom_gen" => 8, "active_window" => %{"window_id" => 99}})

    frames = [
      full.(11, 7, 42),
      nil_ax.(12, 7, 42),
      delta,
      nil_ax.(14, 8, 42),
      full.(15, 8, 42),
      nil_ax.(16, 8, 99),
      full.(17, 8, 99),
      clear
    ]

    pid =
      run_command(%{
        trace_ax: true,
        actions: List.duplicate(@click, 7) ++ [@done],
        receipts: List.duplicate(@posted, 7),
        frames: Enum.map(frames, &{:ok, &1})
      })

    settle_receive({:ax, %{seq: 11, nodes: %{1 => _}}, 0, nil})
    settle_receive({:act, %{ax_base_seq: 11}})

    # Frame 12 omits ax on same geom_gen & window_id: retain seq 11 baseline without ax_change.
    settle_receive({:ax, %{seq: 11, nodes: %{1 => _}}, 0, last_12})
    refute Map.has_key?(last_12, :ax_change)
    settle_receive({:act, %{ax_base_seq: 11}})

    # Frame 13 delta against base_seq 11 succeeds on retained baseline.
    settle_receive({:ax, %{seq: 13, nodes: %{1 => _, 2 => _}}, 0, %{ax_change: "+1/-0"}})
    settle_receive({:act, %{ax_base_seq: 13}})

    # Frame 14 changes geom_gen -> clears baseline.
    settle_receive({:ax, nil, 0, _})
    settle_receive({:act, act_14})
    refute Map.has_key?(act_14, :ax_base_seq)

    # Frame 15 restores AX.
    settle_receive({:ax, %{seq: 15}, 0, _})
    settle_receive({:act, %{ax_base_seq: 15}})

    # Frame 16 changes active_window.window_id -> clears baseline.
    settle_receive({:ax, nil, 0, _})
    settle_receive({:act, act_16})
    refute Map.has_key?(act_16, :ax_base_seq)

    # Frame 17 restores AX -> Frame 18 explicit clear clears baseline.
    settle_receive({:ax, %{seq: 17}, 0, _})
    settle_receive({:act, %{ax_base_seq: 17}})

    settle_receive({:ax, nil, 0, %{ax_change: "clear"}})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "two consecutive missing-AX frames or nil window_id clear the retained AX baseline" do
    nil_ax = fn seq, win ->
      Map.merge(@frame, %{
        "frame_seq" => seq,
        "geom_gen" => 7,
        "active_window" => if(win, do: %{"window_id" => win}),
        "jpeg_base64" => Base.encode64("miss-#{seq}")
      })
    end

    full = fn seq, win ->
      ax_frame(seq, "full", nil, [@button])
      |> Map.merge(%{"geom_gen" => 7, "active_window" => if(win, do: %{"window_id" => win})})
    end

    frames = [
      full.(11, 42),
      nil_ax.(12, 42),
      nil_ax.(13, 42),
      full.(14, nil),
      nil_ax.(15, nil)
    ]

    pid =
      run_command(%{
        trace_ax: true,
        actions: List.duplicate(@click, 4) ++ [@done],
        receipts: List.duplicate(@posted, 4),
        frames: Enum.map(frames, &{:ok, &1})
      })

    settle_receive({:ax, %{seq: 11}, 0, nil})
    settle_receive({:act, %{ax_base_seq: 11}})

    # 1st consecutive nil AX on same non-nil window retains baseline.
    settle_receive({:ax, %{seq: 11}, 0, _})
    settle_receive({:act, %{ax_base_seq: 11}})

    # 2nd consecutive nil AX clears baseline.
    settle_receive({:ax, nil, 0, _})
    settle_receive({:act, act_13})
    refute Map.has_key?(act_13, :ax_base_seq)

    # Non-empty AX with nil window_id is NOT retained when next frame omits AX.
    settle_receive({:ax, %{seq: 14}, 0, _})
    settle_receive({:act, %{ax_base_seq: 14}})

    settle_receive({:ax, nil, 0, _})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "active_window.app_name alone marks the session private and redacts handoff" do
    handoff = %{@handoff | "reason" => "PrivateMail", "summary" => "Read PrivateMail inbox"}
    frame_with_app = put_in(@frame, ["active_window", "app_name"], "PrivateMail")

    pid = run_command(%{frame: {:ok, frame_with_app}, actions: [handoff]})
    settle_receive({:delegate, _, 1, req})
    settle_receive({:event, ^pid, %{type: "handoff"} = event})
    assert req.reason == "complex"
    assert req.summary == "Handed off to Worker"
    assert event.reason == "complex"
    assert event.summary == "Handed off to Worker"
    refute inspect({req, event}) =~ "PrivateMail"

    blank_app_frame = put_in(@frame, ["active_window", "app_name"], "   ")
    pid2 = run_command(%{frame: {:ok, blank_app_frame}, actions: [@handoff]})
    settle_receive({:delegate, _, 1, req2})
    settle_receive({:event, ^pid2, %{type: "handoff"} = event2})
    assert req2.summary == "Review"
    assert event2.summary == "Review"
  end

  test "open_url history keeps non-default port origin and strips userinfo, path, query and fragment" do
    actions = [
      %{
        "type" => "open_url",
        "url" => "https://alice:pw@docs.example.com:8443/org/secret?token=tok_123#sec"
      },
      %{"type" => "open_url", "url" => "http://bob:pw@example.com:80/private?a=1#frag"},
      @done
    ]

    frames = [
      {:ok, ax_frame(11, "full", nil, [@button])},
      {:ok, Map.merge(@frame, %{"frame_seq" => 12, "active_window" => %{"window_id" => 99}})},
      {:ok, Map.merge(@frame, %{"frame_seq" => 13, "active_window" => %{"window_id" => 99}})}
    ]

    pid =
      run_command(%{
        actions: actions,
        receipts: [@posted, @posted],
        frames: frames
      })

    settle_receive({:model, _, "Open", []})
    settle_receive({:model, _, "Open", h2})
    assert h2 == [%{action: "open_url", outcome: "posted", url: "https://docs.example.com:8443"}]
    refute inspect(h2) =~ ~r/alice|pw|org|secret|tok_123|sec/

    settle_receive({:model, _, "Open", h3})

    assert h3 == [
             %{action: "open_url", outcome: "posted", url: "https://docs.example.com:8443"},
             %{action: "open_url", outcome: "posted", url: "http://example.com"}
           ]

    refute inspect(h3) =~ ~r/bob|pw|private|a=1|frag/
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "open_url history keeps long hostnames with port intact and omits origins over 268 bytes" do
    long_host =
      Enum.map_join(1..4, ".", fn i -> "sub#{i}-" <> String.duplicate("a", 30) end) <>
        ".example.com"

    assert byte_size(long_host) > 120
    expected_origin = "https://#{long_host}:8443"
    assert byte_size(expected_origin) <= 268

    oversized_host =
      Enum.map_join(1..5, ".", fn i -> "lbl#{i}-" <> String.duplicate("b", 50) end) <>
        ".example.com"

    assert byte_size("https://#{oversized_host}") > 268

    actions = [
      %{"type" => "open_url", "url" => "#{expected_origin}/secret?token=xyz#frag"},
      %{"type" => "open_url", "url" => "https://#{oversized_host}/path"},
      @done
    ]

    pid = run_command(%{actions: actions, receipts: [@posted, @posted]})
    settle_receive({:model, _, "Open", []})
    settle_receive({:model, _, "Open", h2})
    assert h2 == [%{action: "open_url", outcome: "posted", url: expected_origin}]
    refute inspect(h2) =~ ~r/secret|token|xyz|frag/

    settle_receive({:model, _, "Open", h3})

    assert h3 == [
             %{action: "open_url", outcome: "posted", url: expected_origin},
             %{action: "open_url", outcome: "posted"}
           ]

    refute Map.has_key?(List.last(h3), :url)
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "pixel change with unchanged AX stays unstuck while identical pixels increment stuck" do
    scroll = %{"type" => "scroll", "x" => 500, "y" => 500, "dx" => 0, "dy" => 400}
    f11 = ax_frame(11, "full", nil, [@button])
    f12_moved = ax_frame(12, "unchanged", 11)
    f13_same_px = Map.put(ax_frame(13, "unchanged", 12), "jpeg_base64", f12_moved["jpeg_base64"])

    pid =
      run_command(%{
        trace_ax: true,
        actions: [scroll, scroll, @done],
        receipts: [@posted, @posted],
        frames: [{:ok, f11}, {:ok, f12_moved}, {:ok, f13_same_px}]
      })

    settle_receive({:ax, %{seq: 11}, 0, nil})
    settle_receive({:ax, %{seq: 12}, 0, %{action: "scroll", ax_change: "unchanged"}})
    settle_receive({:ax, %{seq: 13}, 1, %{action: "scroll", ax_change: "unchanged"}})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)

    pid2 =
      run_command(%{
        trace_ax: true,
        actions: [@click, @click, @done],
        receipts: [@posted, @posted],
        frames: [{:ok, f11}, {:ok, f12_moved}, {:ok, f13_same_px}]
      })

    settle_receive({:ax, %{seq: 11}, 0, nil})
    settle_receive({:ax, %{seq: 12}, 0, %{action: "click", ax_change: "unchanged"}})
    settle_receive({:ax, %{seq: 13}, 1, %{action: "click", ax_change: "unchanged"}})
    settle_receive({:event, ^pid2, %{type: "done"}})
    stop(pid2)
  end

  test "clean command completion schedules idle prefetch at 200 ms and cancels on activity or non-clean exits" do
    # 1) Clean finish warms an idle frame at 200 ms that the next command reuses.
    pid = run_command(%{actions: [@done, @click, @done]})
    settle_receive({:frame, _})
    settle_receive({:event, ^pid, %{type: "done", command_id: "first"}})
    settle_receive({:event, ^pid, %{state: "idle"}})
    settle_after(199)
    refute_received {:frame, _}
    settle_after(1)
    settle_receive({:frame, _})
    Session.command(pid, "second", "Next")
    settle_receive({:event, ^pid, %{step: 1, frame_source: "prefetch", observe_ms: 0}})
    settle_receive({:frame, %{min_frame_seq: 12}})
    settle_receive({:event, ^pid, %{type: "done", command_id: "second"}})
    stop(pid)

    # 2) Command, prefetch, cancel_command, or stop within 200 ms cancels the idle prefetch timer.
    for action <- [:command, :prefetch, :cancel, :stop] do
      actions = if action == :command, do: [@done, :block], else: [@done, @done]
      p = run_command(%{actions: actions})
      settle_receive({:frame, _})
      settle_receive({:event, ^p, %{type: "done", command_id: "first"}})
      settle_receive({:event, ^p, %{state: "idle"}})
      settle_after(100)

      case action do
        :command ->
          Session.command(p, "c2", "Next2")
          settle_receive({:frame, _})
          settle_receive({:model, worker, "Next2", []})
          settle_after(150)
          refute_received {:frame, _}
          Proc.send(worker, {:return, @done})
          settle_receive({:event, ^p, %{type: "done", command_id: "c2"}})
          settle_receive({:event, ^p, %{state: "idle"}})
          settle_after(199)
          refute_received {:frame, _}
          settle_after(1)
          settle_receive({:frame, _})
          stop(p)

        :prefetch ->
          Session.prefetch(p)
          settle_receive({:frame, _})
          settle_after(200)
          refute_received {:frame, _}
          stop(p)

        :cancel ->
          Session.cancel_command(p)
          settle_after(250)
          refute_received {:frame, _}
          stop(p)

        :stop ->
          stop(p)
          settle_after(250)
          refute_received {:frame, _}
      end
    end

    # 3) Cancel during command, command error, and secure_input never schedule idle prefetch.
    pc = run_command(%{actions: [:block]})
    settle_receive({:frame, _})
    settle_receive({:model, _, _, _})
    Session.cancel_command(pc)
    settle_receive({:event, ^pc, %{state: "idle"}})
    settle_after(300)
    refute_received {:frame, _}
    stop(pc)

    for err_opts <- [
          %{prefetch: {:error, :capture_failed}, frame: {:error, :capture_failed}},
          %{frame: {:error, :secure_input}}
        ] do
      pe = run_command(err_opts)
      settle_receive({:frame, _})
      settle_receive({:frame, _})
      settle_receive({:event, ^pe, %{type: "error"}})
      settle_after(300)
      refute_received {:frame, _}
      stop(pe)
    end
  end

  test "speculation extends deadline past 3000 ms and enforces the 4500 ms hard cap" do
    f1 = Map.put(@frame, "frame_seq", 1)
    f2 = Map.put(@frame, "frame_seq", 2)

    # Start speculation at t=2400 -> survives past 3000 ms (at t=3100) and reuses f1.
    pid =
      start(%{
        frames: [{:ok, f1}, {:ok, f2}],
        actions: [:block, @done],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_after(2400)
    Session.prefetch(pid, "Open")
    settle_receive({:model, model, "Open", []})
    Session.command(pid, "c", "Open")
    settle_receive({:event, ^pid, %{state: "observing"}})
    settle_after(700)
    assert Proc.alive?(model)
    Proc.send(model, {:return, @click})
    settle_receive({:act, %{expected_frame_seq: 1}})
    settle_receive({:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch"}})
    stop(pid)

    # Start speculation at t=2700 (t + 2000 = 4700) -> capped strictly at captured_at + 4500.
    pid2 =
      start(%{
        frames: [:hold, {:ok, f2}],
        actions: [:block, @click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_receive({:holding_frame, obs})
    captured_at = SystemsClock.monotonic_time(:millisecond)
    settle_after(1400)
    Session.prefetch(pid2, "Open")
    settle_after(1300)
    Proc.send(pid2, {:obs, obs, {:ok, f1}, captured_at})
    settle_receive({:model, model2, "Open", []})
    Session.command(pid2, "c2", "Open")
    settle_receive({:event, ^pid2, %{state: "observing"}})
    settle_after(1799)
    assert Proc.alive?(model2)
    settle_after(1)
    refute Proc.alive?(model2)
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    settle_receive({:act, %{expected_frame_seq: 2}})
    settle_receive({:event, ^pid2, %{type: "step", speculated: false, frame_source: "fetch"}})
    Proc.exit(obs, :kill)
    stop(pid2)
  end

  test "internal punctuation and CJK space normalization matches actions but requires exact text for non-actions" do
    scroll = %{"type" => "scroll", "x" => 500, "y" => 500, "dx" => 0, "dy" => 400}

    for {draft, command, action} <- [
          {"点一下设置", "点一下，设置。", @click},
          {"帮我 往下 滚", "帮我往下滚", scroll}
        ] do
      pid = warm([action], draft)
      settle_receive({:model, _, ^draft, []})
      Session.command(pid, "c", command)
      settle_receive({:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch"}})
      stop(pid)
      refute_received {:model, _, _, _}
      refute_received {:frame, _}
    end

    typed = %{"type" => "type", "text" => "你好世界", "done" => true}
    open_app = %{"type" => "open_app", "name" => "Settings", "done" => true}

    for {draft, command, predicted} <- [
          {"输入你好世界", "输入，你好 世界。", typed},
          {"打开设置", "打开，设置。", open_app}
        ] do
      pid = warm([predicted, @click], draft)
      settle_receive({:model, _, ^draft, []})
      Session.command(pid, "c", command)
      settle_receive({:model, _, ^command, []})
      settle_receive({:act, %{action: %{"type" => "click"}}})
      settle_receive({:event, ^pid, %{type: "step", speculated: false, frame_source: "prefetch"}})
      stop(pid)
      refute_received {:frame, _}
    end
  end
end
