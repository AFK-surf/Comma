defmodule CommaWeb.ProactiveTrDemoTest do
  use SystemsClock.Case, async: false
  @moduletag :capture_log

  alias Comma.Data.{
    EphemeralProactiveDraft,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.Repo
  alias CommaWeb.{ProactiveDemo, ProactiveDraftWorker, ProactiveTr}
  alias SalixIM.{Conversations, MailInteraction}
  alias SalixStore.Ids

  @root_key "slack:acme/C0DEMO0001/1796900000.000100"
  @t0 1_796_910_000_000

  defmodule Fake do
    use Agent
    def start_link(state), do: Agent.start_link(fn -> state end, name: __MODULE__)
    def get(k), do: Agent.get(__MODULE__, &Map.get(&1, k))
    def put(k, v), do: Agent.update(__MODULE__, &Map.put(&1, k, v))
    def log(k, v), do: Agent.update(__MODULE__, &Map.update!(&1, :log, fn l -> [{k, v} | l] end))

    def calls(k),
      do:
        get(:log) |> Enum.filter(&(elem(&1, 0) == k)) |> Enum.map(&elem(&1, 1)) |> Enum.reverse()
  end

  defmodule FakeLLM do
    def complete_stream(messages, tools, _on_delta, opts) do
      Fake.log(:real_llm, %{messages: messages, tools: tools, opts: opts})
      Fake.get(:real_llm_result)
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
            {:comma_core, :proactive_image_enabled},
            {:comma_core, :proactive_image_user_ids},
            {:comma_core, :proactive_demo_enabled},
            {:comma_core, :proactive_demo_user_ids},
            {:salix_agent, :llm}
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
      "router_agent_id" => router["agent_id"],
      "billing_owner" => %{"billing_account_id" => "acct_demo_#{tenant}", "surface" => "comma"}
    })

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "demo-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, session} = Comma.Accounts.create_session(user["id"])

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, false)
    SystemsRuntime.put_env(:comma_core, :proactivity_user_ids, [user["id"]])
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_demo_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_demo_#{tenant}",
        name: "Personal",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    profile =
      %RecommendationProfile{}
      |> RecommendationProfile.create_changeset(%{
        workspace_id: workspace.id,
        user_id: user["id"],
        relevance_mode: "member",
        timezone: "UTC"
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(
        sources: [
          %{
            "connectionId" => "ca_slack",
            "appId" => "slack",
            "kind" => "managed_oauth",
            "enabled" => true
          }
        ]
      )
      |> Repo.update!()

    demo_html = "<!doctype html><html><body><button id=\"b\">Run</button></body></html>"

    start_supervised!(
      {Fake,
       %{
         now: @t0,
         log: [],
         decide: %{r: 6_000, t: 5_000, image: 5_000, demo: 9_200, reopen: 0},
         media_config: %{
           "image_config" => %{
             "provider" => "openai",
             "model" => "gpt-image-1",
             "credential_scope" => "platform",
             "provider_config" => %{"base_url" => "https://img.example", "api_key" => "sk-x"}
           }
         },
         demo_resp:
           {:ok,
            %{
              "abstain" => false,
              "title" => "Pricing calculator",
              "caption_markdown" => "Interactive tier pricing calculator.",
              "demo_html" => demo_html
            }},
         real_llm_result:
           {:final,
            Jason.encode!(%{
              "abstain" => false,
              "title" => "Pricing calculator",
              "caption_markdown" => "Interactive tier pricing calculator.",
              "demo_html" => demo_html
            })},
         task_create_ok: true,
         tasks: %{}
       }}
    )

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, ports())

    %{
      user: user,
      session: session,
      workspace: workspace,
      profile: profile,
      tenant: tenant,
      group: group,
      router: router,
      demo_html: demo_html
    }
  end

  test "Config.Reader wires proactive_demo_enabled and proactive_demo_user_ids (nil vs explicit false kill-switch)" do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "salix-demo-cfg-#{SystemsRuntime.Proc.unique_integer([:positive])}.json"
      )

    on_exit(fn -> File.rm(tmp) end)

    prev = System.get_env("SALIX_CONFIG_PATH")
    System.put_env("SALIX_CONFIG_PATH", tmp)

    on_exit(fn ->
      if prev,
        do: System.put_env("SALIX_CONFIG_PATH", prev),
        else: System.delete_env("SALIX_CONFIG_PATH")
    end)

    runtime_path = Path.expand("../../../config/runtime.exs", __DIR__)

    # 1. JSON omits proactive_demo_enabled + lists usr_demo_a -> listed user true, unlisted false.
    File.write!(
      tmp,
      Jason.encode!(%{
        "comma" => %{
          "proactivity_enabled" => true,
          "proactive_demo_user_ids" => ["usr_demo_a"]
        }
      })
    )

    cfg1 = Config.Reader.read!(runtime_path, env: :test) |> Keyword.fetch!(:comma_core)
    assert cfg1[:proactivity_enabled] == true
    assert cfg1[:proactive_demo_enabled] == nil
    assert cfg1[:proactive_demo_user_ids] == ["usr_demo_a"]

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, cfg1[:proactivity_enabled])
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, cfg1[:proactive_demo_enabled])
    SystemsRuntime.put_env(:comma_core, :proactive_demo_user_ids, cfg1[:proactive_demo_user_ids])

    assert Comma.Proactivity.Availability.enabled_for?("usr_demo_a")
    assert Comma.Proactivity.Availability.demo_enabled_for?("usr_demo_a")
    refute Comma.Proactivity.Availability.demo_enabled_for?("usr_demo_b")

    # 2. JSON explicitly sets proactive_demo_enabled: false + same list -> false (kill-switch overrides list).
    File.write!(
      tmp,
      Jason.encode!(%{
        "comma" => %{
          "proactivity_enabled" => true,
          "proactive_demo_enabled" => false,
          "proactive_demo_user_ids" => ["usr_demo_a"]
        }
      })
    )

    cfg2 = Config.Reader.read!(runtime_path, env: :test) |> Keyword.fetch!(:comma_core)
    assert cfg2[:proactive_demo_enabled] == false
    assert cfg2[:proactive_demo_user_ids] == ["usr_demo_a"]

    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, cfg2[:proactive_demo_enabled])
    SystemsRuntime.put_env(:comma_core, :proactive_demo_user_ids, cfg2[:proactive_demo_user_ids])

    refute Comma.Proactivity.Availability.demo_enabled_for?("usr_demo_a")
    refute Comma.Proactivity.Availability.demo_enabled_for?("usr_demo_b")
  end

  test "demo OFF keeps 4A Decide questions and image arbitration; demo ON tie-breaks image >= demo",
       ctx do
    # 1. Demo OFF: prd=9000, image=8600 -> selects "image", questions omit "demo".
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, false)
    Fake.put(:decide, %{r: 9_000, t: 5_000, image: 8_600, demo: 9_500, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch"),
        ["proactive-image", "proactive-demo"]
      )

    [q1] = Fake.calls(:decide_questions)
    assert Map.has_key?(q1, "image")
    refute Map.has_key?(q1, "demo")
    [job1] = Fake.calls(:enqueue)
    assert job1.changes.args["artifact_kind"] == "image"

    # 2. Demo ON with tie: image=8600, demo=8600 -> "image" wins.
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)
    Fake.put(:msg_text, "Tie break discussion")
    Fake.put(:now, @t0 + 400_000)
    Fake.put(:decide, %{r: 9_000, t: 5_000, image: 8_600, demo: 8_600, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch"),
        ["proactive-image", "proactive-demo"]
      )

    [_, q2] = Fake.calls(:decide_questions)
    assert Map.has_key?(q2, "demo")
    [_, job2] = Fake.calls(:enqueue)
    assert job2.changes.args["artifact_kind"] == "image"

    # 3. Demo ON with demo > image: demo=9000, image=8600 -> "demo" wins.
    Fake.put(:msg_text, "Demo wins discussion")
    Fake.put(:now, @t0 + 800_000)
    Fake.put(:decide, %{r: 9_000, t: 5_000, image: 8_600, demo: 9_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch"),
        ["proactive-image", "proactive-demo"]
      )

    [_, _, job3] = Fake.calls(:enqueue)
    assert job3.changes.args["artifact_kind"] == "demo"
  end

  test "real ProactiveDemo.generate -> RecommendationRenderer.proactive_demo validates billing_owner once",
       ctx do
    SalixAgent.TestSupport.configure_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :llm, FakeLLM)

    read = %{
      "title" => "Calculator",
      "owner_ids" => ["UOWNER01"],
      "messages" => [%{"author_id" => "UOWNER01", "text" => "Build a small calculator."}]
    }

    model = %{"kind" => "platform", "tier" => "router"}

    real_ports = %{
      demo: fn input, opts ->
        CommaWeb.RecommendationRenderer.proactive_demo(
          %{
            "salix_tenant_id" => ctx.tenant,
            "default_group_id" => ctx.group,
            "router_agent_id" => ctx.router["agent_id"]
          },
          model,
          input,
          Keyword.fetch!(opts, :max_tokens),
          10_000,
          ctx.user["id"]
        )
      end
    }

    scope = %{
      owner_id: ctx.user["id"],
      workspace_id: ctx.workspace.id,
      workspace: %{
        "salix_tenant_id" => ctx.tenant,
        "default_group_id" => ctx.group,
        "router_agent_id" => ctx.router["agent_id"]
      }
    }

    # 1. Missing group -> 0 LLM calls.
    missing_ports = %{
      demo: fn input, opts ->
        CommaWeb.RecommendationRenderer.proactive_demo(
          %{
            "salix_tenant_id" => ctx.tenant,
            "default_group_id" => Ids.new_group_id(ctx.tenant),
            "router_agent_id" => ctx.router["agent_id"]
          },
          model,
          input,
          Keyword.fetch!(opts, :max_tokens),
          10_000,
          ctx.user["id"]
        )
      end
    }

    assert {:error, :demo_unconfigured} =
             ProactiveDemo.generate(scope, read, fn -> {:ok, :enabled} end, missing_ports)

    assert Fake.calls(:real_llm) == []

    # 2. Group with nil billing_owner -> 0 LLM calls.
    SalixAgent.TestSupport.create_control_group!(ctx.group, %{
      "router_agent_id" => ctx.router["agent_id"],
      "billing_owner" => nil
    })

    assert {:error, :demo_unconfigured} =
             ProactiveDemo.generate(scope, read, fn -> {:ok, :enabled} end, real_ports)

    assert Fake.calls(:real_llm) == []

    # 3. Group with whitespace billing_account_id -> 0 LLM calls.
    SalixAgent.TestSupport.create_control_group!(ctx.group, %{
      "router_agent_id" => ctx.router["agent_id"],
      "billing_owner" => %{"billing_account_id" => "   "}
    })

    assert {:error, :demo_unconfigured} =
             ProactiveDemo.generate(scope, read, fn -> {:ok, :enabled} end, real_ports)

    assert Fake.calls(:real_llm) == []

    # 4. Initially valid, cleared inside live_cfg before proactive_demo reads -> 0 LLM calls.
    SalixAgent.TestSupport.create_control_group!(ctx.group, %{
      "router_agent_id" => ctx.router["agent_id"],
      "billing_owner" => %{"billing_account_id" => "ba_real_demo"}
    })

    clearing_cfg = fn ->
      SalixAgent.TestSupport.create_control_group!(ctx.group, %{
        "router_agent_id" => ctx.router["agent_id"],
        "billing_owner" => nil
      })

      {:ok, :enabled}
    end

    assert {:error, :demo_unconfigured} =
             ProactiveDemo.generate(scope, read, clearing_cfg, real_ports)

    assert Fake.calls(:real_llm) == []

    # 4b. B2: Demo flag turned off after live_cfg.() passes (inside dispatch before complete_stream) -> 0 LLM calls.
    SalixAgent.TestSupport.create_control_group!(ctx.group, %{
      "router_agent_id" => ctx.router["agent_id"],
      "billing_owner" => %{"billing_account_id" => "ba_real_demo", "surface" => "comma"}
    })

    toggle_mid_flight_ports = %{
      demo: fn input, opts ->
        SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, false)

        CommaWeb.RecommendationRenderer.proactive_demo(
          %{
            "salix_tenant_id" => ctx.tenant,
            "default_group_id" => ctx.group,
            "router_agent_id" => ctx.router["agent_id"]
          },
          model,
          input,
          Keyword.fetch!(opts, :max_tokens),
          10_000,
          ctx.user["id"]
        )
      end
    }

    assert {:error, :demo_unconfigured} =
             ProactiveDemo.generate(
               scope,
               read,
               fn -> {:ok, :enabled} end,
               toggle_mid_flight_ports
             )

    assert Fake.calls(:real_llm) == []
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    # 5. Valid billing_owner -> 1 LLM call with settlement="record", entrypoint="proactive_tr_demo".
    SalixAgent.TestSupport.create_control_group!(ctx.group, %{
      "router_agent_id" => ctx.router["agent_id"],
      "billing_owner" => %{"billing_account_id" => "ba_real_demo", "surface" => "comma"}
    })

    assert {:ok, draft} =
             ProactiveDemo.generate(scope, read, fn -> {:ok, :enabled} end, real_ports)

    assert draft.artifact_kind == "demo"
    assert draft.artifact_mime == "text/html"
    assert [call] = Fake.calls(:real_llm)
    assert call.opts["settlement"] == "record"
    assert call.opts["entrypoint"] == "proactive_tr_demo"
    assert call.opts["actor_type"] == "system"
    assert call.opts["billing_context"]["billing_account_id"] == "ba_real_demo"
  end

  test "bounded demo decoding: 128 KiB passes, 128 KiB+1 and >256 KiB raw rejected, PRD 64 KiB unchanged" do
    read = %{"title" => "Demo", "owner_ids" => ["U1"], "messages" => []}

    html_128k =
      "<!doctype html><html><body>" <> :binary.copy("x", 131_072 - 41) <> "</body></html>"

    assert byte_size(html_128k) == 131_072

    ok_json =
      Jason.encode!(%{
        "abstain" => false,
        "title" => "Exact 128K",
        "caption_markdown" => "Fits.",
        "demo_html" => html_128k
      })

    assert {:ok, draft} =
             ProactiveDemo.generate(
               %{},
               read,
               fn -> {:ok, :enabled} end,
               %{demo: fn _, _ -> {:ok, ok_json} end}
             )

    assert byte_size(draft.artifact_bytes) == 131_072

    over_html =
      Jason.encode!(%{
        "abstain" => false,
        "title" => "Over 128K",
        "caption_markdown" => "Too big.",
        "demo_html" => html_128k <> "!"
      })

    assert {:error, :demo_too_large} =
             ProactiveDemo.generate(
               %{},
               read,
               fn -> {:ok, :enabled} end,
               %{demo: fn _, _ -> {:ok, over_html} end}
             )

    # S4: 131,072 bytes + 1 trailing space (131,073 raw bytes) must be rejected before trim.
    trailing_space_html =
      Jason.encode!(%{
        "abstain" => false,
        "title" => "Over with space",
        "caption_markdown" => "Too big raw.",
        "demo_html" => html_128k <> " "
      })

    assert {:error, :demo_too_large} =
             ProactiveDemo.generate(
               %{},
               read,
               fn -> {:ok, :enabled} end,
               %{demo: fn _, _ -> {:ok, trailing_space_html} end}
             )

    # S4: title: nil must be rejected (no fallback to read["title"]).
    assert {:error, :demo_invalid_format} =
             ProactiveDemo.generate(
               %{},
               read,
               fn -> {:ok, :enabled} end,
               %{
                 demo: fn _, _ ->
                   {:ok,
                    %{
                      "abstain" => false,
                      "title" => nil,
                      "caption_markdown" => "Cap",
                      "demo_html" => "<h1>hi</h1>"
                    }}
                 end
               }
             )

    # S4: plain text with < and > (not an HTML tag) must be rejected.
    assert {:error, :demo_invalid_format} =
             ProactiveDemo.generate(
               %{},
               read,
               fn -> {:ok, :enabled} end,
               %{
                 demo: fn _, _ ->
                   {:ok,
                    %{
                      "abstain" => false,
                      "title" => "Math text",
                      "caption_markdown" => "Cap",
                      "demo_html" => "2 < 3 and 5 > 4"
                    }}
                 end
               }
             )

    over_raw = :binary.copy("a", 262_145)
    assert {:error, :demo_response_too_large} = ProactiveDemo.decode_response(over_raw)

    assert {:error, :demo_invalid_format} =
             ProactiveDemo.generate(
               %{},
               read,
               fn -> {:ok, :enabled} end,
               %{
                 demo: fn _, _ ->
                   {:ok,
                    %{
                      "abstain" => false,
                      "title" => %{"bad" => 1},
                      "caption_markdown" => "Cap",
                      "demo_html" => "<h1>hi</h1>"
                    }}
                 end
               }
             )

    # PRD RecommendationDraft.decode/1 stays capped at 64 KiB.
    over_64k_prd = :binary.copy("a", 65_537)
    assert {:error, _} = Comma.RecommendationDraft.decode(over_64k_prd)
  end

  test "demo full lifecycle, capability gating, lease_only, apply demo.html, old-client receipt replay 409, and toggle-off recovery",
       ctx do
    # 1. Trigger -> enqueue demo job -> run worker.
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch"),
        ["proactive-demo"]
      )

    [job] = Fake.calls(:enqueue)
    assert job.changes.args["artifact_kind"] == "demo"
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})

    [draft] = Repo.all(EphemeralProactiveDraft)
    assert draft.artifact_kind == "demo"
    assert draft.artifact_mime == "text/html"
    assert draft.artifact_bytes == ctx.demo_html

    # 2. Old client without proactive-demo: trigger/claim skipped (0 lease/delivered), list empty, preview 409, apply 409.
    {200, %{"ok" => false, "skipped_reason" => "unsupported_artifact_kind"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause"), [])

    {200, %{"ok" => false, "skipped_reason" => "unsupported_artifact_kind"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/claim", claim_body(ctx), [])

    reloaded = Repo.get!(EphemeralProactiveDraft, draft.id)
    assert is_nil(reloaded.claimed_device_id)

    {200, %{"drafts" => []}} =
      get_json(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}", [])

    {409, %{"error" => "unsupported_artifact_kind"}} =
      get_json(
        ctx,
        "/v1/comma/proactive/drafts/#{draft.id}/preview?workspace_id=#{ctx.workspace.id}",
        []
      )

    # 3. New client with proactive-demo claims, lists, previews (full & lease_only=1).
    {200, %{"ok" => true, "claimed" => true, "proposal" => prop}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause"),
        ["proactive-demo"]
      )

    assert prop["artifact_kind"] == "demo"

    {200, %{"drafts" => [listed]}} =
      get_json(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}", [
        "proactive-demo"
      ])

    assert listed["artifact_kind"] == "demo"
    assert listed["artifact_mime"] == "text/html"

    {200, full_preview} =
      get_json(
        ctx,
        "/v1/comma/proactive/drafts/#{draft.id}/preview?workspace_id=#{ctx.workspace.id}",
        ["proactive-demo"]
      )

    assert full_preview["artifact_kind"] == "demo"
    assert full_preview["artifact_mime"] == "text/html"
    assert full_preview["demo_html"] == ctx.demo_html

    {200, lease_preview} =
      get_json(
        ctx,
        "/v1/comma/proactive/drafts/#{draft.id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=1&lease_only=1",
        ["proactive-demo"]
      )

    assert lease_preview["lease_only"] == true
    refute Map.has_key?(lease_preview, "demo_html")

    # 4. Simulate Task create failure on first Apply so real tr_accept writes receipt, then delete draft row
    #    and verify: (a) old client replay returns 409 unsupported_artifact_kind;
    #    (b) turning Demo flag OFF still allows new client to recover existing Task idempotently.
    Fake.put(:task_create_ok, false)

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => prop["intent_epoch"],
      "draft_id" => draft.id,
      "draft_rev" => 1
    }

    encoded_key = URI.encode_www_form(prop["key"])

    {503, _} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_key}/apply",
        apply_body,
        ["proactive-demo"]
      )

    # Confirm real tr_accept persisted artifact_kind="demo" on receipt.
    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    entry = MailInteraction.tr_entries(conv)[prop["key"]]
    assert entry["acceptance_receipt"]["artifact_kind"] == "demo"
    req_id = entry["acceptance_receipt"]["delegate_request_id"]

    # Record a pre-created Task for this receipt's request_id and delete the draft row.
    Fake.put(:tasks, %{req_id => "cnv_task_recovered_demo"})
    Repo.delete!(draft)

    # Old client (no proactive-demo) replaying Apply gets 409 even after draft row is gone!
    {409, %{"error" => "unsupported_artifact_kind"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body, [])

    # Turn Demo flag OFF: forward-only recovery still recovers the existing Task via receipt.
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, false)

    {200, %{"ok" => true, "task_id" => "cnv_task_recovered_demo", "recovered" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_key}/apply",
        apply_body,
        ["proactive-demo"]
      )
  end

  test "apply attaches demo.html; toggle-off stops queued demo job with 0 LLM calls", ctx do
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch"),
        ["proactive-demo"]
      )

    [job] = Fake.calls(:enqueue)

    # Toggle Demo OFF before worker runs -> 0 demo model calls.
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, false)
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    assert Fake.calls(:demo) == []
    assert Repo.all(EphemeralProactiveDraft) == []

    # Turn Demo back ON -> worker generates -> apply attaches demo.html.
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    [draft] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "proposal" => prop}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause"),
        ["proactive-demo"]
      )

    encoded_key = URI.encode_www_form(prop["key"])

    {200, %{"ok" => true, "task_id" => task_id}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_key}/apply",
        %{
          "workspace_id" => ctx.workspace.id,
          "mode" => "task",
          "lane" => "R",
          "intent_epoch" => prop["intent_epoch"],
          "draft_id" => draft.id,
          "draft_rev" => 1
        },
        ["proactive-demo"]
      )

    assert is_binary(task_id)
    [{_router, id, 1, %{kind: "demo", mime: "text/html", bytes: bytes}}] = Fake.calls(:attach)
    assert id == draft.id
    assert bytes == ctx.demo_html
  end

  test "unknown artifact_kind is rejected across list, claim, preview, apply, and receipt replay",
       ctx do
    # Create a normal demo draft first so we have a valid Home entry and draft row.
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch"),
        ["proactive-demo"]
      )

    [job] = Fake.calls(:enqueue)
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    [draft] = Repo.all(EphemeralProactiveDraft)

    # Temporarily drop CHECK constraint inside this sandbox transaction to simulate a future unknown kind.
    Repo.query!(
      "ALTER TABLE ephemeral_proactive_drafts DROP CONSTRAINT ephemeral_proactive_drafts_artifact_check"
    )

    Repo.query!(
      "UPDATE ephemeral_proactive_drafts SET artifact_kind = 'video' WHERE id = $1",
      [draft.id]
    )

    all_caps = ["proactive-image", "proactive-demo"]

    {200, %{"drafts" => []}} =
      get_json(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}", all_caps)

    {200, %{"ok" => false, "skipped_reason" => "unsupported_artifact_kind"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause"),
        all_caps
      )

    {200, %{"ok" => false, "skipped_reason" => "unsupported_artifact_kind"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/claim", claim_body(ctx), all_caps)

    assert is_nil(Repo.get!(EphemeralProactiveDraft, draft.id).claimed_device_id)

    {409, %{"error" => "unsupported_artifact_kind"}} =
      get_json(
        ctx,
        "/v1/comma/proactive/drafts/#{draft.id}/preview?workspace_id=#{ctx.workspace.id}",
        all_caps
      )

    encoded_key = URI.encode_www_form(draft.mail_key)

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => draft.intent_epoch,
      "draft_id" => draft.id,
      "draft_rev" => 1
    }

    {409, %{"error" => "unsupported_artifact_kind"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body, all_caps)
  end

  test "B3: cached kind=demo exits R when demo is turned off, stops re-enqueuing, and delivers T",
       ctx do
    Fake.put(:decide, %{r: 6_000, t: 8_500, image: 5_000, demo: 9_200, reopen: 0})

    # 1. Demo ON: evaluates and caches kind="demo", enqueues 1 Demo job.
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch"),
        ["proactive-demo"]
      )

    assert [job] = Fake.calls(:enqueue)
    assert job.changes.args["artifact_kind"] == "demo"

    # 2. Turn Demo OFF: queued worker does 0 LLM calls and writes no draft.
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, false)
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    assert Fake.calls(:demo) == []
    assert Repo.all(EphemeralProactiveDraft) == []

    # 3. After cooldown, trigger again at anchor (idle_pause) on the SAME evidence:
    #    cached kind="demo" must exit R -> no new Oban job, T card delivered!
    Fake.put(:now, @t0 + 400_000)

    {200, %{"ok" => true, "lane" => "T", "proposal" => %{"lane" => "T"}}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause"),
        ["proactive-demo"]
      )

    assert length(Fake.calls(:enqueue)) == 1
  end

  test "R2: NUL bytes in title or caption are rejected before Home commit_handle or PG insert; normal text saves",
       ctx do
    # 1. NUL byte in title -> {:error, :demo_invalid_format}, 0 Home handles, 0 PG rows.
    key1 = "slack:acme/C0DEMO0001/1796900001.000100"
    Fake.put(:msg_text, "NUL title discussion")

    Fake.put(
      :demo_resp,
      {:ok,
       %{
         "abstain" => false,
         "title" => "Bad\u0000Title",
         "caption_markdown" => "Valid caption",
         "demo_html" => ctx.demo_html
       }}
    )

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", key1),
        ["proactive-demo"]
      )

    [job1] = Fake.calls(:enqueue)
    assert {:error, :demo_invalid_format} = ProactiveTr.draft(job1.changes.args)
    assert Repo.all(EphemeralProactiveDraft) == []
    {:ok, conv1} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    assert Enum.all?(Map.values(MailInteraction.tr_entries(conv1)), &is_nil(&1["tr"]["draft"]))

    # 2. NUL byte in caption_markdown -> {:error, :demo_invalid_format}, 0 Home handles, 0 PG rows.
    key2 = "slack:acme/C0DEMO0001/1796900002.000100"
    Fake.put(:msg_text, "NUL caption discussion")
    Fake.put(:now, @t0 + 400_000)

    Fake.put(
      :demo_resp,
      {:ok,
       %{
         "abstain" => false,
         "title" => "Valid Title",
         "caption_markdown" => "Bad\u0000Caption",
         "demo_html" => ctx.demo_html
       }}
    )

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", key2),
        ["proactive-demo"]
      )

    [_, job2] = Fake.calls(:enqueue)
    assert {:error, :demo_invalid_format} = ProactiveTr.draft(job2.changes.args)
    assert Repo.all(EphemeralProactiveDraft) == []
    {:ok, conv2} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    assert Enum.all?(Map.values(MailInteraction.tr_entries(conv2)), &is_nil(&1["tr"]["draft"]))

    # 3. Normal text -> persists cleanly to Home + PG (advance >24h so demo 2/day sub-cap resets).
    key3 = "slack:acme/C0DEMO0001/1796900003.000100"
    Fake.put(:msg_text, "Clean demo discussion")
    Fake.put(:now, @t0 + 90_000_000)

    Fake.put(
      :demo_resp,
      {:ok,
       %{
         "abstain" => false,
         "title" => "Clean Title",
         "caption_markdown" => "Clean caption",
         "demo_html" => ctx.demo_html
       }}
    )

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", key3),
        ["proactive-demo"]
      )

    [_, _, job3] = Fake.calls(:enqueue)

    assert {:ok, %EphemeralProactiveDraft{title: "Clean Title"}} =
             ProactiveTr.draft(job3.changes.args)

    assert length(Repo.all(EphemeralProactiveDraft)) == 1
  end

  test "R2: title length uses UTF-16 code units <= 160 (81 emoji rejected, 80 emoji accepted and persisted)",
       ctx do
    title_81 = String.duplicate("📊", 81)
    title_80 = String.duplicate("📊", 80)

    # 81 emoji = 162 UTF-16 code units -> rejected.
    key1 = "slack:acme/C0DEMO0001/1796900011.000100"
    Fake.put(:msg_text, "UTF-16 81 emoji discussion")

    Fake.put(
      :demo_resp,
      {:ok,
       %{
         "abstain" => false,
         "title" => title_81,
         "caption_markdown" => "Cap",
         "demo_html" => ctx.demo_html
       }}
    )

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", key1),
        ["proactive-demo"]
      )

    [job1] = Fake.calls(:enqueue)
    assert {:error, :demo_invalid_format} = ProactiveTr.draft(job1.changes.args)
    assert Repo.all(EphemeralProactiveDraft) == []

    # 80 emoji = 160 UTF-16 code units -> accepted, clipped to <= 160 valid UTF-8 bytes, and persisted cleanly.
    key2 = "slack:acme/C0DEMO0001/1796900012.000100"
    Fake.put(:msg_text, "UTF-16 80 emoji discussion")
    Fake.put(:now, @t0 + 400_000)

    Fake.put(
      :demo_resp,
      {:ok,
       %{
         "abstain" => false,
         "title" => title_80,
         "caption_markdown" => "Cap",
         "demo_html" => ctx.demo_html
       }}
    )

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", key2),
        ["proactive-demo"]
      )

    [_, job2] = Fake.calls(:enqueue)
    expected_title = Comma.ProactiveText.clip_utf8_bytes(title_80, 160)
    assert byte_size(expected_title) <= 160
    assert String.valid?(expected_title)

    assert {:ok, %EphemeralProactiveDraft{title: ^expected_title}} =
             ProactiveTr.draft(job2.changes.args)
  end

  test "calibrated jev-1.13 lane bars and exact routing boundaries (r/t 7200, image 7500, demo 7300, reopen 4000)",
       ctx do
    assert ProactiveTr.bars() == %{
             r: 7_200,
             t: 7_200,
             image: 7_500,
             demo: 7_300,
             reopen: 4_000
           }

    caps = ["proactive-image", "proactive-demo"]

    # 1. All just below bar (7199 / 7199 / 7499 / 7299) -> abstain.
    k_below = "slack:acme/C0DEMO0001/1796900101.000100"
    Fake.put(:decide, %{r: 7_199, t: 7_199, image: 7_499, demo: 7_299, reopen: 0})

    {200, %{"ok" => false, "skipped_reason" => "abstain"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_below),
        caps
      )

    assert Fake.calls(:enqueue) == []

    # 2. r == 7200 (others below) -> R / prd.
    k_r = "slack:acme/C0DEMO0001/1796900102.000100"
    Fake.put(:now, @t0 + 400_000)
    Fake.put(:decide, %{r: 7_200, t: 7_199, image: 7_499, demo: 7_299, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_r),
        caps
      )

    assert List.last(Fake.calls(:enqueue)).changes.args["artifact_kind"] == "prd"

    # 3. demo == 7300 with image == 7499 -> R / demo.
    k_demo = "slack:acme/C0DEMO0001/1796900103.000100"
    Fake.put(:now, @t0 + 800_000)
    Fake.put(:decide, %{r: 7_200, t: 7_199, image: 7_499, demo: 7_300, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_demo),
        caps
      )

    assert List.last(Fake.calls(:enqueue)).changes.args["artifact_kind"] == "demo"

    # 4. image == 7500 with demo == 7300 -> R / image.
    k_img = "slack:acme/C0DEMO0001/1796900104.000100"
    Fake.put(:now, @t0 + 1_200_000)
    Fake.put(:decide, %{r: 7_200, t: 7_199, image: 7_500, demo: 7_300, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_img),
        caps
      )

    assert List.last(Fake.calls(:enqueue)).changes.args["artifact_kind"] == "image"

    # 5. t == 7200 (others below) -> T card delivered; then dismiss and test reopen 3999 vs 4000.
    k_t = "slack:acme/C0DEMO0001/1796900105.000100"
    Fake.put(:now, @t0 + 1_600_000)
    Fake.put(:decide, %{r: 7_199, t: 7_200, image: 7_499, demo: 7_299, reopen: 0})

    {200, %{"ok" => true, "lane" => "T", "proposal" => prop}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_t),
        caps
      )

    encoded_key = URI.encode_www_form(prop["key"])

    {200, %{"ok" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_key}/dismiss",
        %{"workspace_id" => ctx.workspace.id, "intent_epoch" => prop["intent_epoch"]},
        caps
      )

    # reopen == 3999 stays quiet.
    Fake.put(:now, @t0 + 2_000_000)
    Fake.put(:msg_text, "Minor follow-up")
    Fake.put(:decide, %{r: 7_200, t: 7_200, image: 7_499, demo: 7_299, reopen: 3_999})

    {200, %{"ok" => false, "skipped_reason" => "already_handled"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_t),
        caps
      )

    # reopen == 4000 reopens and routes to R / prd.
    Fake.put(:now, @t0 + 2_400_000)
    Fake.put(:msg_text, "Substantive new request")
    Fake.put(:decide, %{r: 7_200, t: 7_199, image: 7_499, demo: 7_299, reopen: 4_000})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_t),
        caps
      )

    assert List.last(Fake.calls(:enqueue)).changes.args["artifact_kind"] == "prd"
  end

  defp trigger_body(ctx, breakpoint, anchor_key \\ @root_key) do
    %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "slack",
      "anchor_key" => anchor_key,
      "breakpoint_kind" => breakpoint,
      "device_id" => "mac-demo-1",
      "auth_epoch" => 1,
      "client_ts" => Fake.get(:now)
    }
  end

  defp claim_body(ctx) do
    %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "slack",
      "anchor_key" => @root_key,
      "device_id" => "mac-demo-1",
      "auth_epoch" => 1,
      "client_ts" => Fake.get(:now)
    }
  end

  defp home_id(ctx) do
    {:ok, %{home: home}} = ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)
    home
  end

  defp ports do
    %{
      clock: fn -> %{now_ms: Fake.get(:now)} end,
      sources: %{
        grants: fn _, _, _ ->
          %{
            "slack" => %{
              source: %{
                "connectionId" => "ca_slack",
                "appId" => "slack",
                "kind" => "managed_oauth",
                "enabled" => true
              },
              identity: %{"provider_user_id" => "UOWNER01", "provider_workspace_id" => "TACME001"},
              subject: "slack:TACME001:UOWNER01"
            }
          }
        end,
        read: fn _op, %{"key" => "slack:acme/C0DEMO0001/" <> _}, _scope ->
          {:ok,
           %{
             "title" => "Pricing calculator",
             "complete" => true,
             "subject" => "slack:TACME001:UOWNER01",
             "content" => Fake.get(:msg_text) || "Let's build a pricing calculator.",
             "refs" => [],
             "messages" => [
               %{
                 "id" => "1796900000.000100",
                 "ts" => "1796900000.000100",
                 "author_id" => "UOWNER01",
                 "text" => Fake.get(:msg_text) || "Let's build a pricing calculator."
               }
             ]
           }}
        end
      },
      decide: fn args, ep, _dl ->
        d = Fake.get(:decide)

        case ep do
          "proactive_tr_pregate" ->
            {:ok,
             %{
               "answers" => %{
                 "gate" => %{"choice" => "escalate", "probabilities_bp" => %{"escalate" => 6_000}}
               }
             }}

          "proactive_tr_evaluate" ->
            Fake.log(:decide_questions, args["questions"])

            {:ok,
             %{
               "answers" => %{
                 "r" => %{"probability_bp" => d.r},
                 "t" => %{"probability_bp" => d.t},
                 "image" => %{"probability_bp" => d.image},
                 "demo" => %{"probability_bp" => d.demo},
                 "reopen" => %{"probability_bp" => d.reopen}
               }
             }}
        end
      end,
      media_resolver: fn _rid -> {:ok, Fake.get(:media_config)} end,
      demo: fn input, opts ->
        Fake.log(:demo, {input, opts})
        Fake.get(:demo_resp)
      end,
      tasks: %{
        lookup: fn _group, req_id ->
          case Fake.get(:tasks)[req_id] do
            nil -> {:ok, %{"disposition" => "not_created"}}
            id -> {:ok, %{"conversation_id" => id}}
          end
        end,
        create: fn _group, _router, attrs, _opts ->
          if Fake.get(:task_create_ok) do
            id = "cnv_task_#{SystemsRuntime.Proc.unique_integer([:positive])}"
            Fake.put(:tasks, Map.put(Fake.get(:tasks), attrs["client_request_id"], id))
            {:ok, %{"conversation_id" => id}}
          else
            {:error, :down}
          end
        end,
        attach: fn router, id, rev, payload ->
          Fake.log(:attach, {router, id, rev, payload})
          {:ok, [%{"type" => "file", "file_name" => "demo.html"}]}
        end
      },
      enqueue: fn job ->
        Fake.log(:enqueue, job)
        {:ok, job}
      end,
      worker_anchors: fn _group -> [] end
    }
  end

  test "P1-1: background demo drafts retain usage reservation (2/day cap + same-evidence dedup)",
       ctx do
    # 1st demo draft succeeds and consumes 1 of 2 daily demo slots
    {200, %{"lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch"),
        ["proactive-demo"]
      )

    job1 = List.last(Fake.calls(:enqueue))
    assert job1.changes.args["artifact_kind"] == "demo"
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job1.changes.args, attempt: 1})

    # Same evidence_rev must be deduped in ProactiveTrUsage (:already_dispatched)
    now_dt = DateTime.from_unix!(@t0 * 1000, :microsecond)

    assert {:error, :already_dispatched} =
             Comma.ProactiveTrUsage.reserve_draft(
               ctx.user["id"],
               ctx.workspace.id,
               "demo",
               job1.changes.args["root_key"],
               job1.changes.args["evidence_rev"],
               now_dt
             )

    # 2nd demo draft on a different root succeeds and consumes 2 of 2 daily demo slots
    Fake.put(:now, @t0 + 200_000)
    root2 = "slack:acme/C0DEMO0001/1796900000.000200"

    {200, %{"lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        %{trigger_body(ctx, "tab_switch") | "anchor_key" => root2},
        ["proactive-demo"]
      )

    job2 = List.last(Fake.calls(:enqueue))
    assert job2.changes.args["artifact_kind"] == "demo"
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job2.changes.args, attempt: 1})

    # 3rd demo draft hits 2/day demo cap (snoozed, 0 demo calls!)
    Fake.put(:now, @t0 + 400_000)
    root3 = "slack:acme/C0DEMO0001/1796900000.000300"

    {200, %{"lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        %{trigger_body(ctx, "tab_switch") | "anchor_key" => root3},
        ["proactive-demo"]
      )

    job3 = List.last(Fake.calls(:enqueue))
    assert job3.changes.args["artifact_kind"] == "demo"
    demo_before_3 = length(Fake.calls(:demo))
    assert {:snooze, secs} = ProactiveTr.draft(job3.changes.args)
    assert secs > 60
    assert length(Fake.calls(:demo)) == demo_before_3
  end

  defp auth_headers(ctx, caps) do
    base = [{"authorization", "Bearer " <> ctx.session["token"]}]
    if caps == [], do: base, else: [{"x-comma-client-capabilities", Enum.join(caps, ",")} | base]
  end

  defp post_json(ctx, path, body, caps) do
    resp =
      CommaWeb.TestSupport.RouterClient.request!(
        :post,
        path,
        json: body,
        headers: auth_headers(ctx, caps),
        retry: false
      )

    {resp.status, resp.body}
  end

  defp get_json(ctx, path, caps) do
    resp =
      CommaWeb.TestSupport.RouterClient.request!(
        :get,
        path,
        headers: auth_headers(ctx, caps),
        retry: false
      )

    {resp.status, resp.body}
  end
end
