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
  @windows %{
    platform: "windows",
    capabilities: %{
      "actions" => ~w(click double_click right_click drag scroll type key wait),
      "zoom_rect" => false
    }
  }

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
          hold_frame(s.test)

        :raise ->
          raise "no frame"

        {:ok, frame} when is_map_key(opts, :min_frame_seq) ->
          {:ok, Map.put(frame, "frame_seq", opts.min_frame_seq)}

        frame ->
          frame
      end
    end

    @impl true
    def act(s, %{action: %{"type" => "point"}} = payload) do
      Proc.send(s.test, {:point, payload})

      case s[:point] do
        :hold ->
          Proc.send(s.test, {:holding_point, Proc.self()})
          hold_point(s.test)

        :raise ->
          raise "point-boom"

        :kill ->
          Proc.exit(Proc.self(), :kill)

        {:error, _} = error ->
          error

        _ ->
          {:ok,
           %{"action_id" => payload.action_id, "outcome" => "posted", "post_action_ts_ms" => nil}}
      end
    end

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
      if is_integer(s[:heartbeat_ms]), do: SystemsClock.sleep(s[:heartbeat_ms])
      s[:heartbeat] || :ok
    end

    @impl true
    def close(s) do
      Atomics.add_get(s.index, 4, 1)
      Proc.send(s.test, :closed)
      Map.get(s, :close_result, :ok)
    end

    defp hold_frame(test) do
      SystemsRuntime.Proc.receive do
        {:watch, ref} ->
          Proc.send(test, {:watching, ref})
          hold_frame(test)

        {:release_frame, frame} ->
          frame
      end
    end

    defp hold_point(test) do
      SystemsRuntime.Proc.receive do
        {:watch, ref} ->
          Proc.send(test, {:watching, ref})
          hold_point(test)

        :release ->
          {:ok, %{"outcome" => "posted", "post_action_ts_ms" => nil}}
      end
    end
  end

  defmodule FakeHandoffPort do
    @behaviour SalixVoice.LiveControl.HandoffPort
    require SystemsRuntime.Proc

    @impl true
    def delegate(%{target: nil, worker: nil, timer: nil} = s, req) do
      if s[:standing_memory] not in [nil, []], do: Proc.send(s.test, :preference_leak)
      if Map.has_key?(s, :recent_commands), do: Proc.send(s.test, :recent_leak)
      Proc.send(s.test, {:delegate, Proc.self(), Atomics.get(s.index, 4), req})

      case s[:reply] do
        :hold ->
          hold(s.test)

        :raise ->
          raise "unavailable"

        nil ->
          :ok

        result ->
          result
      end
    end

    defp hold(test) do
      SystemsRuntime.Proc.receive do
        {:watch, ref} ->
          Proc.send(test, {:watching, ref})
          hold(test)

        :accept ->
          {:ok, :queued}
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

      if s[:trace_ctx], do: Proc.send(s.test, {:ctx, s[:ax_empty?], f[:recent_commands], s.step})

      if s[:trace_device],
        do: Proc.send(s.test, {:device, f[:platform], f[:capabilities], s.rejected, s.history})

      if s[:trace_effect],
        do: Proc.send(s.test, {:effect, s[:no_effect?], s.stuck, List.last(history)})

      Proc.send(s.test, {:model, Proc.self(), text, history})

      case action do
        :block -> block(s.test)
        :raise -> raise "private-boom"
        {:error, _} = error -> error
        action -> {:ok, action, s[:meta] || %{ttft_ms: 2, elapsed_ms: 5}}
      end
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
    handoff = %{@handoff | "summary" => note, "reason" => "multi_file"}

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
      assert payload.return_frame_after_ms == 80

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
    handoff = %{"type" => "handoff", "reason" => "complex", "summary" => "private-summary"}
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
    settle_after(7900)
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
    settle_after(8001)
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
    settle_after(8001)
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

  test "a newer draft queues behind in-flight speculation, runs on completion, and expires with its frame" do
    pid = warm([:block, :block, @done], "First")
    settle_receive({:model, first, "First", []})
    Session.prefetch(pid, "Second")
    settle()
    assert Proc.alive?(first)
    refute_received {:model, _, _, _}
    Proc.send(first, {:return, @click})
    settle_receive({:model, second, "Second", []})
    ref = watch_worker(second)
    settle_after(8000)
    settle_receive({:DOWN, ^ref, :process, ^second, :killed})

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
    settle_after(8000)
    Session.command(pid, "cmd", "Open")
    settle_receive({:frame, %{crop: "active_window"}})
    settle_receive({:frame, %{min_frame_seq: 12, min_capture_ts_ms: 99}})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
  end

  test "a pause replaces an expired frame and the new TTL starts after capture" do
    pid = start(%{latency: true})
    settle_receive({:frame, _})
    settle_after(8000)
    Session.prefetch(pid)
    settle_receive({:frame, _})
    # Capture took 7 ms. Only the time since it finished counts.
    settle_after(7999)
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

  test "Windows retries unsupported actions before projection, aiming or device dispatch" do
    for action <- [
          %{"type" => "open_app", "name" => "Notes", "done" => true},
          %{"type" => "open_url", "url" => "https://example.com/private"},
          %{"type" => "system", "action" => "mute"},
          %{"type" => "batch", "steps" => [@click]},
          %{"type" => "zoom", "x" => 0, "y" => 0, "x2" => 1200, "y2" => 400},
          %{"type" => "point", "x" => 20, "y" => 40},
          %{"type" => "wait", "until" => "screen_changed"}
        ] do
      pid =
        run_command(
          Map.merge(@windows, %{trace_device: true, actions: [action, @terminal_click]})
        )

      settle_receive({:device, "windows", caps, 0, []})
      assert caps == @windows.capabilities
      settle_receive({:device, "windows", ^caps, 1, [entry]})

      assert entry == %{
               step: 1,
               action: action["type"],
               outcome: "rejected",
               reason: "unsupported_action"
             }

      settle_receive({:model, _, "Open", [summary]})
      assert summary == Map.delete(entry, :step)
      settle_receive({:act, %{action: %{"type" => "click"}}})
      settle_receive({:event, ^pid, %{type: "done"}})
      stop(pid)
      refute_received {:act, _}
      refute_received {:point, _}
      refute_received {:frame, %{zoom_rect: _}}
    end
  end

  test "device refusal and local zoom rejection share the limit, a posted action resets it" do
    zoom = %{"type" => "zoom", "x" => 0, "y" => 0, "x2" => 200, "y2" => 300}
    refusal = %{"outcome" => "rejected", "reason" => "unsupported_action"}

    pid =
      run_command(
        Map.merge(@windows, %{
          actions: [@terminal_click, zoom, @click, zoom, @done],
          receipts: [refusal, @posted]
        })
      )

    settle_receive(
      {:model, _, _, [%{action: "click", outcome: "rejected", reason: "unsupported_action"}]}
    )

    settle_receive({:model, _, _, [_, %{action: "zoom", outcome: "rejected"}]})
    settle_receive({:model, _, _, [_, _, %{outcome: "posted"}]})

    settle_receive(
      {:model, _, _, [_, _, %{outcome: "posted"}, %{action: "zoom", outcome: "rejected"}]}
    )

    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
    refute_received {:frame, %{zoom_rect: _}}

    pid =
      run_command(
        Map.merge(@windows, %{actions: [zoom, @click, zoom, @done], receipts: [refusal]})
      )

    settle_receive({:event, ^pid, %{code: "too_many_rejections"}})
    stop(pid)
    refute_received {:model, _, _, [_, _, _]}
    refute_received {:frame, %{zoom_rect: _}}
  end

  test "a Windows draft can be confirmed without speculative pointer movement" do
    pid = start(Map.put(@windows, :actions, [@terminal_click]))
    settle_receive({:frame, _})
    settle()
    Session.prefetch(pid, "Open")
    settle_receive({:model, _, "Open", []})
    settle()
    refute_received {:point, _}
    Session.command(pid, "c", "Open")
    settle_receive({:act, %{action: %{"type" => "click"}}})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)
    refute_received {:model, _, _, _}
  end

  test "zoom and handoff use independent permissions and batch steps respect the action list" do
    caps = %{"actions" => ["batch"], "zoom_rect" => true}
    batch = %{"type" => "batch", "steps" => [@click]}
    zoom = %{"type" => "zoom", "x" => 0, "y" => 0, "x2" => 200, "y2" => 300}
    pid = run_command(%{capabilities: caps, actions: [batch, zoom, @handoff]})
    settle_receive({:model, _, _, [%{action: "batch", reason: "unsupported_action"}]})
    settle_receive({:frame, %{zoom_rect: %{width: 320.0, height: 270.0}}})
    settle_receive({:delegate, _, 1, %{confirmed_steps: [], step: 3}})
    settle_receive({:event, ^pid, %{type: "handoff"}})
    refute_received {:act, _}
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
    handoff = %{@handoff | "summary" => "private-label", "reason" => "multi_file"}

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
    for target <- [%{}, @windows], r <- [%{"outcome" => "unknown"}, :lost] do
      pid = run_command(Map.put(target, :receipts, [r]))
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
      %{@handoff | "summary" => "Entered SECRET-PIN-9912", "reason" => "complex"}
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
    ref = watch_worker(worker)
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
        ref = watch_worker(worker)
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
    frames =
      for i <- 1..13 do
        {:ok, Map.put(@frame, "jpeg_base64", Base.encode64("frame-#{i}"))}
      end

    pid =
      run_command(%{
        frames: frames,
        actions: List.duplicate(@click, 13),
        receipts: List.duplicate(@posted, 13)
      })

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

  test "prefetch draft reuses hot frame at 7400 ms and refreshes at 7600 ms" do
    scroll = %{"type" => "scroll", "x" => 500, "y" => 500, "dx" => 0, "dy" => 400}

    pid =
      start(%{actions: [scroll], receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]})

    settle_receive({:frame, _})
    settle_after(7400)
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
    settle_after(7600)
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

  test "failed in-flight speculation reuses the frame within 8000 ms and refetches once expired" do
    f1 = Map.put(@frame, "frame_seq", 1)
    f2 = Map.put(@frame, "frame_seq", 2)

    for {wait_ms, expected_seq, extra_frame?} <- [{200, 1, false}, {8000, 2, true}] do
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

  test "retry capture for A succeeds and subsequent draft B queues then reuses frame 2 without a third capture" do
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
    settle_after(100)
    Session.prefetch(pid, "B")
    settle()
    assert Proc.alive?(model_a)
    refute_received {:model, _, "B", _}
    Proc.send(model_a, {:return, @click})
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

  test "in-flight observe merges draft at 3999 ms and restarts capture at 4000 ms" do
    f1 = Map.put(@frame, "frame_seq", 1)
    f2 = Map.put(@frame, "frame_seq", 2)

    # 3999 ms: merges into in-flight observe #1 (1 frame_req total, frame_seq: 1)
    pid1 =
      start(%{
        frames: [:hold, {:ok, f2}],
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_receive({:holding_frame, obs1})
    settle_after(3999)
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

    # 4000 ms: cancels old observe #1 and fetches frame 2 (2 frame_reqs total, frame_seq: 2)
    pid2 =
      start(%{
        frames: [:hold, {:ok, f2}],
        actions: [@click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_receive({:holding_frame, obs2})
    ref = watch_worker(obs2)
    settle_after(4000)
    Session.prefetch(pid2, "B")
    settle_receive({:DOWN, ^ref, :process, ^obs2, :killed})
    settle_receive({:frame, _})
    settle_receive({:model, _, "B", []})
    Session.command(pid2, "c", "B")
    settle_receive({:act, %{expected_frame_seq: 2}})
    settle_receive({:event, ^pid2, %{type: "step", speculated: true, frame_source: "prefetch"}})
    stop(pid2)
  end

  test "an observe result delayed 8000 ms in mailbox is discarded and refetched on command" do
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
    settle_after(8000)
    Proc.send(pid, {:obs, obs1, {:ok, f1}, captured_at})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    settle_receive({:act, %{expected_frame_seq: 2}})
    settle_receive({:event, ^pid, %{type: "step", speculated: false, frame_source: "fetch"}})
    Proc.exit(obs1, :kill)
    stop(pid)

    # Idle case: delayed observe result >= 8000 ms is not cached and does not trigger speculation.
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
    settle_after(8000)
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
    handoff = %{@handoff | "reason" => "multi_file", "summary" => "Read PrivateMail inbox"}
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

  test "speculation extends deadline past 8000 ms and enforces the 10000 ms hard cap" do
    f1 = Map.put(@frame, "frame_seq", 1)
    f2 = Map.put(@frame, "frame_seq", 2)

    # Start speculation at t=7400 -> survives past 8000 ms (at t=8100) and reuses f1.
    pid =
      start(%{
        frames: [{:ok, f1}, {:ok, f2}],
        actions: [:block, @done],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_after(7400)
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

    # Start speculation at t=7700 (t + 2500 = 10200) -> capped strictly at captured_at + 10000.
    pid2 =
      start(%{
        frames: [:hold, {:ok, f2}],
        actions: [:block, @click],
        receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
      })

    settle_receive({:frame, _})
    settle_receive({:holding_frame, obs})
    captured_at = SystemsClock.monotonic_time(:millisecond)
    settle_after(3900)
    Session.prefetch(pid2, "Open")
    settle_after(3800)
    Proc.send(pid2, {:obs, obs, {:ok, f1}, captured_at})
    settle_receive({:model, model2, "Open", []})
    Session.command(pid2, "c2", "Open")
    settle_receive({:event, ^pid2, %{state: "observing"}})
    settle_after(2299)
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

  test "edge punctuation and CJK space normalization matches actions while preserving internal punctuation" do
    scroll = %{"type" => "scroll", "x" => 500, "y" => 500, "dx" => 0, "dy" => 400}
    sys_vol = %{"type" => "system", "action" => "volume_down", "done" => true, "say" => "好了"}
    sys_mute = %{"type" => "system", "action" => "mute", "done" => true, "say" => "已静音"}
    open_app = %{"type" => "open_app", "name" => "Settings", "done" => true}

    for {draft, command, action} <- [
          {"点一下设置", " 点一下设置。 ", @click},
          {"帮我 往下 滚", "帮我往下滚！", scroll},
          {"调低音量", "调低音量！", sys_vol},
          {"打开设置", "打开设置。", open_app},
          {"打开设置!", "  打开设置... ", open_app}
        ] do
      pid = warm([action], draft)
      settle_receive({:model, _, ^draft, []})
      Session.command(pid, "c", command)
      settle_receive({:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch"}})
      stop(pid)
      refute_received {:model, _, _, _}
      refute_received {:frame, _}
    end

    # `done` also accepts safe trailing [.。!！]+ without re-running model, while rejecting ?/？.
    pid_done = warm([@done], "帮我看看")
    settle_receive({:model, _, "帮我看看", []})
    Session.command(pid_done, "c", "帮我看看。")
    settle_receive({:event, ^pid_done, %{type: "done", command_id: "c", steps: 0}})
    stop(pid_done)
    refute_received {:model, _, _, _}
    refute_received {:frame, _}

    for {draft, command} <- [
          {"不点确认", "不，点确认"},
          {"点一下设置", "点一下，设置。"}
        ] do
      pid = warm([@click, @click], draft)
      settle_receive({:model, _, ^draft, []})
      Session.command(pid, "c", command)
      settle_receive({:model, _, ^command, []})
      settle_receive({:event, ^pid, %{type: "step", speculated: false, frame_source: "prefetch"}})
      stop(pid)
      refute_received {:frame, _}
    end

    typed = %{"type" => "type", "text" => "你好世界", "done" => true}

    for {draft, command, predicted} <- [
          {"输入你好世界", "输入 你好世界。", typed},
          {"打开设置", "打开设置？", open_app},
          {"打开设置", "打开设置?", open_app},
          {"帮我看看", "帮我看看？", @done},
          {"静音", "静音？", sys_mute},
          {"静音", "静音?", sys_mute},
          {"Open https://example.org/a", "Open https://example.org/a!",
           %{"type" => "open_url", "url" => "https://example.org/a", "done" => true}},
          {"Hand off", "Hand off?", @handoff}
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

  test "open_app, done and system match case-insensitively after safe punctuation while ?/？ and type stay strict" do
    open_safari = %{"type" => "open_app", "name" => "Safari", "done" => true}
    sys_vol = %{"type" => "system", "action" => "volume_down", "done" => true, "say" => "Done"}

    for {draft, command, action} <- [
          {"打开 safari", "打开 Safari。", open_safari},
          {"turn down volume", "Turn down volume!", sys_vol}
        ] do
      pid = warm([action], draft)
      settle_receive({:model, _, ^draft, []})
      Session.command(pid, "c", command)
      settle_receive({:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch"}})
      stop(pid)
      refute_received {:model, _, _, _}
      refute_received {:frame, _}
    end

    pid_done = warm([@done], "all done")
    settle_receive({:model, _, "all done", []})
    Session.command(pid_done, "c", "All Done.")
    settle_receive({:event, ^pid_done, %{type: "done", command_id: "c", steps: 0}})
    stop(pid_done)
    refute_received {:model, _, _, _}
    refute_received {:frame, _}

    typed = %{"type" => "type", "text" => "hello", "done" => true}
    open_url = %{"type" => "open_url", "url" => "https://example.org", "done" => true}

    for {draft, command, predicted} <- [
          {"打开 safari", "打开 Safari?", open_safari},
          {"打开 safari", "打开 Safari？", open_safari},
          {"turn down volume", "Turn down volume?", sys_vol},
          {"type hello", "type Hello", typed},
          {"open https://example.org", "Open https://example.org", open_url},
          {"hand off", "Hand off", @handoff}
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

  test "system action enforces strict enum/value validation and records zero-PII history" do
    for act <-
          ~w(volume_up volume_down mute unmute brightness_up brightness_down play_pause next_track previous_track) do
      raw = %{"type" => "system", "action" => act}
      assert {:ok, ^raw} = Protocol.action(Jason.encode!(raw))
      term = Map.merge(raw, %{"done" => true, "say" => "Done"})
      assert {:ok, ^term} = Protocol.action(Jason.encode!(term))
      assert {:error, :invalid_action} = Protocol.action(Jason.encode!(Map.put(raw, "value", 50)))

      assert {:error, :invalid_action} =
               Protocol.action(Jason.encode!(Map.put(raw, "value", nil)))
    end

    for v <- [0, 50, 100] do
      raw = %{"type" => "system", "action" => "set_volume", "value" => v}
      assert {:ok, ^raw} = Protocol.action(Jason.encode!(raw))
    end

    for bad <- [
          %{"type" => "system", "action" => "set_volume"},
          %{"type" => "system", "action" => "set_volume", "value" => -1},
          %{"type" => "system", "action" => "set_volume", "value" => 101},
          %{"type" => "system", "action" => "set_volume", "value" => 50.5},
          %{"type" => "system", "action" => "set_volume", "value" => "50"},
          %{"type" => "system", "action" => "set_volume", "value" => true},
          %{"type" => "system", "action" => "shutdown"},
          %{"type" => "system", "action" => ""}
        ] do
      assert {:error, :invalid_action} = Protocol.action(Jason.encode!(bad))
    end

    sys_act = %{"type" => "system", "action" => "volume_down"}
    pid = run_command(%{actions: [sys_act, @done], receipts: [@posted]})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    settle_receive({:act, %{action: ^sys_act}})
    settle_receive({:event, ^pid, %{type: "step", action: ^sys_act}})
    settle_receive({:frame, %{min_frame_seq: 12}})
    settle_receive({:model, _, "Open", history})
    assert history == [%{action: "system", outcome: "posted", system: "volume_down"}]
    settle_receive({:event, ^pid, %{type: "done", steps: 1}})
    stop(pid)
  end

  test "non-allowlisted handoff reasons complete safely instead of delegating while complex still delegates" do
    safe_reply = "Could not hear clearly or find the target. Please try again."
    private_frame = {:ok, put_in(@frame, ["active_window", "app_name"], "PrivateMail")}

    for {opts, expected_steps} <- [
          {%{
             standing_memory: ["private-pref"],
             frame: private_frame,
             actions: [
               %{"type" => "handoff", "reason" => "uncertain", "summary" => "private-screen"}
             ]
           }, 0},
          {%{
             standing_memory: ["private-pref"],
             frame: private_frame,
             actions: [
               %{"type" => "handoff", "reason" => "ambiguous", "summary" => "private-ambiguous"}
             ]
           }, 0},
          {%{
             actions: [
               %{"type" => "handoff", "reason" => "unclear", "summary" => "private-unclear"}
             ]
           }, 0},
          {%{
             actions: [
               @click,
               %{"type" => "handoff", "reason" => " UNCERTAIN ", "summary" => "private-detail"}
             ]
           }, 1}
        ] do
      pid = run_command(opts)
      settle_receive({:event, ^pid, %{type: "say", command_id: "first", text: ^safe_reply}})

      settle_receive(
        {:event, ^pid,
         %{type: "done", command_id: "first", say: ^safe_reply, steps: ^expected_steps}}
      )

      settle_receive({:event, ^pid, %{state: "idle"}})
      refute_received {:delegate, _, _, _}
      refute_received {:event, ^pid, %{type: "handoff"}}
      refute_received {:event, ^pid, %{state: "handed_off"}}
      refute_received :closed
      stop(pid)
    end

    for {opts, expected_summary} <- [
          {%{actions: [@handoff]}, "Review"},
          {%{standing_memory: ["private-pref"], frame: private_frame, actions: [@handoff]},
           "Handed off to Worker"}
        ] do
      pid = run_command(opts)
      settle_receive({:delegate, _, 1, %{reason: "complex", summary: ^expected_summary}})

      settle_receive(
        {:event, ^pid, %{type: "handoff", reason: "complex", summary: ^expected_summary}}
      )
    end
  end

  test "bounds and model_unavailable surface explicitly and error logs record sanitized raw_reason" do
    oob_click = %{"type" => "click", "x" => 1500, "y" => 250}

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        pid = run_command(%{actions: [{:error, :model_unavailable}]})
        settle_receive({:event, ^pid, %{code: "model_unavailable", command_id: "first"}})
        stop(pid)

        pid = run_command(%{actions: [oob_click]})
        settle_receive({:event, ^pid, %{code: "bounds", command_id: "first"}})
        stop(pid)

        pid = run_command(%{actions: [:raise]})
        settle_receive({:event, ^pid, %{code: "step_failed", command_id: "first"}})
        stop(pid)

        pid = run_command(%{prefetch: {:error, :capture_failed}, frame: {:error, :disconnected}})
        settle_receive({:event, ^pid, %{code: "step_failed", command_id: "first"}})
        stop(pid)

        pid =
          run_command(%{
            prefetch: {:error, :capture_failed},
            frame: {:error, "private_secret_123"}
          })

        settle_receive({:event, ^pid, %{code: "step_failed", command_id: "first"}})
        stop(pid)

        pid = run_command(%{actions: [@handoff], reply: :hold})
        settle_receive({:delegate, worker, 1, _})
        Session.command(pid, "cmd2", "Ignore")
        settle_receive({:event, ^pid, %{code: "step_failed", command_id: "cmd2"}})
        Proc.send(worker, :accept)
        settle_receive({:event, ^pid, %{type: "handoff"}})
      end)

    assert log =~ "code=model_unavailable raw_reason=model_unavailable"
    assert log =~ "code=bounds raw_reason=bounds"
    assert log =~ "code=step_failed raw_reason=exception_error"
    assert log =~ "code=step_failed raw_reason=disconnected"
    assert log =~ "code=step_failed raw_reason=other"
    assert log =~ "code=step_failed raw_reason=handoff_in_progress"
    refute log =~ ~r/private-boom|private_secret_123/
  end

  test "empty prefetch preserves in-flight and ready speculation past 800 ms" do
    pid =
      start(%{actions: [:block], receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]})

    settle_receive({:frame, _})
    settle_after(100)
    Session.prefetch(pid, "Open")
    settle_receive({:model, model, "Open", []})
    settle_after(800)
    Session.prefetch(pid)
    settle()
    assert Proc.alive?(model)
    refute_received {:frame, _}
    Session.command(pid, "c", "Open")
    Proc.send(model, {:return, @click})

    settle_receive(
      {:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid)

    pid2 =
      start(%{actions: [@click], receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]})

    settle_receive({:frame, _})
    settle_after(100)
    Session.prefetch(pid2, "Open")
    settle_receive({:model, _, "Open", []})
    settle_after(800)
    Session.prefetch(pid2)
    settle()
    refute_received {:frame, _}
    Session.command(pid2, "c2", "Open")

    settle_receive(
      {:event, ^pid2, %{type: "step", speculated: true, frame_source: "prefetch", observe_ms: 0}}
    )

    stop(pid2)
    refute_received {:model, _, _, _}
    refute_received {:frame, _}
  end

  test "ax_empty? is true only for clean non-truncated empty AX scans and false for timeouts, truncation, or ax_mode off" do
    empty_full = ax_frame(11, "full", nil, [])
    empty_unchanged = ax_frame(12, "unchanged", 11, [])
    nil_frame = fn seq -> Map.put(@frame, "frame_seq", seq) end
    trunc_full = put_in(ax_frame(15, "full", nil, []), ["ax", "truncated"], true)
    with_btn = ax_frame(17, "full", nil, [@button])

    pid =
      run_command(%{
        trace_ctx: true,
        actions: List.duplicate(@click, 6) ++ [@done],
        receipts: List.duplicate(@posted, 6),
        frames: [
          {:ok, empty_full},
          {:ok, empty_unchanged},
          {:ok, nil_frame.(13)},
          {:ok, nil_frame.(14)},
          {:ok, trunc_full},
          {:ok, nil_frame.(16)},
          {:ok, with_btn}
        ]
      })

    # 1: clean empty full -> true; 2: unchanged non-truncated -> true; 3: 1st nil keeps clean empty -> true
    settle_receive({:ctx, true, [], 1})
    settle_receive({:ctx, true, [], 2})
    settle_receive({:ctx, true, [], 3})

    # 4: 2nd consecutive nil clears baseline -> false; 5: truncated empty -> false; 6: nil after truncated -> false; 7: has button -> false
    settle_receive({:ctx, false, [], 4})
    settle_receive({:ctx, false, [], 5})
    settle_receive({:ctx, false, [], 6})
    settle_receive({:ctx, false, [], 7})
    settle_receive({:event, ^pid, %{type: "done"}})
    stop(pid)

    # First frame ax=nil (timeout/unavailable) with no prior empty baseline -> false.
    pid_nil = run_command(%{trace_ctx: true, actions: [@done], frame: {:ok, @frame}})
    settle_receive({:ctx, false, [], 1})
    settle_receive({:event, ^pid_nil, %{type: "done"}})
    stop(pid_nil)

    # ax_mode: "off" -> always false even if frame carries empty AX.
    pid_off =
      run_command(%{trace_ctx: true, ax_mode: "off", actions: [@done], frame: {:ok, empty_full}})

    settle_receive({:ctx, false, [], 1})
    settle_receive({:event, ^pid_off, %{type: "done"}})
    stop(pid_off)
  end

  test "recent_commands retains last 3 structured action summaries without raw command text and isolates logs and handoff" do
    secret_text = "red-secret"
    secret_url = "https://u:pw@example.org/secret-path!"
    snapped = Map.put(@posted, "snapped_ax", %{"role" => "button", "label" => "SECRET-LBL"})
    scroll = %{"type" => "scroll", "x" => 500, "y" => 500, "dx" => 0, "dy" => 400}

    actions = [
      # Cmd 1: 4 actions (kept last 3: open_url origin, type len/submit, snapped click)
      scroll,
      %{"type" => "open_url", "url" => secret_url},
      %{"type" => "type", "text" => secret_text, "submit" => true},
      Map.merge(@click, %{"done" => true, "say" => "OK"}),
      # Speculation for Cmd 2 (consumed by prefetch)
      @done,
      # Cmd 2: 0-action failure -> NOT added to recent_commands
      {:error, :unsupported_action},
      # Cmd 3: 1 posted action then failure -> added with error outcome
      %{"type" => "key", "key" => "cmd+k"},
      {:error, :unsupported_action},
      # Cmd 4: terminal open_app
      %{"type" => "open_app", "name" => "Notes", "done" => true, "say" => "Opened"},
      # Cmd 5: terminal scroll -> rolls out Cmd 1 (cap 3)
      Map.merge(scroll, %{"done" => true, "say" => "Scrolled"}),
      # Cmd 6: 0-action done -> NOT added; Cmd 7: handoff
      @done,
      %{@handoff | "reason" => "multi_file", "summary" => "Leaked summary"}
    ]

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        pid =
          start(%{
            trace_ctx: true,
            actions: actions,
            receipts: [@posted, @posted, @posted, snapped, @posted, @posted, @posted]
          })

        settle_receive({:event, ^pid, %{type: "session.started"} = started})
        settle_receive({:event, ^pid, %{state: "idle"}})
        refute inspect(started) =~ "recent_commands"

        # Cmd 1 speaks raw secret URL & secret text
        Session.command(pid, "c1", "Open https://example.org/secret-path! and Type red-secret")
        for step <- 1..4, do: settle_receive({:ctx, false, [], ^step})
        settle_receive({:event, ^pid, %{type: "done", command_id: "c1"}})
        settle_receive({:event, ^pid, %{state: "idle"}})

        # Speculation after Cmd 1 receives only structured sanitized fields (zero raw command text/secrets)
        settle_after(200)
        settle_receive({:frame, _})
        Session.prefetch(pid, "Type red-secret")
        settle_receive({:ctx, false, [spec_r1], 1})
        assert spec_r1.outcome == "done"
        refute Map.has_key?(spec_r1, :command)

        assert spec_r1.actions == [
                 %{action: "open_url", outcome: "posted", url: "https://example.org"},
                 %{action: "type", outcome: "posted", submit: true, typed_len: 10},
                 %{action: "click", outcome: "posted", target: "button"}
               ]

        refute inspect(spec_r1) =~
                 ~r/secret-path|red-secret|SECRET-LBL|u:pw|typed_inputs|Open https/

        # Cmd 2 (different text so speculation discarded, fails with 0 actions -> not recorded)
        Session.command(pid, "c2", "Type another-secret-cmd")
        settle_receive({:ctx, false, [^spec_r1], 1})
        settle_receive({:event, ^pid, %{code: "unsupported_action", command_id: "c2"}})
        settle_receive({:event, ^pid, %{state: "idle"}})

        # Cmd 3 (still sees only Cmd 1; executes key then fails -> recorded)
        Session.command(pid, "c3", "Press shortcut")
        settle_receive({:ctx, false, [^spec_r1], 1})
        settle_receive({:ctx, false, [^spec_r1], 2})
        settle_receive({:event, ^pid, %{code: "unsupported_action", command_id: "c3"}})
        settle_receive({:event, ^pid, %{state: "idle"}})

        # Cmd 4 (open_app terminal)
        Session.command(pid, "c4", "Open notes")
        settle_receive({:ctx, false, [^spec_r1, r3], 1})

        assert r3 == %{
                 actions: [%{action: "key", key: "cmd+k", outcome: "posted"}],
                 outcome: "unsupported_action"
               }

        settle_receive({:event, ^pid, %{type: "done", command_id: "c4"}})
        settle_receive({:event, ^pid, %{state: "idle"}})

        # Cmd 5 (scroll terminal -> cap 3 evicts Cmd 1)
        Session.command(pid, "c5", "Scroll more")
        settle_receive({:ctx, false, [^spec_r1, ^r3, r4], 1})

        assert r4 == %{
                 actions: [%{action: "open_app", name: "Notes", outcome: "posted"}],
                 outcome: "done"
               }

        settle_receive({:event, ^pid, %{type: "done", command_id: "c5"}})
        settle_receive({:event, ^pid, %{state: "idle"}})

        # Cmd 6 (0-action done -> not recorded)
        Session.command(pid, "c6", "Nothing to do")
        settle_receive({:ctx, false, [^r3, ^r4, r5], 1})

        assert r5 == %{
                 actions: [%{action: "scroll", dx: 0, dy: 400, outcome: "posted"}],
                 outcome: "done"
               }

        settle_receive({:event, ^pid, %{type: "done", command_id: "c6"}})
        settle_receive({:event, ^pid, %{state: "idle"}})

        # Cmd 7 still sees [r3, r4, r5] and handoff is forced private_ui redacted without recent_commands
        Session.command(pid, "c7", "Delegate")
        settle_receive({:ctx, false, [^r3, ^r4, ^r5], 1})
        settle_receive({:delegate, _, 1, req})
        settle_receive({:event, ^pid, %{type: "handoff"} = event})
        assert req.reason == "complex"
        assert req.summary == "Handed off to Worker"
        refute_received :recent_leak

        refute inspect({req, event}) =~
                 ~r/secret-path|red-secret|another-secret-cmd|recent_commands/
      end)

    refute log =~ ~r/secret-path|red-secret|another-secret-cmd|recent_commands/

    # Cancelled command is not recorded into recent_commands, and speculation receives step: 1 + ax_empty?
    empty_full = ax_frame(11, "full", nil, [])
    pid2 = start(%{trace_ctx: true, frame: {:ok, empty_full}, actions: [:block, :block, @done]})
    settle_receive({:frame, _})
    settle_after(100)
    Session.prefetch(pid2, "Click")
    settle_receive({:ctx, true, [], 1})
    settle_receive({:model, _, "Click", []})
    Session.command(pid2, "c-cancel", "Cancel me")
    settle_receive({:ctx, true, [], 1})
    settle_receive({:model, _, "Cancel me", []})
    Session.cancel_command(pid2)
    settle_receive({:event, ^pid2, %{state: "idle"}})
    Session.command(pid2, "c-after", "After cancel")
    settle_receive({:ctx, true, [], 1})
    settle_receive({:event, ^pid2, %{type: "done", command_id: "c-after"}})
    stop(pid2)
  end

  test "high-frequency interim drafts keep one in-flight speculation, follow up with only the latest draft, and still yield to a confirmed command" do
    # 1) Rapid interims overwrite a single pending slot and follow up once on completion (success or failure).
    for finish_msg <- [{:return, @click}, :resume] do
      pid = warm([:block, @click], "Open")
      settle_receive({:model, first, "Open", []})
      Session.prefetch(pid, "Open S")
      Session.prefetch(pid, "Open Se")
      Session.prefetch(pid, "Open Settings")
      settle()
      assert Proc.alive?(first)
      refute_received {:model, _, _, _}
      Proc.send(first, finish_msg)
      settle_receive({:model, _, "Open Settings", []})
      refute_received {:model, _, "Open S", _}
      refute_received {:model, _, "Open Se", _}
      Session.command(pid, "c1", "Open Settings")
      settle_receive({:event, ^pid, %{type: "step", speculated: true, frame_source: "prefetch"}})
      stop(pid)
    end

    # 2) Reverting draft to the in-flight normalized text clears pending_draft so no redundant rerun happens.
    pid2 = warm([:block, @done], "Open")
    settle_receive({:model, m2, "Open", []})
    Session.prefetch(pid2, "Open Settings")
    Session.prefetch(pid2, "OPEN!")
    Proc.send(m2, {:return, @click})
    settle()
    refute_received {:model, _, _, _}
    stop(pid2)

    # 3) Confirmed command immediately interrupts mismatched in-flight speculation instead of waiting.
    pid3 = warm([:block, @done], "Open")
    settle_receive({:model, m3, "Open", []})
    ref = watch_worker(m3)
    Session.prefetch(pid3, "Open Settings")
    Session.command(pid3, "c3", "Open Settings")
    settle_receive({:DOWN, ^ref, :process, ^m3, :killed})
    settle_receive({:model, _, "Open Settings", []})
    settle_receive({:event, ^pid3, %{type: "done", command_id: "c3"}})
    stop(pid3)
  end

  test "protocol validates single-WS audio frames and clamps right/bottom screen point edges strictly inside the crop" do
    base_start = %{"type" => "session.start", "device_id" => "d1", "environment" => "desktop"}
    assert {:ok, _} = Protocol.client(Jason.encode!(base_start))
    assert {:ok, _} = Protocol.client(Jason.encode!(Map.put(base_start, "audio", nil)))

    assert {:ok, _} =
             Protocol.client(
               Jason.encode!(Map.put(base_start, "audio", %{"format" => "pcm16_16k"}))
             )

    for bad_audio <- [
          %{},
          %{"format" => "opus"},
          %{"format" => "pcm16_16k", "extra" => 1},
          true,
          "pcm16_16k"
        ] do
      assert :error = Protocol.client(Jason.encode!(Map.put(base_start, "audio", bad_audio)))
    end

    id128 = String.duplicate("a", 128)
    id129 = String.duplicate("a", 129)

    for type <- ~w(audio.begin audio.end) do
      assert {:ok, %{"command_id" => ^id128}} =
               Protocol.client(Jason.encode!(%{"type" => type, "command_id" => id128}))

      for bad_id <- [nil, "", "   ", id129, 123] do
        assert :error = Protocol.client(Jason.encode!(%{"type" => type, "command_id" => bad_id}))
      end
    end

    assert {:ok, _} = Protocol.client(Jason.encode!(%{"type" => "audio.cancel"}))

    assert {:ok, _} =
             Protocol.client(Jason.encode!(%{"type" => "audio.cancel", "command_id" => nil}))

    assert {:ok, _} =
             Protocol.client(Jason.encode!(%{"type" => "audio.cancel", "command_id" => id128}))

    for bad_id <- ["", "  ", id129, 42] do
      assert :error =
               Protocol.client(Jason.encode!(%{"type" => "audio.cancel", "command_id" => bad_id}))
    end

    # Right/bottom screen-point edge [0, w]/[0, h] clamps strictly inside [ox, ox+cw) x [oy, oy+ch)
    # while preserving interior linearity and closed-interval from_screen_point rect bounds.
    neg_5k = %{
      @frame
      | "crop_origin_pt" => %{"x" => -4800, "y" => -800},
        "crop_size_pt" => %{"width" => 2560, "height" => 1440}
    }

    tiny = %{
      @frame
      | "crop_origin_pt" => %{"x" => 10, "y" => 20},
        "crop_size_pt" => %{"width" => 0.0004, "height" => 0.0004}
    }

    for f <- [@frame, neg_5k, tiny],
        {space, w, h} <- [{:pixel, 1280, 720}, {:normalized_1000, 1000, 1000}] do
      %{"x" => ox, "y" => oy} = f["crop_origin_pt"]
      %{"width" => cw, "height" => ch} = f["crop_size_pt"]

      assert {:ok, {px, py}} = Protocol.to_screen_point(w, h, space, f)
      assert px >= ox and px < ox + cw
      assert py >= oy and py < oy + ch
      assert {:error, :bounds} = Protocol.to_screen_point(w + 1, h, space, f)
      assert {:error, :bounds} = Protocol.to_screen_point(w, h + 1, space, f)
      assert {:ok, {^w, ^h}} = Protocol.from_screen_point(ox + cw, oy + ch, space, f)
    end
  end

  test "speculative prefetch fires deduplicated unlinked point(x, y) only for coordinate actions while idle" do
    # 1) Coordinate actions fire point(x, y) with zero client events; same point dedupes across follow-up draft, new point re-aims.
    typed_xy = %{"type" => "type", "x" => 250, "y" => 500, "text" => "hi", "submit" => true}
    click_b = %{"type" => "click", "x" => 250, "y" => 500}

    pid = warm([:block, @click, typed_xy], "Open")
    settle_receive({:model, m1, "Open", []})
    Session.prefetch(pid, "Open Settings")
    Proc.send(m1, {:return, @click})

    settle_receive(
      {:point,
       %{
         action_id: id1,
         action: %{"type" => "point", "x" => 680.0, "y" => 305.0},
         expected_frame_seq: 11,
         expected_geom_gen: 7,
         anchor_window_id: 42
       }}
    )

    assert is_binary(id1)
    settle_receive({:model, _, "Open Settings", []})
    settle()
    refute_received {:point, _}
    refute_received {:act, _}
    refute_received {:event, ^pid, _}

    Session.prefetch(pid, "Type hi")
    settle_receive({:model, _, "Type hi", []})

    settle_receive(
      {:point,
       %{
         action: %{"type" => "point", "x" => 280.0, "y" => 530.0},
         expected_frame_seq: 11,
         expected_geom_gen: 7
       }}
    )

    refute_received {:event, ^pid, _}
    stop(pid)

    # 2) Non-coordinate actions never fire point.
    for action <- [
          %{"type" => "key", "key" => "cmd+k"},
          %{"type" => "open_app", "name" => "Notes"},
          %{"type" => "system", "action" => "mute"},
          %{"type" => "type", "text" => "hello"},
          %{"type" => "zoom", "x" => 0, "y" => 0, "x2" => 500, "y2" => 500}
        ] do
      p = warm([action], "Do it")
      settle_receive({:model, _, "Do it", []})
      settle()
      refute_received {:point, _}
      stop(p)
    end

    # 3) Queued command suppresses point when in-flight speculation resolves.
    pq = warm([:block], "Open")
    settle_receive({:model, mq, "Open", []})
    Session.command(pq, "cq", "Open")
    settle_receive({:event, ^pq, %{state: "observing"}})
    Proc.send(mq, {:return, @click})
    settle_receive({:act, %{action: %{"type" => "click"}}})
    settle_receive({:event, ^pq, %{type: "step", speculated: true}})
    refute_received {:point, _}
    stop(pq)

    # 4) Failed or crashing point never takes down Session.
    for mode <- [:raise, :kill, {:error, :transport_error}] do
      pf =
        start(%{
          point: mode,
          actions: [@click, @done],
          receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
        })

      settle_receive({:frame, _})
      settle_after(100)
      Session.prefetch(pf, "Click")
      settle_receive({:model, _, "Click", []})
      settle_receive({:point, _})
      settle()
      assert Proc.alive?(pf)
      Session.command(pf, "c", "Click")
      settle_receive({:act, %{action: %{"type" => "click"}}})
      settle_receive({:event, ^pf, %{type: "step", speculated: true}})
      stop(pf)
    end

    # 5) In-flight aim_pid is killed on cancel_command, new command, re-aim, and stop.
    for trigger <- [:cancel, :command, :stop, :reaim] do
      ph =
        start(%{
          point: :hold,
          actions: [@click, click_b, @done],
          receipts: [%{"outcome" => "rejected", "reason" => "bounds"}]
        })

      settle_receive({:frame, _})
      settle_after(100)
      Session.prefetch(ph, "First")
      settle_receive({:model, _, "First", []})
      settle_receive({:point, _})
      settle_receive({:holding_point, aim1})
      ref1 = watch_worker(aim1)

      case trigger do
        :cancel ->
          Session.cancel_command(ph)
          settle_receive({:DOWN, ^ref1, :process, ^aim1, :killed})
          stop(ph)

        :command ->
          Session.command(ph, "c", "First")
          settle_receive({:DOWN, ^ref1, :process, ^aim1, :killed})
          settle_receive({:event, ^ph, %{type: "step", speculated: true}})
          stop(ph)

        :stop ->
          stop(ph)
          settle_receive({:DOWN, ^ref1, :process, ^aim1, :killed})

        :reaim ->
          Session.prefetch(ph, "Second")
          settle_receive({:model, _, "Second", []})
          settle_receive({:DOWN, ^ref1, :process, ^aim1, :killed})
          settle_receive({:point, %{action: %{"type" => "point", "x" => 280.0, "y" => 530.0}}})
          settle_receive({:holding_point, aim2})
          ref2 = watch_worker(aim2)
          stop(ph)
          settle_receive({:DOWN, ^ref2, :process, ^aim2, :killed})
      end
    end
  end

  test "effect_changed enters history and step receipt, sets no_effect? for non-scroll pointers, and drops non-booleans" do
    f = fn seq, tag ->
      Map.merge(@frame, %{"frame_seq" => seq, "jpeg_base64" => Base.encode64(tag)})
    end

    scroll = %{"type" => "scroll", "x" => 500, "y" => 250, "dx" => 0, "dy" => 200}
    drag = %{"type" => "drag", "x" => 100, "y" => 100, "x2" => 200, "y2" => 200}

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        pid =
          run_command(%{
            trace_effect: true,
            frames: [
              {:ok, f.(11, "a")},
              {:ok, f.(12, "b")},
              {:ok, f.(13, "c")},
              {:ok, f.(14, "d")},
              {:ok, f.(15, "e")}
            ],
            actions: [@click, drag, scroll, @click, @done],
            receipts: [
              Map.put(@posted, "effect_changed", false),
              Map.put(@posted, "effect_changed", true),
              Map.put(@posted, "effect_changed", false),
              Map.put(@posted, "effect_changed", "private-forged")
            ]
          })

        settle_receive({:effect, false, 0, nil})

        settle_receive(
          {:event, ^pid, %{type: "step", step: 1, receipt: %{"effect_changed" => false}}}
        )

        settle_receive({:effect, true, 0, %{action: "click", effect_changed: false}})

        settle_receive(
          {:event, ^pid, %{type: "step", step: 2, receipt: %{"effect_changed" => true}}}
        )

        settle_receive({:effect, false, 0, %{action: "drag", effect_changed: true}})

        settle_receive(
          {:event, ^pid, %{type: "step", step: 3, receipt: %{"effect_changed" => false}}}
        )

        settle_receive({:effect, false, 0, %{action: "scroll", effect_changed: false}})
        settle_receive({:event, ^pid, %{type: "step", step: 4, receipt: r4}})
        refute Map.has_key?(r4, "effect_changed")
        settle_receive({:effect, false, 0, h4})
        refute Map.has_key?(h4, :effect_changed)
        settle_receive({:event, ^pid, %{type: "done", steps: 4}})
        stop(pid)
      end)

    assert log =~ "effect_changed=false"
    assert log =~ "effect_changed=true"
    refute log =~ "private-forged"
  end

  test "live_control.step logs device_rtt_ms=nil before first heartbeat and monotonic RTT after heartbeat completes" do
    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        pid = start(%{actions: [@done, @done], heartbeat_ms: 37})
        settle_receive({:event, ^pid, %{type: "session.started"}})
        settle_receive({:event, ^pid, %{state: "idle"}})
        settle_receive({:frame, _})

        Session.command(pid, "before-beat", "First")
        settle_receive({:event, ^pid, %{type: "done", command_id: "before-beat"}})
        settle_receive({:event, ^pid, %{state: "idle"}})

        settle_after(2500)
        assert_received :beat
        settle_after(37)

        Session.command(pid, "after-beat", "Second")
        settle_receive({:event, ^pid, %{type: "done", command_id: "after-beat"}})
        stop(pid)
      end)

    lines =
      log
      |> String.split("\n")
      |> Enum.filter(&String.contains?(&1, "live_control.step"))

    assert [first, second] = lines
    assert first =~ "device_rtt_ms=nil "
    assert second =~ "device_rtt_ms=37 "
  end

  test "targeted user.cancel validates command_id and cancels only matching running or queued commands" do
    id128 = String.duplicate("x", 128)
    id129 = String.duplicate("x", 129)
    assert {:ok, _} = Protocol.client(Jason.encode!(%{"type" => "user.cancel"}))

    assert {:ok, _} =
             Protocol.client(Jason.encode!(%{"type" => "user.cancel", "command_id" => nil}))

    assert {:ok, _} =
             Protocol.client(Jason.encode!(%{"type" => "user.cancel", "command_id" => id128}))

    for bad <- ["", "  ", id129, 42] do
      assert :error =
               Protocol.client(Jason.encode!(%{"type" => "user.cancel", "command_id" => bad}))
    end

    # 1) Matching targeted cancel stops cmd1 while non-acting; stale cmd1 does not kill cmd2 or idle prefetch.
    pid = warm([:block, :block, @done], "Prefetch")
    settle_receive({:model, spec, "Prefetch", []})
    Session.cancel_command(pid, "stale-old")
    settle()
    assert Proc.alive?(spec)
    Session.command(pid, "cmd1", "First")
    settle_receive({:model, w1, "First", []})
    ref1 = watch_worker(w1)
    Session.cancel_command(pid, "other")
    settle()
    assert Proc.alive?(w1)
    Session.cancel_command(pid, "cmd1")
    settle_receive({:DOWN, ^ref1, :process, ^w1, :killed})
    settle_receive({:event, ^pid, %{state: "idle", command_id: "cmd1"}})
    Session.command(pid, "cmd2", "Second")
    settle_receive({:frame, _})
    settle_receive({:model, _, "Second", []})
    settle_receive({:event, ^pid, %{type: "done", command_id: "cmd2"}})
    stop(pid)

    # 2) While cmd1 is acting: matching targeted cancel waits for receipt then returns to idle.
    {p2, w2, id2} = holding_act(@terminal_click)
    Session.cancel_command(p2, "cmd-other")
    Session.cancel_command(p2, "first")
    settle()
    refute_received {:event, ^p2, %{state: "idle"}}
    Proc.send(w2, {:release, @posted})
    settle_receive({:event, ^p2, %{type: "step", command_id: "first", action_id: ^id2}})
    settle_receive({:event, ^p2, %{state: "idle", command_id: "first"}})
    refute_received {:event, ^p2, %{type: "done", command_id: "first"}}
    stop(p2)

    # 3) While cmd1 is acting with cmd2 queued in s.pending: stale cancel("first") MUST NOT drop cmd2.
    {p3, w3, _} = holding_act(@terminal_click)
    Session.command(p3, "cmd2", "Second")
    Session.cancel_command(p3, "first")
    settle()
    Proc.send(w3, {:release, @posted})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Second", []})
    settle_receive({:act, _})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Second", [_]})
    settle_receive({:event, ^p3, %{type: "done", command_id: "cmd2"}})
    stop(p3)

    # 4) Single-command monotonicity + receipt barrier: while "first" is acting and "cmd1" is queued,
    #    canceling "cmd1" defers idle until @posted, emits step(first) -> idle(cmd1) -> idle(first),
    #    and never resurrects "first" for step 2.
    {p4, w4, id4} = holding_act(@click)
    settle_receive({:event, ^p4, %{state: "observing"}})
    settle_receive({:event, ^p4, %{state: "acting"}})
    Session.command(p4, "cmd1", "Queued")
    Session.cancel_command(p4, "cmd1")
    settle()
    refute_received {:event, ^p4, %{state: "idle"}}
    Proc.send(w4, {:release, @posted})
    settle()
    assert_received {:event, ^p4, ev4_1}
    assert_received {:event, ^p4, ev4_2}
    assert_received {:event, ^p4, ev4_3}
    assert %{type: "step", command_id: "first", action_id: ^id4} = ev4_1
    assert %{type: "status", state: "idle", step: 0, detail: nil, command_id: "cmd1"} = ev4_2
    assert %{type: "status", state: "idle", step: 0, detail: nil, command_id: "first"} = ev4_3
    refute_received {:event, ^p4, _}
    refute_received {:frame, _}
    refute_received {:model, _, _, _}
    refute_received {:act, _}
    refute_received {:event, ^p4, %{type: "done"}}
    stop(p4)
  end

  test "double-cancel during acting never resurrects A, and replacing A with B emits scoped idle status" do
    # 1) Double-cancel during acting: canceling A and queued B in either order defers idle until @posted,
    #    then emits step(first) -> idle(cmdB) -> idle(first) and never resurrects A for step 2.
    for order <- [:b_then_a, :a_then_b] do
      {p5, w5, id5} = holding_act(@click)
      settle_receive({:event, ^p5, %{state: "observing"}})
      settle_receive({:event, ^p5, %{state: "acting"}})

      if order == :b_then_a do
        Session.command(p5, "cmdB", "Queued B")
        Session.cancel_command(p5, "first")
      else
        Session.cancel_command(p5, "first")
        Session.command(p5, "cmdB", "Queued B")
      end

      Session.cancel_command(p5, "cmdB")
      settle()
      refute_received {:event, ^p5, %{state: "idle"}}
      Proc.send(w5, {:release, @posted})
      settle()
      assert_received {:event, ^p5, ev5_1}
      assert_received {:event, ^p5, ev5_2}
      assert_received {:event, ^p5, ev5_3}
      assert %{type: "step", command_id: "first", action_id: ^id5} = ev5_1
      assert %{type: "status", state: "idle", step: 0, detail: nil, command_id: "cmdB"} = ev5_2
      assert %{type: "status", state: "idle", step: 0, detail: nil, command_id: "first"} = ev5_3
      refute_received {:event, ^p5, _}
      refute_received {:frame, _}
      refute_received {:model, _, _, _}
      refute_received {:act, _}
      refute_received {:event, ^p5, %{type: "done"}}
      stop(p5)
    end

    # 2) Replacing an observing/inferring command A with B emits status(idle, command_id: "A").
    p6 = start(%{actions: [:block, @done]})
    settle_receive({:event, ^p6, %{type: "session.started"}})
    settle_receive({:event, ^p6, %{state: "idle"}})
    settle_receive({:frame, _})
    Session.command(p6, "cmdA", "Wait A")
    settle_receive({:model, _, "Wait A", []})
    Session.command(p6, "cmdB", "Run B")

    settle_receive(
      {:event, ^p6, %{type: "status", state: "idle", step: 0, detail: nil, command_id: "cmdA"}}
    )

    settle_receive({:frame, _})
    settle_receive({:model, _, "Run B", []})
    settle_receive({:event, ^p6, %{type: "done", command_id: "cmdB"}})
    stop(p6)

    # 3) While A is acting: B queued -> C overwrites B -> cancel(C) defers all idle until @posted,
    #    then emits step(first) -> idle(cmdB) -> idle(cmdC) -> idle(first) without running step 2 of A.
    {p7, w7, id7} = holding_act(@click)
    settle_receive({:event, ^p7, %{state: "observing"}})
    settle_receive({:event, ^p7, %{state: "acting"}})
    Session.command(p7, "cmdB", "Queued B")
    Session.command(p7, "cmdC", "Queued C")
    Session.cancel_command(p7, "cmdC")
    settle()
    refute_received {:event, ^p7, %{state: "idle"}}
    Proc.send(w7, {:release, @posted})
    settle()
    assert_received {:event, ^p7, ev7_1}
    assert_received {:event, ^p7, ev7_2}
    assert_received {:event, ^p7, ev7_3}
    assert_received {:event, ^p7, ev7_4}
    assert %{type: "step", command_id: "first", action_id: ^id7} = ev7_1
    assert %{type: "status", state: "idle", step: 0, detail: nil, command_id: "cmdB"} = ev7_2
    assert %{type: "status", state: "idle", step: 0, detail: nil, command_id: "cmdC"} = ev7_3
    assert %{type: "status", state: "idle", step: 0, detail: nil, command_id: "first"} = ev7_4
    refute_received {:event, ^p7, _}
    refute_received {:frame, _}
    refute_received {:model, _, _, _}
    refute_received {:act, _}
    refute_received {:event, ^p7, %{type: "done"}}
    stop(p7)

    # 4) outcome_unknown control: A -> B -> C -> cancel(C) followed by unknown receipt halts with
    #    outcome_unknown and never emits idle(B), idle(C), or idle(A).
    {p8, w8, id8} = holding_act(@click)
    settle_receive({:event, ^p8, %{state: "observing"}})
    settle_receive({:event, ^p8, %{state: "acting"}})
    Session.command(p8, "cmdB", "Queued B")
    Session.command(p8, "cmdC", "Queued C")
    Session.cancel_command(p8, "cmdC")
    settle()
    refute_received {:event, ^p8, %{state: "idle"}}
    Proc.send(w8, {:release, %{"outcome" => "unknown"}})

    settle_receive(
      {:event, ^p8, %{type: "step", action_id: ^id8, receipt: %{"outcome" => "unknown"}}}
    )

    settle_receive({:event, ^p8, %{code: "outcome_unknown"}})
    settle_receive(:closed)
    refute_received {:event, ^p8, %{state: "idle"}}
    refute_received {:act, _}
    refute_received {:event, ^p8, %{type: "done"}}

    # 5) Rejected command (duplicate_command_id) during acting never sets cancel_current; A continues step 2.
    {p9, w9, _} = holding_act(@click)
    Session.command(p9, "first", "Duplicate")

    settle_receive(
      {:event, ^p9, %{type: "error", code: "duplicate_command_id", command_id: "first"}}
    )

    Proc.send(w9, {:release, @posted})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", [_]})
    settle_receive({:act, _})
    settle_receive({:event, ^p9, %{type: "done", command_id: "first"}})
    settle_receive({:event, ^p9, %{type: "status", state: "idle"} = done_idle})
    refute Map.has_key?(done_idle, :command_id)
    stop(p9)
  end

  test "detect_cycle covers periods 1..12 with default args and session breaks loops without false positives on scrolling" do
    for p <- 1..12 do
      unit = for i <- 1..p, do: {:act, i}
      reps = max(2, div(6 + p - 1, p))
      sigs = List.flatten(List.duplicate(unit, reps))
      assert Session.detect_cycle(sigs) == p
      assert Session.detect_cycle(Enum.drop(sigs, 1)) == 0
    end

    # Period 1: same click on identical static frame stops at 6 steps
    p1 =
      run_command(%{actions: List.duplicate(@click, 12), receipts: List.duplicate(@posted, 12)})

    for _ <- 1..6, do: settle_receive({:model, _, _, _})
    settle_receive({:event, ^p1, %{code: "max_steps"}})
    stop(p1)
    refute_received {:model, _, _, _}

    # Period 2: A <-> B oscillation on static frame stops at 6 steps
    click_b = %{"type" => "click", "x" => 200, "y" => 300}
    ab = Enum.flat_map(1..6, fn _ -> [@click, click_b] end)
    p2 = run_command(%{actions: ab, receipts: List.duplicate(@posted, 12)})
    for _ <- 1..6, do: settle_receive({:model, _, _, _})
    settle_receive({:event, ^p2, %{code: "max_steps"}})
    stop(p2)
    refute_received {:model, _, _, _}

    # Period 3: A -> B -> C oscillation on static frame stops at 6 steps (2 repeats)
    click_c = %{"type" => "click", "x" => 300, "y" => 400}
    abc = Enum.flat_map(1..4, fn _ -> [@click, click_b, click_c] end)
    p3 = run_command(%{actions: abc, receipts: List.duplicate(@posted, 12)})
    for _ <- 1..6, do: settle_receive({:model, _, _, _})
    settle_receive({:event, ^p3, %{code: "max_steps"}})
    stop(p3)
    refute_received {:model, _, _, _}

    # Period 4: A -> B -> C -> D oscillation on static frame stops at 8 steps (2 repeats)
    click_d = %{"type" => "click", "x" => 400, "y" => 500}
    abcd = Enum.flat_map(1..3, fn _ -> [@click, click_b, click_c, click_d] end)
    p4_loop = run_command(%{actions: abcd, receipts: List.duplicate(@posted, 12)})
    for _ <- 1..8, do: settle_receive({:model, _, _, _})
    settle_receive({:event, ^p4_loop, %{code: "max_steps"}})
    stop(p4_loop)
    refute_received {:model, _, _, _}

    # Period 5: A -> B -> C -> D -> E oscillation on static frame stops at 10 steps (2 repeats)
    click_e = %{"type" => "click", "x" => 500, "y" => 600}
    abcde = Enum.flat_map(1..3, fn _ -> [@click, click_b, click_c, click_d, click_e] end)
    p5_loop = run_command(%{actions: abcde, receipts: List.duplicate(@posted, 15)})
    for _ <- 1..10, do: settle_receive({:model, _, _, _})
    settle_receive({:event, ^p5_loop, %{code: "max_steps"}})
    stop(p5_loop)
    refute_received {:model, _, _, _}

    # Repeated scroll with changing frames makes progress -> NEVER trips loop breaker
    scroll = %{"type" => "scroll", "x" => 500, "y" => 500, "dx" => 0, "dy" => 300}

    scroll_frames =
      for i <- 1..9 do
        {:ok, Map.put(@frame, "jpeg_base64", Base.encode64("scrolled-#{i}"))}
      end

    p4 =
      run_command(%{
        frames: scroll_frames,
        actions: List.duplicate(scroll, 7) ++ [@done],
        receipts: List.duplicate(@posted, 7)
      })

    for _ <- 1..8, do: settle_receive({:model, _, _, _})
    settle_receive({:event, ^p4, %{type: "done", steps: 7}})
    stop(p4)

    # Repeated system actions (e.g. volume_up x6 on static screen) are exempt from loop breaker
    vol = %{"type" => "system", "action" => "volume_up"}

    p5 =
      run_command(%{
        actions: List.duplicate(vol, 6) ++ [@done],
        receipts: List.duplicate(@posted, 6)
      })

    for _ <- 1..7, do: settle_receive({:model, _, _, _})
    settle_receive({:event, ^p5, %{type: "done", steps: 6}})
    stop(p5)
  end

  test "terminal coordinate clicks verify effect_changed while deterministic terminal actions skip post-frame" do
    # 1) Terminal click with effect_changed: false continues loop with no_effect?: true
    no_effect = Map.put(@posted, "effect_changed", false)
    with_effect = Map.put(@posted, "effect_changed", true)

    p1 =
      run_command(%{
        actions: [@terminal_click, @terminal_click],
        receipts: [no_effect, with_effect],
        trace_effect: true
      })

    settle_receive({:effect, false, 0, nil})
    settle_receive({:act, %{action: %{"type" => "click"}, return_frame_after_ms: 80}})
    settle_receive({:effect, true, _, %{action: "click", effect_changed: false}})
    settle_receive({:act, %{action: %{"type" => "click"}, return_frame_after_ms: 80}})
    settle_receive({:event, ^p1, %{type: "done", steps: 2, say: "Clicked"}})
    stop(p1)

    # 2) Deterministic terminal actions (open_app, system, key, scroll, type) omit return_frame_after_ms
    for action <- [
          %{"type" => "open_app", "name" => "Safari", "done" => true, "say" => "Opened"},
          %{"type" => "system", "action" => "volume_up", "done" => true, "say" => "Louder"},
          %{"type" => "key", "key" => "cmd+k", "done" => true, "say" => "Pressed"},
          %{
            "type" => "scroll",
            "x" => 500,
            "y" => 250,
            "dx" => 0,
            "dy" => 200,
            "done" => true,
            "say" => "Scrolled"
          },
          %{"type" => "type", "text" => "hi", "submit" => true, "done" => true, "say" => "Typed"}
        ] do
      p = run_command(%{actions: [action]})
      settle_receive({:act, payload})
      refute Map.has_key?(payload, :return_frame_after_ms)
      settle_receive({:event, ^p, %{type: "done", steps: 1}})
      stop(p)
    end
  end

  test "OCR text role is whitelisted, keeps ax_empty? false, and never sends ax_base_seq or persists across steps" do
    text_node = %{
      "id" => 1,
      "role" => "text",
      "rect_pt" => %{"x" => 120, "y" => 140, "width" => 90, "height" => 22},
      "enabled" => true,
      "focused" => false,
      "label" => "发送消息"
    }

    ocr_full = ax_frame(11, "full", nil, [text_node])
    empty_full = ax_frame(12, "full", nil, [])
    ocr_full_2 = ax_frame(13, "full", nil, [text_node])
    nil_frame = Map.put(@frame, "frame_seq", 14)
    ocr_full_3 = ax_frame(15, "full", nil, [text_node])
    unchanged_with_seq = ax_frame(16, "unchanged", 15, [])
    ocr_full_4 = ax_frame(17, "full", nil, [text_node])
    unchanged_nil_base = ax_frame(18, "unchanged", nil, [])

    pid =
      run_command(%{
        trace_ax: true,
        trace_ctx: true,
        actions: List.duplicate(@click, 7) ++ [@done],
        receipts: List.duplicate(@posted, 7),
        frames: [
          {:ok, ocr_full},
          {:ok, empty_full},
          {:ok, ocr_full_2},
          {:ok, nil_frame},
          {:ok, ocr_full_3},
          {:ok, unchanged_with_seq},
          {:ok, ocr_full_4},
          {:ok, unchanged_nil_base}
        ]
      })

    # Step 1: OCR text node accepted with label preserved, ax_empty? == false.
    settle_receive(
      {:ax, %{seq: 11, nodes: %{1 => %{"role" => "text", "label" => "发送消息"}}}, 0, nil}
    )

    settle_receive({:hints, nil, [%{"role" => "text", "label" => "发送消息"}], nil})
    settle_receive({:ctx, false, [], 1})

    # Action 1 & Frame 2 MUST NOT send ax_base_seq when ax_state is OCR-only.
    settle_receive({:act, act1})
    refute Map.has_key?(act1, :ax_base_seq)
    settle_receive({:frame, req2})
    refute Map.has_key?(req2, :ax_base_seq)

    # Step 2: Frame 2 sends full empty snapshot (mode: "full", base_seq: nil, upsert: []) -> ax_empty? == true.
    settle_receive({:ax, %{seq: 12, nodes: %{}}, _, _})
    settle_receive({:hints, nil, [], nil})
    settle_receive({:ctx, true, [], 2})

    # Step 3: OCR full again -> accepted, ax_empty? == false.
    settle_receive({:ax, %{seq: 13, nodes: %{1 => %{"role" => "text", "label" => "发送消息"}}}, _, _})
    settle_receive({:hints, nil, [%{"role" => "text", "label" => "发送消息"}], nil})
    settle_receive({:ctx, false, [], 3})

    # Step 4: Frame 4 omits ax -> keep_ax? is false for OCR-only state, so old OCR nodes are dropped.
    settle_receive({:ax, nil, _, _})
    settle_receive({:hints, nil, [], nil})
    settle_receive({:ctx, false, [], 4})

    # Step 5: OCR full again.
    settle_receive({:ax, %{seq: 15, nodes: %{1 => %{"role" => "text", "label" => "发送消息"}}}, _, _})
    settle_receive({:hints, nil, [%{"role" => "text", "label" => "发送消息"}], nil})
    settle_receive({:ctx, false, [], 5})

    # Step 6: mode: "unchanged" referencing seq 15 -> rebuild clears old OCR nodes & ax_empty? == true.
    settle_receive({:ax, %{seq: 16, nodes: %{}}, _, _})
    settle_receive({:hints, nil, [], nil})
    settle_receive({:ctx, true, [], 6})

    # Step 7: OCR full again.
    settle_receive({:ax, %{seq: 17, nodes: %{1 => %{"role" => "text", "label" => "发送消息"}}}, _, _})
    settle_receive({:hints, nil, [%{"role" => "text", "label" => "发送消息"}], nil})
    settle_receive({:ctx, false, [], 7})

    # Step 8: legacy daemon mode: "unchanged" with base_seq: nil after OCR -> clears old OCR nodes & ax_empty? == true.
    settle_receive({:ax, %{seq: 18, nodes: %{}}, _, _})
    settle_receive({:hints, nil, [], nil})
    settle_receive({:ctx, true, [], 8})

    settle_receive({:event, ^pid, %{type: "done", steps: 7}})
    stop(pid)
  end

  test "protocol validates key.repeat, conditional wait, bounded batch, duplicate step keys, and batch projection" do
    # key.repeat
    assert {:ok, %{"type" => "key", "key" => "down"}} =
             Protocol.action(~s({"type":"key","key":"down"}))

    assert {:ok, %{"type" => "key", "key" => "down", "repeat" => 5}} =
             Protocol.action(~s({"type":"key","key":"down","repeat":5}))

    for bad <- [
          ~s({"type":"key","key":"down","repeat":0}),
          ~s({"type":"key","key":"down","repeat":21}),
          ~s({"type":"key","key":"down","repeat":true}),
          ~s({"type":"key","key":"down","repeat":1.5})
        ] do
      assert {:error, :invalid_action} = Protocol.action(bad)
    end

    # conditional wait & mutual exclusion with ms
    assert {:ok, %{"type" => "wait", "ms" => 2000}} =
             Protocol.action(~s({"type":"wait","ms":5000}))

    assert {:ok, %{"type" => "wait", "until" => "screen_changed", "timeout_ms" => 1500}} =
             Protocol.action(~s({"type":"wait","until":"screen_changed"}))

    assert {:ok,
            %{"type" => "wait", "until" => "ax_contains", "text" => "Saved", "timeout_ms" => 100}} =
             Protocol.action(
               ~s({"type":"wait","until":"ax_contains","text":"Saved","timeout_ms":10})
             )

    assert {:ok,
            %{"type" => "wait", "until" => "ax_absent", "text" => "Loading", "timeout_ms" => 2000}} =
             Protocol.action(
               ~s({"type":"wait","until":"ax_absent","text":"Loading","timeout_ms":9000})
             )

    too_long = String.duplicate("x", 129)

    for bad <- [
          ~s({"type":"wait"}),
          ~s({"type":"wait","ms":100,"until":"screen_changed"}),
          ~s({"type":"wait","ms":100,"timeout_ms":500}),
          ~s({"type":"wait","until":"screen_changed","text":"x"}),
          ~s({"type":"wait","until":"ax_contains"}),
          ~s({"type":"wait","until":"ax_contains","text":"  "}),
          ~s({"type":"wait","until":"ax_contains","text":"#{too_long}"}),
          ~s({"type":"wait","until":"screen_changed","timeout_ms":true})
        ] do
      assert {:error, :invalid_action} = Protocol.action(bad)
    end

    # bounded batch (1..6 steps, OrderedObject duplicate key rejection, no nesting/done/say)
    raw_batch =
      ~s({"type":"batch","done":true,"say":"All set","steps":[{"type":"click","x":500,"y":500},{"type":"wait","until":"screen_changed","timeout_ms":600},{"type":"key","key":"down","repeat":3}]})

    assert {:ok,
            %{"type" => "batch", "done" => true, "say" => "All set", "steps" => [s1, s2, s3]} =
              batch} =
             Protocol.action(raw_batch)

    assert is_map(s1) and not is_struct(s1)
    assert s2 == %{"type" => "wait", "until" => "screen_changed", "timeout_ms" => 600}
    assert s3 == %{"type" => "key", "key" => "down", "repeat" => 3}

    # project recursively projects batch steps and rejects out-of-bounds step
    assert {:ok, %{"steps" => [p1, _, _]}} = Protocol.project(batch, :normalized_1000, @frame)
    assert_in_delta p1["x"], 680.0, 0.01
    assert_in_delta p1["y"], 530.0, 0.01

    oob_batch = %{"type" => "batch", "steps" => [%{"type" => "click", "x" => 1200, "y" => 100}]}
    assert {:error, :bounds} = Protocol.project(oob_batch, :normalized_1000, @frame)

    seven_steps =
      Jason.encode!(%{
        "type" => "batch",
        "steps" => List.duplicate(%{"type" => "key", "key" => "tab"}, 7)
      })

    assert {:ok, %{"type" => "batch", "steps" => [%{"type" => "click"}, %{"type" => "open_app"}]}} =
             Protocol.action(
               ~s({"type":"batch","steps":[{"type":"click","x":10,"y":20},{"type":"open_app","name":"Notes"}]})
             )

    for bad <- [
          ~s({"type":"batch","steps":[]}),
          seven_steps,
          ~s({"type":"batch","steps":[{"type":"batch","steps":[{"type":"key","key":"tab"}]}]}),
          ~s({"type":"batch","steps":[{"type":"done","say":"no"}]}),
          ~s({"type":"batch","steps":[{"type":"handoff","reason":"complex","summary":"x"}]}),
          ~s({"type":"batch","steps":[{"type":"zoom","x":0,"y":0,"x2":10,"y2":10}]}),
          ~s({"type":"batch","steps":[{"type":"click","x":10,"y":20,"done":true}]}),
          ~s({"type":"batch","steps":[{"type":"click","x":10,"x":20,"y":30}]}),
          ~s({"type":"batch","say":"nope","steps":[{"type":"key","key":"tab"}]}),
          ~s({"type":"batch","steps":[{"type":"open_app","name":"Notes"},{"type":"type","text":"hi"}]}),
          ~s({"type":"batch","steps":[{"type":"open_url","url":"https://example.com"},{"type":"key","key":"return"}]})
        ] do
      assert {:error, :invalid_action} = Protocol.action(bad)
    end
  end

  test "session routes conditional wait via act, redacts batch PII, collects typed_inputs, and prevents done on partial batch" do
    batch_action = %{
      "type" => "batch",
      "done" => true,
      "say" => "Submitted",
      "steps" => [
        %{"type" => "click", "x" => 100, "y" => 200},
        %{"type" => "type", "text" => "secret-payload", "submit" => false},
        %{"type" => "wait", "until" => "ax_contains", "text" => "Confirm", "timeout_ms" => 800}
      ]
    }

    open_url_batch = %{
      "type" => "batch",
      "steps" => [
        %{"type" => "key", "key" => "cmd+l"},
        %{"type" => "open_url", "url" => "https://secret.example.com/private"}
      ]
    }

    assert {:ok, _} = Protocol.action(Jason.encode!(batch_action))
    assert {:ok, _} = Protocol.action(Jason.encode!(open_url_batch))

    cond_wait = %{"type" => "wait", "until" => "screen_changed", "timeout_ms" => 500}
    handoff = %{"type" => "handoff", "reason" => "complex", "summary" => "Follow up"}

    partial_receipt = %{
      "outcome" => "posted",
      "reason" => "wait_timeout",
      "post_action_ts_ms" => 99,
      "completed_steps" => 2,
      "total_steps" => 3
    }

    wait_receipt = %{"outcome" => "posted", "post_action_ts_ms" => 99}

    full_batch_receipt = %{
      "outcome" => "posted",
      "post_action_ts_ms" => 99,
      "completed_steps" => 2,
      "total_steps" => 2
    }

    pid =
      run_command(%{
        actions: [batch_action, cond_wait, open_url_batch, handoff],
        receipts: [partial_receipt, wait_receipt, full_batch_receipt]
      })

    # 1. Batch always requests return_frame_after_ms: 80 even when done: true
    settle_receive({:act, act1})
    assert act1.action["type"] == "batch"
    assert act1.return_frame_after_ms == 80

    # Step event MUST redact text/url/name/key from every batch sub-step and carry completed_steps/total_steps
    settle_receive(
      {:event, ^pid, %{type: "step", step: 1, action: step1_action, receipt: step1_receipt}}
    )

    assert step1_action["type"] == "batch"

    assert Enum.all?(step1_action["steps"], fn s ->
             not Map.has_key?(s, "text") and not Map.has_key?(s, "url") and
               not Map.has_key?(s, "name") and not Map.has_key?(s, "key")
           end)

    assert step1_receipt["completed_steps"] == 2
    assert step1_receipt["total_steps"] == 3
    assert step1_receipt["reason"] == "wait_timeout"

    # Partial batch MUST NOT emit done; continues to step 2 (standalone conditional wait via act)
    refute_received {:event, ^pid, %{type: "done"}}

    settle_receive({:act, act2})
    assert act2.action == cond_wait

    settle_receive(
      {:event, ^pid,
       %{type: "step", step: 2, action: %{"type" => "wait", "until" => "screen_changed"}}}
    )

    # Step 3: valid batch with open_url in final step also redacts key/url
    settle_receive({:act, act3})
    assert act3.action["type"] == "batch"

    settle_receive({:event, ^pid, %{type: "step", step: 3, action: step3_action}})

    assert Enum.all?(step3_action["steps"], fn s ->
             not Map.has_key?(s, "url") and not Map.has_key?(s, "key")
           end)

    # Handoff receives typed_inputs collected from executed batch sub-steps (type + open_url, NOT wait.text)
    settle_receive({:delegate, _, _, req})
    assert "secret-payload" in req.typed_inputs
    assert "https://secret.example.com/private" in req.typed_inputs
    refute "Confirm" in req.typed_inputs
    settle_receive({:event, ^pid, %{type: "handoff"}})
  end

  test "partial batch excludes unexecuted steps from typed_inputs and conditional wait requires exact transcript match" do
    # 1. Partial batch (completed_steps: 1 of 3) must NOT include step 2's unexecuted type text in typed_inputs
    batch = %{
      "type" => "batch",
      "steps" => [
        %{"type" => "type", "text" => "executed-text", "submit" => false},
        %{"type" => "wait", "until" => "ax_contains", "text" => "Ready", "timeout_ms" => 500},
        %{"type" => "type", "text" => "unexecuted-secret", "submit" => true}
      ]
    }

    partial_receipt = %{
      "outcome" => "posted",
      "reason" => "wait_timeout",
      "post_action_ts_ms" => 99,
      "completed_steps" => 1,
      "total_steps" => 3
    }

    pid =
      run_command(%{
        actions: [batch, @handoff],
        receipts: [partial_receipt]
      })

    settle_receive({:delegate, _, _, req})
    assert req.typed_inputs == ["executed-text"]
    settle_receive({:event, ^pid, %{type: "handoff"}})

    # 2. Conditional wait requires exact trimmed match in confirmed/2 (case/punct difference rejects speculation)
    cond_wait = %{
      "type" => "wait",
      "until" => "ax_contains",
      "text" => "Save",
      "timeout_ms" => 500
    }

    pid2 =
      start(%{
        actions: [cond_wait, cond_wait, @done, cond_wait, @done],
        receipts: [@posted, @posted]
      })

    settle_receive({:event, ^pid2, %{type: "session.started"}})
    settle_receive({:event, ^pid2, %{type: "status", state: "idle"}})
    settle_receive({:frame, _})
    settle_after(100)

    Session.prefetch(pid2, "Wait for save")
    settle_receive({:model, _, "Wait for save", []})

    # Normalized match ("wait for save!") must NOT speculate for conditional wait
    Session.command(pid2, "c-loose", "wait for save!")
    settle_receive({:model, _, "wait for save!", []})
    settle_receive({:event, ^pid2, %{type: "step", command_id: "c-loose", speculated: false}})
    settle_receive({:event, ^pid2, %{type: "done", command_id: "c-loose"}})
    settle_receive({:event, ^pid2, %{type: "status", state: "idle"}})

    # Exact trimmed match ("Wait for save") DOES speculate
    Session.prefetch(pid2, "Wait for save")
    settle_receive({:model, _, "Wait for save", []})
    Session.command(pid2, "c-exact", "  Wait for save  ")
    settle_receive({:event, ^pid2, %{type: "step", command_id: "c-exact", speculated: true}})
    settle_receive({:event, ^pid2, %{type: "done", command_id: "c-exact"}})
    stop(pid2)
  end

  defmodule CancelDevicePort do
    @behaviour SalixVoice.LiveControl.DevicePort
    @impl true
    def open(s, opts), do: FakeDevicePort.open(s, opts)
    @impl true
    def frame_req(s, opts), do: FakeDevicePort.frame_req(s, opts)
    @impl true
    def act(s, payload), do: FakeDevicePort.act(s, payload)
    @impl true
    def heartbeat(s), do: FakeDevicePort.heartbeat(s)
    @impl true
    def close(s), do: FakeDevicePort.close(s)

    @impl true
    def cancel_act(s, payload) do
      Proc.send(s.test, {:cancel_act, payload})
      Map.get(s, :cancel_act_result, :ok)
    end
  end

  test "acting cancel_command sends cancel_act once and settles to idle on posted cancelled receipt" do
    batch = %{
      "type" => "batch",
      "done" => true,
      "say" => "Done",
      "steps" => [
        %{"type" => "click", "x" => 100, "y" => 200},
        %{"type" => "wait", "until" => "screen_changed", "timeout_ms" => 500},
        %{"type" => "type", "text" => "never", "submit" => true}
      ]
    }

    pid =
      start(%{
        device: CancelDevicePort,
        actions: [batch],
        receipts: [:hold]
      })

    settle_receive({:event, ^pid, %{type: "session.started"}})
    settle_receive({:event, ^pid, %{type: "status", state: "idle"}})
    settle_receive({:frame, _})

    Session.command(pid, "c-cancel", "run batch")
    settle_receive({:act, %{action_id: act_id}})
    settle_receive({:holding, worker})

    # First cancel triggers async cancel_act with exact acting_action_id
    Session.cancel_command(pid, "c-cancel")
    settle_receive({:cancel_act, %{action_id: ^act_id}})

    # Repeated cancel_command must NOT resend cancel_act
    Session.cancel_command(pid, "c-cancel")
    Session.cancel_command(pid, nil)
    settle_after(20)
    refute_received {:cancel_act, _}

    # Release worker with posted(reason: "cancelled") partial batch receipt
    Proc.send(
      worker,
      {:release,
       %{
         "outcome" => "posted",
         "reason" => "cancelled",
         "post_action_ts_ms" => 99,
         "completed_steps" => 1,
         "total_steps" => 3
       }}
    )

    settle_receive(
      {:event, ^pid,
       %{
         type: "step",
         command_id: "c-cancel",
         receipt: %{
           "outcome" => "posted",
           "reason" => "cancelled",
           "completed_steps" => 1,
           "total_steps" => 3
         }
       }}
    )

    settle_receive({:event, ^pid, %{type: "status", state: "idle", command_id: "c-cancel"}})
    refute_received {:event, ^pid, %{type: "done"}}
    refute_received {:event, ^pid, %{type: "error"}}
    assert Process.alive?(pid)
    stop(pid)
  end

  test "acting intent override sends cancel_act once and starts new command on posted or rejected cancelled receipt" do
    for {tag, cancel_receipt} <- [
          {"posted",
           %{
             "outcome" => "posted",
             "reason" => "cancelled",
             "post_action_ts_ms" => 99,
             "completed_steps" => 1,
             "total_steps" => 2
           }},
          {"rejected",
           %{
             "outcome" => "rejected",
             "reason" => "cancelled",
             "completed_steps" => 0,
             "total_steps" => 2
           }}
        ] do
      batch = %{
        "type" => "batch",
        "steps" => [
          %{"type" => "click", "x" => 100, "y" => 200},
          %{"type" => "key", "key" => "return"}
        ]
      }

      pid =
        start(%{
          device: CancelDevicePort,
          actions: [batch, @done],
          receipts: [:hold]
        })

      settle_receive({:event, ^pid, %{type: "session.started"}})
      settle_receive({:event, ^pid, %{type: "status", state: "idle"}})
      settle_receive({:frame, _})

      c1 = "c1-#{tag}"
      c2 = "c2-#{tag}"
      c3 = "c3-#{tag}"

      Session.command(pid, c1, "first")
      settle_receive({:act, %{action_id: act_id}})
      settle_receive({:holding, worker})

      # New command intent during acting fires cancel_act once
      Session.command(pid, c2, "second")
      settle_receive({:cancel_act, %{action_id: ^act_id}})

      # Another override must NOT resend cancel_act
      Session.command(pid, c3, "third")
      settle_after(20)
      refute_received {:cancel_act, _}

      Proc.send(worker, {:release, cancel_receipt})

      settle_receive(
        {:event, ^pid,
         %{
           type: "step",
           command_id: ^c1,
           receipt: %{"reason" => "cancelled"}
         }}
      )

      settle_receive({:event, ^pid, %{type: "status", state: "idle", command_id: ^c2}})
      settle_receive({:event, ^pid, %{type: "status", state: "idle", command_id: ^c1}})
      settle_receive({:model, _, "third", []})
      settle_receive({:event, ^pid, %{type: "done", command_id: ^c3}})
      refute_received {:event, ^pid, %{type: "error"}}
      assert Process.alive?(pid)
      stop(pid)
    end
  end
end
