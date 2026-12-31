defmodule SalixMeet.RouterSummaryTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixMeet"]
  alias SalixMeet.{Delivery, RouterSummary, Store}

  defmodule Handoff do
    def request(state, request) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :summary_test_pid),
        {:request, state, request}
      )

      :ok
    end
  end

  defmodule Materials do
    def prepare_context(_state) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :summary_test_pid),
        :prepared
      )

      {:ok,
       %{
         "version" => 2,
         "transcript" => String.duplicate("会", 16_010),
         "captions_transcript" => "Comma planning",
         "asr_transcript" => "Q planning",
         "duration_seconds" => 660,
         "participants" => ["Alice Chen", "Bob Li"]
       }}
    end

    def summarize(_), do: raise("legacy summary must not run")
    def summarize(_, _), do: raise("legacy summary must not run")
  end

  setup do
    configs = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_meet, :router_summary_mod, Handoff},
      {:salix_meet, :summary_mod, Materials},
      {:salix_meet, :owner_attribution_mod, SalixMeet.Ports.OwnerAttribution.None},
      {:salix_meet, :summary_test_pid, SystemsRuntime.Proc.self()}
    ]

    old =
      Enum.map(configs, fn {app, key, value} ->
        previous = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, previous}
      end)

    start_supervised!(SalixStore.S3.Fake)
    SalixStore.S3.Fake.reset()

    on_exit(fn ->
      Enum.each(old, fn
        {app, key, {:ok, value}} -> SystemsRuntime.put_env(app, key, value)
        {app, key, :error} -> SystemsRuntime.delete_env(app, key)
      end)
    end)

    id = "router-summary-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    state = %{
      "status" => "done",
      "provider" => "slack",
      "group_id" => "summary-group",
      "meeting_agent_id" => "meeting-agent",
      "title" => "Standup",
      "captions" => [%{"text" => "Comma planning"}],
      "artifacts" => %{},
      "delivery" => %{}
    }

    {:ok, _, _} = Store.create_once(id, state: state)
    {:ok, %{"state" => claimed}, _, claim} = Store.claim_delivery(id, "test")
    %{id: id, state: Map.put(claimed, "meeting_id", id), claim: claim}
  end

  test "durable request precedes enqueue; Router submission feeds the existing attribution/publish gate",
       c do
    assert {:error, :router_summary_pending} =
             Delivery.prepare_summary_for_delivery(c.id, c.state, c.claim)

    settle_receive(:prepared)
    settle_receive({:request, _, request})
    {:ok, %{"state" => state}, _} = Store.get(c.id)
    assert get_in(state, ["delivery", "router_summary", "request_id"]) == request["request_id"]
    refute Map.has_key?(state, "summary")

    assert {:error, :router_summary_pending} =
             Delivery.prepare_summary_for_delivery(c.id, state, c.claim)

    settle_refute_receive(:prepared)
    settle_receive({:request, _, ^request})
    params = params(c.id, request)
    assert {:ok, first, _} = RouterSummary.read("summary-group", params)
    assert String.length(first["text"]) == 16_000
    assert first["next_offset"] == 16_000
    assert {:ok, last, _} = RouterSummary.read("summary-group", Map.put(params, "offset", 16_000))
    assert last["text"] == String.duplicate("会", 10)
    assert last["next_offset"] == nil
    assert {:ok, %{"status" => "accepted"}} = RouterSummary.submit("summary-group", params)
    assert {:ok, _} = RouterSummary.submit("summary-group", params)
    {:ok, %{"state" => state}, _} = Store.get(c.id)
    assert {:ok, summary} = Delivery.prepare_summary_for_delivery(c.id, state, c.claim)
    assert summary["title"] == "Comma standup"
    assert summary["duration_minutes"] == 11
    {:ok, %{"state" => saved}, _} = Store.get(c.id)
    assert saved["summary"] == summary

    assert SalixMeet.OwnerAttributionSnapshot.complete?(
             SalixMeet.OwnerAttributionSnapshot.current(saved)
           )

    settle_refute_receive(:prepared)
  end

  test "cross-group, stale, malformed and replacement submissions cannot write", c do
    {:error, :router_summary_pending} =
      Delivery.prepare_summary_for_delivery(c.id, c.state, c.claim)

    settle_receive({:request, _, request})
    params = params(c.id, request)
    assert {:error, :not_found} = RouterSummary.submit("other-group", params)

    assert {:error, :stale_summary_request} =
             RouterSummary.submit("summary-group", %{params | "request_id" => "fake"})

    assert {:error, :invalid_summary_schema} =
             RouterSummary.submit("summary-group", %{params | "summary" => %{}})

    assert {:ok, _} = RouterSummary.submit("summary-group", params)
    changed = put_in(params, ["summary", "title"], "replacement")
    assert {:error, :summary_already_submitted} = RouterSummary.submit("summary-group", changed)
  end

  test "only meeting participants can be attendees or owners", c do
    {:error, :router_summary_pending} =
      Delivery.prepare_summary_for_delivery(c.id, c.state, c.claim)

    settle_receive({:request, _, request})
    params = params(c.id, request)
    assert {:ok, page, _} = RouterSummary.read("summary-group", params)
    assert page["participants"] == ["Alice Chen", "Bob Li"]

    heard =
      params
      |> put_in(["summary", "attendees"], ["Alice Chen", "Peifei（转写名）"])
      |> put_in(["summary", "action_items"], [
        %{"description" => "Fix traffic", "owner" => "左卓", "deadline" => ""}
      ])

    assert {:error, {:names_not_in_participants, ["Peifei（转写名）", "左卓"]}} =
             RouterSummary.submit("summary-group", heard)

    grounded =
      params
      |> put_in(["summary", "attendees"], ["Alice Chen", "Bob Li（会中文字发言）"])
      |> put_in(["summary", "action_items"], [
        %{"description" => "Fix traffic", "owner" => "bob li", "deadline" => ""},
        %{"description" => "Ask Darksky for the account", "owner" => "", "deadline" => ""}
      ])

    assert {:ok, %{"status" => "accepted"}} = RouterSummary.submit("summary-group", grounded)
  end

  test "stale delivery claim cannot enqueue a request", c do
    assert {:error, :fenced} =
             Delivery.prepare_summary_for_delivery(
               c.id,
               c.state,
               Map.put(c.claim, "attempt_count", -1)
             )

    settle_refute_receive({:request, _, _})
  end

  test "native_runtime leave :not_found with captions converges to done and triggers single Router summary" do
    prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)

    defmodule MissingNativeDispatch do
      @behaviour SalixMeet.Ports.MeetingDispatch
      @impl true
      def join(_), do: {:error, :unused}
      @impl true
      def send_chat(_), do: {:error, :unused}
      @impl true
      def session_status(_), do: {:ok, :none}
      @impl true
      def leave(_), do: {:error, :not_found}
    end

    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, MissingNativeDispatch)

    on_exit(fn ->
      if is_nil(prev_dispatch),
        do: SystemsRuntime.delete_env(:salix_meet, :meeting_dispatch_mod),
        else: SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
    end)

    id = "router-leave-done-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _, _} =
      Store.create_once(id,
        state: %{
          "status" => "active",
          "provider" => "slack",
          "group_id" => "summary-group",
          "meeting_agent_id" => "meeting-agent",
          "runtime_source" => "native_runtime",
          "native_node" => "dead@node",
          "title" => "Standup",
          "captions" => [
            %{"speaker" => "Alice", "text" => "Comma planning", "timestamp" => 1_750_000_000}
          ],
          "artifacts" => %{},
          "delivery" => %{}
        }
      )

    assert {:ok, %{"meeting_id" => ^id, "status" => "done"}} =
             SalixMeet.Runtime.leave("summary-group", id)

    assert :summary_waiting = Delivery.deliver_one(id)
    settle_receive(:prepared)
    settle_receive({:request, _state, request})
    assert is_binary(request["request_id"])

    # Second sweep while backoff is active does not re-prepare or re-enqueue.
    assert :not_claimable = Delivery.deliver_one(id)
    settle_refute_receive(:prepared)
    settle_refute_receive({:request, _, _})
  end

  test "post-admission reconnect failure with recorded captions upgrades to done and triggers single Router summary" do
    id = "router-reconnect-fail-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now_s = SystemsClock.system_time(:second)

    {:ok, _, _} =
      Store.create_once(id,
        state: %{
          "status" => "active",
          "provider" => "slack",
          "group_id" => "summary-group",
          "meeting_agent_id" => "meeting-agent",
          "title" => "Standup",
          "joined_at" => now_s - 600,
          "captions" => [
            %{"speaker" => "Alice", "text" => "Comma planning", "timestamp" => now_s - 300}
          ],
          "artifacts" => %{},
          "delivery" => %{}
        }
      )

    {:ok, p1} =
      SalixMeet.RuntimeEvents.prepare(%{}, %{
        "type" => "joiner_event",
        "meeting_id" => id,
        "joiner_event" => %{
          "type" => "status",
          "status" => "error",
          "message" => "reconnect exhausted"
        }
      })

    assert :ok = SalixMeet.RuntimeEvents.apply(p1, "rc-err-1")

    {:ok, p2} =
      SalixMeet.RuntimeEvents.prepare(%{}, %{
        "type" => "meeting_runtime_update",
        "meeting_id" => id,
        "status" => "failed",
        "error" => "reconnect exhausted"
      })

    assert :ok = SalixMeet.RuntimeEvents.apply(p2, "rc-term-1")

    assert {:ok, doc, _etag} = Store.get(id)
    assert doc["state"]["status"] == "done"
    assert doc["state"]["error"] == "reconnect exhausted"
    assert RouterSummary.enabled?(doc["state"])

    assert :summary_waiting = Delivery.deliver_one(id)
    settle_receive(:prepared)
    settle_receive({:request, _state, request})
    assert is_binary(request["request_id"])

    assert :not_claimable = Delivery.deliver_one(id)
    settle_refute_receive(:prepared)
    settle_refute_receive({:request, _, _})
  end

  defp params(id, request) do
    %{
      "meeting_id" => id,
      "request_id" => request["request_id"],
      "summary" => %{
        "title" => "Comma standup",
        "attendees" => [],
        "timeline" => [],
        "key_points" => ["Plan"],
        "action_items" => [],
        "decisions" => [],
        "open_questions" => [],
        "blockers" => []
      }
    }
  end
end
