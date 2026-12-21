defmodule CommaWeb.ProactiveTrImageTest do
  use SystemsClock.Case, async: false
  @moduletag :capture_log

  alias Comma.Data.{
    EphemeralProactiveDraft,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{ProactiveDrafts, Repo}
  alias CommaWeb.{ProactiveDraftWorker, ProactiveImage, ProactiveTr}
  alias SalixIM.{Conversations, MailInteraction}
  alias SalixStore.Ids

  @root_key "slack:acme/C0IMAGE001/1796900000.000100"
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
      "router_agent_id" => router["agent_id"],
      "billing_owner" => %{"billing_account_id" => "acct_img_#{tenant}", "surface" => "comma"}
    })

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "img-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, session} = Comma.Accounts.create_session(user["id"])

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, false)
    SystemsRuntime.put_env(:comma_core, :proactivity_user_ids, [user["id"]])
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_img_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_img_#{tenant}",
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

    png_16 = valid_png(16, 16)

    start_supervised!(
      {Fake,
       %{
         now: @t0,
         log: [],
         decide: %{r: 6_000, t: 5_000, image: 9_100, reopen: 0},
         media_config: %{
           "image_config" => %{
             "provider" => "openai",
             "model" => "gpt-image-1",
             "credential_scope" => "platform",
             "provider_config" => %{"base_url" => "https://img.example", "api_key" => "sk-x"}
           }
         },
         image_brief: %{
           "abstain" => false,
           "title" => "Flow diagram",
           "caption_markdown" => "Overview caption.",
           "image_prompt" => "Clean diagram of two services."
         },
         image_resp: {:ok, %{b64: Base.encode64(png_16), mime_type: "image/png"}},
         task_create_ok: true,
         tasks: %{},
         written_files: %{}
       }}
    )

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, ports())

    %{
      user: user,
      session: session,
      workspace: workspace,
      group: group,
      profile: profile,
      png_16: png_16
    }
  end

  test "dual-device capability gating, near-2MiB preview + lease_only renewal + row_generation, and apply attachment",
       ctx do
    big_png = valid_png(128, 128, 1_950_000)
    Fake.put(:image_resp, {:ok, %{b64: Base.encode64(big_png), mime_type: "image/png"}})

    # Trigger queues an image draft job.
    {200, trig} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_new", "window_switch"),
        ["proactive-image"]
      )

    assert trig["lane"] == "R"
    [job] = Fake.calls(:enqueue)
    assert job.changes.args["artifact_kind"] == "image"
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})

    # Old client (no proactive-image) hits idle_pause first: 0 lease, 0 delivered, 0 ordinary spend.
    {200, old_res} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_old", "idle_pause"),
        []
      )

    assert old_res["skipped_reason"] == "unsupported_artifact_kind"
    assert old_res["claimed"] == false

    row = ProactiveDrafts.for_root(ctx.workspace.id, ctx.user["id"], trig["root_key"])
    assert is_nil(row.claimed_device_id)
    assert is_nil(row.artifact_bytes)

    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    entry = MailInteraction.tr_entries(conv)[row.mail_key]
    assert is_nil(get_in(entry, ["tr", "delivered"]))
    assert get_in(conv, ["metadata", "proactive", "ordinary_used"]) in [nil, 0]

    # Old client list_drafts hides image; preview & apply(save_local_ack) return 409.
    {200, old_list} =
      get_json(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}", [])

    assert old_list["drafts"] == []

    {409, old_prev} =
      get_json(
        ctx,
        "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}",
        []
      )

    assert old_prev["error"] == "unsupported_artifact_kind"

    {409, old_ack} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{URI.encode_www_form(row.mail_key)}/apply",
        %{
          "workspace_id" => ctx.workspace.id,
          "lane" => "R",
          "intent_epoch" => row.intent_epoch,
          "mode" => "save_local_ack",
          "draft_id" => row.id,
          "draft_rev" => 1,
          "burn_after_save" => true
        },
        []
      )

    assert old_ack["error"] == "unsupported_artifact_kind"

    # New client with proactive-image subsequently claims the same draft!
    {200, new_res} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_new", "idle_pause"),
        ["proactive-image"]
      )

    assert new_res["claimed"] == true
    assert new_res["proposal"]["artifact_kind"] == "image"

    # Full first-read preview returns base64 matching exact ~1.95 MiB bytes + no-store.
    {200, prev, headers} =
      get_json_with_headers(
        ctx,
        "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}",
        ["proactive-image"]
      )

    assert "no-store" in Map.get(headers, "cache-control", [])
    assert prev["artifact_kind"] == "image"
    assert prev["artifact_mime"] == "image/png"
    assert Base.decode64!(prev["image_base64"]) == big_png

    # lease_only=1 without expected_draft_rev is 400; with expected_draft_rev returns lease-only shape (no bytes/markdown).
    {400, _} =
      get_json(
        ctx,
        "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}&lease_only=1",
        ["proactive-image"]
      )

    {200, lease} =
      get_json(
        ctx,
        "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=1&lease_only=1",
        ["proactive-image"]
      )

    assert lease["lease_only"] == true
    assert lease["row_generation"] == prev["row_generation"]
    refute Map.has_key?(lease, "image_base64")
    refute Map.has_key?(lease, "body_markdown")

    # Discard + undo increments row_generation, reflected in lease_only=1.
    {200, disc} =
      post_json(
        ctx,
        "/v1/comma/proactive/drafts/#{row.id}/discard",
        %{"workspace_id" => ctx.workspace.id, "draft_rev" => 1},
        ["proactive-image"]
      )

    {200, _} =
      post_json(
        ctx,
        "/v1/comma/proactive/drafts/#{row.id}/undo-discard",
        %{"workspace_id" => ctx.workspace.id, "row_generation" => disc["row_generation"]},
        ["proactive-image"]
      )

    {200, lease2} =
      get_json(
        ctx,
        "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=1&lease_only=1",
        ["proactive-image"]
      )

    assert lease2["row_generation"] == prev["row_generation"] + 1

    # Apply(mode: "task"): if task create fails, PG row stays; when it succeeds, bytes match and PG row is deleted.
    Fake.put(:task_create_ok, false)

    {503, _} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{URI.encode_www_form(row.mail_key)}/apply",
        %{
          "workspace_id" => ctx.workspace.id,
          "lane" => "R",
          "intent_epoch" => row.intent_epoch,
          "mode" => "task",
          "draft_id" => row.id,
          "draft_rev" => 1
        },
        ["proactive-image"]
      )

    assert Repo.get(EphemeralProactiveDraft, row.id) != nil

    Fake.put(:task_create_ok, true)

    {200, applied} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{URI.encode_www_form(row.mail_key)}/apply",
        %{
          "workspace_id" => ctx.workspace.id,
          "lane" => "R",
          "intent_epoch" => row.intent_epoch,
          "mode" => "task",
          "draft_id" => row.id,
          "draft_rev" => 1
        },
        ["proactive-image"]
      )

    assert applied["ok"] == true
    assert is_nil(Repo.get(EphemeralProactiveDraft, row.id))
    [{_, _, _, attached1}, {_, _, _, attached}] = Fake.calls(:attach)
    assert attached1.bytes == big_png
    assert attached.kind == "image"
    assert attached.mime == "image/png"
    assert attached.bytes == big_png

    # S2: old client replaying Apply on already-created image Task still gets 409 unsupported_artifact_kind.
    {409, old_replay} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{URI.encode_www_form(row.mail_key)}/apply",
        %{
          "workspace_id" => ctx.workspace.id,
          "lane" => "R",
          "intent_epoch" => row.intent_epoch,
          "mode" => "task",
          "draft_id" => row.id,
          "draft_rev" => 1
        },
        []
      )

    assert old_replay["error"] == "unsupported_artifact_kind"
  end

  test "unauthorized funding source makes 0 outbound calls; eval kind rules and fail-closed image validation",
       ctx do
    # Tenant API key without platform scope or explicit proactive_image_enabled => 0 brief & 0 image calls.
    Fake.put(:media_config, %{
      "image_config" => %{
        "provider" => "openai",
        "model" => "gpt-image-1",
        "credential_scope" => "tenant",
        "provider_config" => %{"base_url" => "https://img.example", "api_key" => "sk-tenant"}
      }
    })

    {200, trig} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_new", "window_switch"),
        ["proactive-image"]
      )

    assert trig["lane"] == nil
    assert Fake.calls(:image_brief) == []
    assert Fake.calls(:image_gen) == []

    # Decode/verify fail-closed checks: URL-only, bad magic, > 4096 px, > 2 MiB.
    assert {:error, :image_invalid_format} =
             ProactiveImage.decode_and_verify(%{url: "https://example.com/a.png"})

    assert {:error, :image_invalid_format} =
             ProactiveImage.decode_and_verify(%{
               b64: Base.encode64("not-an-image"),
               mime_type: "image/png"
             })

    assert {:error, :image_invalid_format} =
             ProactiveImage.decode_and_verify(%{
               b64: Base.encode64(valid_png(5000, 100)),
               mime_type: "image/png"
             })

    assert {:error, :image_too_large} =
             ProactiveImage.decode_and_verify(%{
               b64: Base.encode64(valid_png(16, 16, 2_097_200)),
               mime_type: "image/png"
             })

    # Legacy eval (no "kind" key) allows "prd" and rejects "image"; explicit "kind" => nil rejects both.
    Fake.put(:media_config, %{
      "image_config" => %{
        "provider" => "openai",
        "model" => "gpt-image-1",
        "credential_scope" => "platform",
        "provider_config" => %{"base_url" => "https://img.example", "api_key" => "sk-p"}
      }
    })

    # Trigger with scores below both bars => eval has explicit "kind" => nil (advance clock past cooldown + new rev).
    Fake.put(:now, @t0 + 6 * 60_000)
    Fake.put(:msg_text, "Let's open a task for the API migration.")
    Fake.put(:decide, %{r: 4_000, t: 9_000, image: 4_000, reopen: 0})

    {200, t_res} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_new", "idle_pause"),
        ["proactive-image"]
      )

    assert t_res["lane"] == "T"

    # Manually running draft worker for explicit kind: nil does nothing (0 brief, 0 image).
    assert :ok =
             ProactiveTr.draft(%{
               "workspace_id" => ctx.workspace.id,
               "owner_id" => ctx.user["id"],
               "anchor_type" => "slack",
               "anchor_key" => @root_key,
               "root_key" => t_res["root_key"],
               "evidence_rev" => t_res["proposal"]["evidence_rev"],
               "reset_generation" => ctx.profile.proactive_reset_generation,
               "artifact_kind" => "image"
             })

    assert Fake.calls(:image_brief) == []
    assert Fake.calls(:image_gen) == []
  end

  test "B1 runtime.exs Config.Reader + rollout vs funding separation, B2 mid-flight disable, B4 real billing_account_id & fail-closed, B5 cache kind stability, and #9 brief title type guard",
       ctx do
    # B1: real Config.Reader against systems/config/runtime.exs
    tmp_path =
      Path.join(
        System.tmp_dir!(),
        "cue_rt_img_#{SystemsRuntime.Proc.unique_integer([:positive])}.json"
      )

    File.write!(
      tmp_path,
      Jason.encode!(%{
        "comma" => %{
          "proactivity_enabled" => true,
          "proactive_image_user_ids" => ["usr_in"]
        }
      })
    )

    on_exit(fn -> File.rm(tmp_path) end)
    old_cfg = System.get_env("SALIX_CONFIG_PATH")
    System.put_env("SALIX_CONFIG_PATH", tmp_path)

    on_exit(fn ->
      if old_cfg,
        do: System.put_env("SALIX_CONFIG_PATH", old_cfg),
        else: System.delete_env("SALIX_CONFIG_PATH")
    end)

    rt = Config.Reader.read!(Path.expand("../../../config/runtime.exs", __DIR__), env: :test)
    cc = Keyword.fetch!(rt, :comma_core)
    assert cc[:proactivity_enabled] == true
    assert cc[:proactive_image_enabled] == nil
    assert cc[:proactive_image_user_ids] == ["usr_in"]
    assert cc[:proactive_image_allow_tenant_pool] == false

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, cc[:proactivity_enabled])
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, cc[:proactive_image_enabled])
    SystemsRuntime.put_env(:comma_core, :proactive_image_user_ids, cc[:proactive_image_user_ids])

    SystemsRuntime.put_env(
      :comma_core,
      :proactive_image_allow_tenant_pool,
      cc[:proactive_image_allow_tenant_pool]
    )

    assert Comma.Proactivity.Availability.enabled_for?("usr_in") == true
    assert Comma.Proactivity.Availability.image_enabled_for?("usr_in") == true
    assert Comma.Proactivity.Availability.image_enabled_for?("usr_out") == false

    # Rollout allowlist does NOT authorize tenant pool without explicit funding permission (even if workspace map has fake key).
    tenant_cfg = %{
      "image_config" => %{
        "provider" => "openai",
        "model" => "gpt-image-1",
        "credential_scope" => "tenant",
        "provider_config" => %{"base_url" => "https://img.example", "api_key" => "sk-t"}
      }
    }

    fake_scope = %{workspace: %{"router_agent_id" => "agt_r", "proactive_image_enabled" => true}}

    assert {:error, :image_unconfigured} =
             ProactiveImage.approved_config(fake_scope, fn _ -> {:ok, tenant_cfg} end)

    # Restore user toggle for remaining checks
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    # #9: brief title non-string (map/list/number) returns :image_invalid_format without crashing
    valid_scope = %{
      owner_id: ctx.user["id"],
      workspace_id: ctx.workspace.id,
      workspace: %{
        "salix_tenant_id" => ctx.workspace.salix_tenant_id,
        "default_group_id" => ctx.group,
        "router_agent_id" => ctx.workspace.salix_router_agent_id
      }
    }

    for bad_title <- [%{"a" => 1}, [1, 2], 42] do
      assert {:error, :image_invalid_format} =
               ProactiveImage.generate(
                 valid_scope,
                 %{"title" => "Fallback", "owner_ids" => ["UOWNER01"], "messages" => []},
                 fn -> {:ok, %{}} end,
                 %{
                   image_brief: fn _, _ ->
                     {:ok,
                      %{
                        "abstain" => false,
                        "title" => bad_title,
                        "caption_markdown" => "Cap",
                        "image_prompt" => "Box"
                      }}
                   end,
                   image_gen: fn _, _, _ -> flunk("image_gen must not run on bad title") end
                 }
               )
    end

    # R3: real RecommendationRenderer.proactive_image_brief/5 + real ProactiveImage.dispatch_image_gen/3
    # across 4 sequences: missing group / nil billing_owner, whitespace "   ", cleared mid-flight before brief, valid.
    SalixAgent.TestSupport.configure_platform_models!()
    r3_llm_calls = start_supervised!({Agent, fn -> [] end}, id: :r3_llm_calls)
    r3_img_hits = start_supervised!({Agent, fn -> 0 end}, id: :r3_img_hits)

    defmodule R3LlmClient do
      def complete_stream(_messages, _tools, _on_delta, llm_opts) do
        Agent.update(:r3_llm_calls_reg, &[llm_opts | &1])

        {:final,
         Jason.encode!(%{
           "abstain" => false,
           "title" => "Flow",
           "caption_markdown" => "Cap",
           "image_prompt" => "Box"
         }), %{}}
      end
    end

    defmodule R3ImgPlug do
      def init(h), do: h

      def call(conn, h) do
        Agent.update(h, &(&1 + 1))

        png =
          <<0x89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 4, 0, 0, 0, 4, 8, 2, 0, 0,
            0>>

        body =
          Jason.encode!(%{
            "data" => [%{"b64_json" => Base.encode64(png)}],
            "output_format" => "png"
          })

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, body)
      end
    end

    Process.register(r3_llm_calls, :r3_llm_calls_reg)
    old_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_agent, :llm, R3LlmClient)

    on_exit(fn ->
      if old_llm,
        do: SystemsRuntime.put_env(:salix_agent, :llm, old_llm),
        else: SystemsRuntime.delete_env(:salix_agent, :llm)
    end)

    r3_base = SalixIM.TestSupport.BanditServer.serve_plug!(R3ImgPlug, r3_img_hits)

    r3_cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => r3_base, "api_key" => "sk-p"}
    }

    router_model = %{"kind" => "platform", "tier" => "router"}

    for {case_name, grp_id, setup_fn, live_cfg_fn, expected_brief, expected_img} <- [
          {:missing_group, Ids.new_group_id(ctx.workspace.salix_tenant_id), fn _ -> :ok end,
           fn _ -> {:ok, r3_cfg} end, 0, 0},
          {:nil_billing_owner, Ids.new_group_id(ctx.workspace.salix_tenant_id),
           fn gid ->
             SalixAgent.TestSupport.create_control_group!(gid, %{
               "router_agent_id" => ctx.workspace.salix_router_agent_id,
               "billing_owner" => nil
             })
           end, fn _ -> {:ok, r3_cfg} end, 0, 0},
          {:blank_billing_id, Ids.new_group_id(ctx.workspace.salix_tenant_id),
           fn gid ->
             SalixAgent.TestSupport.create_control_group!(gid, %{
               "router_agent_id" => ctx.workspace.salix_router_agent_id,
               "billing_owner" => %{"billing_account_id" => "   "}
             })
           end, fn _ -> {:ok, r3_cfg} end, 0, 0},
          {:cleared_before_brief, Ids.new_group_id(ctx.workspace.salix_tenant_id),
           fn gid ->
             SalixAgent.TestSupport.create_control_group!(gid, %{
               "router_agent_id" => ctx.workspace.salix_router_agent_id,
               "billing_owner" => %{"billing_account_id" => "ba_r3_initial"}
             })
           end,
           fn gid ->
             SalixAgent.TestSupport.create_control_group!(gid, %{
               "router_agent_id" => ctx.workspace.salix_router_agent_id,
               "billing_owner" => nil
             })

             {:ok, r3_cfg}
           end, 0, 0},
          {:valid_billing_owner, Ids.new_group_id(ctx.workspace.salix_tenant_id),
           fn gid ->
             SalixAgent.TestSupport.create_control_group!(gid, %{
               "router_agent_id" => ctx.workspace.salix_router_agent_id,
               "billing_owner" => %{"billing_account_id" => "ba_r3_ok", "surface" => "comma"}
             })
           end, fn _ -> {:ok, r3_cfg} end, 1, 1}
        ] do
      Agent.update(r3_llm_calls, fn _ -> [] end)
      Agent.update(r3_img_hits, fn _ -> 0 end)
      setup_fn.(grp_id)

      ws = %{
        "salix_tenant_id" => ctx.workspace.salix_tenant_id,
        "default_group_id" => grp_id,
        "router_agent_id" => ctx.workspace.salix_router_agent_id
      }

      s = %{owner_id: ctx.user["id"], workspace_id: ctx.workspace.id, workspace: ws}

      res =
        ProactiveImage.generate(
          s,
          %{"title" => "Flow", "owner_ids" => ["UOWNER01"], "messages" => []},
          fn -> live_cfg_fn.(grp_id) end,
          %{
            image_brief: fn input, opts ->
              CommaWeb.RecommendationRenderer.proactive_image_brief(
                ws,
                router_model,
                input,
                Keyword.fetch!(opts, :max_tokens),
                10_000
              )
            end,
            image_gen: &ProactiveImage.dispatch_image_gen/3
          }
        )

      brief_calls = Agent.get(r3_llm_calls, & &1)
      img_hits = Agent.get(r3_img_hits, & &1)

      assert {case_name, length(brief_calls), img_hits} ==
               {case_name, expected_brief, expected_img}

      if case_name == :valid_billing_owner do
        assert {:ok, %{artifact_kind: "image"}} = res
        [brief_opts] = brief_calls
        assert brief_opts["billing_context"]["billing_account_id"] == "ba_r3_ok"
        assert brief_opts["settlement"] == "record"
        assert brief_opts["entrypoint"] == "proactive_tr_image"
      else
        assert res == {:error, :image_unconfigured}
      end
    end

    # B2: disabling switch during image_brief prevents image_gen from running (0 calls)
    gen_calls = start_supervised!({Agent, fn -> 0 end}, id: :b2_gen_calls)

    assert {:error, :image_unconfigured} =
             ProactiveImage.generate(
               valid_scope,
               %{"title" => "Flow", "owner_ids" => ["UOWNER01"], "messages" => []},
               fn ->
                 if Comma.Proactivity.Availability.image_enabled_for?(ctx.user["id"]),
                   do: {:ok, %{}},
                   else: {:error, :image_unconfigured}
               end,
               %{
                 image_brief: fn _, _ ->
                   SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, false)

                   {:ok,
                    %{
                      "abstain" => false,
                      "title" => "Flow",
                      "caption_markdown" => "Cap",
                      "image_prompt" => "Box"
                    }}
                 end,
                 image_gen: fn _, _, _ ->
                   Agent.update(gen_calls, &(&1 + 1))
                   {:ok, %{}}
                 end
               }
             )

    assert Agent.get(gen_calls, & &1) == 0

    # B4: dispatch_image_gen fails closed with 0 HTTP calls when GroupContext lacks billing_account_id;
    # with valid billing_account_id, BillingCore.Metering.LLMMetering.usage_row/1 gets real billing_account_id + settlement=="record".
    hits = start_supervised!({Agent, fn -> 0 end}, id: :b4_hits)
    meter_events = start_supervised!({Agent, fn -> [] end}, id: :b4_meter)

    defmodule B4Plug do
      def init(h), do: h

      def call(conn, h) do
        Agent.update(h, &(&1 + 1))

        png =
          <<0x89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 4, 0, 0, 0, 4, 8, 2, 0, 0,
            0>>

        body =
          Jason.encode!(%{
            "data" => [%{"b64_json" => Base.encode64(png)}],
            "output_format" => "png"
          })

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, body)
      end
    end

    defmodule B4Meter do
      def before_llm_call(c), do: %{allowed: true, settlement: c[:settlement]}

      def after_llm_call(c) do
        Agent.update(:b4_meter_reg, &[c | &1])
        :ok
      end
    end

    Process.register(meter_events, :b4_meter_reg)
    old_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, B4Meter)

    on_exit(fn ->
      if old_meter,
        do: SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, old_meter),
        else: SystemsRuntime.delete_env(:salix_agent, :llm_metering_mod)
    end)

    base = SalixIM.TestSupport.BanditServer.serve_plug!(B4Plug, hits)

    img_cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => base, "api_key" => "sk-p"}
    }

    missing_scope = %{
      owner_id: ctx.user["id"],
      workspace_id: ctx.workspace.id,
      workspace: %{
        "salix_tenant_id" => ctx.workspace.salix_tenant_id,
        "default_group_id" => "grp_missing",
        "router_agent_id" => ctx.workspace.salix_router_agent_id
      }
    }

    assert {:error, :image_unconfigured} =
             ProactiveImage.dispatch_image_gen("box", img_cfg, missing_scope)

    assert Agent.get(hits, & &1) == 0

    SalixAgent.TestSupport.create_control_group!(ctx.group, %{
      "router_agent_id" => ctx.workspace.salix_router_agent_id,
      "billing_owner" => %{
        "billing_account_id" => "ba_real_123",
        "surface" => "comma",
        "product_owner_type" => "workspace",
        "product_owner_id" => ctx.workspace.id
      }
    })

    ok_scope = %{
      owner_id: ctx.user["id"],
      workspace_id: ctx.workspace.id,
      workspace: %{
        "salix_tenant_id" => ctx.workspace.salix_tenant_id,
        "default_group_id" => ctx.group,
        "router_agent_id" => ctx.workspace.salix_router_agent_id
      }
    }

    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)
    assert {:ok, %{b64: _}} = ProactiveImage.dispatch_image_gen("box", img_cfg, ok_scope)
    assert Agent.get(hits, & &1) == 1
    [fact | _] = Agent.get(meter_events, & &1)
    assert fact.settlement == "record"
    row = BillingCore.LLMMetering.usage_row(fact)
    assert row["billing_account_id"] == "ba_real_123"
    assert row["billing_account_id"] != "unattributed"
    assert row["entrypoint"] == "proactive_tr_image"

    # B5: cached eval["kind"] == "image" is fixed even if switch flips off; and when switch is off on fresh eval, Decide gets no "image" question.
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)
    Fake.put(:decide, %{r: 8_500, t: 5_000, image: 9_100, reopen: 0})

    {200, r1} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_new", "window_switch"),
        ["proactive-image"]
      )

    assert r1["lane"] == "R"
    [j1] = Fake.calls(:enqueue)
    assert j1.changes.args["artifact_kind"] == "image"

    # Turn image off and re-trigger same evidence_rev after cooldown: P2-8 degrades cached "image" to "prd" (since r_bp >= bar)!
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, false)
    Fake.put(:now, @t0 + 6 * 60_000)

    {200, r2} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_new", "window_switch"),
        ["proactive-image"]
      )

    assert r2["lane"] == "R"
    [_, j2] = Fake.calls(:enqueue)
    assert j2.changes.args["artifact_kind"] == "prd"

    # Fresh eval while image is OFF: Decide questions must NOT include "image".
    Fake.put(:now, @t0 + 12 * 60_000)
    Fake.put(:msg_text, "Fresh thread while image is disabled.")

    {200, _} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_new", "window_switch"),
        ["proactive-image"]
      )

    decide_qs = Fake.calls(:decide_questions) |> List.last()
    refute Map.has_key?(decide_qs, "image")
  end

  defp valid_png(w, h, pad \\ 0) do
    hdr =
      <<0x89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", w::32-big, h::32-big, 8, 2, 0, 0, 0>>

    if pad > byte_size(hdr), do: hdr <> :binary.copy(<<0>>, pad - byte_size(hdr)), else: hdr
  end

  defp trigger_body(ctx, device_id, bp) do
    %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "slack",
      "anchor_key" => @root_key,
      "breakpoint_kind" => bp,
      "device_id" => device_id,
      "auth_epoch" => 1,
      "client_ts" => @t0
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
        read: fn _op, %{"key" => "slack:acme/C0IMAGE001/" <> _}, _scope ->
          {:ok,
           %{
             "title" => "Architecture diagram",
             "complete" => true,
             "subject" => "slack:TACME001:UOWNER01",
             "content" => Fake.get(:msg_text) || "Let's sketch the two-service flow.",
             "refs" => [],
             "messages" => [
               %{
                 "id" => "1796900000.000100",
                 "ts" => "1796900000.000100",
                 "author_id" => "UOWNER01",
                 "text" => Fake.get(:msg_text) || "Let's sketch the two-service flow."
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
                 "reopen" => %{"probability_bp" => d.reopen}
               }
             }}
        end
      end,
      media_resolver: fn _rid -> {:ok, Fake.get(:media_config)} end,
      image_brief: fn input, opts ->
        Fake.log(:image_brief, {input, opts})
        {:ok, Fake.get(:image_brief)}
      end,
      image_gen: fn prompt, cfg, scope ->
        Fake.log(:image_gen, {prompt, cfg, scope.owner_id})
        Fake.get(:image_resp)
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
          {:ok, [%{"type" => "file", "file_name" => "draft.png"}]}
        end
      },
      enqueue: fn job ->
        Fake.log(:enqueue, job)
        {:ok, job}
      end,
      worker_anchors: fn _group -> [] end
    }
  end

  test "P1-1: background image drafts retain usage reservation (2/day cap + same-evidence dedup)",
       ctx do
    # 1st image draft succeeds and consumes 1 of 2 daily image slots
    {200, %{"lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "dev_img_1", "window_switch"),
        ["proactive-image"]
      )

    job1 = List.last(Fake.calls(:enqueue))
    assert job1.changes.args["artifact_kind"] == "image"
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job1.changes.args, attempt: 1})

    # Same evidence_rev must be deduped in ProactiveTrUsage (:already_dispatched)
    now_dt = DateTime.from_unix!(@t0 * 1000, :microsecond)

    assert {:error, :already_dispatched} =
             Comma.ProactiveTrUsage.reserve_draft(
               ctx.user["id"],
               ctx.workspace.id,
               "image",
               job1.changes.args["root_key"],
               job1.changes.args["evidence_rev"],
               now_dt
             )

    # 2nd image draft on a different root succeeds and consumes 2 of 2 daily image slots
    Fake.put(:now, @t0 + 200_000)
    root2 = "slack:acme/C0IMAGE001/1796900000.000200"

    {200, %{"lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        %{trigger_body(ctx, "dev_img_2", "window_switch") | "anchor_key" => root2},
        ["proactive-image"]
      )

    job2 = List.last(Fake.calls(:enqueue))
    assert job2.changes.args["artifact_kind"] == "image"
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job2.changes.args, attempt: 1})

    # 3rd image draft must hit the 2/day image cap (snoozed, 0 image_gen calls!)
    Fake.put(:now, @t0 + 400_000)
    root3 = "slack:acme/C0IMAGE001/1796900000.000300"

    {200, %{"lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        %{trigger_body(ctx, "dev_img_3", "window_switch") | "anchor_key" => root3},
        ["proactive-image"]
      )

    job3 = List.last(Fake.calls(:enqueue))
    assert job3.changes.args["artifact_kind"] == "image"
    gen_before_3 = length(Fake.calls(:image_gen))
    assert {:snooze, secs} = ProactiveTr.draft(job3.changes.args)
    assert secs > 60
    assert length(Fake.calls(:image_gen)) == gen_before_3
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
    {status, body, _} = get_json_with_headers(ctx, path, caps)
    {status, body}
  end

  defp get_json_with_headers(ctx, path, caps) do
    resp =
      CommaWeb.TestSupport.RouterClient.request!(
        :get,
        path,
        headers: auth_headers(ctx, caps),
        retry: false
      )

    {resp.status, resp.body, resp.headers}
  end
end
