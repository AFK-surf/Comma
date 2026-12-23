defmodule CommaWeb.ProactiveTrTest do
  use SystemsClock.Case, async: false

  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]

  alias Comma.Data.{
    EphemeralProactiveDraft,
    MemberSourceState,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{MemberSourceItems, ProactiveDrafts, Repo}
  alias SalixIM.{Conversations, MailInteraction}
  alias SalixStore.Ids

  @root_url "https://acme.slack.com/archives/C0FEATURE1/p1796900000000100"
  @root_key "slack:acme/C0FEATURE1/1796900000.000100"
  @issue_key "github:acme/billing/issues/42"
  @t0 1_796_910_000_000

  defmodule Fake do
    @moduledoc false
    use Agent

    def start_link(state), do: Agent.start_link(fn -> state end, name: __MODULE__)
    def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key))
    def put(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
    def update(key, fun), do: Agent.update(__MODULE__, &Map.update!(&1, key, fun))
    def log(kind, value), do: update(:log, &[{kind, value} | &1])

    def calls(kind),
      do:
        get(:log)
        |> Enum.filter(&(elem(&1, 0) == kind))
        |> Enum.map(&elem(&1, 1))
        |> Enum.reverse()
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    old =
      for {app, key} <- [{:salix_store, :s3_backend}, {:comma_web, :proactive_tr_ports}],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      Enum.each(old, fn {app, key, value} ->
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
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

    SalixAgent.TestSupport.create_control_group!(group, %{"router_agent_id" => router["agent_id"]})

    {user, session} = user!()
    proactivity!(enabled: false, user_ids: [user["id"]])

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_tr_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_tr_#{tenant}",
        name: "Personal",
        status: "active"
      })

    member!(workspace, user, "owner")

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
        sources: [source("ca_slack", "slack"), source("ca_github", "github")]
      )
      |> Repo.update!()

    start_supervised!({Fake, fake_state()})
    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, ports())

    %{
      user: user,
      session: session,
      workspace: workspace,
      group: group,
      profile: profile
    }
  end

  # --- Fixtures

  defp fake_state do
    %{
      now: @t0,
      log: [],
      objects: %{@root_key => thread(), @issue_key => issue()},
      access: %{},
      decide: %{pregate: {"escalate", 6_000}, r: 9_300, t: 7_000, reopen: 0},
      prd: prd(),
      workers: [],
      grants: ["slack", "github"],
      tasks: %{}
    }
  end

  defp thread(extra \\ []) do
    %{
      "title" => "Invoice bulk export",
      "complete" => true,
      "messages" =>
        [
          msg(
            "1796900000.000100",
            "UPM00001",
            "Goal: invoice export. A) CSV, B) scheduled email. <@UOWNER01> can you own it? https://github.com/acme/billing/issues/42"
          ),
          msg("1796900060.000200", "UOWNER01", "Yes, I will take it.")
        ] ++ extra
    }
  end

  defp issue do
    %{
      "title" => "Invoice bulk export",
      "complete" => true,
      "state" => "open",
      "messages" => [
        msg("issue-42", "2002", "A) CSV, B) scheduled email. Discussion: " <> @root_url),
        msg("9001", "2002", "Decision: ship only A (CSV). B moves to next quarter.")
      ]
    }
  end

  defp msg(id, author, text), do: %{"id" => id, "ts" => id, "author_id" => author, "text" => text}

  defp prd do
    %{
      "title" => "Invoice export: CSV",
      "abstain" => false,
      "verbatim_facts" => [
        %{"text" => "The goal is A and B.", "cites" => ["root#1796900000.000100"]}
      ],
      "agreed_scope" => [%{"text" => "Ship A: CSV export.", "cites" => ["e1#9001"]}],
      "deferred" => [
        %{"text" => "B: scheduled email moves to next quarter.", "cites" => ["e1#9001"]}
      ],
      "open_questions" => []
    }
  end

  defp ports do
    %{
      clock: fn -> %{now_ms: Fake.get(:now)} end,
      sources: %{
        grants: fn _workspace, _owner, _profile ->
          %{
            "slack" =>
              grant("ca_slack", "slack", %{
                "provider_user_id" => "UOWNER01",
                "provider_workspace_id" => "TACME001"
              }),
            "gmail" => grant("ca_gmail", "gmail", %{"provider_mailbox" => "owner@example.test"}),
            "outlook" => grant("ca_outlook", "outlook", %{"provider_user_id" => "UOWNER01"}),
            "github" => grant("ca_github", "github", %{"provider_user_id" => "1001"})
          }
          |> Map.take(Fake.get(:grants))
        end,
        read: fn op, %{"key" => key}, _scope ->
          Fake.log(:read, {op, key})

          # A slow permission probe: the clock moves while it runs.
          advance_by = Fake.get(:advance_on_access)

          if op == :access and is_integer(advance_by),
            do: Fake.update(:now, &(&1 + advance_by))

          case Fake.get(:access)[key] do
            {:only, ^op, error} -> {:error, error}
            {:only, _other, _error} -> fake_object(key)
            nil -> fake_object(key)
            error -> {:error, error}
          end
        end
      },
      decide: fn args, entrypoint, _deadline ->
        Fake.log(:states, args["state"])
        Fake.log(:decide, entrypoint)
        d = Fake.get(:decide)

        case entrypoint do
          "proactive_tr_pregate" ->
            Fake.log(:pregate_questions, args["questions"])
            {choice, bp} = d.pregate

            {:ok,
             %{
               "answers" => %{
                 "gate" => %{"choice" => choice, "probabilities_bp" => %{choice => bp}}
               }
             }}

          "proactive_tr_evaluate" ->
            Fake.log(:decide_questions, args["questions"])

            {:ok,
             %{
               "answers" => %{
                 "r" => %{"probability_bp" => d.r},
                 "t" => %{"probability_bp" => d.t},
                 "image" => %{"probability_bp" => Map.get(d, :image, 0)},
                 "demo" => %{"probability_bp" => Map.get(d, :demo, 0)},
                 "reopen" => %{"probability_bp" => d.reopen}
               }
             }}
        end
      end,
      media_resolver: fn _rid ->
        case Fake.get(:media_config) do
          %{} = cfg -> {:ok, cfg}
          _ -> {:error, :unconfigured}
        end
      end,
      demo: fn input, opts ->
        Fake.log(:demo, {input, opts})

        case Fake.get(:during_demo) do
          hook when is_function(hook, 0) -> hook.()
          _ -> :ok
        end

        Fake.get(:demo_resp) || {:error, :unconfigured}
      end,
      image_brief: fn input, opts ->
        Fake.log(:image_brief, {input, opts})

        case Fake.get(:during_image) do
          hook when is_function(hook, 0) -> hook.()
          _ -> :ok
        end

        Fake.get(:image_brief) || {:error, :unconfigured}
      end,
      image_gen: fn prompt, cfg, scope ->
        Fake.log(:image_gen, {prompt, cfg, scope.owner_id})
        Fake.get(:image_resp) || {:error, :unconfigured}
      end,
      before_fulfill_retry: fn intent_id ->
        case Fake.get(:before_fulfill_retry) do
          hook when is_function(hook, 1) -> hook.(intent_id)
          _ -> :ok
        end
      end,
      llm: fn input, opts ->
        Fake.log(:llm, {input, opts})

        # Something happens while the model writes.
        case Fake.get(:during_llm) do
          hook when is_function(hook, 0) -> hook.()
          _ -> :ok
        end

        case Fake.get(:llm_result) do
          nil -> {:ok, Fake.get(:prd)}
          res -> res
        end
      end,
      tasks: %{
        lookup: fn _group, request_id ->
          # Something happens, once, before the Task is looked up.
          case Fake.get(:during_lookup) do
            hook when is_function(hook, 0) ->
              Fake.put(:during_lookup, nil)
              hook.()

            _ ->
              :ok
          end

          case Fake.get(:tasks)[request_id] do
            nil -> {:ok, %{"disposition" => "not_created"}}
            task_id -> {:ok, %{"conversation_id" => task_id}}
          end
        end,
        create: fn _group, _router, attrs, trusted ->
          Fake.log(:create, attrs)
          Fake.log(:trusted, trusted)

          # A create that failed before making the Task.
          if Fake.get(:fail_create) do
            {:error, :unavailable}
          else
            task_id = "cnv_task_#{map_size(Fake.get(:tasks)) + 1}"
            Fake.update(:tasks, &Map.put(&1, attrs["client_request_id"], task_id))

            if Fake.get(:drop_create_answer),
              do: {:error, :closed},
              else: {:ok, %{"conversation_id" => task_id}}
          end
        end,
        attach: fn _router, draft_id, rev, body ->
          Fake.log(:attach, {draft_id, rev, body})

          {:ok,
           [
             %{
               "type" => "file",
               "path" => "/uploads/proactive/#{draft_id}-r#{rev}/prd.md",
               "file_name" => "prd.md"
             }
           ]}
        end
      },
      enqueue: fn job ->
        Fake.log(:enqueue, job.changes)
        {:ok, job}
      end,
      worker_anchors: fn _group -> Fake.get(:workers) end
    }
  end

  defp fake_object(key) do
    case Fake.get(:objects)[key] do
      %{} = object ->
        subject =
          if String.starts_with?(key, "slack:"),
            do: "slack:TACME001:UOWNER01",
            else: "github::1001"

        {:ok,
         object
         |> Map.put_new("subject", subject)
         |> Map.put("content", Enum.map_join(object["messages"], "\n", & &1["text"]))
         |> Map.put("refs", if(key == @issue_key, do: [@root_key], else: []))}

      nil ->
        {:error, :denied}
    end
  end

  defp proactivity!(enabled: enabled, user_ids: user_ids) do
    for {key, value} <- [proactivity_enabled: enabled, proactivity_user_ids: user_ids] do
      old = SystemsRuntime.get_env(:comma_core, key)
      SystemsRuntime.put_env(:comma_core, key, value)

      on_exit(fn ->
        if is_nil(old),
          do: SystemsRuntime.delete_env(:comma_core, key),
          else: SystemsRuntime.put_env(:comma_core, key, old)
      end)
    end
  end

  defp grant(id, app, identity) do
    %{
      source: source(id, app),
      identity: identity,
      subject: Comma.ProactiveRootIdentity.subject(app, identity)
    }
  end

  defp source(id, app),
    do: %{"connectionId" => id, "appId" => app, "kind" => "managed_oauth", "enabled" => true}

  defp user! do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "tr-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} =
      Comma.Accounts.create_session(user["id"], client_kind: "electron", client_platform: "macos")

    {user, session}
  end

  defp member!(workspace, user, role) do
    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: role,
      status: "active"
    })
  end

  # --- HTTP

  defp post(ctx, path, body, session \\ nil) do
    CommaWeb.TestSupport.RouterClient.request!(:post, path,
      json: body,
      headers: [{"authorization", "Bearer " <> (session || ctx.session)["token"]}]
    )
  end

  defp get(ctx, path) do
    CommaWeb.TestSupport.RouterClient.request!(:get, path,
      headers: [{"authorization", "Bearer " <> ctx.session["token"]}]
    )
  end

  test "only the signed-in owner's grant resolves a visible Slack channel to its archive root",
       ctx do
    ws = ctx.workspace
    owner = ctx.user
    {other, other_session} = user!()
    member!(ws, other, "member")
    proactivity!(enabled: true, user_ids: [])
    SystemsRuntime.delete_env(:comma_web, :proactive_tr_ports)
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    on_exit(fn ->
      if is_nil(previous),
        do: SystemsRuntime.delete_env(:comma_web, :recommendation_oauth_http_options),
        else: SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    Req.Test.set_req_test_to_shared()
    path = "/v1/comma/proactive/slack-channel"
    channel = "C0FEATURE1"
    body = %{workspace_id: ws.id, team: "TACME001", channel: channel}
    assert %{status: 403} = post(ctx, path, body)
    conn = "oauth_slack_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connection = %{
      "connection_id" => conn,
      "provider" => "slack",
      "tenant" => ws.salix_tenant_id,
      "status" => "active",
      "access_token" => "test-member",
      "scopes" => ["channels:read", "groups:read"],
      "comma_member" => %{"user_id" => owner["id"], "workspace_id" => ws.id},
      "metadata" => %{"metadata" => %{"team_id" => "TACME001", "authed_user_id" => "UOWNER01"}}
    }

    :ok = SalixStore.OAuth.put(conn, connection)

    {:ok, binding, _} =
      Salix.Control.OAuthBindings.put(
        ws.salix_tenant_id,
        ws.salix_group_id,
        "slack",
        "slack",
        conn
      )

    ctx.profile
    |> Ecto.Changeset.change(sources: [source(binding["binding_id"], "slack")])
    |> Repo.update!()

    public = %{"id" => channel, "is_channel" => true, "is_private" => false}

    stub = fn answer ->
      Req.Test.stub(__MODULE__, fn req ->
        assert Plug.Conn.get_req_header(req, "authorization") == ["Bearer test-member"]

        case req.request_path do
          "/api/auth.test" ->
            Req.Test.json(req, %{
              "ok" => true,
              "user_id" => "UOWNER01",
              "team_id" => "TACME001",
              "url" => "https://acme.slack.com/"
            })

          "/api/conversations.info" ->
            assert Plug.Conn.fetch_query_params(req).query_params["channel"] == channel

            if is_integer(answer),
              do: Plug.Conn.send_resp(req, answer, ""),
              else: Req.Test.json(req, answer)
        end
      end)
    end

    stub.(%{"ok" => true, "channel" => public})
    assert %{status: 403} = post(ctx, path, body, other_session)
    assert %{status: 403} = post(ctx, path, %{body | team: "TOTHER01"})
    assert %{status: 400} = post(ctx, path, %{body | channel: "D0FEATURE1"})

    for visible <- [public, %{public | "is_private" => true}] do
      stub.(%{"ok" => true, "channel" => visible})

      assert %{
               status: 200,
               body: %{"team" => "TACME001", "channel" => ^channel, "host" => "acme"}
             } = post(ctx, path, body)
    end

    for failure <- [429, 502, %{"ok" => false, "error" => "ratelimited"}] do
      stub.(failure)
      assert %{status: 503, body: %{"retryable" => true}} = post(ctx, path, body)
    end

    root = fn url ->
      {:ok, anchor} = SalixStore.ProactiveKernel.anchor(url)

      scope = %{
        workspace_id: ws.id,
        owner_id: owner["id"],
        grants: %{"slack" => %{subject: "slack:TACME001:UOWNER01"}}
      }

      {:ok, result} = CommaWeb.ProactiveTr.Drafts.root_for(scope, anchor)
      {result.root_key, result.mail_key}
    end

    assert root.(@root_url) ==
             root.(
               "https://acme.slack.com/archives/C0FEATURE1/p1796900000000123?thread_ts=1796900000.000100"
             )

    for answer <- [
          %{"ok" => false, "error" => "channel_not_found"},
          %{"ok" => true, "channel" => Map.put(public, "is_im", true)},
          %{"ok" => true, "channel" => Map.put(public, "is_mpim", true)},
          %{"ok" => true, "channel" => %{public | "id" => "COTHER01"}},
          %{"ok" => false, "error" => "missing_scope"}
        ] do
      stub.(answer)
      assert %{status: 403} = post(ctx, path, body)
    end

    stub.(%{"ok" => true, "channel" => public})
    :ok = SalixStore.OAuth.put(conn, %{connection | "status" => "reauthorization_required"})
    assert %{status: 403} = post(ctx, path, body)
  end

  defp trigger(ctx, device \\ "mac-a", key \\ @root_key, type \\ "slack", kind \\ "idle_pause") do
    post(ctx, "/v1/comma/proactive/anchor-trigger", %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => type,
      "anchor_key" => key,
      "breakpoint_kind" => kind,
      "device_id" => device,
      "auth_epoch" => 1,
      "client_ts" => @t0
    })
  end

  defp advance(ms) do
    Fake.update(:now, &(&1 + ms))
    if Fake.get(:actor_clock), do: SystemsClock.advance(ms)
  end

  # Evict a settled proposal by pushing 64 newer settled roots past `@tr_limit`.
  # Runs root 1 and root 64 through the full `mail_tr` observe+dismiss path so
  # `MailInteraction.tr_fit/5` performs the real eviction, while bulk-seeding
  # roots 2..63 from root 1's persisted shape with identical clock progression.
  defp evict_tr_proposal!(ctx, home, mail_key, step_ms) do
    owner = ctx.user["id"]

    observe_and_dismiss = fn i ->
      advance(step_ms)
      root = "rk1:other#{i}"
      key = MailInteraction.tr_key(root)

      assert {:ok, %{"message_id" => epoch}} =
               SalixIM.ConversationServer.mail_tr(ctx.group, home, owner, %{
                 "action" => "tr_observe",
                 "key" => key,
                 "root_key" => root,
                 "anchor" => "acme/api/issues/other#{i}",
                 "request_id" => "tr-other#{i}",
                 "evidence_rev" => "ev:other#{i}"
               })

      assert {:ok, %{"state" => "handled"}} =
               SalixIM.ConversationServer.mail_tr(ctx.group, home, owner, %{
                 "action" => "tr_dismiss",
                 "key" => key,
                 "intent_epoch" => epoch
               })

      key
    end

    first_key = observe_and_dismiss.(1)
    {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group, home)
    stored = MailInteraction.tr_entries(conversation)
    template = Map.fetch!(stored, first_key)
    base_at = template["changed_at"]

    seeded =
      Enum.reduce(2..63, stored, fn i, acc ->
        root = "rk1:other#{i}"
        key = MailInteraction.tr_key(root)
        at = base_at + (i - 1) * step_ms
        epoch = "ep_" <> SalixStore.Ids.new_message_id()

        entry =
          template
          |> Map.put("thread_id", root)
          |> Map.put("message_id", epoch)
          |> Map.put("request_id", "tr-other#{i}")
          |> Map.put("delegate_request_id", SalixStore.Ids.new_message_id())
          |> Map.put("changed_at", at)
          |> put_in(["tr", "anchor"], "acme/api/issues/other#{i}")
          |> put_in(["tr", "rev"], "ev:other#{i}")
          |> put_in(["tr", "dismissed"], epoch)

        Map.put(acc, key, entry)
      end)

    advance(62 * step_ms)

    assert {:ok, _} =
             SalixIM.ConversationServer.update_group_conversation_metadata_key(
               ctx.group,
               home,
               "proactive_tr",
               seeded
             )

    observe_and_dismiss.(64)
    assert entry(ctx, mail_key) == nil
  end

  # The Home actor judges a delivery's deadline on its own clock
  # (`SystemsClock`), the lane computes it on the ports' clock. A test with a
  # local timezone stops the actor's clock at the ports' time plus `lag_ms`
  # (the time the lane spends between admission and the write) and moves
  # both together from then on.
  defp actor_clock!(lag_ms \\ 0) do
    SystemsClock.manual(epoch: DateTime.from_unix!(Fake.get(:now) + lag_ms, :millisecond))
    on_exit(&SystemsClock.reset/0)
    Fake.put(:actor_clock, true)
  end

  defp tokyo!(ctx) do
    Repo.get_by!(RecommendationProfile, workspace_id: ctx.workspace.id)
    |> Ecto.Changeset.change(timezone: "Asia/Tokyo")
    |> Repo.update!()
  end

  defp draft_queued!(ctx) do
    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "proposal" => nil}} = trigger(ctx)
    [%{args: args} | _] = Fake.calls(:enqueue)
    assert {:ok, row} = CommaWeb.ProactiveTr.draft(args)
    row
  end

  defp entry(ctx, key) do
    {:ok, home} =
      SalixIM.ConversationIds.group_router(elem(SalixIM.GroupDirectory.get_group(ctx.group), 1))

    {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group, home)
    MailInteraction.tr_entries(conversation)[key]
  end

  defp home!(ctx) do
    {:ok, home} =
      SalixIM.ConversationIds.group_router(elem(SalixIM.GroupDirectory.get_group(ctx.group), 1))

    home
  end

  defp notified_bucket(ctx) do
    {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group, home!(ctx))
    get_in(conversation, ["metadata", "proactive", ctx.user["id"], "notified_at"])
  end

  # --- Tests

  test "a shared Workspace or automatic messages off read nothing and propose nothing", ctx do
    {other, _} = user!()
    member!(ctx.workspace, other, "member")

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "not_eligible"}} =
             trigger(ctx)

    assert Fake.calls(:read) == [] and Fake.calls(:decide) == []
  end

  test "bodies are closed: screen text, an anchor URL or unknown keys are refused before any read",
       ctx do
    base = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "slack",
      "anchor_key" => @root_key,
      "breakpoint_kind" => "window_switch",
      "device_id" => "mac-a",
      "auth_epoch" => 1,
      "client_ts" => @t0
    }

    for extra <- [%{"anchor_url" => @root_url}, %{"excerpt" => "secret"}, %{"title" => "x"}] do
      assert %{status: 400} =
               post(ctx, "/v1/comma/proactive/anchor-trigger", Map.merge(base, extra))
    end

    assert %{status: 400} =
             post(
               ctx,
               "/v1/comma/proactive/anchor-trigger",
               Map.put(base, "anchor_type", "email")
             )

    assert Fake.calls(:read) == []

    # A document never claims and never becomes a root.
    assert %{body: %{"skipped_reason" => "document_edge_only"}} =
             trigger(ctx, "mac-a", "notion:0123456789abcdef0123456789abcdef", "notion")
  end

  test "R drafts once, one device claims it after a live re-read, and Apply recovers the same Task",
       ctx do
    row = draft_queued!(ctx)
    assert row.draft_rev == 1
    assert row.body_markdown =~ "## Deferred" and row.body_markdown =~ "scheduled email"
    assert [{input, opts}] = Fake.calls(:llm)
    assert opts[:tools] == [] and opts[:max_tokens] == CommaWeb.ProactivePrd.max_tokens()
    assert [%{"messages" => [_ | _]}] = input["edges"]

    # Home keeps the handle, never the body.
    mail_key = MailInteraction.tr_key(row.root_key)
    value = entry(ctx, mail_key)
    assert value["tr"]["draft"] == %{"draft_id" => row.id, "draft_rev" => 1}
    refute Jason.encode!(value) =~ "scheduled email"

    # A busy thread at the same evidence does not draft or interrupt again.
    assert %{body: %{"ok" => true, "claimed" => true, "proposal" => proposal}} =
             trigger(ctx, "mac-a")

    assert proposal["lane"] == "R" and proposal["draft_id"] == row.id
    assert proposal["source_kind"] == "slack"

    assert %{body: %{"ok" => false, "skipped_reason" => "already_handled"}} =
             trigger(ctx, "mac-b")

    # Preview: no-store, short lease, verified sources.
    assert %{status: 200, headers: headers, body: preview} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert headers["cache-control"] == ["no-store"]
    assert preview["valid_until_ms"] == @t0 + 60_000
    assert preview["stale_unverified"] == false and preview["discussion_updated"] == false

    # The owner can find it without a breakpoint.
    assert %{body: %{"drafts" => [%{"draft_id" => id}]}} =
             get(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}")

    assert id == row.id

    apply = %{
      "workspace_id" => ctx.workspace.id,
      "lane" => "R",
      "draft_id" => row.id,
      "draft_rev" => 1,
      "intent_epoch" => proposal["intent_epoch"],
      "mode" => "task"
    }

    path = "/v1/comma/proactive/proposals/#{URI.encode_www_form(mail_key)}/apply"

    # The Task is made, but its answer is lost.
    Fake.put(:drop_create_answer, true)
    assert %{status: 503} = post(ctx, path, apply)
    Fake.put(:drop_create_answer, false)

    # A retry naming another draft or another place is not this receipt.
    assert %{status: 409, body: %{"error" => "already_accepted"}} =
             post(ctx, path, %{apply | "draft_id" => "pdr_other"})

    assert %{status: 409, body: %{"error" => "already_accepted"}} =
             post(
               ctx,
               path,
               Map.put(apply, "target", %{
                 "kind" => "station",
                 "device_id" => "mac-a",
                 "runtime" => "codex",
                 "target_dir" => "/src",
                 "action_generation" => "lcg_1"
               })
             )

    # Save and dismiss check the draft is this root's current one.
    assert %{status: 409, body: %{"error" => "draft_mismatch"}} =
             post(ctx, path, %{
               "workspace_id" => ctx.workspace.id,
               "lane" => "R",
               "draft_id" => "pdr_other",
               "draft_rev" => 1,
               "intent_epoch" => proposal["intent_epoch"],
               "mode" => "save_local_ack",
               "burn_after_save" => true
             })

    assert %{status: 409, body: %{"error" => "draft_mismatch"}} =
             post(
               ctx,
               "/v1/comma/proactive/proposals/#{URI.encode_www_form(mail_key)}/dismiss",
               %{
                 "workspace_id" => ctx.workspace.id,
                 "intent_epoch" => proposal["intent_epoch"],
                 "draft_id" => "pdr_other"
               }
             )

    assert Repo.get(EphemeralProactiveDraft, row.id)

    # The retry recovers the same Task, made once, on the sandbox by default.
    assert %{
             status: 200,
             body: %{"ok" => true, "task_id" => "cnv_task_1", "recovered" => true} = applied
           } = post(ctx, path, apply)

    assert applied["group_id"] == ctx.group
    assert applied["conversation_id"] == "cnv_task_1"

    assert [attrs] = Fake.calls(:create)
    # The same trusted requester as an explicit Task, for the member's sandbox.
    assert Fake.calls(:trusted) == [%{requester_user_id: ctx.user["id"]}]
    assert attrs["runs_on"] == %{"kind" => "sandbox"}
    refute Map.has_key?(attrs, "proactive_local_cli")
    assert [%{"file_name" => "prd.md"}] = attrs["initial_attachments"]
    refute attrs["content"] =~ "scheduled email"

    assert attrs["client_request_id"] ==
             entry(ctx, mail_key)["acceptance_receipt"]["delegate_request_id"]

    refute Repo.get(EphemeralProactiveDraft, row.id)
    assert entry(ctx, mail_key)["task_id"] == "cnv_task_1"
    assert %{body: %{"skipped_reason" => "already_accepted"}} = trigger(ctx)
  end

  test "a discard refuses Apply from another device at once; undo restores; burn deletes", ctx do
    row = draft_queued!(ctx)
    mail_key = MailInteraction.tr_key(row.root_key)
    %{body: %{"proposal" => proposal}} = trigger(ctx, "mac-a")

    assert %{status: 200, body: discard} =
             post(ctx, "/v1/comma/proactive/drafts/#{row.id}/discard", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1
             })

    assert discard["undo_window_ms"] == 10_000 and discard["burn_at_ms"] == @t0 + 10_000
    advance(3_000)

    assert %{status: 404} =
             post(ctx, "/v1/comma/proactive/proposals/#{URI.encode_www_form(mail_key)}/apply", %{
               "workspace_id" => ctx.workspace.id,
               "lane" => "R",
               "draft_id" => row.id,
               "draft_rev" => 1,
               "intent_epoch" => proposal["intent_epoch"],
               "mode" => "task"
             })

    assert %{status: 404} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert %{status: 200} =
             post(ctx, "/v1/comma/proactive/drafts/#{row.id}/undo-discard", %{
               "workspace_id" => ctx.workspace.id,
               "row_generation" => discard["row_generation"]
             })

    # The reaper job of the undone burn leaves the row.
    burn_at = DateTime.from_unix!(@t0 + 10_000, :millisecond)
    assert ProactiveDrafts.reap(row.id, discard["row_generation"], burn_at) == 0

    %{body: again} =
      post(ctx, "/v1/comma/proactive/drafts/#{row.id}/discard", %{
        "workspace_id" => ctx.workspace.id,
        "draft_rev" => 1
      })

    reapers = Enum.filter(Fake.calls(:enqueue), &(&1.worker == "CommaWeb.ProactiveDraftReaper"))
    assert Enum.any?(reapers, &(&1.args["row_generation"] == again["row_generation"]))

    assert ProactiveDrafts.reap(
             row.id,
             again["row_generation"],
             DateTime.from_unix!(again["burn_at_ms"], :millisecond)
           ) == 1
  end

  test "a changed discussion withdraws a ready draft; revocation deletes it in the same transaction",
       ctx do
    row = draft_queued!(ctx)

    # The owner writes "hold off" after a long thread: evidence changes.
    Fake.update(:objects, fn objects ->
      Map.put(
        objects,
        @root_key,
        thread([
          msg("1796903600.000500", "UOWNER01", String.duplicate("x", 1_201) <> " hold off")
        ])
      )
    end)

    assert %{body: %{"ok" => false, "skipped_reason" => "stale_evidence"}} =
             post(ctx, "/v1/comma/proactive/proposals/claim", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "slack",
               "anchor_key" => @root_key,
               "device_id" => "mac-a",
               "auth_epoch" => 1,
               "client_ts" => @t0
             })

    refute Repo.get(EphemeralProactiveDraft, row.id)

    # Redrafted later, then the account is revoked: the draft leaves with its items.
    Fake.put(:objects, fake_state().objects)
    advance(6 * 60_000)
    Fake.update(:log, fn _ -> [] end)
    row = draft_queued!(ctx)
    :ok = MemberSourceItems.purge_source(ctx.workspace.id, "ca_slack", ctx.user["id"])
    refute Repo.get(EphemeralProactiveDraft, row.id)

    assert %{status: 404} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
             )
  end

  test "preview fails closed on object access and only a freshness blip may show a stale snapshot",
       ctx do
    row = draft_queued!(ctx)
    path = "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"

    # Removed from the private channel while OAuth still works.
    Fake.put(:access, %{@root_key => {:only, :access, :denied}})
    assert %{status: 403, body: %{"error" => "object_access_denied"}} = get(ctx, path)

    Fake.put(:access, %{@root_key => {:only, :access, :transient}})

    assert %{status: 503, body: %{"error" => "permission_unverifiable", "retryable" => true}} =
             get(ctx, path)

    Fake.put(:access, %{@root_key => {:only, :thread, :transient}})
    assert %{status: 200, body: %{"stale_unverified" => true}} = get(ctx, path)

    # Access passes, then the freshness re-read is refused: no body.
    Fake.put(:access, %{@root_key => {:only, :thread, :denied}})
    assert %{status: 403, body: body} = get(ctx, path)
    assert body == %{"error" => "object_access_denied"}

    # The linked issue's access is revoked after the preview: R Apply makes no Task.
    Fake.put(:access, %{@issue_key => {:only, :access, :denied}})
    %{body: %{"proposal" => proposal}} = trigger(ctx, "mac-a")

    assert %{status: 409, body: %{"error" => "source_revoked"}} =
             post(
               ctx,
               "/v1/comma/proactive/proposals/#{URI.encode_www_form(proposal["key"])}/apply",
               %{
                 "workspace_id" => ctx.workspace.id,
                 "lane" => "R",
                 "draft_id" => row.id,
                 "draft_rev" => 1,
                 "intent_epoch" => proposal["intent_epoch"],
                 "mode" => "task"
               }
             )

    assert Fake.calls(:create) == []
    refute entry(ctx, proposal["key"])["acceptance_receipt"]

    Fake.put(:access, %{})

    ctx.profile
    |> Ecto.Changeset.change(sources: [source("ca_github", "github")])
    |> Repo.update!()

    assert %{status: 403, body: %{"error" => "consent_revoked"}} = get(ctx, path)
  end

  test "at night in the owner's timezone a proposal is not shown; after 09:00 it is delivered without writing budget spend",
       ctx do
    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    tokyo!(ctx)
    actor_clock!()

    {:ok, home} =
      SalixIM.ConversationIds.group_router(elem(SalixIM.GroupDirectory.get_group(ctx.group), 1))

    owner = ctx.user["id"]

    state = fn ->
      {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group, home)

      [value] = conversation |> MailInteraction.tr_entries() |> Map.values()

      {value, get_in(conversation, ["metadata", "proactive", owner, "notified_at"])}
    end

    # @t0 is 22:40 in Tokyo: gated at entry with zero reads, zero evals, and no Home observation.
    assert %{body: %{"ok" => false, "skipped_reason" => "quiet_hours"}} = trigger(ctx)
    {:ok, quiet_conv} = Conversations.get_group_conversation_record(ctx.group, home)
    assert MailInteraction.tr_entries(quiet_conv) == %{}
    assert Fake.calls(:read) == []
    assert Fake.calls(:decide) == []

    # 09:05 in Tokyo: once awake, the trigger reads, evaluates, and reaches the owner.
    advance(10 * 3_600_000 + 25 * 60_000)
    assert %{body: %{"ok" => true, "lane" => "T"}} = trigger(ctx)
    assert {value, nil} = state.()
    assert value["tr"]["delivered"] == value["message_id"]
  end

  test "a ready draft waits out the night: no claim, no lease; after 09:00 it is claimed once",
       ctx do
    row = draft_queued!(ctx)
    mail_key = MailInteraction.tr_key(row.root_key)
    tokyo!(ctx)
    actor_clock!()

    # @t0 is 22:40 in Tokyo.
    assert %{body: %{"ok" => false, "skipped_reason" => "quiet_hours"}} = trigger(ctx)
    refute Repo.get(EphemeralProactiveDraft, row.id).claimed_device_id
    refute entry(ctx, mail_key)["tr"]["delivered"]
    assert notified_bucket(ctx) == nil

    # 09:05 in Tokyo.
    advance(10 * 3_600_000 + 25 * 60_000)

    assert %{body: %{"ok" => true, "claimed" => true, "proposal" => %{"draft_id" => id}}} =
             trigger(ctx)

    assert id == row.id
    assert Repo.get(EphemeralProactiveDraft, row.id).claimed_device_id == "mac-a"
    assert entry(ctx, mail_key)["tr"]["delivered"] == entry(ctx, mail_key)["message_id"]
    assert notified_bucket(ctx) == nil
  end

  # 21:59:59.900 in Tokyo the day after @t0 (22:40), within a draft's 24 hours.
  @before_quiet 23 * 3_600_000 + 20 * 60_000 - 100

  test "a claim that starts before 22:00 and writes after it is not shown", ctx do
    row = draft_queued!(ctx)
    mail_key = MailInteraction.tr_key(row.root_key)
    tokyo!(ctx)
    advance(@before_quiet)
    # Admission passes at 21:59:59.900; the lease and the re-read take 250 ms, so the Home actor
    # writes at 22:00:00.150.
    actor_clock!(250)

    assert %{body: %{"ok" => false, "skipped_reason" => "quiet_hours", "claimed" => false}} =
             trigger(ctx)

    refute entry(ctx, mail_key)["tr"]["delivered"]
    assert notified_bucket(ctx) == nil

    # The lease taken before 22:00 stays with this device (it may claim again; another waits a minute).
    assert Repo.get(EphemeralProactiveDraft, row.id).claimed_device_id == "mac-a"
  end

  test "a T proposal admitted before 22:00 and written after it is not shown",
       ctx do
    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    tokyo!(ctx)
    advance(@before_quiet)
    actor_clock!(250)

    assert %{body: %{"ok" => false, "skipped_reason" => "quiet_hours", "claimed" => false}} =
             trigger(ctx)

    {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group, home!(ctx))

    assert [value] = conversation |> MailInteraction.tr_entries() |> Map.values()
    refute value["tr"]["delivered"]
    assert notified_bucket(ctx) == nil
  end

  test "Home's commands never reach a T/R proposal; a command a pre-split row left pending finishes only by its replay",
       ctx do
    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    assert %{body: %{"ok" => true, "lane" => "T", "proposal" => proposal}} = trigger(ctx)
    home = home!(ctx)
    owner = ctx.user["id"]
    later = SystemsClock.system_time(:millisecond) + 3_600_000

    act = fn args ->
      CommaWeb.HomeMail.action(
        ctx.user,
        ctx.session,
        ctx.group,
        Map.put_new(args, "request_id", "home-#{args["action"]}")
      )
    end

    # A delivered proposal is no Home matter: Home neither lists it nor acts on it.
    {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group, home)
    assert CommaWeb.HomeMail.sources(conversation, owner) == []

    for {action, extra} <- [
          {"source", %{}},
          {"snooze", %{"run_at" => later}},
          {"notify", %{"reason" => "deliver"}},
          {"quiet", %{"reason" => "not now"}},
          {"handled", %{}}
        ] do
      assert act.(
               Map.merge(
                 %{"action" => action, "key" => proposal["key"], "generation" => 1},
                 extra
               )
             ) ==
               {:error, :mail_source_not_found},
             action
    end

    # A proposal row of the layout before `proactive_tr`, with a snooze left pending.
    root = "rk1:legacy"
    key = MailInteraction.tr_key(root)

    snooze = %{
      "action" => "snooze",
      "key" => key,
      "generation" => 3,
      "request_id" => "snooze-1",
      "run_at" => later
    }

    # As Home reserved the snooze: the next generation, its Schedule and the command pending.
    legacy = %{
      "owner_id" => owner,
      "account_id" => "proactive_root",
      "thread_id" => root,
      "message_id" => "e1",
      "state" => "snoozed",
      "automatic" => true,
      "generation" => 4,
      "run_at" => later,
      "schedule_id" => SalixStore.Ids.new_schedule_id(),
      "changed_at" => SystemsClock.system_time(:millisecond),
      "tr" => %{"anchor" => "acme/api/issues/legacy", "delivered" => "e1", "reopens" => 0},
      "pending" => %{"command" => snooze, "old_schedule_id" => nil}
    }

    stored = get_in(conversation, ["metadata", "mail_interactions"]) || %{}

    assert {:ok, _} =
             SalixIM.ConversationServer.update_group_conversation_metadata_key(
               ctx.group,
               home,
               "mail_interactions",
               Map.put(stored, key, legacy)
             )

    raw = fn ->
      {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group, home)
      get_in(conversation, ["metadata", "mail_interactions", key])
    end

    # The lane writes the same root apart, never held by it.
    assert {:ok, %{"state" => "active"}} =
             SalixIM.ConversationServer.mail_tr(ctx.group, home, owner, %{
               "action" => "tr_observe",
               "key" => key,
               "root_key" => root,
               "anchor" => "acme/api/issues/legacy",
               "request_id" => "tr-legacy",
               "evidence_rev" => "ev:legacy"
             })

    # Another command waits for it; its exact replay finishes it.
    assert act.(%{"action" => "handled", "key" => key, "generation" => 3}) ==
             {:error, :mail_operation_pending}

    assert act.(%{snooze | "request_id" => "snooze-2"}) == {:error, :mail_operation_pending}
    assert {:ok, %{"saving" => false}} = act.(snooze)
    assert %{} = finished = raw.()
    refute Map.has_key?(finished, "pending")

    # Then no command finds it, and the next Home write drops it.
    assert act.(snooze) == {:error, :mail_source_not_found}

    assert act.(%{"action" => "resume", "key" => key, "generation" => finished["generation"]}) ==
             {:error, :mail_source_not_found}

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(
               ctx.group,
               home,
               owner,
               ctx.workspace.salix_router_agent_id,
               %{
                 "action" => "present",
                 "automatic" => false,
                 "key" => MailInteraction.key("internal", "next"),
                 "request_id" => "req-next",
                 "account_id" => "internal",
                 "thread_id" => "next",
                 "message_id" => "m1",
                 "text" => "Home next"
               }
             )

    assert raw.() == nil
  end

  test "a full Home stays byte for byte while T/R proposals are written, its stale matter included",
       ctx do
    actor_clock!()
    {:ok, _, _home_ctx, home} = CommaWeb.HomeMail.context(ctx.user, ctx.session, ctx.group)
    owner = ctx.user["id"]
    router = ctx.workspace.salix_router_agent_id

    present_cmd = fn thread ->
      %{
        "action" => "present",
        "automatic" => false,
        "key" => MailInteraction.key("internal", thread),
        "request_id" => "req-#{thread}",
        "account_id" => "internal",
        "thread_id" => thread,
        "message_id" => "m1",
        "text" => "Home #{thread}"
      }
    end

    present = fn thread ->
      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(
                 ctx.group,
                 home,
                 owner,
                 router,
                 present_cmd.(thread)
               )
    end

    store = fn ->
      {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group, home)
      get_in(conversation, ["metadata", "mail_interactions"])
    end

    # One matter untouched for 20 days and not watched, then 127 recent ones: Home is full.
    # Keep `"old"`, `"home-1"`, `"home-127"`, and `"home-128"` on the full `mail_interaction`
    # path and bulk-seed the 125 interior entries from `"home-1"`'s persisted shape.
    present.("old")
    advance(20 * 86_400_000)
    present.("home-1")

    base_entries = store.()
    template = Map.fetch!(base_entries, MailInteraction.key("internal", "home-1"))

    seeded =
      Enum.reduce(2..126, base_entries, fn i, acc ->
        thread = "home-#{i}"
        cmd = present_cmd.(thread)

        command_sha256 =
          cmd
          |> Enum.sort_by(&elem(&1, 0))
          |> Jason.OrderedObject.new()
          |> Jason.encode!()
          |> then(&:crypto.hash(:sha256, &1))
          |> Base.encode16(case: :lower)

        last_command =
          Map.merge(template["last_command"], %{
            "request_id" => cmd["request_id"],
            "command_sha256" => command_sha256
          })

        entry =
          template
          |> Map.delete("presented_seq")
          |> Map.put("thread_id", thread)
          |> Map.put("request_id", cmd["request_id"])
          |> Map.put("delegate_request_id", SalixStore.Ids.new_message_id())
          |> Map.put("last_command", last_command)

        Map.put(acc, cmd["key"], entry)
      end)

    assert {:ok, _} =
             SalixIM.ConversationServer.update_group_conversation_metadata_key(
               ctx.group,
               home,
               "mail_interactions",
               seeded
             )

    present.("home-127")
    before = store.()
    assert map_size(before) == 128

    # Twenty roots observed (past the per-owner cap), and one proposal delivered as a card.
    for i <- 1..20 do
      root = "rk1:full#{i}"

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_tr(ctx.group, home, owner, %{
                 "action" => "tr_observe",
                 "key" => MailInteraction.tr_key(root),
                 "root_key" => root,
                 "anchor" => "acme/api/issues/full#{i}",
                 "request_id" => "tr-full#{i}",
                 "evidence_rev" => "ev:full#{i}"
               })
    end

    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    assert %{body: %{"ok" => true, "lane" => "T"}} = trigger(ctx)
    assert store.() == before

    # Home itself still makes room in the stale matter's place.
    present.("home-128")
    refute Map.has_key?(store.(), MailInteraction.key("internal", "old"))
  end

  test "a draft whose proposal the cap evicted is unavailable, never an error, and burns when it expires",
       ctx do
    row = draft_queued!(ctx)
    mail_key = MailInteraction.tr_key(row.root_key)
    owner = ctx.user["id"]

    # Sixteen newer roots, each with a draft: the oldest drafted proposal (this one) goes.
    for i <- 1..MailInteraction.tr_max_entries() do
      root = "rk1:evict#{i}"

      base = %{
        "key" => MailInteraction.tr_key(root),
        "root_key" => root,
        "anchor" => "acme/api/issues/#{i}",
        "request_id" => "evict-#{i}",
        "evidence_rev" => "ev:#{i}"
      }

      assert {:ok, %{"message_id" => epoch}} =
               SalixIM.ConversationServer.mail_tr(
                 ctx.group,
                 home!(ctx),
                 owner,
                 Map.put(base, "action", "tr_observe")
               )

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_tr(
                 ctx.group,
                 home!(ctx),
                 owner,
                 Map.merge(base, %{
                   "action" => "tr_draft",
                   "intent_epoch" => epoch,
                   "draft_id" => "d-evict#{i}",
                   "draft_rev" => 1
                 })
               )
    end

    assert entry(ctx, mail_key) == nil
    assert Repo.get(EphemeralProactiveDraft, row.id)

    assert %{status: 200, body: %{"ok" => false, "claimed" => false}} =
             post(ctx, "/v1/comma/proactive/proposals/claim", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "slack",
               "anchor_key" => @root_key,
               "device_id" => "mac-a",
               "auth_epoch" => 1,
               "client_ts" => @t0
             })

    refute Repo.get(EphemeralProactiveDraft, row.id).claimed_device_id

    assert %{status: 404} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert %{body: %{"drafts" => []}} =
             get(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}")

    assert %{status: 404} =
             post(ctx, "/v1/comma/proactive/proposals/#{URI.encode_www_form(mail_key)}/apply", %{
               "workspace_id" => ctx.workspace.id,
               "lane" => "R",
               "draft_id" => row.id,
               "draft_rev" => 1,
               "intent_epoch" => "e1",
               "mode" => "task"
             })

    # The row keeps its own expiry: not before, at it.
    expires = Repo.get(EphemeralProactiveDraft, row.id).expires_at
    ProactiveDrafts.sweep(DateTime.add(expires, -1, :second))
    assert Repo.get(EphemeralProactiveDraft, row.id)
    ProactiveDrafts.sweep(expires)
    refute Repo.get(EphemeralProactiveDraft, row.id)
  end

  test "T asks once; a dismissal survives ordinary replies; an accepted Task absorbs the root",
       ctx do
    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})

    assert %{body: %{"ok" => true, "lane" => "T", "proposal" => proposal}} = trigger(ctx)
    assert proposal["draft_id"] == nil and proposal["runs_on_default"] == "sandbox"
    assert proposal["source_kind"] == "slack"
    refute Map.has_key?(proposal, "subtitle") or Map.has_key?(proposal, "summary")
    assert proposal["require_at_anchor"] == false
    advance(6 * 60_000)
    assert %{body: %{"skipped_reason" => "already_handled"}} = trigger(ctx)

    key = proposal["key"]

    assert %{status: 200} =
             post(ctx, "/v1/comma/proactive/proposals/#{URI.encode_www_form(key)}/dismiss", %{
               "workspace_id" => ctx.workspace.id,
               "intent_epoch" => proposal["intent_epoch"]
             })

    for n <- 1..5 do
      Fake.update(:objects, fn objects ->
        Map.update!(objects, @root_key, fn t ->
          Map.update!(
            t,
            "messages",
            &(&1 ++ [msg("17969#{n}0000.000100", "UPM00001", "thanks #{n}")])
          )
        end)
      end)

      advance(6 * 60_000)
      assert %{body: %{"skipped_reason" => "already_handled"}} = trigger(ctx)
    end

    # A worker running on the same thread absorbs a fresh root.
    other = "slack:acme/C0FEATURE9/1796990000.000100"
    Fake.update(:objects, &Map.put(&1, other, thread()))
    Fake.put(:workers, ["slack:C0FEATURE9/1796990000.000100"])

    assert %{body: %{"skipped_reason" => "already_accepted"}} =
             trigger(ctx, "mac-a", other)
  end

  test "an Apply retried after its accepted proposal went creates no second Task", ctx do
    actor_clock!()
    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    assert %{body: %{"ok" => true, "lane" => "T", "proposal" => proposal}} = trigger(ctx)
    home = home!(ctx)
    path = "/v1/comma/proactive/proposals/#{URI.encode_www_form(proposal["key"])}/apply"

    apply = %{
      "workspace_id" => ctx.workspace.id,
      "lane" => "T",
      "intent_epoch" => proposal["intent_epoch"],
      "mode" => "task"
    }

    assert %{status: 200, body: %{"ok" => true}} = post(ctx, path, apply)
    assert %{status: 200, body: %{"ok" => true}} = post(ctx, path, apply)
    assert length(Fake.calls(:create)) == 1

    # Settled proposals of 64 newer roots push the accepted one out.
    evict_tr_proposal!(ctx, home, proposal["key"], 1_000)

    assert %{status: 404, body: %{"error" => "proposal_unavailable"}} = post(ctx, path, apply)

    # News on the same discussion proposes it again, at a new intent epoch: the old Apply is refused.
    Fake.update(:objects, fn objects ->
      Map.update!(objects, @root_key, fn t ->
        Map.update!(
          t,
          "messages",
          &(&1 ++ [msg("1796990000.000200", "UPM00001", "Also the CSV export.")])
        )
      end)
    end)

    advance(31 * 60_000)
    assert %{body: %{"ok" => true, "lane" => "T", "proposal" => again}} = trigger(ctx)
    assert again["key"] == proposal["key"]
    assert again["intent_epoch"] != proposal["intent_epoch"]
    assert %{status: 409, body: %{"error" => "intent_epoch_changed"}} = post(ctx, path, apply)
    assert length(Fake.calls(:create)) == 1
  end

  # When a late link of the evicted epoch arrives, the root has after its
  # eviction gone through this many of: observed again, drafted, accepted.
  for {moment, steps} <- [
        {"the root is gone", 0},
        {"the next epoch is observed", 1},
        {"the next epoch is drafted", 2},
        {"the next epoch is accepted", 3}
      ] do
    @tag steps: steps
    test "a late link of an evicted epoch is a conflict when #{moment}: the next epoch keeps its draft, then links its own Task",
         ctx do
      actor_clock!()
      row = draft_queued!(ctx)
      mail_key = MailInteraction.tr_key(row.root_key)
      assert %{body: %{"claimed" => true, "proposal" => proposal}} = trigger(ctx, "mac-a")
      home = home!(ctx)
      path = "/v1/comma/proactive/proposals/#{URI.encode_www_form(mail_key)}/apply"

      apply = %{
        "workspace_id" => ctx.workspace.id,
        "lane" => "R",
        "draft_id" => row.id,
        "draft_rev" => 1,
        "intent_epoch" => proposal["intent_epoch"],
        "mode" => "task"
      }

      mail_tr = fn command ->
        SalixIM.ConversationServer.mail_tr(ctx.group, home, ctx.user["id"], command)
      end

      # The next epoch's steps, each at the epoch the root then has.
      next_steps =
        Enum.map(
          [
            %{
              "action" => "tr_observe",
              "root_key" => row.root_key,
              "request_id" => "tr-again",
              "evidence_rev" => "ev:again"
            },
            %{"action" => "tr_draft", "draft_id" => row.id, "draft_rev" => 1},
            %{
              "action" => "tr_accept",
              "lane" => "R",
              "draft_id" => row.id,
              "draft_rev" => 1,
              "target" => "sandbox"
            }
          ],
          &Map.put(&1, "key", mail_key)
        )

      run = fn commands, anchor ->
        for command <- commands do
          epoch = (entry(ctx, mail_key) || %{})["message_id"]

          command =
            if command["action"] == "tr_observe",
              do: Map.put(command, "anchor", anchor),
              else: Map.put(command, "intent_epoch", epoch)

          assert {:ok, _} = mail_tr.(command)
        end
      end

      # Task A is made, but its answer is lost.
      Fake.put(:drop_create_answer, true)
      assert %{status: 503} = post(ctx, path, apply)
      Fake.put(:drop_create_answer, false)
      old = entry(ctx, mail_key)["acceptance_receipt"]
      anchor = entry(ctx, mail_key)["tr"]["anchor"]

      # While the retry looks Task A up: another request links it, settled
      # proposals of 64 newer roots push it out, and the root goes through
      # the first `steps` of the next epoch. The clock moves 1 ms a root: the
      # request's own timeouts run on it.
      Fake.put(:during_lookup, fn ->
        assert {:ok, %{"task_id" => "cnv_task_1"}} =
                 mail_tr.(%{
                   "action" => "tr_link_task",
                   "key" => mail_key,
                   "task_id" => "cnv_task_1",
                   "intent_epoch" => old["intent_epoch"],
                   "delegate_request_id" => old["delegate_request_id"]
                 })

        evict_tr_proposal!(ctx, home, mail_key, 1)
        run.(Enum.take(next_steps, ctx.steps), anchor)
      end)

      assert %{status: 409, body: %{"error" => "intent_epoch_changed"}} = post(ctx, path, apply)

      # Nothing of the next epoch changed: no Task linked, its draft kept.
      next = entry(ctx, mail_key)

      if ctx.steps == 0 do
        assert next == nil
      else
        assert next["message_id"] != old["intent_epoch"]
        assert next["task_id"] == nil
        receipt = next["acceptance_receipt"]

        if ctx.steps == 3 do
          assert receipt["delegate_request_id"] != old["delegate_request_id"]
          assert receipt["draft_id"] == row.id
        else
          assert receipt == nil
        end
      end

      assert Repo.get(EphemeralProactiveDraft, row.id)

      # The rest of the next epoch, then its own Apply makes and links its own Task.
      run.(Enum.drop(next_steps, ctx.steps), anchor)
      epoch = entry(ctx, mail_key)["acceptance_receipt"]["intent_epoch"]

      assert %{status: 200, body: %{"ok" => true, "task_id" => "cnv_task_2"}} =
               post(ctx, path, %{apply | "intent_epoch" => epoch})

      assert %{"task_id" => "cnv_task_2", "state" => "handled"} = entry(ctx, mail_key)
      refute Repo.get(EphemeralProactiveDraft, row.id)
      assert length(Fake.calls(:create)) == 2
    end
  end

  test "a local station Task carries the confirmed binding; a partial target is refused", ctx do
    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    %{body: %{"proposal" => proposal}} = trigger(ctx)
    path = "/v1/comma/proactive/proposals/#{URI.encode_www_form(proposal["key"])}/apply"

    base = %{
      "workspace_id" => ctx.workspace.id,
      "lane" => "T",
      "intent_epoch" => proposal["intent_epoch"],
      "mode" => "task"
    }

    target = %{
      "kind" => "station",
      "device_id" => "mac-a",
      "runtime" => "codex",
      "target_dir" => "/Users/lin/src/billing",
      "action_generation" => "lcg_abc"
    }

    assert %{status: 400} =
             post(ctx, path, Map.put(base, "target", Map.delete(target, "action_generation")))

    assert %{status: 400} =
             post(ctx, path, Map.put(base, "target", Map.put(target, "runtime", "bash")))

    assert Fake.calls(:create) == []

    assert %{status: 200, body: %{"ok" => true}} =
             post(ctx, path, Map.put(base, "target", target))

    assert [attrs] = Fake.calls(:create)
    assert attrs["runs_on"] == %{"kind" => "station", "device_id" => "mac-a"}

    assert attrs["proactive_local_cli"] == %{
             "user_id" => ctx.user["id"],
             "workspace_id" => ctx.workspace.id,
             "device_id" => "mac-a",
             "runtime" => "codex",
             "target_dir" => "/Users/lin/src/billing",
             "action_generation" => "lcg_abc"
           }
  end

  test "an Antigravity (agy) launch on this computer without its confirmation is refused and makes no Task",
       ctx do
    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    %{body: %{"proposal" => proposal}} = trigger(ctx)
    path = "/v1/comma/proactive/proposals/#{URI.encode_www_form(proposal["key"])}/apply"

    base = %{
      "workspace_id" => ctx.workspace.id,
      "lane" => "T",
      "intent_epoch" => proposal["intent_epoch"],
      "mode" => "task"
    }

    target = %{
      "kind" => "station",
      "device_id" => "mac-a",
      "runtime" => "agy",
      "target_dir" => "/Users/lin/src/billing",
      "action_generation" => "lcg_agy"
    }

    # No one-time generation: nothing the person confirmed on this computer.
    for unconfirmed <- [
          Map.delete(target, "action_generation"),
          Map.put(target, "action_generation", "")
        ] do
      assert %{status: 400} = post(ctx, path, Map.put(base, "target", unconfirmed))
    end

    assert Fake.calls(:create) == []

    assert %{status: 200, body: %{"ok" => true}} =
             post(ctx, path, Map.put(base, "target", target))

    assert [attrs] = Fake.calls(:create)
    assert attrs["proactive_local_cli"]["runtime"] == "agy"
    assert attrs["proactive_local_cli"]["action_generation"] == "lcg_agy"
  end

  test "one revision reaches one device, and an expired draft reopens only on news", ctx do
    row = draft_queued!(ctx)
    first = entry(ctx, MailInteraction.tr_key(row.root_key))["message_id"]
    assert %{body: %{"claimed" => true}} = trigger(ctx, "mac-a")

    # The lease lapses, yet the second Mac never shows the same revision.
    advance(61_000)
    assert %{body: %{"skipped_reason" => "already_handled"}} = trigger(ctx, "mac-b")

    # The draft expires and the reaper deletes it.
    advance(25 * 60 * 60_000)
    assert ProactiveDrafts.sweep(DateTime.from_unix!(Fake.get(:now) * 1000, :microsecond)) == 1
    refute Repo.get(EphemeralProactiveDraft, row.id)

    # Without news the root stays quiet.
    assert %{body: %{"skipped_reason" => "already_handled"}} = trigger(ctx, "mac-a")

    # Substantive news reopens it and drafts again.
    Fake.update(:objects, fn objects ->
      Map.put(
        objects,
        @root_key,
        thread([msg("1796990000.000900", "UPM00001", "New: also export PDF.")])
      )
    end)

    Fake.update(:decide, &%{&1 | reopen: 9_000})
    advance(6 * 60_000)
    assert %{body: %{"ok" => true, "lane" => "R", "proposal" => nil}} = trigger(ctx, "mac-a")
    reopened = entry(ctx, MailInteraction.tr_key(row.root_key))["message_id"]
    assert "ep_" <> _ = reopened
    assert reopened != first
  end

  defp context_trigger(ctx, extra) do
    body = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "slack",
      "anchor_key" => @root_key,
      "breakpoint_kind" => "idle_pause",
      "device_id" => "mac-a",
      "auth_epoch" => 1,
      "client_ts" => @t0
    }

    post(ctx, "/v1/comma/proactive/anchor-trigger", Map.merge(body, extra))
  end

  test "context rejects malformed, oversized or open input before any read", ctx do
    anchor = %{"anchor_type" => "github", "anchor_key" => @issue_key}
    doc = %{"name" => "plan", "excerpt" => "notes"}
    large = %{doc | "excerpt" => String.duplicate("z", 4096)}

    for invalid <- [
          %{"other" => []},
          %{"companion_anchors" => List.duplicate(anchor, 4)},
          %{"companion_anchors" => [Map.put(anchor, "url", "bad")]},
          %{"companion_anchors" => [%{anchor | "anchor_type" => "linear"}]},
          %{
            "companion_anchors" => [
              %{"anchor_type" => "drive", "anchor_key" => "drive:12345678901234567890"}
            ]
          },
          %{"companion_anchors" => [nil]},
          %{"local_docs" => nil},
          %{"local_docs" => List.duplicate(doc, 3)},
          %{"local_docs" => [large, large]},
          %{"local_docs" => [%{doc | "excerpt" => String.duplicate("\n", 4096)}]},
          %{"local_docs" => [Map.put(doc, "path", "/file")]},
          %{"local_docs" => [%{doc | "excerpt" => ""}]},
          %{"local_docs" => [%{doc | "name" => "a" <> <<0>>}]},
          %{"local_docs" => [%{doc | "excerpt" => "a" <> <<0>>}]},
          %{"local_docs" => [%{doc | "name" => String.duplicate("字", 43)}]},
          %{"local_docs" => [%{doc | "excerpt" => String.duplicate("x", 4097)}]}
        ] do
      assert %{status: 400} = context_trigger(ctx, invalid)
    end

    assert Fake.calls(:read) == []
  end

  test "context accepts exactly 8192 encoded bytes and rejects one extra byte", ctx do
    first = %{"name" => String.duplicate("x", 128), "excerpt" => String.duplicate("z", 4096)}
    second = %{"name" => "二", "excerpt" => ""}
    remaining = 8192 - byte_size(Jason.encode!([first, second]))
    boundary = %{second | "excerpt" => String.duplicate("y", remaining)}
    excess = %{boundary | "excerpt" => boundary["excerpt"] <> "y"}
    assert %{status: 400} = context_trigger(ctx, %{"local_docs" => [first, excess]})
    assert Fake.calls(:read) == []

    assert %{status: 200, body: %{"lane" => "R"}} =
             context_trigger(ctx, %{"local_docs" => [first, boundary]})

    [%{args: args}] = Fake.calls(:enqueue)
    assert {:ok, _} = CommaWeb.ProactiveTr.draft(args)
    [{input, _}] = Fake.calls(:llm)
    assert boundary in List.flatten(input["local_docs"])
  end

  test "context reads authorized companions once, drafts with the local excerpt and keeps Home clean",
       ctx do
    other = "github:acme/billing/issues/88"
    Fake.update(:objects, &Map.put(&1, other, issue()))
    doc = %{"name" => "private-name.txt", "excerpt" => "unique private excerpt"}
    anchor = %{"anchor_type" => "github", "anchor_key" => other}
    Fake.put(:prd, put_in(prd(), ["agreed_scope", Access.at(0), "cites"], ["e1#9001", "local#1"]))
    self_anchor = %{"anchor_type" => "slack", "anchor_key" => @root_key}

    assert %{status: 200, body: %{"lane" => "R", "root_key" => root}} =
             context_trigger(ctx, %{
               "companion_anchors" => [anchor, anchor, self_anchor],
               "local_docs" => [doc]
             })

    assert root ==
             SalixStore.ProactiveKernel.root_key(
               ctx.user["id"],
               ctx.workspace.id,
               "slack:TACME001:UOWNER01",
               @root_key
             )

    assert Enum.count(Fake.calls(:read), &(&1 == {:edge, other})) == 1
    refute {:edge, @root_key} in Fake.calls(:read)
    assert [_, _] = Fake.calls(:states)
    assert Enum.all?(Fake.calls(:states), &(doc in List.flatten(&1["local_docs"])))
    [%{args: args}] = Fake.calls(:enqueue)
    assert {:ok, row} = CommaWeb.ProactiveTr.draft(args)
    [{input, _}] = Fake.calls(:llm)
    assert row.body_markdown =~ "local#1"
    assert doc in List.flatten(input["local_docs"])
    assert length(input["edges"]) == 2
    assert Enum.any?(row.contributing_sources, &(&1["anchor_key"] == other))
    home = entry(ctx, MailInteraction.tr_key(root))

    for value <- [args, Map.from_struct(row), home], sensitive <- Map.values(doc) do
      refute inspect(value, limit: :infinity, printable_limit: :infinity) =~ sensitive
    end

    assert %{body: %{"claimed" => true}} = trigger(ctx)
    Fake.put(:access, %{other => {:only, :edge, :denied}})
    path = "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
    assert %{status: 403, body: %{"error" => "object_access_denied"}} = get(ctx, path)
  end

  test "context permits local references only alongside verified message ids" do
    read = %{
      "messages" => [%{"id" => "1796900000.000100"}],
      "edges" => [%{"messages" => [%{"id" => "9001"}]}],
      "local_docs" => [%{"name" => "brief", "excerpt" => "notes"}]
    }

    for cites <- [["local#1"], ["local#1", "e1#missing"], ["e1#9001", "local#2"]] do
      answer = put_in(prd(), ["agreed_scope", Access.at(0), "cites"], cites)
      assert {:error, :invalid_citation} = CommaWeb.ProactivePrd.validate(answer, read)
    end
  end

  test "context rejects an echoed document before the draft write", ctx do
    doc = %{"name" => "secret.txt", "excerpt" => "private words from the document."}
    Fake.put(:prd, Map.put(prd(), "title", doc["excerpt"]))
    assert %{body: %{"lane" => "R"}} = context_trigger(ctx, %{"local_docs" => [doc]})
    [%{args: args}] = Fake.calls(:enqueue)
    assert {:error, :local_document_echo} = CommaWeb.ProactiveTr.draft(args)
    refute Repo.get_by(EphemeralProactiveDraft, root_key: args["root_key"])
  end

  test "context token binds the evidence, expires and can only be consumed once" do
    actor_clock!()
    alias CommaWeb.ProactiveLocalDocs
    base = %{"root_key" => "root", "evidence_rev" => "revision"}
    read = Map.put(base, "local_docs", [%{"name" => "private.txt", "excerpt" => "notes"}])
    args = ProactiveLocalDocs.stage(base, read)
    other = %{base | "root_key" => "other"}
    assert ProactiveLocalDocs.take(other, args) == other
    assert ProactiveLocalDocs.take(base, args) == read
    assert ProactiveLocalDocs.take(base, args) == base
    args = ProactiveLocalDocs.stage(base, read)
    advance(60_000)
    assert ProactiveLocalDocs.take(base, args) == base
  end

  test "context reaches image and demo generation and respects the evaluation budget" do
    doc = %{"name" => "brief.md", "excerpt" => String.duplicate("z", 4000)}
    read = %{"local_docs" => [doc, %{doc | "name" => "second.md"}]}

    port = fn input, _ ->
      assert Enum.filter(List.flatten(input["local_docs"]), &is_map/1) == read["local_docs"]
      {:error, :stop}
    end

    assert {:error, :stop} = CommaWeb.ProactiveDemo.generate(%{}, read, %{}, %{demo: port})

    assert {:error, :stop} =
             CommaWeb.ProactiveImage.generate(%{}, read, %{}, %{image_brief: port})

    state = %{"messages" => [String.duplicate("x", 5000)]}
    payload = CommaWeb.ProactiveLocalDocs.attach(state, read, 10_800)
    assert payload["messages"] == state["messages"]
    assert Enum.filter(List.flatten(payload["local_docs"]), &is_map/1) == [doc]
    assert byte_size(Jason.encode!(payload)) <= 10_800
  end

  test "context skips incomplete or mismatched companions even with a connected source", ctx do
    a = "github:acme/billing/issues/90"
    b = "github:acme/billing/issues/91"

    Fake.update(
      :objects,
      &Map.merge(&1, %{
        a => Map.put(issue(), "complete", false),
        b => Map.put(issue(), "subject", "github::other")
      })
    )

    anchors = for key <- [a, b], do: %{"anchor_type" => "github", "anchor_key" => key}
    assert %{body: %{"lane" => "R"}} = context_trigger(ctx, %{"companion_anchors" => anchors})
    [%{args: args}] = Fake.calls(:enqueue)
    refute Map.has_key?(args, "companion_anchors")
    assert {:ok, _} = CommaWeb.ProactiveTr.draft(args)
    [{input, _}] = Fake.calls(:llm)
    assert length(input["edges"]) == 1
  end

  test "context skips missing grants and failed companions without silencing the root", ctx do
    other = "github:acme/billing/issues/99"
    Fake.put(:access, %{other => :transient})

    assert %{status: 200, body: %{"lane" => "R"}} =
             context_trigger(ctx, %{
               "companion_anchors" => [
                 %{"anchor_type" => "gmail", "anchor_key" => "gmail:abcdefgh"},
                 %{"anchor_type" => "github", "anchor_key" => other},
                 %{"anchor_type" => "github", "anchor_key" => @issue_key}
               ]
             })

    refute {:edge, "gmail:abcdefgh"} in Fake.calls(:read)
    assert Enum.count(Fake.calls(:read), &(&1 == {:edge, @issue_key})) == 1
    [%{args: args}] = Fake.calls(:enqueue)
    assert {:ok, _} = CommaWeb.ProactiveTr.draft(args)
  end

  test "the T/R switch rejects mail anchors before reading an account", ctx do
    SystemsRuntime.Test.put_env(:comma_core, :proactivity_lane_tr_enabled, false)

    for type <- ~w(gmail outlook) do
      assert %{status: 403, body: %{"error" => "proactivity_unavailable"}} =
               trigger(ctx, "mac-a", type <> ":abcdefgh", type)
    end

    assert Fake.calls(:read) == []
  end

  test "an unconnected source is not a Workspace refusal", ctx do
    Fake.put(:grants, ["slack"])

    for {key, type} <- [
          {@issue_key, "github"},
          {"feishu:oc_launch", "feishu"},
          {"lark:omt_plan", "lark"},
          {"gmail:ABC_1234", "gmail"},
          {"outlook:" <> String.duplicate("a", 256), "outlook"}
        ] do
      assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "source_unconnected"}} =
               trigger(ctx, "mac-a", key, type)
    end
  end

  for {type, id, owner} <- [
        {"gmail", "mail1234", "owner@example.test"},
        {"outlook", String.duplicate("a", 253) <> "+==", "UOWNER01"}
      ] do
    test "#{type} persists the complete anchor on an authorized trigger", ctx do
      type = unquote(type)
      key = type <> ":" <> unquote(id)
      subject = type <> "::" <> unquote(owner)
      mail = Map.merge(source("ca_" <> type, type), %{"kind" => "composio", "toolkit" => type})

      ctx.profile
      |> Ecto.Changeset.change(sources: [mail | ctx.profile.sources])
      |> Repo.update!()

      Fake.put(:grants, [type, "github"])

      object =
        thread()
        |> Map.put("subject", subject)
        |> put_in(["messages", Access.at(1), "author_id"], unquote(owner))

      Fake.update(:objects, &Map.put(&1, key, object))

      assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
               trigger(ctx, "mac-a", key, type)

      [%{args: args}] = Fake.calls(:enqueue)
      assert args["anchor_key"] == key
      assert {:ok, row} = CommaWeb.ProactiveTr.draft(args)
      assert hd(row.contributing_sources)["anchor_key"] == key
      assert entry(ctx, MailInteraction.tr_key(args["root_key"]))["tr"]["anchor"] == key
    end
  end

  test "a quiet pre-gate spends no evaluation and seen evidence is not judged again", ctx do
    Fake.update(:decide, &%{&1 | pregate: {"quiet", 9_500}})
    assert %{body: %{"skipped_reason" => "quiet"}} = trigger(ctx)
    advance(6 * 60_000)
    assert %{body: %{"skipped_reason" => "quiet"}} = trigger(ctx)
    assert Fake.calls(:decide) == ["proactive_tr_pregate"]

    evaluations =
      Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^ctx.user["id"] and u.kind == "evaluate"
        ),
        :count
      )

    assert evaluations == 0
  end

  test "permission probes spend the owner's reserved reads; none left is unverifiable", ctx do
    row = draft_queued!(ctx)
    at = DateTime.from_unix!(Fake.get(:now) * 1000, :microsecond)

    Stream.repeatedly(fn ->
      Comma.ProactiveTrUsage.admit_read(
        ctx.user["id"],
        ctx.workspace.id,
        :reserved,
        "ca_x",
        "k",
        nil,
        at
      )
    end)
    |> Enum.find(&(&1 != :ok))

    assert %{status: 503, body: %{"error" => "permission_unverifiable"}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
             )
  end

  defp apply_body(ctx, proposal, row) do
    %{
      "workspace_id" => ctx.workspace.id,
      "lane" => "R",
      "draft_id" => row.id,
      "draft_rev" => row.draft_rev,
      "intent_epoch" => proposal["intent_epoch"],
      "mode" => "task"
    }
  end

  defp apply_path(proposal),
    do: "/v1/comma/proactive/proposals/#{URI.encode_www_form(proposal["key"])}/apply"

  test "a commit point reads the clock when it commits: a draft that expires during the probes makes no Task",
       ctx do
    row = draft_queued!(ctx)
    %{body: %{"proposal" => proposal}} = trigger(ctx, "mac-a")

    Fake.put(:advance_on_access, 25 * 60 * 60_000)

    assert %{status: 404, body: %{"error" => "draft_unavailable"}} =
             post(ctx, apply_path(proposal), apply_body(ctx, proposal, row))

    assert Fake.calls(:create) == []
    refute entry(ctx, proposal["key"])["acceptance_receipt"]
  end

  test "a retried first create reads the contributing objects again; a recovered Task does not",
       ctx do
    row = draft_queued!(ctx)
    %{body: %{"proposal" => proposal}} = trigger(ctx, "mac-a")
    body = apply_body(ctx, proposal, row)

    # The create fails before any Task exists; the receipt stays.
    Fake.put(:fail_create, true)
    assert %{status: 503} = post(ctx, apply_path(proposal), body)
    assert entry(ctx, proposal["key"])["acceptance_receipt"]
    Fake.put(:fail_create, false)

    # The linked issue's access is revoked before the retry: no create.
    Fake.put(:access, %{@issue_key => {:only, :access, :denied}})

    assert %{status: 409, body: %{"error" => "source_revoked"}} =
             post(ctx, apply_path(proposal), body)

    assert length(Fake.calls(:create)) == 1

    # Access back: the retry creates it once.
    Fake.put(:access, %{})
    assert %{status: 200, body: %{"task_id" => task_id}} = post(ctx, apply_path(proposal), body)
    assert length(Fake.calls(:create)) == 2

    # A later retry only recovers the Task, even after access is revoked again.
    Fake.put(:access, %{@issue_key => {:only, :access, :denied}})

    assert %{status: 200, body: %{"task_id" => ^task_id, "recovered" => true}} =
             post(ctx, apply_path(proposal), body)

    assert length(Fake.calls(:create)) == 2
  end

  test "a revision reaches one device once; the owner still finds and opens it", ctx do
    row = draft_queued!(ctx)
    assert %{body: %{"claimed" => true}} = trigger(ctx, "mac-a")
    advance(61_000)

    for device <- ["mac-a", "mac-b"] do
      assert %{body: %{"skipped_reason" => "already_handled"}} = trigger(ctx, device)
    end

    assert %{body: %{"drafts" => [%{"draft_id" => id}]}} =
             get(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}")

    assert id == row.id

    assert %{status: 200, body: %{"body_markdown" => _}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
             )
  end

  test "a contributing edge refused on the freshness re-read fails closed; a new unknown link does not",
       ctx do
    row = draft_queued!(ctx)
    path = "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"

    # A new, unrelated link the owner cannot read: still unread, preview opens.
    Fake.update(:objects, fn objects ->
      Map.put(
        objects,
        @root_key,
        thread([
          msg("1796905000.000800", "UPM00001", "See https://github.com/acme/secret/issues/9")
        ])
      )
    end)

    assert %{status: 200, body: %{"discussion_updated" => true}} = get(ctx, path)

    # The contributing issue now refuses the content read.
    Fake.put(:access, %{@issue_key => {:only, :edge, :denied}})
    assert %{status: 403, body: body} = get(ctx, path)
    assert body == %{"error" => "object_access_denied"}
  end

  test "one refused object is object_access_denied; a truncated edge never drafts", ctx do
    assert %{body: %{"ok" => false, "skipped_reason" => "object_access_denied"}} =
             trigger(ctx, "mac-a", "github:acme/billing/issues/77", "github")

    Fake.update(
      :objects,
      &Map.update!(&1, @issue_key, fn issue -> Map.put(issue, "complete", false) end)
    )

    assert %{body: %{"ok" => false, "skipped_reason" => "abstain"}} = trigger(ctx)
    assert Fake.calls(:enqueue) == []
  end

  test "leaving the anchor never spends the one exposure of a ready draft", ctx do
    row = draft_queued!(ctx)

    for kind <- ["window_switch", "tab_switch", "copy_then_switch"] do
      assert %{body: %{"ok" => true, "lane" => "R", "claimed" => false, "proposal" => nil}} =
               trigger(ctx, "mac-a", @root_key, "slack", kind)
    end

    refute entry(ctx, MailInteraction.tr_key(row.root_key))["tr"]["delivered"]
    refute Repo.get(EphemeralProactiveDraft, row.id).claimed_device_id

    # The next pause at the anchor delivers it, once.
    assert %{body: %{"claimed" => true, "proposal" => %{"draft_id" => id}}} =
             trigger(ctx, "mac-a")

    assert id == row.id
    assert %{body: %{"skipped_reason" => "already_handled"}} = trigger(ctx, "mac-a")
  end

  test "the desktop is the only judge: a moved discussion stops the old job, the next pause judges once",
       ctx do
    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    [%{args: old_job}] = Fake.calls(:enqueue)
    evaluations = fn -> Enum.count(Fake.calls(:decide), &(&1 == "proactive_tr_evaluate")) end

    ledger = fn ->
      Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^ctx.user["id"] and u.kind in ["evaluate", "draft"]
        ),
        :count
      )
    end

    # v2: now only worth a T.
    Fake.update(:objects, fn objects ->
      Map.put(
        objects,
        @root_key,
        thread([msg("1796905000.000700", "UOWNER01", "Let us just open a Task for A first.")])
      )
    end)

    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    before = ledger.()

    assert {:error, :evidence_changed} = CommaWeb.ProactiveTr.draft(old_job)
    assert evaluations.() == 1 and Fake.calls(:llm) == [] and ledger.() == before
    refute entry(ctx, MailInteraction.tr_key(old_job["root_key"]))["tr"]["r_failed"]

    advance(6 * 60_000)
    assert %{body: %{"ok" => true, "lane" => "T", "proposal" => proposal}} = trigger(ctx)
    assert evaluations.() == 2 and ledger.() == before + 1
    refute proposal["require_at_anchor"]
  end

  test "T in place of a failed R is offered only at a pause at the anchor", ctx do
    Fake.update(:decide, &%{&1 | t: 9_000})
    Fake.put(:prd, Map.put(prd(), "abstain", true))
    assert %{body: %{"lane" => "R"}} = trigger(ctx)
    [%{args: job}] = Fake.calls(:enqueue)
    assert {:error, :abstain} = CommaWeb.ProactiveTr.draft(job)

    advance(6 * 60_000)

    assert %{body: %{"ok" => false, "skipped_reason" => "abstain"}} =
             trigger(ctx, "mac-a", @root_key, "slack", "window_switch")

    advance(6 * 60_000)

    assert %{body: %{"ok" => true, "lane" => "T", "proposal" => %{"require_at_anchor" => true}}} =
             trigger(ctx, "mac-a", @root_key, "slack", "idle_pause")
  end

  test "a claim delivers only a fresh, whole read; a truncated first page withdraws the draft",
       ctx do
    row = draft_queued!(ctx)

    # The same first page, but Slack says there is more.
    Fake.update(:objects, &Map.update!(&1, @root_key, fn t -> Map.put(t, "complete", false) end))

    assert %{body: %{"ok" => false, "skipped_reason" => "read_failed"}} = trigger(ctx, "mac-a")
    refute Repo.get(EphemeralProactiveDraft, row.id)
  end

  test "preview: an unverifiable contributing edge is a stale snapshot, never an update", ctx do
    row = draft_queued!(ctx)
    path = "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"

    Fake.put(:access, %{@issue_key => {:only, :edge, :transient}})

    assert %{status: 200, body: %{"stale_unverified" => true, "discussion_updated" => false}} =
             get(ctx, path)

    Fake.put(:access, %{@issue_key => {:only, :edge, :denied}})
    assert %{status: 403, body: %{"error" => "object_access_denied"} = body} = get(ctx, path)
    refute Map.has_key?(body, "body_markdown")
  end

  test "preview checks the revision before probing and readability after", ctx do
    row = draft_queued!(ctx)
    base = "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"

    assert %{status: 400} = get(ctx, base <> "&expected_draft_rev=abc")
    assert %{status: 200} = get(ctx, base <> "&expected_draft_rev=1")

    # A renewal naming another revision gets no body and reads nothing.
    reads = length(Fake.calls(:read))

    assert %{status: 409, body: %{"error" => "draft_rev_changed"} = body} =
             get(ctx, base <> "&expected_draft_rev=2")

    refute Map.has_key?(body, "body_markdown")
    assert length(Fake.calls(:read)) == reads

    # The draft expires while its objects are probed: no body.
    Fake.put(:advance_on_access, 25 * 60 * 60_000)
    assert %{status: 404, body: %{"error" => "draft_unavailable"}} = get(ctx, base)
  end

  test "turning automatic messages off and on while a draft is written fences it out", ctx do
    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    [%{args: job}] = Fake.calls(:enqueue)

    Fake.put(:during_llm, fn ->
      for {enabled, id} <- [{false, "off-1"}, {true, "on-1"}] do
        {:ok, _} =
          CommaWeb.Proactive.configure(ctx.user, %{}, ctx.group, %{
            "enabled" => enabled,
            "request_id" => id
          })
      end
    end)

    assert {:error, :profile_reset} = CommaWeb.ProactiveTr.draft(job)
    assert [_] = Fake.calls(:llm)

    refute ProactiveDrafts.for_root(ctx.workspace.id, ctx.user["id"], job["root_key"])

    assert %{body: %{"drafts" => []}} =
             get(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}")

    tr = entry(ctx, MailInteraction.tr_key(job["root_key"]))["tr"]
    refute tr["draft"]
    refute tr["r_failed"]
  end

  test "a cross-source edge spends its own source's bucket; an empty bucket leaves it unread",
       ctx do
    at = DateTime.from_unix!(Fake.get(:now) * 1000, :microsecond)
    owner = ctx.user["id"]

    for n <- 1..3,
        do:
          :ok =
            Comma.ProactiveTrUsage.admit_read(
              owner,
              ctx.workspace.id,
              :draft,
              "ca_github",
              "k#{n}",
              nil,
              at
            )

    reads = fn source ->
      Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^owner and u.kind == "read" and u.source_id == ^source
        ),
        :count
      )
    end

    assert %{body: %{"ok" => false}} = trigger(ctx)
    refute {:edge, @issue_key} in Fake.calls(:read)
    assert reads.("ca_github") == 3 and reads.("ca_slack") == 1

    advance(6 * 60_000)
    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    assert {:edge, @issue_key} in Fake.calls(:read)
    assert reads.("ca_github") == 4 and reads.("ca_slack") == 2
  end

  test "only the off-and-on reset fences a draft; an unrelated scope rule change does not", ctx do
    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    [%{args: job}] = Fake.calls(:enqueue)

    Fake.put(:during_llm, fn ->
      assert %{status: 200, body: %{"ok" => true}} =
               post(ctx, "/v1/comma/proactive/scopes/mute", %{
                 "workspace_id" => ctx.workspace.id,
                 "scope_key" => "site_host:unrelated.example.com",
                 "mode" => "muted",
                 "label" => "Unrelated"
               })
    end)

    assert {:ok, row} = CommaWeb.ProactiveTr.draft(job)
    assert %{body: %{"claimed" => true, "proposal" => %{"draft_id" => id}}} = trigger(ctx)
    assert id == row.id
  end

  defp two_linked_issues!() do
    Fake.update(:objects, fn objects ->
      objects
      |> Map.put(
        @root_key,
        thread([
          msg("1796900070.000300", "UPM00001", "Also https://github.com/acme/billing/issues/43")
        ])
      )
      |> Map.put("github:acme/billing/issues/43", issue())
    end)

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(ports(), :enqueue, fn job -> Oban.insert(Comma.Oban, job) end)
    )

    fn ->
      Repo.all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveDraftWorker"))
    end
  end

  test "one root and two linked issues of one source draft at once on a full bucket", ctx do
    jobs = two_linked_issues!()
    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    assert [job] = jobs.()

    # The worker right after the trigger: no wait.
    assert :ok = CommaWeb.ProactiveDraftWorker.perform(%{job | attempt: 1})
    assert ProactiveDrafts.for_root(ctx.workspace.id, ctx.user["id"], job.args["root_key"])
    assert [_] = Fake.calls(:llm)
  end

  test "a drained bucket: the job waits as long as admission says, then drafts once (real Oban uniqueness)",
       ctx do
    owner = ctx.user["id"]
    jobs = two_linked_issues!()

    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    advance(6 * 60_000)
    # The same evidence while the job is queued: the same job, not a second.
    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    assert [job] = jobs.()

    # Spend GitHub's whole bucket.
    at = fn -> DateTime.from_unix!(Fake.get(:now) * 1000, :microsecond) end

    Stream.repeatedly(fn ->
      Comma.ProactiveTrUsage.admit_read(
        owner,
        ctx.workspace.id,
        :draft,
        "ca_github",
        "x",
        nil,
        at.()
      )
    end)
    |> Enum.find(&(&1 != :ok))

    # Each wait is the one the job returns; it is not done while it waits.
    outcome =
      Enum.reduce_while(1..6, nil, fn attempt, _ ->
        case CommaWeb.ProactiveDraftWorker.perform(%{job | attempt: attempt}) do
          {:snooze, seconds} ->
            assert seconds in 1..100
            refute entry(ctx, MailInteraction.tr_key(job.args["root_key"]))["tr"]["r_failed"]
            advance(seconds * 1000)
            {:cont, {:snoozed, attempt}}

          :ok ->
            {:halt, {:done, attempt}}
        end
      end)

    assert {:done, attempt} = outcome
    assert attempt <= 2
    assert ProactiveDrafts.for_root(ctx.workspace.id, owner, job.args["root_key"])
    assert [_] = Fake.calls(:llm)

    # Again for the same evidence: nothing more.
    assert :ok = CommaWeb.ProactiveDraftWorker.perform(%{job | attempt: attempt + 1})
    assert [_] = Fake.calls(:llm)
  end

  for runtime <- ~w(claude codex cursor dsh agy) do
    @runtime runtime
    test "a local #{runtime} Task carries its runtime to placement and Station", ctx do
      runtime = @runtime
      Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
      %{body: %{"proposal" => proposal}} = trigger(ctx)

      assert %{status: 200, body: %{"ok" => true}} =
               post(
                 ctx,
                 "/v1/comma/proactive/proposals/#{URI.encode_www_form(proposal["key"])}/apply",
                 %{
                   "workspace_id" => ctx.workspace.id,
                   "lane" => "T",
                   "intent_epoch" => proposal["intent_epoch"],
                   "mode" => "task",
                   "target" => %{
                     "kind" => "station",
                     "device_id" => "mac-a",
                     "runtime" => runtime,
                     "target_dir" => "/Users/lin/src/billing",
                     "action_generation" => "lcg_#{runtime}"
                   }
                 }
               )

      assert [attrs] = Fake.calls(:create)
      assert attrs["model"] == %{"kind" => "runtime", "provider" => runtime}
      assert attrs["runs_on"] == %{"kind" => "station", "device_id" => "mac-a"}
      assert attrs["proactive_local_cli"]["runtime"] == runtime

      # Station's start descriptor keeps it: the runtime and the gate.
      [start] =
        SalixIM.TaskConversationInput.station_starts(
          %{"agent_id" => "agt_worker"},
          [],
          "cnv_task",
          %{
            "session_model" => attrs["model"],
            "proactive_local_cli" => attrs["proactive_local_cli"]
          }
        )

      assert start["start"]["runtime"] == runtime
      assert start["start"]["proactive"] == true
      assert start["start"]["proactive_local_cli"]["runtime"] == runtime
    end
  end

  test "without Proactivity every T/R endpoint refuses first and a queued job does nothing",
       ctx do
    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    [%{args: job}] = Fake.calls(:enqueue)
    key = MailInteraction.tr_key(job["root_key"])
    home_before = entry(ctx, key)
    Fake.update(:log, fn _ -> [] end)

    proactivity!(enabled: false, user_ids: [])
    unavailable = %{"error" => "proactivity_unavailable"}
    ws = ctx.workspace.id
    key_path = URI.encode_www_form(key)

    # Even a body the endpoint would refuse as invalid gets the flag answer first.
    requests = [
      fn -> trigger(ctx) end,
      fn -> post(ctx, "/v1/comma/proactive/anchor-trigger", %{"excerpt" => "x"}) end,
      fn ->
        post(ctx, "/v1/comma/proactive/proposals/claim", %{
          "workspace_id" => ws,
          "anchor_type" => "slack",
          "anchor_key" => @root_key,
          "device_id" => "mac-a",
          "auth_epoch" => 1,
          "client_ts" => @t0
        })
      end,
      fn -> get(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ws}") end,
      fn -> get(ctx, "/v1/comma/proactive/drafts/pdr_x/preview?workspace_id=#{ws}") end,
      fn ->
        post(ctx, "/v1/comma/proactive/drafts/pdr_x/discard", %{
          "workspace_id" => ws,
          "draft_rev" => 1
        })
      end,
      fn ->
        post(ctx, "/v1/comma/proactive/drafts/pdr_x/undo-discard", %{
          "workspace_id" => ws,
          "row_generation" => 1
        })
      end,
      fn ->
        post(ctx, "/v1/comma/proactive/proposals/#{key_path}/apply", %{
          "workspace_id" => ws,
          "lane" => "T",
          "intent_epoch" => "e1",
          "mode" => "task"
        })
      end,
      fn ->
        post(ctx, "/v1/comma/proactive/proposals/#{key_path}/dismiss", %{
          "workspace_id" => ws,
          "intent_epoch" => "e1"
        })
      end
    ]

    for request <- requests do
      assert %{status: 403, body: ^unavailable} = request.()
    end

    # The queued job reads nothing and drafts nothing.
    assert :ok = CommaWeb.ProactiveTr.draft(job)

    assert Fake.get(:log) == []
    assert entry(ctx, key) == home_before
    refute ProactiveDrafts.for_root(ctx.workspace.id, ctx.user["id"], job["root_key"])

    # On again: the same state answers.
    proactivity!(enabled: true, user_ids: [])
    assert {:ok, _row} = CommaWeb.ProactiveTr.draft(job)
  end

  test "a targeted read leaves the regular collection's pooled items and baseline untouched",
       ctx do
    now = ~U[2026-12-10 09:00:00.000000Z]

    item = fn key ->
      %{
        "item_key" => key,
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => "https://acme.slack.com/x/#{key}",
        "title" => key,
        "excerpt" => key
      }
    end

    collect = fn items, at ->
      MemberSourceItems.record(
        ctx.profile.id,
        %{
          collected: %{"ca_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => items}}
        },
        ["ca_slack"],
        at
      )
    end

    {:ok, _} = collect.([item.("a"), item.("b")], now)
    state = Repo.one!(from(s in MemberSourceState, where: s.profile_id == ^ctx.profile.id))
    items = MemberSourceItems.current(ctx.profile.id)
    assert state.current_keys == ["a", "b"]

    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_000})
    assert %{body: %{"ok" => true}} = trigger(ctx)

    after_read = Repo.one!(from(s in MemberSourceState, where: s.profile_id == ^ctx.profile.id))
    assert after_read.current_keys == state.current_keys
    assert after_read.baseline_at == state.baseline_at
    assert MemberSourceItems.current(ctx.profile.id) == items
  end

  test "desktop_note validates local_writing strictly and rejects non-desktop_note local_writing",
       ctx do
    note_key = "desktop_note:" <> String.duplicate("ab", 16)

    valid_writing = %{
      "app_name" => "Notes",
      "title" => "Billing PRD",
      "text" => "Plan to build a billing export spec."
    }

    base = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => note_key,
      "device_id" => "mac-note",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause"
    }

    # Non-desktop_note with local_writing returns 400
    assert %{status: 400} =
             post(
               ctx,
               "/v1/comma/proactive/anchor-trigger",
               %{
                 base
                 | "anchor_type" => "slack",
                   "anchor_key" => @root_key
               }
               |> Map.put("local_writing", valid_writing)
             )

    # Invalid desktop_note key returns 400
    assert %{status: 400} =
             post(
               ctx,
               "/v1/comma/proactive/anchor-trigger",
               %{base | "anchor_key" => "desktop_note:short"}
               |> Map.put("local_writing", valid_writing)
             )

    # NUL byte, newline in app_name, too short, too long, extra key all return 400
    for bad <- [
          %{valid_writing | "text" => "Plan to build\0a spec"},
          %{valid_writing | "text" => "short"},
          %{valid_writing | "text" => String.duplicate("a", 2_001)},
          %{valid_writing | "app_name" => "Notes\nBad"},
          Map.put(valid_writing, "extra", "nope")
        ] do
      assert %{status: 400} =
               post(
                 ctx,
                 "/v1/comma/proactive/anchor-trigger",
                 Map.put(base, "local_writing", bad)
               )
    end
  end

  test "desktop_note runs trigger -> ETS handoff -> draft -> claim -> preview without external connectors or Oban text",
       ctx do
    # Disconnect all external sources on the profile
    ctx.profile |> Ecto.Changeset.change(sources: []) |> Repo.update!()
    Fake.put(:grants, [])

    Fake.put(:prd, %{
      "title" => "Checkout Prototype PRD",
      "abstain" => false,
      "verbatim_facts" => [%{"text" => "Build checkout prototype.", "cites" => ["root#note#1"]}],
      "agreed_scope" => [%{"text" => "Ship local-note prototype.", "cites" => ["root#note#1"]}],
      "deferred" => [],
      "open_questions" => []
    })

    note_key = "desktop_note:" <> String.duplicate("cd", 16)
    secret_phrase = "Plan to build a zero-connector local note PRD prototype for checkout."

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => note_key,
      "device_id" => "mac-note",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Checkout Prototype",
        "text" => secret_phrase
      }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "root_key" => root_key}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    assert [%{args: job}] = Fake.calls(:enqueue)
    assert is_binary(job["context_token"])
    refute Jason.encode!(job) =~ secret_phrase
    refute Map.has_key?(job, "local_writing")

    assert {:ok, row} = CommaWeb.ProactiveTr.draft(job)
    assert row.root_key == root_key
    # One-time Redis take: second take returns :error
    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(job)

    # Claim delivers proposal without external reread
    assert %{status: 200, body: %{"ok" => true, "proposal" => proposal}} =
             post(ctx, "/v1/comma/proactive/proposals/claim", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "desktop_note",
               "anchor_key" => note_key,
               "device_id" => "mac-note",
               "auth_epoch" => 1,
               "client_ts" => @t0 + 5_000
             })

    assert proposal["source_kind"] == "desktop_note"
    assert proposal["draft_id"] == row.id

    # Preview succeeds without external connectors
    assert %{status: 200, body: preview} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert preview["draft_id"] == row.id

    assert [%{"source_id" => "desktop_note", "toolkit" => "desktop_note"}] =
             preview["contributing_sources"]

    # Apply (lane R, mode task) succeeds end-to-end without external connectors
    assert %{status: 200, body: %{"ok" => true, "task_id" => task_id}} =
             post(
               ctx,
               "/v1/comma/proactive/proposals/#{URI.encode_www_form(proposal["key"])}/apply",
               %{
                 "workspace_id" => ctx.workspace.id,
                 "lane" => "R",
                 "draft_id" => row.id,
                 "draft_rev" => row.draft_rev,
                 "intent_epoch" => proposal["intent_epoch"],
                 "mode" => "task"
               }
             )

    assert is_binary(task_id) and task_id != ""
  end

  test "desktop_note is strictly R-only (never lane T) and handles missing Redis handoff safely",
       ctx do
    ctx.profile |> Ecto.Changeset.change(sources: []) |> Repo.update!()
    Fake.put(:grants, [])
    note_key = "desktop_note:" <> String.duplicate("ef", 16)

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => note_key,
      "device_id" => "mac-note",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "T-only score",
        "text" => "PRD: checkout prototype flow for local writing test."
      }
    }

    # High T score, low R score -> abstains (never lane T, never spends notification budget)
    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_200})

    assert %{
             status: 200,
             body: %{"ok" => false, "skipped_reason" => "abstain", "proposal" => nil}
           } =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    assert Fake.calls(:enqueue) == []

    # High R score queues job; if Redis handoff entry is already gone/expired, draft/1 returns :ok safely
    Fake.update(:decide, &%{&1 | r: 9_300, t: 7_000})

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               req
               | "anchor_key" => "desktop_note:" <> String.duplicate("12", 16)
             })

    assert [%{args: job}] = Fake.calls(:enqueue)
    # Consume the Redis handoff entry first to simulate expiry/eviction before worker runs
    assert {:ok, _} = CommaWeb.ProactiveLocalDocs.take_writing(job, now_ms: @t0)
    assert :ok = CommaWeb.ProactiveTr.draft(job)
    refute ProactiveDrafts.for_root(ctx.workspace.id, ctx.user["id"], job["root_key"])
  end

  test "browser document notion/drive local_writing + selection_pause + comparison format + PubSub broadcast + stream + steer + mute",
       ctx do
    ctx.profile |> Ecto.Changeset.change(sources: []) |> Repo.update!()
    Fake.put(:grants, [])

    notion_key = "notion:" <> String.duplicate("a1", 16)
    drive_key = "drive:" <> String.duplicate("B2", 12)

    # Without local_writing, notion still skips as document_edge_only
    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "document_edge_only"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "notion",
               "anchor_key" => notion_key,
               "device_id" => "mac-browser",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "idle_pause"
             })

    # Subscribe to PubSub events topic before drafting
    topic = CommaWeb.ProactiveTr.events_topic(ctx.user["id"], ctx.workspace.id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)
    on_exit(fn -> Phoenix.PubSub.unsubscribe(SalixWeb.PubSub, topic) end)

    # Comparison format output for intent_hint="comparison"
    Fake.put(:prd, %{
      "title" => "方案对比表",
      "abstain" => false,
      "table" => %{
        "headers" => ["方案", "延迟 | 成本"],
        "rows" => [
          ["SSE", "低 | 极低"],
          ["轮询", "高 | 较高"]
        ]
      },
      "takeaways" => [
        %{
          "text" => "SSE 推送延迟显著更低，适合实时草稿通知。",
          "cites" => ["root#note#1"]
        }
      ],
      "open_questions" => []
    })

    secret_note = "对比 SSE 推送和盲轮询的延迟与成本，决定是否迁移到实时事件流。"

    trigger_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "notion",
      "anchor_key" => notion_key,
      "device_id" => "mac-browser",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "selection_pause",
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Proactive Architecture",
        "text" => secret_note,
        "selection_mode" => true,
        "intent_hint" => "comparison"
      }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "root_key" => root_key}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", trigger_req)

    assert [%{args: job}] = Fake.calls(:enqueue)
    assert job["local_writing"] == true
    assert is_binary(job["context_token"])
    refute Jason.encode!(job) =~ secret_note

    assert {:ok, row} = CommaWeb.ProactiveTr.draft(job)
    assert row.root_key == root_key
    assert row.body_markdown =~ "| 方案 | 延迟 \\| 成本 |"
    assert row.body_markdown =~ "## Key takeaways"

    # PubSub draft_ready broadcast received in-mailbox immediately
    draft_id = row.id

    assert_received {:proactive_draft_ready,
                     %{draft_id: ^draft_id, draft_rev: 1, root_key: ^root_key}}

    # Claim delivers proposal for notion local_writing without external connectors
    assert %{status: 200, body: %{"ok" => true, "proposal" => proposal}} =
             post(ctx, "/v1/comma/proactive/proposals/claim", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "notion",
               "anchor_key" => notion_key,
               "device_id" => "mac-browser",
               "auth_epoch" => 1,
               "client_ts" => @t0 + 2_000
             })

    assert proposal["draft_id"] == row.id

    # SSE /stream streams UTF-8 chunks + done JSON
    assert %{status: 200, body: stream_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    assert is_binary(stream_body)
    assert stream_body =~ "event: chunk\n"
    assert stream_body =~ "event: done\n"
    assert String.valid?(stream_body)

    # Wrong expected_draft_rev on /stream returns 409
    assert %{status: 409, body: %{"error" => "draft_rev_changed"}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/stream?workspace_id=#{ctx.workspace.id}&expected_draft_rev=99"
             )

    # /steer validates instruction (rejects empty and >500 bytes)
    assert %{status: 400} =
             post(ctx, "/v1/comma/proactive/drafts/#{row.id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "   "
             })

    assert %{status: 400} =
             post(ctx, "/v1/comma/proactive/drafts/#{row.id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => String.duplicate("x", 501)
             })

    # /steer JSON mode bumps draft_rev atomically via CAS and broadcasts draft_ready
    Fake.put(:prd, %{
      "title" => "方案对比表（精简版）",
      "markdown" => "# 方案对比表（精简版）\n\n- 结论：直接切到 SSE 推送。\n"
    })

    assert %{
             status: 200,
             body: %{
               "draft_id" => ^draft_id,
               "draft_rev" => 2,
               "title" => "方案对比表（精简版）",
               "body_markdown" => steered_md
             }
           } =
             post(ctx, "/v1/comma/proactive/drafts/#{row.id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "精简成一句话结论"
             })

    assert steered_md =~ "直接切到 SSE 推送"
    assert_received {:proactive_draft_ready, %{draft_id: ^draft_id, draft_rev: 2}}

    # Stale draft_rev on /steer returns 409 draft_mismatch
    assert %{status: 409, body: %{"error" => "draft_mismatch"}} =
             post(ctx, "/v1/comma/proactive/drafts/#{row.id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "再用旧版本改一次"
             })

    # /steer with stream: true returns SSE chunks + done with draft_rev 3
    Fake.put(:prd, %{
      "title" => "SSE Summary (EN)",
      "markdown" => "# SSE Summary (EN)\n\n- Switch to SSE push.\n"
    })

    assert %{status: 200, body: steer_sse} =
             post(ctx, "/v1/comma/proactive/drafts/#{row.id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 2,
               "instruction" => "Translate to English",
               "stream" => true
             })

    assert steer_sse =~ "event: chunk\n"
    assert steer_sse =~ "event: done\n"
    assert steer_sse =~ "\"draft_rev\":3"
    assert_received {:proactive_draft_ready, %{draft_id: ^draft_id, draft_rev: 3}}

    # /events SSE endpoint forwards queued draft_ready and exits cleanly on draining (0ms deterministic)
    sample_event = %{
      workspace_id: ctx.workspace.id,
      root_key: root_key,
      draft_id: draft_id,
      draft_rev: 3,
      artifact_kind: "prd",
      title: "SSE Summary (EN)",
      expires_at_ms: @t0 + 86_400_000
    }

    send(self(), {:proactive_draft_ready, sample_event})
    send(self(), {SalixWeb.EventStream, :draining})

    assert %{status: 200, body: events_body} =
             get(
               ctx,
               "/v1/comma/proactive/events?workspace_id=#{ctx.workspace.id}&max_wait_ms=5000"
             )

    assert events_body =~ "event: connected\n"
    assert events_body =~ "event: draft_ready\n"
    assert events_body =~ draft_id

    # B3: max_wait_ms > 55_000 returns 400; omitting max_wait_ms exits cleanly on :proactive_events_timeout
    assert %{status: 400} =
             get(
               ctx,
               "/v1/comma/proactive/events?workspace_id=#{ctx.workspace.id}&max_wait_ms=55001"
             )

    send(self(), :proactive_events_timeout)

    assert %{status: 200, body: default_events_body} =
             get(ctx, "/v1/comma/proactive/events?workspace_id=#{ctx.workspace.id}")

    assert default_events_body =~ "event: connected\n"

    # Unified mute: mute site_host:docs.google.com via /scopes/mute -> drive trigger returns scope_muted
    assert %{
             status: 200,
             body: %{"ok" => true, "scope_key" => "site_host:docs.google.com", "mode" => "muted"}
           } =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:docs.google.com",
               "mode" => "muted",
               "label" => "Google Docs"
             })

    drive_req = %{
      trigger_req
      | "anchor_type" => "drive",
        "anchor_key" => drive_key,
        "local_writing" => %{
          "app_name" => "Chrome",
          "title" => "Q1 Design Doc",
          "text" => "Drafting a Q1 design spec for unified proactive mute ledger."
        }
    }

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", drive_req)

    # Clear mute -> drive trigger is evaluated again (and stays strictly R-only when T-only scored)
    assert %{status: 200, body: %{"ok" => true, "mode" => "clear"}} =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:docs.google.com",
               "mode" => "clear"
             })

    Fake.update(:decide, &%{&1 | r: 2_000, t: 9_200})

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "abstain"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", drive_req)

    # Muting site_host:drive.google.com also suppresses bare drive triggers
    assert %{
             status: 200,
             body: %{"ok" => true, "scope_key" => "site_host:drive.google.com", "mode" => "muted"}
           } =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:drive.google.com",
               "mode" => "muted",
               "label" => "Google Drive"
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", drive_req)
  end

  test "notion local_writing works end-to-end when Notion OAuth grant is connected, and steer maps 422/409 errors",
       ctx do
    Fake.put(:grants, %{
      "notion" => %{
        source: %{"connectionId" => "src_notion", "enabled" => true, "appId" => "notion"},
        identity: %{"provider_user_id" => "u_notion", "provider_workspace_id" => "ws_notion"},
        subject: "notion:ws_notion:u_notion"
      }
    })

    notion_key = "notion:" <> String.duplicate("c3", 16)

    Fake.put(:prd, %{
      "title" => "Connected Notion Spec",
      "abstain" => false,
      "verbatim_facts" => [
        %{"text" => "Draft from connected Notion.", "cites" => ["root#note#1"]}
      ],
      "agreed_scope" => [%{"text" => "Keep subject consistent.", "cites" => ["root#note#1"]}],
      "deferred" => [],
      "open_questions" => []
    })

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "notion",
               "anchor_key" => notion_key,
               "device_id" => "mac-browser",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "idle_pause",
               "local_writing" => %{
                 "app_name" => "Chrome",
                 "title" => "Connected Notion",
                 "text" => "Drafting a spec inside a connected Notion workspace."
               }
             })

    assert [%{args: job}] = Fake.calls(:enqueue)
    assert {:ok, row} = CommaWeb.ProactiveTr.draft(job)

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => draft_id}}} =
             post(ctx, "/v1/comma/proactive/proposals/claim", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "notion",
               "anchor_key" => notion_key,
               "device_id" => "mac-browser",
               "auth_epoch" => 1,
               "client_ts" => @t0 + 2_000
             })

    assert draft_id == row.id

    # Preview and stream succeed with connected Notion OAuth grant (no 403 object_access_denied)
    assert %{status: 200, body: %{"draft_id" => ^draft_id}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert %{status: 200, body: stream_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{draft_id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    assert stream_body =~ "event: done\n"

    # Invalid steer LLM output maps to 422 invalid_draft (not 503)
    Fake.put(:prd, %{"unexpected" => "shape"})

    assert %{status: 422, body: %{"error" => "invalid_draft"}} =
             post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "Make it shorter"
             })

    # Fabricated URLs (markdown, bare, angle-bracket, reference-style) and fabricated citation tags all return 422
    for bad_md <- [
          "# Injected\n\n- See [evil](https://evil.example/phish).\n",
          "# Bare URL\n\n- Visit https://evil.example/bare.\n",
          "# Angle URL\n\n- Visit <https://evil.example/angle>.\n",
          "# Ref Link\n\n- See [x][1]\n\n[1]: https://evil.example/ref\n",
          "# Fake Cite\n\n- Supported by `root#99`.\n"
        ] do
      Fake.put(:prd, %{"title" => "Bad Output", "markdown" => bad_md})

      assert %{status: 422, body: %{"error" => "invalid_draft"}} =
               post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
                 "workspace_id" => ctx.workspace.id,
                 "draft_rev" => 1,
                 "instruction" => "Add a helpful link"
               })
    end

    # Exceeding steer rewrite cap (10 steers after initial draft) maps to 409 tr_rewrite_limit
    for rev <- 1..10 do
      Fake.put(:prd, %{
        "title" => "Steered v#{rev + 1}",
        "markdown" => "# Steered v#{rev + 1}\n\n- Revised body #{rev + 1}.\n"
      })

      assert %{status: 200, body: %{"draft_rev" => next_rev}} =
               post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
                 "workspace_id" => ctx.workspace.id,
                 "draft_rev" => rev,
                 "instruction" => "Revision #{rev + 1}"
               })

      assert next_rev == rev + 1
    end

    # Pre-check rejects 11th steer with 409 BEFORE calling the LLM (zero wasted tokens)
    prd_calls_before = length(Fake.calls(:prd))
    Fake.put(:prd, %{"title" => "Too many", "markdown" => "# Too many\n\n- Overflow.\n"})

    assert %{status: 409, body: %{"error" => "tr_rewrite_limit"}} =
             post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 11,
               "instruction" => "One too many"
             })

    assert length(Fake.calls(:prd)) == prd_calls_before
  end

  test "on_demand_draft stages intent with 0 LLM/enqueue calls, streams single-flight with deliverable_format, and preserves format on steer",
       ctx do
    note_key = "desktop_note:" <> String.duplicate("e1", 16)

    comparison_answer = %{
      "title" => "Option A vs Option B",
      "abstain" => false,
      "table" => %{
        "headers" => ["Option", "Tradeoff"],
        "rows" => [["A", "Faster"], ["B", "Cheaper"]]
      },
      "takeaways" => [%{"text" => "Compare A vs B before launch.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    }

    Fake.put(:prd, comparison_answer)

    trigger_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => note_key,
      "device_id" => "mac-od",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "selection_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Pricing Comparison",
        "text" => "Compare option A and option B tradeoffs for Q2 rollout.",
        "selection_mode" => true,
        "intent_hint" => "comparison"
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "claimed" => true,
               "proposal" => %{
                 "draft_id" => draft_id,
                 "draft_rev" => 0,
                 "intent_only" => true,
                 "artifact_kind" => "prd",
                 "deliverable_format" => "comparison",
                 "title" => "Pricing Comparison",
                 "expires_at_ms" => expires_at_ms
               }
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", trigger_req)

    assert expires_at_ms == @t0 + 900_000
    assert Fake.calls(:enqueue) == []
    assert Fake.calls(:llm) == []

    # S1: Repeated on_demand_draft trigger for the same root_key + evidence_rev while intent is active
    # does NOT create a new draft_id and returns already_delivered.
    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "already_delivered"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", trigger_req)

    # Concurrent /stream requests share one cross-pod Redis NX single-flight LLM generation (exact 1 LLM call).
    test_pid = self()

    Fake.put(:during_llm, fn ->
      send(test_pid, {:llm_entered, self()})

      receive do
        :release_llm -> :ok
      end
    end)

    t1 =
      Task.async(fn ->
        get(
          ctx,
          "/v1/comma/proactive/drafts/#{draft_id}/stream?workspace_id=#{ctx.workspace.id}"
        )
      end)

    llm_pid =
      receive do
        {:llm_entered, pid} -> pid
      end

    t2 =
      Task.async(fn ->
        get(
          ctx,
          "/v1/comma/proactive/drafts/#{draft_id}/stream?workspace_id=#{ctx.workspace.id}"
        )
      end)

    # Wait until t2 is subscribed to the PubSub completion topic (deterministic barrier, no sleep).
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
    send(llm_pid, :release_llm)

    res1 = Task.await(t1, :infinity)
    res2 = Task.await(t2, :infinity)
    Fake.put(:during_llm, nil)

    assert length(Fake.calls(:llm)) == 1

    for res <- [res1, res2] do
      assert res.status == 200
      assert res.body =~ "event: status\ndata: {\"stage\":\"generating\"}\n\n"
      assert res.body =~ "event: chunk\n"
      assert res.body =~ "event: done\n"
      assert res.body =~ "\"draft_rev\":1"
      assert res.body =~ "\"intent_only\":false"
      assert res.body =~ "\"deliverable_format\":\"comparison\""
    end

    # S1: Once materialized into draft_rev: 1, subsequent selection_pause and idle_pause triggers
    # on the same anchor MUST NOT re-deliver the same proposal.
    for bp <- ["selection_pause", "idle_pause"] do
      assert %{status: 200, body: %{"ok" => false, "proposal" => nil}} =
               post(
                 ctx,
                 "/v1/comma/proactive/anchor-trigger",
                 Map.put(trigger_req, "breakpoint_kind", bp)
               )
    end

    # Preview and list_drafts read deliverable_format directly from Home tr.draft (100% cross-pod stateless)
    assert %{
             status: 200,
             body: %{
               "draft_id" => ^draft_id,
               "draft_rev" => 1,
               "deliverable_format" => "comparison"
             }
           } =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert %{status: 200, body: %{"drafts" => drafts_list}} =
             get(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}")

    assert Enum.any?(
             drafts_list,
             &(&1["draft_id"] == draft_id and &1["deliverable_format"] == "comparison")
           )

    # Steer preserves deliverable_format ("comparison") in Home tr.draft, never drops back to "prd"
    Fake.put(:prd, %{
      "title" => "Option A vs Option B (Concise)",
      "markdown" => "# Option A vs Option B (Concise)\n\n- Compare A vs B.\n"
    })

    assert %{
             status: 200,
             body: %{
               "draft_id" => ^draft_id,
               "draft_rev" => 2,
               "deliverable_format" => "comparison"
             }
           } =
             post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "Make it shorter"
             })

    # Verify preview after steer still returns "comparison"
    assert %{status: 200, body: %{"draft_rev" => 2, "deliverable_format" => "comparison"}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    # Summary and reply_draft formats also propagate on intent proposal, and Home.dismiss works cross-pod on intent_ready
    for {hint, suffix} <- [{"summary", "e2"}, {"reply_draft", "e3"}] do
      req = %{
        trigger_req
        | "anchor_key" => "desktop_note:" <> String.duplicate(suffix, 16),
          "local_writing" => Map.put(trigger_req["local_writing"], "intent_hint", hint)
      }

      assert %{
               status: 200,
               body: %{
                 "ok" => true,
                 "proposal" => %{
                   "key" => prop_key,
                   "intent_epoch" => prop_epoch,
                   "draft_id" => prop_draft_id,
                   "draft_rev" => 0,
                   "intent_only" => true,
                   "deliverable_format" => ^hint
                 }
               }
             } = post(ctx, "/v1/comma/proactive/anchor-trigger", req)

      if hint == "reply_draft" do
        assert %{status: 200, body: %{"ok" => true}} =
                 post(ctx, "/v1/comma/proactive/proposals/#{URI.encode(prop_key)}/dismiss", %{
                   "workspace_id" => ctx.workspace.id,
                   "intent_epoch" => prop_epoch,
                   "draft_id" => prop_draft_id
                 })

        assert :not_found =
                 CommaWeb.ProactiveLocalDocs.get_intent(
                   ctx.user["id"],
                   ctx.workspace.id,
                   prop_draft_id,
                   @t0
                 )
      end
    end

    # Leader crash releases Redis flight lock and notifies follower without hanging
    crash_key = "desktop_note:" <> String.duplicate("e6", 16)

    assert %{status: 200, body: %{"proposal" => %{"draft_id" => crash_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               trigger_req
               | "anchor_key" => crash_key
             })

    Fake.put(:during_llm, fn -> raise "boom_in_leader" end)

    assert %{status: 200, body: crash_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{crash_id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    Fake.put(:during_llm, nil)
    assert crash_body =~ "event: error\ndata: {\"error\":\"draft_failed\"}\n\n"

    # Flight lock was released in after block so it can be acquired immediately
    assert {:ok, lock_tok} =
             CommaWeb.ProactiveLocalDocs.acquire_intent_flight(
               crash_id,
               ctx.user["id"],
               ctx.workspace.id
             )

    assert :ok =
             CommaWeb.ProactiveLocalDocs.release_intent_flight(
               crash_id,
               ctx.user["id"],
               ctx.workspace.id,
               lock_tok
             )

    # Quota/admission failure BEFORE pop_writing does NOT consume staged writing in Redis
    quota_key = "desktop_note:" <> String.duplicate("e7", 16)

    assert %{status: 200, body: %{"proposal" => %{"draft_id" => quota_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               trigger_req
               | "anchor_key" => quota_key
             })

    # Exhaust daily draft cap (5/day)
    now_dt = DateTime.from_unix!(@t0 * 1000, :microsecond)

    for i <- 1..5 do
      Comma.ProactiveTrUsage.admit(
        ctx.user["id"],
        ctx.workspace.id,
        :draft,
        "rk1:exhaust_#{i}",
        now_dt
      )
    end

    assert %{status: 200, body: quota_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{quota_id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    assert quota_body =~
             "event: error\ndata: {\"error\":\"daily_budget_exhausted\",\"retryable\":false}\n\n"

    # Staged intent and writing are still intact in Redis!
    assert {:ok, %{"context_token" => quota_tok, "root_key" => q_rk, "evidence_rev" => q_rev}} =
             CommaWeb.ProactiveLocalDocs.get_intent(
               ctx.user["id"],
               ctx.workspace.id,
               quota_id,
               @t0
             )

    assert {:ok, _read} =
             CommaWeb.ProactiveLocalDocs.pop_writing(
               %{
                 "root_key" => q_rk,
                 "evidence_rev" => q_rev,
                 "context_token" => quota_tok
               },
               now_ms: @t0
             )

    # Invalid citation on /stream emits error event and cleans up placeholder without persisting PG draft
    # (Advance clock by 1 day + 1s so daily draft budget resets for the remaining checks)
    Fake.update(:now, &(&1 + 86_401_000))
    bad_key = "desktop_note:" <> String.duplicate("e4", 16)

    assert %{status: 200, body: %{"proposal" => %{"draft_id" => bad_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               trigger_req
               | "anchor_key" => bad_key
             })

    Fake.put(:prd, %{
      "title" => "Hallucinated",
      "abstain" => false,
      "table" => %{"headers" => ["A", "B"], "rows" => [["1", "2"]]},
      "takeaways" => [%{"text" => "Fabricated fact.", "cites" => ["root#nonexistent"]}],
      "open_questions" => []
    })

    assert %{status: 200, body: err_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{bad_id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    assert err_body =~ "event: status\n"
    assert err_body =~ "event: error\ndata: {\"error\":\"invalid_citation\"}\n\n"
    assert Repo.get(EphemeralProactiveDraft, bad_id) == nil

    # Expired intent emits draft_expired with 0 LLM calls
    exp_key = "desktop_note:" <> String.duplicate("e5", 16)

    assert %{status: 200, body: %{"proposal" => %{"draft_id" => exp_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               trigger_req
               | "anchor_key" => exp_key
             })

    llm_before_exp = length(Fake.calls(:llm))
    Fake.update(:now, &(&1 + 900_001))

    assert %{status: 200, body: exp_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{exp_id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    assert exp_body =~ "event: error\ndata: {\"error\":\"draft_expired\",\"retryable\":false}\n\n"
    assert length(Fake.calls(:llm)) == llm_before_exp

    # B3: After an unclicked intent expires (> 15m), editing the text (new evidence_rev)
    # and triggering again MUST yield a fresh intent_only proposal (never stuck in already_delivered).
    b3_key = "desktop_note:" <> String.duplicate("e8", 16)

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "draft_id" => first_b3_id,
                 "draft_rev" => 0,
                 "intent_only" => true
               }
             }
           } =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               trigger_req
               | "anchor_key" => b3_key
             })

    Fake.update(:now, &(&1 + 900_001))

    # Same unchanged text (same evidence_rev) after expiry MUST NOT re-deliver
    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "already_delivered"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               trigger_req
               | "anchor_key" => b3_key
             })

    updated_b3_req = %{
      trigger_req
      | "anchor_key" => b3_key,
        "local_writing" =>
          Map.put(
            trigger_req["local_writing"],
            "text",
            "Updated comparison of option A, option B, and option C for Q3 rollout."
          )
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" => %{
                 "draft_id" => second_b3_id,
                 "draft_rev" => 0,
                 "intent_only" => true,
                 "deliverable_format" => "comparison"
               }
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", updated_b3_req)

    assert second_b3_id != first_b3_id
  end

  test "intent_hint prototype routes to demo when proactive-demo is supported and falls back to prd otherwise",
       ctx do
    old_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    on_exit(fn ->
      if is_nil(old_demo),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, old_demo)
    end)

    base_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("f1", 16),
      "device_id" => "mac-proto",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "selection_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Interactive Pricing Calculator",
        "text" => "Build an interactive pricing calculator prototype with seat sliders.",
        "selection_mode" => true,
        "intent_hint" => "prototype"
      }
    }

    # With proactive-demo capability -> routes to artifact_kind: "demo" (deliverable_format nil)
    res_demo =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/proactive/anchor-trigger",
        json: base_req,
        headers: [
          {"authorization", "Bearer " <> ctx.session["token"]},
          {"x-comma-client", "electron"},
          {"x-comma-client-capabilities", "proactive-demo"}
        ]
      )

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" =>
                 %{
                   "artifact_kind" => "demo",
                   "draft_rev" => 0,
                   "intent_only" => true
                 } = demo_proposal
             }
           } = res_demo

    assert demo_proposal["deliverable_format"] == nil

    # Without proactive-demo capability -> falls back safely to artifact_kind: "prd"
    fallback_req = %{base_req | "anchor_key" => "desktop_note:" <> String.duplicate("f2", 16)}

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "artifact_kind" => "prd",
                 "deliverable_format" => "prd",
                 "draft_rev" => 0,
                 "intent_only" => true
               }
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", fallback_req)
  end

  test "Feishu browser document page_origin honors site_host mute/unmute and ignores invalid page_origin",
       ctx do
    feishu_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("d1", 16),
      "device_id" => "mac-feishu",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Feishu PRD",
        "text" => "Drafting Q3 roadmap specification in Feishu docx.",
        "page_origin" => "https://acme.feishu.cn"
      }
    }

    # Mute exact host site_host:acme.feishu.cn -> trigger returns :scope_muted
    assert %{status: 200, body: %{"ok" => true, "mode" => "muted"}} =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:acme.feishu.cn",
               "mode" => "muted",
               "label" => "acme.feishu.cn"
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", feishu_req)

    # Clear mute -> trigger succeeds again
    assert %{status: 200, body: %{"ok" => true, "mode" => "clear"}} =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:acme.feishu.cn",
               "mode" => "clear"
             })

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", feishu_req)

    # Muting parent domain site_host:feishu.cn also suppresses subdomain acme.feishu.cn
    assert %{status: 200, body: %{"ok" => true, "mode" => "muted"}} =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:feishu.cn",
               "mode" => "muted",
               "label" => "feishu.cn"
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               feishu_req
               | "anchor_key" => "desktop_note:" <> String.duplicate("d2", 16)
             })

    # Invalid page_origin (userinfo / http) is ignored without returning 400
    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               feishu_req
               | "anchor_key" => "desktop_note:" <> String.duplicate("d3", 16),
                 "local_writing" =>
                   Map.put(
                     feishu_req["local_writing"],
                     "page_origin",
                     "https://user:pass@acme.feishu.cn"
                   )
             })
  end

  test "GET /drafts/:id/preview materializes on-demand demo and image intents single-flight, rejects lease_only=1 on rev 0, and cleans up expired intents",
       ctx do
    saved =
      for key <- [:proactive_demo_enabled, :proactive_image_enabled],
          do: {key, SystemsRuntime.get_env(:comma_core, key)}

    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    on_exit(fn ->
      Enum.each(saved, fn {key, val} ->
        if is_nil(val),
          do: SystemsRuntime.delete_env(:comma_core, key),
          else: SystemsRuntime.put_env(:comma_core, key, val)
      end)
    end)

    demo_html = "<!doctype html><html><body><div id=\"calc\">Demo</div></body></html>"

    Fake.put(
      :demo_resp,
      {:ok,
       %{
         "abstain" => false,
         "title" => "Interactive Pricing Calculator",
         "caption_markdown" => "Seat pricing prototype.",
         "demo_html" => demo_html
       }}
    )

    png_16 =
      <<0x89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 16::32-big, 16::32-big, 8, 2, 0, 0, 0>>

    Fake.put(:media_config, %{
      "image_config" => %{
        "provider" => "openai",
        "model" => "gpt-image-1",
        "credential_scope" => "platform",
        "provider_config" => %{"base_url" => "https://img.example.test", "api_key" => "sk-test"}
      }
    })

    Fake.put(
      :image_brief,
      {:ok,
       %{
         "abstain" => false,
         "title" => "Service Flow Diagram",
         "caption_markdown" => "Visual architecture overview.",
         "image_prompt" => "Clean diagram of two services."
       }}
    )

    Fake.put(:image_resp, {:ok, %{b64: Base.encode64(png_16), mime_type: "image/png"}})

    auth_get = fn path, caps ->
      headers = [{"authorization", "Bearer " <> ctx.session["token"]}]

      headers =
        if caps == [],
          do: headers,
          else: [{"x-comma-client-capabilities", Enum.join(caps, ",")} | headers]

      CommaWeb.TestSupport.RouterClient.request!(:get, path, headers: headers, retry: false)
    end

    auth_post = fn path, body, caps ->
      headers = [{"authorization", "Bearer " <> ctx.session["token"]}]

      headers =
        if caps == [],
          do: headers,
          else: [{"x-comma-client-capabilities", Enum.join(caps, ",")} | headers]

      CommaWeb.TestSupport.RouterClient.request!(:post, path,
        json: body,
        headers: headers,
        retry: false
      )
    end

    # 1. On-demand demo intent (prototype route): 0 demo/llm/oban calls at trigger time
    demo_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("a1", 16),
      "device_id" => "mac-preview-demo",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "selection_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Interactive Pricing Calculator",
        "text" => "Build an interactive pricing calculator prototype with seat sliders.",
        "selection_mode" => true,
        "intent_hint" => "prototype"
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "draft_id" => demo_id,
                 "draft_rev" => 0,
                 "intent_only" => true,
                 "artifact_kind" => "demo"
               }
             }
           } = auth_post.("/v1/comma/proactive/anchor-trigger", demo_req, ["proactive-demo"])

    assert Fake.calls(:demo) == []
    assert Fake.calls(:llm) == []
    assert Fake.calls(:enqueue) == []

    # lease_only=1 with expected_draft_rev=0 is rejected with 400 and does NOT materialize
    assert %{status: 400, body: %{"error" => "invalid"}} =
             auth_get.(
               "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0&lease_only=1",
               ["proactive-demo"]
             )

    assert Fake.calls(:demo) == []

    # Unsupported capability returns 409 without materializing
    assert %{status: 409, body: %{"error" => "unsupported_artifact_kind"}} =
             auth_get.(
               "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0",
               []
             )

    assert Fake.calls(:demo) == []

    # Wrong expected_draft_rev=1 while still rev 0 returns 409 without materializing
    assert %{status: 409, body: %{"error" => "draft_rev_changed"}} =
             auth_get.(
               "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=1",
               ["proactive-demo"]
             )

    assert Fake.calls(:demo) == []

    # Concurrent dual GET /preview (one with expected_draft_rev=0, one omitted) -> single-flight (1 demo call)
    test_pid = self()

    Fake.put(:during_demo, fn ->
      send(test_pid, {:demo_started, self()})

      receive do
        :release_demo -> :ok
      end
    end)

    t1 =
      Task.async(fn ->
        auth_get.(
          "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0",
          ["proactive-demo"]
        )
      end)

    demo_pid =
      receive do
        {:demo_started, pid} -> pid
      end

    t2 =
      Task.async(fn ->
        auth_get.(
          "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}",
          ["proactive-demo"]
        )
      end)

    done_topic =
      CommaWeb.ProactiveTr.Drafts.intent_done_topic(ctx.user["id"], ctx.workspace.id, demo_id)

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
    send(demo_pid, :release_demo)

    res1 = Task.await(t1, :infinity)
    res2 = Task.await(t2, :infinity)
    Fake.put(:during_demo, nil)

    assert length(Fake.calls(:demo)) == 1

    for res <- [res1, res2] do
      assert %{
               status: 200,
               body: %{
                 "draft_id" => ^demo_id,
                 "draft_rev" => 1,
                 "intent_only" => false,
                 "artifact_kind" => "demo",
                 "artifact_mime" => "text/html",
                 "demo_html" => ^demo_html
               }
             } = res
    end

    # NB1: A late non-lease GET /preview with expected_draft_rev=0 (e.g. double-click or second
    # device racing intent deletion) returns the materialized rev 1 draft with 0 extra demo calls.
    assert %{
             status: 200,
             body: %{
               "draft_id" => ^demo_id,
               "draft_rev" => 1,
               "intent_only" => false,
               "artifact_kind" => "demo",
               "demo_html" => ^demo_html
             }
           } =
             auth_get.(
               "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0",
               ["proactive-demo"]
             )

    assert length(Fake.calls(:demo)) == 1

    # 2. On-demand image intent (high image_bp): 0 image calls at trigger, GET /preview materializes image_base64
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 6_000,
      t: 5_000,
      image: 9_200,
      demo: 0,
      reopen: 0
    })

    img_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("a2", 16),
      "device_id" => "mac-preview-img",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Service Flow Diagram",
        "text" => "Sketch the request flow between API gateway and worker pool."
      }
    }

    enqueues_before_img = length(Fake.calls(:enqueue))

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "draft_id" => img_id,
                 "draft_rev" => 0,
                 "intent_only" => true,
                 "artifact_kind" => "image"
               }
             }
           } = auth_post.("/v1/comma/proactive/anchor-trigger", img_req, ["proactive-image"])

    assert Fake.calls(:image_brief) == []
    assert Fake.calls(:image_gen) == []
    assert length(Fake.calls(:enqueue)) == enqueues_before_img

    expected_b64 = Base.encode64(png_16)

    assert %{
             status: 200,
             body: %{
               "draft_id" => ^img_id,
               "draft_rev" => 1,
               "intent_only" => false,
               "artifact_kind" => "image",
               "artifact_mime" => "image/png",
               "image_base64" => ^expected_b64
             }
           } =
             auth_get.(
               "/v1/comma/proactive/drafts/#{img_id}/preview?workspace_id=#{ctx.workspace.id}",
               ["proactive-image"]
             )

    assert length(Fake.calls(:image_brief)) == 1
    assert length(Fake.calls(:image_gen)) == 1

    # 3. Expired intent on GET /preview returns 410 draft_expired, 0 generation calls, and cleans up Redis + Home tr.intent
    exp_req = %{img_req | "anchor_key" => "desktop_note:" <> String.duplicate("a3", 16)}

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "key" => exp_mail_key,
                 "draft_id" => exp_id,
                 "draft_rev" => 0,
                 "intent_only" => true
               }
             }
           } = auth_post.("/v1/comma/proactive/anchor-trigger", exp_req, ["proactive-image"])

    Fake.update(:now, &(&1 + 900_001))

    assert %{status: 410, body: %{"error" => "draft_expired"}} =
             auth_get.(
               "/v1/comma/proactive/drafts/#{exp_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0",
               ["proactive-image"]
             )

    assert length(Fake.calls(:image_brief)) == 1
    assert length(Fake.calls(:image_gen)) == 1

    assert :not_found =
             CommaWeb.ProactiveLocalDocs.get_intent(
               ctx.user["id"],
               ctx.workspace.id,
               exp_id,
               Fake.get(:now)
             )

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)
    exp_entry = CommaWeb.ProactiveTr.Home.entry(c, exp_mail_key)
    assert get_in(exp_entry, ["tr", "intent"]) == nil
  end

  test "ProactiveCheck.Pipeline tr_state forwards local_writing, selection_mode, and intent_hint without mutating non-local-writing state or question wording",
       ctx do
    # 1. Non-local-writing discussion omits local_writing/selection_mode/intent_hint keys from decide state
    #    and preserves the verbatim calibrated PRD question on "r".
    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "slack",
               "anchor_key" => @root_key,
               "device_id" => "mac-state-1",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "idle_pause"
             })

    [non_local_state | _] = Fake.calls(:states)
    refute Map.has_key?(non_local_state, "local_writing")
    refute Map.has_key?(non_local_state, "selection_mode")
    refute Map.has_key?(non_local_state, "intent_hint")

    [slack_questions] = Fake.calls(:decide_questions)
    assert is_binary(slack_questions["r"]["instructions"])
    assert byte_size(slack_questions["r"]["instructions"]) > 0

    # 2. Local writing with selection_mode: true + intent_hint: "comparison" passes all three into decide state,
    #    narrows the "r" evaluation question to comparison table, and produces deliverable_format: "comparison" + site_host.
    before_count = length(Fake.calls(:states))
    before_q_count = length(Fake.calls(:decide_questions))

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" => %{
                 "draft_rev" => 0,
                 "intent_only" => true,
                 "deliverable_format" => "comparison",
                 "site_host" => "acme.feishu.cn"
               }
             }
           } =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "desktop_note",
               "anchor_key" => "desktop_note:" <> String.duplicate("b4", 16),
               "device_id" => "mac-state-2",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "selection_pause",
               "on_demand_draft" => true,
               "local_writing" => %{
                 "app_name" => "Chrome",
                 "title" => "Database Comparison",
                 "text" => "Compare Postgres and SQLite for local caching and sync latency.",
                 "selection_mode" => true,
                 "intent_hint" => "comparison",
                 "page_origin" => "https://acme.feishu.cn"
               }
             })

    local_states = Enum.drop(Fake.calls(:states), before_count)
    assert local_states != []

    for state <- local_states do
      assert state["local_writing"] == true
      assert state["selection_mode"] == true
      assert state["intent_hint"] == "comparison"
    end

    [comparison_questions] = Enum.drop(Fake.calls(:decide_questions), before_q_count)
    assert is_binary(comparison_questions["r"]["instructions"])
    assert comparison_questions["r"]["instructions"] != slack_questions["r"]["instructions"]

    # 3. Local writing without intent_hint or page_origin narrows the "r" question to short PRD
    #    and omits "site_host" from proposal.
    before_no_hint_q = length(Fake.calls(:decide_questions))

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" =>
                 %{
                   "draft_rev" => 0,
                   "intent_only" => true,
                   "deliverable_format" => "prd"
                 } = no_origin_proposal
             }
           } =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "desktop_note",
               "anchor_key" => "desktop_note:" <> String.duplicate("b5", 16),
               "device_id" => "mac-state-3",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "idle_pause",
               "on_demand_draft" => true,
               "local_writing" => %{
                 "app_name" => "Notes",
                 "title" => "Offline Sync Spec",
                 "text" => "Drafting requirements for local-first sync conflict resolution."
               }
             })

    refute Map.has_key?(no_origin_proposal, "site_host")
    [no_hint_questions] = Enum.drop(Fake.calls(:decide_questions), before_no_hint_q)
    assert is_binary(no_hint_questions["r"]["instructions"])
    assert no_hint_questions["r"]["instructions"] != comparison_questions["r"]["instructions"]
  end

  test "R1-B1: local_writing.page_origin rejects oversized, NUL, CR/LF, and invalid UTF-8 payloads with 400 while ignoring semantically invalid origins",
       ctx do
    base_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("c1", 16),
      "device_id" => "mac-b1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Origin Validation Spec",
        "text" => "Drafting API validation rules for local writing page origin headers."
      }
    }

    bad_origins = [
      "https://" <> String.duplicate("a", 505),
      "https://acme.feishu.cn" <> <<0>>,
      "https://acme.feishu.cn\nX-Injected: 1",
      "https://acme.feishu.cn\r\n"
    ]

    for bad_origin <- bad_origins do
      req = put_in(base_req, ["local_writing", "page_origin"], bad_origin)

      assert %{status: 400, body: %{"error" => "invalid"}} =
               post(ctx, "/v1/comma/proactive/anchor-trigger", req)
    end

    # Invalid UTF-8 binary cannot be JSON-encoded, so invoke the endpoint directly with decoded params.
    invalid_utf8_req = put_in(base_req, ["local_writing", "page_origin"], <<0xFF, 0xFE>>)

    conn =
      Plug.Test.conn(:post, "/v1/comma/proactive/anchor-trigger")
      |> Map.put(:body_params, invalid_utf8_req)
      |> CommaWeb.ProactiveTrEndpoints.trigger(ctx.user, ctx.session)

    assert conn.status == 400
    assert Jason.decode!(conn.resp_body) == %{"error" => "invalid"}

    # Semantically invalid origin (userinfo) and empty string satisfy framing bounds and are ignored (200).
    for {hex, origin} <- [
          {"c2", "https://user:pass@acme.feishu.cn"},
          {"c3", ""}
        ] do
      ignored_req =
        base_req
        |> Map.put("anchor_key", "desktop_note:" <> String.duplicate(hex, 16))
        |> put_in(["local_writing", "page_origin"], origin)

      assert %{status: 200, body: %{"ok" => true, "lane" => "R", "proposal" => proposal}} =
               post(ctx, "/v1/comma/proactive/anchor-trigger", ignored_req)

      refute Map.has_key?(proposal, "site_host")
    end
  end

  test "R1-B2: Notion and Google Docs proposals expose site_host on trigger/claim (including legacy entries) and honor site_host mute",
       ctx do
    notion_key = "notion:" <> String.duplicate("1a", 16)
    drive_key = "drive:1234567890abcdefghij"

    notion_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "notion",
      "anchor_key" => notion_key,
      "device_id" => "mac-b2",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Notion Launch Plan",
        "text" => "Drafting the Q4 Notion launch checklist and milestone owners."
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" => %{"site_host" => "notion.so", "source_kind" => "notion"}
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", notion_req)

    drive_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "drive",
      "anchor_key" => drive_key,
      "device_id" => "mac-b2",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Drive Architecture Doc",
        "text" => "Drafting the Google Docs architecture review notes and rollout plan.",
        "page_origin" => "https://drive.google.com"
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" => %{"site_host" => "drive.google.com", "source_kind" => "drive"}
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", drive_req)

    # Drive without page_origin defaults to docs.google.com
    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" => %{"site_host" => "docs.google.com", "source_kind" => "drive"}
             }
           } =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               drive_req
               | "anchor_key" => "drive:defaultdocs123456789",
                 "local_writing" => Map.delete(drive_req["local_writing"], "page_origin")
             })

    # Also verify claim path for a materialized Notion draft returns site_host
    Fake.put(:prd, %{
      "title" => "Notion Launch Plan",
      "abstain" => false,
      "verbatim_facts" => [
        %{"text" => "Q4 Notion launch checklist.", "cites" => ["root#note#1"]}
      ],
      "agreed_scope" => [%{"text" => "Track milestone owners.", "cites" => ["root#note#1"]}],
      "deferred" => [],
      "open_questions" => []
    })

    notion_claim_key = "notion:" <> String.duplicate("2b", 16)

    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "claimed" => false}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               notion_req
               | "anchor_key" => notion_claim_key,
                 "on_demand_draft" => false
             })

    assert [%{args: job_args}] = Fake.calls(:enqueue)
    assert {:ok, _row} = CommaWeb.ProactiveTr.draft(job_args)

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "claimed" => true,
               "proposal" => %{"site_host" => "notion.so", "source_kind" => "notion"}
             }
           } =
             post(ctx, "/v1/comma/proactive/proposals/claim", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "notion",
               "anchor_key" => notion_claim_key,
               "device_id" => "mac-b2",
               "auth_epoch" => 1,
               "client_ts" => @t0
             })

    # Muting site_host:notion.so and site_host:drive.google.com suppresses subsequent triggers
    for host <- ["notion.so", "drive.google.com"] do
      assert %{status: 200, body: %{"ok" => true, "mode" => "muted"}} =
               post(ctx, "/v1/comma/proactive/scopes/mute", %{
                 "workspace_id" => ctx.workspace.id,
                 "scope_key" => "site_host:" <> host,
                 "mode" => "muted",
                 "label" => host
               })
    end

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               notion_req
               | "anchor_key" => "notion:" <> String.duplicate("3c", 16)
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               drive_req
               | "anchor_key" => "drive:abcdefghij1234567890"
             })
  end

  test "R1-B2 spoofed page_origin cannot pollute notion/drive site_host or bypass site_host mute",
       ctx do
    notion_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "notion",
      "anchor_key" => "notion:" <> String.duplicate("4d", 16),
      "device_id" => "mac-b2-spoof",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Notion Spoof Test",
        "text" => "Drafting Notion doc with spoofed page origin header to test mute isolation.",
        "page_origin" => "https://evil.example.com"
      }
    }

    drive_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "drive",
      "anchor_key" => "drive:spoof1234567890abcde",
      "device_id" => "mac-b2-spoof",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Drive Spoof Test",
        "text" => "Drafting Google Doc with spoofed page origin header to test mute isolation.",
        "page_origin" => "https://evil.example.com"
      }
    }

    # 1. Before muting: spoofed page_origin must not pollute proposal.site_host
    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" => %{"site_host" => "notion.so", "source_kind" => "notion"}
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", notion_req)

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" => %{"site_host" => "docs.google.com", "source_kind" => "drive"}
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", drive_req)

    # 2. After muting site_host:notion.so and site_host:docs.google.com,
    #    spoofed evil.example.com and team.notion.so cannot bypass mute.
    for host <- ["notion.so", "docs.google.com"] do
      assert %{status: 200, body: %{"ok" => true, "mode" => "muted"}} =
               post(ctx, "/v1/comma/proactive/scopes/mute", %{
                 "workspace_id" => ctx.workspace.id,
                 "scope_key" => "site_host:" <> host,
                 "mode" => "muted",
                 "label" => host
               })
    end

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               notion_req
               | "anchor_key" => "notion:" <> String.duplicate("5e", 16)
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               notion_req
               | "anchor_key" => "notion:" <> String.duplicate("6f", 16),
                 "local_writing" =>
                   Map.put(notion_req["local_writing"], "page_origin", "https://team.notion.so")
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               drive_req
               | "anchor_key" => "drive:spoof9999999999abcde"
             })
  end

  test "R1-B2 cross-host docs.google.com <-> drive.google.com mute blocks unclaimed draft delivery and claim in both directions",
       ctx do
    Fake.put(:prd, %{
      "title" => "Drive Cross-Host Spec",
      "abstain" => false,
      "verbatim_facts" => [
        %{"text" => "Cross-host mute regression.", "cites" => ["root#note#1"]}
      ],
      "agreed_scope" => [
        %{"text" => "Block delivery across docs/drive.", "cites" => ["root#note#1"]}
      ],
      "deferred" => [],
      "open_questions" => []
    })

    # Direction 1: Draft created on docs.google.com -> mute docs.google.com -> trigger/claim from drive.google.com is muted
    docs_key = "drive:crossdocs12345678901"

    docs_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "drive",
      "anchor_key" => docs_key,
      "device_id" => "mac-cross-1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => false,
      "local_writing" => %{
        "app_name" => "Chrome",
        "title" => "Docs Origin Draft",
        "text" => "Drafting a Google Docs spec that should stay muted from Drive.",
        "page_origin" => "https://docs.google.com"
      }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "claimed" => false}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", docs_req)

    [%{args: docs_job_args}] = Fake.calls(:enqueue)
    assert {:ok, _row} = CommaWeb.ProactiveTr.draft(docs_job_args)

    assert %{status: 200, body: %{"ok" => true, "mode" => "muted"}} =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:docs.google.com",
               "mode" => "muted",
               "label" => "docs.google.com"
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               docs_req
               | "local_writing" =>
                   Map.put(docs_req["local_writing"], "page_origin", "https://drive.google.com")
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/proposals/claim", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "drive",
               "anchor_key" => docs_key,
               "device_id" => "mac-cross-1",
               "auth_epoch" => 1,
               "client_ts" => @t0
             })

    # Clear docs.google.com mute, then test Direction 2:
    # Draft created on drive.google.com -> mute drive.google.com -> trigger/claim from docs.google.com is muted
    assert %{status: 200, body: %{"ok" => true, "mode" => "clear"}} =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:docs.google.com",
               "mode" => "clear"
             })

    enqueues_before = length(Fake.calls(:enqueue))
    drive_key = "drive:crossdrive1234567890"

    drive_req = %{
      docs_req
      | "anchor_key" => drive_key,
        "local_writing" =>
          Map.put(docs_req["local_writing"], "page_origin", "https://drive.google.com")
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "claimed" => false}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", drive_req)

    [%{args: drive_job_args}] = Enum.drop(Fake.calls(:enqueue), enqueues_before)
    assert {:ok, _row} = CommaWeb.ProactiveTr.draft(drive_job_args)

    assert %{status: 200, body: %{"ok" => true, "mode" => "muted"}} =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:drive.google.com",
               "mode" => "muted",
               "label" => "drive.google.com"
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               drive_req
               | "local_writing" =>
                   Map.put(drive_req["local_writing"], "page_origin", "https://docs.google.com")
             })

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "scope_muted"}} =
             post(ctx, "/v1/comma/proactive/proposals/claim", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "drive",
               "anchor_key" => drive_key,
               "device_id" => "mac-cross-1",
               "auth_epoch" => 1,
               "client_ts" => @t0
             })
  end

  test "R1-B3: expired Redis local_writing does not burn daily draft quota, and exhausted budget preserves Redis local_writing",
       ctx do
    owner_id = ctx.user["id"]

    draft_usage_count = fn ->
      Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^owner_id and u.kind in ["draft", "draft_image", "draft_demo"]
        ),
        :count
      )
    end

    make_req = fn hex ->
      %{
        "workspace_id" => ctx.workspace.id,
        "anchor_type" => "desktop_note",
        "anchor_key" => "desktop_note:" <> String.duplicate(hex, 16),
        "device_id" => "mac-b3",
        "auth_epoch" => 1,
        "client_ts" => @t0,
        "breakpoint_kind" => "idle_pause",
        "on_demand_draft" => true,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Quota Safety Note #{hex}",
          "text" =>
            "Drafting quota safety requirements for on-demand stream materialization #{hex}."
        }
      }
    end

    # 1. Stage on-demand intent, then evict its Redis local_writing ciphertext so pop_writing returns :error.
    assert %{status: 200, body: %{"proposal" => %{"draft_id" => exp_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", make_req.("d1"))

    {:ok, %{"root_key" => exp_rk, "evidence_rev" => exp_rev, "context_token" => exp_tok}} =
      CommaWeb.ProactiveLocalDocs.get_intent(owner_id, ctx.workspace.id, exp_id, @t0)

    assert {:ok, _} =
             CommaWeb.ProactiveLocalDocs.pop_writing(
               %{
                 "root_key" => exp_rk,
                 "evidence_rev" => exp_rev,
                 "context_token" => exp_tok
               },
               now_ms: @t0
             )

    before_count = draft_usage_count.()

    assert %{status: 200, body: exp_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{exp_id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    assert exp_body =~ "event: error\ndata: {\"error\":\"draft_expired\",\"retryable\":false}\n\n"
    assert draft_usage_count.() == before_count

    # 2. Exhaust daily draft cap (5/day), then stream another staged intent -> budget error without popping Redis writing.
    assert %{status: 200, body: %{"proposal" => %{"draft_id" => quota_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", make_req.("d2"))

    now_dt = DateTime.from_unix!(@t0 * 1000, :microsecond)

    for i <- 1..5 do
      assert :ok =
               Comma.ProactiveTrUsage.admit(
                 owner_id,
                 ctx.workspace.id,
                 :draft,
                 "rk1:b3_cap_#{i}",
                 now_dt
               )
    end

    assert %{status: 200, body: quota_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{quota_id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    assert quota_body =~
             "event: error\ndata: {\"error\":\"daily_budget_exhausted\",\"retryable\":false}\n\n"

    assert {:ok, %{"root_key" => q_rk, "evidence_rev" => q_rev, "context_token" => q_tok}} =
             CommaWeb.ProactiveLocalDocs.get_intent(owner_id, ctx.workspace.id, quota_id, @t0)

    assert {:ok, _read} =
             CommaWeb.ProactiveLocalDocs.pop_writing(
               %{
                 "root_key" => q_rk,
                 "evidence_rev" => q_rev,
                 "context_token" => q_tok
               },
               now_ms: @t0
             )

    # 3. Last-slot (4/5 used) race: two distinct intents race for slot 5 -> exactly one succeeds
    #    and consumes slot 5, while the loser returns daily_budget_exhausted WITHOUT popping its Redis writing.
    Fake.update(:now, &(&1 + 86_401_000))
    now_day2 = Fake.get(:now)
    now_day2_dt = DateTime.from_unix!(now_day2 * 1000, :microsecond)

    Fake.put(:prd, %{
      "title" => "Quota Race Note",
      "abstain" => false,
      "verbatim_facts" => [%{"text" => "Quota race test.", "cites" => ["root#note#1"]}],
      "agreed_scope" => [%{"text" => "Reserve before pop.", "cites" => ["root#note#1"]}],
      "deferred" => [],
      "open_questions" => []
    })

    for i <- 1..4 do
      assert :ok =
               Comma.ProactiveTrUsage.admit(
                 owner_id,
                 ctx.workspace.id,
                 :draft,
                 "rk1:b3_slot4_#{i}",
                 now_day2_dt
               )
    end

    assert %{status: 200, body: %{"proposal" => %{"draft_id" => race_a_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               make_req.("d3")
               | "client_ts" => now_day2
             })

    assert %{status: 200, body: %{"proposal" => %{"draft_id" => race_b_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               make_req.("d4")
               | "client_ts" => now_day2
             })

    t_a =
      Task.async(fn ->
        get(
          ctx,
          "/v1/comma/proactive/drafts/#{race_a_id}/stream?workspace_id=#{ctx.workspace.id}"
        )
      end)

    t_b =
      Task.async(fn ->
        get(
          ctx,
          "/v1/comma/proactive/drafts/#{race_b_id}/stream?workspace_id=#{ctx.workspace.id}"
        )
      end)

    res_a = Task.await(t_a, :infinity)
    res_b = Task.await(t_b, :infinity)

    {winner_id, loser_id} =
      cond do
        res_a.body =~ "event: done\n" and res_b.body =~ "daily_budget_exhausted" ->
          {race_a_id, race_b_id}

        res_b.body =~ "event: done\n" and res_a.body =~ "daily_budget_exhausted" ->
          {race_b_id, race_a_id}

        true ->
          flunk(
            "expected 1 done and 1 daily_budget_exhausted, got:\nA=#{inspect(res_a.body)}\nB=#{inspect(res_b.body)}"
          )
      end

    assert winner_id != loser_id

    # The loser's staged intent and encrypted local_writing must remain intact in Redis!
    assert {:ok, %{"root_key" => l_rk, "evidence_rev" => l_rev, "context_token" => l_tok}} =
             CommaWeb.ProactiveLocalDocs.get_intent(
               owner_id,
               ctx.workspace.id,
               loser_id,
               now_day2
             )

    assert {:ok, _read} =
             CommaWeb.ProactiveLocalDocs.pop_writing(
               %{
                 "root_key" => l_rk,
                 "evidence_rev" => l_rev,
                 "context_token" => l_tok
               },
               now_ms: now_day2
             )
  end

  test "R1-B4: proactive_tr_pregate enforces quiet/escalate behavior for local_writing and uses a distinct choice gate contract from Slack",
       ctx do
    # 1. Non-local-writing Slack discussion pre-gate structure
    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "slack",
               "anchor_key" => @root_key,
               "device_id" => "mac-b4-slack",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "idle_pause"
             })

    [slack_pregate] = Fake.calls(:pregate_questions)
    assert slack_pregate["gate"]["type"] == "choice"

    assert MapSet.new(Map.keys(slack_pregate["gate"]["criteria"])) ==
             MapSet.new(["quiet", "escalate"])

    # 2. Local writing: quiet pre-gate (>= 9000 bp) blocks downstream decide & creates no intent/draft
    Fake.put(:decide, %{pregate: {"quiet", 9_500}, r: 9_300, t: 7_000, reopen: 0})
    before_quiet_decide = length(Fake.calls(:decide_questions))
    before_quiet_pregate = length(Fake.calls(:pregate_questions))

    local_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("f4", 16),
      "device_id" => "mac-b4-local",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "selection_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "API Migration Notes",
        "text" => "Compare v1 and v2 pagination tokens for the mobile sync client.",
        "selection_mode" => true,
        "intent_hint" => "comparison"
      }
    }

    assert %{
             status: 200,
             body: %{"ok" => false, "skipped_reason" => "quiet", "proposal" => nil}
           } =
             post(ctx, "/v1/comma/proactive/anchor-trigger", local_req)

    assert length(Fake.calls(:decide_questions)) == before_quiet_decide
    [local_pregate] = Enum.drop(Fake.calls(:pregate_questions), before_quiet_pregate)
    assert local_pregate["gate"]["type"] == "choice"

    assert MapSet.new(Map.keys(local_pregate["gate"]["criteria"])) ==
             MapSet.new(["quiet", "escalate"])

    assert local_pregate["gate"] != slack_pregate["gate"]

    # 3. Local writing: escalate pre-gate proceeds to decide and yields a proposal
    Fake.put(:decide, %{pregate: {"escalate", 6_000}, r: 9_300, t: 7_000, reopen: 0})

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "lane" => "R",
               "proposal" => %{"intent_only" => true, "deliverable_format" => "comparison"}
             }
           } =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               local_req
               | "anchor_key" => "desktop_note:" <> String.duplicate("f5", 16)
             })

    assert length(Fake.calls(:decide_questions)) == before_quiet_decide + 1
  end

  test "R1-B3 stale Redis intent after materialization returns existing rev 1 draft without withdrawing Home tr.draft",
       ctx do
    saved = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    on_exit(fn ->
      if is_nil(saved),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, saved)
    end)

    demo_html = "<!doctype html><html><body><div id=\"stale-ok\">Demo</div></body></html>"

    Fake.put(
      :demo_resp,
      {:ok,
       %{
         "abstain" => false,
         "title" => "Stale Intent Recovery Demo",
         "caption_markdown" => "Prototype for stale Redis intent recovery.",
         "demo_html" => demo_html
       }}
    )

    auth_req = fn method, path, opts ->
      headers = [
        {"authorization", "Bearer " <> ctx.session["token"]},
        {"x-comma-client-capabilities", "proactive-demo"}
      ]

      CommaWeb.TestSupport.RouterClient.request!(
        method,
        path,
        Keyword.merge([headers: headers, retry: false], opts)
      )
    end

    demo_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("e9", 16),
      "device_id" => "mac-stale-demo",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "selection_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Stale Intent Recovery Demo",
        "text" => "Build an interactive prototype calculator for tiered usage seats.",
        "selection_mode" => true,
        "intent_hint" => "prototype"
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "draft_id" => demo_id,
                 "draft_rev" => 0,
                 "intent_only" => true,
                 "artifact_kind" => "demo",
                 "key" => mail_key
               }
             }
           } = auth_req.(:post, "/v1/comma/proactive/anchor-trigger", json: demo_req)

    # Save the staged Redis intent before materializing so we can re-inject it to simulate
    # a failed delete_intent or process crash right after committing rev 1.
    {:ok, saved_intent} =
      CommaWeb.ProactiveLocalDocs.get_intent(ctx.user["id"], ctx.workspace.id, demo_id, @t0)

    # Truly unmaterialized placeholder still rejects expected_draft_rev=1 with 409 on both /preview and /stream
    assert %{status: 409, body: %{"error" => "draft_rev_changed"}} =
             auth_req.(
               :get,
               "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=1",
               []
             )

    assert %{status: 409, body: %{"error" => "draft_rev_changed"}} =
             auth_req.(
               :get,
               "/v1/comma/proactive/drafts/#{demo_id}/stream?workspace_id=#{ctx.workspace.id}&expected_draft_rev=1",
               []
             )

    assert %{
             status: 200,
             body: %{
               "draft_id" => ^demo_id,
               "draft_rev" => 1,
               "intent_only" => false,
               "demo_html" => ^demo_html
             }
           } =
             auth_req.(
               :get,
               "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0",
               []
             )

    assert length(Fake.calls(:demo)) == 1

    # Re-inject stale Redis intent independently before each request (testing rev=1 FIRST, then rev=0)
    # on both /preview and /stream: committed PG/Home draft wins without extra demo calls.
    for rev <- [1, 0] do
      assert :ok =
               CommaWeb.ProactiveLocalDocs.stage_intent(
                 ctx.user["id"],
                 ctx.workspace.id,
                 demo_id,
                 saved_intent
               )

      assert %{
               status: 200,
               body: %{
                 "draft_id" => ^demo_id,
                 "draft_rev" => 1,
                 "intent_only" => false,
                 "demo_html" => ^demo_html
               }
             } =
               auth_req.(
                 :get,
                 "/v1/comma/proactive/drafts/#{demo_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=#{rev}",
                 []
               )

      assert :ok =
               CommaWeb.ProactiveLocalDocs.stage_intent(
                 ctx.user["id"],
                 ctx.workspace.id,
                 demo_id,
                 saved_intent
               )

      assert %{status: 200, body: stream_body} =
               auth_req.(
                 :get,
                 "/v1/comma/proactive/drafts/#{demo_id}/stream?workspace_id=#{ctx.workspace.id}&expected_draft_rev=#{rev}",
                 []
               )

      assert stream_body =~ "event: done\n"
      assert stream_body =~ "\"draft_rev\":1"
    end

    assert length(Fake.calls(:demo)) == 1

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)
    entry = CommaWeb.ProactiveTr.Home.entry(c, mail_key)
    assert get_in(entry, ["tr", "draft", "draft_id"]) == demo_id
    assert get_in(entry, ["tr", "draft", "draft_rev"]) == 1

    # Also verify intent_only: true on tr_withdraw never withdraws an already-committed tr.draft.
    assert {:ok, after_withdraw} =
             CommaWeb.ProactiveTr.Home.mail_tr(c, %{
               "action" => "tr_withdraw",
               "key" => mail_key,
               "intent_epoch" => saved_intent["intent_epoch"],
               "draft_id" => demo_id,
               "intent_only" => true
             })

    assert get_in(after_withdraw, ["tr", "draft", "draft_id"]) == demo_id
    assert get_in(after_withdraw, ["tr", "draft", "draft_rev"]) == 1
  end

  test "R1-B3 stale Redis intent after steer to rev 2 strictly rejects expected_draft_rev=0 (409) and serves expected_draft_rev=2 (200) on /preview and /stream",
       ctx do
    Fake.put(:prd, %{
      "title" => "Steer Rev 2 Spec",
      "abstain" => false,
      "verbatim_facts" => [%{"text" => "Initial spec.", "cites" => ["root#note#1"]}],
      "agreed_scope" => [
        %{"text" => "Keep expected_draft_rev strict.", "cites" => ["root#note#1"]}
      ],
      "deferred" => [],
      "open_questions" => []
    })

    prd_req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("ea", 16),
      "device_id" => "mac-stale-steer",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Steer Rev 2 Spec",
        "text" => "Drafting a local spec that will be steered to revision 2."
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{"draft_id" => prd_id, "draft_rev" => 0, "intent_only" => true}
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", prd_req)

    {:ok, saved_intent} =
      CommaWeb.ProactiveLocalDocs.get_intent(ctx.user["id"], ctx.workspace.id, prd_id, @t0)

    # Materialize rev 1 via /preview
    assert %{status: 200, body: %{"draft_id" => ^prd_id, "draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{prd_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0"
             )

    # Steer rev 1 -> rev 2
    Fake.put(:prd, %{
      "title" => "Steer Rev 2 Spec (Updated)",
      "markdown" => "# Steer Rev 2 Spec (Updated)\n\n- Updated body.\n"
    })

    assert %{status: 200, body: %{"draft_id" => ^prd_id, "draft_rev" => 2}} =
             post(ctx, "/v1/comma/proactive/drafts/#{prd_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "Make it concise."
             })

    # Re-inject stale Redis intent before each request:
    # expected_draft_rev=0 MUST return 409 draft_rev_changed (never leak rev 2) on both /preview and /stream
    for path <- [
          "/v1/comma/proactive/drafts/#{prd_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0",
          "/v1/comma/proactive/drafts/#{prd_id}/stream?workspace_id=#{ctx.workspace.id}&expected_draft_rev=0"
        ] do
      assert :ok =
               CommaWeb.ProactiveLocalDocs.stage_intent(
                 ctx.user["id"],
                 ctx.workspace.id,
                 prd_id,
                 saved_intent
               )

      assert %{status: 409, body: %{"error" => "draft_rev_changed"}} = get(ctx, path)
    end

    # expected_draft_rev=2 MUST return 200 with draft_rev 2 on both /preview and /stream
    assert :ok =
             CommaWeb.ProactiveLocalDocs.stage_intent(
               ctx.user["id"],
               ctx.workspace.id,
               prd_id,
               saved_intent
             )

    assert %{status: 200, body: %{"draft_id" => ^prd_id, "draft_rev" => 2}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{prd_id}/preview?workspace_id=#{ctx.workspace.id}&expected_draft_rev=2"
             )

    assert :ok =
             CommaWeb.ProactiveLocalDocs.stage_intent(
               ctx.user["id"],
               ctx.workspace.id,
               prd_id,
               saved_intent
             )

    assert %{status: 200, body: rev2_stream} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{prd_id}/stream?workspace_id=#{ctx.workspace.id}&expected_draft_rev=2"
             )

    assert rev2_stream =~ "event: done\n"
    assert rev2_stream =~ "\"draft_rev\":2"
  end

  test "R2-E1: stale withdrawn/overwritten Redis intent under same epoch cannot materialize or pollute Home",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("e1", 16),
      "device_id" => "mac-e1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "E1 Stale Intent Spec",
        "text" => "Drafting initial release plan for Lin at lin@example.com."
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "key" => mail_key,
                 "intent_epoch" => ep,
                 "draft_id" => d1_id,
                 "draft_rev" => 0
               }
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    # Withdraw D1 from Home (intent_only: true) while artificially keeping Redis intent + writing intact
    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    assert {:ok, _} =
             CommaWeb.ProactiveTr.Home.mail_tr(c, %{
               "action" => "tr_withdraw",
               "key" => mail_key,
               "intent_epoch" => ep,
               "draft_id" => d1_id,
               "intent_only" => true
             })

    llm_before = length(Fake.calls(:llm))

    assert %{status: 404, body: %{"error" => "draft_unavailable"}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{d1_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert length(Fake.calls(:llm)) == llm_before

    # Stale Redis intent was cleaned up and Home has no draft
    assert :not_found =
             CommaWeb.ProactiveLocalDocs.get_intent(
               ctx.user["id"],
               ctx.workspace.id,
               d1_id,
               @t0
             )

    entry = CommaWeb.ProactiveTr.Home.entry(c, mail_key)
    assert get_in(entry, ["tr", "draft"]) == nil
  end

  test "R2-E2: muting site after staging intent blocks /preview and /stream with 409 scope_muted (retryable: false) and cleans up",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    for {path_kind, hex} <- [{:preview, "e2"}, {:stream, "e3"}] do
      req = %{
        "workspace_id" => ctx.workspace.id,
        "anchor_type" => "desktop_note",
        "anchor_key" => "desktop_note:" <> String.duplicate(hex, 16),
        "device_id" => "mac-e2",
        "auth_epoch" => 1,
        "client_ts" => @t0,
        "breakpoint_kind" => "idle_pause",
        "on_demand_draft" => true,
        "local_writing" => %{
          "app_name" => "Browser",
          "title" => "Mute Test #{path_kind}",
          "text" => "Writing a spec on example-muted.test for #{path_kind}.",
          "page_origin" => "https://muted-#{path_kind}.example.com"
        }
      }

      assert %{
               status: 200,
               body: %{
                 "ok" => true,
                 "proposal" => %{
                   "key" => mail_key,
                   "draft_id" => draft_id,
                   "draft_rev" => 0
                 }
               }
             } = post(ctx, "/v1/comma/proactive/anchor-trigger", req)

      assert %{status: 200, body: %{"ok" => true}} =
               post(ctx, "/v1/comma/proactive/scopes/mute", %{
                 "workspace_id" => ctx.workspace.id,
                 "scope_key" => "site_host:muted-#{path_kind}.example.com",
                 "mode" => "muted"
               })

      llm_before = length(Fake.calls(:llm))

      url =
        "/v1/comma/proactive/drafts/#{draft_id}/#{path_kind}?workspace_id=#{ctx.workspace.id}"

      assert %{status: 409, body: %{"error" => "scope_muted", "retryable" => false}} =
               get(ctx, url)

      assert length(Fake.calls(:llm)) == llm_before

      assert :not_found =
               CommaWeb.ProactiveLocalDocs.get_intent(
                 ctx.user["id"],
                 ctx.workspace.id,
                 draft_id,
                 @t0
               )

      {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)
      entry = CommaWeb.ProactiveTr.Home.entry(c, mail_key)
      assert get_in(entry, ["tr", "intent"]) == nil
    end
  end

  test "R2-E3: steer blocks substring URL/citation bypass, NUL/invalid UTF-8, dangerous links, and concurrent double-LLM billing",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Provenance Spec",
      "agreed_scope" => [
        %{
          "text" =>
            "Review https://evil.com.trusted.org/spec, https://en.wikipedia.org/wiki/Foo_(bar), root#10, and [root#sec#2] for Lin (lin@example.com).",
          "cites" => ["root#note#1"]
        }
      ],
      "open_questions" => []
    })

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("e4", 16),
      "device_id" => "mac-e3",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Provenance Spec",
        "text" =>
          "See https://evil.com.trusted.org/spec, https://en.wikipedia.org/wiki/Foo_(bar), root#10, and root#sec#2 for details."
      }
    }

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => draft_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    assert %{status: 200, body: %{"draft_id" => ^draft_id, "draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    # 1. Substring URL bypass: https://evil.com is a prefix of https://evil.com.trusted.org/spec
    Fake.put(:prd, %{
      "title" => "Provenance Spec",
      "markdown" => "# Provenance Spec\n\nVisit https://evil.com now.\n"
    })

    assert %{status: 422, body: %{"error" => "invalid_draft"}} =
             post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "shorten"
             })

    # 2. Substring citation bypass: root#1 is a prefix of root#10
    Fake.put(:prd, %{
      "title" => "Provenance Spec",
      "markdown" => "# Provenance Spec\n\nSee [root#1] for confirmation.\n"
    })

    assert %{status: 422, body: %{"error" => "invalid_draft"}} =
             post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "cite"
             })

    # 3. NUL byte, invalid UTF-8, dangerous markdown link schemes, autolinks, and multi-segment citation mismatch
    for bad <- [
          %{"title" => "Ok", "markdown" => "Body with \0 nul"},
          %{"title" => "Bad\0Title", "markdown" => "# Ok\n\nClean body."},
          %{"title" => "Ok", "markdown" => "Bad UTF-8 " <> <<0xFF, 0xFE>>},
          %{"title" => <<0xFF, 0xFE>>, "markdown" => "# Ok\n\nClean body."},
          %{"title" => "Ok", "markdown" => "Click [here](JavaScript:alert(1))"},
          %{"title" => "Ok", "markdown" => "Click [here](  data:text/html,<script>1</script>)"},
          %{"title" => "Ok", "markdown" => "Click [here](file:///etc/passwd)"},
          %{"title" => "Ok", "markdown" => "Click [here](vbscript:msgbox(1))"},
          %{"title" => "Ok", "markdown" => "Auto <javascript:alert(1)> link"},
          %{"title" => "Ok", "markdown" => "Fabricated multi-segment cite (`root#note#2`)."}
        ] do
      Fake.put(:prd, bad)

      assert %{status: 422, body: %{"error" => "invalid_draft"}} =
               post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
                 "workspace_id" => ctx.workspace.id,
                 "draft_rev" => 1,
                 "instruction" => "polish"
               })
    end

    # P2-10 / P2-3: Fenced/inline code mentioning javascript: is NOT rejected as a dangerous link,
    # and balanced-paren URLs + exact multi-segment citations from source are accepted.
    Fake.put(:prd, %{
      "title" => "Code Example Safe",
      "markdown" =>
        "# Safe\n\nSee https://evil.com.trusted.org/spec and [wiki](https://en.wikipedia.org/wiki/Foo_(bar)) ([root#sec#2]).\n\nUse `javascript:void(0)` only in docs.\n\n```js\nconst u = 'javascript:alert(1)';\n```\n"
    })

    assert %{status: 200, body: %{"draft_rev" => 2}} =
             post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "add code snippet"
             })

    # 4. Concurrent dual steer on same draft_rev -> single LLM call, loser gets 409 draft_rev_changed
    Fake.put(:prd, %{
      "title" => "Provenance Spec (Steered)",
      "markdown" => "# Provenance Spec (Steered)\n\nSee https://evil.com.trusted.org/spec.\n"
    })

    test_pid = self()

    Fake.put(:during_llm, fn ->
      send(test_pid, {:steer_llm_entered, self()})

      receive do
        :release_steer_llm -> :ok
      end
    end)

    llm_before = length(Fake.calls(:llm))

    t1 =
      Task.async(fn ->
        post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
          "workspace_id" => ctx.workspace.id,
          "draft_rev" => 2,
          "instruction" => "concise 1"
        })
      end)

    llm_pid =
      receive do
        {:steer_llm_entered, pid} -> pid
      end

    res2 =
      post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
        "workspace_id" => ctx.workspace.id,
        "draft_rev" => 2,
        "instruction" => "concise 2"
      })

    assert %{status: 409, body: %{"error" => "draft_rev_changed"}} = res2

    send(llm_pid, :release_steer_llm)
    res1 = Task.await(t1, :infinity)
    Fake.put(:during_llm, nil)

    assert %{status: 200, body: %{"draft_rev" => 3}} = res1
    assert length(Fake.calls(:llm)) == llm_before + 1
  end

  test "R2-E4: tenant-isolated intent_done_topic and follower rejects mismatched rev or capability",
       ctx do
    prev_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    on_exit(fn ->
      if is_nil(prev_demo),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, prev_demo)
    end)

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    demo_html = "<!doctype html><html><body><h1>Interactive</h1></body></html>"

    Fake.put(:demo, %{
      "abstain" => false,
      "title" => "Interactive Demo",
      "caption_markdown" => "A demo caption.",
      "demo_html" => demo_html
    })

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("e5", 16),
      "device_id" => "mac-e4",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Demo Spec",
        "text" => "Build an interactive prototype for the checkout flow.",
        "intent_hint" => "prototype"
      }
    }

    auth_post = fn path, body, caps ->
      headers = [
        {"authorization", "Bearer " <> ctx.session["token"]},
        {"x-comma-client", "desktop"},
        {"x-comma-client-capabilities", Enum.join(caps, ",")}
      ]

      CommaWeb.TestSupport.RouterClient.request!(:post, path,
        json: body,
        headers: headers,
        retry: false
      )
    end

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => demo_id}}} =
             auth_post.("/v1/comma/proactive/anchor-trigger", req, ["proactive-demo"])

    # Tenant-isolated topic includes owner_id and workspace_id
    topic =
      CommaWeb.ProactiveTr.Drafts.intent_done_topic(ctx.user["id"], ctx.workspace.id, demo_id)

    assert String.contains?(topic, ctx.user["id"])
    assert String.contains?(topic, ctx.workspace.id)
    assert String.contains?(topic, demo_id)

    # Leader holds flight; follower waiting on flight with mismatched expected_draft_rev or missing capability gets 409
    {:ok, c, ports} =
      CommaWeb.ProactiveTr.Drafts.context(ctx.user, ctx.session, ctx.workspace.id)

    {:ok, token} =
      CommaWeb.ProactiveLocalDocs.acquire_intent_flight(demo_id, c.owner_id, c.workspace_id)

    follower_ctx = %{
      user: ctx.user,
      session: ctx.session,
      c: c,
      ports: ports,
      id: demo_id,
      workspace_id: c.workspace_id,
      expected: 0,
      opts: [supports_demo?: false]
    }

    follower_task =
      Task.async(fn -> CommaWeb.ProactiveTr.Drafts.materialize_intent(follower_ctx) end)

    wait_for_sub = fn
      _wait_fn, 0 ->
        flunk("timed out waiting for PubSub subscriber on #{topic}")

      wait_fn, left ->
        case Registry.lookup(SalixWeb.PubSub, topic) do
          [_ | _] ->
            :ok

          [] ->
            :erlang.yield()
            wait_fn.(wait_fn, left - 1)
        end
    end

    wait_for_sub.(wait_for_sub, 500_000)

    Phoenix.PubSub.broadcast(
      SalixWeb.PubSub,
      topic,
      {:intent_done, demo_id, {:ok, %{draft_id: demo_id, draft_rev: 1, artifact_kind: "demo"}}}
    )

    assert {:error, :unsupported_artifact_kind} = Task.await(follower_task, :infinity)

    # Follower expecting rev 2 when leader broadcasts rev 1 gets :draft_rev_changed
    follower_rev_task =
      Task.async(fn ->
        CommaWeb.ProactiveTr.Drafts.materialize_intent(%{
          follower_ctx
          | expected: 2,
            opts: [supports_demo?: true]
        })
      end)

    wait_for_sub.(wait_for_sub, 500_000)

    Phoenix.PubSub.broadcast(
      SalixWeb.PubSub,
      topic,
      {:intent_done, demo_id, {:ok, %{draft_id: demo_id, draft_rev: 1, artifact_kind: "demo"}}}
    )

    assert {:error, :draft_rev_changed} = Task.await(follower_rev_task, :infinity)

    CommaWeb.ProactiveLocalDocs.release_intent_flight(demo_id, c.owner_id, c.workspace_id, token)
  end

  test "R2-E8: queue_draft cleans up Redis on enqueue failure and skips enqueue if stage_writing fails",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    # Make enqueue fail and capture the job args so we can verify Redis cleanup
    test_pid = self()
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :enqueue, fn job ->
        send(test_pid, {:failed_job_args, job.changes.args})
        {:error, :oban_down}
      end)
    )

    on_exit(fn -> SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports) end)

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("e8", 16),
      "device_id" => "mac-e8",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => false,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Enqueue Failure Cleanup",
        "text" => "Writing notes that should not leak in Redis if Oban insert fails."
      }
    }

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "abstain"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    assert_received {:failed_job_args, failed_args}
    assert is_binary(failed_args["context_token"])
    # Redis entry must already be deleted!
    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(failed_args, now_ms: @t0)

    # Restore enqueue port and verify stage_writing failure (missing context_token) aborts enqueue
    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)
    enqueues_before_no_redis = length(Fake.calls(:enqueue))
    prev_redis = SystemsRuntime.get_env(:comma_web, :proactive_local_docs_redis, :__unset__)
    SystemsRuntime.put_env(:comma_web, :proactive_local_docs_redis, nil)

    try do
      req_no_redis = %{
        req
        | "anchor_key" => "desktop_note:" <> String.duplicate("e8", 15) <> "aa"
      }

      assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "abstain"}} =
               post(ctx, "/v1/comma/proactive/anchor-trigger", req_no_redis)

      assert length(Fake.calls(:enqueue)) == enqueues_before_no_redis
    after
      if prev_redis == :__unset__,
        do: SystemsRuntime.delete_env(:comma_web, :proactive_local_docs_redis),
        else: SystemsRuntime.put_env(:comma_web, :proactive_local_docs_redis, prev_redis)
    end

    req_skip = %{
      req
      | "anchor_key" => "desktop_note:" <> String.duplicate("e8", 15) <> "ff",
        "on_demand_draft" => true
    }

    assert %{
             status: 200,
             body: %{"ok" => true, "proposal" => %{"key" => mk_skip, "draft_id" => d_skip}}
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req_skip)

    # Pre-insert a conflicting PG row so write_draft (expected_rev: nil) returns {:error, :draft_rev_changed}
    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    {:ok, intent_skip} =
      CommaWeb.ProactiveLocalDocs.get_intent(ctx.user["id"], ctx.workspace.id, d_skip, @t0)

    assert {:ok, _} =
             Comma.ProactiveDrafts.put(
               %{
                 profile_id: ctx.profile.id,
                 owner_user_id: c.owner_id,
                 workspace_id: c.workspace_id,
                 root_key: intent_skip["root_key"],
                 mail_key: mk_skip,
                 intent_epoch: intent_skip["intent_epoch"],
                 draft_id: d_skip,
                 artifact_kind: "prd",
                 title: "Existing",
                 body_markdown: "# Existing\n",
                 contributing_sources: [
                   %{
                     "source_id" => "desktop_note",
                     "toolkit" => "desktop_note",
                     "account_subject" => "desktop_note::" <> c.owner_id,
                     "anchor_key" => req_skip["anchor_key"],
                     "label" => "Notes",
                     "url" => "",
                     "read_status" => "verified"
                   }
                 ],
                 evidence_rev: "other_rev"
               },
               DateTime.from_unix!(@t0 * 1000, :microsecond),
               fn _ -> :ok end
             )

    Fake.put(:prd, %{
      "title" => "Skipped Draft",
      "agreed_scope" => [%{"text" => "Scope.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    assert %{status: 409, body: %{"error" => "draft_rev_changed"}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{d_skip}/preview?workspace_id=#{ctx.workspace.id}"
             )

    # Home tr.intent must have been withdrawn on {:error, :draft_rev_changed}
    view_after = CommaWeb.ProactiveTr.Home.entry(c, mk_skip)
    assert get_in(view_after, ["tr", "intent"]) == nil
  end

  test "R2-E9: draft_kind filters demo/image by client capabilities for fresh and cached evals",
       ctx do
    prev_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    on_exit(fn ->
      if is_nil(prev_demo),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, prev_demo)
    end)

    auth_post = fn path, body, caps ->
      headers = [
        {"authorization", "Bearer " <> ctx.session["token"]},
        {"x-comma-client", "desktop"},
        {"x-comma-client-capabilities", Enum.join(caps, ",")}
      ]

      CommaWeb.TestSupport.RouterClient.request!(:post, path,
        json: body,
        headers: headers,
        retry: false
      )
    end

    # Fresh eval: demo highest (9100) + r_bp meets bar (7500), client only supports proactive-image -> must fall back to "prd"
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 7_500,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    req1 = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("e9", 16),
      "device_id" => "mac-e9",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Demo Fallback PRD",
        "text" => "Compare two architectures and outline a plan for Q3."
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{"artifact_kind" => "prd", "intent_only" => true}
             }
           } = auth_post.("/v1/comma/proactive/anchor-trigger", req1, ["proactive-image"])

    # Fresh eval: demo highest (9100) + r_bp below bar (6000), client only supports proactive-image -> abstain
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 6_000,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    req2 = %{req1 | "anchor_key" => "desktop_note:" <> String.duplicate("ea", 15) <> "99"}

    assert %{status: 200, body: %{"ok" => false, "proposal" => nil}} =
             auth_post.("/v1/comma/proactive/anchor-trigger", req2, ["proactive-image"])

    # Cached eval with kind "demo" + r_bp >= 7200: client without proactive-demo gets "prd"
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 7_600,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    req3 = %{req1 | "anchor_key" => "desktop_note:" <> String.duplicate("eb", 15) <> "99"}

    # First stage with demo-capable client so cached_eval has kind "demo", then withdraw intent
    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "key" => mk3,
                 "intent_epoch" => ep3,
                 "draft_id" => d3,
                 "artifact_kind" => "demo"
               }
             }
           } = auth_post.("/v1/comma/proactive/anchor-trigger", req3, ["proactive-demo"])

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    assert {:ok, _} =
             CommaWeb.ProactiveTr.Home.mail_tr(c, %{
               "action" => "tr_withdraw",
               "key" => mk3,
               "intent_epoch" => ep3,
               "draft_id" => d3,
               "intent_only" => true
             })

    # Now image-only client hits cached_eval("demo") -> must fall back to "prd"
    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{"artifact_kind" => "prd", "intent_only" => true}
             }
           } = auth_post.("/v1/comma/proactive/anchor-trigger", req3, ["proactive-image"])

    # Cached eval with kind "image" + r_bp >= 7200: client without proactive-image gets "prd"
    prev_img = SystemsRuntime.get_env(:comma_core, :proactive_image_enabled)
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :media_resolver, fn _rid ->
        {:ok,
         %{
           "image_config" => %{
             "provider" => "openai",
             "credential_scope" => "platform",
             "model" => "gpt-image-1",
             "provider_config" => %{"base_url" => "https://img.example", "api_key" => "sk-x"}
           }
         }}
      end)
    )

    try do
      Fake.put(:decide, %{
        pregate: {"escalate", 6_000},
        r: 7_600,
        t: 5_000,
        image: 9_200,
        demo: 0,
        reopen: 0
      })

      req4 = %{req1 | "anchor_key" => "desktop_note:" <> String.duplicate("ec", 15) <> "99"}

      assert %{
               status: 200,
               body: %{
                 "ok" => true,
                 "proposal" => %{
                   "key" => mk4,
                   "intent_epoch" => ep4,
                   "draft_id" => d4,
                   "artifact_kind" => "image"
                 }
               }
             } = auth_post.("/v1/comma/proactive/anchor-trigger", req4, ["proactive-image"])

      assert {:ok, _} =
               CommaWeb.ProactiveTr.Home.mail_tr(c, %{
                 "action" => "tr_withdraw",
                 "key" => mk4,
                 "intent_epoch" => ep4,
                 "draft_id" => d4,
                 "intent_only" => true
               })

      assert %{
               status: 200,
               body: %{
                 "ok" => true,
                 "proposal" => %{"artifact_kind" => "prd", "intent_only" => true}
               }
             } = auth_post.("/v1/comma/proactive/anchor-trigger", req4, ["proactive-demo"])
    after
      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)

      if is_nil(prev_img),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_image_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, prev_img)
    end
  end

  test "R2-E11 & R2-E12: dismiss without draft_id and intent overwrite both clean up old Redis keys",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    # R2-E11: dismiss without draft_id cleans up Redis intent + writing
    req1 = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("11", 16),
      "device_id" => "mac-e11",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Dismiss Without Draft ID",
        "text" => "Drafting confidential note that must be erased on dismiss."
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{"key" => mk1, "intent_epoch" => ep1, "draft_id" => d1}
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req1)

    {:ok, intent1} =
      CommaWeb.ProactiveLocalDocs.get_intent(ctx.user["id"], ctx.workspace.id, d1, @t0)

    assert %{status: 200, body: %{"ok" => true}} =
             post(ctx, "/v1/comma/proactive/proposals/#{URI.encode(mk1)}/dismiss", %{
               "workspace_id" => ctx.workspace.id,
               "intent_epoch" => ep1
             })

    assert :not_found =
             CommaWeb.ProactiveLocalDocs.get_intent(ctx.user["id"], ctx.workspace.id, d1, @t0)

    assert :error =
             CommaWeb.ProactiveLocalDocs.pop_writing(
               %{
                 "root_key" => intent1["root_key"],
                 "evidence_rev" => intent1["evidence_rev"],
                 "context_token" => intent1["context_token"]
               },
               now_ms: @t0
             )

    # R2-E12: overwriting expired intent D_old with new intent D_new deletes D_old Redis keys
    req2 = %{req1 | "anchor_key" => "desktop_note:" <> String.duplicate("12", 16)}

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => d_old}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req2)

    {:ok, old_meta} =
      CommaWeb.ProactiveLocalDocs.get_intent(ctx.user["id"], ctx.workspace.id, d_old, @t0)

    # Advance past 15m TTL and edit text so a new intent D_new overwrites D_old
    Fake.update(:now, &(&1 + 900_001))

    req2_new =
      put_in(
        req2,
        ["local_writing", "text"],
        "Updated note text after 15 minutes for new intent."
      )

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => d_new}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req2_new)

    assert d_new != d_old

    # D_old Redis intent and writing keys must be gone (not just expired)
    assert :not_found =
             CommaWeb.ProactiveLocalDocs.get_intent(ctx.user["id"], ctx.workspace.id, d_old, @t0)

    assert :error =
             CommaWeb.ProactiveLocalDocs.pop_writing(
               %{
                 "root_key" => old_meta["root_key"],
                 "evidence_rev" => old_meta["evidence_rev"],
                 "context_token" => old_meta["context_token"]
               },
               now_ms: @t0
             )
  end

  test "R2-E14 / P1-7 / P2-12: remote & <=60s local snooze succeed on retry, >60s local cleans Redis, Oban conflict cleans token, pre-LLM error releases reservation",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    # 1. Local writing with quota exhausted > 60s -> deletes Redis writing and returns :ok (no 24h dead snooze)
    now_dt = DateTime.from_unix!(@t0 * 1000, :microsecond)

    for i <- 1..5 do
      assert :ok =
               Comma.ProactiveTrUsage.admit(
                 ctx.user["id"],
                 ctx.workspace.id,
                 :draft,
                 "rk1:used_#{i}",
                 DateTime.add(now_dt, i * 10, :second)
               )
    end

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("14", 16),
      "device_id" => "mac-e14",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => false,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Quota Exhausted Note",
        "text" => "This note expires in 60s so >60s wait must clean Redis and return ok."
      }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    [job_long] = Fake.calls(:enqueue)
    assert :ok = CommaWeb.ProactiveTr.draft(job_long.args)
    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(job_long.args, now_ms: @t0)

    # 2. Local writing when earliest quota expires within 60s -> snoozes <= 60s, keeps Redis, succeeds on retry!
    t_near = @t0 + 86_400_000 - 20_000
    Fake.put(:now, t_near)

    req_short = %{
      req
      | "anchor_key" => "desktop_note:" <> String.duplicate("14", 15) <> "aa",
        "client_ts" => t_near
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_short)

    job_short = List.last(Fake.calls(:enqueue))
    assert {:snooze, secs} = CommaWeb.ProactiveTr.draft(job_short.args)
    assert secs in 1..60

    Fake.put(:now, t_near + 35_000)

    Fake.put(:prd, %{
      "title" => "Recovered Local Draft",
      "agreed_scope" => [%{"text" => "Recovered after snooze.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    assert {:ok, %{draft_rev: 1}} = CommaWeb.ProactiveTr.draft(job_short.args)

    # 3. Remote anchor (Slack) with quota exhausted > 60s -> snoozes by oldest draft expiry and succeeds after clock advance
    t_remote = t_near + 86_500_000
    Fake.put(:now, t_remote)
    t_remote_dt = DateTime.from_unix!(t_remote * 1000, :microsecond)

    for i <- 1..5 do
      assert :ok =
               Comma.ProactiveTrUsage.admit(
                 ctx.user["id"],
                 ctx.workspace.id,
                 :draft,
                 "rk1:remote_used_#{i}",
                 DateTime.add(t_remote_dt, i * 10, :second)
               )
    end

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "slack",
               "anchor_key" => @root_key,
               "device_id" => "mac-e14-r",
               "auth_epoch" => 1,
               "client_ts" => t_remote,
               "breakpoint_kind" => "idle_pause",
               "on_demand_draft" => false
             })

    job_remote = List.last(Fake.calls(:enqueue))
    assert {:snooze, remote_secs} = CommaWeb.ProactiveTr.draft(job_remote.args)
    assert remote_secs > 80_000

    Fake.put(:now, t_remote + 86_420_000)

    Fake.put(:prd, %{
      "title" => "Remote Recovered Draft",
      "agreed_scope" => [
        %{"text" => "Remote draft after snooze.", "cites" => ["root#1796900000.000100"]}
      ],
      "open_questions" => []
    })

    assert {:ok, %{draft_rev: 1}} = CommaWeb.ProactiveTr.draft(job_remote.args)

    # 4. Oban unique conflict? == true immediately deletes newly staged Redis token
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    test_pid = self()

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :enqueue, fn job ->
        send(test_pid, {:conflict_job_args, job.changes.args})
        {:ok, %Oban.Job{conflict?: true}}
      end)
    )

    on_exit(fn -> SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports) end)

    t_conf = t_remote + 86_500_000
    Fake.put(:now, t_conf)

    req_conf = %{
      req
      | "anchor_key" => "desktop_note:" <> String.duplicate("14", 15) <> "cc",
        "client_ts" => t_conf
    }

    assert %{status: 200, body: %{"ok" => true}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_conf)

    assert_received {:conflict_job_args, conf_args}
    assert is_binary(conf_args["context_token"])
    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(conf_args, now_ms: t_conf)

    # 5. P2-12: Pre-LLM failure releases draft budget reservation (fill 4/5 slots, fail with bad token, 5th real draft still succeeds!)
    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)
    t_exc = t_remote + 172_900_000
    Fake.put(:now, t_exc)
    t_exc_dt = DateTime.from_unix!(t_exc * 1000, :microsecond)

    for i <- 1..4 do
      assert :ok =
               Comma.ProactiveTrUsage.admit(
                 ctx.user["id"],
                 ctx.workspace.id,
                 :draft,
                 "rk1:prellm_used_#{i}",
                 DateTime.add(t_exc_dt, i * 5, :second)
               )
    end

    req_exc = %{
      req
      | "anchor_key" => "desktop_note:" <> String.duplicate("14", 15) <> "dd",
        "client_ts" => t_exc
    }

    assert %{status: 200, body: %{"ok" => true}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_exc)

    job_exc = List.last(Fake.calls(:enqueue))

    count_before =
      Comma.Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^ctx.user["id"] and u.kind == "draft"
        ),
        :count
      )

    # Tamper token so take_writing returns :error -> pre-LLM exit must release reservation
    assert :ok = CommaWeb.ProactiveTr.draft(%{job_exc.args | "context_token" => "bad-token"})

    count_after =
      Comma.Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^ctx.user["id"] and u.kind == "draft"
        ),
        :count
      )

    assert count_after == count_before

    # The 5th real draft MUST still succeed using the released slot!
    Fake.put(:prd, %{
      "title" => "Fifth Real Draft",
      "agreed_scope" => [%{"text" => "Used the released slot.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    assert {:ok, %{draft_rev: 1}} = CommaWeb.ProactiveTr.draft(job_exc.args)

    # 6. P2-1: Snooze deadline compares against real local_writing_expires_at_ms (20s queue delay + 45s wait >= 60s expiry -> cleans Redis and returns :ok)
    t_p21 = t_exc + 172_900_000
    Fake.put(:now, t_p21)
    t_p21_dt = DateTime.from_unix!(t_p21 * 1000, :microsecond)

    # Fill 5/5 slots where earliest expires at t_p21 + 65s
    for i <- 0..4 do
      assert :ok =
               Comma.ProactiveTrUsage.admit(
                 ctx.user["id"],
                 ctx.workspace.id,
                 :draft,
                 "rk1:p21_used_#{i}",
                 DateTime.add(t_p21_dt, -86_400 + 65 + i * 10, :second)
               )
    end

    req_p21 = %{
      req
      | "anchor_key" => "desktop_note:" <> String.duplicate("14", 15) <> "ee",
        "client_ts" => t_p21
    }

    assert %{status: 200, body: %{"ok" => true}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_p21)

    job_p21 = List.last(Fake.calls(:enqueue))
    assert job_p21.args["local_writing_expires_at_ms"] == t_p21 + 60_000

    # Advance 20s in queue -> remaining wait is 45s, now + 45s = t_p21 + 65s >= t_p21 + 60s -> must clean Redis and return :ok!
    Fake.put(:now, t_p21 + 20_000)
    assert :ok = CommaWeb.ProactiveTr.draft(job_p21.args)
    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(job_p21.args, now_ms: t_p21 + 20_000)
  end

  test "R2-E15: 60-Chinese-char (180-byte) title is safely clipped to <= 160 valid UTF-8 bytes across PRD/Intent/Steer/T-proposal",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    cjk60 = String.duplicate("策", 60)
    assert byte_size(cjk60) == 180

    Fake.put(:prd, %{
      "title" => cjk60,
      "agreed_scope" => [%{"text" => "Scope item.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("15", 16),
      "device_id" => "mac-e15",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => String.duplicate("标", 50),
        "text" => "Drafting a long CJK titled spec for compatibility."
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{"draft_id" => draft_id, "title" => intent_title}
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    assert byte_size(intent_title) <= 160
    assert String.valid?(intent_title)

    assert %{status: 200, body: %{"title" => prd_title}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert byte_size(prd_title) <= 160
    assert String.valid?(prd_title)

    # Steer with 60-Chinese-char title also clips cleanly to <= 160 valid UTF-8 bytes
    Fake.put(:prd, %{
      "title" => cjk60,
      "markdown" => "# Steered\n\n- Updated.\n"
    })

    assert %{status: 200, body: %{"title" => steered_title, "draft_rev" => 2}} =
             post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "rename"
             })

    assert byte_size(steered_title) <= 160
    assert String.valid?(steered_title)

    # T-proposal with 60-Chinese-char Slack thread title clips to <= 160 valid UTF-8 bytes
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 4_000,
      t: 8_800,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:thread, Map.put(thread(), "title", cjk60))

    assert %{
             status: 200,
             body: %{"ok" => true, "lane" => "T", "proposal" => %{"title" => t_title}}
           } =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "slack",
               "anchor_key" => @root_key,
               "device_id" => "mac-e15-t",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "idle_pause"
             })

    assert byte_size(t_title) <= 160
    assert String.valid?(t_title)
  end

  test "P1-6: true concurrent steer barrier holds NX flight lock so second request gets 409 with 0 extra LLM calls",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("66", 16),
      "device_id" => "mac-p16",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Steer Lock Doc",
        "text" => "Content for verifying true concurrent steer NX lock."
      }
    }

    Fake.put(:prd, %{
      "title" => "Steer Lock Doc",
      "agreed_scope" => [%{"text" => "Initial scope.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => draft_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    assert %{status: 200, body: %{"draft_id" => ^draft_id, "draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{draft_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    Fake.put(:prd, %{"title" => "Steered v2", "markdown" => "# Steered v2\n\nUpdated.\n"})
    test_pid = self()

    Fake.put(:during_llm, fn ->
      send(test_pid, {:steer_barrier_entered, self()})

      receive do
        :release_steer_barrier -> :ok
      end
    end)

    llm_before = length(Fake.calls(:llm))

    t1 =
      Task.async(fn ->
        post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
          "workspace_id" => ctx.workspace.id,
          "draft_rev" => 1,
          "instruction" => "first concurrent steer"
        })
      end)

    steer_pid =
      receive do
        {:steer_barrier_entered, pid} -> pid
      end

    # Request 2 fires while Request 1 holds the NX lock inside ports.llm -> immediate 409, 0 extra LLM calls
    assert %{status: 409, body: %{"error" => "draft_rev_changed"}} =
             post(ctx, "/v1/comma/proactive/drafts/#{draft_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "second concurrent steer"
             })

    send(steer_pid, :release_steer_barrier)
    res1 = Task.await(t1, :infinity)
    Fake.put(:during_llm, nil)

    assert res1.status == 200
    assert res1.body["draft_rev"] == 2
    assert length(Fake.calls(:llm)) == llm_before + 1
  end

  test "R2-R2 P1-1: bidirectional cross-client Oban dedup never drops background draft when demo/non-demo clients race",
       ctx do
    prev_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)

      if is_nil(prev_demo),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, prev_demo)
    end)

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 7_800,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Cross-Client PRD",
      "agreed_scope" => [%{"text" => "Plan.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    auth_post = fn path, body, caps ->
      headers = [
        {"authorization", "Bearer " <> ctx.session["token"]},
        {"x-comma-client", "desktop"},
        {"x-comma-client-capabilities", Enum.join(caps, ",")}
      ]

      CommaWeb.TestSupport.RouterClient.request!(:post, path,
        json: body,
        headers: headers,
        retry: false
      )
    end

    {:ok, seen_agent} = Agent.start_link(fn -> %{} end)
    test_pid = self()

    dedup_enqueue = fn job ->
      if job.changes.worker == "CommaWeb.ProactiveDraftWorker" do
        args = job.changes.args
        key = {args["root_key"], args["evidence_rev"]}

        conflict? =
          Agent.get_and_update(seen_agent, fn map ->
            if Map.has_key?(map, key), do: {true, map}, else: {false, Map.put(map, key, args)}
          end)

        send(test_pid, {:dedup_enqueue, conflict?, args})
        {:ok, %{conflict?: conflict?}}
      else
        {:ok, %{conflict?: false}}
      end
    end

    demo_port = fn _input, _opts ->
      {:ok,
       %{
         "abstain" => false,
         "title" => "Cross-Client Demo",
         "caption_markdown" => "Summary.",
         "demo_html" => "<!DOCTYPE html><html><body><p>Interactive demo</p></body></html>"
       }}
    end

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      prev_ports |> Map.put(:enqueue, dedup_enqueue) |> Map.put(:demo, demo_port)
    )

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    # Order 1: Demo-capable client A triggers first, non-demo client B triggers second (same evidence_rev).
    req1 = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("a1", 16),
      "device_id" => "mac-a1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => false,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Order 1 Demo First",
        "text" => "Build an interactive prototype for the scheduling widget."
      }
    }

    assert %{status: 200} =
             auth_post.("/v1/comma/proactive/anchor-trigger", req1, ["proactive-demo"])

    assert_received {:dedup_enqueue, false, job_a1}
    assert job_a1["artifact_kind"] == "demo"

    assert %{status: 200} = auth_post.("/v1/comma/proactive/anchor-trigger", req1, [])
    assert_received {:dedup_enqueue, true, job_b1}
    assert job_b1["artifact_kind"] == "prd"
    # Conflict loser B's redundant Redis token must be cleaned up.
    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(job_b1, now_ms: @t0)

    # Home tr.eval["kind"] stays canonical "demo" and executing winning job A produces 1 readable demo draft!
    assert {:ok, %EphemeralProactiveDraft{artifact_kind: "demo"}} =
             CommaWeb.ProactiveTr.draft(job_a1)

    assert ProactiveDrafts.for_root(c.workspace_id, c.owner_id, job_a1["root_key"]) != nil

    # Order 2: Non-demo client B triggers first, demo-capable client A triggers second (same evidence_rev).
    req2 = %{
      req1
      | "anchor_key" => "desktop_note:" <> String.duplicate("b2", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Order 2 Non-Demo First",
          "text" => "Build an interactive prototype for the billing dashboard."
        }
    }

    assert %{status: 200} = auth_post.("/v1/comma/proactive/anchor-trigger", req2, [])
    assert_received {:dedup_enqueue, false, job_b2}
    assert job_b2["artifact_kind"] == "prd"

    assert %{status: 200} =
             auth_post.("/v1/comma/proactive/anchor-trigger", req2, ["proactive-demo"])

    assert_received {:dedup_enqueue, true, job_a2}
    assert job_a2["artifact_kind"] == "demo"
    # Conflict loser A's redundant Redis token must be cleaned up.
    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(job_a2, now_ms: @t0)

    # Executing winning job B ("prd") succeeds even though Home tr.eval["kind"] is canonical "demo"!
    assert {:ok, %EphemeralProactiveDraft{artifact_kind: "prd"}} =
             CommaWeb.ProactiveTr.draft(job_b2)

    assert ProactiveDrafts.for_root(c.workspace_id, c.owner_id, job_b2["root_key"]) != nil
  end

  test "R2-R2 P1-2: write_draft lock-time checks block mid-generation mute and withdraw+unmute resurrection",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Mid-flight Mute Check",
      "agreed_scope" => [%{"text" => "Scope.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    # Case 1: Mute site while LLM is generating -> commit_handle rejects with :scope_muted (409, retryable: false)
    req1 = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("c1", 16),
      "device_id" => "mac-c1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Mid-Gen Mute",
        "text" => "Drafting while user mutes this site mid-LLM.",
        "page_origin" => "https://mute-mid-llm.example.com"
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{"key" => mk1, "root_key" => rk1, "draft_id" => d1}
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req1)

    Fake.put(:during_llm, fn ->
      assert %{status: 200} =
               post(ctx, "/v1/comma/proactive/scopes/mute", %{
                 "workspace_id" => ctx.workspace.id,
                 "scope_key" => "site_host:mute-mid-llm.example.com",
                 "mode" => "muted"
               })
    end)

    try do
      assert %{status: 409, body: %{"error" => "scope_muted", "retryable" => false}} =
               get(
                 ctx,
                 "/v1/comma/proactive/drafts/#{d1}/preview?workspace_id=#{ctx.workspace.id}"
               )
    after
      Fake.put(:during_llm, nil)
    end

    assert ProactiveDrafts.for_root(c.workspace_id, c.owner_id, rk1) == nil
    entry1 = CommaWeb.ProactiveTr.Home.entry(c, mk1)
    assert get_in(entry1, ["tr", "draft"]) == nil
    assert get_in(entry1, ["tr", "intent"]) == nil

    # Case 2: Mute -> withdraw intent -> unmute during LLM -> lock-time intent ownership check rejects with 404 draft_unavailable
    req2 = %{
      req1
      | "anchor_key" => "desktop_note:" <> String.duplicate("c2", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Mid-Gen Withdraw Unmute",
          "text" => "Drafting while intent is withdrawn and site unmuted.",
          "page_origin" => "https://resurrect-mid-llm.example.com"
        }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "key" => mk2,
                 "root_key" => rk2,
                 "intent_epoch" => ep2,
                 "draft_id" => d2
               }
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req2)

    Fake.put(:during_llm, fn ->
      assert %{status: 200} =
               post(ctx, "/v1/comma/proactive/scopes/mute", %{
                 "workspace_id" => ctx.workspace.id,
                 "scope_key" => "site_host:resurrect-mid-llm.example.com",
                 "mode" => "muted"
               })

      assert {:ok, _} =
               CommaWeb.ProactiveTr.Home.mail_tr(c, %{
                 "action" => "tr_withdraw",
                 "key" => mk2,
                 "intent_epoch" => ep2,
                 "draft_id" => d2,
                 "intent_only" => true
               })

      assert %{status: 200} =
               post(ctx, "/v1/comma/proactive/scopes/mute", %{
                 "workspace_id" => ctx.workspace.id,
                 "scope_key" => "site_host:resurrect-mid-llm.example.com",
                 "mode" => "clear"
               })
    end)

    try do
      assert %{status: 404, body: %{"error" => "draft_unavailable"}} =
               get(
                 ctx,
                 "/v1/comma/proactive/drafts/#{d2}/preview?workspace_id=#{ctx.workspace.id}"
               )
    after
      Fake.put(:during_llm, nil)
    end

    assert ProactiveDrafts.for_root(c.workspace_id, c.owner_id, rk2) == nil
    assert get_in(CommaWeb.ProactiveTr.Home.entry(c, mk2), ["tr", "draft"]) == nil

    # Case 3 (P1-3): Background worker muted mid-generation must NOT write tr_draft_failed;
    # unmuting and re-triggering on the same epoch still succeeds.
    req3 = %{
      req1
      | "anchor_key" => "desktop_note:" <> String.duplicate("c3", 16),
        "on_demand_draft" => false,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "BG Mid-Gen Mute",
          "text" => "Background draft muted mid-LLM must not permanently fail this epoch.",
          "page_origin" => "https://bg-mute-mid-llm.example.com"
        }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "proposal" => nil}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req3)

    job3 = List.last(Fake.calls(:enqueue)).args
    rk3 = job3["root_key"]
    mk3 = SalixIM.MailInteraction.tr_key(rk3)

    Fake.put(:during_llm, fn ->
      assert %{status: 200} =
               post(ctx, "/v1/comma/proactive/scopes/mute", %{
                 "workspace_id" => ctx.workspace.id,
                 "scope_key" => "site_host:bg-mute-mid-llm.example.com",
                 "mode" => "muted"
               })
    end)

    try do
      assert :ok = CommaWeb.ProactiveTr.draft(job3)
    after
      Fake.put(:during_llm, nil)
    end

    assert ProactiveDrafts.for_root(c.workspace_id, c.owner_id, rk3) == nil
    view3 = SalixIM.MailInteraction.tr_view(CommaWeb.ProactiveTr.Home.entry(c, mk3))
    refute get_in(view3, ["tr", "r_failed"])
    assert get_in(view3, ["tr", "draft"]) == nil

    # Unmute and re-trigger on same epoch -> produces draft cleanly!
    assert %{status: 200} =
             post(ctx, "/v1/comma/proactive/scopes/mute", %{
               "workspace_id" => ctx.workspace.id,
               "scope_key" => "site_host:bg-mute-mid-llm.example.com",
               "mode" => "clear"
             })

    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "proposal" => nil}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req3)

    job3_retry = List.last(Fake.calls(:enqueue)).args
    assert {:ok, %EphemeralProactiveDraft{}} = CommaWeb.ProactiveTr.draft(job3_retry)
    assert ProactiveDrafts.for_root(c.workspace_id, c.owner_id, rk3) != nil
  end

  test "R2-R2 P1-3: pre-dispatch errors release draft quota and do not block already_dispatched, while exceptions retain billing",
       ctx do
    prev_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)

      if is_nil(prev_demo),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, prev_demo)
    end)

    owner_id = ctx.user["id"]

    draft_usage_count = fn ->
      Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^owner_id and u.kind in ["draft", "draft_image", "draft_demo"]
        ),
        :count
      )
    end

    # 1. PRD pre-dispatch :recommendation_model_unavailable releases reservation
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    req_prd = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("d1", 16),
      "device_id" => "mac-d1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => false,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Pre-dispatch PRD",
        "text" => "Model unavailable before dispatch should release quota."
      }
    }

    assert %{status: 200} = post(ctx, "/v1/comma/proactive/anchor-trigger", req_prd)
    job_prd = List.last(Fake.calls(:enqueue)).args
    before_prd = draft_usage_count.()
    Fake.put(:llm_result, {:error, :recommendation_model_unavailable})
    assert {:error, :recommendation_model_unavailable} = CommaWeb.ProactiveTr.draft(job_prd)
    assert draft_usage_count.() == before_prd
    Fake.put(:llm_result, nil)

    # 2. Demo pre-dispatch :recommendation_model_unavailable releases reservation and does NOT block already_dispatched
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 7_500,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :demo, fn _input, _opts ->
        {:error, :recommendation_model_unavailable}
      end)
    )

    req_demo = %{
      req_prd
      | "anchor_key" => "desktop_note:" <> String.duplicate("d2", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Pre-dispatch Demo",
          "text" => "Demo model unavailable before dispatch should release quota."
        }
    }

    headers = [
      {"authorization", "Bearer " <> ctx.session["token"]},
      {"x-comma-client", "desktop"},
      {"x-comma-client-capabilities", "proactive-demo"}
    ]

    assert %{status: 200} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req_demo,
               headers: headers,
               retry: false
             )

    job_demo = List.last(Fake.calls(:enqueue)).args
    assert job_demo["artifact_kind"] == "demo"
    before_demo = draft_usage_count.()
    assert {:error, :recommendation_model_unavailable} = CommaWeb.ProactiveTr.draft(job_demo)
    assert draft_usage_count.() == before_demo

    # Same evidence_rev is NOT blocked by :already_dispatched!
    now_dt = DateTime.from_unix!(@t0 * 1000, :microsecond)

    assert {:ok, uid} =
             Comma.ProactiveTrUsage.reserve_draft(
               owner_id,
               ctx.workspace.id,
               "demo",
               job_demo["root_key"],
               job_demo["evidence_rev"],
               now_dt
             )

    Comma.ProactiveTrUsage.release_reservation(owner_id, uid)

    # 3. Pre-dispatch exception (before on_dispatch) releases quota; post-dispatch exception (after on_dispatch) retains billing
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    # 3a. Pre-dispatch exception -> usage released
    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :llm, fn _input, _opts ->
        raise "boom_before_dispatch"
      end)
    )

    req_pre_boom = %{
      req_prd
      | "anchor_key" => "desktop_note:" <> String.duplicate("d3", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Boom Before Dispatch",
          "text" => "Exception before dispatch releases reservation."
        }
    }

    assert %{status: 200} = post(ctx, "/v1/comma/proactive/anchor-trigger", req_pre_boom)
    job_pre_boom = List.last(Fake.calls(:enqueue)).args
    before_pre_boom = draft_usage_count.()

    assert_raise RuntimeError, "boom_before_dispatch", fn ->
      CommaWeb.ProactiveTr.draft(job_pre_boom)
    end

    assert draft_usage_count.() == before_pre_boom

    # 3b. Post-dispatch exception (on_dispatch called before raise) -> usage retained
    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :llm, fn _input, opts ->
        if is_function(opts[:on_dispatch], 0), do: opts[:on_dispatch].()
        raise "boom_after_dispatch"
      end)
    )

    req_boom = %{
      req_prd
      | "anchor_key" => "desktop_note:" <> String.duplicate("d4", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Boom After Dispatch",
          "text" => "Exception after dispatch retains reservation."
        }
    }

    assert %{status: 200} = post(ctx, "/v1/comma/proactive/anchor-trigger", req_boom)
    job_boom = List.last(Fake.calls(:enqueue)).args
    before_boom = draft_usage_count.()

    assert_raise RuntimeError, "boom_after_dispatch", fn ->
      CommaWeb.ProactiveTr.draft(job_boom)
    end

    assert draft_usage_count.() == before_boom + 1

    # 3c. Post-dispatch failure on Demo retains billing and blocks same evidence_rev with :already_dispatched
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 7_500,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :demo, fn _input, opts ->
        if is_function(opts[:on_dispatch], 0), do: opts[:on_dispatch].()
        {:error, :provider_timeout}
      end)
    )

    req_demo_fail = %{
      req_demo
      | "anchor_key" => "desktop_note:" <> String.duplicate("d5", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Post-Dispatch Demo Fail",
          "text" => "Post-dispatch error keeps usage and marks already_dispatched."
        }
    }

    assert %{status: 200} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req_demo_fail,
               headers: headers,
               retry: false
             )

    job_demo_fail = List.last(Fake.calls(:enqueue)).args
    before_demo_fail = draft_usage_count.()
    assert {:error, :provider_timeout} = CommaWeb.ProactiveTr.draft(job_demo_fail)
    assert draft_usage_count.() == before_demo_fail + 1

    assert {:error, :already_dispatched} =
             Comma.ProactiveTrUsage.reserve_draft(
               owner_id,
               ctx.workspace.id,
               "demo",
               job_demo_fail["root_key"],
               job_demo_fail["evidence_rev"],
               now_dt
             )

    # 4. On-demand preview & stream pre-dispatch errors release reservation (usage delta 0)
    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    req_od_prev = %{
      req_prd
      | "anchor_key" => "desktop_note:" <> String.duplicate("d6", 16),
        "on_demand_draft" => true,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "On-Demand Preview Pre-Dispatch",
          "text" => "On-demand preview pre-dispatch failure releases quota."
        }
    }

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => od_id1}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_od_prev)

    before_od1 = draft_usage_count.()
    Fake.put(:llm_result, {:error, :recommendation_model_unavailable})

    try do
      assert %{status: 503} =
               get(
                 ctx,
                 "/v1/comma/proactive/drafts/#{od_id1}/preview?workspace_id=#{ctx.workspace.id}"
               )
    after
      Fake.put(:llm_result, nil)
    end

    assert draft_usage_count.() == before_od1

    req_od_stream = %{
      req_prd
      | "anchor_key" => "desktop_note:" <> String.duplicate("d7", 16),
        "on_demand_draft" => true,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "On-Demand Stream Pre-Dispatch",
          "text" => "On-demand stream billing_unavailable releases quota."
        }
    }

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => od_id2}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_od_stream)

    before_od2 = draft_usage_count.()
    Fake.put(:llm_result, {:error, {:billing_unavailable, %{reason: "no_credit"}}})

    try do
      res =
        get(
          ctx,
          "/v1/comma/proactive/drafts/#{od_id2}/stream?workspace_id=#{ctx.workspace.id}"
        )

      assert res.status == 200
      assert res.body =~ "event: error\n"
    after
      Fake.put(:llm_result, nil)
    end

    assert draft_usage_count.() == before_od2

    # 5. Real SalixAgent.LLM path: LLMMetering :billing_unavailable and AccountPool 0-candidates do NOT invoke on_dispatch
    prev_metering = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    dispatched_flag = :atomics.new(1, signed: false)

    defmodule PreDispatchDenyMeter do
      def before_llm_call(_ctx), do: {:error, {:billing_unavailable, %{reason: "denied"}}}
      def capture_decision(ctx, _decision), do: ctx
      def after_llm_call(_res), do: :ok
    end

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, PreDispatchDenyMeter)

    try do
      assert {:error, {:billing_unavailable, %{reason: "denied"}}} =
               SalixAgent.LLM.complete_stream(
                 [%{role: "user", content: "hi"}],
                 [],
                 fn _ -> :ok end,
                 %{"provider" => "mock", "model" => "mock-1"},
                 agent_id: ctx.workspace.salix_router_agent_id,
                 tenant_id: ctx.workspace.salix_tenant_id,
                 on_dispatch: fn -> :atomics.put(dispatched_flag, 1, 1) end
               )

      assert :atomics.get(dispatched_flag, 1) == 0
    after
      if is_nil(prev_metering),
        do: SystemsRuntime.delete_env(:salix_agent, :llm_metering_mod),
        else: SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, prev_metering)
    end

    # Real AccountPool catalog dispatch with 0 candidates does NOT invoke on_dispatch
    assert {:error, %{"provider" => "catalog"}} =
             SalixAgent.LLM.complete_stream(
               [%{role: "user", content: "hi"}],
               [],
               fn _ -> :ok end,
               %{
                 "base_url" => "catalog://",
                 "catalog_tenant" => ctx.workspace.salix_tenant_id,
                 "catalog_model" => "nonexistent-proactive-r3-model",
                 "metering_disabled" => true
               },
               agent_id: ctx.workspace.salix_router_agent_id,
               tenant_id: ctx.workspace.salix_tenant_id,
               on_dispatch: fn -> :atomics.put(dispatched_flag, 1, 1) end
             )

    assert :atomics.get(dispatched_flag, 1) == 0
  end

  test "R2-R2 P2-1 & P2-2: high-score reopen cleans old intent Redis keys, and steer accepts bare URLs followed by Chinese punctuation",
       ctx do
    # P2-1: Stage intent on epoch 1 -> dismiss/expire -> high-score reopen creates epoch 2 and deletes old intent Redis keys
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 8_000
    })

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("f1", 16),
      "device_id" => "mac-f1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Reopen Cleanup",
        "text" => "Initial note staged as intent before expiry and high-score reopen."
      }
    }

    assert %{
             status: 200,
             body: %{"ok" => true, "proposal" => %{"draft_id" => old_intent_id}}
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    assert {:ok, old_meta} =
             CommaWeb.ProactiveLocalDocs.get_intent(
               ctx.user["id"],
               ctx.workspace.id,
               old_intent_id,
               @t0
             )

    # Advance past 15-min intent TTL so intent is gone? == true, then edit text -> reopen? == true creates new epoch
    t_reopen = @t0 + 20 * 60_000
    Fake.put(:now, t_reopen)

    req_reopen = %{
      req
      | "client_ts" => t_reopen,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Reopen Cleanup",
          "text" => "Substantially updated note that triggers high-score reopen on new epoch."
        }
    }

    assert %{
             status: 200,
             body: %{"ok" => true, "proposal" => %{"draft_id" => new_intent_id}}
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req_reopen)

    assert new_intent_id != old_intent_id

    assert :not_found =
             CommaWeb.ProactiveLocalDocs.get_intent(
               ctx.user["id"],
               ctx.workspace.id,
               old_intent_id,
               0
             )

    assert :error =
             CommaWeb.ProactiveLocalDocs.take_writing(
               %{
                 "root_key" => old_meta["root_key"],
                 "evidence_rev" => old_meta["evidence_rev"],
                 "context_token" => old_meta["context_token"]
               },
               now_ms: 0
             )

    # P2-2: Steer source markdown with bare URL followed by Chinese punctuation accepts clean Markdown link
    Fake.put(:now, @t0)

    Fake.put(:prd, %{
      "title" => "Chinese Punctuation URL",
      "agreed_scope" => [
        %{
          "text" => "参考文档 https://example.com/spec。请确认细节。",
          "cites" => ["root#note#1"]
        }
      ],
      "open_questions" => []
    })

    req_cjk = %{
      req
      | "anchor_key" => "desktop_note:" <> String.duplicate("f2", 16),
        "client_ts" => @t0,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Chinese Punctuation URL",
          "text" => "参考文档 https://example.com/spec。请确认细节。"
        }
    }

    assert %{
             status: 200,
             body: %{"ok" => true, "proposal" => %{"draft_id" => cjk_id}}
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req_cjk)

    assert %{status: 200, body: %{"draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{cjk_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    Fake.put(:prd, %{
      "title" => "Chinese Punctuation URL",
      "markdown" =>
        "# Chinese Punctuation URL\n\n- 查看 [spec](https://example.com/spec) [root#note#1]\n"
    })

    assert %{status: 200, body: %{"draft_rev" => 2}} =
             post(ctx, "/v1/comma/proactive/drafts/#{cjk_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "format url as markdown link"
             })

    # P2-2 negative: explicit Markdown link preserves full target (no CJK punctuation truncation)
    Fake.put(:prd, %{
      "title" => "Explicit Link CJK Target",
      "agreed_scope" => [
        %{
          "text" => "见 [甲](https://example.com/甲，乙) 文档。",
          "cites" => ["root#note#1"]
        }
      ],
      "open_questions" => []
    })

    req_cjk_neg = %{
      req
      | "anchor_key" => "desktop_note:" <> String.duplicate("f3", 16),
        "client_ts" => @t0,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Explicit Link CJK Target",
          "text" => "见 [甲](https://example.com/甲，乙) 文档。"
        }
    }

    assert %{
             status: 200,
             body: %{"ok" => true, "proposal" => %{"draft_id" => cjk_neg_id}}
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req_cjk_neg)

    assert %{status: 200, body: %{"draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{cjk_neg_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    Fake.put(:prd, %{
      "title" => "Explicit Link CJK Target",
      "markdown" =>
        "# Explicit Link CJK Target\n\n- 见 [甲](https://example.com/甲，丙) [root#note#1]\n"
    })

    assert %{status: 422, body: %{"error" => "invalid_draft"}} =
             post(ctx, "/v1/comma/proactive/drafts/#{cjk_neg_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "rewrite link"
             })
  end

  test "R2-R3 P1-1: single dynamic config read per arbitrate, cross-request config-off degrades worker to prd, and no prd escalation",
       ctx do
    prev_image = SystemsRuntime.get_env(:comma_core, :proactive_image_enabled)
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)

      if is_nil(prev_image),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_image_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, prev_image)
    end)

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_200,
      t: 5_000,
      image: 9_100,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Degraded PRD Fallback",
      "agreed_scope" => [%{"text" => "Fallback scope.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    valid_img_cfg = %{
      "image_config" => %{
        "provider" => "openai",
        "model" => "gpt-image-2",
        "credential_scope" => "platform",
        "provider_config" => %{"base_url" => "https://example.com", "api_key" => "sk-test"}
      }
    }

    # (a) Flipping media_resolver after the single arbitrate read (call 1 = decide, call 2 = canonical_draft_kind)
    # must NOT split eval.kind vs job artifact_kind (project_client_draft_kind performs 0 dynamic config reads)
    {:ok, flip_counter} = Agent.start_link(fn -> 0 end)

    flipping_resolver = fn _rid ->
      n = Agent.get_and_update(flip_counter, fn c -> {c + 1, c + 1} end)
      if n <= 2, do: {:ok, valid_img_cfg}, else: {:error, :image_unconfigured}
    end

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :media_resolver, flipping_resolver)
    )

    headers_img = [
      {"authorization", "Bearer " <> ctx.session["token"]},
      {"x-comma-client", "desktop"},
      {"x-comma-client-capabilities", "proactive-image"}
    ]

    req_flip = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("e1", 16),
      "device_id" => "mac-e1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => false,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Single Read Test",
        "text" => "Draw a clean architecture diagram for the sync pipeline."
      }
    }

    assert %{status: 200} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req_flip,
               headers: headers_img,
               retry: false
             )

    assert Agent.get(flip_counter, & &1) == 2
    job_flip = List.last(Fake.calls(:enqueue)).args
    assert job_flip["artifact_kind"] == "image"

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)
    mk_flip = SalixIM.MailInteraction.tr_key(job_flip["root_key"])
    assert get_in(CommaWeb.ProactiveTr.Home.entry(c, mk_flip), ["tr", "eval", "kind"]) == "image"

    # (b) Cross-request config disable: image job already enqueued -> disable image config ->
    # second trigger deduplicates on [:root_key, :evidence_rev] -> running original image job degrades in-place to "prd"
    {:ok, seen_agent} = Agent.start_link(fn -> %{} end)
    test_pid = self()

    dedup_enqueue = fn job ->
      if job.changes.worker == "CommaWeb.ProactiveDraftWorker" do
        args = job.changes.args
        key = {args["root_key"], args["evidence_rev"]}

        conflict? =
          Agent.get_and_update(seen_agent, fn map ->
            if Map.has_key?(map, key), do: {true, map}, else: {false, Map.put(map, key, args)}
          end)

        send(test_pid, {:r3_p1_enqueue, conflict?, args})
        {:ok, %{conflict?: conflict?}}
      else
        {:ok, %{conflict?: false}}
      end
    end

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      prev_ports
      |> Map.put(:enqueue, dedup_enqueue)
      |> Map.put(:media_resolver, fn _rid -> {:ok, valid_img_cfg} end)
    )

    req_off = %{
      req_flip
      | "anchor_key" => "desktop_note:" <> String.duplicate("e2", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Cross-Request Disable",
          "text" => "Create a visual diagram before image config turns off."
        }
    }

    assert %{status: 200} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req_off,
               headers: headers_img,
               retry: false
             )

    assert_received {:r3_p1_enqueue, false, job_img_win}
    assert job_img_win["artifact_kind"] == "image"

    # Disable image config globally, then re-trigger same evidence_rev -> Home eval becomes "prd" & enqueue conflicts
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, false)

    assert %{status: 200} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req_off,
               headers: headers_img,
               retry: false
             )

    assert_received {:r3_p1_enqueue, true, job_prd_loser}
    assert job_prd_loser["artifact_kind"] == "prd"
    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(job_prd_loser, now_ms: @t0)

    # Running winning "image" job degrades in-place to "prd" and leaves 0 tokens behind
    assert {:ok, %EphemeralProactiveDraft{artifact_kind: "prd"}} =
             CommaWeb.ProactiveTr.draft(job_img_win)

    assert :error = CommaWeb.ProactiveLocalDocs.take_writing(job_img_win, now_ms: @t0)

    # (c) No privilege escalation: eval.kind == "prd" cannot escalate to "demo"
    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)

    req_esc = %{
      req_flip
      | "anchor_key" => "desktop_note:" <> String.duplicate("e3", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "No Escalation",
          "text" => "Plain note that must not escalate."
        }
    }

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_200,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    assert %{status: 200} = post(ctx, "/v1/comma/proactive/anchor-trigger", req_esc)
    job_prd_only = List.last(Fake.calls(:enqueue)).args
    assert job_prd_only["artifact_kind"] == "prd"

    # Even if a forged/stale demo job runs when eval is "prd" with r >= r_bar, it degrades to "prd" (never escalates to "demo")
    forged_demo_job = Map.put(job_prd_only, "artifact_kind", "demo")

    assert {:ok, %EphemeralProactiveDraft{artifact_kind: "prd"}} =
             CommaWeb.ProactiveTr.draft(forged_demo_job)
  end

  test "R2-R3 P1-2: active on-demand tr.intent takes priority over background mode and mid-flight background yields cleanly",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "On-Demand Priority Draft",
      "agreed_scope" => [%{"text" => "Keep D1 intact.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    # (a) Client A stages on-demand intent D1 -> Client B triggers background mode -> skipped(:already_delivered), D1 intact & opens
    req_a = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("b7", 16),
      "device_id" => "mac-b7",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "On-Demand Priority",
        "text" => "Client A stages D1 before Client B sends background trigger."
      }
    }

    assert %{
             status: 200,
             body: %{"ok" => true, "proposal" => %{"key" => mk_a, "draft_id" => d1}}
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req_a)

    enqueues_before = length(Fake.calls(:enqueue))

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "already_delivered"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{req_a | "on_demand_draft" => false})

    assert length(Fake.calls(:enqueue)) == enqueues_before
    assert get_in(CommaWeb.ProactiveTr.Home.entry(c, mk_a), ["tr", "intent", "draft_id"]) == d1

    assert %{status: 200, body: %{"draft_id" => ^d1, "draft_rev" => 1}} =
             get(ctx, "/v1/comma/proactive/drafts/#{d1}/preview?workspace_id=#{ctx.workspace.id}")

    # (b) Background worker already running holding root_gen_flight when on-demand trigger arrives mid-LLM ->
    # stage_intent_draft is serialized by root_gen_flight and skips :already_dispatched (0 duplicate D2, 1 LLM call)!
    req_b = %{
      req_a
      | "anchor_key" => "desktop_note:" <> String.duplicate("b8", 16),
        "on_demand_draft" => false,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Mid-Flight Intent Priority",
          "text" =>
            "Background worker holds root_gen_flight while on-demand trigger arrives mid-LLM."
        }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R", "proposal" => nil}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_b)

    bg_job = List.last(Fake.calls(:enqueue)).args
    mk_b = SalixIM.MailInteraction.tr_key(bg_job["root_key"])
    {:ok, skip_holder} = Agent.start_link(fn -> nil end)
    llm_before_b = length(Fake.calls(:llm))

    Fake.put(:during_llm, fn ->
      res =
        post(ctx, "/v1/comma/proactive/anchor-trigger", %{
          req_b
          | "on_demand_draft" => true
        })

      Agent.update(skip_holder, fn _ -> res.body end)
    end)

    bg_res =
      try do
        CommaWeb.ProactiveTr.draft(bg_job)
      after
        Fake.put(:during_llm, nil)
      end

    assert %{"ok" => false, "skipped_reason" => "already_dispatched"} =
             Agent.get(skip_holder, & &1)

    assert {:ok, %EphemeralProactiveDraft{id: bg_id}} = bg_res
    view_b = SalixIM.MailInteraction.tr_view(CommaWeb.ProactiveTr.Home.entry(c, mk_b))
    refute get_in(view_b, ["tr", "r_failed"])
    assert get_in(view_b, ["tr", "draft", "draft_id"]) == bg_id

    # Clicking the background draft opens immediately from PG with 0 additional LLM calls!
    assert %{status: 200, body: %{"draft_id" => ^bg_id, "draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{bg_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert length(Fake.calls(:llm)) == llm_before_b + 1
  end

  test "R2-R3 P2-3: already_dispatched returns HTTP 409 retryable: false on preview and SSE retryable: false on stream",
       ctx do
    prev_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    on_exit(fn ->
      if is_nil(prev_demo),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, prev_demo)
    end)

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 7_500,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    headers = [
      {"authorization", "Bearer " <> ctx.session["token"]},
      {"x-comma-client", "desktop"},
      {"x-comma-client-capabilities", "proactive-demo"}
    ]

    now_dt = DateTime.from_unix!(@t0 * 1000, :microsecond)

    # Preview endpoint -> 409 already_dispatched retryable: false
    req1 = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("a7", 16),
      "device_id" => "mac-a7",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Already Dispatched Preview",
        "text" => "Demo intent whose evidence_rev was already dispatched."
      }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "draft_id" => d1,
                 "root_key" => rk1,
                 "evidence_rev" => rev1
               }
             }
           } =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req1,
               headers: headers,
               retry: false
             )

    assert {:ok, _} =
             Comma.ProactiveTrUsage.reserve_draft(
               ctx.user["id"],
               ctx.workspace.id,
               "demo",
               rk1,
               rev1,
               now_dt
             )

    assert %{status: 409, body: %{"error" => "already_dispatched", "retryable" => false}} =
             CommaWeb.TestSupport.RouterClient.request!(
               :get,
               "/v1/comma/proactive/drafts/#{d1}/preview?workspace_id=#{ctx.workspace.id}",
               headers: headers,
               retry: false
             )

    # Stream SSE endpoint -> error event with retryable: false
    req2 = %{
      req1
      | "anchor_key" => "desktop_note:" <> String.duplicate("a8", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Already Dispatched Stream",
          "text" => "Demo intent stream whose evidence_rev was already dispatched."
        }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "draft_id" => d2,
                 "root_key" => rk2,
                 "evidence_rev" => rev2
               }
             }
           } =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req2,
               headers: headers,
               retry: false
             )

    assert {:ok, _} =
             Comma.ProactiveTrUsage.reserve_draft(
               ctx.user["id"],
               ctx.workspace.id,
               "demo",
               rk2,
               rev2,
               now_dt
             )

    res_stream =
      CommaWeb.TestSupport.RouterClient.request!(
        :get,
        "/v1/comma/proactive/drafts/#{d2}/stream?workspace_id=#{ctx.workspace.id}",
        headers: headers,
        retry: false
      )

    assert res_stream.status == 200
    assert res_stream.body =~ "event: error\n"
    assert res_stream.body =~ "\"error\":\"already_dispatched\""
    assert res_stream.body =~ "\"retryable\":false"
  end

  test "R2-R4 P1-1: stale worker job sees newer eval.rev and exits cleanly without writing stale body or r_failed",
       ctx do
    prev_image = SystemsRuntime.get_env(:comma_core, :proactive_image_enabled)
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)

      if is_nil(prev_image),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_image_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, prev_image)
    end)

    valid_img_cfg = %{
      "image_config" => %{
        "provider" => "openai",
        "model" => "gpt-image-2",
        "credential_scope" => "platform",
        "provider_config" => %{"base_url" => "https://example.com", "api_key" => "sk-test"}
      }
    }

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      Map.put(prev_ports, :media_resolver, fn _rid -> {:ok, valid_img_cfg} end)
    )

    headers_img = [
      {"authorization", "Bearer " <> ctx.session["token"]},
      {"x-comma-client", "desktop"},
      {"x-comma-client-capabilities", "proactive-image"}
    ]

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    # (a) Rev A qualifies only for image (r < r_bar); Rev B edits note to qualify for PRD.
    # Running stale Job A after eval.rev == B must exit :ok without writing Rev A or r_failed, then Job B succeeds!
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 5_000,
      t: 5_000,
      image: 9_100,
      demo: 0,
      reopen: 0
    })

    req_a = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("c4", 16),
      "device_id" => "mac-c4",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => false,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Rev A Image Only",
        "text" => "Sketch a hero banner for launch."
      }
    }

    assert %{status: 200} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req_a,
               headers: headers_img,
               retry: false
             )

    job_a = List.last(Fake.calls(:enqueue)).args
    rk = job_a["root_key"]
    mk = SalixIM.MailInteraction.tr_key(rk)

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Rev B PRD",
      "agreed_scope" => [%{"text" => "Rev B scope.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    req_b = %{
      req_a
      | "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Rev B Full Spec",
          "text" => "Write the complete migration plan and rollout checklist for Q3."
        }
    }

    assert %{status: 200} = post(ctx, "/v1/comma/proactive/anchor-trigger", req_b)
    job_b = List.last(Fake.calls(:enqueue)).args
    assert job_b["evidence_rev"] != job_a["evidence_rev"]

    # Stale Job A runs first -> sees eval.rev == B != A -> exits :ok cleanly, 0 PG draft, no r_failed
    assert :ok = CommaWeb.ProactiveTr.draft(job_a)
    assert ProactiveDrafts.for_root(c.workspace_id, c.owner_id, rk) == nil

    refute get_in(
             SalixIM.MailInteraction.tr_view(CommaWeb.ProactiveTr.Home.entry(c, mk)),
             ["tr", "r_failed"]
           )

    # Job B runs -> produces PRD cleanly
    assert {:ok, %EphemeralProactiveDraft{artifact_kind: "prd", title: "Rev B PRD"}} =
             CommaWeb.ProactiveTr.draft(job_b)

    # (b) Mid-LLM overwrite: Job A1 is mid-LLM when Rev B1 overwrites eval.rev ->
    # write_draft lock-time check returns :stale_eval_rev -> Job A1 exits :ok with 0 PG draft and no r_failed
    req_a1 = %{
      req_a
      | "anchor_key" => "desktop_note:" <> String.duplicate("c5", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Rev A1 Mid-LLM",
          "text" => "Initial draft text that will be superseded mid-LLM."
        }
    }

    assert %{status: 200} = post(ctx, "/v1/comma/proactive/anchor-trigger", req_a1)
    job_a1 = List.last(Fake.calls(:enqueue)).args
    rk1 = job_a1["root_key"]
    mk1 = SalixIM.MailInteraction.tr_key(rk1)

    Fake.put(:during_llm, fn ->
      assert %{status: 200} =
               post(ctx, "/v1/comma/proactive/anchor-trigger", %{
                 req_a1
                 | "local_writing" => %{
                     "app_name" => "Notes",
                     "title" => "Rev B1 Newer",
                     "text" => "Newer text written while Rev A1 was mid-LLM."
                   }
               })
    end)

    try do
      assert :ok = CommaWeb.ProactiveTr.draft(job_a1)
    after
      Fake.put(:during_llm, nil)
    end

    assert ProactiveDrafts.for_root(c.workspace_id, c.owner_id, rk1) == nil

    refute get_in(
             SalixIM.MailInteraction.tr_view(CommaWeb.ProactiveTr.Home.entry(c, mk1)),
             ["tr", "r_failed"]
           )
  end

  test "R2-R4 P1-2: background demo/image interleave with on-demand D2 never emits unopenable cards or double dispatches",
       ctx do
    prev_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    prev_image = SystemsRuntime.get_env(:comma_core, :proactive_image_enabled)
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)

      if is_nil(prev_demo),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, prev_demo)

      if is_nil(prev_image),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_image_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, prev_image)
    end)

    headers_all = [
      {"authorization", "Bearer " <> ctx.session["token"]},
      {"x-comma-client", "desktop"},
      {"x-comma-client-capabilities", "proactive-demo,proactive-image"}
    ]

    # (a) Demo: background already reserved/dispatched -> on-demand trigger skips :already_dispatched (no unopenable D2)
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 7_500,
      t: 5_000,
      image: 0,
      demo: 9_100,
      reopen: 0
    })

    {:ok, demo_calls} = Agent.start_link(fn -> 0 end)
    {:ok, d2_demo_holder} = Agent.start_link(fn -> nil end)

    req_demo = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("d8", 16),
      "device_id" => "mac-d8",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => false,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Demo Interleave",
        "text" => "Interactive prototype for pricing slider."
      }
    }

    demo_port = fn _input, opts ->
      Agent.update(demo_calls, &(&1 + 1))
      if is_function(opts[:on_dispatch], 0), do: opts[:on_dispatch].()

      # While background demo is mid-flight, an on-demand trigger for same (root, rev) must skip :already_dispatched!
      res =
        CommaWeb.TestSupport.RouterClient.request!(
          :post,
          "/v1/comma/proactive/anchor-trigger",
          json: %{req_demo | "on_demand_draft" => true},
          headers: headers_all,
          retry: false
        )

      Agent.update(d2_demo_holder, fn _ -> res.body end)

      {:ok,
       %{
         "abstain" => false,
         "title" => "Demo Interleave",
         "caption_markdown" => "Summary.",
         "demo_html" => "<!DOCTYPE html><html><body><p>Demo</p></body></html>"
       }}
    end

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, Map.put(prev_ports, :demo, demo_port))

    assert %{status: 200} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req_demo,
               headers: headers_all,
               retry: false
             )

    job_demo = List.last(Fake.calls(:enqueue)).args

    assert {:ok, %EphemeralProactiveDraft{artifact_kind: "demo"}} =
             CommaWeb.ProactiveTr.draft(job_demo)

    assert Agent.get(demo_calls, & &1) == 1

    assert %{"ok" => false, "skipped_reason" => "already_dispatched"} =
             Agent.get(d2_demo_holder, & &1)

    # (b) Image: background worker generates while same-rev same-kind D2 is staged in Home ->
    # write_draft fulfills D2 in place -> 1 external call, D2 opens with 200 (no 409)!
    valid_img_cfg = %{
      "image_config" => %{
        "provider" => "openai",
        "model" => "gpt-image-2",
        "credential_scope" => "platform",
        "provider_config" => %{"base_url" => "https://example.com", "api_key" => "sk-test"}
      }
    }

    png_1x1 =
      <<0x89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0,
        0x90, 0x77, 0x53, 0xDE, 0, 0, 0, 0, "IEND", 0xAE, 0x42, 0x60, 0x82>>

    {:ok, img_calls} = Agent.start_link(fn -> 0 end)
    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 7_500,
      t: 5_000,
      image: 9_100,
      demo: 0,
      reopen: 0
    })

    req_img = %{
      req_demo
      | "anchor_key" => "desktop_note:" <> String.duplicate("d9", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Image Fulfill D2",
          "text" => "Draw an architectural flow diagram for the sync engine."
        }
    }

    img_brief_port = fn _input, opts ->
      if is_function(opts[:on_dispatch], 0), do: opts[:on_dispatch].()

      {:ok,
       Jason.encode!(%{
         "abstain" => false,
         "title" => "Image Fulfill D2",
         "caption_markdown" => "Architecture diagram.",
         "image_prompt" => "Clean diagram"
       })}
    end

    img_gen_port = fn _prompt, _cfg, _scope ->
      Agent.update(img_calls, &(&1 + 1))

      # Simulate D2 already staged in Home in the narrow race window before background write_draft
      job_img_args = List.last(Fake.calls(:enqueue)).args
      mk_img = SalixIM.MailInteraction.tr_key(job_img_args["root_key"])
      entry = CommaWeb.ProactiveTr.Home.entry(c, mk_img)
      d2_id = "pdr_race_fulfill_img"

      assert {:ok, _} =
               CommaWeb.ProactiveTr.Home.mail_tr(c, %{
                 "action" => "tr_stage_intent",
                 "key" => mk_img,
                 "intent_epoch" => entry["message_id"],
                 "draft_id" => d2_id,
                 "artifact_kind" => "image",
                 "evidence_rev" => job_img_args["evidence_rev"],
                 "expires_at_ms" => @t0 + 900_000,
                 "now_ms" => @t0,
                 "device_id" => "mac-d9"
               })

      {:ok, %{b64: Base.encode64(png_1x1), mime_type: "image/png"}}
    end

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      prev_ports
      |> Map.put(:media_resolver, fn _rid -> {:ok, valid_img_cfg} end)
      |> Map.put(:image_brief, img_brief_port)
      |> Map.put(:image_gen, img_gen_port)
    )

    assert %{status: 200} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               "/v1/comma/proactive/anchor-trigger",
               json: req_img,
               headers: headers_all,
               retry: false
             )

    job_img = List.last(Fake.calls(:enqueue)).args

    assert {:ok, %EphemeralProactiveDraft{id: "pdr_race_fulfill_img", artifact_kind: "image"}} =
             CommaWeb.ProactiveTr.draft(job_img)

    assert Agent.get(img_calls, & &1) == 1

    # Clicking D2 opens cleanly with HTTP 200 (no 409 already_dispatched) and 0 extra dispatches!
    assert %{
             status: 200,
             body: %{"draft_id" => "pdr_race_fulfill_img", "artifact_kind" => "image"}
           } =
             CommaWeb.TestSupport.RouterClient.request!(
               :get,
               "/v1/comma/proactive/drafts/pdr_race_fulfill_img/preview?workspace_id=#{ctx.workspace.id}",
               headers: headers_all,
               retry: false
             )

    assert Agent.get(img_calls, & &1) == 1
  end

  test "R2-R4 P1-3: read daily_budget_exhausted releases draft reservation and snoozes by read window, not 1s draft window",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Read Budget Snooze PRD",
      "agreed_scope" => [
        %{"text" => "Proceed after read window.", "cites" => ["root#1796900000.000100"]}
      ],
      "open_questions" => []
    })

    Fake.put(:objects, %{
      @root_key => %{
        "title" => "Invoice bulk export",
        "complete" => true,
        "messages" => [
          msg(
            "1796900000.000100",
            "UPM00001",
            "Goal: invoice export. A) CSV, B) scheduled email. <@UOWNER01> can you own it?"
          ),
          msg("1796900060.000200", "UOWNER01", "Yes, I will take it.")
        ]
      }
    })

    owner_id = ctx.user["id"]

    # Seed 49 regular reads across distinct sources spaced 10 minutes earlier so daily read cap (50) is 1 away,
    # while draft budget (0/5) has full headroom.
    oldest_dt = DateTime.from_unix!((@t0 - 10 * 60_000) * 1000, :microsecond)

    for i <- 1..49 do
      assert :ok =
               Comma.ProactiveTrUsage.admit_read(
                 owner_id,
                 ctx.workspace.id,
                 :file,
                 "src_#{rem(i, 20)}",
                 "slack:C_PRE_#{i}:1.0",
                 "rk_pre_#{i}",
                 DateTime.add(oldest_dt, i * 1_000, :millisecond)
               )
    end

    # 50th regular read is consumed by this Slack anchor-trigger
    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "slack",
               "anchor_key" => @root_key,
               "device_id" => "mac-rc",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "idle_pause"
             })

    job = List.last(Fake.calls(:enqueue)).args

    draft_count = fn ->
      Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^owner_id and u.kind in ["draft", "draft_image", "draft_demo"]
        ),
        :count
      )
    end

    before = draft_count.()

    # Worker hits read daily_budget_exhausted -> draft reservation released (count unchanged)
    # and snoozes by the ~23h50m read window (>> 1s)!
    assert {:snooze, wait_sec} = CommaWeb.ProactiveTr.draft(job)
    assert wait_sec > 3_600
    assert draft_count.() == before

    # Advance clock past the 24h read window -> re-run succeeds!
    Fake.put(:now, @t0 + (wait_sec + 5) * 1_000)

    assert {:ok, %EphemeralProactiveDraft{title: "Read Budget Snooze PRD"}} =
             CommaWeb.ProactiveTr.draft(job)
  end

  test "R2-R4 P2-4: steer accepts Markdown explicit links with updated optional title", ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 8_800,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Markdown Link Title",
      "agreed_scope" => [
        %{
          "text" => "见 [x](https://example.com/a \"旧标题\") 文档。",
          "cites" => ["root#note#1"]
        }
      ],
      "open_questions" => []
    })

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("f9", 16),
      "device_id" => "mac-f9",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Markdown Link Title",
        "text" => "见 [x](https://example.com/a \"旧标题\") 文档。"
      }
    }

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => d_id}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    assert %{status: 200, body: %{"draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{d_id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    Fake.put(:prd, %{
      "title" => "Markdown Link Title",
      "markdown" =>
        "# Markdown Link Title\n\n- 见 [x](https://example.com/a \"新标题\") [root#note#1]\n"
    })

    assert %{status: 200, body: %{"draft_rev" => 2}} =
             post(ctx, "/v1/comma/proactive/drafts/#{d_id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "update link title"
             })
  end

  test "R2-R5 P1-2: root_gen_flight serializes stage_intent, background job, and click across PRD/Demo/Image",
       ctx do
    prev_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    prev_image = SystemsRuntime.get_env(:comma_core, :proactive_image_enabled)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)

    on_exit(fn ->
      if is_nil(prev_demo),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_demo_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, prev_demo)

      if is_nil(prev_image),
        do: SystemsRuntime.delete_env(:comma_core, :proactive_image_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, prev_image)
    end)

    Fake.put(:media_config, %{
      "image_config" => %{
        "provider" => "openai",
        "model" => "gpt-image-2",
        "credential_scope" => "platform",
        "provider_config" => %{"base_url" => "https://example.com", "api_key" => "sk-test"}
      }
    })

    Fake.put(
      :image_brief,
      {:ok,
       Jason.encode!(%{
         "abstain" => false,
         "title" => "R5 Serialized Image",
         "caption_markdown" => "Architecture overview.",
         "image_prompt" => "Clean technical diagram"
       })}
    )

    png_bytes =
      <<0x89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0,
        0x90, 0x77, 0x53, 0xDE, 0, 0, 0, 0, "IEND", 0xAE, 0x42, 0x60, 0x82>>

    Fake.put(:image_resp, {:ok, %{b64: Base.encode64(png_bytes), mime_type: "image/png"}})

    Fake.put(
      :demo_resp,
      {:ok,
       %{
         "abstain" => false,
         "title" => "R5 Serialized Demo",
         "caption_markdown" => "Interactive demo.",
         "demo_html" => "<!DOCTYPE html><html><body><h1>Demo</h1><p>Content</p></body></html>"
       }}
    )

    Fake.put(:prd, %{
      "title" => "R5 Serialized PRD",
      "agreed_scope" => [%{"text" => "Serialized scope.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    headers_all = [
      {"authorization", "Bearer " <> ctx.session["token"]},
      {"x-comma-client", "desktop"},
      {"x-comma-client-capabilities", "proactive-demo,proactive-image"}
    ]

    owner_id = ctx.user["id"]

    draft_usage_count = fn ->
      Repo.aggregate(
        from(u in Comma.Data.ProactiveTrUsage,
          where: u.owner_user_id == ^owner_id and u.kind in ["draft", "draft_image", "draft_demo"]
        ),
        :count
      )
    end

    wait_for_topic_sub = fn topic, target_pid ->
      Enum.reduce_while(1..500_000, :timeout, fn _, _ ->
        if Enum.any?(Registry.lookup(SalixWeb.PubSub, topic), fn {pid, _} ->
             pid == target_pid
           end) do
          {:halt, :ok}
        else
          :erlang.yield()
          {:cont, :timeout}
        end
      end)
    end

    # (a) stage_intent_draft hits in-flight background root_gen_flight -> skipped :already_dispatched
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    req_a = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("a1", 16),
      "device_id" => "mac-r5-a",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "R5 Case A",
        "text" => "Background holds lock while on-demand trigger arrives."
      }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_a)

    job_a = List.last(Fake.calls(:enqueue)).args
    parent = self()
    before_a_usage = draft_usage_count.()
    before_a_llm = length(Fake.calls(:llm))

    Fake.put(:during_llm, fn ->
      send(parent, {:r5_a_in_llm, self()})

      receive do
        :r5_a_continue -> :ok
      end
    end)

    bg_a = Task.async(fn -> CommaWeb.ProactiveTr.draft(job_a) end)

    bg_a_pid =
      receive do
        {:r5_a_in_llm, pid} -> pid
      end

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "already_dispatched"}} =
             post(
               ctx,
               "/v1/comma/proactive/anchor-trigger",
               Map.put(req_a, "on_demand_draft", true)
             )

    send(bg_a_pid, :r5_a_continue)
    assert {:ok, %EphemeralProactiveDraft{}} = Task.await(bg_a, :infinity)
    Fake.put(:during_llm, nil)
    assert length(Fake.calls(:llm)) == before_a_llm + 1
    assert draft_usage_count.() == before_a_usage + 1

    # (b) stage_intent_draft runs first (D2 exists), then background job starts -> skips cleanly (0 LLM/usage)
    req_b = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("b2", 16),
      "device_id" => "mac-r5-b",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "R5 Case B",
        "text" => "On-demand D2 staged before background worker starts."
      }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_b)

    job_b = List.last(Fake.calls(:enqueue)).args

    # Stage D2 on the same root/rev via on_demand_draft before job_b runs
    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => d2_b}}} =
             post(
               ctx,
               "/v1/comma/proactive/anchor-trigger",
               Map.put(req_b, "on_demand_draft", true)
             )

    before_b_usage = draft_usage_count.()
    before_b_llm = length(Fake.calls(:llm))
    assert :ok = CommaWeb.ProactiveTr.draft(job_b)
    assert length(Fake.calls(:llm)) == before_b_llm
    assert draft_usage_count.() == before_b_usage

    assert %{status: 200, body: %{"draft_id" => ^d2_b, "draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{d2_b}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert length(Fake.calls(:llm)) == before_b_llm + 1
    assert draft_usage_count.() == before_b_usage + 1

    # (c) Background holds root_gen_flight in provider/LLM + D2 exists (real Redis + Home) + click D2 before bg finishes
    for {kind, hex, decide_scores, hook_key, call_log_key} <- [
          {"prd", "c1",
           %{pregate: {"escalate", 6_000}, r: 9_300, t: 5_000, image: 0, demo: 0, reopen: 0},
           :during_llm, :llm},
          {"demo", "c2",
           %{pregate: {"escalate", 6_000}, r: 9_300, t: 5_000, image: 0, demo: 9_600, reopen: 0},
           :during_demo, :demo},
          {"image", "c3",
           %{pregate: {"escalate", 6_000}, r: 9_300, t: 5_000, image: 9_600, demo: 0, reopen: 0},
           :during_image, :image_brief}
        ] do
      Fake.put(:decide, decide_scores)
      d2_id = "pdr_r5_c_#{kind}"

      req_c = %{
        "workspace_id" => ctx.workspace.id,
        "anchor_type" => "desktop_note",
        "anchor_key" => "desktop_note:" <> String.duplicate(hex, 16),
        "device_id" => "mac-r5-#{kind}",
        "auth_epoch" => 1,
        "client_ts" => @t0,
        "breakpoint_kind" => "idle_pause",
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "R5 Case C #{kind}",
          "text" => "Background holds lock while D2 is clicked for #{kind}."
        }
      }

      assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
               CommaWeb.TestSupport.RouterClient.request!(
                 :post,
                 "/v1/comma/proactive/anchor-trigger",
                 json: req_c,
                 headers: headers_all,
                 retry: false
               )

      job_c = List.last(Fake.calls(:enqueue)).args
      mail_key = SalixIM.MailInteraction.tr_key(job_c["root_key"])
      ent = entry(ctx, mail_key)
      usage_before = draft_usage_count.()
      calls_before = length(Fake.calls(call_log_key))
      image_gen_before = length(Fake.calls(:image_gen))

      # Stage real Redis writing + intent + Home tr.intent for D2 while background is in-flight
      Fake.put(hook_key, fn ->
        writing_args =
          %{
            "root_key" => job_c["root_key"],
            "evidence_rev" => job_c["evidence_rev"]
          }
          |> CommaWeb.ProactiveLocalDocs.stage_writing(
            %{
              "anchor_type" => "desktop_note",
              "title" => "R5 Case C #{kind}",
              "evidence_rev" => job_c["evidence_rev"]
            },
            ttl_ms: 900_000,
            now_ms: @t0
          )

        assert is_binary(writing_args["context_token"])

        {:ok, anchor_map} =
          Comma.ProactiveRootIdentity.anchor("desktop_note", req_c["anchor_key"])

        intent_meta = %{
          "id" => d2_id,
          "draft_rev" => 0,
          "intent_only" => true,
          "artifact_kind" => kind,
          "deliverable_format" => if(kind == "prd", do: "prd", else: nil),
          "title" => "R5 Case C #{kind}",
          "context_token" => writing_args["context_token"],
          "owner_user_id" => owner_id,
          "workspace_id" => ctx.workspace.id,
          "profile_id" => ctx.profile.id,
          "reset_generation" => job_c["reset_generation"],
          "root_key" => job_c["root_key"],
          "mail_key" => mail_key,
          "anchor_type" => "desktop_note",
          "anchor_key" => req_c["anchor_key"],
          "anchor" => anchor_map,
          "subject" => "desktop_note::" <> owner_id,
          "intent_epoch" => ent["message_id"],
          "evidence_rev" => job_c["evidence_rev"],
          "device_id" => req_c["device_id"],
          "expires_at_ms" => @t0 + 900_000
        }

        assert :ok =
                 CommaWeb.ProactiveLocalDocs.stage_intent(
                   owner_id,
                   ctx.workspace.id,
                   d2_id,
                   intent_meta,
                   ttl_ms: 900_000,
                   now_ms: @t0
                 )

        assert {:ok, _} =
                 SalixIM.ConversationServer.mail_tr(ctx.group, home!(ctx), owner_id, %{
                   "action" => "tr_stage_intent",
                   "key" => mail_key,
                   "intent_epoch" => ent["message_id"],
                   "draft_id" => d2_id,
                   "artifact_kind" => kind,
                   "evidence_rev" => job_c["evidence_rev"],
                   "expires_at_ms" => @t0 + 900_000,
                   "device_id" => req_c["device_id"]
                 })

        send(parent, {:r5_c_ready, kind, self(), writing_args["context_token"]})

        receive do
          {:r5_c_release, ^kind} -> :ok
        end
      end)

      bg_task = Task.async(fn -> CommaWeb.ProactiveTr.draft(job_c) end)

      {bg_pid, d2_writing_tok} =
        receive do
          {:r5_c_ready, ^kind, pid, tok} -> {pid, tok}
        end

      assert length(Fake.calls(call_log_key)) == calls_before + 1

      gen_topic =
        CommaWeb.ProactiveTr.Drafts.generation_done_topic(
          owner_id,
          ctx.workspace.id,
          job_c["root_key"],
          job_c["evidence_rev"]
        )

      click_task =
        Task.async(fn ->
          CommaWeb.TestSupport.RouterClient.request!(
            :get,
            "/v1/comma/proactive/drafts/#{d2_id}/preview?workspace_id=#{ctx.workspace.id}",
            headers: headers_all,
            retry: false
          )
        end)

      assert :ok = wait_for_topic_sub.(gen_topic, click_task.pid)
      # Clicker is waiting on root_gen_flight; provider must NOT have been called a second time
      assert length(Fake.calls(call_log_key)) == calls_before + 1

      send(bg_pid, {:r5_c_release, kind})

      assert {:ok, %EphemeralProactiveDraft{id: ^d2_id, draft_rev: 1, artifact_kind: ^kind}} =
               Task.await(bg_task, :infinity)

      assert %{
               status: 200,
               body: %{"draft_id" => ^d2_id, "draft_rev" => 1, "artifact_kind" => ^kind}
             } = Task.await(click_task, :infinity)

      Fake.put(hook_key, nil)

      assert length(Fake.calls(call_log_key)) == calls_before + 1
      if kind == "image", do: assert(length(Fake.calls(:image_gen)) == image_gen_before + 1)
      assert draft_usage_count.() == usage_before + 1

      # Both Redis intent AND writing keys for D2 are cleaned up
      assert :not_found =
               CommaWeb.ProactiveLocalDocs.get_intent(owner_id, ctx.workspace.id, d2_id, @t0)

      assert :error =
               CommaWeb.ProactiveLocalDocs.pop_writing(
                 %{
                   "root_key" => job_c["root_key"],
                   "evidence_rev" => job_c["evidence_rev"],
                   "context_token" => d2_writing_tok
                 },
                 now_ms: @t0
               )
    end
  end

  test "R2-R5 P1-1: fulfill_retry rejects stale eval rev updated between tx1 and tx2 and cleans up stale D2",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Rev A Stale Fulfill",
      "agreed_scope" => [%{"text" => "Rev A body.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    req = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("d4", 16),
      "device_id" => "mac-r5-d4",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Rev A Note",
        "text" => "Initial rev A text."
      }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req)

    job = List.last(Fake.calls(:enqueue)).args
    mail_key = SalixIM.MailInteraction.tr_key(job["root_key"])
    ent = entry(ctx, mail_key)
    owner_id = ctx.user["id"]
    d2_id = "pdr_r5_stale_fulfill"
    tok_agent = start_supervised!({Agent, fn -> nil end}, id: :r5_stale_tok)

    # During LLM: stage rev A D2 (Home tr.intent + Redis intent & writing)
    Fake.put(:during_llm, fn ->
      writing_args =
        %{
          "root_key" => job["root_key"],
          "evidence_rev" => job["evidence_rev"]
        }
        |> CommaWeb.ProactiveLocalDocs.stage_writing(
          %{
            "anchor_type" => "desktop_note",
            "title" => "Rev A Note",
            "evidence_rev" => job["evidence_rev"]
          },
          ttl_ms: 900_000,
          now_ms: @t0
        )

      assert is_binary(writing_args["context_token"])

      Agent.update(tok_agent, fn _ -> writing_args["context_token"] end)

      assert :ok =
               CommaWeb.ProactiveLocalDocs.stage_intent(
                 owner_id,
                 ctx.workspace.id,
                 d2_id,
                 %{
                   "id" => d2_id,
                   "root_key" => job["root_key"],
                   "evidence_rev" => job["evidence_rev"],
                   "context_token" => writing_args["context_token"]
                 },
                 ttl_ms: 900_000,
                 now_ms: @t0
               )

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_tr(ctx.group, home!(ctx), owner_id, %{
                 "action" => "tr_stage_intent",
                 "key" => mail_key,
                 "intent_epoch" => ent["message_id"],
                 "draft_id" => d2_id,
                 "artifact_kind" => "prd",
                 "evidence_rev" => job["evidence_rev"],
                 "expires_at_ms" => @t0 + 900_000,
                 "device_id" => req["device_id"]
               })
    end)

    # Between tx1 rollback ({:fulfill_intent, d2_id, device}) and tx2 (fulfill_retry: true):
    # update Home tr.eval.rev to rev B while rev A D2 is still present!
    Fake.put(:before_fulfill_retry, fn ^d2_id ->
      assert {:ok, _} =
               SalixIM.ConversationServer.mail_tr(ctx.group, home!(ctx), owner_id, %{
                 "action" => "tr_observe",
                 "key" => mail_key,
                 "root_key" => job["root_key"],
                 "anchor" => req["anchor_key"],
                 "request_id" => ent["tr"]["request_id"] || "tr-rev-b",
                 "evidence_rev" => "ev:rev-b-override",
                 "eval" => %{
                   "rev" => "ev:rev-b-override",
                   "r" => 9_300,
                   "t" => 5_000,
                   "kind" => "prd"
                 }
               })
    end)

    assert :ok = CommaWeb.ProactiveTr.draft(job)

    # PG has no rev A draft
    assert Repo.get(EphemeralProactiveDraft, d2_id) == nil

    assert Repo.aggregate(
             from(d in EphemeralProactiveDraft,
               where: d.owner_user_id == ^owner_id and d.root_key == ^job["root_key"]
             ),
             :count
           ) == 0

    # Home has no tr.draft, stale D2 withdrawn, and r_failed is falsy
    final_entry = entry(ctx, mail_key)
    final_view = SalixIM.MailInteraction.tr_view(final_entry)
    assert get_in(final_view, ["tr", "draft"]) == nil
    assert get_in(final_view, ["tr", "intent"]) == nil
    refute get_in(final_view, ["tr", "r_failed"])

    # Redis intent AND writing for stale D2 are both deleted
    assert :not_found =
             CommaWeb.ProactiveLocalDocs.get_intent(owner_id, ctx.workspace.id, d2_id, @t0)

    assert :error =
             CommaWeb.ProactiveLocalDocs.pop_writing(
               %{
                 "root_key" => job["root_key"],
                 "evidence_rev" => job["evidence_rev"],
                 "context_token" => Agent.get(tok_agent, & &1)
               },
               now_ms: @t0
             )
  end

  test "R2-R5 P2: resolve_draft_access cleans both intent & writing on persisted hit, and stale_subject cleans remote :docs",
       ctx do
    # 1. resolve_draft_access on persisted PG row deletes BOTH intent AND writing in Redis
    row = draft_queued!(ctx)
    owner_id = ctx.user["id"]

    stale_writing =
      %{"root_key" => row.root_key, "evidence_rev" => row.evidence_rev}
      |> CommaWeb.ProactiveLocalDocs.stage_writing(
        %{
          "anchor_type" => "desktop_note",
          "title" => "Stale Writing",
          "evidence_rev" => row.evidence_rev
        },
        ttl_ms: 900_000,
        now_ms: @t0
      )

    assert is_binary(stale_writing["context_token"])

    assert :ok =
             CommaWeb.ProactiveLocalDocs.stage_intent(
               owner_id,
               ctx.workspace.id,
               row.id,
               %{
                 "id" => row.id,
                 "root_key" => row.root_key,
                 "evidence_rev" => row.evidence_rev,
                 "context_token" => stale_writing["context_token"]
               },
               ttl_ms: 900_000,
               now_ms: @t0
             )

    assert %{status: 200, body: %{"draft_id" => row_id}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row.id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert row_id == row.id

    assert :not_found =
             CommaWeb.ProactiveLocalDocs.get_intent(owner_id, ctx.workspace.id, row.id, @t0)

    assert :error =
             CommaWeb.ProactiveLocalDocs.pop_writing(stale_writing, now_ms: @t0)

    # 2. Remote anchor background job failing with :stale_subject immediately deletes staged :docs in Redis
    other_key = "slack:acme/C0STALE99/1796900099.000100"

    Fake.update(:objects, fn objs ->
      Map.put(objs, other_key, %{
        "title" => "Stale Subject Thread",
        "complete" => true,
        "messages" => [
          msg("1796900099.000100", "UPM00001", "Please draft the release plan."),
          msg("1796900100.000200", "UOWNER01", "On it.")
        ]
      })
    end)

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", %{
               "workspace_id" => ctx.workspace.id,
               "anchor_type" => "slack",
               "anchor_key" => other_key,
               "device_id" => "mac-stale-docs",
               "auth_epoch" => 1,
               "client_ts" => @t0,
               "breakpoint_kind" => "idle_pause",
               "local_docs" => [
                 %{"name" => "release.md", "excerpt" => "Release checklist notes"}
               ]
             })

    stale_job = List.last(Fake.calls(:enqueue)).args
    assert is_binary(stale_job["context_token"])

    # Stage an untouched control :docs token at the exact same @t0 to prove deletion is active, not TTL/shape mismatch
    docs_base = Map.take(stale_job, ~w(root_key evidence_rev))

    control_args =
      CommaWeb.ProactiveLocalDocs.stage(
        docs_base,
        %{"local_docs" => [%{"name" => "control.md", "excerpt" => "Control checklist notes"}]},
        now_ms: @t0
      )

    assert is_binary(control_args["context_token"])

    # Refill 1 Slack token-bucket slot so read reaches sources.read -> :stale_subject
    advance(120_000)

    # Force :stale_subject on draft read (returned object subject differs from root.subject)
    Fake.update(:objects, fn objs ->
      Map.update!(objs, other_key, &Map.put(&1, "subject", "slack:TACME001:UOTHER99"))
    end)

    assert {:error, :stale_subject} = CommaWeb.ProactiveTr.draft(stale_job)

    # Deleted :docs key is gone at @t0 while untouched control :docs key is still readable at @t0
    refute Map.has_key?(
             CommaWeb.ProactiveLocalDocs.take(docs_base, stale_job, now_ms: @t0),
             "local_docs"
           )

    assert %{"local_docs" => [%{"name" => "control.md", "excerpt" => "Control checklist notes"}]} =
             CommaWeb.ProactiveLocalDocs.take(docs_base, control_args, now_ms: @t0)
  end

  test "R2-R6 P1-A: stage_intent_draft rejects stale epoch/eval.rev under lock and lets rev B background draft succeed",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 9_600
    })

    Fake.put(:prd, %{
      "title" => "Rev B Background Draft",
      "agreed_scope" => [%{"text" => "Rev B content.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    anchor_key = "desktop_note:" <> String.duplicate("e6", 16)

    req_a = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => anchor_key,
      "device_id" => "mac-r6-a",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Rev A Note",
        "text" => "Initial rev A text before reopen."
      }
    }

    # Rev A triggers and creates epoch A in Home
    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_a)

    job_a = List.last(Fake.calls(:enqueue)).args
    mail_key = SalixIM.MailInteraction.tr_key(job_a["root_key"])
    value_a = entry(ctx, mail_key)
    assert is_map(value_a)

    # Dismiss epoch A so rev B reopens with a brand-new epoch & eval.rev
    assert {:ok, _} =
             SalixIM.ConversationServer.mail_tr(ctx.group, home!(ctx), ctx.user["id"], %{
               "action" => "tr_dismiss",
               "key" => mail_key,
               "intent_epoch" => value_a["message_id"]
             })

    advance(5_000)

    req_b = %{
      req_a
      | "client_ts" => @t0 + 5_000,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Rev B Note",
          "text" => "Reopened rev B text with new scope."
        }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_b)

    job_b = List.last(Fake.calls(:enqueue)).args
    value_b = entry(ctx, mail_key)
    assert value_b["message_id"] != value_a["message_id"]
    assert job_b["evidence_rev"] != job_a["evidence_rev"]

    # Now stale rev A resumes and calls stage_intent_draft with old value_a -> must skip :evidence_changed
    {:ok, c, test_ports} =
      CommaWeb.ProactiveTr.Drafts.context(ctx.user, ctx.session, ctx.workspace.id)

    {:ok, scope} = CommaWeb.ProactiveTr.Drafts.scope(c, test_ports)
    {:ok, anchor} = Comma.ProactiveRootIdentity.anchor("desktop_note", anchor_key)
    {:ok, root} = CommaWeb.ProactiveTr.Drafts.root_for(scope, anchor)

    read_a = %{
      "anchor_type" => "desktop_note",
      "title" => "Rev A Note",
      "evidence_rev" => job_a["evidence_rev"],
      "messages" => [msg("note#1", ctx.user["id"], "Initial rev A text before reopen.")]
    }

    assert {:skip, :evidence_changed} =
             CommaWeb.ProactiveTr.Drafts.stage_intent_draft(
               scope,
               root,
               value_a,
               read_a,
               "prd",
               req_a["device_id"],
               @t0 + 900_000,
               test_ports
             )

    # Home must NOT have rev A's intent; running background job B succeeds and writes rev B draft
    assert get_in(entry(ctx, mail_key), ["tr", "intent"]) == nil

    assert {:ok, %EphemeralProactiveDraft{evidence_rev: rev_b}} =
             CommaWeb.ProactiveTr.draft(job_b)

    assert rev_b == job_b["evidence_rev"]
  end

  test "R2-R6 P1-B: draft_root preserves writing and snoozes 2s on unsettled lock busy or transient Redis unavailability",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "R6 Retryable Background PRD",
      "agreed_scope" => [%{"text" => "Survived short lock retry.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    owner_id = ctx.user["id"]

    # (i) stage_intent_draft holds lock without writing Home, then fails -> background snoozes 2s, preserves writing, succeeds on retry
    req_1 = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("f1", 16),
      "device_id" => "mac-r6-f1",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "Lock Busy Retry",
        "text" => "Background job must not drop writing if lock holder fails before writing Home."
      }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_1)

    job_1 = List.last(Fake.calls(:enqueue)).args

    {:ok, lock_tok} =
      CommaWeb.ProactiveLocalDocs.acquire_root_gen_flight(
        owner_id,
        ctx.workspace.id,
        job_1["root_key"],
        job_1["evidence_rev"]
      )

    try do
      assert {:snooze, 2} = CommaWeb.ProactiveTr.draft(job_1)
    after
      CommaWeb.ProactiveLocalDocs.release_root_gen_flight(
        owner_id,
        ctx.workspace.id,
        job_1["root_key"],
        job_1["evidence_rev"],
        lock_tok
      )
    end

    # After lock holder fails without writing Home intent, retry succeeds using preserved writing token!
    advance(2_000)

    assert {:ok, %EphemeralProactiveDraft{title: "R6 Retryable Background PRD"}} =
             CommaWeb.ProactiveTr.draft(job_1)

    # (ii) Redis lock service transiently unavailable -> snoozes 2s (< 60s TTL), recovers at +2s and succeeds
    req_2 = %{
      req_1
      | "anchor_key" => "desktop_note:" <> String.duplicate("f2", 16),
        "client_ts" => Fake.get(:now),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Redis Outage Retry",
          "text" => "Background job survives a brief Redis outage within writing TTL."
        }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_2)

    job_2 = List.last(Fake.calls(:enqueue)).args

    prev_redis = SystemsRuntime.get_env(:comma_web, :proactive_local_docs_redis, :__unset__)
    SystemsRuntime.put_env(:comma_web, :proactive_local_docs_redis, nil)

    try do
      assert {:snooze, 2} = CommaWeb.ProactiveTr.draft(job_2)
    after
      if prev_redis == :__unset__,
        do: SystemsRuntime.delete_env(:comma_web, :proactive_local_docs_redis),
        else: SystemsRuntime.put_env(:comma_web, :proactive_local_docs_redis, prev_redis)
    end

    advance(2_000)

    assert {:ok, %EphemeralProactiveDraft{title: "R6 Retryable Background PRD"}} =
             CommaWeb.ProactiveTr.draft(job_2)

    # (iii) ProactiveDraftWorker.perform passes {:snooze, 2} at attempt 6 within 60s TTL,
    # succeeds once at attempt 7 after unlock, drops writing at TTL <= 2s, and still caps remote anchors at attempt 6
    t3 = Fake.get(:now)

    req_3 = %{
      req_1
      | "anchor_key" => "desktop_note:" <> String.duplicate("f3", 16),
        "client_ts" => t3,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Worker Attempt 6 Lock Retry",
          "text" => "Worker must keep snoozing 2s past attempt 6 while within 60s writing TTL."
        }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_3)

    job_3 = List.last(Fake.calls(:enqueue)).args
    assert is_integer(job_3["local_writing_expires_at_ms"])

    {:ok, lock_tok_3} =
      CommaWeb.ProactiveLocalDocs.acquire_root_gen_flight(
        owner_id,
        ctx.workspace.id,
        job_3["root_key"],
        job_3["evidence_rev"]
      )

    llm_before_3 = length(Fake.calls(:llm))

    try do
      assert {:snooze, 2} =
               CommaWeb.ProactiveDraftWorker.perform(%Oban.Job{args: job_3, attempt: 6})

      assert length(Fake.calls(:llm)) == llm_before_3
    after
      CommaWeb.ProactiveLocalDocs.release_root_gen_flight(
        owner_id,
        ctx.workspace.id,
        job_3["root_key"],
        job_3["evidence_rev"],
        lock_tok_3
      )
    end

    advance(2_000)

    assert :ok = CommaWeb.ProactiveDraftWorker.perform(%Oban.Job{args: job_3, attempt: 7})
    assert length(Fake.calls(:llm)) == llm_before_3 + 1

    pg_count_3 =
      Repo.aggregate(
        from(d in EphemeralProactiveDraft,
          where:
            d.workspace_id == ^ctx.workspace.id and d.owner_user_id == ^owner_id and
              d.root_key == ^job_3["root_key"]
        ),
        :count
      )

    assert pg_count_3 == 1

    # Remaining TTL <= 2s -> attempt 6 returns :ok and deletes :writing
    t4 = Fake.get(:now)

    req_4 = %{
      req_1
      | "anchor_key" => "desktop_note:" <> String.duplicate("f4", 16),
        "client_ts" => t4,
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "Worker TTL Boundary Drop",
          "text" => "Worker stops snoozing and cleans writing once remaining TTL <= 2s."
        }
    }

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req_4)

    job_4 = List.last(Fake.calls(:enqueue)).args

    {:ok, lock_tok_4} =
      CommaWeb.ProactiveLocalDocs.acquire_root_gen_flight(
        owner_id,
        ctx.workspace.id,
        job_4["root_key"],
        job_4["evidence_rev"]
      )

    try do
      advance(58_000)

      assert :ok = CommaWeb.ProactiveDraftWorker.perform(%Oban.Job{args: job_4, attempt: 6})
      assert :error = CommaWeb.ProactiveLocalDocs.take_writing(job_4, now_ms: t4)
    after
      CommaWeb.ProactiveLocalDocs.release_root_gen_flight(
        owner_id,
        ctx.workspace.id,
        job_4["root_key"],
        job_4["evidence_rev"],
        lock_tok_4
      )
    end

    # Remote anchor (no local_writing_expires_at_ms) still caps at attempt 6 -> :ok
    advance(120_000)
    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    remote_job = List.last(Fake.calls(:enqueue)).args
    refute Map.has_key?(remote_job, "local_writing_expires_at_ms")

    at_remote = DateTime.from_unix!(Fake.get(:now) * 1000, :microsecond)

    Stream.repeatedly(fn ->
      Comma.ProactiveTrUsage.admit_read(
        owner_id,
        ctx.workspace.id,
        :draft,
        "ca_slack",
        "x",
        nil,
        at_remote
      )
    end)
    |> Enum.find(&(&1 != :ok))

    assert {:snooze, _} =
             CommaWeb.ProactiveDraftWorker.perform(%Oban.Job{args: remote_job, attempt: 5})

    assert :ok = CommaWeb.ProactiveDraftWorker.perform(%Oban.Job{args: remote_job, attempt: 6})
  end

  test "R2-C-b I3: all three zero-compensation divergences converge cleanly (missing PG row, dismiss orphan, Home rev ahead)",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 8_500
    })

    Fake.put(:prd, %{
      "title" => "Divergence Base PRD",
      "agreed_scope" => [%{"text" => "Initial scope.", "cites" => ["root#1796900000.000100"]}],
      "open_questions" => []
    })

    owner_id = ctx.user["id"]
    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)

    # --- (1) Home handle without PG row -> preview 404 draft_unavailable, draft_gone reopen converges ---
    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    job1 = List.last(Fake.calls(:enqueue)).args
    assert {:ok, row1} = CommaWeb.ProactiveTr.draft(job1)

    # Simulate PG COMMIT lost / row deleted while Home still holds tr.draft
    Repo.delete_all(from(d in EphemeralProactiveDraft, where: d.id == ^row1.id))

    assert %{status: 404, body: %{"error" => "draft_unavailable"}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row1.id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    # Substantive news reopens via draft_gone and drafts a fresh row
    advance(6 * 60_000)

    Fake.update(:objects, fn objects ->
      update_in(objects, [@root_key, "messages"], fn msgs ->
        msgs ++
          [msg("1796900000.000200", "U_PEER", "New substantive scope update after row loss.")]
      end)
    end)

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    job2 = List.last(Fake.calls(:enqueue)).args
    assert {:ok, row2} = CommaWeb.ProactiveTr.draft(job2)
    assert row2.id != row1.id

    # --- (2) Dismiss PG COMMIT failure leaves readable orphan -> hidden in list/preview, replaced on next epoch ---
    mail_key = row2.mail_key
    entry_before_dismiss = entry(ctx, mail_key)
    epoch_before_dismiss = entry_before_dismiss["message_id"]

    # Simulate Home tr_dismiss succeeded while PG COMMIT rolled back (PG row2 stays readable, Home drops tr.draft)
    assert {:ok, %{"transitioned" => true}} =
             CommaWeb.ProactiveTr.Home.mail_tr(c, %{
               "action" => "tr_dismiss",
               "key" => mail_key,
               "intent_epoch" => epoch_before_dismiss
             })

    # Orphan row2 is still readable in PG, but hidden from list_drafts and preview
    assert {:ok, _} =
             ProactiveDrafts.get_readable(
               row2.id,
               owner_id,
               ctx.workspace.id,
               DateTime.from_unix!(Fake.get(:now) * 1000, :microsecond)
             )

    assert %{status: 200, body: %{"drafts" => drafts_list}} =
             get(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}")

    refute Enum.any?(drafts_list, &(&1["draft_id"] == row2.id))

    assert %{status: 404, body: %{"error" => "draft_unavailable"}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row2.id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    # Next epoch write_draft replaces the unheld orphan via :replaces cleanly
    advance(35 * 60_000)

    Fake.update(:objects, fn objects ->
      update_in(objects, [@root_key, "messages"], fn msgs ->
        msgs ++
          [msg("1796900000.000300", "U_PEER", "Substantive reopen after dismiss orphan.")]
      end)
    end)

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    job3 = List.last(Fake.calls(:enqueue)).args
    assert {:ok, row3} = CommaWeb.ProactiveTr.draft(job3)
    assert row3.id != row2.id
    assert row3.draft_rev == 1
    assert get_in(entry(ctx, mail_key), ["tr", "draft", "draft_id"]) == row3.id

    # --- (3) Home rev ahead (A/2) vs PG (A/1) -> A/1 preview/claim/steer retry self-heals & save_ack works ---
    # Simulate tr_draft advanced Home to A/2 while PG COMMIT failed (PG stays at row3/rev 1)
    assert {:ok, _} =
             CommaWeb.ProactiveTr.Home.mail_tr(c, %{
               "action" => "tr_draft",
               "key" => mail_key,
               "intent_epoch" => row3.intent_epoch,
               "draft_id" => row3.id,
               "draft_rev" => 2,
               "evidence_rev" => row3.evidence_rev,
               "steer" => true
             })

    assert get_in(entry(ctx, mail_key), ["tr", "draft"]) == %{
             "draft_id" => row3.id,
             "draft_rev" => 2,
             "steered_rev" => 2
           }

    assert length(get_in(entry(ctx, mail_key), ["tr", "steered"])) == 1

    # A/1 preview and deliver_claim both succeed while Home is at A/2
    assert %{status: 200, body: %{"draft_id" => id3, "draft_rev" => 1}} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{row3.id}/preview?workspace_id=#{ctx.workspace.id}"
             )

    assert id3 == row3.id

    advance(6 * 60_000)

    assert %{
             status: 200,
             body: %{"ok" => true, "proposal" => %{"draft_id" => ^id3, "draft_rev" => 1}}
           } = trigger(ctx)

    # Retrying steer A/1 -> A/2 idempotently converges PG to A/2 without double-counting tr["steered"]
    Fake.put(:prd, %{
      "title" => "Steered Self-Healed PRD",
      "markdown" => "# Steered Self-Healed PRD\n\n- Converged rev 2. (`root#1796900000.000100`)\n"
    })

    assert %{status: 200, body: %{"draft_id" => ^id3, "draft_rev" => 2}} =
             post(ctx, "/v1/comma/proactive/drafts/#{row3.id}/steer", %{
               "workspace_id" => ctx.workspace.id,
               "draft_rev" => 1,
               "instruction" => "Tighten scope"
             })

    assert length(get_in(entry(ctx, mail_key), ["tr", "steered"])) == 1

    # Now advance Home to A/3 while PG stays at A/2, and verify save_ack (burn_after_save: true) succeeds for A/2!
    assert {:ok, _} =
             CommaWeb.ProactiveTr.Home.mail_tr(c, %{
               "action" => "tr_draft",
               "key" => mail_key,
               "intent_epoch" => row3.intent_epoch,
               "draft_id" => row3.id,
               "draft_rev" => 3,
               "evidence_rev" => row3.evidence_rev,
               "steer" => true
             })

    assert %{status: 200, body: %{"ok" => true, "burned" => true}} =
             post(ctx, "/v1/comma/proactive/proposals/#{URI.encode_www_form(mail_key)}/apply", %{
               "workspace_id" => ctx.workspace.id,
               "mode" => "save_local_ack",
               "lane" => "R",
               "intent_epoch" => row3.intent_epoch,
               "draft_id" => row3.id,
               "draft_rev" => 2,
               "burn_after_save" => true
             })

    refute ProactiveDrafts.for_root(ctx.workspace.id, owner_id, row3.root_key)
    assert get_in(entry(ctx, mail_key), ["tr", "saved"]) == row3.intent_epoch
  end

  test "R2-C-b I4: failed write_draft transaction (pre-DML and post-DML Home rollback) emits zero proactive_draft_ready broadcasts and leaks no body",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Uncommitted Draft",
      "agreed_scope" => [%{"text" => "Must never broadcast.", "cites" => ["root#note#1"]}],
      "open_questions" => []
    })

    owner_id = ctx.user["id"]
    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)
    events_topic = CommaWeb.ProactiveTr.events_topic(owner_id, ctx.workspace.id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, events_topic)
    on_exit(fn -> Phoenix.PubSub.unsubscribe(SalixWeb.PubSub, events_topic) end)

    # (a) Pre-DML rollback: profile reset generation bumped during LLM -> 409 profile_reset
    req1 = %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "desktop_note",
      "anchor_key" => "desktop_note:" <> String.duplicate("a4", 16),
      "device_id" => "mac-i4",
      "auth_epoch" => 1,
      "client_ts" => @t0,
      "breakpoint_kind" => "idle_pause",
      "on_demand_draft" => true,
      "local_writing" => %{
        "app_name" => "Notes",
        "title" => "I4 Fail Closed Pre-DML",
        "text" =>
          "Transaction rollback must emit zero proactive_draft_ready events and zero body."
      }
    }

    assert %{status: 200, body: %{"ok" => true, "proposal" => %{"draft_id" => d_id1}}} =
             post(ctx, "/v1/comma/proactive/anchor-trigger", req1)

    Fake.put(:during_llm, fn ->
      from(p in RecommendationProfile, where: p.id == ^ctx.profile.id)
      |> Repo.update_all(inc: [proactive_reset_generation: 1])
    end)

    res1 =
      get(ctx, "/v1/comma/proactive/drafts/#{d_id1}/preview?workspace_id=#{ctx.workspace.id}")

    Fake.put(:during_llm, nil)

    assert res1.status == 409
    assert res1.body["error"] == "profile_reset"
    refute Map.has_key?(res1.body, "body_markdown")
    refute Repo.get(EphemeralProactiveDraft, d_id1)

    # (b) Post-DML Home rollback: Home tr_dismiss runs during LLM so PG insert! executes first,
    # then commit_handle sees dismissed/missing intent and rolls back the PG DML -> 404 draft_unavailable
    req2 = %{
      req1
      | "anchor_key" => "desktop_note:" <> String.duplicate("a5", 16),
        "local_writing" => %{
          "app_name" => "Notes",
          "title" => "I4 Fail Closed Post-DML",
          "text" =>
            "Post-DML rollback via Home dismiss during LLM must roll back PG and emit zero broadcast."
        }
    }

    assert %{
             status: 200,
             body: %{
               "ok" => true,
               "proposal" => %{
                 "draft_id" => d_id2,
                 "key" => mail_key2,
                 "intent_epoch" => epoch2
               }
             }
           } = post(ctx, "/v1/comma/proactive/anchor-trigger", req2)

    Fake.put(:during_llm, fn ->
      {:ok, _} =
        CommaWeb.ProactiveTr.Home.mail_tr(c, %{
          "action" => "tr_dismiss",
          "key" => mail_key2,
          "intent_epoch" => epoch2
        })
    end)

    res2 =
      get(ctx, "/v1/comma/proactive/drafts/#{d_id2}/preview?workspace_id=#{ctx.workspace.id}")

    Fake.put(:during_llm, nil)

    assert res2.status == 404
    assert res2.body["error"] == "draft_unavailable"
    refute Map.has_key?(res2.body, "body_markdown")
    refute Repo.get(EphemeralProactiveDraft, d_id2)

    # Drain mailbox synchronously: zero {:proactive_draft_ready, _} broadcasts for either failed tx
    {:messages, msgs} = Process.info(self(), :messages)
    refute Enum.any?(msgs, &match?({:proactive_draft_ready, _}, &1))
  end

  test "R2-C-b P1-1: deliver_claim locked recheck rejects stale A/1 after concurrent steer to A/2 during reread",
       ctx do
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    on_exit(fn -> SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports) end)

    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Claim Race PRD",
      "agreed_scope" => [%{"text" => "Initial scope.", "cites" => ["root#1796900000.000100"]}],
      "open_questions" => []
    })

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    job = List.last(Fake.calls(:enqueue)).args
    assert {:ok, row} = CommaWeb.ProactiveTr.draft(job)
    assert row.draft_rev == 1

    # Hook reread during deliver_claim to steer row A/1 -> A/2 concurrently
    {:ok, steered_once} = Agent.start_link(fn -> false end)
    orig_read = prev_ports.sources.read

    hooked_read = fn kind, arg, scope ->
      result = orig_read.(kind, arg, scope)

      if Agent.get_and_update(steered_once, fn done -> {not done, true} end) do
        Fake.put(:prd, %{
          "title" => "Steered During Reread PRD",
          "markdown" =>
            "# Steered During Reread PRD\n\n- Updated rev 2. (`root#1796900000.000100`)\n"
        })

        assert %{status: 200, body: %{"draft_rev" => 2}} =
                 post(ctx, "/v1/comma/proactive/drafts/#{row.id}/steer", %{
                   "workspace_id" => ctx.workspace.id,
                   "draft_rev" => 1,
                   "instruction" => "Refine before claim finishes"
                 })
      end

      result
    end

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_tr_ports,
      put_in(prev_ports, [:sources, :read], hooked_read)
    )

    advance(6 * 60_000)

    # Stale A/1 deliver_claim must NOT deliver A/1 or write delivered_rev = 1
    assert %{status: 200, body: %{"ok" => false}} = trigger(ctx)
    refute get_in(entry(ctx, row.mail_key), ["tr", "delivered_rev"]) == 1

    # Restore read port and verify fresh A/2 can still be claimed cleanly
    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, prev_ports)
    advance(6 * 60_000)
    id = row.id

    assert %{
             status: 200,
             body: %{"ok" => true, "proposal" => %{"draft_id" => ^id, "draft_rev" => 2}}
           } = trigger(ctx)

    assert get_in(entry(ctx, row.mail_key), ["tr", "delivered_rev"]) == 2
  end

  test "R2-C-b P1-2: save_local_ack rejects mismatched intent_epoch with 409 for both burn_after_save true and false",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Save Ack Epoch PRD",
      "agreed_scope" => [%{"text" => "Verify epoch.", "cites" => ["root#1796900000.000100"]}],
      "open_questions" => []
    })

    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    job = List.last(Fake.calls(:enqueue)).args
    assert {:ok, row} = CommaWeb.ProactiveTr.draft(job)
    tr_before = get_in(entry(ctx, row.mail_key), ["tr"])

    for burn? <- [false, true] do
      assert %{status: 409, body: %{"error" => "intent_epoch_changed"}} =
               post(
                 ctx,
                 "/v1/comma/proactive/proposals/#{URI.encode_www_form(row.mail_key)}/apply",
                 %{
                   "workspace_id" => ctx.workspace.id,
                   "mode" => "save_local_ack",
                   "lane" => "R",
                   "intent_epoch" => "stale-epoch-mismatch",
                   "draft_id" => row.id,
                   "draft_rev" => row.draft_rev,
                   "burn_after_save" => burn?
                 }
               )

      assert Repo.get(EphemeralProactiveDraft, row.id) != nil
      assert get_in(entry(ctx, row.mail_key), ["tr"]) == tr_before
    end
  end

  test "R2-C-b P1-3: commit_steered passes draft_id CAS and rejects when A/1 is replaced by B/1 during steer LLM",
       ctx do
    Fake.put(:decide, %{
      pregate: {"escalate", 6_000},
      r: 9_300,
      t: 5_000,
      image: 0,
      demo: 0,
      reopen: 0
    })

    Fake.put(:prd, %{
      "title" => "Original Draft A",
      "agreed_scope" => [%{"text" => "Draft A scope.", "cites" => ["root#1796900000.000100"]}],
      "open_questions" => []
    })

    {:ok, c} = CommaWeb.ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)
    assert %{status: 200, body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    job = List.last(Fake.calls(:enqueue)).args
    assert {:ok, row_a} = CommaWeb.ProactiveTr.draft(job)
    assert row_a.draft_rev == 1

    {:ok, row_b_holder} = Agent.start_link(fn -> nil end)

    Fake.put(:prd, %{
      "title" => "Stale Steered A",
      "markdown" =>
        "# Stale Steered A\n\n- Should never overwrite B/1. (`root#1796900000.000100`)\n"
    })

    # During A/1's steer LLM call, withdraw A/1 and commit a brand-new B/1 on the same root & epoch
    Fake.put(:during_llm, fn ->
      Repo.delete_all(from(d in EphemeralProactiveDraft, where: d.id == ^row_a.id))

      {:ok, _} =
        CommaWeb.ProactiveTr.Home.mail_tr(c, %{
          "action" => "tr_withdraw",
          "key" => row_a.mail_key,
          "intent_epoch" => row_a.intent_epoch,
          "draft_id" => row_a.id
        })

      {:ok, row_b} =
        ProactiveDrafts.put(
          %{
            profile_id: ctx.profile.id,
            owner_user_id: ctx.user["id"],
            workspace_id: ctx.workspace.id,
            root_key: row_a.root_key,
            mail_key: row_a.mail_key,
            intent_epoch: row_a.intent_epoch,
            evidence_rev: row_a.evidence_rev,
            title: "Replacement Draft B",
            contributing_sources: row_a.contributing_sources,
            body_markdown: "# Replacement Draft B\n\n- Intact B/1 body.\n",
            artifact_kind: "prd"
          },
          DateTime.from_unix!(Fake.get(:now) * 1000, :microsecond),
          fn handle ->
            {:ok, _} =
              CommaWeb.ProactiveTr.Home.mail_tr(c, %{
                "action" => "tr_draft",
                "key" => row_a.mail_key,
                "intent_epoch" => row_a.intent_epoch,
                "draft_id" => handle.draft_id,
                "draft_rev" => handle.draft_rev,
                "evidence_rev" => row_a.evidence_rev
              })

            :ok
          end
        )

      Agent.update(row_b_holder, fn _ -> row_b end)
    end)

    res =
      post(ctx, "/v1/comma/proactive/drafts/#{row_a.id}/steer", %{
        "workspace_id" => ctx.workspace.id,
        "draft_rev" => 1,
        "instruction" => "Steer A while replaced by B"
      })

    Fake.put(:during_llm, nil)

    assert res.status == 409
    assert res.body["error"] == "draft_rev_changed"

    row_b = Agent.get(row_b_holder, & &1)
    assert row_b != nil and row_b.id != row_a.id

    persisted_b = Repo.get!(EphemeralProactiveDraft, row_b.id)
    assert persisted_b.draft_rev == 1
    assert persisted_b.body_markdown == "# Replacement Draft B\n\n- Intact B/1 body.\n"
    assert persisted_b.contributing_sources == row_a.contributing_sources
    assert get_in(entry(ctx, row_a.mail_key), ["tr", "steered"]) == nil
  end
end
