defmodule CommaWeb.RecommendationMemberSourceTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  alias CommaWeb.{RecommendationMemberIdentity, RecommendationOAuthSource}
  alias CommaWeb.ProactiveAnchorRead.Provider
  alias Salix.Control.OAuthBindings

  setup do
    Req.Test.set_req_test_to_shared()
    previous = SystemsRuntime.get_env(:salix_store, :s3_backend)
    http = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    start_supervised!(SalixStore.S3.Fake)
    CommaWeb.SlackLocalMirror.clear_cache()
    CommaWeb.RecommendationLarkMemberSource.clear_cache()

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      CommaWeb.RecommendationLarkMemberSource.clear_cache()

      for {app, key, value} <- [
            {:salix_store, :s3_backend, previous},
            {:comma_web, :recommendation_oauth_http_options, http}
          ] do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    workspace = %{
      "id" => "workspace",
      "owner_user_id" => "user",
      "salix_tenant_id" => "tenant",
      "default_group_id" => "group"
    }

    connection = %{
      "connection_id" => "conn-1",
      "tenant" => "tenant",
      "provider" => "linear",
      "status" => "active",
      "access_token" => "member-token",
      "scopes" => ["read"],
      "comma_member" => %{"user_id" => "user", "workspace_id" => "workspace"},
      "metadata" => %{
        "metadata" => %{
          "actor" => "user",
          "viewer_id" => "viewer",
          "workspace_id" => "organization"
        }
      }
    }

    :ok = SalixStore.OAuth.put("conn-1", connection)
    {:ok, binding, nil} = OAuthBindings.put("tenant", "group", "linear", "linear", "conn-1")

    source = %{
      "appId" => "linear",
      "kind" => "managed_oauth",
      "connectionId" => binding["binding_id"]
    }

    %{workspace: workspace, source: source, connection: connection}
  end

  test "Slack directory reads one page with its cursor, and nothing without a grant", ctx do
    last = %{"data" => [], "next_cursor" => nil}
    assert {:ok, ^last} = CommaWeb.SlackDirectory.channels_page(ctx.workspace, "user", nil)
    assert {:ok, ^last} = CommaWeb.SlackDirectory.people_page(ctx.workspace, "user", nil)

    slack_source(ctx)

    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer member-token"]
      cursor = Plug.Conn.fetch_query_params(conn).query_params["cursor"]

      case {conn.request_path, cursor} do
        {"/api/conversations.list", nil} ->
          Req.Test.json(conn, %{
            "ok" => true,
            "channels" => [
              %{"id" => "C1", "name" => "alpha", "is_member" => true},
              %{"id" => "C3"}
            ],
            "response_metadata" => %{"next_cursor" => "next"}
          })

        {"/api/conversations.list", "next"} ->
          Req.Test.json(conn, %{
            "ok" => true,
            "channels" => [%{"id" => "C2", "name" => "zulu"}],
            "response_metadata" => %{"next_cursor" => ""}
          })

        {"/api/users.list", nil} ->
          Req.Test.json(conn, %{
            "ok" => true,
            "members" => [
              %{
                "id" => "U2",
                "name" => "zed",
                "profile" => %{
                  "display_name" => "Zed",
                  "image_48" => "https://avatars.slack-edge.com/zed_48.png"
                }
              },
              %{
                "id" => "U1",
                "name" => "amy",
                "profile" => %{"display_name" => "", "real_name" => "Amy Li"}
              },
              %{"id" => "U3", "name" => "gone", "deleted" => true},
              %{"id" => "U4", "name" => "claude", "is_bot" => true},
              %{"id" => "USLACKBOT", "name" => "slackbot"}
            ]
          })
      end
    end)

    assert {:ok,
            %{
              "data" => [
                %{"id" => "C1", "name" => "alpha", "member" => true, "team_id" => "TWORKSPACE"}
              ],
              "next_cursor" => "next"
            }} = CommaWeb.SlackDirectory.channels_page(ctx.workspace, "user", nil)

    assert {:ok,
            %{
              "data" => [%{"id" => "C2", "member" => false}],
              "next_cursor" => nil
            }} = CommaWeb.SlackDirectory.channels_page(ctx.workspace, "user", "next")

    assert {:ok,
            %{
              "data" => [
                %{"id" => "U2", "name" => "Zed", "handle" => "zed", "avatar_ref" => "v1." <> _},
                %{"id" => "U1", "name" => "Amy Li", "handle" => "amy"},
                %{"id" => "U4", "name" => "claude", "handle" => "claude"}
              ],
              "next_cursor" => nil
            }} = CommaWeb.SlackDirectory.people_page(ctx.workspace, "user", nil)

    assert {:ok, ^last} =
             CommaWeb.SlackDirectory.channels_page(ctx.workspace, "someone-else", nil)
  end

  test "Slack directory reads a channel's members by id with their cursor", ctx do
    slack_source(ctx)

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/api/conversations.members"
      params = Plug.Conn.fetch_query_params(conn).query_params
      assert params["channel"] == "C1"
      assert params["cursor"] == "next"

      Req.Test.json(conn, %{
        "ok" => true,
        "members" => ["U1", "U2"],
        "response_metadata" => %{"next_cursor" => "after"}
      })
    end)

    assert {:ok, %{"data" => ["U1", "U2"], "next_cursor" => "after"}} =
             CommaWeb.SlackDirectory.channel_members_page(ctx.workspace, "user", "C1", "next")
  end

  test "Slack directory fails a page Slack refuses", ctx do
    slack_source(ctx)
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 403, ""))

    assert {:error, {:unavailable, _}} =
             CommaWeb.SlackDirectory.channels_page(ctx.workspace, "user", nil)
  end

  defp tr_scope(ctx, toolkit, source) do
    {:ok, identity} = RecommendationMemberIdentity.resolve(ctx.workspace, "user", source)

    grant = %{
      source: source,
      identity: identity,
      subject: Comma.ProactiveRootIdentity.subject(toolkit, identity)
    }

    %{
      workspace: ctx.workspace,
      owner_id: "user",
      workspace_id: "workspace",
      grants: %{toolkit => grant}
    }
  end

  test "a desktop T/R read decodes GitHub comment lists, empty or not, into a cited PRD", ctx do
    source = Map.put(github_source(ctx), "enabled", true)
    scope = tr_scope(ctx, "github", source)
    {:ok, anchor} = SalixStore.ProactiveKernel.anchor("https://github.com/acme/app/issues/7")

    root =
      Comma.ProactiveRootIdentity.root(
        "user",
        "workspace",
        scope.grants["github"].subject,
        anchor
      )

    {:ok, comments} = Agent.start_link(fn -> [] end)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/repos/acme/app/issues/7" ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/issues/7",
            "title" => "Bulk export",
            "state" => "open",
            "body" => "A) CSV export B) scheduled email",
            "user" => %{"id" => 7, "type" => "User"},
            "comments" => length(Agent.get(comments, & &1)),
            "assignees" => [%{"id" => 42}]
          })

        "/repos/acme/app/issues/7/comments" ->
          Req.Test.json(conn, Agent.get(comments, & &1))
      end
    end)

    assert {:ok, read} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
    assert [%{"id" => "issue-7"}] = read["messages"]
    assert read["complete"] and read["assignees"] == ["42"]

    Agent.update(comments, fn _ ->
      [
        %{
          "id" => 501,
          "body" => "Decision: ship only A (CSV). B moves to next quarter.",
          "user" => %{"id" => 9, "type" => "User"},
          "updated_at" => "2026-12-10T09:00:00Z"
        }
      ]
    end)

    assert {:ok, read} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
    assert Enum.map(read["messages"], & &1["id"]) == ["issue-7", "501"]

    answer = %{
      "title" => "Bulk export: CSV",
      "abstain" => false,
      "verbatim_facts" => [%{"text" => "The goal is A and B.", "cites" => ["root#issue-7"]}],
      "agreed_scope" => [%{"text" => "Ship A: CSV export.", "cites" => ["root#501"]}],
      "deferred" => [%{"text" => "B: scheduled email next quarter.", "cites" => ["root#501"]}],
      "open_questions" => []
    }

    assert {:ok, prd} =
             CommaWeb.ProactivePrd.generate(read, fn _input, _opts -> {:ok, answer} end)

    assert prd.markdown =~ "https://github.com/acme/app/issues/7#issuecomment-501"
    [_, deferred] = String.split(prd.markdown, "## Deferred\n")
    assert deferred =~ "scheduled email"
  end

  test "a person's text past the prompt cut still changes the evidence and blocks delivery; a bot's does not",
       ctx do
    source = Map.put(github_source(ctx), "enabled", true)
    scope = tr_scope(ctx, "github", source)
    {:ok, anchor} = SalixStore.ProactiveKernel.anchor("https://github.com/acme/app/issues/8")

    root =
      Comma.ProactiveRootIdentity.root(
        "user",
        "workspace",
        scope.grants["github"].subject,
        anchor
      )

    long = String.duplicate("范围决定：只做 CSV 导出。", 400)
    {:ok, comments} = Agent.start_link(fn -> [] end)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/repos/acme/app/issues/8" ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/issues/8",
            "title" => "Export",
            "state" => "open",
            "body" => "Scope?",
            "user" => %{"id" => 7, "type" => "User"},
            "comments" => 1
          })

        "/repos/acme/app/issues/8/comments" ->
          Req.Test.json(conn, Agent.get(comments, & &1))
      end
    end)

    comment = fn body, type ->
      [%{"id" => 601, "body" => body, "user" => %{"id" => 9, "type" => type}}]
    end

    Agent.update(comments, fn _ -> comment.(long, "User") end)
    assert byte_size(long) > 4_000
    assert {:ok, first} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
    refute first["complete"]

    # Only the tail past the 4,000-byte cut changes.
    Agent.update(comments, fn _ -> comment.(long <> "延期", "User") end)
    assert {:ok, second} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
    refute second["evidence_rev"] == first["evidence_rev"]

    row = %{contributing_sources: [], evidence_rev: first["evidence_rev"]}
    assert CommaWeb.ProactiveAnchorRead.verdict_against_draft(second, row) == {:ok, :incomplete}

    # A long bot log does not make a whole issue incomplete.
    Agent.update(comments, fn _ -> comment.(String.duplicate("ci log line\n", 600), "Bot") end)

    assert {:ok, %{"complete" => true}} =
             CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
  end

  test "a cut comment on a linked GitHub edge still changes the Slack root's evidence", ctx do
    slack = tr_scope(ctx, "slack", Map.put(slack_source(ctx), "enabled", true))
    github = tr_scope(ctx, "github", Map.put(github_source(ctx), "enabled", true))
    scope = %{slack | grants: Map.merge(slack.grants, github.grants)}

    {:ok, anchor} =
      SalixStore.ProactiveKernel.anchor(
        "https://acme.slack.com/archives/C0FEATURE1/p1796900000000100"
      )

    root =
      Comma.ProactiveRootIdentity.root("user", "workspace", scope.grants["slack"].subject, anchor)

    long = String.duplicate("范围决定：只做 CSV 导出。", 400)
    {:ok, tail} = Agent.start_link(fn -> "" end)

    Req.Test.stub(__MODULE__, fn conn ->
      cond do
        String.ends_with?(conn.request_path, "/auth.test") ->
          Req.Test.json(conn, %{
            "ok" => true,
            "url" => "https://acme.slack.com/",
            "team_id" => "TWORKSPACE"
          })

        String.ends_with?(conn.request_path, "/conversations.replies") ->
          Req.Test.json(conn, %{
            "ok" => true,
            "has_more" => false,
            "messages" => [
              %{
                "ts" => "1796900000.000100",
                "user" => "UMEMBER",
                "text" => "Scope in https://github.com/acme/app/issues/9"
              }
            ]
          })

        conn.request_path == "/repos/acme/app/issues/9" ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/issues/9",
            "title" => "Export",
            "state" => "open",
            "body" => "Scope?",
            "user" => %{"id" => 7, "type" => "User"},
            "comments" => 1
          })

        conn.request_path == "/repos/acme/app/issues/9/comments" ->
          Req.Test.json(conn, [
            %{
              "id" => 701,
              "body" => long <> Agent.get(tail, & &1),
              "user" => %{"id" => 9, "type" => "User"}
            }
          ])
      end
    end)

    assert {:ok, first} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
    assert [%{"key" => "github:acme/app/issues/9", "complete" => false}] = first["edges"]
    refute first["complete"]

    Agent.update(tail, fn _ -> "延期" end)
    assert {:ok, second} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
    refute second["evidence_rev"] == first["evidence_rev"]
  end

  test "a desktop T/R Slack read is live with the member token and complete only on has_more false",
       ctx do
    source = Map.put(slack_source(ctx), "enabled", true)
    scope = tr_scope(ctx, "slack", source)

    {:ok, anchor} =
      SalixStore.ProactiveKernel.anchor(
        "https://acme.slack.com/archives/C0FEATURE1/p1796900000000100"
      )

    root =
      Comma.ProactiveRootIdentity.root("user", "workspace", scope.grants["slack"].subject, anchor)

    {:ok, page} = Agent.start_link(fn -> %{host: "acme", has_more: :missing} end)
    live = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      %{host: host, has_more: has_more} = Agent.get(page, & &1)

      cond do
        String.ends_with?(conn.request_path, "/auth.test") ->
          Req.Test.json(conn, %{
            "ok" => true,
            "url" => "https://#{host}.slack.com/",
            "team_id" => "TWORKSPACE"
          })

        String.ends_with?(conn.request_path, "/conversations.replies") ->
          :atomics.add(live, 1, 1)

          body = %{
            "ok" => true,
            "messages" => [%{"ts" => "1796900000.000100", "user" => "UMEMBER", "text" => "Goal"}]
          }

          Req.Test.json(
            conn,
            if(has_more == :missing, do: body, else: Map.put(body, "has_more", has_more))
          )
      end
    end)

    assert {:ok, %{"complete" => false}} =
             CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})

    Agent.update(page, &%{&1 | has_more: true})

    assert {:ok, %{"complete" => false}} =
             CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})

    Agent.update(page, &%{&1 | has_more: false})

    assert {:ok, %{"complete" => true}} =
             CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})

    assert :atomics.get(live, 1) == 3

    # The member's token belongs to another Slack workspace host: refused.
    Agent.update(page, &%{&1 | host: "globex"})
    assert {:error, :denied} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
  end

  test "Outlook collected resource ids follow only exact admitted URLs" do
    mail_url = "https://outlook.office.com/mail/id/AAMk1"
    event_url = "https://outlook.office.com/calendar/item/AAEv1"

    fact = %{
      "toolkit" => "outlook",
      "data" => %{
        "messages" => [%{"webUrl" => mail_url, "messageId" => "AAMk1"}],
        "items" => [%{"webUrl" => event_url, "id" => "AAEv1"}]
      }
    }

    assert CommaWeb.MemberSourceIngest.provider_ids(fact, mail_url) == %{"messageId" => "AAMk1"}
    assert CommaWeb.MemberSourceIngest.provider_ids(fact, event_url) == %{"eventId" => "AAEv1"}
    assert CommaWeb.MemberSourceIngest.provider_ids(fact, event_url <> "?other=true") == %{}
    assert CommaWeb.MemberSourceIngest.provider_ids(fact, mail_url <> "?other=true") == %{}
  end

  test "Slack reads member relationships with the managed user token and rejects a different workspace",
       ctx do
    source = slack_source(ctx)

    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer member-token"]

      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          assert conn.query_params["count"] in ["40", "100"]
          assert conn.query_params["page"] == "1"

          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => %{
              "matches" => [
                %{
                  "text" => "<@UMEMBER> please review with <@UGONE>",
                  "user" => "UOTHER",
                  "ts" => "1.000001",
                  "permalink" => "https://workspace.slack.com/archives/C1/p1000001"
                }
              ]
            }
          })

        "/api/users.info" ->
          case conn.query_params["user"] do
            "UMEMBER" ->
              Req.Test.json(conn, %{
                "ok" => true,
                "user" => %{"name" => "member", "profile" => %{"display_name" => "Zanwei"}}
              })

            "UOTHER" ->
              Req.Test.json(conn, %{
                "ok" => true,
                "user" => %{
                  "name" => "other",
                  "profile" => %{
                    "display_name" => "Other",
                    "image_72" => "https://avatars.slack-edge.com/2026-12-01/uother_72.png"
                  }
                }
              })

            "UGONE" ->
              Req.Test.json(conn, %{"ok" => false, "error" => "user_not_found"})
          end

        "/api/conversations.info" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "channel" => %{
              "id" => "C1",
              "name" => "eng",
              "is_channel" => true,
              "is_private" => false
            }
          })
      end
    end)

    assert {:ok, %{"messages" => %{"matches" => [item]}}, identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    assert item["memberRelation"] == "mentioned_you"
    assert item["channelName"] == "eng"
    assert item["userNames"] == %{"UMEMBER" => "Zanwei"}
    # The quote names a mentioned person; one Slack cannot name stays an ID.
    assert item["quote"]["lines"] == ["<@UMEMBER|Zanwei> please review with <@UGONE>"]
    assert is_binary(item["quote"]["authorAvatarRef"])
    assert identity["provider_workspace_id"] == "TWORKSPACE"

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TOTHER"})

        "/api/search.messages" ->
          flunk("identity mismatch must stop before message reads")
      end
    end)

    assert {:error, :member_source_identity_mismatch} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)
  end

  test "Slack own messages carry the thread each answered, read with the managed user token",
       ctx do
    source = slack_source(ctx)

    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer member-token"]

      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user_id" => "UMEMBER",
            "team_id" => "TWORKSPACE",
            "user" => "member"
          })

        "/api/search.messages" ->
          assert conn.query_params["query"] =~ ~r/^from:<@UMEMBER> after:/

          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => %{
              "matches" => [
                %{
                  "text" => "Renewed the token",
                  "user" => "UMEMBER",
                  "ts" => "2.000001",
                  "channel" => %{"id" => "C1", "name" => "alerts"},
                  "permalink" =>
                    "https://workspace.slack.com/archives/C1/p2000001?thread_ts=1.000001&cid=C1"
                },
                %{
                  "text" => "Not mine",
                  "user" => "UOTHER",
                  "ts" => "3.000001",
                  "permalink" => "https://workspace.slack.com/archives/C1/p3000001"
                }
              ]
            }
          })

        "/api/conversations.info" ->
          assert conn.query_params["channel"] == "C1"

          Req.Test.json(conn, %{
            "ok" => true,
            "channel" => %{
              "id" => "C1",
              "name" => "alerts",
              "is_channel" => true,
              "is_private" => false
            }
          })

        "/api/conversations.replies" ->
          assert %{"channel" => "C1", "ts" => "1.000001"} = conn.query_params

          # The portrait reads the thread's start; open threads read on.
          Req.Test.json(conn, %{
            "ok" => true,
            "messages" =>
              Enum.take(
                [
                  %{"ts" => "1.000001", "user" => "UOTHER", "text" => "Patrol failed: 401 token"},
                  %{"ts" => "2.000001", "user" => "UMEMBER", "text" => "Renewed the token"},
                  %{
                    "ts" => "2.500001",
                    "user" => "UOTHER",
                    "text" => "Confirmed, patrol is green"
                  }
                ],
                String.to_integer(conn.query_params["limit"])
              )
          })
      end
    end)

    assert {:ok, [own], %{"handle" => "member", "provider_user_id" => "UMEMBER"}} =
             RecommendationOAuthSource.own_slack_messages(ctx.workspace, "user", source)

    assert own["public"]
    assert own["text"] == "Renewed the token"
    assert own["thread"] == "Patrol failed: 401 token"
    assert own["channel"] == "alerts"
    refute Map.has_key?(own, "replies")

    # With replies, a message carries the thread's later messages.
    assert {:ok, [own], _subject} =
             RecommendationOAuthSource.own_slack_messages(
               ctx.workspace,
               "user",
               source,
               CommaWeb.RecommendationMemberRead.deadline(),
               replies: true
             )

    assert own["thread"] == "Patrol failed: 401 token"
    assert own["replies"] == [%{"from" => "other", "text" => "Confirmed, patrol is green"}]
  end

  test "Slack thread news reads each tracked thread after its last check", ctx do
    source = slack_source(ctx)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/conversations.replies" ->
          assert %{"channel" => "C1", "ts" => "1.000001", "oldest" => "2.000001"} =
                   conn.query_params

          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => [
              %{"ts" => "1.000001", "user" => "UOTHER", "text" => "Patrol failed"},
              %{"ts" => "3.000001", "user" => "UOTHER", "text" => "Rotated, all green"}
            ]
          })
      end
    end)

    assert {:ok,
            %{"t1" => [%{"ts" => "3.000001", "from" => "other", "text" => "Rotated, all green"}]}} =
             RecommendationOAuthSource.slack_thread_news(ctx.workspace, "user", source, %{
               "t1" => {"C1", "1.000001", "2.000001"}
             })
  end

  test "a handoff reads its matter's GitHub run with the member's managed grant", ctx do
    source = Map.put(github_source(ctx), "enabled", true)

    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer member-token"]
      assert conn.request_path == "/repos/acme/board/actions/runs/7"

      Req.Test.json(conn, %{
        "html_url" => "https://github.com/acme/board/actions/runs/7",
        "status" => "completed",
        "conclusion" => "success",
        "run_attempt" => 2
      })
    end)

    matter = %{
      "url" => "https://acme.slack.com/archives/C1/p100",
      "excerpt" => "Run: <https://github.com/acme/board/actions/runs/7>"
    }

    assert [%{"kind" => "github_actions_run", "conclusion" => "success", "attempt" => 2}] =
             CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter)
  end

  test "ProactiveEvidence.linked/5 with web: false skips web unfurling and short-circuits without grants",
       ctx do
    matter = %{
      "toolkit" => "slack",
      "url" => "https://acme.slack.com/archives/C1/p100",
      "excerpt" =>
        "Check https://github.com/acme/app/pull/42 and https://blog.example.com/release-notes"
    }

    web_targets = CommaWeb.ProactiveEvidence.targets(matter, web: true)

    assert Enum.any?(
             web_targets,
             &match?({:web, "https://blog.example.com/release-notes", _}, &1)
           )

    no_web_targets = CommaWeb.ProactiveEvidence.targets(matter, web: false)
    refute Enum.any?(no_web_targets, &match?({:web, _, _}, &1))
    assert Enum.any?(no_web_targets, &match?({:github, _, :issue}, &1))

    # No enabled GitHub/Slack managed_oauth source -> returns [] with zero HTTP calls.
    assert [] == CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [], matter, web: false)

    source = Map.put(github_source(ctx), "enabled", true)

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/repos/acme/app/pulls/42"

      Req.Test.json(conn, %{
        "html_url" => "https://github.com/acme/app/pull/42",
        "title" => "Simplify UI",
        "state" => "closed",
        "merged" => true,
        "merged_at" => "2026-12-04T19:42:18Z"
      })
    end)

    assert [
             %{
               "kind" => "github_pull_request",
               "state" => "closed",
               "merged" => true,
               "merged_at" => "2026-12-04T19:42:18Z"
             }
           ] =
             CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter,
               web: false,
               deadline: CommaWeb.RecommendationMemberRead.deadline(5_000)
             )
  end

  test "ProactiveEvidence.linked/5 forwards retry: false to stop after one transient failure",
       ctx do
    matter = %{
      "toolkit" => "github",
      "url" => "https://github.com/acme/app/pull/43",
      "excerpt" => "Review PR"
    }

    source = Map.put(github_source(ctx), "enabled", true)
    attempts = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      :atomics.add(attempts, 1, 1)
      Plug.Conn.send_resp(conn, 503, "unavailable")
    end)

    assert [] ==
             CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter,
               web: false,
               retry: false,
               deadline: CommaWeb.RecommendationMemberRead.deadline(5_000)
             )

    assert :atomics.get(attempts, 1) == 1
  end

  test "ProactiveEvidence.changed_entries/2 returns only new or materially changed live entries" do
    pr_open = %{
      "kind" => "github_pull_request",
      "url" => "https://github.com/acme/app/pull/680",
      "state" => "open",
      "merged" => false,
      "draft" => false,
      "updated_at" => "2026-12-17T10:39:00Z"
    }

    pr_bumped = Map.put(pr_open, "updated_at", "2026-12-17T10:40:00Z")

    pr_merged =
      Map.merge(pr_open, %{
        "state" => "closed",
        "merged" => true,
        "merged_at" => "2026-12-17T10:40:51Z"
      })

    run_pending = %{
      "kind" => "github_actions_run",
      "url" => "https://github.com/acme/app/actions/runs/9",
      "status" => "in_progress",
      "conclusion" => nil,
      "attempt" => 1
    }

    run_done = Map.merge(run_pending, %{"status" => "completed", "conclusion" => "success"})

    channel_before = %{
      "kind" => "slack_channel_after",
      "messages" => 1,
      "owner_replied" => false,
      "before" => [%{"ts" => "0", "text" => "earlier", "from" => "U1"}],
      "first" => [%{"ts" => "1", "text" => "ping", "from" => "U1"}]
    }

    channel_renamed = %{
      channel_before
      | "before" => nil,
        "first" => [%{"ts" => "1", "text" => "ping", "from" => "Alice"}]
    }

    channel_answered = %{
      channel_before
      | "messages" => 2,
        "first" => [
          %{"ts" => "1", "text" => "ping", "from" => "Alice"},
          %{"ts" => "2", "text" => "yes", "from" => "Bob"}
        ]
    }

    thread_before = %{
      "kind" => "slack_thread",
      "replies" => 0,
      "owner_replied" => false,
      "owner_in_thread" => false,
      "latest" => [%{"ts" => "10", "text" => "q", "from" => "Alice"}]
    }

    thread_replied = %{
      thread_before
      | "replies" => 1,
        "owner_replied" => true,
        "owner_in_thread" => true,
        "latest" => [
          %{"ts" => "10", "text" => "q", "from" => "Alice"},
          %{"ts" => "11", "text" => "done", "from" => "Owner"}
        ]
    }

    assert [] ==
             CommaWeb.ProactiveEvidence.changed_entries(
               [pr_open, run_pending, channel_before],
               [pr_bumped, channel_renamed]
             )

    assert [] == CommaWeb.ProactiveEvidence.changed_entries([pr_open], [])
    assert [] == CommaWeb.ProactiveEvidence.changed_entries(nil, [pr_merged])

    assert [^pr_merged, ^run_done, ^channel_answered, ^thread_replied] =
             CommaWeb.ProactiveEvidence.changed_entries(
               [pr_open, run_pending, channel_before, thread_before],
               [pr_merged, run_done, channel_answered, thread_replied]
             )

    # Draft flip, owner_replied-only flip, and newly readable entry absent from previous.
    pr_draft = Map.put(pr_open, "draft", true)
    thread_owner_only = Map.put(thread_before, "owner_replied", true)
    pr_new = Map.put(pr_open, "url", "https://github.com/acme/app/pull/681")

    assert [^pr_draft, ^thread_owner_only, ^pr_new] =
             CommaWeb.ProactiveEvidence.changed_entries(
               [pr_open, thread_before],
               [pr_draft, thread_owner_only, pr_new]
             )
  end

  test "ProactiveEvidence.linked/5 with strict_channel_after skips a Slack target whose narrow window fails while keeping sibling PRs",
       ctx do
    gh_source = Map.put(github_source(ctx), "enabled", true)
    sl_source = Map.put(slack_source(ctx), "enabled", true)

    matter = %{
      "toolkit" => "slack",
      "url" => "https://acme.slack.com/archives/C12345678/p1795000000000000",
      "excerpt" => "Please look at https://github.com/acme/app/pull/680"
    }

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      cond do
        conn.request_path == "/repos/acme/app/pulls/680" ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/pull/680",
            "title" => "PR #680",
            "state" => "closed",
            "merged" => true
          })

        conn.query_params["latest"] == "1795003600" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "has_more" => true,
            "messages" => [
              %{"ts" => "1795003500.000100", "user" => "UOTHER", "text" => "later chatter"}
            ]
          })

        conn.query_params["latest"] == "1795000600" ->
          Plug.Conn.send_resp(conn, 503, "unavailable")

        true ->
          Req.Test.json(conn, %{"ok" => true, "messages" => []})
      end
    end)

    # Default (initial screening): preserves partial tail fallback alongside PR.
    fallback =
      CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [gh_source, sl_source], matter,
        web: false,
        retry: false
      )

    assert Enum.any?(fallback, &(&1["kind"] == "slack_channel_after" and &1["truncated"] == true))
    assert Enum.any?(fallback, &(&1["kind"] == "github_pull_request" and &1["merged"] == true))

    # strict_channel_after: skips incomplete Slack target so only the merged PR remains.
    strict =
      CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [gh_source, sl_source], matter,
        web: false,
        retry: false,
        strict_channel_after: true
      )

    assert [%{"kind" => "github_pull_request", "merged" => true}] = strict
  end

  test "ProactiveEvidence.linked/5 reads conversations.replies for top-level Slack posts, detects thread changes, and honors strict_channel_after",
       ctx do
    gh_source = Map.put(github_source(ctx), "enabled", true)
    sl_source = Map.put(slack_source(ctx), "enabled", true)

    matter = %{
      "toolkit" => "slack",
      "recipient" => "UOWNER",
      "url" => "https://acme.slack.com/archives/C12345678/p1795000000000000",
      "excerpt" => "Please review https://github.com/acme/app/pull/681"
    }

    reply_state = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      cond do
        conn.request_path == "/repos/acme/app/pulls/681" ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/pull/681",
            "title" => "PR #681",
            "state" => "open",
            "merged" => false
          })

        conn.request_path == "/api/conversations.history" ->
          Req.Test.json(conn, %{"ok" => true, "messages" => []})

        conn.request_path == "/api/conversations.replies" ->
          case :atomics.get(reply_state, 1) do
            0 ->
              Req.Test.json(conn, %{
                "ok" => true,
                "messages" => [
                  %{"ts" => "1795000000.000000", "user" => "UOTHER", "text" => "root"}
                ]
              })

            1 ->
              Req.Test.json(conn, %{
                "ok" => true,
                "messages" => [
                  %{"ts" => "1795000000.000000", "user" => "UOTHER", "text" => "root"},
                  %{
                    "ts" => "1795000120.000100",
                    "user" => "UOWNER",
                    "text" => "Handled in thread"
                  }
                ]
              })

            2 ->
              Plug.Conn.send_resp(conn, 503, "unavailable")

            3 ->
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => true,
                "messages" => [
                  %{"ts" => "1795000000.000000", "user" => "UOTHER", "text" => "root"}
                ]
              })
          end

        true ->
          Req.Test.json(conn, %{"ok" => true, "messages" => []})
      end
    end)

    before_reply =
      CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [gh_source, sl_source], matter,
        web: false,
        retry: false
      )

    assert Enum.any?(
             before_reply,
             &(&1["kind"] == "slack_channel_after" and &1["owner_replied"] == false and
                 is_nil(&1["thread_replies"]))
           )

    :atomics.put(reply_state, 1, 1)

    after_reply =
      CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [gh_source, sl_source], matter,
        web: false,
        retry: false
      )

    slack_after = Enum.find(after_reply, &(&1["kind"] == "slack_channel_after"))
    assert slack_after["owner_replied"] == true
    assert slack_after["thread_replies"] == 1
    assert [%{"text" => "Handled in thread"}] = slack_after["thread_latest"]

    assert [%{"kind" => "slack_channel_after", "thread_replies" => 1}] =
             CommaWeb.ProactiveEvidence.changed_entries(before_reply, after_reply)

    # Truncated replies page without owner seen marks owner_replied unknown (nil) and keeps thread_truncated.
    :atomics.put(reply_state, 1, 3)

    truncated_replies =
      CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [gh_source, sl_source], matter,
        web: false,
        retry: false
      )

    slack_trunc = Enum.find(truncated_replies, &(&1["kind"] == "slack_channel_after"))
    assert slack_trunc["thread_truncated"] == true
    assert is_nil(slack_trunc["owner_replied"])

    # Under strict_channel_after, a transient conversations.replies failure skips the Slack target.
    :atomics.put(reply_state, 1, 2)

    strict =
      CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [gh_source, sl_source], matter,
        web: false,
        retry: false,
        strict_channel_after: true
      )

    assert [%{"kind" => "github_pull_request", "state" => "open"}] = strict

    # Reply permalink with cid before thread_ts still queries conversations.replies at root thread_ts
    # and evaluates owner_replied strictly after the reply's message timestamp.
    reordered_reply = %{
      "toolkit" => "slack",
      "recipient" => "UOWNER",
      "url" =>
        "https://acme.slack.com/archives/C12345678/p1795000090000300?cid=C12345678&thread_ts=1795000000.000000",
      "excerpt" => "Follow-up reply"
    }

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      assert conn.request_path == "/api/conversations.replies"
      assert conn.query_params["channel"] == "C12345678"
      assert conn.query_params["ts"] == "1795000000.000000"

      Req.Test.json(conn, %{
        "ok" => true,
        "messages" => [
          %{"ts" => "1795000000.000000", "user" => "UOTHER", "text" => "root"},
          %{"ts" => "1795000050.000100", "user" => "UOWNER", "text" => "earlier owner note"},
          %{"ts" => "1795000090.000300", "user" => "UOTHER", "text" => "follow-up question"}
        ]
      })
    end)

    assert [
             %{
               "kind" => "slack_thread",
               "replies" => 2,
               "owner_replied" => false,
               "owner_in_thread" => true
             }
           ] =
             CommaWeb.ProactiveEvidence.linked(
               ctx.workspace,
               "user",
               [sl_source],
               reordered_reply,
               web: false,
               retry: false
             )
  end

  test "RecommendationSlackMemberSource preserves image/attachment-only messages and puts previous neighbors before next" do
    now = ~U[2026-12-18 01:00:00Z]

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      query = URI.decode_query(uri.query || "")["query"] || ""

      cond do
        String.ends_with?(uri.path, "/auth.test") ->
          {:ok, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T1"}}

        String.starts_with?(query, "<@UOWNER>") ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 %{
                   "text" => "<@UOWNER> please check this error",
                   "ts" => "1795000010.000100",
                   "user" => "UALICE",
                   "username" => "alice",
                   "permalink" => "https://acme.slack.com/archives/C12345678/p1795000010000100",
                   "channel" => %{"id" => "C12345678", "name" => "ops"},
                   "files" => [%{"filetype" => "png"}],
                   "previous" => %{"text" => "earlier context", "ts" => "1795000005.000100"},
                   "next" => %{"text" => "later chatter", "ts" => "1795000020.000100"}
                 }
               ]
             }
           }}

        String.starts_with?(query, "to:me") ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 %{
                   "text" => "",
                   "ts" => "1795000030.000100",
                   "user" => "UBOB",
                   "username" => "bob",
                   "permalink" => "https://acme.slack.com/archives/D12345678/p1795000030000100",
                   "channel" => %{"id" => "D12345678", "is_im" => true},
                   "files" => [%{"mimetype" => "image/jpeg"}]
                 }
               ]
             }
           }}

        String.starts_with?(query, "is:thread") ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 %{
                   "text" => nil,
                   "ts" => "1795000040.000100",
                   "user" => "UCAROL",
                   "username" => "carol",
                   "permalink" =>
                     "https://acme.slack.com/archives/C12345678/p1795000040000100?thread_ts=1795000010.000100",
                   "channel" => %{"id" => "C12345678", "name" => "ops"},
                   "files" => [%{"mimetype" => "application/pdf"}]
                 }
               ]
             }
           }}

        true ->
          {:ok, %{"ok" => true, "messages" => %{"matches" => []}}}
      end
    end

    assert {:ok, %{"messages" => %{"matches" => matches}}, _subject} =
             CommaWeb.RecommendationSlackMemberSource.read(request, now)

    by_url = Map.new(matches, &{&1["permalink"], &1})

    mention = by_url["https://acme.slack.com/archives/C12345678/p1795000010000100"]
    assert mention["text"] == "<@UOWNER> please check this error [shared image]"
    ctx_text = mention["context"]["text"]
    {prev_idx, _} = :binary.match(ctx_text, "previous:")
    {next_idx, _} = :binary.match(ctx_text, "next:")
    assert prev_idx < next_idx

    img_dm = by_url["https://acme.slack.com/archives/D12345678/p1795000030000100"]
    assert img_dm["text"] == "[shared image]"

    pdf_reply =
      by_url[
        "https://acme.slack.com/archives/C12345678/p1795000040000100?thread_ts=1795000010.000100"
      ]

    assert pdf_reply["text"] == "[shared attachment]"

    # Ensure RecommendationMemberSelection keeps image-only and attachment-only Slack matches.
    candidates =
      Comma.RecommendationMemberSelection.candidates(%{
        prepared_at: now,
        references: %{
          "r1" => %{
            "sourceId" => "s_slack",
            "href" => "https://acme.slack.com/archives/D12345678/p1795000030000100"
          },
          "r2" => %{
            "sourceId" => "s_slack",
            "href" =>
              "https://acme.slack.com/archives/C12345678/p1795000040000100?thread_ts=1795000010.000100"
          }
        },
        sources: %{
          "slack" => %{
            "sourceId" => "s_slack",
            "toolkit" => "slack",
            "data" => %{"messages" => %{"matches" => matches}},
            "quotes" => %{},
            "contexts" => %{}
          }
        }
      })

    assert Enum.map(candidates, & &1["title"]) |> Enum.sort() == [
             "[shared attachment]",
             "[shared image]"
           ]
  end

  test "ProactiveEvidence.linked/5 skips expired deadlines and run_bounded_recheck detaches without killing slow work",
       ctx do
    source = Map.put(github_source(ctx), "enabled", true)

    matter = %{
      "toolkit" => "github",
      "url" => "https://github.com/acme/app/pull/44",
      "excerpt" => "Review"
    }

    calls = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      :atomics.add(calls, 1, 1)
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    expired = SystemsClock.monotonic_time(:millisecond) - 1

    assert [] ==
             CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter,
               web: false,
               deadline: expired
             )

    assert {:error, :member_read_deadline} ==
             CommaWeb.RecommendationMemberRead.within(expired, fn ->
               :atomics.add(calls, 1, 1)
               :ok
             end)

    assert :atomics.get(calls, 1) == 0

    parent = SystemsRuntime.Proc.self()

    result =
      CommaWeb.ProactiveCheck.run_bounded_recheck(
        fn deadline ->
          assert is_integer(deadline)
          SystemsRuntime.Proc.send(parent, {:started, SystemsRuntime.Proc.self()})

          receive do
            :finish -> SystemsRuntime.Proc.send(parent, :child_finished)
          end

          [%{"kind" => "github_pull_request"}]
        end,
        25
      )

    assert result == []
    settle_receive({:started, child_pid})
    assert is_pid(child_pid)
    SystemsRuntime.Proc.send(child_pid, :finish)
    settle_receive(:child_finished)
  end

  test "ProactiveResearch github_issue fetches PR details and newest comment page, and avoids stale page-1 comments on tail failure",
       ctx do
    source = Map.put(github_source(ctx), "enabled", true)
    profile = %Comma.Data.RecommendationProfile{user_id: "user", sources: [source]}
    snap = %{memory_docs: [], pool_docs: [], station_docs: [], slack_grant: nil}

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      case {conn.request_path, conn.query_params["page"]} do
        {"/repos/AFK-surf/zan/issues/680", nil} ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/AFK-surf/zan/pull/680",
            "title" => "Machine updater",
            "state" => "open",
            "pull_request" => %{"url" => "https://api.github.com/repos/AFK-surf/zan/pulls/680"},
            "comments" => 35,
            "user" => %{"login" => "CommaBot"}
          })

        {"/repos/AFK-surf/zan/pulls/680", nil} ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/AFK-surf/zan/pull/680",
            "title" => "Machine updater",
            "state" => "open",
            "merged" => false,
            "draft" => false,
            "user" => %{"login" => "CommaBot"},
            "head" => %{"sha" => "c29622cc"},
            "comments" => 35,
            "review_comments" => 2,
            "changed_files" => 5
          })

        {"/repos/AFK-surf/zan/issues/680/comments", "2"} ->
          Req.Test.json(conn, [
            %{"user" => %{"login" => "alice"}, "body" => "newest-34"},
            %{"user" => %{"login" => "bob"}, "body" => "newest-35"}
          ])

        {"/repos/AFK-surf/zan/issues/680/comments", nil} ->
          Req.Test.json(conn, [
            %{"user" => %{"login" => "old"}, "body" => "stale-1"}
          ])

        {"/repos/AFK-surf/zan/issues/681", nil} ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/AFK-surf/zan/issues/681",
            "title" => "Long issue",
            "state" => "open",
            "comments" => 40,
            "user" => %{"login" => "pengx17"}
          })

        {"/repos/AFK-surf/zan/issues/681/comments", "2"} ->
          Plug.Conn.send_resp(conn, 503, "unavailable")

        {"/repos/AFK-surf/zan/issues/681/comments", nil} ->
          Req.Test.json(conn, [%{"user" => %{"login" => "old"}, "body" => "stale-1"}])

        {"/repos/AFK-surf/zan/issues/682", nil} ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/AFK-surf/zan/issues/682",
            "title" => "Short issue",
            "state" => "open",
            "comments" => 1,
            "user" => %{"login" => "pengx17"}
          })

        {"/repos/AFK-surf/zan/issues/682/comments", nil} ->
          Plug.Conn.send_resp(conn, 503, "unavailable")

        {"/repos/AFK-surf/zan/issues/683", nil} ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/AFK-surf/zan/pull/683",
            "title" => "Page boundary PR",
            "state" => "open",
            "pull_request" => %{"url" => "https://api.github.com/repos/AFK-surf/zan/pulls/683"},
            "comments" => 30,
            "user" => %{"login" => "CommaBot"}
          })

        {"/repos/AFK-surf/zan/issues/683/comments", nil} ->
          Req.Test.json(
            conn,
            for(i <- 1..30, do: %{"user" => %{"login" => "u"}, "body" => "comment-#{i}"})
          )

        {"/repos/AFK-surf/zan/pulls/683", nil} ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/AFK-surf/zan/pull/683",
            "title" => "Page boundary PR",
            "state" => "open",
            "merged" => false,
            "comments" => 31,
            "head" => %{"sha" => "deadbeef"},
            "user" => %{"login" => "CommaBot"}
          })
      end
    end)

    env = CommaWeb.ProactiveResearch.from_runtime(ctx.workspace, %{}, profile, nil, snap)

    assert [
             %{
               "source" => "github_issue",
               "matches" => [
                 %{
                   "kind" => "github_pull_request",
                   "head_sha" => "c29622cc",
                   "changed_files" => 5,
                   "review_comments" => 2,
                   "comments_count" => 35,
                   "comments_truncated" => true,
                   "recent_comments" => [%{"body" => "newest-34"}, %{"body" => "newest-35"}]
                 }
               ]
             },
             %{
               "source" => "github_issue",
               "matches" => [%{"kind" => "github_issue", "comments_truncated" => true} = m681]
             },
             %{
               "source" => "github_issue",
               "matches" => [%{"kind" => "github_issue", "comments_truncated" => true} = m682]
             }
           ] =
             CommaWeb.ProactiveResearch.run(
               [
                 %{
                   "source" => "github_issue",
                   "query" => "https://github.com/AFK-surf/zan/pull/680"
                 },
                 %{"source" => "github_issue", "query" => "AFK-surf/zan#681"},
                 %{"source" => "github_issue", "query" => "AFK-surf/zan#682"}
               ],
               env
             )

    refute Map.has_key?(m681, "recent_comments")
    refute Map.has_key?(m682, "recent_comments")

    assert [
             %{
               "source" => "github_issue",
               "matches" => [
                 %{
                   "kind" => "github_pull_request",
                   "comments_count" => 31,
                   "comments_truncated" => true
                 } = m683
               ]
             }
           ] =
             CommaWeb.ProactiveResearch.run(
               [%{"source" => "github_issue", "query" => "AFK-surf/zan#683"}],
               env
             )

    refute Map.has_key?(m683, "recent_comments")

    empty_profile = %Comma.Data.RecommendationProfile{user_id: "user", sources: []}

    empty_env =
      CommaWeb.ProactiveResearch.from_runtime(ctx.workspace, %{}, empty_profile, nil, snap)

    assert [%{"source" => "github_issue", "matches" => []}] =
             CommaWeb.ProactiveResearch.run(
               [%{"source" => "github_issue", "query" => "AFK-surf/zan#680"}],
               empty_env
             )
  end

  test "ProactiveEvidence.linked/5 rejects in-place rebound GitHub and Slack bindings when expected_subjects no longer matches",
       ctx do
    gh_source = Map.put(github_source(ctx), "enabled", true)
    sl_source = Map.put(slack_source(ctx), "enabled", true)

    {:ok, gh_subject_a} = RecommendationMemberIdentity.resolve(ctx.workspace, "user", gh_source)
    {:ok, sl_subject_a} = RecommendationMemberIdentity.resolve(ctx.workspace, "user", sl_source)

    # Rebind both existing binding IDs in place to different underlying connections/accounts.
    :ok =
      SalixStore.OAuth.put(
        "github-b",
        Map.merge(ctx.connection, %{
          "connection_id" => "github-b",
          "provider" => "github",
          "access_token" => "github-b-token",
          "metadata" => %{"metadata" => %{"user_id" => 99, "login" => "other-member"}}
        })
      )

    {:ok, gh_rebound, _} = OAuthBindings.put("tenant", "group", "github", "github", "github-b")
    assert gh_rebound["binding_id"] == gh_source["connectionId"]

    :ok =
      SalixStore.OAuth.put(
        "slack-b",
        Map.merge(ctx.connection, %{
          "connection_id" => "slack-b",
          "provider" => "slack",
          "access_token" => "slack-b-token",
          "metadata" => %{"metadata" => %{"authed_user_id" => "UOTHER", "team_id" => "TOTHER"}}
        })
      )

    {:ok, sl_rebound, _} = OAuthBindings.put("tenant", "group", "slack", "slack", "slack-b")
    assert sl_rebound["binding_id"] == sl_source["connectionId"]

    hits = :atomics.new(1, signed: false)

    Req.Test.stub(__MODULE__, fn conn ->
      :atomics.add(hits, 1, 1)
      Req.Test.json(conn, %{"ok" => true})
    end)

    matter = %{
      "toolkit" => "slack",
      "url" => "https://acme.slack.com/archives/C1/p1796407680000100?thread_ts=1796407000.000000",
      "excerpt" => "Check https://github.com/acme/app/pull/42"
    }

    expected_subjects = %{
      gh_source["connectionId"] => gh_subject_a,
      sl_source["connectionId"] => sl_subject_a
    }

    assert [] ==
             CommaWeb.ProactiveEvidence.linked(
               ctx.workspace,
               "user",
               [gh_source, sl_source],
               matter,
               web: false,
               expected_subjects: expected_subjects
             )

    assert :atomics.get(hits, 1) == 0
  end

  test "a handoff about a channel message reads the channel's hour after it", ctx do
    source = Map.put(slack_source(ctx), "enabled", true)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{"ok" => true, "messages" => []})

        "/api/conversations.history" ->
          assert %{
                   "channel" => "C1",
                   "oldest" => "1793954161.799279",
                   "latest" => "1793957761"
                 } = conn.query_params

          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => [
              %{
                "ts" => "1793954218.817859",
                "user" => "UMEMBER",
                "text" => "Google sign-in fails"
              },
              %{
                "ts" => "1793954180.798509",
                "user" => "UMEMBER",
                "text" => "ok, I forgot to check"
              },
              %{"ts" => "1793954164.620479", "user" => "UASKER", "text" => "never seen it"}
            ]
          })
      end
    end)

    matter = %{
      "url" => "https://acme.slack.com/archives/C1/p1793954161799279",
      "recipient" => "UMEMBER",
      "excerpt" => "<@UMEMBER> how does Comma look on Android foldables?"
    }

    assert [
             %{
               "kind" => "slack_channel_after",
               "messages" => 3,
               "owner_replied" => true,
               "first" => [%{"from" => "UASKER"}, %{"text" => "ok, I forgot to check"} | _]
             }
           ] = CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter)
  end

  test "slack_channel_after keeps 5 follow-up messages, labels image-only replies, and preserves later owner text replies",
       ctx do
    source = Map.put(slack_source(ctx), "enabled", true)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{"ok" => true, "messages" => []})

        "/api/conversations.history" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => [
              %{"ts" => "1793954260.000000", "user" => "UASKER", "text" => "thanks"},
              %{
                "ts" => "1793954250.000000",
                "user" => "UMEMBER",
                "text" => "Yes, I can see the doc"
              },
              %{
                "ts" => "1793954240.000000",
                "user" => "UOTHER",
                "text" => "",
                "files" => [%{"mimetype" => "application/pdf"}]
              },
              %{"ts" => "1793954230.000000", "user" => "UOTHER", "text" => "checking too"},
              %{
                "ts" => "1793954220.000000",
                "user" => "UMEMBER",
                "text" => "",
                "files" => [%{"mimetype" => "image/png"}]
              },
              %{
                "ts" => "1793954210.000000",
                "user" => "UASKER",
                "text" => "can you see the doc?"
              },
              %{"ts" => "1793954205.000000", "user" => "UASKER", "text" => "the task you started"}
            ]
          })
      end
    end)

    matter = %{
      "url" => "https://acme.slack.com/archives/C1/p1793954200000000",
      "recipient" => "UMEMBER",
      "excerpt" => "<@UMEMBER> check comma"
    }

    assert [
             %{
               "kind" => "slack_channel_after",
               "messages" => 7,
               "owner_replied" => true,
               "first" => first,
               "owner_reply" => %{"from" => "UMEMBER", "text" => "Yes, I can see the doc"}
             }
           ] = CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter)

    assert length(first) == 5
    assert Enum.at(first, 2)["text"] == "[shared image]"
    assert Enum.at(first, 4)["text"] == "[shared attachment]"
  end

  test "slack_channel_after narrows latest when has_more truncates immediate replies and reads before context when search_neighbors lacks previous",
       ctx do
    source = Map.put(slack_source(ctx), "enabled", true)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{"ok" => true, "messages" => []})

        "/api/conversations.history" ->
          case {conn.query_params["oldest"], conn.query_params["latest"]} do
            {"1796269694.238739", "1796273294"} ->
              # 1h window overflowed (>100 messages): Slack returns newest 100 starting 7m later.
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => true,
                "messages" => [
                  %{"ts" => "1796270500.000000", "user" => "UOTHER", "text" => "unrelated later"},
                  %{"ts" => "1796270106.000000", "user" => "UOTHER", "text" => "做慈善了"}
                ]
              })

            {"1796269694.238739", "1796270294"} ->
              # Narrowed 10m window recovers the immediate replies and overlaps the 1h tail.
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => false,
                "messages" => [
                  %{"ts" => "1796270106.000000", "user" => "UOTHER", "text" => "做慈善了"},
                  %{"ts" => "1796269732.000000", "user" => "UMEMBER", "text" => "是一条路，不懂集美爱好"},
                  %{
                    "ts" => "1796269715.000000",
                    "user" => "UASKER",
                    "text" => "3个老男人搞化妆模拟器有点抽象"
                  }
                ]
              })

            {nil, "1796269694.238739"} ->
              assert conn.query_params["inclusive"] == "false"

              Req.Test.json(conn, %{
                "ok" => true,
                "messages" => [
                  %{"ts" => "1796269690.000000", "user" => "UOTHER", "text" => "哈哈哈小红书这个笑死"},
                  %{"ts" => "1796269680.000000", "user" => "UASKER", "text" => "刷到一个化妆模拟器帖子"}
                ]
              })
          end
      end
    end)

    matter = %{
      "url" => "https://acme.slack.com/archives/C1/p1796269694238739",
      "recipient" => "UMEMBER",
      "excerpt" => "<@UMEMBER> 赶紧开整",
      "context" => %{"kind" => "search_neighbors", "text" => "sender: catsjuice"}
    }

    assert [
             %{
               "kind" => "slack_channel_after",
               "messages" => 4,
               "owner_replied" => true,
               "before" => [
                 %{"from" => "UASKER", "text" => "刷到一个化妆模拟器帖子"},
                 %{"from" => "UOTHER", "text" => "哈哈哈小红书这个笑死"}
               ],
               "first" => [
                 %{"from" => "UASKER", "text" => "3个老男人搞化妆模拟器有点抽象"},
                 %{"from" => "UMEMBER", "text" => "是一条路，不懂集美爱好"},
                 %{"from" => "UOTHER", "text" => "做慈善了"}
               ]
             } = entry
           ] = CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter)

    refute Map.has_key?(entry, "truncated")
  end

  test "slack_channel_after marks truncated when a gap remains between narrowed immediate messages and 1h tail",
       ctx do
    source = Map.put(slack_source(ctx), "enabled", true)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{"ok" => true, "messages" => []})

        "/api/conversations.history" ->
          case {conn.query_params["oldest"], conn.query_params["latest"]} do
            {"1796269694.238739", "1796273294"} ->
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => true,
                "messages" => [
                  %{"ts" => "1796272000.000000", "user" => "UOTHER", "text" => "much later chat"}
                ]
              })

            {"1796269694.238739", "1796270294"} ->
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => false,
                "messages" => [
                  %{"ts" => "1796269710.000000", "user" => "UOTHER", "text" => "immediate reply"}
                ]
              })
          end
      end
    end)

    matter = %{
      "url" => "https://acme.slack.com/archives/C1/p1796269694238739",
      "recipient" => "UMEMBER",
      "excerpt" => "<@UMEMBER> check this",
      "context" => %{"kind" => "search_neighbors", "text" => "sender: alice\nprevious: earlier"}
    }

    assert [
             %{
               "kind" => "slack_channel_after",
               "owner_replied" => false,
               "truncated" => true,
               "first" => [%{"from" => "UOTHER", "text" => "immediate reply"}]
             } = entry
           ] = CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter)

    refute Map.has_key?(entry, "before")
  end

  test "a reply the owner wrote before the thread message does not answer it", ctx do
    source = Map.put(slack_source(ctx), "enabled", true)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/conversations.replies" ->
          assert %{"channel" => "C1", "ts" => "1.000001"} = conn.query_params

          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => [
              %{"ts" => "1.000001", "user" => "UASKER", "text" => "Release plan"},
              %{"ts" => "2.000001", "user" => "UMEMBER", "text" => "Looks fine"},
              %{"ts" => "3.000001", "user" => "UASKER", "text" => "<@UMEMBER> can you sign it?"}
            ]
          })
      end
    end)

    matter = %{
      "url" => "https://acme.slack.com/archives/C1/p3000001?thread_ts=1.000001",
      "recipient" => "UMEMBER"
    }

    assert [
             %{
               "kind" => "slack_thread",
               "replies" => 2,
               "owner_replied" => false,
               "owner_in_thread" => true,
               "starter" => "UASKER",
               "human_participants" => ["UASKER", "UMEMBER"]
             }
           ] =
             CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], matter)
  end

  test "slack_thread evidence reports starter, non-bot human participants, root, and owner_in_thread boundaries",
       ctx do
    source = Map.put(slack_source(ctx), "enabled", true)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/conversations.replies" ->
          case conn.query_params["ts"] do
            "10.000001" ->
              # Human starter + two bots only; owner never participated or got mentioned.
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => false,
                "messages" => [
                  %{
                    "ts" => "10.000001",
                    "user" => "UOWNER2",
                    "text" => "<@UBOT1> take a look",
                    "reply_users" => ["UBOT1", "UOWNER2", "UBOT2"]
                  },
                  %{
                    "ts" => "11.000001",
                    "user" => "UBOT1",
                    "bot_id" => "B1",
                    "text" => "Reviewed PR #418"
                  },
                  %{
                    "ts" => "12.000001",
                    "user" => "UBOT2",
                    "bot_id" => "B2",
                    "bot_profile" => %{"name" => "claude-agent"},
                    "text" => "Applied all fixes"
                  },
                  %{
                    "ts" => "13.000001",
                    "user" => "UBOT2",
                    "bot_id" => "B2",
                    "text" => "CI green. Merge now?"
                  }
                ]
              })

            "20.000001" ->
              # Truncated thread where owner is not in the first page: owner_in_thread stays nil (fail-open).
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => true,
                "messages" => [
                  %{"ts" => "20.000001", "user" => "UOWNER2", "text" => "Opening thread"},
                  %{
                    "ts" => "21.000001",
                    "user" => "UBOT2",
                    "bot_id" => "B2",
                    "text" => "Ready to merge?"
                  }
                ]
              })

            "30.000001" ->
              # Owner mentioned earlier in thread -> owner_in_thread is true even if owner never spoke.
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => false,
                "messages" => [
                  %{"ts" => "30.000001", "user" => "UOWNER2", "text" => "<@UMEMBER> pls check"},
                  %{
                    "ts" => "31.000001",
                    "user" => "UBOT2",
                    "bot_id" => "B2",
                    "text" => "CI green. Merge now?"
                  }
                ]
              })

            "40.000001" ->
              # Bot-only alert thread -> human_participants is empty.
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => false,
                "messages" => [
                  %{"ts" => "40.000001", "bot_id" => "BALERT", "text" => "Prod 500 spike"},
                  %{
                    "ts" => "41.000001",
                    "subtype" => "bot_message",
                    "text" => "Still failing after 10m"
                  }
                ]
              })

            "50.000001" ->
              # Omitted middle message names owner in plain text + root broadcasts <!channel>.
              Req.Test.json(conn, %{
                "ok" => true,
                "has_more" => false,
                "messages" => [
                  %{
                    "ts" => "50.000001",
                    "user" => "UOWNER2",
                    "text" => "<!channel> release prep"
                  },
                  %{"ts" => "51.000001", "user" => "UOWNER2", "text" => "Alex can you review?"},
                  %{"ts" => "52.000001", "user" => "UBOT2", "bot_id" => "B2", "text" => "Step 1"},
                  %{"ts" => "53.000001", "user" => "UBOT2", "bot_id" => "B2", "text" => "Step 2"},
                  %{
                    "ts" => "54.000001",
                    "user" => "UBOT2",
                    "bot_id" => "B2",
                    "text" => "Merge now?"
                  }
                ]
              })
          end
      end
    end)

    other_thread_matter = %{
      "url" => "https://acme.slack.com/archives/C1/p13000001?thread_ts=10.000001",
      "recipient" => "UMEMBER",
      "facts" => %{
        "userNames" => %{"UOWNER2" => "Lin", "UBOT1" => "gemini-agent", "UBOT2" => "claude-agent"}
      }
    }

    assert [
             %{
               "kind" => "slack_thread",
               "replies" => 3,
               "starter" => "Lin",
               "human_participants" => ["Lin"],
               "owner_in_thread" => false,
               "owner_replied" => false,
               "root" => %{
                 "from" => "Lin",
                 "ts" => "10.000001",
                 "text" => "@gemini-agent take a look"
               }
             } = summary
           ] =
             CommaWeb.ProactiveEvidence.linked(
               ctx.workspace,
               "user",
               [source],
               other_thread_matter
             )

    refute Map.has_key?(summary, "truncated")

    truncated_matter = %{
      "url" => "https://acme.slack.com/archives/C1/p21000001?thread_ts=20.000001",
      "recipient" => "UMEMBER"
    }

    assert [
             %{
               "kind" => "slack_thread",
               "owner_in_thread" => nil,
               "truncated" => true,
               "human_participants" => ["UOWNER2"]
             }
           ] =
             CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], truncated_matter)

    mentioned_matter = %{
      "url" => "https://acme.slack.com/archives/C1/p31000001?thread_ts=30.000001",
      "recipient" => "UMEMBER"
    }

    assert [%{"kind" => "slack_thread", "owner_in_thread" => true}] =
             CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], mentioned_matter)

    bot_only_matter = %{
      "url" => "https://acme.slack.com/archives/C1/p41000001?thread_ts=40.000001",
      "recipient" => "UMEMBER"
    }

    assert [
             %{
               "kind" => "slack_thread",
               "owner_in_thread" => false,
               "human_participants" => []
             }
           ] = CommaWeb.ProactiveEvidence.linked(ctx.workspace, "user", [source], bot_only_matter)

    middle_named_matter = %{
      "url" => "https://acme.slack.com/archives/C1/p54000001?thread_ts=50.000001",
      "recipient" => "UMEMBER"
    }

    assert [
             %{
               "kind" => "slack_thread",
               "owner_in_thread" => false,
               "has_broadcast" => true
             } = middle_summary
           ] =
             CommaWeb.ProactiveEvidence.linked(
               ctx.workspace,
               "user",
               [source],
               middle_named_matter
             )

    # Confirm the middle message itself was omitted from root/latest yet broadcast flag survived.
    refute Map.has_key?(middle_summary, "owner_named")

    refute Enum.any?(
             [middle_summary["root"] | middle_summary["latest"]],
             &(is_map(&1) and String.contains?(&1["text"] || "", "Alex"))
           )
  end

  test "Slack member reads bound responses and report provider errors", ctx do
    source = slack_source(ctx)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        _ ->
          Req.Test.json(conn, %{"ok" => false, "error" => "missing_scope"})
      end
    end)

    assert {:error, {:member_provider_error, "missing_scope"}} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/users.info" ->
          Req.Test.json(conn, %{"ok" => true, "user" => %{"id" => "UMEMBER", "name" => "member"}})

        _ ->
          Req.Test.json(conn, %{"ok" => true, "padding" => String.duplicate("x", 1_500_001)})
      end
    end)

    assert {:error, :response_too_large} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)
  end

  test "a grant only the member can repair is a reconnect failure, not a read failure", ctx do
    source = Map.merge(slack_source(ctx), %{"enabled" => true, "appName" => "Slack"})

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"ok" => false, "error" => "missing_scope"})
    end)

    assert {:ok, %{facts: [], failures: [%{"class" => "reconnect", "appId" => "slack"}]}} =
             CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
               member_user_id: "user"
             )

    # A provider outage clears on its own; the member has nothing to reconnect.
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"ok" => false, "error" => "ratelimited"})
    end)

    assert {:ok, %{failures: [%{"class" => "read"}]}} =
             CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
               member_user_id: "user"
             )
  end

  test "a grant Slack revoked is marked for reauthorization, so Plugins asks to reconnect",
       ctx do
    source = Map.merge(slack_source(ctx), %{"enabled" => true, "appName" => "Slack"})

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"ok" => false, "error" => "token_revoked"})
    end)

    assert {:ok, %{failures: [%{"class" => "reconnect"}]}} =
             CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
               member_user_id: "user"
             )

    assert {:ok, %{"status" => "reauthorization_required"}} = SalixStore.OAuth.get("conn-1")

    # Subsequent polls keep reporting class="reconnect" rather than flipping to "identity" or "read".
    assert {:ok, %{failures: [%{"class" => "reconnect"}]}} =
             CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
               member_user_id: "user"
             )
  end

  test "Gmail thread reads returning 401 propagate reconnect-class unauthorized error" do
    now = ~U[2026-12-04 04:05:00Z]

    request = fn "GET", url, _opts ->
      cond do
        String.ends_with?(url, "/profile") ->
          {:ok, %{"emailAddress" => "owner@example.com"}}

        String.contains?(url, "/threads?") ->
          {:ok, %{"threads" => [%{"id" => "t1"}]}}

        String.contains?(url, "/threads/t1") ->
          {:error, {:member_provider_http, 401}}

        true ->
          {:ok, %{}}
      end
    end

    assert {:error, {:member_provider_http, 401}} =
             CommaWeb.RecommendationGoogleMemberSource.read("gmail", request, now)
  end

  test "queries the authenticated member and excludes unrelated, completed, or stale work", ctx do
    stale =
      SystemsClock.utc_now()
      |> DateTime.add(-31 * 86_400, :second)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    far_future =
      SystemsClock.utc_now()
      |> DateTime.add(600, :second)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    Req.Test.expect(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)
      query = decoded["query"]
      assert query =~ "assignedIssues(first: 40"
      assert query =~ "updatedAt: { gte: $openSince }"
      assert is_binary(get_in(decoded, ["variables", "openSince"]))
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer member-token"]

      Req.Test.json(
        conn,
        response([
          Map.put(
            issue("mine", "viewer", "started"),
            "description",
            "Awaiting your review of the checkout flow."
          ),
          Map.put(issue("stale", "viewer", "unstarted"), "updatedAt", stale),
          Map.put(issue("future", "viewer", "unstarted"), "updatedAt", far_future),
          issue("other", "other", "started"),
          issue("done", "viewer", "completed")
        ])
      )
    end)

    assert {:ok, %{"issues" => %{"nodes" => [%{"id" => "mine"} = item]}}, identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", ctx.source)

    assert identity["connection_id"] == "conn-1"
    assert item["context"]["text"] =~ "Awaiting your review of the checkout flow."
  end

  for provider <- ~w(linear github) do
    @provider provider
    test "#{provider} body constraints survive collection, model input and hover context", ctx do
      provider = @provider
      source = if provider == "github", do: github_source(ctx), else: ctx.source
      source = Map.merge(source, %{"enabled" => true, "appName" => provider})
      constraint = "Only measure latency; do not change production."
      body = constraint <> "\n\n" <> String.duplicate("More background. ", 150)
      now = SystemsClock.utc_now()

      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/graphql" ->
            {:ok, request, conn} = Plug.Conn.read_body(conn)
            fields = Jason.decode!(request)["query"]
            record = issue("mine", "viewer", "started")
            # Return the field only if it was requested, as the provider does.
            record =
              if fields =~ "description", do: Map.put(record, "description", body), else: record

            # GitHub's GraphQL read is the member's own pull requests.
            if fields =~ "CommaMemberPullRequests",
              do: Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}}),
              else: Req.Test.json(conn, response([record]))

          "/user" ->
            Req.Test.json(conn, %{"id" => 42, "login" => "member"})

          "/issues" ->
            record =
              github_issue(1, 42)
              |> Map.merge(%{"body" => body, "updated_at" => DateTime.to_iso8601(now)})

            Req.Test.json(conn, [record])

          "/search/issues" ->
            Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

          "/notifications" ->
            Req.Test.json(conn, [])
        end
      end)

      assert {:ok, %{facts: [fact], failures: []}} =
               CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
                 member_user_id: "user"
               )

      records =
        if provider == "github", do: fact["data"]["issues"], else: fact["data"]["issues"]["nodes"]

      assert [record] = records
      url = record["html_url"] || record["url"]
      assert fact["contexts"][url]["text"] =~ constraint
      assert byte_size(fact["contexts"][url]["text"]) <= 1_200
      refute Map.has_key?(record, "body")
      refute Map.has_key?(record, "description")
      url = record["html_url"] || record["url"]

      context =
        Comma.RecommendationDraft.prepare([fact], %{source["connectionId"] => [url]}, "member")

      assert [candidate] = Comma.RecommendationMemberSelection.model_candidates(context)
      assert candidate["context"]["text"] =~ constraint

      assert {:ok, snapshot} =
               Comma.RecommendationDraft.compile(
                 %{
                   "selected" => [
                     %{
                       "id" => candidate["id"],
                       "recommendation" => "Measure latency without changing production"
                     }
                   ]
                 },
                 context,
                 %{relevance_mode: "member", generation: 1, source_revision: 1},
                 [],
                 locale: "en"
               )

      prompt = snapshot["prompts"][candidate["id"]]
      assert prompt["context"] =~ constraint
      assert String.length(prompt["context"]) <= 601

      assert get_in(snapshot, ["cards", Access.at(0), "items", Access.at(0), "action", "promptId"]) ==
               candidate["id"]
    end
  end

  test "keeps a successful empty result distinct from query failure", ctx do
    Req.Test.expect(__MODULE__, fn conn -> Req.Test.json(conn, response([])) end)

    assert {:ok, %{"issues" => %{"nodes" => []}}, _} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", ctx.source)

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"errors" => [%{"message" => "unavailable"}]})
    end)

    assert {:error, :oauth_provider_query_failed} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", ctx.source)
  end

  test "rejects a changed provider subject and replacement during the read", ctx do
    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, put_in(response([]), ["data", "viewer", "id"], "someone-else"))
    end)

    assert {:error, :member_source_identity_mismatch} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", ctx.source)

    Req.Test.expect(__MODULE__, fn conn ->
      :ok = SalixStore.OAuth.put("conn-2", Map.put(ctx.connection, "connection_id", "conn-2"))
      {:ok, _, _} = OAuthBindings.put("tenant", "group", "linear", "linear", "conn-2")
      Req.Test.json(conn, response([]))
    end)

    assert {:error, :member_source_changed} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", ctx.source)
  end

  test "credential resolution cannot follow a repointed binding", ctx do
    {:ok, identity} = RecommendationMemberIdentity.resolve(ctx.workspace, "user", ctx.source)
    :ok = SalixStore.OAuth.put("conn-2", Map.put(ctx.connection, "connection_id", "conn-2"))
    {:ok, _, _} = OAuthBindings.put("tenant", "group", "linear", "linear", "conn-2")

    assert {:error, {:missing_oauth, "OAuth binding connection changed"}} =
             Salix.Bindings.MCPCredentials.resolve_internal(%{
               "tenant_id" => "tenant",
               "group_id" => "group",
               "oauth_binding_refs" => %{
                 "TOKEN" => %{
                   "binding_id" => identity["binding_id"],
                   "expected_connection_id" => identity["connection_id"],
                   "provider" => "linear"
                 }
               }
             })
  end

  test "member collection keeps its subject outside model data and never falls back", ctx do
    source = Map.merge(ctx.source, %{"enabled" => true, "appName" => "Linear"})

    unrelated = %{
      "enabled" => true,
      "appId" => "notion",
      "appName" => "Notion",
      "kind" => "managed_oauth",
      "connectionId" => "notion-binding"
    }

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, response([issue("mine", "viewer", "started")]))
    end)

    assert {:ok, %{facts: [fact], failures: [failure]}} =
             CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source, unrelated],
               member_user_id: "user"
             )

    assert fact["memberSubject"]["provider_user_id"] == "viewer"
    assert fact["data"]["issues"]["nodes"] |> Enum.map(& &1["id"]) == ["mine"]
    assert failure["sourceId"] == "notion-binding"

    context =
      Comma.RecommendationDraft.prepare([fact], %{
        fact["sourceId"] => [fact["data"]["issues"]["nodes"] |> hd() |> Map.fetch!("url")]
      })

    candidates = Comma.RecommendationMemberSelection.model_candidates(context)
    assert length(candidates) == 1
    refute Enum.any?(candidates, &Map.has_key?(&1, "memberSubject"))
  end

  test "GitHub adds the last day's failed runs of the repositories the portrait names", ctx do
    source = Map.put(github_source(ctx), "memberTargets", %{"repos" => ["acme/board"]})

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/repos/acme/board/actions/runs" ->
          assert params["status"] == "failure"
          assert "created" in Map.keys(params)

          Req.Test.json(conn, %{
            "workflow_runs" => [
              %{
                "id" => 7,
                "name" => "Production macOS Patrol",
                "head_branch" => "main",
                "run_attempt" => 1,
                "conclusion" => "failure",
                "html_url" => "https://github.com/acme/board/actions/runs/7",
                "updated_at" => DateTime.to_iso8601(SystemsClock.utc_now())
              }
            ]
          })

        "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        _ ->
          Req.Test.json(conn, [])
      end
    end)

    assert {:ok, %{"issues" => [run]}, _identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    assert %{
             "html_url" => "https://github.com/acme/board/actions/runs/7",
             "title" => "Production macOS Patrol failed on main (attempt 1)",
             "memberRelation" => "failed_in_your_repo"
           } = run
  end

  test "GitHub failed runs filter merge-queue and other people's feature branches while keeping primary, custom default_branch, fail-open fallback, and owner-triggered failures",
       ctx do
    now = DateTime.to_iso8601(SystemsClock.utc_now())
    repo_meta_hits = :atomics.new(3, signed: false)

    source =
      Map.put(github_source(ctx), "memberTargets", %{
        "repos" => ["acme/board", "acme/ops", "acme/fallback"]
      })

    # Real GitHub /actions/runs payloads return MinimalRepository without default_branch.
    mk_run = fn repo, id, branch, extra ->
      Map.merge(
        %{
          "id" => id,
          "name" => "CI",
          "head_branch" => branch,
          "run_attempt" => 1,
          "conclusion" => "failure",
          "html_url" => "https://github.com/#{repo}/actions/runs/#{id}",
          "updated_at" => now,
          "repository" => %{"full_name" => repo}
        },
        extra
      )
    end

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/repos/acme/board/actions/runs" ->
          assert params["status"] == "failure"
          assert params["per_page"] == "10"

          Req.Test.json(conn, %{
            "workflow_runs" => [
              mk_run.("acme/board", 101, "garden-mq/attempt-42", %{
                "actor" => %{"login" => "member"}
              }),
              mk_run.("acme/board", 102, "gh-readonly-queue/main/pr-88-abc", %{
                "actor" => %{"login" => "github-merge-queue[bot]"}
              }),
              mk_run.("acme/board", 103, "feat/other-dev-branch", %{
                "actor" => %{"login" => "alice"},
                "triggering_actor" => %{"login" => "alice"}
              }),
              mk_run.("acme/board", 104, "product-search", %{"actor" => %{"login" => "alice"}}),
              mk_run.("acme/board", 105, "productionize-foo", %{"actor" => %{"login" => "alice"}}),
              mk_run.("acme/board", 106, "stagingfix", %{"actor" => %{"login" => "alice"}}),
              mk_run.("acme/board", 107, "trunk", %{"actor" => %{"login" => "bob"}}),
              mk_run.("acme/board", 108, "fix/my-feature", %{"actor" => %{"login" => "Member"}}),
              mk_run.("acme/board", 109, "main", %{"actor" => %{"login" => "alice"}}),
              mk_run.("acme/board", 110, "release/1.2", %{"actor" => %{"login" => "bob"}})
            ]
          })

        "/repos/acme/board" ->
          :atomics.add(repo_meta_hits, 1, 1)
          Req.Test.json(conn, %{"full_name" => "acme/board", "default_branch" => "trunk"})

        "/repos/acme/ops/actions/runs" ->
          assert params["per_page"] == "10"

          Req.Test.json(conn, %{
            "workflow_runs" => [
              mk_run.("acme/ops", 201, "release/2.0", %{"actor" => %{"login" => "bob"}}),
              mk_run.("acme/ops", 202, "staging-eu", %{"actor" => %{"login" => "bob"}}),
              mk_run.("acme/ops", 203, "feat/no-actor", %{}),
              mk_run.("acme/ops", 204, "fix/owner-rerun", %{
                "actor" => %{"login" => "bob"},
                "triggering_actor" => %{"login" => "MEMBER"}
              })
            ]
          })

        "/repos/acme/ops" ->
          :atomics.add(repo_meta_hits, 2, 1)
          Req.Test.json(conn, %{"full_name" => "acme/ops", "default_branch" => "main"})

        "/repos/acme/fallback/actions/runs" ->
          Req.Test.json(conn, %{
            "workflow_runs" => [
              mk_run.("acme/fallback", 301, "garden-mq/attempt-9", %{
                "actor" => %{"login" => "member"}
              }),
              mk_run.("acme/fallback", 302, "custom-trunk", %{"actor" => %{"login" => "alice"}})
            ]
          })

        "/repos/acme/fallback" ->
          :atomics.add(repo_meta_hits, 3, 1)
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "boom"})

        "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        _ ->
          Req.Test.json(conn, [])
      end
    end)

    assert {:ok, %{"issues" => runs}, _identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    urls = Enum.map(runs, & &1["html_url"])

    # acme/board: keeps trunk (default_branch), owner feature branch, main; caps at 3;
    # drops garden-mq, gh-readonly-queue, feat/other, product-search, productionize-foo, stagingfix.
    # acme/ops: keeps release/2.0, staging-eu, owner rerun; drops feat/no-actor.
    # acme/fallback: drops garden-mq, fail-open keeps custom-trunk when /repos metadata fails.
    assert urls == [
             "https://github.com/acme/board/actions/runs/107",
             "https://github.com/acme/board/actions/runs/108",
             "https://github.com/acme/board/actions/runs/109",
             "https://github.com/acme/ops/actions/runs/201",
             "https://github.com/acme/ops/actions/runs/202",
             "https://github.com/acme/ops/actions/runs/204",
             "https://github.com/acme/fallback/actions/runs/302"
           ]

    # Each repo with ambiguous branches fetches /repos/<repo> at most once per logical lookup
    # (acme/fallback returns 500, which the member HTTP helper retries once before failing open).
    assert :atomics.get(repo_meta_hits, 1) == 1
    assert :atomics.get(repo_meta_hits, 2) == 1
    assert :atomics.get(repo_meta_hits, 3) in 1..2
  end

  test "GitHub failed runs skip /repos metadata fetch when first 3 runs already match primary/release branches",
       ctx do
    now = DateTime.to_iso8601(SystemsClock.utc_now())
    repo_meta_hits = :atomics.new(1, signed: false)
    source = Map.put(github_source(ctx), "memberTargets", %{"repos" => ["acme/full"]})

    mk_run = fn id, branch ->
      %{
        "id" => id,
        "name" => "CI",
        "head_branch" => branch,
        "run_attempt" => 1,
        "conclusion" => "failure",
        "html_url" => "https://github.com/acme/full/actions/runs/#{id}",
        "updated_at" => now,
        "actor" => %{"login" => "alice"},
        "repository" => %{"full_name" => "acme/full"}
      }
    end

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/repos/acme/full/actions/runs" ->
          Req.Test.json(conn, %{
            "workflow_runs" => [
              mk_run.(401, "main"),
              mk_run.(402, "release/1.2"),
              mk_run.(403, "staging"),
              mk_run.(404, "feat/other")
            ]
          })

        "/repos/acme/full" ->
          :atomics.add(repo_meta_hits, 1, 1)
          Req.Test.json(conn, %{"full_name" => "acme/full", "default_branch" => "main"})

        "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        _ ->
          Req.Test.json(conn, [])
      end
    end)

    assert {:ok, %{"issues" => runs}, _identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    assert Enum.map(runs, & &1["html_url"]) == [
             "https://github.com/acme/full/actions/runs/401",
             "https://github.com/acme/full/actions/runs/402",
             "https://github.com/acme/full/actions/runs/403"
           ]

    assert :atomics.get(repo_meta_hits, 1) == 0
  end

  test "GitHub watched repos emit bounded recent non-draft PRs by others and deduplicate behind direct relations",
       ctx do
    now = SystemsClock.utc_now()
    fresh = fn mins -> now |> DateTime.add(-mins * 60, :second) |> DateTime.to_iso8601() end
    stale = now |> DateTime.add(-90_000, :second) |> DateTime.to_iso8601()

    repos = for i <- 1..5, do: "acme/r#{i}"

    source =
      ctx
      |> github_source()
      |> Map.put("memberTargets", %{"repos" => ["../bad" | repos]})

    pr_json = fn repo, id, num, author_id, login, opts ->
      %{
        "id" => id,
        "number" => num,
        "title" => "#{repo} ##{num}",
        "html_url" => "https://github.com/#{repo}/pull/#{num}",
        "url" => "https://api.github.com/repos/#{repo}/pulls/#{num}",
        "state" => "open",
        "draft" => Keyword.get(opts, :draft, false),
        "updated_at" => Keyword.get(opts, :updated_at, fresh.(num)),
        "user" => %{"id" => author_id, "login" => login},
        "body" => "summary"
      }
    end

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      cond do
        conn.request_path == "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        conn.request_path == "/search/issues" and
            String.contains?(params["q"] || "", "review-requested:") ->
          # Issue ID (1001) differs from PR ID (9001); dedup must match by html_url.
          Req.Test.json(conn, %{
            "incomplete_results" => false,
            "items" => [
              %{
                "id" => 1001,
                "number" => 1,
                "title" => "acme/r1 #1",
                "html_url" => "https://github.com/acme/r1/pull/1",
                "state" => "open",
                "updated_at" => fresh.(1),
                "pull_request" => %{},
                "body" => "please review"
              }
            ]
          })

        conn.request_path == "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        conn.request_path == "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        String.ends_with?(conn.request_path, "/actions/runs") ->
          Req.Test.json(conn, %{"workflow_runs" => []})

        conn.request_path == "/repos/acme/r1/pulls" ->
          Req.Test.json(conn, [
            pr_json.("acme/r1", 9001, 1, 99, "CommaBot", updated_at: fresh.(1)),
            pr_json.("acme/r1", 9002, 2, 99, "CommaBot", updated_at: fresh.(2)),
            pr_json.("acme/r1", 9003, 3, 99, "CommaBot", draft: true, updated_at: fresh.(3)),
            pr_json.("acme/r1", 9004, 4, 42, "member", updated_at: fresh.(4)),
            pr_json.("acme/r1", 9005, 5, 99, "CommaBot", updated_at: stale),
            pr_json.("acme/r1", 9006, 6, 99, "CommaBot", updated_at: fresh.(6)),
            pr_json.("acme/r1", 9007, 7, 99, "CommaBot", updated_at: fresh.(7))
          ])

        match = Regex.run(~r|^/repos/(acme/r[2-5])/pulls$|, conn.request_path) ->
          [_, repo] = match
          base = String.to_integer(String.last(repo)) * 100

          Req.Test.json(conn, [
            pr_json.(repo, base + 1, base + 1, 99, "CommaBot", updated_at: fresh.(base + 1)),
            pr_json.(repo, base + 2, base + 2, 99, "CommaBot", updated_at: fresh.(base + 2)),
            pr_json.(repo, base + 3, base + 3, 99, "CommaBot", updated_at: fresh.(base + 3)),
            pr_json.(repo, base + 4, base + 4, 99, "CommaBot", updated_at: fresh.(base + 4))
          ])

        true ->
          Req.Test.json(conn, [])
      end
    end)

    assert {:ok, %{"issues" => items}, _identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    by_url = Map.new(items, &{&1["html_url"], &1})

    assert by_url["https://github.com/acme/r1/pull/1"]["memberRelation"] ==
             "review_requested_from_you"

    assert by_url["https://github.com/acme/r1/pull/2"]["memberRelation"] == "open_in_your_repo"
    assert by_url["https://github.com/acme/r1/pull/6"]["memberRelation"] == "open_in_your_repo"
    # Draft, owner-authored, stale, and 4th valid PR per repo are excluded.
    refute Map.has_key?(by_url, "https://github.com/acme/r1/pull/3")
    refute Map.has_key?(by_url, "https://github.com/acme/r1/pull/4")
    refute Map.has_key?(by_url, "https://github.com/acme/r1/pull/5")
    refute Map.has_key?(by_url, "https://github.com/acme/r1/pull/7")
    # Global cap of 12 repo PRs (1 already deduped with review_requested_from_you).
    repo_pr_items = Enum.filter(items, &(&1["memberRelation"] == "open_in_your_repo"))
    assert length(repo_pr_items) == 11
    refute Map.has_key?(by_url, "https://github.com/acme/r5/pull/501")

    assert Comma.MemberSourceItems.relationship_priority("open_in_your_repo") ==
             Comma.MemberSourceItems.relationship_priority("failed_in_your_repo")
  end

  test "GitHub skips watched-repo PR supplement when notification subject lookup fails transiently",
       ctx do
    now = SystemsClock.utc_now() |> DateTime.to_iso8601()
    pulls_hits = :atomics.new(1, [])

    source =
      ctx
      |> github_source()
      |> Map.put("memberTargets", %{"repos" => ["acme/r1"]})

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      cond do
        conn.request_path == "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        conn.request_path == "/search/issues" and
            String.contains?(params["q"] || "", "review-requested:") ->
          Req.Test.json(conn, %{
            "incomplete_results" => false,
            "items" => [
              %{
                "id" => 1001,
                "number" => 1,
                "title" => "acme/r1 #1",
                "html_url" => "https://github.com/acme/r1/pull/1",
                "state" => "open",
                "updated_at" => now,
                "pull_request" => %{}
              }
            ]
          })

        conn.request_path == "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        conn.request_path == "/graphql" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          if Jason.decode!(body)["query"] =~ "issueOrPullRequest" do
            Plug.Conn.send_resp(conn, 503, "")
          else
            Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})
          end

        conn.request_path == "/notifications" ->
          Req.Test.json(conn, [
            %{
              "id" => "n-pr-88",
              "reason" => "comment",
              "updated_at" => now,
              "subject" => %{
                "type" => "PullRequest",
                "url" => "https://api.github.com/repos/acme/r1/pulls/88",
                "title" => "PR waiting on subject"
              },
              "repository" => %{
                "full_name" => "acme/r1",
                "html_url" => "https://github.com/acme/r1"
              }
            }
          ])

        conn.request_path == "/repos/acme/r1/actions/runs" ->
          Req.Test.json(conn, %{
            "workflow_runs" => [
              %{
                "id" => 501,
                "name" => "CI",
                "head_branch" => "main",
                "run_attempt" => 1,
                "conclusion" => "failure",
                "html_url" => "https://github.com/acme/r1/actions/runs/501",
                "updated_at" => now
              }
            ]
          })

        conn.request_path == "/repos/acme/r1/pulls" ->
          :atomics.add(pulls_hits, 1, 1)

          Req.Test.json(conn, [
            %{
              "id" => 9088,
              "number" => 88,
              "title" => "PR waiting on subject",
              "html_url" => "https://github.com/acme/r1/pull/88",
              "url" => "https://api.github.com/repos/acme/r1/pulls/88",
              "state" => "open",
              "draft" => false,
              "updated_at" => now,
              "user" => %{"id" => 99, "login" => "CommaBot"}
            }
          ])

        true ->
          Req.Test.json(conn, [])
      end
    end)

    assert {:ok, %{"issues" => items} = data, _identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    assert :atomics.get(pulls_hits, 1) == 0
    urls = Enum.map(items, & &1["html_url"])
    refute "https://github.com/acme/r1/pull/88" in urls
    assert "https://github.com/acme/r1/pull/1" in urls
    assert "https://github.com/acme/r1/actions/runs/501" in urls
    assert data.source_warnings == [{:oauth_provider_http, 503}]
  end

  test "GitHub watched-repo PRs skip malformed or missing user entries without failing the read",
       ctx do
    now = SystemsClock.utc_now() |> DateTime.to_iso8601()

    source =
      ctx
      |> github_source()
      |> Map.put("memberTargets", %{"repos" => ["acme/r1"]})

    valid_pr = fn num ->
      %{
        "id" => 9000 + num,
        "number" => num,
        "title" => "acme/r1 ##{num}",
        "html_url" => "https://github.com/acme/r1/pull/#{num}",
        "url" => "https://api.github.com/repos/acme/r1/pulls/#{num}",
        "state" => "open",
        "draft" => false,
        "updated_at" => now,
        "user" => %{"id" => 99, "login" => "CommaBot"}
      }
    end

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      cond do
        conn.request_path == "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        conn.request_path == "/search/issues" and
            String.contains?(params["q"] || "", "review-requested:") ->
          Req.Test.json(conn, %{
            "incomplete_results" => false,
            "items" => [
              %{
                "id" => 1001,
                "number" => 1,
                "title" => "acme/r1 #1",
                "html_url" => "https://github.com/acme/r1/pull/1",
                "state" => "open",
                "updated_at" => now,
                "pull_request" => %{}
              }
            ]
          })

        conn.request_path == "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        conn.request_path == "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        conn.request_path == "/repos/acme/r1/actions/runs" ->
          Req.Test.json(conn, %{"workflow_runs" => []})

        conn.request_path == "/repos/acme/r1/pulls" ->
          Req.Test.json(conn, [
            Map.put(valid_pr.(10), "user", "not-a-map"),
            Map.delete(valid_pr.(11), "user"),
            Map.put(valid_pr.(12), "user", %{"id" => "99", "login" => "bad-id"}),
            Map.put(valid_pr.(13), "html_url", ""),
            valid_pr.(20),
            valid_pr.(21),
            valid_pr.(22),
            valid_pr.(23)
          ])

        true ->
          Req.Test.json(conn, [])
      end
    end)

    assert {:ok, %{"issues" => items}, _identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    by_url = Map.new(items, &{&1["html_url"], &1["memberRelation"]})
    assert by_url["https://github.com/acme/r1/pull/1"] == "review_requested_from_you"
    assert by_url["https://github.com/acme/r1/pull/20"] == "open_in_your_repo"
    assert by_url["https://github.com/acme/r1/pull/21"] == "open_in_your_repo"
    assert by_url["https://github.com/acme/r1/pull/22"] == "open_in_your_repo"
    refute Map.has_key?(by_url, "https://github.com/acme/r1/pull/10")
    refute Map.has_key?(by_url, "https://github.com/acme/r1/pull/11")
    refute Map.has_key?(by_url, "https://github.com/acme/r1/pull/12")
    refute Map.has_key?(by_url, "")
    refute Map.has_key?(by_url, "https://github.com/acme/r1/pull/23")
  end

  test "GitHub uses live numeric identity and only assigned open work", ctx do
    source = github_source(ctx)

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/user"
      Req.Test.json(conn, %{"id" => 42, "login" => "renamed-user"})
    end)

    # All member reads run concurrently, in any order.
    test = SystemsRuntime.Proc.self()

    Req.Test.expect(__MODULE__, 5, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      case {conn.request_path, params["q"]} do
        {"/issues", _query} ->
          assert params["filter"] == "assigned"
          # Assigned work nobody touched for a month stays out of the Routine.
          assert {:ok, since, 0} = DateTime.from_iso8601(params["since"])
          assert_in_delta DateTime.diff(SystemsClock.utc_now(), since, :day), 30, 1
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer member-token"]
          SystemsRuntime.Proc.send(test, {:github_read, :assigned})

          Req.Test.json(conn, [
            github_issue(1, 42),
            github_issue(2, 99),
            Map.put(github_issue(3, 42), "state", "closed"),
            github_issue(1, 42)
          ])

        {"/search/issues", "is:pr is:open review-requested:renamed-user updated:>=" <> date} ->
          # A review request untouched for a month stays out of the Routine.
          assert Date.diff(DateTime.to_date(SystemsClock.utc_now()), Date.from_iso8601!(date)) in 29..31
          SystemsRuntime.Proc.send(test, {:github_read, :reviews})

          Req.Test.json(conn, %{
            "items" => [Map.put(github_issue(4, 99), "pull_request", %{})],
            "incomplete_results" => false
          })

        {"/search/issues", "mentions:renamed-user is:open updated:>=" <> date} ->
          assert date =~ ~r/^\d{4}-\d{2}-\d{2}$/
          SystemsRuntime.Proc.send(test, {:github_read, :mentions})
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        {"/graphql", _query} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          assert "is:pr is:open author:renamed-user updated:>=" <> date =
                   Jason.decode!(body)["variables"]["query"]

          assert Date.diff(DateTime.to_date(SystemsClock.utc_now()), Date.from_iso8601!(date)) in 29..31
          SystemsRuntime.Proc.send(test, {:github_read, :authored})
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        {"/notifications", _query} ->
          assert params["all"] == "true"
          assert {:ok, since, 0} = DateTime.from_iso8601(params["since"])
          assert_in_delta DateTime.diff(SystemsClock.utc_now(), since, :day), 7, 1
          SystemsRuntime.Proc.send(test, {:github_read, :notifications})
          Req.Test.json(conn, [])
      end
    end)

    assert {:ok,
            %{
              "issues" => [
                %{"id" => 4, "memberRelation" => "review_requested_from_you"},
                %{"id" => 1}
              ]
            }, identity} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    assert identity["provider_user_id"] == "42"

    for read <- [:assigned, :reviews, :mentions, :authored, :notifications],
        do: assert_received({:github_read, ^read})
  end

  test "GitHub adds open work that mentions the member with the mentioning comment", ctx do
    source = github_source(ctx)
    now = SystemsClock.utc_now() |> DateTime.to_iso8601()

    mentioned =
      github_issue(7, 99)
      |> Map.merge(%{
        "body" => "Background from last month.",
        "updated_at" => now,
        "comments_url" => "https://api.github.com/repos/example/project/issues/7/comments"
      })

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/issues" ->
          Req.Test.json(conn, [Map.put(github_issue(1, 42), "updated_at", now)])

        "/search/issues" ->
          items = if params["q"] =~ "mentions:member", do: [mentioned], else: []
          Req.Test.json(conn, %{"items" => items, "incomplete_results" => false})

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        "/notifications" ->
          Req.Test.json(conn, [])

        "/repos/example/project/issues/7/comments" ->
          assert params["since"]

          Req.Test.json(conn, [
            %{
              "id" => 70,
              "body" => "@member2 please look",
              "html_url" => "https://github.com/example/project/issues/7#issuecomment-70"
            },
            %{
              "id" => 71,
              "body" => "@member can you confirm the fix on staging?",
              "html_url" => "https://github.com/example/project/issues/7#issuecomment-71"
            }
          ])
      end
    end)

    assert {:ok, %{"issues" => [mention, assigned]}, _} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    assert mention["memberRelation"] == "mentioned_you"
    assert mention["html_url"] == "https://github.com/example/project/issues/7#issuecomment-71"
    assert mention["context"]["text"] =~ "can you confirm the fix on staging?"
    assert assigned["memberRelation"] == "assigned_to_you"
  end

  test "GitHub adds the member's open pull requests with their checks and review, and their inbox",
       ctx do
    source = github_source(ctx)
    test = SystemsRuntime.Proc.self()
    now = SystemsClock.utc_now() |> DateTime.to_iso8601()

    repository = %{
      "full_name" => "example/project",
      "html_url" => "https://github.com/example/project"
    }

    notification = fn id, reason, type, url, title ->
      %{
        "id" => id,
        "reason" => reason,
        "updated_at" => now,
        "subject" => %{"type" => type, "url" => url, "title" => title},
        "repository" => repository
      }
    end

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/issues" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        "/graphql" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          request = Jason.decode!(body)

          if request["query"] =~ "issueOrPullRequest" do
            SystemsRuntime.Proc.send(test, {:subjects, request["variables"]})

            index = fn number ->
              Enum.find(request["variables"], &match?({"k" <> _, ^number}, &1))
            end

            {"k" <> merged, _} = index.(6)
            {"k" <> hidden, _} = index.(8)

            # GitHub answers each lookup alone: an unreadable subject is null.
            Req.Test.json(conn, %{
              "data" => %{
                ("s" <> merged) => %{
                  "issueOrPullRequest" => %{
                    "state" => "MERGED",
                    "comments" => %{
                      "nodes" => [
                        %{"author" => %{"login" => "member"}, "body" => "Thanks, merged."}
                      ]
                    }
                  }
                },
                ("s" <> hidden) => nil
              },
              "errors" => [%{"type" => "NOT_FOUND"}]
            })
          else
            Req.Test.json(conn, %{
              "data" => %{
                "search" => %{
                  "nodes" => [
                    %{
                      "databaseId" => 501,
                      "number" => 5,
                      "title" => "Fix the importer",
                      "url" => "https://github.com/example/project/pull/5",
                      "state" => "OPEN",
                      "isDraft" => false,
                      "updatedAt" => now,
                      "reviewDecision" => "CHANGES_REQUESTED",
                      "commits" => %{
                        "nodes" => [
                          %{"commit" => %{"statusCheckRollup" => %{"state" => "FAILURE"}}}
                        ]
                      }
                    },
                    # The search can return items that are not pull requests.
                    %{}
                  ]
                }
              }
            })
          end

        "/notifications" ->
          Req.Test.json(conn, [
            notification.(
              "1",
              "author",
              "PullRequest",
              "https://api.github.com/repos/example/project/pulls/5",
              "Fix the importer"
            ),
            notification.(
              "6",
              "author",
              "PullRequest",
              "https://api.github.com/repos/example/project/pulls/6",
              "Merged importer fix"
            ),
            notification.(
              "2",
              "ci_activity",
              "CheckSuite",
              nil,
              "CI workflow run failed for main branch"
            ),
            notification.(
              "3",
              "comment",
              "Issue",
              "https://api.github.com/repos/example/project/issues/8",
              "Importer drops rows"
            ),
            notification.(
              "4",
              "subscribed",
              "Issue",
              "https://api.github.com/repos/example/project/issues/9",
              "Watched repository activity"
            ),
            notification.(
              "5",
              "mention",
              "Issue",
              "https://api.github.com/repos/example/project/issues/10",
              "Read by the mention search"
            )
          ])
      end
    end)

    assert {:ok, %{"issues" => [authored, merged, ci, comment]} = data, _} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    # One request reads the issues and pull requests that the inbox names.
    assert_received {:subjects, variables}
    refute_received {:subjects, _}

    assert variables
           |> Map.filter(fn {key, _} -> key =~ ~r/^k/ end)
           |> Map.values()
           |> Enum.sort() ==
             [5, 6, 8]

    refute Map.has_key?(data, :source_warnings)

    assert authored["memberRelation"] == "authored_by_you"
    assert authored["html_url"] == "https://github.com/example/project/pull/5"
    assert authored["context"]["text"] =~ "checks: FAILURE"
    assert authored["context"]["text"] =~ "review: CHANGES_REQUESTED"

    # The member's merged pull request says that it is resolved.
    assert merged["memberRelation"] == "notified_you"
    assert merged["context"]["text"] =~ "reason: author"
    assert merged["context"]["text"] =~ "state: merged"
    assert merged["context"]["text"] =~ "latest_comment: you: Thanks, merged."

    assert ci["memberRelation"] == "notified_you"
    assert ci["html_url"] == "https://github.com/example/project/actions"
    assert ci["context"]["text"] =~ "reason: ci_activity"

    assert comment["html_url"] == "https://github.com/example/project/issues/8"
    assert comment["context"]["text"] =~ "reason: comment"
    refute comment["context"]["text"] =~ "state:"

    # The proactive pool reads the same candidates.
    source = Map.merge(source, %{"enabled" => true, "appName" => "GitHub"})

    assert {:ok, %{facts: facts, failures: []}} =
             CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
               member_user_id: "user"
             )

    context =
      Comma.RecommendationDraft.prepare(
        facts,
        Comma.Recommendations.source_evidence(facts),
        "member"
      )

    assert context
           |> Comma.RecommendationMemberSelection.candidates()
           |> Enum.map(&{&1["url"], &1["relationship"]}) == [
             {"https://github.com/example/project/pull/5", "authored_by_you"},
             {"https://github.com/example/project/pull/6", "notified_you"},
             {"https://github.com/example/project/actions", "notified_you"},
             {"https://github.com/example/project/issues/8", "notified_you"}
           ]
  end

  test "Linear adds recent open inbox mentions before assigned issues", ctx do
    now = SystemsClock.utc_now()
    at = fn days -> now |> DateTime.add(-days * 86_400) |> DateTime.to_iso8601() end

    notification = fn type, created, extra ->
      Map.merge(
        %{
          "type" => type,
          "createdAt" => created,
          "archivedAt" => nil,
          "issue" => %{
            "id" => "i-9",
            "identifier" => "ENG-9",
            "title" => "Checkout errors",
            "url" => "https://linear.app/team/issue/ENG-9",
            "state" => %{"type" => "started"}
          },
          "comment" => %{
            "id" => "c-9",
            "body" => "@member can you confirm the rollback?",
            "url" => "https://linear.app/team/issue/ENG-9#comment-c9"
          }
        },
        extra
      )
    end

    Req.Test.expect(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(body)["query"] =~ "notifications(first: 50)"

      Req.Test.json(
        conn,
        response([issue("mine", "viewer", "started")], [
          notification.("issueCommentMention", at.(1), %{}),
          notification.("issueCommentMention", at.(1), %{"archivedAt" => at.(0)}),
          notification.("issueCommentMention", at.(9), %{}),
          notification.("issueNewComment", at.(1), %{})
        ])
      )
    end)

    assert {:ok, %{"issues" => %{"nodes" => [mention, assigned]}}, _} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", ctx.source)

    assert mention["memberRelation"] == "mentioned_you"
    assert mention["url"] == "https://linear.app/team/issue/ENG-9#comment-c9"
    assert mention["context"]["text"] =~ "can you confirm the rollback?"
    assert assigned["id"] == "mine"
  end

  test "private GitHub PR preview reads real details without a Routine profile only for its bound owner",
       ctx do
    source = github_source(ctx)
    href = "https://github.com/AFK-surf/Cue/pull/2490?token=never-forward"

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/user"
      Req.Test.json(conn, %{"id" => 42, "login" => "member"})
    end)

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/repos/AFK-surf/Cue/pulls/2490"
      assert conn.query_string == ""

      Req.Test.json(conn, %{
        "number" => 2490,
        "title" => "Real private title",
        "state" => "open",
        "draft" => true,
        "user" => %{"login" => "author", "avatar_url" => nil},
        "base" => %{"repo" => %{"full_name" => "AFK-surf/Cue"}}
      })
    end)

    assert {:ok,
            %{
              "title" => "Real private title",
              "state" => "draft",
              "author" => %{"login" => "author"}
            }} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               source["connectionId"],
               "user"
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               source["connectionId"],
               "other-member"
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               Map.put(ctx.workspace, "id", "other-workspace"),
               href,
               source["connectionId"],
               "user"
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               "another-source",
               "user"
             )
  end

  test "private PR preview withholds result when a connection is revoked during read", ctx do
    source = github_source(ctx) |> Map.put("enabled", true)

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/user"
      Req.Test.json(conn, %{"id" => 42, "login" => "member"})
    end)

    Req.Test.expect(__MODULE__, fn conn ->
      key = SalixStore.Keys.ctl_oauth_group_binding("group", source["connectionId"])
      {:ok, _} = Salix.Control.Store.update_record(key, &Map.put(&1, "enabled", false))

      Req.Test.json(conn, %{
        "number" => 2490,
        "title" => "Secret",
        "state" => "open",
        "base" => %{"repo" => %{"full_name" => "AFK-surf/Cue"}}
      })
    end)

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview(
               ctx.workspace,
               [source],
               "https://github.com/AFK-surf/Cue/pull/2490",
               source["connectionId"],
               "user"
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview(
               ctx.workspace,
               [source],
               "https://github.com/AFK-surf/Cue/pull/2490",
               source["connectionId"],
               "user"
             )
  end

  test "private PR preview rejects mismatched payload without inventing a title", ctx do
    source = github_source(ctx) |> Map.put("enabled", true)

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"id" => 42, "login" => "member"})
    end)

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "number" => 2490,
        "title" => "Other repo title",
        "state" => "open",
        "base" => %{"repo" => %{"full_name" => "other/repo"}}
      })
    end)

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview(
               ctx.workspace,
               [source],
               "https://github.com/AFK-surf/Cue/pull/2490",
               source["connectionId"],
               "user"
             )
  end

  test "GitHub rejects wrong token owner before reading work and rebind during read", ctx do
    source = github_source(ctx)

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"id" => 99, "login" => "other"})
    end)

    assert {:error, :member_source_identity_mismatch} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"id" => 42, "login" => "member"})
    end)

    Req.Test.expect(__MODULE__, fn conn ->
      {:ok, connection} = SalixStore.OAuth.get("github-1")
      :ok = SalixStore.OAuth.put("github-2", Map.put(connection, "connection_id", "github-2"))
      {:ok, _, _} = OAuthBindings.put("tenant", "group", "github", "github", "github-2")
      Req.Test.json(conn, [github_issue(1, 42)])
    end)

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})
    end)

    Req.Test.expect(__MODULE__, 3, fn conn ->
      Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})
    end)

    assert {:error, :member_source_changed} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)
  end

  test "GitHub empty work is distinct from denied provider access", ctx do
    source = github_source(ctx)

    github = fn work ->
      Req.Test.stub(__MODULE__, fn conn ->
        if conn.request_path == "/user",
          do: Req.Test.json(conn, %{"id" => 42, "login" => "member"}),
          else: work.(conn)
      end)
    end

    github.(fn conn ->
      case conn.request_path do
        path when path in ["/issues", "/notifications"] ->
          Req.Test.json(conn, [])

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})
      end
    end)

    assert {:ok, %{"issues" => []} = empty, _} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    refute Map.has_key?(empty, :source_warnings)

    github.(&Plug.Conn.send_resp(&1, 403, "denied"))

    assert {:error, {:oauth_provider_http, 403}} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)
  end

  test "GitHub keeps readable work when one query fails, search is incomplete or comments are unreadable",
       ctx do
    source = github_source(ctx)
    now = SystemsClock.utc_now() |> DateTime.to_iso8601()
    review = github_issue(3, 99) |> Map.merge(%{"pull_request" => %{}, "updated_at" => now})

    mentioned =
      github_issue(7, 99)
      |> Map.merge(%{
        "body" => "Can @member check the rollout?",
        "updated_at" => now,
        "comments_url" => "https://api.github.com/repos/example/project/issues/7/comments"
      })

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/issues" ->
          Plug.Conn.send_resp(conn, 502, "")

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        "/notifications" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          if params["q"] =~ "review-requested",
            do: Req.Test.json(conn, %{"items" => [review], "incomplete_results" => true}),
            else: Req.Test.json(conn, %{"items" => [mentioned], "incomplete_results" => false})

        "/repos/example/project/issues/7/comments" ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    assert {:ok, %{"issues" => [pr, mention]} = data, _} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    assert pr["memberRelation"] == "review_requested_from_you"
    # The mention keeps the issue text when its comments cannot be read.
    assert mention["memberRelation"] == "mentioned_you"
    assert mention["context"]["text"] =~ "Can @member check the rollout?"
    assert data.source_warnings == [{:oauth_provider_http, 502}]
  end

  test "Notion keeps the task databases it can read when one is throttled and drops stale tasks" do
    now = SystemsClock.utc_now()
    recent = now |> DateTime.add(-3600) |> DateTime.to_iso8601()
    stale = now |> DateTime.add(-31 * 86_400) |> DateTime.to_iso8601()
    far_future = now |> DateTime.add(600) |> DateTime.to_iso8601()

    database = fn id ->
      %{
        "id" => id,
        "properties" => %{
          "Owner" => %{"type" => "people", "id" => "owner"},
          "Status" => %{
            "type" => "status",
            "id" => "status",
            "status" => %{
              "options" => [
                %{"id" => "open", "name" => "In progress"},
                %{"id" => "done", "name" => "Done"}
              ],
              "groups" => [%{"option_ids" => ["open"]}, %{"option_ids" => ["done"]}]
            }
          }
        }
      }
    end

    task = fn id, edited_at ->
      %{
        "id" => id,
        "url" => "https://www.notion.so/" <> id,
        "last_edited_time" => edited_at,
        "parent" => %{"data_source_id" => "tasks"},
        "properties" => %{
          "Owner" => %{"id" => "owner", "type" => "people", "people" => [%{"id" => "member"}]},
          "Status" => %{
            "id" => "status",
            "type" => "status",
            "status" => %{"name" => "In progress"}
          },
          "Name" => %{"type" => "title", "title" => [%{"plain_text" => "Ship the guide"}]}
        }
      }
    end

    dirty_doc = %{
      "id" => "dirty-doc",
      "url" => "https://www.notion.so/dirty-doc",
      "created_by" => %{"id" => "member"},
      "created_time" => recent,
      "last_edited_by" => %{"id" => "other"},
      "last_edited_time" => "not-a-timestamp",
      "properties" => %{
        "Name" => %{"type" => "title", "title" => [%{"plain_text" => "Fresh draft"}]}
      }
    }

    request = fn
      "notion_self", :get, _url, _options ->
        {:ok, %{"bot" => %{"owner" => %{"type" => "user", "user" => %{"id" => "member"}}}}}

      "notion", :post, "https://api.notion.com/v1/search", options ->
        case get_in(options, [:json, "filter", "value"]) do
          "data_source" -> {:ok, %{"values" => [database.("busy"), database.("tasks")]}}
          "page" -> {:ok, %{"values" => [dirty_doc]}}
        end

      "notion", :post, "https://api.notion.com/v1/data_sources/busy/query", _options ->
        {:error, {:oauth_provider_http, 429}}

      "notion", :post, "https://api.notion.com/v1/data_sources/tasks/query", options ->
        assert Enum.any?(
                 get_in(options, [:json, "filter", "and"]) || [],
                 &match?(
                   %{
                     "timestamp" => "last_edited_time",
                     "last_edited_time" => %{"on_or_after" => _}
                   },
                   &1
                 )
               )

        {:ok,
         %{
           "values" => [
             task.("task", recent),
             task.("stale-task", stale),
             task.("future-task", far_future)
           ]
         }}

      "notion", :get, "https://api.notion.com/v1/blocks/dirty-doc/children", _options ->
        {:ok, %{"values" => []}}
    end

    assert {:ok,
            %{
              "values" => [
                %{"id" => "task", "memberRelation" => "involves_you", "modifiedTime" => ^recent},
                %{
                  "id" => "dirty-doc",
                  "memberRelation" => "edited_by_you",
                  "modifiedTime" => ^recent
                }
              ]
            } = data} =
             CommaWeb.RecommendationNotionMemberSource.read(
               %{"provider_user_id" => "member"},
               request,
               now
             )

    assert data.source_warnings == [{:oauth_provider_http, 429}]
  end

  test "truncated old GitHub items remain excluded", ctx do
    source = github_source(ctx) |> Map.put("enabled", true)

    result =
      Enum.find_value(210..212, fn size ->
        Req.Test.stub(__MODULE__, fn conn ->
          case conn.request_path do
            "/user" ->
              Req.Test.json(conn, %{"id" => 42, "login" => "member"})

            "/issues" ->
              Req.Test.json(
                conn,
                Enum.map(1..40, fn id ->
                  github_issue(id, 42)
                  |> Map.put("title", String.duplicate("a", size))
                  |> Map.put("updated_at", "2026-03-01T00:00:00Z")
                end)
              )

            "/search/issues" ->
              Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

            "/graphql" ->
              Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

            "/notifications" ->
              Req.Test.json(conn, [])
          end
        end)

        {:ok, %{facts: [fact]}} =
          CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
            member_user_id: "user",
            now: ~U[2026-09-19 00:00:00Z]
          )

        data = fact["data"]
        records = get_in(data, ["value", "issues"]) || data["issues"]

        refs =
          Map.new(records, fn r ->
            {to_string(r["id"]), %{"sourceId" => fact["sourceId"], "href" => r["html_url"]}}
          end)

        candidates =
          Comma.RecommendationMemberSelection.candidates(%{
            sources: %{"github" => fact},
            references: refs,
            prepared_at: ~U[2026-09-19 00:00:00Z]
          })

        if candidates != [], do: {size, candidates}
      end)

    assert is_nil(result), "stale GitHub admitted after collector truncation: #{inspect(result)}"
  end

  test "managed preview discovery matches the dispatch registry and unknown kinds fail closed",
       ctx do
    assert CommaWeb.RecommendationLinkPreview.managed_toolkits() == ~w(github linear notion slack)
    refute CommaWeb.RecommendationLinkPreview.managed_toolkit?("outlook")

    assert {:error, :not_found} =
             RecommendationOAuthSource.preview_managed(
               ctx.workspace,
               "user",
               Map.put(ctx.source, "appId", "outlook"),
               {:linear_issue, "ENG-1"}
             )
  end

  test "Linear pinned issue needs live viewer, organization and exact identifier", ctx do
    href = "https://linear.app/team/issue/ENG-9?not-forwarded=secret"

    reply = fn viewer, identifier ->
      %{
        "data" => %{
          "viewer" => %{"id" => viewer},
          "organization" => %{"id" => "organization"},
          "issue" => %{"identifier" => identifier, "title" => "Private issue", "url" => href}
        }
      }
    end

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/graphql"
      assert conn.method == "POST"
      Req.Test.json(conn, reply.("viewer", "ENG-9"))
    end)

    assert {:ok, %{"kind" => "linear_issue", "title" => "Private issue"}} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               ctx.source["connectionId"],
               "user"
             )

    Req.Test.expect(__MODULE__, fn conn -> Req.Test.json(conn, reply.("stranger", "ENG-9")) end)

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               ctx.source["connectionId"],
               "user"
             )

    Req.Test.expect(__MODULE__, fn conn -> Req.Test.json(conn, reply.("viewer", "OTHER-9")) end)

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               ctx.source["connectionId"],
               "user"
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               ctx.source["connectionId"],
               "another-user"
             )
  end

  test "Notion page uses exact id and denies mismatched provider object", ctx do
    connection = %{
      ctx.connection
      | "provider" => "notion",
        "metadata" => %{
          "metadata" => %{
            "owner" => %{"type" => "user", "user" => %{"id" => "notion-user"}},
            "workspace_id" => "notion-space"
          }
        }
    }

    :ok = SalixStore.OAuth.put("conn-1", connection)
    {:ok, binding, nil} = OAuthBindings.put("tenant", "group", "notion", "notion", "conn-1")
    href = "https://notion.so/4b8e7d0d9f1a4ed89d6ba8d11080a812"
    source_id = binding["binding_id"]

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/pages/4b8e7d0d-9f1a-4ed8-9d6b-a8d11080a812"

      Req.Test.json(conn, %{
        "object" => "page",
        "id" => "4b8e7d0d-9f1a-4ed8-9d6b-a8d11080a812",
        "properties" => %{
          "Name" => %{"type" => "title", "title" => [%{"plain_text" => "Private plan"}]}
        }
      })
    end)

    assert {:ok, %{"title" => "Private plan"}} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               source_id,
               "user"
             )

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "object" => "page",
        "id" => "11111111-1111-1111-1111-111111111111",
        "properties" => %{}
      })
    end)

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               source_id,
               "user"
             )
  end

  test "managed Slack requires member/team/host and exact message timestamp", ctx do
    source = slack_source(ctx)
    href = "https://workspace.slack.com/archives/C123456/p1786900000000200"

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/auth.test"

      Req.Test.json(conn, %{
        "ok" => true,
        "user_id" => "UMEMBER",
        "team_id" => "TWORKSPACE",
        "url" => "https://workspace.slack.com/"
      })
    end)

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/conversations.history"

      Req.Test.json(conn, %{
        "ok" => true,
        "messages" => [%{"ts" => "1786900000.000200", "text" => "Private update"}]
      })
    end)

    # The channel name is a best-effort garnish after the message read.
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/conversations.info"
      Req.Test.json(conn, %{"ok" => false, "error" => "channel_not_found"})
    end)

    assert {:ok, %{"text" => "Private update"}} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               source["connectionId"],
               "user"
             )

    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "ok" => true,
        "user_id" => "UMEMBER",
        "team_id" => "TOTHER",
        "url" => "https://workspace.slack.com/"
      })
    end)

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               source["connectionId"],
               "user"
             )
  end

  test "managed Slack reply selects exact child when the parent is returned first", ctx do
    source = slack_source(ctx)

    href =
      "https://workspace.slack.com/archives/C123456/p1786900000000200?thread_ts=1786900000.000100"

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/auth.test"

      Req.Test.json(conn, %{
        "ok" => true,
        "user_id" => "UMEMBER",
        "team_id" => "TWORKSPACE",
        "url" => "https://workspace.slack.com/"
      })
    end)

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/conversations.replies"

      Req.Test.json(conn, %{
        "ok" => true,
        "messages" => [
          %{"ts" => "1786900000.000100", "text" => "Parent secret"},
          %{"ts" => "1786900000.000200", "text" => "Exact reply"}
        ]
      })
    end)

    # The channel name is a best-effort garnish after the message read.
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/conversations.info"
      Req.Test.json(conn, %{"ok" => false, "error" => "channel_not_found"})
    end)

    assert {:ok, %{"text" => "Exact reply"}} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               ctx.workspace,
               href,
               source["connectionId"],
               "user"
             )
  end

  for provider <- ~w(feishu lark) do
    test "#{provider} reads the anchored discussion with the member token and keeps only human evidence",
         ctx do
      provider = unquote(provider)
      {scope, anchor} = lark_discussion(ctx, provider)
      grant = scope.grants[provider]
      assert grant.subject == "#{provider}:tk:ou_me"
      root = Comma.ProactiveRootIdentity.root("user", "workspace", grant.subject, anchor)
      human = im_message("om_a", "user", "@_user_1 ship CSV")
      bot = im_message("om_b", "app", String.duplicate("log", 2000))
      deleted = Map.put(human, "deleted", true)
      page = %{"items" => [bot, human, deleted], "has_more" => false}

      stub_im(provider, fn conn ->
        assert conn.request_path == "/open-apis/im/v1/messages"
        query = Plug.Conn.fetch_query_params(conn).query_params
        assert query["container_id"] == "oc_launch"
        assert query["container_id_type"] == "chat"
        assert query["sort_type"] == "ByCreateTimeAsc"

        case query["page_size"] do
          "1" -> im_data(conn, %{"items" => [human], "has_more" => true})
          "50" -> im_data(conn, page)
        end
      end)

      assert {:ok, %{"subject" => subject} = probe} = Provider.read(:access, anchor, scope)
      assert subject == grant.subject
      refute Map.has_key?(probe, "messages")
      assert {:ok, read} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{})
      assert read["complete"]

      assert [
               %{
                 "id" => "om_a",
                 "author_id" => "ou_writer",
                 "text" => "@Ada ship CSV"
               }
             ] = read["messages"]

      assert CommaWeb.ProactiveTr.owner_responsible?(read)
      refute CommaWeb.ProactiveTr.quiet_at?(read, 1_800_000_179_999)
      assert CommaWeb.ProactiveTr.quiet_at?(read, 1_800_000_180_000)
      assert {:ok, ^anchor} = SalixStore.ProactiveKernel.anchor(read["url"])
      assert {:ok, edge} = Provider.read(:edge, anchor, scope)
      assert edge["content"] == "[om_a] @Ada ship CSV"
      assert is_binary(edge["content_sha256"])
      assert [%{"bot" => true}, _] = edge["messages"]
      assert edge["title"] == "@Ada ship CSV"

      stub_im(provider, &im_data(&1, %{page | "has_more" => true}))
      assert {:ok, %{"complete" => false}} = Provider.read(:thread, anchor, scope)

      text = String.duplicate("文", 1500)
      long = im_message("om_a", "user", text)
      stub_im(provider, &im_data(&1, %{page | "items" => [long]}))

      assert {:ok, %{"complete" => false, "messages" => [cut]}} =
               Provider.read(:thread, anchor, scope)

      assert byte_size(cut["text"]) == 3999 and String.valid?(cut["text"])
      assert cut["text_sha256"] == Base.encode16(:crypto.hash(:sha256, text), case: :lower)
    end

    test "#{provider} reads a topic or exact message without broadening to its chat", ctx do
      provider = unquote(provider)
      {scope, _} = lark_discussion(ctx, provider)
      {:ok, topic} = SalixStore.ProactiveKernel.anchor_from_key(provider, "#{provider}:omt_plan")
      {:ok, message} = SalixStore.ProactiveKernel.anchor_from_key(provider, "#{provider}:om_a")
      item = im_message("om_a", "user", "Approve")

      stub_im(provider, fn conn ->
        case conn.request_path do
          "/open-apis/im/v1/messages" ->
            assert %{"container_id_type" => "thread", "container_id" => "omt_plan"} =
                     Plug.Conn.fetch_query_params(conn).query_params

            im_data(conn, %{"items" => [item], "has_more" => false})

          "/open-apis/im/v1/messages/om_a" ->
            im_data(conn, %{"items" => [item]})
        end
      end)

      for a <- [topic, message] do
        assert {:ok, %{"complete" => true, "messages" => [%{"id" => "om_a"}], "url" => url}} =
                 Provider.read(:thread, a, scope)

        assert {:ok, ^a} = SalixStore.ProactiveKernel.anchor(url)
      end

      stub_im(
        provider,
        &im_data(&1, %{
          "items" => [%{item | "message_id" => "om_other", "thread_id" => "omt_other"}]
        })
      )

      for a <- [topic, message], do: assert({:error, :denied} = Provider.read(:access, a, scope))
    end

    test "#{provider} rejects a different member and distinguishes refusals from retryable reads",
         ctx do
      provider = unquote(provider)
      {scope, anchor} = lark_discussion(ctx, provider)
      assert {:error, :unsupported} = Provider.read(:thread, anchor, %{scope | grants: %{}})

      for auth <- [
            %{"open_id" => "ou_other"},
            %{},
            %{"open_id" => "ou_me", "tenant_key" => "other"}
          ] do
        stub_im(provider, fn _ -> flunk("read after identity mismatch") end, auth)
        assert {:error, :stale_subject} = Provider.read(:access, anchor, scope)
      end

      for {status, code, reason} <- [
            {403, 99_991_679, :denied},
            {200, 230_002, :denied},
            {429, 0, :transient},
            {503, 0, :transient},
            {400, 230_020, :transient},
            {200, 99_991_400, :transient},
            {200, 99_991_503, :transient}
          ] do
        stub_im(provider, fn conn ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"code" => code})
        end)

        assert {:error, ^reason} = Provider.read(:thread, anchor, scope)
      end

      stub_im(provider, fn conn ->
        {:ok, binding} = SalixStore.OAuth.get("conn-1")

        :ok =
          SalixStore.OAuth.put(
            "conn-1",
            put_in(binding, ["metadata", "metadata", "open_id"], "ou_other")
          )

        im_data(conn, %{"items" => [im_message("om_a", "user", "Late response")]})
      end)

      assert {:error, :stale_subject} = Provider.read(:access, anchor, scope)
    end

    test "#{provider} reads what waits for the member with their own sign-in", ctx do
      provider = unquote(provider)
      source = lark_source(ctx, provider)
      host = "#{provider}.test"
      key = :"#{provider}_api_base_url"
      previous = SystemsRuntime.get_env(:salix_im, key)
      SystemsRuntime.put_env(:salix_im, key, "https://#{host}/open-apis")
      on_exit(fn -> SystemsRuntime.put_env(:salix_im, key, previous) end)
      now = SystemsClock.utc_now() |> DateTime.to_unix(:millisecond)

      message = fn id, chat, sender, text, ago_ms ->
        %{
          "message_id" => id,
          "chat_id" => chat,
          "msg_type" => "text",
          "create_time" => Integer.to_string(now - ago_ms),
          "sender" => %{"id" => sender, "sender_name" => sender <> " name"},
          "mentions" => [%{"key" => "@_user_1", "id" => "ou_me", "name" => "Ada"}],
          "body" => %{"content" => Jason.encode!(%{"text" => text})}
        }
      end

      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.host == host
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer member-token"]
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        query = Plug.Conn.fetch_query_params(conn).query_params

        data =
          case conn.request_path do
            "/open-apis/authen/v1/user_info" ->
              %{"open_id" => "ou_me"}

            "/open-apis/im/v1/messages/search" ->
              filter = Jason.decode!(body)["filter"]
              assert filter["time_range"]["start_time"] < filter["time_range"]["end_time"]

              ids =
                if filter["is_at_me"],
                  do: ["om_mention_old", "om_mention", "om_mine"],
                  else: ["om_direct"]

              %{"items" => Enum.map(ids, &%{"meta_data" => %{"message_id" => &1}})}

            "/open-apis/im/v1/messages/mget" ->
              assert query["with_sender_name"] == "true"

              asked =
                for {"message_ids", id} <- URI.query_decoder(conn.query_string), do: id

              # Direct messages need their own scope: this sign-in lacks it,
              # and the group messages of the other batch stay readable.
              if asked == ["om_direct"] do
                :missing_scope
              else
                %{
                  "items" =>
                    Enum.filter(
                      [
                        message.("om_mention_old", "oc_launch", "ou_bo", "earlier", 60_000),
                        message.(
                          "om_mention",
                          "oc_launch",
                          "ou_bo",
                          "@_user_1 can you sign off?",
                          1_000
                        ),
                        message.("om_mine", "oc_other", "ou_me", "@_user_1 note to self", 1_000)
                      ],
                      &(&1["message_id"] in asked)
                    )
                }
              end

            "/open-apis/im/v1/chats/batch_query" ->
              assert Jason.decode!(body)["chat_ids"] == ["oc_launch"]
              %{"items" => [%{"chat_id" => "oc_launch", "name" => "Launch"}]}

            "/open-apis/calendar/v4/calendars/primary/events/instance_view" ->
              %{
                "items" => [
                  %{
                    "summary" => "Design review",
                    "self_rsvp_status" => "needs_action",
                    "app_link" => "https://applink.example/event/1",
                    "start_time" => %{"timestamp" => "1800000000"}
                  },
                  %{
                    "summary" => "Accepted already",
                    "self_rsvp_status" => "accept",
                    "app_link" => "https://applink.example/event/2"
                  }
                ]
              }
          end

        case data do
          :missing_scope ->
            conn
            |> Plug.Conn.put_status(400)
            |> Req.Test.json(%{"code" => 99_991_679, "msg" => "missing scope"})

          data ->
            Req.Test.json(conn, %{"code" => 0, "data" => data})
        end
      end)

      assert {:ok, %{"messages" => %{"matches" => records}} = read, identity} =
               RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

      assert %{"provider_user_id" => "ou_me", "provider_workspace_id" => "tk"} = identity

      applink = if provider == "feishu", do: "applink.feishu.cn", else: "applink.larksuite.com"

      # The newest mention per chat, the direct message, the unanswered
      # invitation; never the member's own message.
      assert read[:source_warnings] == [{:member_provider_error, "99991679"}]

      assert [
               %{
                 "text" => "@Ada can you sign off?",
                 "permalink" => mention_link,
                 "memberRelation" => "mentioned_you",
                 "chat" => "Launch",
                 "channelName" => "Launch"
               },
               %{
                 "text" => "Design review",
                 "permalink" => "https://applink.example/event/1",
                 "memberRelation" => "invited_you"
               }
             ] = records

      assert mention_link == "https://#{applink}/client/chat/open?openChatId=oc_launch"

      # A second read hits the cached chat name without calling chats/batch_query again.
      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/open-apis/authen/v1/user_info" ->
            Req.Test.json(conn, %{"code" => 0, "data" => %{"open_id" => "ou_me"}})

          "/open-apis/im/v1/messages/search" ->
            Req.Test.json(conn, %{
              "code" => 0,
              "data" => %{"items" => [%{"meta_data" => %{"message_id" => "om_mention"}}]}
            })

          "/open-apis/im/v1/messages/mget" ->
            Req.Test.json(conn, %{
              "code" => 0,
              "data" => %{
                "items" => [
                  message.(
                    "om_mention",
                    "oc_launch",
                    "ou_bo",
                    "@_user_1 can you sign off?",
                    1_000
                  )
                ]
              }
            })

          "/open-apis/calendar/v4/calendars/primary/events/instance_view" ->
            Req.Test.json(conn, %{"code" => 0, "data" => %{"items" => []}})

          "/open-apis/im/v1/chats/batch_query" ->
            flunk("expected cached Feishu/Lark chat name to avoid repeated batch_query")
        end
      end)

      assert {:ok, %{"messages" => %{"matches" => [%{"channelName" => "Launch"}]}}, _} =
               RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

      fact = %{
        "sourceId" => source["connectionId"],
        "appId" => provider,
        "appName" => "x",
        "toolkit" => provider,
        "data" => %{
          "messages" => %{"matches" => Enum.map(records, &Map.drop(&1, ~w(context quote)))}
        }
      }

      items = CommaWeb.MemberSourceIngest.items([fact])[source["connectionId"]]

      assert Enum.map(items, & &1["title"]) == ["@Ada can you sign off?", "Design review"]
    end
  end

  test "a Lark sign-in without a scope it needs is a reconnect failure", ctx do
    source = Map.merge(lark_source(ctx, "lark"), %{"enabled" => true, "appName" => "Lark"})

    Req.Test.stub(__MODULE__, fn conn ->
      if conn.request_path == "/open-apis/authen/v1/user_info" do
        Req.Test.json(conn, %{"code" => 0, "data" => %{"open_id" => "ou_me"}})
      else
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"code" => 99_991_679, "msg" => "missing scope"})
      end
    end)

    assert {:ok, %{facts: [], failures: [%{"class" => "reconnect", "appId" => "lark"}]}} =
             CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
               member_user_id: "user"
             )
  end

  test "Lark throttling stays a 429, which the read waits out", ctx do
    source = lark_source(ctx, "lark")
    {:ok, asked} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(__MODULE__, fn conn ->
      if conn.request_path == "/open-apis/authen/v1/user_info" do
        Req.Test.json(conn, %{"code" => 0, "data" => %{"open_id" => "ou_me"}})
      else
        Agent.update(asked, &(&1 + 1))

        conn
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"code" => 99_991_400, "msg" => "too many requests"})
      end
    end)

    assert {:error, {:oauth_provider_http, 429}} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    # Each of the three reads was asked again after the first throttle.
    assert Agent.get(asked, & &1) > 3
  end

  test "GitHub reads comments for mentions beyond the fifth and skips transient comment or subject failures",
       ctx do
    source = github_source(ctx)
    now = SystemsClock.utc_now() |> DateTime.to_iso8601()

    mentions =
      for n <- 1..7 do
        github_issue(n, 99)
        |> Map.merge(%{
          "body" => "Original body #{n}",
          "updated_at" => now,
          "comments_url" => "https://api.github.com/repos/example/project/issues/#{n}/comments"
        })
      end

    notification = fn id, type, url, title ->
      %{
        "id" => id,
        "reason" => "comment",
        "updated_at" => now,
        "subject" => %{"type" => type, "url" => url, "title" => title},
        "repository" => %{
          "full_name" => "example/project",
          "html_url" => "https://github.com/example/project"
        }
      }
    end

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/issues" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          items = if params["q"] =~ "mentions:member", do: mentions, else: []
          Req.Test.json(conn, %{"items" => items, "incomplete_results" => false})

        "/graphql" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          if Jason.decode!(body)["query"] =~ "issueOrPullRequest" do
            Plug.Conn.send_resp(conn, 503, "")
          else
            Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})
          end

        "/notifications" ->
          Req.Test.json(conn, [
            notification.(
              "n-issue",
              "Issue",
              "https://api.github.com/repos/example/project/issues/88",
              "Issue waiting on subject"
            ),
            notification.("n-ci", "CheckSuite", nil, "CI run failed")
          ])

        "/repos/example/project/issues/7/comments" ->
          Plug.Conn.send_resp(conn, 502, "")

        "/repos/example/project/issues/" <> rest ->
          [num, "comments"] = String.split(rest, "/")

          Req.Test.json(conn, [
            %{
              "id" => 700 + String.to_integer(num),
              "body" => "@member please review ##{num}",
              "html_url" =>
                "https://github.com/example/project/issues/#{num}#issuecomment-#{700 + String.to_integer(num)}"
            }
          ])
      end
    end)

    assert {:ok, %{"issues" => items} = data, _} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    # Mentions 1..6 (including the 6th) keep their comment URLs; mention 7 had a
    # transient 502 so it is skipped with a warning rather than switching to its
    # issue URL.
    urls = Enum.map(items, & &1["html_url"])
    assert "https://github.com/example/project/issues/6#issuecomment-706" in urls
    refute "https://github.com/example/project/issues/7" in urls

    # Transient subject GraphQL failure skips the issue notification (avoiding a
    # subject-less fingerprint flip) while keeping the non-GraphQL CI notification.
    refute "https://github.com/example/project/issues/88" in urls
    assert "https://github.com/example/project/actions" in urls
    assert data.source_warnings == [{:oauth_provider_http, 502}]
  end

  test "Lark transient chat-name failure skips degraded messages with a warning while missing scope keeps them readable",
       ctx do
    source = lark_source(ctx, "lark")
    now_ms = SystemsClock.system_time(:millisecond)

    message = %{
      "message_id" => "om_1",
      "chat_id" => "oc_1",
      "create_time" => Integer.to_string(now_ms - 1_000),
      "msg_type" => "text",
      "sender" => %{"id" => "ou_bo", "sender_name" => "Bo"},
      "body" => %{"content" => Jason.encode!(%{"text" => "Please approve"})}
    }

    run_with_batch_query = fn reply ->
      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/open-apis/authen/v1/user_info" ->
            Req.Test.json(conn, %{"code" => 0, "data" => %{"open_id" => "ou_me"}})

          "/open-apis/im/v1/messages/search" ->
            Req.Test.json(conn, %{
              "code" => 0,
              "data" => %{"items" => [%{"meta_data" => %{"message_id" => "om_1"}}]}
            })

          "/open-apis/im/v1/messages/mget" ->
            Req.Test.json(conn, %{"code" => 0, "data" => %{"items" => [message]}})

          "/open-apis/im/v1/chats/batch_query" ->
            reply.(conn)

          "/open-apis/calendar/v4/calendars/primary/events/instance_view" ->
            Req.Test.json(conn, %{
              "code" => 0,
              "data" => %{
                "items" => [
                  %{
                    "summary" => "Sync",
                    "self_rsvp_status" => "needs_action",
                    "app_link" => "https://applink.example/event/1",
                    "start_time" => %{"timestamp" => "1800000000"}
                  }
                ]
              }
            })
        end
      end)

      RecommendationOAuthSource.read_member(ctx.workspace, "user", source)
    end

    # Transient 502 omits degraded nameless messages and records a warning, keeping events.
    assert {:ok, %{"messages" => %{"matches" => [event]}} = read_502, _} =
             run_with_batch_query.(&Plug.Conn.send_resp(&1, 502, ""))

    assert event["text"] == "Sync"
    assert read_502[:source_warnings] == [{:oauth_provider_http, 502}]

    # Lark HTTP 400 + code 99991400 rate limit is transient: skips degraded messages and warns.
    assert {:ok, %{"messages" => %{"matches" => [event_rl]}} = read_rl, _} =
             run_with_batch_query.(fn conn ->
               conn
               |> Plug.Conn.put_status(400)
               |> Req.Test.json(%{"code" => 99_991_400, "msg" => "frequency limit"})
             end)

    assert event_rl["text"] == "Sync"
    assert read_rl[:source_warnings] == [{:member_provider_error, "99991400"}]

    # Permanent missing-scope error stays constant across polls, so messages stay readable.
    assert {:ok, %{"messages" => %{"matches" => [msg, _event]}}, _} =
             run_with_batch_query.(fn conn ->
               conn
               |> Plug.Conn.put_status(400)
               |> Req.Test.json(%{"code" => 99_991_679, "msg" => "missing scope"})
             end)

    assert msg["text"] == "Please approve"
  end

  test "GitHub treats 403 rate limits and GraphQL RATE_LIMITED as transient while keeping permanent 403 mentions",
       ctx do
    source = github_source(ctx)
    now = SystemsClock.utc_now() |> DateTime.to_iso8601()

    mentions =
      for n <- 1..3 do
        github_issue(n, 99)
        |> Map.merge(%{
          "body" => "Body #{n}",
          "updated_at" => now,
          "comments_url" => "https://api.github.com/repos/example/project/issues/#{n}/comments"
        })
      end

    Req.Test.stub(__MODULE__, fn conn ->
      params = Plug.Conn.fetch_query_params(conn).query_params

      case conn.request_path do
        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/issues" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          items = if params["q"] =~ "mentions:member", do: mentions, else: []
          Req.Test.json(conn, %{"items" => items, "incomplete_results" => false})

        "/graphql" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          if Jason.decode!(body)["query"] =~ "issueOrPullRequest" do
            # GitHub GraphQL rate limit returns HTTP 200 with data: nil and RATE_LIMITED error.
            Req.Test.json(conn, %{
              "data" => nil,
              "errors" => [%{"type" => "RATE_LIMITED", "message" => "API rate limit exceeded"}]
            })
          else
            Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})
          end

        "/notifications" ->
          Req.Test.json(conn, [
            %{
              "id" => "n-issue",
              "reason" => "comment",
              "updated_at" => now,
              "subject" => %{
                "type" => "Issue",
                "url" => "https://api.github.com/repos/example/project/issues/88",
                "title" => "Issue waiting on subject"
              },
              "repository" => %{
                "full_name" => "example/project",
                "html_url" => "https://github.com/example/project"
              }
            }
          ])

        "/repos/example/project/issues/1/comments" ->
          # Primary rate limit 403 with x-ratelimit-remaining: 0
          conn
          |> Plug.Conn.put_resp_header("x-ratelimit-remaining", "0")
          |> Plug.Conn.send_resp(403, "")

        "/repos/example/project/issues/2/comments" ->
          # Secondary rate limit 403 identified by response body without rate-limit headers
          conn
          |> Plug.Conn.put_status(403)
          |> Req.Test.json(%{
            "message" => "You have exceeded a secondary rate limit. Please wait a few minutes."
          })

        "/repos/example/project/issues/3/comments" ->
          # Permanent 403 (e.g. SAML SSO enforcement) keeps the issue body instead of dropping forever
          conn
          |> Plug.Conn.put_status(403)
          |> Req.Test.json(%{
            "message" => "Resource protected by organization SAML enforcement."
          })
      end
    end)

    assert {:ok, %{"issues" => items} = data, _} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)

    # Primary and secondary 403 rate-limited mentions plus the GraphQL-rate-limited
    # notification are skipped with a 429 warning, while the permanent SAML 403
    # mention remains readable via its issue URL.
    assert [kept] = items
    assert kept["html_url"] == "https://github.com/example/project/issues/3"
    assert data.source_warnings == [{:oauth_provider_http, 429}]
  end

  test "a Lark sign-in of another user is not read", ctx do
    source = lark_source(ctx, "lark")

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/open-apis/authen/v1/user_info"
      Req.Test.json(conn, %{"code" => 0, "data" => %{"open_id" => "ou_someone_else"}})
    end)

    assert {:error, :member_source_identity_mismatch} =
             RecommendationOAuthSource.read_member(ctx.workspace, "user", source)
  end

  test "ProactiveSourceError classifies 403/http-401/Lark-auth and Linear AUTHENTICATION_ERROR as reconnect",
       ctx do
    alias CommaWeb.ProactiveSourceError

    assert ProactiveSourceError.failure_class({:member_provider_http, 403}) == "reconnect"
    assert ProactiveSourceError.failure_class({:oauth_provider_http, 403}) == "reconnect"
    assert ProactiveSourceError.failure_class({:http, 401}) == "reconnect"
    assert ProactiveSourceError.failure_class({:member_provider_error, "99991663"}) == "reconnect"

    assert ProactiveSourceError.failure_class({:member_provider_error, "not_authed"}) ==
             "reconnect"

    assert ProactiveSourceError.failure_class({:member_provider_http, 503}) == "read"

    # Linear GraphQL AUTHENTICATION_ERROR normalizes to {:oauth_provider_http, 401} -> reconnect.
    source = Map.merge(ctx.source, %{"enabled" => true, "appName" => "Linear"})

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "errors" => [
          %{
            "message" => "Authentication required",
            "extensions" => %{"code" => "AUTHENTICATION_ERROR"}
          }
        ]
      })
    end)

    assert {:ok, %{facts: [], failures: [%{"class" => "reconnect", "appId" => "linear"}]}} =
             CommaWeb.RecommendationSourceCollector.collect(ctx.workspace, [source],
               member_user_id: "user"
             )
  end

  defp lark_discussion(ctx, provider) do
    key = :"#{provider}_api_base_url"
    previous = SystemsRuntime.get_env(:salix_im, key)
    SystemsRuntime.put_env(:salix_im, key, "https://#{provider}.test/open-apis")
    on_exit(fn -> SystemsRuntime.put_env(:salix_im, key, previous) end)
    source = Map.put(lark_source(ctx, provider), "enabled", true)
    grants = CommaWeb.ProactiveTr.default_grants(ctx.workspace, "user", %{sources: [source]})
    {:ok, anchor} = SalixStore.ProactiveKernel.anchor_from_key(provider, "#{provider}:oc_launch")

    {%{owner_id: "user", workspace: ctx.workspace, workspace_id: "workspace", grants: grants},
     anchor}
  end

  defp im_message(id, kind, text) do
    %{
      "message_id" => id,
      "chat_id" => "oc_launch",
      "thread_id" => "omt_plan",
      "msg_type" => "text",
      "create_time" => "1799999900000",
      "update_time" => "1800000000000",
      "sender" => %{"sender_type" => kind, "id" => "ou_writer"},
      "mentions" => [%{"key" => "@_user_1", "name" => "Ada", "id" => "ou_me"}],
      "body" => %{"content" => Jason.encode!(%{"text" => text})}
    }
  end

  test "RecommendationOAuthSource couples Feishu/Lark Routine reads with im_read and calendar org policies",
       ctx do
    defmodule RoutineCapCftBridge do
      def member_im_policy(_org_id) do
        {:ok,
         %{
           require_directory_email_match: false,
           personal_im_attribution_suffix: false,
           disabled_personal_im_capabilities: :persistent_term.get({__MODULE__, :disabled}, [])
         }}
      end
    end

    prev_cft = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, RoutineCapCftBridge)

    on_exit(fn ->
      :persistent_term.erase({RoutineCapCftBridge, :disabled})

      if is_nil(prev_cft),
        do: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod),
        else: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_cft)
    end)

    team_ws = Map.merge(ctx.workspace, %{"kind" => "team", "org_id" => "org-routine-cap"})

    for provider <- ["feishu", "lark"] do
      source = lark_source(ctx, provider)

      # Disabling im_read blocks own_lark_messages and member_lark_get on /im/ paths
      :persistent_term.put({RoutineCapCftBridge, :disabled}, ["im_read"])

      assert {:error, :capability_disabled_by_org_policy} ==
               RecommendationOAuthSource.own_lark_messages(team_ws, "user", source)

      assert {:error, :capability_disabled_by_org_policy} ==
               RecommendationOAuthSource.member_lark_get(
                 team_ws,
                 "user",
                 source,
                 %{},
                 "/im/v1/messages/om_1",
                 []
               )

      # Disabling calendar blocks member_lark_get on /calendar/ paths
      :persistent_term.put({RoutineCapCftBridge, :disabled}, ["calendar"])

      assert {:error, :capability_disabled_by_org_policy} ==
               RecommendationOAuthSource.member_lark_get(
                 team_ws,
                 "user",
                 source,
                 %{},
                 "/calendar/v4/calendars/primary/events",
                 []
               )

      # Disabling both im_read and calendar skips both in RecommendationLarkMemberSource.read/5
      hits = :atomics.new(1, signed: false)

      assert {:ok, %{"messages" => %{"matches" => []}}} =
               CommaWeb.RecommendationLarkMemberSource.read(
                 provider,
                 fn
                   :get, "/authen/v1/user_info", _opts ->
                     {:ok, %{"open_id" => "ou_me"}}

                   _method, path, _opts ->
                     :atomics.add(hits, 1, 1)

                     flunk(
                       "unexpected upstream read to #{path} when im_read and calendar are disabled"
                     )
                 end,
                 SystemsClock.utc_now(),
                 %{"provider_user_id" => "ou_me"},
                 disabled_capabilities: ["im_read", "calendar"]
               )

      assert :atomics.get(hits, 1) == 0
    end
  end

  defp stub_im(provider, reply, auth \\ %{"open_id" => "ou_me", "tenant_key" => "tk"}) do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.host == "#{provider}.test"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer member-token"]

      case conn.request_path do
        "/open-apis/authen/v1/user_info" -> im_data(conn, auth)
        _ -> reply.(conn)
      end
    end)
  end

  defp im_data(conn, data), do: Req.Test.json(conn, %{"code" => 0, "data" => data})

  defp lark_source(ctx, provider) do
    connection = %{
      ctx.connection
      | "provider" => provider,
        "metadata" => %{"metadata" => %{"open_id" => "ou_me", "tenant_key" => "tk"}}
    }

    :ok = SalixStore.OAuth.put("conn-1", connection)

    {:ok, binding, nil} =
      OAuthBindings.put("tenant", "group", provider, provider <> "-member", "conn-1")

    %{"appId" => provider, "kind" => "managed_oauth", "connectionId" => binding["binding_id"]}
  end

  defp slack_source(ctx) do
    connection = %{
      ctx.connection
      | "provider" => "slack",
        "metadata" => %{"metadata" => %{"authed_user_id" => "UMEMBER", "team_id" => "TWORKSPACE"}}
    }

    :ok = SalixStore.OAuth.put("conn-1", connection)
    {:ok, binding, nil} = OAuthBindings.put("tenant", "group", "slack", "slack", "conn-1")

    %{
      "appId" => "slack",
      "kind" => "managed_oauth",
      "connectionId" => binding["binding_id"]
    }
  end

  defp github_source(ctx) do
    connection =
      Map.merge(ctx.connection, %{
        "provider" => "github",
        "connection_id" => "github-1",
        "metadata" => %{"metadata" => %{"user_id" => 42, "login" => "member"}}
      })

    :ok = SalixStore.OAuth.put("github-1", connection)
    {:ok, binding, nil} = OAuthBindings.put("tenant", "group", "github", "github", "github-1")
    %{"appId" => "github", "kind" => "managed_oauth", "connectionId" => binding["binding_id"]}
  end

  defmodule RendezvousBarrier do
    use SystemsRuntime.Server

    def start_link(_), do: SystemsRuntime.Server.start_link(__MODULE__, nil)
    def arrive(pid), do: SystemsRuntime.Server.call(pid, :arrive, 5_000)

    @impl true
    def init(_), do: {:ok, nil}

    @impl true
    def handle_call(:arrive, from, nil), do: {:noreply, from}

    def handle_call(:arrive, _from, waiting) do
      SystemsRuntime.Server.reply(waiting, :ok)
      {:reply, :ok, nil}
    end
  end

  test "GitHub issue and comments read concurrently on :thread and issue-only on :access", ctx do
    alias CommaWeb.ProactiveAnchorRead.Provider

    gh_src = Map.put(github_source(ctx), "enabled", true)
    gh_grants = CommaWeb.ProactiveTr.default_grants(ctx.workspace, "user", %{sources: [gh_src]})

    gh_scope = %{
      owner_id: "user",
      workspace: ctx.workspace,
      workspace_id: "workspace",
      grants: gh_grants
    }

    {:ok, gh_anchor} =
      SalixStore.ProactiveKernel.anchor_from_key("github", "github:acme/repo/issues/7")

    barrier = start_supervised!(RendezvousBarrier)

    Req.Test.stub(__MODULE__, fn conn ->
      :ok = RendezvousBarrier.arrive(barrier)

      case conn.request_path do
        "/repos/acme/repo/issues/7" ->
          Req.Test.json(conn, %{
            "id" => 7,
            "title" => "Fix bug",
            "body" => "details",
            "state" => "open",
            "html_url" => "https://github.com/acme/repo/issues/7",
            "comments" => 1,
            "created_at" => "2026-12-10T10:00:00Z",
            "updated_at" => "2026-12-10T10:00:00Z",
            "user" => %{"id" => 42, "type" => "User"},
            "assignees" => []
          })

        "/repos/acme/repo/issues/7/comments" ->
          Req.Test.json(conn, [
            %{
              "id" => 101,
              "body" => "comment",
              "created_at" => "2026-12-10T10:01:00Z",
              "updated_at" => "2026-12-10T10:01:00Z",
              "user" => %{"id" => 99, "type" => "User"}
            }
          ])
      end
    end)

    assert {:ok, %{"messages" => [_, _]}} = Provider.read(:thread, gh_anchor, gh_scope)

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/repos/acme/repo/issues/7"

      Req.Test.json(conn, %{
        "id" => 7,
        "title" => "Fix bug",
        "body" => "details",
        "state" => "open",
        "html_url" => "https://github.com/acme/repo/issues/7",
        "comments" => 1,
        "created_at" => "2026-12-10T10:00:00Z",
        "updated_at" => "2026-12-10T10:00:00Z",
        "user" => %{"id" => 42, "type" => "User"},
        "assignees" => []
      })
    end)

    assert {:ok, %{"subject" => _}} = Provider.read(:access, gh_anchor, gh_scope)
  end

  test "Feishu and Lark 99991677 refreshes and retries GET instead of poisoning refreshable grants; missing refresh_token and 99991668 mark reauthorization_required",
       ctx do
    future_exp = SystemsClock.system_time(:millisecond) + 5_400_000
    prev_overrides = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, prev_overrides)
    end)

    for provider <- ~w(feishu lark) do
      {:ok, _} =
        Salix.Control.OAuthApps.put("tenant", provider, %{
          "client_id" => "cli_test_#{provider}",
          "client_secret" => "sec_test_#{provider}"
        })

      source = lark_source(ctx, provider)

      {:ok, expected} =
        CommaWeb.RecommendationMemberIdentity.resolve(ctx.workspace, "user", source)

      token_plug = fn conn, _opts ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "code" => 0,
            "access_token" => "fresh-tok-#{provider}",
            "refresh_token" => "fresh-ref-#{provider}",
            "expires_in" => 7200
          })
        )
      end

      server =
        start_supervised!(
          {Bandit, plug: token_plug, ip: {127, 0, 0, 1}, port: 0},
          id: :"lark_refresh_bandit_#{provider}"
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

      merged_overrides =
        Map.update(
          prev_overrides || %{},
          provider,
          %{"token_url" => "http://127.0.0.1:#{port}/token"},
          &Map.put(&1, "token_url", "http://127.0.0.1:#{port}/token")
        )

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, merged_overrides)

      # 1. With refresh_token and future expires_at, 99991677 expires local expires_at,
      #    refreshes via token_url, and retries the GET transparently with the fresh token.
      {:ok, existing} = SalixStore.OAuth.get("conn-1")

      :ok =
        SalixStore.OAuth.put(
          "conn-1",
          Map.merge(existing, %{
            "refresh_token" => "refresh-tok-#{provider}",
            "expires_at" => future_exp,
            "status" => "active"
          })
        )

      Req.Test.stub(__MODULE__, fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          ["Bearer fresh-tok-" <> _] ->
            if String.ends_with?(conn.request_path, "/user_info") do
              im_data(conn, %{"open_id" => "ou_me", "tenant_key" => "tk"})
            else
              im_data(conn, %{"items" => []})
            end

          _ ->
            conn
            |> Plug.Conn.put_status(400)
            |> Req.Test.json(%{"code" => 99_991_677, "msg" => "token expired"})
        end
      end)

      assert {:ok, %{"items" => []}} =
               CommaWeb.RecommendationOAuthSource.member_lark_get(
                 ctx.workspace,
                 "user",
                 source,
                 expected,
                 "/im/v1/chats",
                 [],
                 retry: false
               )

      assert {:ok, %{"status" => "active", "access_token" => fresh_tok}} =
               SalixStore.OAuth.get("conn-1")

      assert fresh_tok == "fresh-tok-#{provider}"

      # 2. Without refresh_token, 99991677 marks reauthorization_required.
      :ok =
        SalixStore.OAuth.put(
          "conn-1",
          existing
          |> Map.delete("refresh_token")
          |> Map.merge(%{"expires_at" => future_exp, "status" => "active"})
        )

      assert {:error, _} =
               CommaWeb.RecommendationOAuthSource.member_lark_get(
                 ctx.workspace,
                 "user",
                 source,
                 expected,
                 "/im/v1/chats",
                 [],
                 retry: false
               )

      assert {:ok, %{"status" => "reauthorization_required"}} = SalixStore.OAuth.get("conn-1")

      # 3. Revoked token code 99991668 always marks reauthorization_required even with refresh_token.
      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, prev_overrides)

      :ok =
        SalixStore.OAuth.put(
          "conn-1",
          Map.merge(existing, %{
            "refresh_token" => "refresh-tok-#{provider}",
            "expires_at" => future_exp,
            "status" => "active"
          })
        )

      Req.Test.stub(__MODULE__, fn conn ->
        if String.ends_with?(conn.request_path, "/user_info") do
          im_data(conn, %{"open_id" => "ou_me", "tenant_key" => "tk"})
        else
          conn
          |> Plug.Conn.put_status(401)
          |> Req.Test.json(%{"code" => 99_991_668, "msg" => "invalid access token"})
        end
      end)

      assert {:error, {:member_provider_error, "99991668"}} =
               CommaWeb.RecommendationOAuthSource.member_lark_get(
                 ctx.workspace,
                 "user",
                 source,
                 expected,
                 "/im/v1/chats",
                 [],
                 retry: false
               )

      assert {:ok, %{"status" => "reauthorization_required"}} = SalixStore.OAuth.get("conn-1")
    end
  end

  defmodule ThrottledConnectedAccountComposioStub do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id, opts) do
      agent = SystemsRuntime.fetch_env!(:comma_web, :throttled_connected_account_agent)
      ts = SystemsClock.monotonic_time(:millisecond)

      attempt =
        Agent.get_and_update(agent, fn state ->
          next = state.attempts + 1
          entry = %{attempt: next, ts: ts, error_mode: opts[:error_mode]}
          {next, %{state | attempts: next, calls: state.calls ++ [entry]}}
        end)

      if attempt == 1 do
        {:error, {:http, 429}}
      else
        {:ok,
         %{
           "id" => id,
           "user_id" => "group",
           "toolkit" => %{"slug" => "gmail"},
           "status" => "ACTIVE"
         }}
      end
    end

    def create_proxy_session(_settings, _group, _id, "gmail", opts) do
      agent = SystemsRuntime.fetch_env!(:comma_web, :throttled_connected_account_agent)
      Agent.update(agent, &Map.put(&1, :session_error_mode, opts[:error_mode]))
      {:ok, "sess-429"}
    end

    def proxy_execute(_settings, "sess-429", %{"endpoint" => endpoint}, _opts) do
      if String.ends_with?(endpoint, "/profile") do
        {:ok, %{"status" => 200, "data" => %{"emailAddress" => "alex@example.com"}}}
      else
        {:error, {:member_provider_http, 404}}
      end
    end

    def delete_proxy_session(_settings, _session), do: :ok
  end

  test "RecommendationMemberRead.request waits at least 1000ms on 429 and skips retry when budget cannot hold full backoff" do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    # 1. Normal budget: interval from end of attempt 1 to start of attempt 2 is >= 1000ms.
    deadline = CommaWeb.RecommendationMemberRead.deadline(10_000)

    assert {:ok, :recovered} =
             CommaWeb.RecommendationMemberRead.request(deadline, fn ->
               started = SystemsClock.monotonic_time(:millisecond)
               SystemsClock.sleep(50)
               finished = SystemsClock.monotonic_time(:millisecond)

               count =
                 Agent.get_and_update(agent, fn calls ->
                   next = calls ++ [{started, finished}]
                   {length(next), next}
                 end)

               if count == 1, do: {:error, {:http, 429}}, else: {:ok, :recovered}
             end)

    assert [{_s1, e1}, {s2, _e2}] = Agent.get(agent, & &1)
    assert s2 - e1 >= 1_000

    # 2. Exact boundary: remaining == delay + spent (50ms spent, 1000ms delay, 1050ms remaining).
    Agent.update(agent, fn _ -> [] end)
    exact_deadline = SystemsClock.monotonic_time(:millisecond) + 1_100

    assert {:ok, :exact_recovered} =
             CommaWeb.RecommendationMemberRead.request(exact_deadline, fn ->
               started = SystemsClock.monotonic_time(:millisecond)

               attempt =
                 Agent.get_and_update(agent, fn calls ->
                   n = length(calls) + 1
                   {n, calls}
                 end)

               if attempt == 1, do: SystemsClock.sleep(50)
               finished = SystemsClock.monotonic_time(:millisecond)
               Agent.update(agent, &(&1 ++ [{started, finished}]))

               if attempt == 1, do: {:error, {:http, 429}}, else: {:ok, :exact_recovered}
             end)

    assert [{_es1, ee1}, {es2, _ee2}] = Agent.get(agent, & &1)
    assert es2 - ee1 >= 1_000

    # 3. Tight budget with spent == 0 and remaining <= 1000ms (including exact 1000ms):
    #    does NOT retry or burn the remaining budget into :member_read_deadline.
    for budget <- [500, 1_000] do
      Agent.update(agent, fn _ -> [] end)
      tight_deadline = SystemsClock.monotonic_time(:millisecond) + budget

      assert {:error, {:http, 429}} =
               CommaWeb.RecommendationMemberRead.request(tight_deadline, fn ->
                 ts = SystemsClock.monotonic_time(:millisecond)
                 Agent.update(agent, &(&1 ++ [ts]))
                 {:error, {:http, 429}}
               end)

      assert length(Agent.get(agent, & &1)) == 1
    end

    # 4. Exhausted deadline (remaining <= 0): does NOT retry.
    Agent.update(agent, fn _ -> [] end)
    exhausted_deadline = SystemsClock.monotonic_time(:millisecond)

    assert {:error, :member_read_deadline} =
             CommaWeb.RecommendationMemberRead.request(exhausted_deadline, fn ->
               Agent.update(agent, &(&1 ++ [:called]))
               {:error, {:http, 429}}
             end)

    assert Agent.get(agent, & &1) == []
  end

  test "RecommendationComposioMemberSource passes error_mode: :structured and retries 429 on get_connected_account",
       ctx do
    {:ok, agent} =
      Agent.start_link(fn -> %{attempts: 0, calls: [], session_error_mode: nil} end)

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous,
        do: SystemsRuntime.put_env(:salix_web, key, ThrottledConnectedAccountComposioStub)

    SystemsRuntime.put_env(:comma_web, :throttled_connected_account_agent, agent)

    on_exit(fn ->
      for {key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(:salix_web, key),
          else: SystemsRuntime.put_env(:salix_web, key, value)
      end

      SystemsRuntime.delete_env(:comma_web, :throttled_connected_account_agent)
    end)

    assert {:ok, %{"subject" => %{"provider_mailbox" => "alex@example.com"}}} =
             CommaWeb.RecommendationComposioMemberSource.identify(
               ctx.workspace,
               "gmail",
               "ca_gmail_429"
             )

    state = Agent.get(agent, & &1)
    assert state.attempts == 2
    assert state.session_error_mode == :structured

    assert [
             %{attempt: 1, ts: t1, error_mode: :structured},
             %{attempt: 2, ts: t2, error_mode: :structured}
           ] = state.calls

    assert t2 - t1 >= 1_000
  end

  test "RecommendationMemberRead.request honors Retry-After within budget and skips retry when Retry-After exceeds remaining budget" do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    # 1. Retry-After: 2s within 10s budget sleeps full 2,000ms and retries once.
    deadline = CommaWeb.RecommendationMemberRead.deadline(10_000)

    assert {:ok, :recovered_after_2s} =
             CommaWeb.RecommendationMemberRead.request(deadline, fn ->
               started = SystemsClock.monotonic_time(:millisecond)

               attempt =
                 Agent.get_and_update(agent, fn calls ->
                   n = length(calls) + 1
                   {n, calls}
                 end)

               finished = SystemsClock.monotonic_time(:millisecond)
               Agent.update(agent, &(&1 ++ [{started, finished}]))

               if attempt == 1,
                 do: {:error, {:http, 429, 2_000}},
                 else: {:ok, :recovered_after_2s}
             end)

    assert [{_s1, e1}, {s2, _e2}] = Agent.get(agent, & &1)
    assert s2 - e1 >= 2_000

    # 2. Retry-After: 35s exceeds remaining 10s budget -> returns original 3-tuple immediately without sleeping.
    Agent.update(agent, fn _ -> [] end)
    t_before = SystemsClock.monotonic_time(:millisecond)
    short_deadline = CommaWeb.RecommendationMemberRead.deadline(10_000)

    assert {:error, {:http, 429, 35_000}} =
             CommaWeb.RecommendationMemberRead.request(short_deadline, fn ->
               Agent.update(agent, &(&1 ++ [:called]))
               {:error, {:http, 429, 35_000}}
             end)

    t_after = SystemsClock.monotonic_time(:millisecond)
    assert Agent.get(agent, & &1) == [:called]
    assert t_after - t_before < 500

    # 3. retry_after_ms clamps > 60s to 60_000 and returns nil for non-429.
    assert CommaWeb.RecommendationMemberRead.retry_after_ms({:http, 429, 120_000}) == 60_000

    assert CommaWeb.RecommendationMemberRead.retry_after_ms({:member_provider_http, 429, 4_000}) ==
             4_000

    assert CommaWeb.RecommendationMemberRead.retry_after_ms({:http, 429}) == nil
    assert CommaWeb.RecommendationMemberRead.retry_after_ms({:http, 500}) == nil
    assert CommaWeb.RecommendationMemberRead.transient?({:member_provider_http, 429, 3_000})

    # 4. Retry-After < 1s still respects the 1,000ms minimum throttle backoff floor.
    Agent.update(agent, fn _ -> [] end)
    floor_deadline = CommaWeb.RecommendationMemberRead.deadline(10_000)

    assert {:ok, :recovered_floor} =
             CommaWeb.RecommendationMemberRead.request(floor_deadline, fn ->
               started = SystemsClock.monotonic_time(:millisecond)

               attempt =
                 Agent.get_and_update(agent, fn calls ->
                   n = length(calls) + 1
                   {n, calls}
                 end)

               finished = SystemsClock.monotonic_time(:millisecond)
               Agent.update(agent, &(&1 ++ [{started, finished}]))

               if attempt == 1,
                 do: {:error, {:http, 429, 500}},
                 else: {:ok, :recovered_floor}
             end)

    assert [{_fs1, fe1}, {fs2, _fe2}] = Agent.get(agent, & &1)
    assert fs2 - fe1 >= 1_000
  end

  defp github_issue(id, assignee),
    do: %{
      "id" => id,
      "title" => "Assigned work",
      "state" => "open",
      "html_url" => "https://github.com/example/project/issues/#{id}",
      "assignees" => [%{"id" => assignee}]
    }

  defp response(issues, notifications \\ []),
    do: %{
      "data" => %{
        "organization" => %{"id" => "organization"},
        "viewer" => %{"id" => "viewer", "assignedIssues" => %{"nodes" => issues}},
        "notifications" => %{"nodes" => notifications}
      }
    }

  defp issue(id, user, state),
    do: %{
      "id" => id,
      "url" => "https://linear.app/team/issue/" <> id,
      "title" => id,
      "priority" => 2,
      "updatedAt" =>
        SystemsClock.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "state" => %{"type" => state},
      "assignee" => %{"id" => user}
    }
end
