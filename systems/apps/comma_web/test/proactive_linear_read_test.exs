defmodule CommaWeb.ProactiveLinearReadTest do
  use SystemsClock.Case, async: false
  @moduletag :capture_log

  alias Comma.Data.{MemberSourceItem, RecommendationProfile, Workspace, WorkspaceMembership}
  alias Comma.{ProactiveRootIdentity, Repo}
  alias CommaWeb.{ProactiveAnchorRead, ProactiveTr}
  alias SalixStore.{Ids, ProactiveKernel}

  @anchor_key "linear:acme/ENG-42"

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    prev_http = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    on_exit(fn ->
      if is_nil(prev_http),
        do: SystemsRuntime.delete_env(:comma_web, :recommendation_oauth_http_options),
        else: SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options, prev_http)

      if is_nil(prev_s3),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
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

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "lin-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    ws_record =
      Repo.insert!(%Workspace{
        id: "wsp_lin_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_lin_#{tenant}",
        name: "Personal",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: ws_record.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    workspace = %{
      "id" => ws_record.id,
      "owner_user_id" => user["id"],
      "salix_tenant_id" => tenant,
      "default_group_id" => group,
      "router_agent_id" => router["agent_id"]
    }

    conn_id = "oauth_lin_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connection = %{
      "connection_id" => conn_id,
      "provider" => "linear",
      "tenant" => tenant,
      "status" => "active",
      "access_token" => "lin-member-token",
      "scopes" => ["read"],
      "comma_member" => %{"user_id" => user["id"], "workspace_id" => ws_record.id},
      "metadata" => %{
        "metadata" => %{"actor" => "user", "viewer_id" => "usr_1", "workspace_id" => "org_1"}
      }
    }

    :ok = SalixStore.OAuth.put(conn_id, connection)

    {:ok, binding, _} =
      Salix.Control.OAuthBindings.put(tenant, group, "linear", "linear", conn_id)

    source = %{
      "appId" => "linear",
      "appName" => "Linear",
      "label" => "Linear",
      "kind" => "managed_oauth",
      "enabled" => true,
      "connectionId" => binding["binding_id"]
    }

    profile =
      %RecommendationProfile{}
      |> RecommendationProfile.create_changeset(%{
        workspace_id: ws_record.id,
        user_id: user["id"],
        relevance_mode: "member",
        timezone: "UTC"
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(sources: [source])
      |> Repo.update!()

    {:ok, anchor} = ProactiveKernel.anchor_from_key("linear", @anchor_key)

    %{
      user: user,
      workspace: workspace,
      profile: profile,
      conn_id: conn_id,
      connection: connection,
      anchor: anchor
    }
  end

  defp scope(f) do
    grants = ProactiveTr.default_grants(f.workspace, f.user["id"], f.profile)

    %{
      owner_id: f.user["id"],
      workspace_id: f.workspace["id"],
      workspace: f.workspace,
      grants: grants
    }
  end

  defp stub_graphql(data) do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"data" => data})
    end)
  end

  defp issue_payload(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "iss_42",
        "identifier" => "ENG-42",
        "title" => "Invoice CSV export",
        "description" =>
          "Ship CSV export. Thread: https://acme.slack.com/archives/C0FEATURE1/p1796900000000100",
        "url" => "https://linear.app/acme/issue/ENG-42",
        "createdAt" => "2026-12-10T10:00:00Z",
        "updatedAt" => "2026-12-10T10:05:00Z",
        "state" => %{"type" => "started", "name" => "In Progress"},
        "creator" => %{"id" => "usr_2"},
        "assignee" => %{"id" => "usr_1"},
        "comments" => %{
          "nodes" => [
            %{
              "id" => "cmt_1",
              "body" => "Agreed, ship CSV only.",
              "createdAt" => "2026-12-10T10:06:00Z",
              "updatedAt" => "2026-12-10T10:06:00Z",
              "user" => %{"id" => "usr_1"},
              "botActor" => nil
            },
            %{
              "id" => "cmt_bot",
              "body" => "CI green",
              "createdAt" => "2026-12-10T10:07:00Z",
              "updatedAt" => "2026-12-10T10:07:00Z",
              "user" => nil,
              "botActor" => %{"id" => "bot_1"}
            }
          ],
          "pageInfo" => %{"hasNextPage" => false}
        }
      },
      overrides
    )
  end

  test "default_grants resolves linear, reads thread/edge cleanly without touching MemberSourceItems",
       f do
    sc = scope(f)
    assert %{subject: "linear:org_1:usr_1"} = sc.grants["linear"]

    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => "acme"},
      "issue" => issue_payload()
    })

    assert {:ok, body} = ProactiveAnchorRead.Provider.read(:thread, f.anchor, sc)
    assert body["subject"] == "linear:org_1:usr_1"
    assert body["title"] == "Invoice CSV export"
    assert body["complete"] == true
    assert body["state"] == "started"
    assert body["assignees"] == ["usr_1"]
    assert length(body["messages"]) == 3
    assert Enum.at(body["messages"], 2)["bot"] == true
    assert Repo.all(MemberSourceItem) == []

    # Edge read populates content, content_sha256, and back-referenced refs
    assert {:ok, edge} = ProactiveAnchorRead.Provider.read(:edge, f.anchor, sc)
    assert is_binary(edge["content"]) and edge["content"] =~ "Agreed, ship CSV only."
    assert is_binary(edge["content_sha256"])
    assert "slack:acme/C0FEATURE1/1796900000.000100" in edge["refs"]

    # Completed/canceled maps to "closed"
    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => "acme"},
      "issue" => issue_payload(%{"state" => %{"type" => "completed", "name" => "Done"}})
    })

    assert {:ok, %{"state" => "closed"}} =
             ProactiveAnchorRead.Provider.read(:thread, f.anchor, sc)
  end

  test "access check, org urlKey mismatch, and missing grant skip", f do
    sc = scope(f)

    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => "acme"},
      "issue" => %{"id" => "iss_42", "identifier" => "ENG-42"}
    })

    assert {:ok, %{"subject" => "linear:org_1:usr_1"}} =
             ProactiveAnchorRead.Provider.read(:access, f.anchor, sc)

    # Wrong workspace slug or missing urlKey -> denied (fail-closed)
    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => "other-org"},
      "issue" => %{"id" => "iss_42", "identifier" => "ENG-42"}
    })

    assert {:error, :denied} = ProactiveAnchorRead.Provider.read(:access, f.anchor, sc)

    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => nil},
      "issue" => %{"id" => "iss_42", "identifier" => "ENG-42"}
    })

    assert {:error, :denied} = ProactiveAnchorRead.Provider.read(:access, f.anchor, sc)

    # Missing/empty anchor workspace_slug -> denied (fail-closed)
    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => "acme"},
      "issue" => %{"id" => "iss_42", "identifier" => "ENG-42"}
    })

    assert {:error, :denied} =
             ProactiveAnchorRead.Provider.read(
               :access,
               Map.put(f.anchor, "workspace_slug", ""),
               sc
             )

    # Linear GraphQL Entity not found -> :denied; RATELIMITED -> :transient
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "errors" => [
          %{
            "message" => "Entity not found: Issue",
            "extensions" => %{"code" => "ENTITY_NOT_FOUND"}
          }
        ]
      })
    end)

    assert {:error, :denied} = ProactiveAnchorRead.Provider.read(:access, f.anchor, sc)

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "errors" => [
          %{"message" => "Rate limit exceeded", "extensions" => %{"code" => "RATELIMITED"}}
        ]
      })
    end)

    assert {:error, :transient} = ProactiveAnchorRead.Provider.read(:access, f.anchor, sc)

    # Disabled/missing grant -> :unsupported
    disabled_profile = %{f.profile | sources: [Map.put(hd(f.profile.sources), "enabled", false)]}
    grants = ProactiveTr.default_grants(f.workspace, f.user["id"], disabled_profile)
    assert grants == %{}

    assert {:error, :unsupported} =
             ProactiveAnchorRead.Provider.read(:thread, f.anchor, %{sc | grants: grants})
  end

  test "stale_subject rejected on live viewer/org drift or rebound OAuth connection", f do
    sc = scope(f)

    stub_graphql(%{
      "viewer" => %{"id" => "usr_other"},
      "organization" => %{"id" => "org_1", "urlKey" => "acme"},
      "issue" => issue_payload()
    })

    assert {:error, :stale_subject} = ProactiveAnchorRead.Provider.read(:thread, f.anchor, sc)

    # Rebound OAuth connection metadata before HTTP call -> :stale_subject
    rebound = put_in(f.connection, ["metadata", "metadata", "viewer_id"], "usr_999")
    :ok = SalixStore.OAuth.put(f.conn_id, rebound)

    assert {:error, :stale_subject} = ProactiveAnchorRead.Provider.read(:access, f.anchor, sc)
  end

  test "pagination truncation and >4000B human text clip mark complete: false", f do
    sc = scope(f)

    # hasNextPage: true -> complete: false
    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => "acme"},
      "issue" =>
        issue_payload(%{
          "comments" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => true}}
        })
    })

    assert {:ok, %{"complete" => false}} =
             ProactiveAnchorRead.Provider.read(:thread, f.anchor, sc)

    # >4000B human description -> clipped text, full sha256, complete: false
    long_desc = String.duplicate("a", 4_500)

    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => "acme"},
      "issue" => issue_payload(%{"description" => long_desc})
    })

    assert {:ok, %{"complete" => false, "messages" => [root_msg | _]}} =
             ProactiveAnchorRead.Provider.read(:thread, f.anchor, sc)

    assert byte_size(root_msg["text"]) == 4_000

    assert root_msg["text_sha256"] ==
             :crypto.hash(:sha256, long_desc) |> Base.encode16(case: :lower)

    # ProactiveRootIdentity + ProactiveAnchorRead.read/4 end-to-end with Linear root
    stub_graphql(%{
      "viewer" => %{"id" => "usr_1"},
      "organization" => %{"id" => "org_1", "urlKey" => "acme"},
      "issue" => issue_payload()
    })

    root =
      ProactiveRootIdentity.root(
        f.user["id"],
        f.workspace["id"],
        sc.grants["linear"].subject,
        f.anchor
      )

    assert {:ok, read} = ProactiveAnchorRead.read(sc, root, :none, %{})
    assert read["complete"] == true
    assert is_binary(read["evidence_rev"])
  end

  test "preview freshness reread fails closed on Linear forbidden/auth/mixed errors and allows stale snapshot only on pure transient errors",
       f do
    for {app, key, val} <- [
          {:comma_core, :proactivity_enabled, true},
          {:comma_core, :proactivity_lane_tr_enabled, true}
        ] do
      old = SystemsRuntime.get_env(app, key)
      SystemsRuntime.put_env(app, key, val)

      on_exit(fn ->
        if is_nil(old),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, old)
      end)
    end

    {:ok, session} = Comma.Accounts.create_session(f.user["id"])

    {:ok, ws, _ctx, home_id} =
      CommaWeb.HomeMail.context(f.user, session, f.workspace["default_group_id"])

    assert %{"linear" => %{subject: "linear:org_1:usr_1"}} =
             ProactiveTr.default_grants(ws, f.user["id"], f.profile)

    sc = scope(f)

    root =
      ProactiveRootIdentity.root(
        f.user["id"],
        f.workspace["id"],
        sc.grants["linear"].subject,
        f.anchor
      )

    mail_key = SalixIM.MailInteraction.tr_key(root.root_key)
    source_id = hd(f.profile.sources)["connectionId"]

    {:ok, entry} =
      SalixIM.ConversationServer.mail_tr(
        f.workspace["default_group_id"],
        home_id,
        f.user["id"],
        %{
          "action" => "tr_observe",
          "eval" => %{"lane" => "R", "r_bp" => 9_000, "t_bp" => 1_000},
          "draft_gone" => true,
          "key" => mail_key,
          "root_key" => root.root_key,
          "anchor" => @anchor_key,
          "title" => "Invoice CSV export",
          "source_url" => "https://linear.app/acme/issue/ENG-42",
          "evidence_rev" => "ev_1",
          "edges" => [],
          "reopen" => false
        }
      )

    intent_epoch = entry["message_id"]

    {:ok, row} =
      Comma.ProactiveDrafts.put(
        %{
          expected_reset_generation: f.profile.proactive_reset_generation,
          profile_id: f.profile.id,
          owner_user_id: f.user["id"],
          workspace_id: f.workspace["id"],
          root_key: root.root_key,
          mail_key: mail_key,
          intent_epoch: intent_epoch,
          evidence_rev: "ev_1",
          title: "Linear Draft",
          contributing_sources: [
            %{
              "source_id" => source_id,
              "toolkit" => "linear",
              "account_subject" => root.subject,
              "anchor_key" => @anchor_key,
              "label" => "ENG-42",
              "url" => "https://linear.app/acme/issue/ENG-42"
            }
          ],
          body_markdown: "SECRET LINEAR DRAFT",
          artifact_kind: "prd"
        },
        SystemsClock.utc_now(),
        fn handle ->
          {:ok, _} =
            SalixIM.ConversationServer.mail_tr(
              f.workspace["default_group_id"],
              home_id,
              f.user["id"],
              %{
                "action" => "tr_draft",
                "key" => mail_key,
                "intent_epoch" => intent_epoch,
                "draft_id" => handle.draft_id,
                "draft_rev" => handle.draft_rev,
                "evidence_rev" => "ev_1"
              }
            )

          :ok
        end
      )

    stub_access_then_reread_errors = fn errors ->
      counter = :counters.new(1, [])

      Req.Test.stub(__MODULE__, fn conn ->
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) == 1 do
          Req.Test.json(conn, %{
            "data" => %{
              "viewer" => %{"id" => "usr_1"},
              "organization" => %{"id" => "org_1", "urlKey" => "acme"},
              "issue" => %{"id" => "iss_42", "identifier" => "ENG-42"}
            }
          })
        else
          Req.Test.json(conn, %{"errors" => errors})
        end
      end)

      counter
    end

    # 1) extensions.type: "forbidden"
    # 2) extensions.type: "authentication error"
    # 3) mixed [FORBIDDEN, RATELIMITED]
    # 4) mixed [ENTITY_NOT_FOUND, TIMEOUT]
    denied_cases = [
      [%{"message" => "Access denied", "extensions" => %{"type" => "forbidden"}}],
      [%{"message" => "Token expired", "extensions" => %{"type" => "authentication error"}}],
      [
        %{"message" => "Denied", "extensions" => %{"code" => "FORBIDDEN"}},
        %{"message" => "Rate limit exceeded", "extensions" => %{"code" => "RATELIMITED"}}
      ],
      [
        %{"message" => "Missing", "extensions" => %{"code" => "ENTITY_NOT_FOUND"}},
        %{"message" => "Timed out", "extensions" => %{"code" => "TIMEOUT"}}
      ]
    ]

    for errors <- denied_cases do
      :ok = SalixStore.OAuth.put(f.conn_id, f.connection)
      counter = stub_access_then_reread_errors.(errors)

      assert {:error, :object_access_denied} =
               ProactiveTr.preview(f.user, session, row.id, f.workspace["id"])

      assert :counters.get(counter, 1) == 2
    end

    # Pure transient errors after access succeeds -> stale_unverified: true snapshot allowed
    for errors <- [
          [%{"message" => "Rate limit exceeded", "extensions" => %{"code" => "RATELIMITED"}}],
          [
            %{
              "message" => "Internal error",
              "extensions" => %{"code" => "INTERNAL_SERVER_ERROR"}
            }
          ]
        ] do
      :ok = SalixStore.OAuth.put(f.conn_id, f.connection)
      counter = stub_access_then_reread_errors.(errors)

      assert {:ok, %{stale_unverified: true, body_markdown: "SECRET LINEAR DRAFT"}} =
               ProactiveTr.preview(f.user, session, row.id, f.workspace["id"])

      assert :counters.get(counter, 1) >= 2
    end
  end
end
