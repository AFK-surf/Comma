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
      llm: fn input, opts ->
        Fake.log(:llm, {input, opts})

        # Something happens while the model writes.
        case Fake.get(:during_llm) do
          hook when is_function(hook, 0) -> hook.()
          _ -> :ok
        end

        {:ok, Fake.get(:prd)}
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

    # @t0 is 22:40 in Tokyo: judged, observed, not shown.
    assert %{body: %{"ok" => false, "skipped_reason" => "quiet_hours"}} = trigger(ctx)
    assert {value, nil} = state.()
    refute value["tr"]["delivered"]

    # 09:05 in Tokyo: the same judgment reaches the owner without writing legacy spend arrays.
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

  test "only the off-and-on reset fences a draft; a notification level change does not", ctx do
    assert %{body: %{"ok" => true, "lane" => "R"}} = trigger(ctx)
    [%{args: job}] = Fake.calls(:enqueue)

    Fake.put(:during_llm, fn ->
      {:ok, _} =
        CommaWeb.Proactive.set_stillfail_notification_level(ctx.user, %{}, ctx.group, "all")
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
    assert {:ok, _} = CommaWeb.ProactiveLocalDocs.take_writing(job)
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
    done_topic = CommaWeb.ProactiveTr.Drafts.intent_done_topic(draft_id)

    wait_for_sub = fn wait_fn ->
      case Registry.lookup(SalixWeb.PubSub, done_topic) do
        [_ | _] -> :ok
        [] -> wait_fn.(wait_fn)
      end
    end

    wait_for_sub.(wait_for_sub)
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

    assert quota_body =~ "event: error\ndata: {\"error\":\"daily_budget_exhausted\"}\n\n"

    # Staged intent and writing are still intact in Redis!
    assert {:ok, %{"context_token" => quota_tok, "root_key" => q_rk, "evidence_rev" => q_rev}} =
             CommaWeb.ProactiveLocalDocs.get_intent(
               ctx.user["id"],
               ctx.workspace.id,
               quota_id,
               @t0
             )

    assert {:ok, _read} =
             CommaWeb.ProactiveLocalDocs.pop_writing(%{
               "root_key" => q_rk,
               "evidence_rev" => q_rev,
               "context_token" => quota_tok
             })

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

    assert exp_body =~ "event: error\ndata: {\"error\":\"draft_expired\"}\n\n"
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

    done_topic = CommaWeb.ProactiveTr.Drafts.intent_done_topic(demo_id)

    wait_for_sub = fn wait_fn ->
      case Registry.lookup(SalixWeb.PubSub, done_topic) do
        [_ | _] ->
          :ok

        [] ->
          :erlang.yield()
          wait_fn.(wait_fn)
      end
    end

    wait_for_sub.(wait_for_sub)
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

    assert slack_questions["r"]["instructions"] ==
             "The owner is responsible here. Has the discussion settled enough scope " <>
               "that a short PRD of what was decided would help the owner start now?"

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
    assert comparison_questions["r"]["instructions"] =~ "comparison table"
    refute comparison_questions["r"]["instructions"] =~ "short PRD"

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
    assert no_hint_questions["r"]["instructions"] =~ "short PRD"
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
             CommaWeb.ProactiveLocalDocs.pop_writing(%{
               "root_key" => exp_rk,
               "evidence_rev" => exp_rev,
               "context_token" => exp_tok
             })

    before_count = draft_usage_count.()

    assert %{status: 200, body: exp_body} =
             get(
               ctx,
               "/v1/comma/proactive/drafts/#{exp_id}/stream?workspace_id=#{ctx.workspace.id}"
             )

    assert exp_body =~ "event: error\ndata: {\"error\":\"draft_expired\"}\n\n"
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

    assert quota_body =~ "event: error\ndata: {\"error\":\"daily_budget_exhausted\"}\n\n"

    assert {:ok, %{"root_key" => q_rk, "evidence_rev" => q_rev, "context_token" => q_tok}} =
             CommaWeb.ProactiveLocalDocs.get_intent(owner_id, ctx.workspace.id, quota_id, @t0)

    assert {:ok, _read} =
             CommaWeb.ProactiveLocalDocs.pop_writing(%{
               "root_key" => q_rk,
               "evidence_rev" => q_rev,
               "context_token" => q_tok
             })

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
             CommaWeb.ProactiveLocalDocs.pop_writing(%{
               "root_key" => l_rk,
               "evidence_rev" => l_rev,
               "context_token" => l_tok
             })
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
end
