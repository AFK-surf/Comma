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
  @handoff %{"type" => "handoff", "reason" => "complex", "summary" => "Review"}
  @done %{"type" => "done", "say" => "Finished"}
  @posted %{"outcome" => "posted", "post_action_ts_ms" => 99}

  defmodule FakeDevicePort do
    require SystemsRuntime.Proc
    @behaviour SalixVoice.LiveControl.DevicePort
    @impl true
    def open(s, opts) do
      Proc.send(s.test, {:open, opts})
      {:ok, s}
    end

    @impl true
    def frame_req(s, opts) do
      if s[:latency], do: SystemsClock.sleep(7)
      Proc.send(s.test, {:frame, opts})

      result =
        if Atomics.add_get(s.index, 3, 1) == 1, do: Map.get(s, :prefetch, s.frame), else: s.frame

      case result do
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
      :ok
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
    def next_action(s, text, %{"jpeg_base64" => _}, history) do
      if Map.has_key?(s, :typed_inputs), do: raise("input values reached model")
      action = Enum.at(s.actions, Atomics.add_get(s.index, 1, 1) - 1)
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
    settle_receive({:open, %{watchdog_ms: 5000, max_width: 1280}})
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

  test "a posted click fences the next frame and shares only action summaries" do
    pid = run_command(%{})
    settle_receive({:frame, %{crop: "active_window"}})
    settle_receive({:model, _, "Open", []})

    settle_receive(
      {:act,
       %{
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
    assert history == [%{action: "click", outcome: "posted"}]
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

    settle_receive(
      {:event, ^pid,
       %{
         type: "step",
         step: 1,
         frame_source: "prefetch",
         observe_ms: 0,
         act_ms: 13,
         model: "gpt-6.1-terra",
         coord_space: :normalized_1000,
         fallback: true,
         model_ms: 9,
         ttft_ms: 3
       }}
    )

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
        Session.command(pid, "cmd", "private-command")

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
    settle_receive({:frame, _})
    pid
  end

  test "a draft upgrades startup capture, deduplicates and stays read-only until confirmation" do
    pid = warm([@click], "ÉDIT   Notes")
    settle_receive({:model, _, "ÉDIT   Notes", []})
    Session.cancel_command(pid)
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
      if next, do: settle_receive({:frame, _})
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
    settle_receive({:event, ^pid, %{step: 1, frame_source: "prefetch", observe_ms: 0}})
    settle_receive({:frame, %{min_frame_seq: 12}})
    settle_receive({:event, ^pid, %{type: "done", command_id: "second"}})
    stop(pid)
    refute_received {:frame, _}
  end

  test "pause hints share one capture for 500 ms and never interrupt a command" do
    pid = start(%{actions: [:block]})
    settle_receive({:frame, _})
    settle_after(500)
    Session.prefetch(pid)
    settle_receive({:frame, _})
    settle_after(499)
    Session.prefetch(pid)
    settle()
    refute_received {:frame, _}
    Session.command(pid, "first", "Open")
    settle_receive({:model, worker, _, _})
    settle_after(500)
    Session.prefetch(pid)
    settle()
    Proc.send(worker, :resume)
    settle_receive({:event, ^pid, %{code: "step_failed"}})
    stop(pid)
    refute_received {:frame, _}
  end

  test "an idle capture worker exit is silent and permits an immediate retry" do
    pid = start(%{actions: [@done]})
    settle_receive({:frame, _})
    worker = SystemsRuntime.Server.get_state(pid, :infinity).worker
    Proc.exit(worker, :kill)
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

    pid = run_command(%{receipts: receipts, actions: List.duplicate(@click, 4)})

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
  end

  defp holding_act do
    pid = run_command(%{actions: [@click, @click, @done], receipts: [:hold, @posted]})
    settle_receive({:frame, _})
    settle_receive({:model, _, "Open", []})
    settle_receive({:act, %{action_id: id}})
    settle_receive({:holding, worker})
    {pid, worker, id}
  end

  test "cancel waits for the actual posted receipt before returning to idle" do
    {pid, worker, id} = holding_act()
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
  end

  test "cancel cannot hide an unknown receipt or let a replacement run" do
    {pid, worker, id} = holding_act()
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
  end

  test "a replacement waits for the posted step and inherits its observation barrier" do
    {pid, worker, id} = holding_act()
    Session.cancel_command(pid)
    Session.command(pid, "c2", "Next")
    settle()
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
    settle_receive({:event, ^pid, %{type: "done", command_id: "c2"}})
    stop(pid)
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
    settle_receive({:frame, _})
    Session.prefetch(pid, "Open")
    Session.command(pid, "second", "OPEN!")
    settle_receive({:model, _, text, []})
    assert text == "OPEN!"
    settle_receive({:event, ^pid, %{type: "step", speculated: false, observe_ms: 0}})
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
      pid = run_command(%{receipts: [%{"outcome" => "rejected", "reason" => reason}]})
      settle_receive({:frame, _})
      state = "paused_" <> reason
      settle_receive({:event, ^pid, %{state: ^state}})
      if reason == "secure_input", do: stop(pid), else: settle_receive(:closed)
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
end
