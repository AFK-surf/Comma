defmodule CommaWeb.ProactiveWireConformanceTest do
  # Replays the shared cross-client on-demand wire cases
  # (`clients/shared/proactivity-wire-cases.json`) end-to-end through
  # `ProactiveTrEndpoints` and `ProactiveTr` with deterministic Fake counters.
  use SystemsClock.Case, async: false

  @moduletag :capture_log

  alias Comma.Data.{RecommendationProfile, Workspace, WorkspaceMembership}
  alias Comma.Repo
  alias SalixStore.Ids

  @cases_path Path.expand("../../../../clients/shared/proactivity-wire-cases.json", __DIR__)
  @external_resource @cases_path
  @fixture @cases_path |> File.read!() |> Jason.decode!()
  @t0 1_796_920_000_000
  # Valid minimal 1x1 PNG bytes for deterministic image materialization tests.
  @png_1x1 Base.decode64!(
             "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
           )

  defmodule Fake do
    @moduledoc false
    use Agent

    def start_link(state), do: Agent.start_link(fn -> state end, name: __MODULE__)
    def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key))
    def put(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
    def update(key, fun), do: Agent.update(__MODULE__, &Map.update!(&1, key, fun))
    def log(kind, value), do: update(:log, &[{kind, value} | &1])

    def calls(kind) do
      get(:log)
      |> Enum.filter(&(elem(&1, 0) == kind))
      |> Enum.map(&elem(&1, 1))
      |> Enum.reverse()
    end
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    saved =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:comma_web, :proactive_tr_ports},
            {:comma_core, :proactivity_enabled},
            {:comma_core, :proactivity_user_ids},
            {:comma_core, :proactive_demo_enabled},
            {:comma_core, :proactive_demo_user_ids},
            {:comma_core, :proactive_image_enabled},
            {:comma_core, :proactive_image_user_ids}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      Enum.each(saved, fn {app, key, val} ->
        if is_nil(val),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, val)
      end)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "role" => "router"
      })

    SalixAgent.TestSupport.create_control_group!(group, %{
      "router_agent_id" => router["agent_id"]
    })

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "wire-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} = Comma.Accounts.create_session(user["id"])

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, false)
    SystemsRuntime.put_env(:comma_core, :proactivity_user_ids, [user["id"]])
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_wire_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_wire_#{tenant}",
        name: "Personal",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    %RecommendationProfile{}
    |> RecommendationProfile.create_changeset(%{
      workspace_id: workspace.id,
      user_id: user["id"],
      relevance_mode: "member",
      timezone: "UTC"
    })
    |> Repo.insert!()

    demo_html = "<!doctype html><html><body><div id=\"pricing\">Prototype</div></body></html>"

    start_supervised!(
      {Fake,
       %{
         now: @t0,
         log: [],
         demo_html: demo_html,
         decide_scores: nil,
         during_llm: nil,
         during_demo: nil
       }}
    )

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, ports())

    %{user: user, session: session, workspace: workspace, demo_html: demo_html}
  end

  for wire_case <- @fixture["cases"] do
    @wire_case wire_case
    test "replays shared wire case #{wire_case["id"]} end-to-end against ProactiveTrEndpoints",
         ctx do
      wire_case = @wire_case
      Fake.put(:log, [])
      Fake.put(:now, @t0)
      Fake.put(:decide_scores, wire_case["decide_scores"])
      caps = wire_case["capabilities"] || []

      trigger_req =
        wire_case["trigger_request"]
        |> Map.put("workspace_id", ctx.workspace.id)
        |> Map.put("client_ts", Fake.get(:now))

      assert %{status: 200, body: trigger_body} =
               post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_req, caps)

      exp_trigger = wire_case["expected_trigger_response"]
      assert trigger_body["ok"] == exp_trigger["ok"], wire_case["id"]
      assert trigger_body["lane"] == exp_trigger["lane"], wire_case["id"]
      assert trigger_body["claimed"] == exp_trigger["claimed"], wire_case["id"]
      assert trigger_body["skipped_reason"] == exp_trigger["skipped_reason"], wire_case["id"]

      proposal = trigger_body["proposal"]
      assert is_map(proposal), wire_case["id"]

      # Close Elixir -> Pion envelope contract: compare real server `proposal` directly against
      # `full_trigger_response.proposal` for all deterministic fields, and verify all dynamic
      # required fields exist with valid types on the real server response.
      full_prop = wire_case["full_trigger_response"]["proposal"]

      for k <-
            ~w(lane artifact_kind deliverable_format draft_rev intent_only source_kind title site_host) do
        expected_val = Map.get(full_prop, k)

        if is_nil(expected_val) do
          assert is_nil(Map.get(proposal, k)),
                 "#{wire_case["id"]} proposal.#{k}: expected nil/absent, got #{inspect(Map.get(proposal, k))}"
        else
          assert Map.get(proposal, k) == expected_val,
                 "#{wire_case["id"]} proposal.#{k}: expected #{inspect(expected_val)}, got #{inspect(Map.get(proposal, k))}"
        end
      end

      for k <- ~w(key root_key intent_epoch draft_id) do
        val = Map.get(proposal, k)
        assert is_binary(val) and val != "", "#{wire_case["id"]} missing dynamic proposal.#{k}"
      end

      assert is_integer(proposal["expires_at_ms"]) and proposal["expires_at_ms"] > @t0,
             "#{wire_case["id"]} invalid proposal.expires_at_ms"

      assert_counts(wire_case["expected_trigger_counts"], "#{wire_case["id"]} trigger")

      draft_id = proposal["draft_id"]

      if lease_cfg = wire_case["lease_only_check"] do
        if lease_cfg["pre_materialize_zero_generation"] == true do
          pre_lease =
            get_raw(
              ctx,
              "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=1&lease_only=1",
              caps
            )

          assert pre_lease.status in [404, 410],
                 "#{wire_case["id"]} pre_lease got #{pre_lease.status} #{inspect(pre_lease.body)}"

          assert_counts(wire_case["expected_trigger_counts"], "#{wire_case["id"]} pre_lease")
        end
      end

      if wire_case["materialize"] do
        materialize_and_assert!(ctx, wire_case, draft_id, caps)
      end

      if lease_cfg = wire_case["lease_only_check"] do
        if lease_cfg["post_materialize_lease_ok"] == true do
          post_lease =
            get_raw(
              ctx,
              "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=1&lease_only=1",
              caps
            )

          assert post_lease.status == 200, wire_case["id"]
          assert post_lease.body["lease_only"] == true, wire_case["id"]
          assert post_lease.body["draft_rev"] == 1, wire_case["id"]

          assert_counts(
            wire_case["materialize"]["expected_counts"],
            "#{wire_case["id"]} post_lease"
          )
        end
      end

      if neg = wire_case["negative_preview_checks"] do
        wrong_rev = neg["wrong_expected_draft_rev"]

        mismatch =
          get_raw(
            ctx,
            "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=#{wrong_rev}",
            caps
          )

        assert mismatch.status == 409, wire_case["id"]
        assert mismatch.body["error"] == neg["expected_rev_mismatch_error"], wire_case["id"]
        assert_counts(wire_case["expected_trigger_counts"], "#{wire_case["id"]} rev_mismatch")

        Fake.put(
          :now,
          max(proposal["expires_at_ms"] + 1_000, Fake.get(:now) + neg["expire_advance_ms"])
        )

        expired =
          get_raw(
            ctx,
            "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0",
            caps
          )

        assert expired.status == 410,
               "#{wire_case["id"]} expired got #{expired.status} #{inspect(expired.body)}"

        assert expired.body["error"] == neg["expected_expired_error"], wire_case["id"]
        assert_counts(wire_case["expected_trigger_counts"], "#{wire_case["id"]} expired")
      end

      if mute = wire_case["mute_check"] do
        assert %{status: 200, body: %{"ok" => true, "mode" => "muted"}} =
                 post_json(
                   ctx,
                   "/v1/comma/proactive/scopes/mute",
                   %{
                     "workspace_id" => ctx.workspace.id,
                     "scope_key" => mute["scope_key"],
                     "mode" => "muted",
                     "label" => mute["label"]
                   },
                   caps
                 )

        same_req =
          mute["same_host_request"]
          |> Map.put("workspace_id", ctx.workspace.id)
          |> Map.put("client_ts", Fake.get(:now))

        assert %{
                 status: 200,
                 body: %{
                   "ok" => false,
                   "skipped_reason" => expected_reason
                 }
               } = post_json(ctx, "/v1/comma/proactive/anchor-trigger", same_req, caps)

        assert expected_reason == mute["expected_same_host_skipped_reason"], wire_case["id"]

        other_req =
          mute["other_host_request"]
          |> Map.put("workspace_id", ctx.workspace.id)
          |> Map.put("client_ts", Fake.get(:now))

        assert %{
                 status: 200,
                 body: %{
                   "ok" => other_ok,
                   "proposal" => %{"site_host" => other_host}
                 }
               } = post_json(ctx, "/v1/comma/proactive/anchor-trigger", other_req, caps)

        assert other_ok == mute["expected_other_host_ok"], wire_case["id"]
        assert other_host == mute["expected_other_host_site_host"], wire_case["id"]
      end
    end
  end

  defp materialize_and_assert!(ctx, wire_case, draft_id, caps) do
    mat = wire_case["materialize"]
    endpoint = mat["endpoint"]
    concurrency = mat["concurrent_requests"] || 1
    rev_param = "&expected_draft_rev=#{mat["expected_draft_rev"]}"

    path =
      "/v1/comma/proactive/drafts/#{draft_id}/#{endpoint}?workspace_id=#{ctx.workspace.id}#{rev_param}"

    responses =
      if concurrency == 2 do
        run_concurrent_pair(ctx, wire_case["id"], draft_id, endpoint, path, caps)
      else
        [get_raw(ctx, path, caps)]
      end

    assert_counts(mat["expected_counts"], "#{wire_case["id"]} materialize")

    exp = mat["expected_response"]

    for resp <- responses do
      assert resp.status == 200, wire_case["id"]

      payload =
        case endpoint do
          "stream" ->
            assert resp.body =~ "event: status\ndata: {\"stage\":\"generating\"}\n\n"
            assert resp.body =~ "event: chunk\n"
            parse_sse_done!(resp.body)

          "preview" ->
            resp.body
        end

      assert payload["draft_id"] == draft_id, wire_case["id"]
      assert payload["draft_rev"] == exp["draft_rev"], wire_case["id"]
      assert payload["intent_only"] == exp["intent_only"], wire_case["id"]
      assert payload["artifact_kind"] == exp["artifact_kind"], wire_case["id"]

      if Map.has_key?(exp, "deliverable_format") do
        assert payload["deliverable_format"] == exp["deliverable_format"], wire_case["id"]
      end

      if Map.has_key?(exp, "artifact_mime") do
        assert payload["artifact_mime"] == exp["artifact_mime"], wire_case["id"]
      end

      if exp["has_demo_html"] == true do
        assert payload["demo_html"] == ctx.demo_html, wire_case["id"]
      end

      if exp["has_image_base64"] == true do
        assert is_binary(payload["image_base64"]) and payload["image_base64"] != "",
               wire_case["id"]
      end
    end
  end

  defp run_concurrent_pair(ctx, _case_id, draft_id, endpoint, path, caps) do
    hook_key = if endpoint == "preview", do: :during_demo, else: :during_llm
    test_pid = self()

    Fake.put(hook_key, fn ->
      send(test_pid, {:leader_started, self()})

      receive do
        :release_leader -> :ok
      end
    end)

    t1 = Task.async(fn -> get_raw(ctx, path, caps) end)

    leader_pid =
      receive do
        {:leader_started, pid} -> pid
      end

    t2 = Task.async(fn -> get_raw(ctx, path, caps) end)

    done_topic =
      CommaWeb.ProactiveTr.Drafts.intent_done_topic(ctx.user["id"], ctx.workspace.id, draft_id)

    wait_for_sub = fn
      _wait_fn, 0 ->
        flunk("timed out waiting for follower #{inspect(t2.pid)} to subscribe to #{done_topic}")

      wait_fn, left ->
        if Enum.any?(Registry.lookup(SalixWeb.PubSub, done_topic), fn {pid, _} ->
             pid == t2.pid
           end) do
          :ok
        else
          :erlang.yield()
          wait_fn.(wait_fn, left - 1)
        end
    end

    wait_for_sub.(wait_for_sub, 500_000)
    send(leader_pid, :release_leader)

    res1 = Task.await(t1, :infinity)
    res2 = Task.await(t2, :infinity)
    Fake.put(hook_key, nil)
    [res1, res2]
  end

  defp parse_sse_done!(body) when is_binary(body) do
    [_, json] = Regex.run(~r/event: done\ndata: ([^\n]+)\n\n/, body)
    Jason.decode!(json)
  end

  defp assert_counts(expected, label) do
    if Map.has_key?(expected, "draft_llm_calls") do
      assert length(Fake.calls(:llm)) == expected["draft_llm_calls"], "#{label} draft_llm_calls"
    end

    if Map.has_key?(expected, "demo_calls") do
      assert length(Fake.calls(:demo)) == expected["demo_calls"], "#{label} demo_calls"
    end

    if Map.has_key?(expected, "image_brief_calls") do
      assert length(Fake.calls(:image_brief)) == expected["image_brief_calls"],
             "#{label} image_brief_calls"
    end

    if Map.has_key?(expected, "image_gen_calls") do
      assert length(Fake.calls(:image_gen)) == expected["image_gen_calls"],
             "#{label} image_gen_calls"
    end

    if Map.has_key?(expected, "oban_enqueues") do
      assert length(Fake.calls(:enqueue)) == expected["oban_enqueues"], "#{label} oban_enqueues"
    end

    if Map.has_key?(expected, "draft_worker_enqueues") do
      worker_enqueues =
        Enum.count(Fake.calls(:enqueue), &(&1[:worker] == "CommaWeb.ProactiveDraftWorker"))

      assert worker_enqueues == expected["draft_worker_enqueues"],
             "#{label} draft_worker_enqueues"
    end
  end

  defp ports do
    %{
      clock: fn -> %{now_ms: Fake.get(:now)} end,
      sources: %{
        grants: fn _ws, _owner, _profile -> %{} end,
        read: fn _op, _anchor, _scope -> {:error, :denied} end
      },
      media_resolver: fn _rid ->
        {:ok,
         %{
           "image_config" => %{
             "provider" => "openai",
             "model" => "gpt-image-1",
             "credential_scope" => "platform",
             "provider_config" => %{
               "base_url" => "https://img.example.test",
               "api_key" => "sk-test"
             }
           }
         }}
      end,
      decide: fn _args, ep, _deadline ->
        case ep do
          "proactive_tr_pregate" ->
            {:ok,
             %{
               "answers" => %{
                 "gate" => %{"choice" => "escalate", "probabilities_bp" => %{"escalate" => 6_000}}
               }
             }}

          "proactive_tr_evaluate" ->
            scores = Fake.get(:decide_scores) || %{}

            {:ok,
             %{
               "answers" => %{
                 "r" => %{"probability_bp" => Map.get(scores, "r", 9_300)},
                 "t" => %{"probability_bp" => Map.get(scores, "t", 5_000)},
                 "image" => %{"probability_bp" => Map.get(scores, "image", 0)},
                 "demo" => %{"probability_bp" => Map.get(scores, "demo", 0)},
                 "reopen" => %{"probability_bp" => Map.get(scores, "reopen", 0)}
               }
             }}
        end
      end,
      llm: fn input, opts ->
        Fake.log(:llm, {input, opts})

        case Fake.get(:during_llm) do
          hook when is_function(hook, 0) -> hook.()
          _ -> :ok
        end

        {:ok, fake_prd_response(input["deliverableFormat"] || "prd")}
      end,
      demo: fn input, opts ->
        Fake.log(:demo, {input, opts})

        case Fake.get(:during_demo) do
          hook when is_function(hook, 0) -> hook.()
          _ -> :ok
        end

        {:ok,
         %{
           "abstain" => false,
           "title" => "Seat Pricing Prototype",
           "caption_markdown" => "Interactive seat pricing calculator.",
           "demo_html" => Fake.get(:demo_html)
         }}
      end,
      image_brief: fn input, opts ->
        Fake.log(:image_brief, {input, opts})

        {:ok,
         %{
           "abstain" => false,
           "title" => "Gateway Architecture Diagram",
           "caption_markdown" => "Edge router, queue worker, and storage overview.",
           "image_prompt" => "Clean technical diagram of edge router, queue worker, and storage."
         }}
      end,
      image_gen: fn prompt, cfg, scope ->
        Fake.log(:image_gen, {prompt, cfg, scope})
        {:ok, %{b64: Base.encode64(@png_1x1), mime_type: "image/png"}}
      end,
      enqueue: fn job ->
        Fake.log(:enqueue, job.changes)
        {:ok, job}
      end,
      worker_anchors: fn _group -> [] end
    }
  end

  defp fake_prd_response("comparison") do
    %{
      "title" => "Q4 Vendor Comparison",
      "abstain" => false,
      "table" => %{
        "headers" => ["Vendor", "Latency", "SOC2"],
        "rows" => [["Vendor Alpha", "40ms", "Yes"], ["Vendor Beta", "75ms", "In progress"]]
      },
      "takeaways" => [
        %{"text" => "Vendor Alpha has lower latency and SOC2 ready.", "cites" => ["root#note#1"]}
      ],
      "open_questions" => []
    }
  end

  defp fake_prd_response("summary") do
    %{
      "title" => "Weekly Sync Takeaways",
      "abstain" => false,
      "summary" => [
        %{"text" => "Q4 planning sync locked the key milestones.", "cites" => ["root#note#1"]}
      ],
      "decisions" => [
        %{"text" => "Share summary with lin@example.test.", "cites" => ["root#note#1"]}
      ],
      "action_items" => [
        %{"text" => "Follow up on Q4 milestones.", "cites" => ["root#note#1"]}
      ]
    }
  end

  defp fake_prd_response("reply_draft") do
    %{
      "title" => "Partner Follow-up",
      "abstain" => false,
      "subject" => "Re: Friday demo schedule",
      "reply_body" => "Hi Lin,\n\nConfirming our Friday demo schedule and next steps.\n\nBest,",
      "supporting_points" => [
        %{
          "text" => "Confirms Friday demo schedule for lin@example.test.",
          "cites" => ["root#note#1"]
        }
      ]
    }
  end

  defp fake_prd_response(_) do
    %{
      "title" => "Draft",
      "abstain" => false,
      "verbatim_facts" => [%{"text" => "Grounded fact.", "cites" => ["root#note#1"]}],
      "agreed_scope" => [%{"text" => "Agreed scope.", "cites" => ["root#note#1"]}],
      "deferred" => [],
      "open_questions" => []
    }
  end

  defp auth_headers(ctx, caps) do
    base = [{"authorization", "Bearer " <> ctx.session["token"]}]
    if caps == [], do: base, else: [{"x-comma-client-capabilities", Enum.join(caps, ",")} | base]
  end

  defp post_json(ctx, path, body, caps) do
    CommaWeb.TestSupport.RouterClient.request!(:post, path,
      json: body,
      headers: auth_headers(ctx, caps),
      retry: false
    )
  end

  defp get_raw(ctx, path, caps) do
    CommaWeb.TestSupport.RouterClient.request!(:get, path,
      headers: auth_headers(ctx, caps),
      retry: false
    )
  end
end
