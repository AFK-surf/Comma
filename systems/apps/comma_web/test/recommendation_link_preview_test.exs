defmodule CommaWeb.RecommendationLinkPreviewTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  alias CommaWeb.RecommendationLinkPreview

  defmodule Settings do
    def settings(tenant_id), do: {:ok, %{"api_key" => "test", "tenant" => tenant_id}}
  end

  defmodule NoComposio do
    def settings(_tenant_id), do: {:error, :not_configured}
  end

  defmodule Client do
    def get_connected_account(_settings, id) do
      toolkit =
        cond do
          String.contains?(id, "calendar") -> "googlecalendar"
          String.contains?(id, "drive") -> "googledrive"
          String.contains?(id, "slack") -> "slack"
          true -> "github"
        end

      {:ok,
       %{
         "id" => id,
         "user_id" => "grp-1",
         "toolkit" => %{"slug" => toolkit},
         "status" => "ACTIVE"
       }}
    end

    def execute_tool(settings, tool_slug, group_id, arguments, opts) do
      test_pid = SystemsRuntime.fetch_env!(:comma_web, :recommendation_link_preview_test_pid)

      SystemsRuntime.Proc.send(
        test_pid,
        {:execute, settings, tool_slug, group_id, arguments, opts}
      )

      SystemsRuntime.fetch_env!(:comma_web, :recommendation_link_preview_test_response)
    end

    def create_proxy_session(_settings, group_id, account_id, toolkit, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :recommendation_link_preview_test_pid),
        {:proxy_session, group_id, account_id, toolkit}
      )

      SystemsRuntime.get_env(
        :comma_web,
        :recommendation_link_preview_test_session,
        {:ok, "sess-1"}
      )
    end

    def proxy_execute(_settings, session_id, request, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :recommendation_link_preview_test_pid),
        {:proxy, session_id, request}
      )

      # Multi-request reads (Slack) queue ordered answers; single-request
      # reads keep the one shared response.
      case SystemsRuntime.get_env(:comma_web, :recommendation_link_preview_test_responses) do
        [next | rest] ->
          SystemsRuntime.put_env(:comma_web, :recommendation_link_preview_test_responses, rest)
          next

        _ ->
          SystemsRuntime.fetch_env!(:comma_web, :recommendation_link_preview_test_response)
      end
    end

    def delete_proxy_session(_settings, session_id) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :recommendation_link_preview_test_pid),
        {:proxy_closed, session_id}
      )

      :ok
    end
  end

  setup do
    keys = [
      :recommendation_composio_client_mod,
      :recommendation_composio_settings_mod,
      :recommendation_link_preview_test_pid,
      :recommendation_link_preview_test_response,
      :recommendation_link_preview_test_responses,
      :recommendation_link_preview_test_session
    ]

    previous = Map.new(keys, &{&1, SystemsRuntime.get_env(:comma_web, &1)})
    SystemsRuntime.put_env(:comma_web, :recommendation_composio_client_mod, Client)
    SystemsRuntime.put_env(:comma_web, :recommendation_composio_settings_mod, Settings)

    SystemsRuntime.put_env(
      :comma_web,
      :recommendation_link_preview_test_pid,
      SystemsRuntime.Proc.self()
    )

    CommaWeb.SlackLocalMirror.clear_cache()

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()

      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:comma_web, key)
        {key, value} -> SystemsRuntime.put_env(:comma_web, key, value)
      end)
    end)

    :ok
  end

  describe "GitHub pull requests" do
    test "names the author's avatar by a reference the avatar endpoint reads" do
      respond(
        {:ok,
         %{
           "successful" => true,
           "data" => %{
             "number" => 845,
             "title" => "feat(chat): add inline task elements",
             "state" => "open",
             "html_url" => "https://github.com/AFK-surf/Comma/pull/845",
             "user" => %{
               "login" => "CatsJuice",
               "avatar_url" => "https://avatars.githubusercontent.com/u/1?v=4"
             },
             "base" => %{"repo" => %{"full_name" => "AFK-surf/Comma"}},
             "updated_at" => "2026-08-15T10:00:00Z"
           }
         }}
      )

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [source("github", "ca-github")],
                 "https://github.com/AFK-surf/Comma/pull/845",
                 "ca-github"
               )

      assert %{"login" => "CatsJuice", "avatarRef" => ref} = preview["author"]

      assert CommaWeb.LinkPreviewAvatar.url(ref) ==
               {:ok, "https://avatars.githubusercontent.com/u/1?v=4"}
    end

    test "reads a merged pull request through the link's pinned GitHub account" do
      respond(
        {:ok,
         %{
           "successful" => true,
           "data" => %{
             "number" => 845,
             "title" => "feat(chat): add inline task elements",
             "state" => "closed",
             "merged" => true,
             "html_url" => "https://github.com/AFK-surf/Comma/pull/845",
             "user" => %{"login" => "CatsJuice", "avatar_url" => "https://avatars.example/1"},
             "base" => %{"repo" => %{"full_name" => "AFK-surf/Comma"}},
             "additions" => 12_593,
             "deletions" => 829,
             "changed_files" => 147,
             "merged_at" => "2026-08-14T10:00:00Z",
             "updated_at" => "2026-08-15T10:00:00Z"
           }
         }}
      )

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [source("linear", "ca-linear"), source("github", "ca-github")],
                 "https://github.com/AFK-surf/Comma/pull/845/",
                 "ca-github"
               )

      assert preview == %{
               "kind" => "github_pull_request",
               "href" => "https://github.com/AFK-surf/Comma/pull/845",
               "repository" => "AFK-surf/Comma",
               "number" => 845,
               "title" => "feat(chat): add inline task elements",
               "state" => "merged",
               "author" => %{
                 "login" => "CatsJuice",
                 "avatarUrl" => "https://avatars.example/1",
                 "avatarRef" => nil
               },
               "additions" => 12_593,
               "deletions" => 829,
               "changedFiles" => 147,
               "updatedAt" => 1_786_701_600_000
             }

      assert_received {:execute, %{"tenant" => "ten-1"}, "GITHUB_GET_A_PULL_REQUEST", "grp-1",
                       %{"owner" => "AFK-surf", "repo" => "Comma", "pull_number" => 845}, opts}

      assert opts[:connected_account_id] == "ca-github"
      assert opts[:error_mode] == :structured
    end

    test "falls back to an enabled GitHub source when the link carries no sourceId" do
      respond(
        {:ok, %{"successful" => true, "data" => %{"title" => "Open PR", "state" => "open"}}}
      )

      assert {:ok, %{"state" => "open", "title" => "Open PR", "author" => nil}} =
               authorized_preview(
                 workspace(),
                 [source("github", "ca-github")],
                 "https://github.com/AFK-surf/Comma/pull/12",
                 nil
               )

      assert_received {:execute, _settings, _tool, _group, _arguments, opts}
      assert opts[:connected_account_id] == "ca-github"
    end

    test "derives draft and closed states" do
      respond({:ok, %{"successful" => true, "data" => %{"state" => "open", "draft" => true}}})

      assert {:ok, %{"state" => "draft"}} =
               authorized_preview(
                 workspace(),
                 [source("github", "ca-github")],
                 "https://github.com/AFK-surf/Comma/pull/12",
                 "ca-github"
               )

      respond({:ok, %{"successful" => true, "data" => %{"state" => "closed", "merged" => false}}})

      assert {:ok, %{"state" => "closed"}} =
               authorized_preview(
                 workspace(),
                 [source("github", "ca-github")],
                 "https://github.com/AFK-surf/Comma/pull/12",
                 "ca-github"
               )
    end
  end

  describe "Linear issues" do
    test "reads the issue by identifier through the pinned Linear account" do
      respond(
        {:ok,
         %{
           "successful" => true,
           "data" => %{
             "issue" => %{
               "identifier" => "COMMA-143",
               "title" => "Fix onboarding crash on first launch",
               "url" => "https://linear.app/comma/issue/COMMA-143/fix-onboarding-crash",
               "priority" => 2,
               "priorityLabel" => "High",
               "updatedAt" => "2026-08-22T09:00:00.000Z",
               "state" => %{"name" => "In Progress", "type" => "started", "color" => "#f2c94c"},
               "assignee" => %{
                 "name" => "Zanwei Guo",
                 "displayName" => "zanwei",
                 "avatarUrl" => "https://avatars.example/zanwei",
                 "avatarRef" => nil
               },
               "team" => %{"key" => "COMMA"},
               "project" => %{"name" => "Launch"}
             }
           }
         }}
      )

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [source("github", "ca-github"), source("linear", "ca-linear")],
                 "https://linear.app/comma/issue/COMMA-143/fix-onboarding-crash",
                 "ca-linear"
               )

      assert preview == %{
               "kind" => "linear_issue",
               "href" => "https://linear.app/comma/issue/COMMA-143/fix-onboarding-crash",
               "identifier" => "COMMA-143",
               "title" => "Fix onboarding crash on first launch",
               "state" => %{"name" => "In Progress", "type" => "started", "color" => "#f2c94c"},
               "assignee" => %{
                 "name" => "zanwei",
                 "avatarUrl" => "https://avatars.example/zanwei",
                 "avatarRef" => nil
               },
               "priority" => 2,
               "priorityLabel" => "High",
               "team" => "COMMA",
               "project" => "Launch",
               "updatedAt" => 1_787_389_200_000
             }

      assert_received {:execute, _settings, "LINEAR_RUN_QUERY_OR_MUTATION", "grp-1",
                       %{"query_or_mutation" => query, "variables" => %{"id" => "COMMA-143"}},
                       opts}

      assert query =~ "issue(id: $id)"
      assert opts[:connected_account_id] == "ca-linear"
    end

    test "accepts the GraphQL data envelope and an unknown issue" do
      respond(
        {:ok,
         %{
           "successful" => true,
           "data" => %{"data" => %{"issue" => %{"identifier" => "COMMA-1", "title" => "Nested"}}}
         }}
      )

      assert {:ok, %{"title" => "Nested", "state" => nil, "assignee" => nil}} =
               authorized_preview(
                 workspace(),
                 [source("linear", "ca-linear")],
                 "https://linear.app/comma/issue/COMMA-1",
                 "ca-linear"
               )

      respond({:ok, %{"successful" => true, "data" => %{"issue" => nil}}})

      assert {:error, :not_found} =
               authorized_preview(
                 workspace(),
                 [source("linear", "ca-linear")],
                 "https://linear.app/comma/issue/COMMA-404",
                 "ca-linear"
               )
    end
  end

  describe "Notion pages" do
    test "reads the page by id and maps its title, icon and parent" do
      respond(
        {:ok,
         %{
           "successful" => true,
           "data" => %{
             "row" => %{
               "id" => "4b8e7d0d-9f1a-4ed8-9d6b-a8d11080a812",
               "url" => "https://www.notion.so/Q3-plan-4b8e7d0d9f1a4ed89d6ba8d11080a812",
               "icon" => %{"type" => "emoji", "emoji" => "🗺️"},
               "parent" => %{"type" => "database_id", "database_id" => "db-1"},
               "created_time" => "2026-08-01T08:00:00.000Z",
               "last_edited_time" => "2026-08-22T07:30:00.000Z",
               "properties" => %{
                 "Owner" => %{"type" => "people", "people" => []},
                 "Name" => %{
                   "type" => "title",
                   "title" => [
                     %{"plain_text" => "Q3 "},
                     %{"plain_text" => "plan"}
                   ]
                 }
               }
             }
           }
         }}
      )

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [source("notion", "ca-notion")],
                 "https://www.notion.so/comma/Q3-plan-4b8e7d0d9f1a4ed89d6ba8d11080a812",
                 "ca-notion"
               )

      assert preview == %{
               "kind" => "notion_page",
               "href" => "https://www.notion.so/Q3-plan-4b8e7d0d9f1a4ed89d6ba8d11080a812",
               "title" => "Q3 plan",
               "icon" => "🗺️",
               "parent" => "database",
               "archived" => false,
               "createdAt" => 1_785_571_200_000,
               "updatedAt" => 1_787_383_800_000
             }

      assert_received {:execute, _settings, "NOTION_FETCH_ROW", "grp-1",
                       %{"page_id" => "4b8e7d0d-9f1a-4ed8-9d6b-a8d11080a812"}, opts}

      assert opts[:connected_account_id] == "ca-notion"
    end

    test "titles an untitled page and treats a bare id link as a page" do
      respond(
        {:ok,
         %{
           "successful" => true,
           "data" => %{"properties" => %{"title" => %{"type" => "title", "title" => []}}}
         }}
      )

      assert {:ok, %{"title" => "Untitled", "icon" => nil, "parent" => "workspace"}} =
               authorized_preview(
                 workspace(),
                 [source("notion", "ca-notion")],
                 "https://notion.so/4b8e7d0d9f1a4ed89d6ba8d11080a812?pvs=4",
                 "ca-notion"
               )
    end
  end

  describe "Google Calendar events" do
    # eid = base64("evt123 zanwei@comma.local")
    @event_href "https://www.google.com/calendar/event?eid=ZXZ0MTIzIHphbndlaUBjb21tYS5sb2NhbA"

    test "reads the exact event by calendar id + event id, never by iCalUID" do
      # An imported event: its iCalUID has nothing to do with its id.
      respond(
        {:ok,
         %{
           "status" => 200,
           "data" => %{
             "id" => "evt123",
             "iCalUID" => "imported-7f3a@example.com",
             "status" => "confirmed",
             "visibility" => "public",
             "summary" => "Launch review",
             "location" => "Room 4",
             "htmlLink" => @event_href,
             "hangoutLink" => "https://meet.google.com/abc-defg-hij",
             "start" => %{"dateTime" => "2026-08-24T09:00:00+08:00"},
             "end" => %{"dateTime" => "2026-08-24T09:45:00+08:00"},
             "organizer" => %{"email" => "dana@comma.local", "displayName" => "Dana Wu"},
             "attendees" => [%{"email" => "a@comma.local"}, %{"email" => "b@comma.local"}],
             "updated" => "2026-08-22T01:00:00.000Z"
           }
         }}
      )

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [source("googlecalendar", "ca-calendar")],
                 @event_href,
                 "ca-calendar"
               )

      assert preview == %{
               "kind" => "google_calendar_event",
               "href" => @event_href,
               "title" => "Launch review",
               "status" => "confirmed",
               "allDay" => false,
               "startsAt" => 1_787_533_200_000,
               "endsAt" => 1_787_535_900_000,
               "location" => "Room 4",
               "organizer" => %{"name" => "Dana Wu"},
               "attendeeCount" => 2,
               "meetingUrl" => "https://meet.google.com/abc-defg-hij",
               "updatedAt" => 1_787_360_400_000
             }

      assert_received {:proxy_session, "grp-1", "ca-calendar", "googlecalendar"}
      assert_received {:proxy, "sess-1", %{"method" => "GET", "endpoint" => endpoint}}

      assert endpoint ==
               "https://www.googleapis.com/calendar/v3/calendars/zanwei%40comma.local/events/evt123"

      refute endpoint =~ "iCalUID"
      # The session is per-read: it must not outlive the hover that opened it.
      assert_received {:proxy_closed, "sess-1"}
    end

    test "never renders another event than the one the link asked for" do
      respond(
        {:ok,
         %{
           "status" => 200,
           "data" => %{"id" => "evt999", "visibility" => "public", "summary" => "Other event"}
         }}
      )

      assert {:error, :not_found} =
               authorized_preview(
                 workspace(),
                 [source("googlecalendar", "ca-calendar")],
                 @event_href,
                 "ca-calendar"
               )
    end

    test "keeps explicitly private and confidential events link-only" do
      for visibility <- ["private", "confidential"] do
        respond(
          {:ok,
           %{
             "status" => 200,
             "data" => %{"id" => "evt123", "visibility" => visibility, "summary" => "1:1"}
           }}
        )

        assert {:error, :not_found} =
                 authorized_preview(
                   workspace(),
                   [source("googlecalendar", "ca-calendar")],
                   @event_href,
                   "ca-calendar"
                 )
      end
    end

    test "previews an event that inherits its calendar's default visibility" do
      # Google omits `visibility` for the overwhelming majority of events, and
      # the reader is the calendar's own connected account.
      respond(
        {:ok,
         %{"status" => 200, "data" => %{"id" => "evt123", "summary" => "Default visibility"}}}
      )

      assert {:ok, %{"title" => "Default visibility"}} =
               authorized_preview(
                 workspace(),
                 [source("googlecalendar", "ca-calendar")],
                 @event_href,
                 "ca-calendar"
               )
    end

    test "maps all-day events and the eventedit link shape" do
      respond(
        {:ok,
         %{
           "status" => 200,
           "data" => %{
             "id" => "evt123",
             "visibility" => "public",
             "summary" => "Offsite",
             "start" => %{"date" => "2026-09-01"},
             "end" => %{"date" => "2026-09-02"}
           }
         }}
      )

      assert {:ok,
              %{"allDay" => true, "startsAt" => 1_788_220_800_000, "endsAt" => 1_788_307_200_000}} =
               authorized_preview(
                 workspace(),
                 [source("googlecalendar", "ca-calendar")],
                 "https://calendar.google.com/calendar/u/0/r/eventedit/ZXZ0MTIzIHphbndlaUBjb21tYS5sb2NhbA",
                 "ca-calendar"
               )
    end
  end

  describe "Slack messages" do
    # p<digits> is the message ts with its dot removed: 1786900000.000200
    @message_href "https://comma-local.slack.com/archives/C01234567/p1786900000000200"
    @message_ts "1786900000.000200"
    @thread_ts "1786899000.000100"
    @token "xoxp-managed-user-token"

    # The first request binds the permalink's workspace subdomain.
    # The token must also answer as the viewer's own member identity.
    @auth_ok %{
      "ok" => true,
      "url" => "https://comma-local.slack.com/",
      "user_id" => "UVIEWER",
      "team_id" => "TCOMMA"
    }

    # Slack reads use the Group's managed Slack binding, not a Composio
    # account: the Web API is stubbed through Req.Test and the binding is
    # seeded like the Comma Slack plugin's completed authorization.
    setup do
      Req.Test.set_req_test_to_shared()

      previous =
        for {app, key} <- [
              {:comma_web, :recommendation_oauth_http_options},
              {:salix_store, :s3_backend}
            ],
            do: {app, key, SystemsRuntime.get_env(app, key)}

      SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
        plug: {Req.Test, __MODULE__}
      )

      SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

      if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
        do: SalixStore.S3.Fake.reset(),
        else: start_supervised!(SalixStore.S3.Fake)

      on_exit(fn ->
        Enum.each(previous, fn
          {app, key, nil} -> SystemsRuntime.delete_env(app, key)
          {app, key, value} -> SystemsRuntime.put_env(app, key, value)
        end)
      end)

      connection = "conn-slack-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(connection, %{
          "connection_id" => connection,
          "tenant" => "ten-1",
          "provider" => "slack",
          "status" => "active",
          "access_token" => @token,
          "comma_member" => %{"user_id" => "test-viewer", "workspace_id" => "wsp-1"},
          "metadata" => %{"metadata" => %{"authed_user_id" => "UVIEWER", "team_id" => "TCOMMA"}}
        })

      {:ok, binding, nil} =
        Salix.Control.OAuthBindings.put("ten-1", "grp-1", "slack", "slack", connection)

      %{binding: binding, source: managed_slack(binding["binding_id"])}
    end

    test "decodes the permalink into channel id + ts and rejects near misses" do
      assert {:ok, {:slack_message, "comma-local.slack.com", "C01234567", @message_ts, nil}} =
               RecommendationLinkPreview.parse_href(@message_href)

      # A parent permalink repeats the message ts as thread_ts: a plain link.
      assert {:ok, {:slack_message, "comma-local.slack.com", "C01234567", @message_ts, nil}} =
               RecommendationLinkPreview.parse_href(
                 @message_href <> "?thread_ts=#{@message_ts}&cid=C01234567"
               )

      # A reply permalink names its parent thread alongside the reply's ts.
      assert {:ok,
              {:slack_message, "comma-local.slack.com", "C01234567", @message_ts, @thread_ts}} =
               RecommendationLinkPreview.parse_href(
                 @message_href <> "?thread_ts=#{@thread_ts}&cid=C01234567"
               )

      for href <- [
            "http://comma-local.slack.com/archives/C01234567/p1786900000000200",
            "https://slack.com/archives/C01234567/p1786900000000200",
            "https://comma-local.slack.com/archives/c01234567/p1786900000000200",
            "https://comma-local.slack.com/archives/C01234567/p123456789",
            "https://comma-local.slack.com/archives/C01234567"
          ] do
        assert {:error, :not_found} = RecommendationLinkPreview.parse_href(href)
      end
    end

    test "reads the message and its garnishes with the managed binding's user token", ctx do
      # No Composio configuration is needed for a Slack link.
      SystemsRuntime.put_env(:comma_web, :recommendation_composio_settings_mod, NoComposio)

      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.history" => %{
          "ok" => true,
          "messages" => [
            %{"ts" => @message_ts, "text" => "Ship the launch review", "user" => "U777"}
          ]
        },
        "/api/conversations.info" => %{
          "ok" => true,
          "channel" => %{"id" => "C01234567", "name" => "launch"}
        },
        "/api/users.info" => %{
          "ok" => true,
          "user" => %{
            "name" => "zanwei.guo",
            "real_name" => "Zanwei Guo",
            "profile" => %{
              "display_name" => "zanwei",
              "image_72" => "https://avatars.example/zanwei-72"
            }
          }
        }
      })

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [source("googlecalendar", "ca-calendar"), ctx.source],
                 @message_href,
                 ctx.source["connectionId"]
               )

      assert preview == %{
               "kind" => "slack_message",
               "href" => @message_href,
               "channel" => %{"id" => "C01234567", "name" => "launch"},
               "author" => %{
                 "name" => "zanwei",
                 "avatarUrl" => "https://avatars.example/zanwei-72",
                 "avatarRef" => nil
               },
               "text" => "Ship the launch review",
               "postedAt" => 1_786_900_000_000
             }

      bearer = ["Bearer " <> @token]

      # The workspace binding comes first, then the required message read,
      # then the garnishes, each with the managed user token.
      assert_received {:slack, "/api/auth.test", _, ^bearer}

      assert_received {:slack, "/api/conversations.history",
                       %{
                         "channel" => "C01234567",
                         "latest" => @message_ts,
                         "inclusive" => "true",
                         "limit" => "1"
                       }, ^bearer}

      assert_received {:slack, "/api/conversations.info", %{"channel" => "C01234567"}, ^bearer}
      assert_received {:slack, "/api/users.info", %{"user" => "U777"}, ^bearer}
      refute_received {:proxy_session, _, _, _}

      # A second preview in the same channel reuses the cached channel name and author profile.
      assert {:ok, preview2} =
               authorized_preview(
                 workspace(),
                 [source("googlecalendar", "ca-calendar"), ctx.source],
                 @message_href,
                 ctx.source["connectionId"]
               )

      assert preview2["channel"] == %{"id" => "C01234567", "name" => "launch"}
      assert preview2["author"]["name"] == "zanwei"
      refute_received {:slack, "/api/conversations.info", _, _}
      refute_received {:slack, "/api/users.info", _, _}
    end

    test "resolves uncached user and channel mentions in preview text and caches them", ctx do
      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.history" => %{
          "ok" => true,
          "messages" => [
            %{
              "ts" => @message_ts,
              "user" => "U777",
              "text" =>
                "Ack <@U09L4CPK3BL> in <#C09999999> cc <@U0INLINE1|alice> <#C0INLINE1|design> <@U0MISSING> <#C0MISSING>"
            }
          ]
        },
        "/api/conversations.info" => fn
          %{"channel" => "C01234567"} ->
            %{
              "ok" => true,
              "channel" => %{
                "id" => "C01234567",
                "name" => "launch",
                "is_channel" => true,
                "is_private" => false
              }
            }

          %{"channel" => "C09999999"} ->
            %{
              "ok" => true,
              "channel" => %{
                "id" => "C09999999",
                "name" => "comma-app",
                "is_channel" => true,
                "is_private" => false
              }
            }

          %{"channel" => "C0MISSING"} ->
            %{"ok" => false, "error" => "channel_not_found"}
        end,
        "/api/users.info" => fn
          %{"user" => "U777"} ->
            %{"ok" => true, "user" => %{"profile" => %{"display_name" => "Gemini-Monoid"}}}

          %{"user" => "U09L4CPK3BL"} ->
            %{"ok" => true, "user" => %{"profile" => %{"display_name" => "zanwei"}}}

          %{"user" => "U0MISSING"} ->
            %{"ok" => false, "error" => "user_not_found"}
        end
      })

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [ctx.source],
                 @message_href,
                 ctx.source["connectionId"]
               )

      assert preview["text"] ==
               "Ack @zanwei in #comma-app cc @alice #design <@U0MISSING> <#C0MISSING>"

      assert_received {:slack, "/api/users.info", %{"user" => "U777"}, _}
      assert_received {:slack, "/api/users.info", %{"user" => "U09L4CPK3BL"}, _}
      assert_received {:slack, "/api/users.info", %{"user" => "U0MISSING"}, _}
      refute_received {:slack, "/api/users.info", %{"user" => "U0INLINE1"}, _}

      assert_received {:slack, "/api/conversations.info", %{"channel" => "C01234567"}, _}
      assert_received {:slack, "/api/conversations.info", %{"channel" => "C09999999"}, _}
      assert_received {:slack, "/api/conversations.info", %{"channel" => "C0MISSING"}, _}
      refute_received {:slack, "/api/conversations.info", %{"channel" => "C0INLINE1"}, _}

      # Both resolved mentions and permanent misses are cached for subsequent previews.
      assert {:ok, preview2} =
               authorized_preview(
                 workspace(),
                 [ctx.source],
                 @message_href,
                 ctx.source["connectionId"]
               )

      assert preview2["text"] == preview["text"]
      refute_received {:slack, "/api/users.info", _, _}
      refute_received {:slack, "/api/conversations.info", _, _}
    end

    test "bounds uncached mention lookups while still resolving cached mentions", ctx do
      # Warm one user name and one negative-cached permanent miss ahead of time.
      CommaWeb.SlackLocalMirror.user_name("TCOMMA", "U0CACHED1", fn -> "cached_user" end)
      CommaWeb.SlackLocalMirror.user_profile("TCOMMA", "U0NEGCACH", fn -> :not_found end)

      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.history" => %{
          "ok" => true,
          "messages" => [
            %{
              "ts" => @message_ts,
              "text" =>
                "<@U0NEGCACH> <@U0MISS001> <@U0MISS002> <@U0MISS003> <@U0MISS004> <@U0MISS005> <@U0MISS006> <@U0CACHED1>"
            }
          ]
        },
        "/api/conversations.info" => %{
          "ok" => true,
          "channel" => %{"id" => "C01234567", "name" => "launch"}
        },
        "/api/users.info" => fn %{"user" => uid} ->
          %{"ok" => true, "user" => %{"profile" => %{"display_name" => "name_" <> uid}}}
        end
      })

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [ctx.source],
                 @message_href,
                 ctx.source["connectionId"]
               )

      assert preview["text"] ==
               "<@U0NEGCACH> @name_U0MISS001 @name_U0MISS002 @name_U0MISS003 @name_U0MISS004 @name_U0MISS005 <@U0MISS006> @cached_user"

      refute_received {:slack, "/api/users.info", %{"user" => "U0NEGCACH"}, _}
      refute_received {:slack, "/api/users.info", %{"user" => "U0MISS006"}, _}
      refute_received {:slack, "/api/users.info", %{"user" => "U0CACHED1"}, _}
    end

    test "stops uncached mention lookups once the shared deadline expires", ctx do
      CommaWeb.SlackLocalMirror.user_name("TCOMMA", "U0CACHED1", fn -> "cached_user" end)

      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.history" => %{
          "ok" => true,
          "messages" => [
            %{
              "ts" => @message_ts,
              "text" => "<@U0SLOW001> <@U0AFTER01> in <#C0AFTER01> cc <@U0CACHED1>"
            }
          ]
        },
        "/api/conversations.info" => fn
          %{"channel" => "C01234567"} ->
            %{"ok" => true, "channel" => %{"id" => "C01234567", "name" => "launch"}}

          %{"channel" => "C0AFTER01"} ->
            %{"ok" => true, "channel" => %{"id" => "C0AFTER01", "name" => "after"}}
        end,
        "/api/users.info" => fn
          %{"user" => "U0SLOW001"} ->
            SystemsClock.advance(2_000)
            %{"ok" => true, "user" => %{"profile" => %{"display_name" => "slow_user"}}}

          %{"user" => "U0AFTER01"} ->
            %{"ok" => true, "user" => %{"profile" => %{"display_name" => "after_user"}}}
        end
      })

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [ctx.source],
                 @message_href,
                 ctx.source["connectionId"]
               )

      assert preview["text"] == "@slow_user <@U0AFTER01> in <#C0AFTER01> cc @cached_user"
      assert_received {:slack, "/api/users.info", %{"user" => "U0SLOW001"}, _}
      refute_received {:slack, "/api/users.info", %{"user" => "U0AFTER01"}, _}
      refute_received {:slack, "/api/conversations.info", %{"channel" => "C0AFTER01"}, _}
    end

    test "trims long text and keeps failed garnishes silent", ctx do
      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.history" => %{
          "ok" => true,
          "messages" => [%{"ts" => @message_ts, "text" => String.duplicate("a", 300)}]
        },
        "/api/conversations.info" => %{"ok" => false, "error" => "missing_scope"}
      })

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [ctx.source],
                 @message_href,
                 ctx.source["connectionId"]
               )

      assert preview["channel"] == %{"id" => "C01234567", "name" => nil}
      # A message without a user (a bot post) never asks users.info at all.
      assert preview["author"] == nil
      assert String.length(preview["text"]) == 280
      assert String.ends_with?(preview["text"], "…")
      refute_received {:slack, "/api/users.info", _, _}
    end

    test "maps Slack's ok:false answers to missing or unavailable", ctx do
      preview = fn ->
        authorized_preview(
          workspace(),
          [ctx.source],
          @message_href,
          ctx.source["connectionId"]
        )
      end

      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.history" => %{"ok" => false, "error" => "channel_not_found"}
      })

      assert {:error, :not_found} = preview.()

      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.history" => %{"ok" => false, "error" => "ratelimited"}
      })

      assert {:error, {:unavailable, {:slack_api, "ratelimited"}}} = preview.()

      # Slack also rate-limits outside its envelope.
      slack_api(%{"/api/auth.test" => {429, %{"ok" => false, "error" => "ratelimited"}}})
      assert {:error, {:unavailable, {:slack_http, 429}}} = preview.()

      # The nearest earlier message is not the linked message.
      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.history" => %{
          "ok" => true,
          "messages" => [%{"ts" => "1786899999.000100", "text" => "earlier"}]
        }
      })

      assert {:error, :not_found} = preview.()
    end

    test "binds the permalink's workspace before any message read", ctx do
      preview = fn ->
        authorized_preview(
          workspace(),
          [ctx.source],
          @message_href,
          ctx.source["connectionId"]
        )
      end

      # A foreign subdomain never dresses itself in this workspace's messages.
      slack_api(%{
        "/api/auth.test" => %{@auth_ok | "url" => "https://other-team.slack.com/"},
        "/api/conversations.history" => %{
          "ok" => true,
          "messages" => [%{"ts" => @message_ts, "text" => "Leaked"}]
        }
      })

      assert {:error, :not_found} = preview.()
      refute_received {:slack, "/api/conversations.history", _, _}

      # An unverifiable team never skips the check.
      slack_api(%{"/api/auth.test" => %{"ok" => false, "error" => "invalid_auth"}})
      assert {:error, {:unavailable, {:slack_api, "invalid_auth"}}} = preview.()
      refute_received {:slack, "/api/conversations.history", _, _}
    end

    test "reads a thread reply through conversations.replies pinned to the exact ts", ctx do
      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.replies" => %{
          "ok" => true,
          "messages" => [
            %{"ts" => @thread_ts, "text" => "Parent", "user" => "U111"},
            %{"ts" => @message_ts, "text" => "The reply", "user" => "U777"}
          ]
        },
        "/api/conversations.info" => %{
          "ok" => true,
          "channel" => %{"id" => "C01234567", "name" => "launch"}
        },
        "/api/users.info" => %{
          "ok" => true,
          "user" => %{"profile" => %{"display_name" => "zanwei"}}
        }
      })

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [ctx.source],
                 @message_href <> "?thread_ts=#{@thread_ts}&cid=C01234567",
                 ctx.source["connectionId"]
               )

      # The reply itself is previewed, not the thread parent Slack lists first.
      assert preview["text"] == "The reply"
      assert preview["postedAt"] == 1_786_900_000_000
      assert preview["author"] == %{"name" => "zanwei", "avatarUrl" => nil, "avatarRef" => nil}

      assert_received {:slack, "/api/conversations.replies",
                       %{
                         "channel" => "C01234567",
                         "ts" => @thread_ts,
                         "latest" => @message_ts,
                         "inclusive" => "true",
                         "limit" => "1"
                       }, _}

      refute_received {:slack, "/api/conversations.history", _, _}
    end

    test "treats a reply missing from its thread window as not found", ctx do
      preview = fn ->
        authorized_preview(
          workspace(),
          [ctx.source],
          @message_href <> "?thread_ts=#{@thread_ts}",
          ctx.source["connectionId"]
        )
      end

      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.replies" => %{
          "ok" => true,
          "messages" => [%{"ts" => @thread_ts, "text" => "Parent"}]
        }
      })

      assert {:error, :not_found} = preview.()

      slack_api(%{
        "/api/auth.test" => @auth_ok,
        "/api/conversations.replies" => %{"ok" => false, "error" => "thread_not_found"}
      })

      assert {:error, :not_found} = preview.()
    end

    test "a Composio Slack source or a disabled binding is never a preview reader", ctx do
      slack_api(%{"/api/auth.test" => @auth_ok})

      # The sourceId pins a saved Composio Slack account: no reader.
      assert {:error, :not_found} =
               authorized_preview(
                 workspace(),
                 [source("slack", "ca-slack")],
                 @message_href,
                 "ca-slack"
               )

      # A disabled managed source is not a reader either.
      assert {:error, :not_found} =
               authorized_preview(
                 workspace(),
                 [Map.put(ctx.source, "enabled", false)],
                 @message_href,
                 ctx.source["connectionId"]
               )

      refute_received {:slack, _, _, _}
      refute_received {:proxy_session, _, _, _}
    end

    test "a revoked managed binding is an unavailable reader, not a missing message", ctx do
      slack_api(%{"/api/auth.test" => @auth_ok})
      _ = Salix.Control.OAuthBindings.delete("grp-1", ctx.binding["binding_id"])

      assert {:error, {:unavailable, :member_identity_unavailable}} =
               authorized_preview(
                 workspace(),
                 [ctx.source],
                 @message_href,
                 ctx.source["connectionId"]
               )

      refute_received {:slack, _, _, _}
    end
  end

  describe "Google Drive files" do
    test "parses every Drive link shape into one kind" do
      for href <- [
            "https://docs.google.com/document/d/1AbC_def-123/edit?tab=t.0#heading=h",
            "https://docs.google.com/spreadsheets/d/1AbC_def-123",
            "https://docs.google.com/presentation/d/1AbC_def-123/present",
            "https://docs.google.com/forms/d/1AbC_def-123/viewform",
            "https://drive.google.com/file/d/1AbC_def-123/view?usp=sharing",
            "https://drive.google.com/open?usp=drive_link&id=1AbC_def-123"
          ] do
        assert {:ok, {:google_drive_file, "1AbC_def-123"}} =
                 RecommendationLinkPreview.parse_href(href)
      end

      for href <- [
            "http://docs.google.com/document/d/1AbC_def-123/edit",
            "https://docs.google.com/drawings/d/1AbC_def-123/edit",
            "https://drive.google.com/drive/folders/1AbC_def-123",
            "https://drive.google.com/open?usp=drive_link",
            # Published /d/e/ links: the literal "e" segment is not a file id.
            "https://docs.google.com/forms/d/e/1FAIpQLSfAbCdEf/viewform",
            "https://docs.google.com/spreadsheets/d/e/2PACX-1vRabc/pubhtml"
          ] do
        assert {:error, :not_found} = RecommendationLinkPreview.parse_href(href)
      end
    end

    test "keeps published /d/e/ links from burning a provider round trip" do
      for href <- [
            "https://docs.google.com/forms/d/e/1FAIpQLSfAbCdEf/viewform",
            "https://docs.google.com/spreadsheets/d/e/2PACX-1vRabc/pubhtml"
          ] do
        assert {:error, :not_found} =
                 authorized_preview(
                   workspace(),
                   [source("googledrive", "ca-drive")],
                   href,
                   "ca-drive"
                 )
      end

      refute_received {:proxy_session, _, _, _}
      refute_received {:proxy, _, _}
    end

    test "omits the owner when Drive reports an empty displayName" do
      respond(
        {:ok,
         %{
           "status" => 200,
           "data" => %{
             "name" => "Launch brief",
             "owners" => [%{"displayName" => "", "photoLink" => "https://avatars.example/dana"}]
           }
         }}
      )

      assert {:ok, %{"title" => "Launch brief", "owner" => nil}} =
               authorized_preview(
                 workspace(),
                 [source("googledrive", "ca-drive")],
                 "https://drive.google.com/file/d/1AbC_def-123/view",
                 "ca-drive"
               )
    end

    test "reads file metadata through the pinned Drive account" do
      respond(
        {:ok,
         %{
           "status" => 200,
           "data" => %{
             "id" => "1AbC_def-123",
             "name" => "Launch brief",
             "mimeType" => "application/vnd.google-apps.document",
             "modifiedTime" => "2026-08-20T10:00:00.000Z",
             "webViewLink" => "https://docs.google.com/document/d/1AbC_def-123/edit",
             "owners" => [
               %{"displayName" => "Dana Wu", "photoLink" => "https://avatars.example/dana"}
             ]
           }
         }}
      )

      assert {:ok, preview} =
               authorized_preview(
                 workspace(),
                 [source("googledrive", "ca-drive")],
                 "https://docs.google.com/document/d/1AbC_def-123/edit?usp=sharing",
                 "ca-drive"
               )

      assert preview == %{
               "kind" => "google_drive_file",
               "href" => "https://docs.google.com/document/d/1AbC_def-123/edit",
               "title" => "Launch brief",
               "fileKind" => "document",
               "owner" => %{
                 "name" => "Dana Wu",
                 "avatarUrl" => "https://avatars.example/dana",
                 "avatarRef" => nil
               },
               "modifiedAt" => 1_787_220_000_000,
               "size" => nil
             }

      assert_received {:proxy_session, "grp-1", "ca-drive", "googledrive"}
      assert_received {:proxy, "sess-1", %{"method" => "GET", "endpoint" => endpoint}}

      assert endpoint ==
               "https://www.googleapis.com/drive/v3/files/1AbC_def-123" <>
                 "?fields=id,name,mimeType,modifiedTime,webViewLink,owners(displayName,photoLink),size" <>
                 "&supportsAllDrives=true"

      assert_received {:proxy_closed, "sess-1"}
    end

    test "maps mime types to file kinds and parses Drive's string size" do
      for {mime, kind} <- [
            {"application/vnd.google-apps.document", "document"},
            {"application/vnd.google-apps.spreadsheet", "spreadsheet"},
            {"application/vnd.google-apps.presentation", "presentation"},
            {"application/vnd.google-apps.form", "form"},
            {"application/vnd.google-apps.folder", "folder"},
            {"application/pdf", "pdf"},
            {"video/mp4", "file"}
          ] do
        respond({:ok, %{"status" => 200, "data" => %{"mimeType" => mime, "size" => "482133"}}})

        assert {:ok, %{"fileKind" => ^kind, "size" => 482_133}} =
                 authorized_preview(
                   workspace(),
                   [source("googledrive", "ca-drive")],
                   "https://drive.google.com/file/d/1AbC_def-123/view",
                   "ca-drive"
                 )
      end

      # An unnamed answer still previews; an unparsable size is no size.
      respond({:ok, %{"status" => 200, "data" => %{"size" => "unknown"}}})

      assert {:ok,
              %{
                "title" => "Untitled",
                "fileKind" => "file",
                "owner" => nil,
                "size" => nil,
                "href" => "https://drive.google.com/open?id=1AbC_def-123"
              }} =
               authorized_preview(
                 workspace(),
                 [source("googledrive", "ca-drive")],
                 "https://drive.google.com/open?id=1AbC_def-123",
                 "ca-drive"
               )
    end

    test "maps a missing file to not found and other statuses to unavailable" do
      respond({:ok, %{"status" => 404, "data" => %{}}})

      assert {:error, :not_found} =
               authorized_preview(
                 workspace(),
                 [source("googledrive", "ca-drive")],
                 "https://drive.google.com/file/d/1AbC_def-123/view",
                 "ca-drive"
               )

      assert_received {:proxy_closed, "sess-1"}

      respond({:ok, %{"status" => 403, "data" => %{}}})

      assert {:error, {:unavailable, {:google_drive_http, 403}}} =
               authorized_preview(
                 workspace(),
                 [source("googledrive", "ca-drive")],
                 "https://drive.google.com/file/d/1AbC_def-123/view",
                 "ca-drive"
               )
    end

    test "replaces one missing Tool Router session and recovers the file" do
      respond_queue([
        {:error, :not_found},
        {:ok, %{"status" => 200, "data" => %{"name" => "Recovered brief"}}}
      ])

      assert {:ok, %{"title" => "Recovered brief"}} =
               authorized_preview(
                 workspace(),
                 [source("googledrive", "ca-drive")],
                 "https://drive.google.com/file/d/1AbC_def-123/view",
                 "ca-drive"
               )

      assert_received {:proxy_session, "grp-1", "ca-drive", "googledrive"}
      assert_received {:proxy_closed, "sess-1"}
      assert_received {:proxy_session, "grp-1", "ca-drive", "googledrive"}
      assert_received {:proxy_closed, "sess-1"}
      refute_received {:proxy_session, _, _, _}
    end
  end

  describe "link shapes" do
    test "only previews supported links and never Gmail" do
      for href <- [
            "https://github.com/AFK-surf/Comma/issues/12",
            "https://mail.google.com/mail/#all/198f2ab4c7d3e011",
            "https://drive.google.com/drive/folders/1AbC_def-123",
            "https://app.slack.com/client/T012345/C01234567",
            "https://www.google.com/calendar/event?eid=%%%"
          ] do
        assert {:error, :not_found} =
                 authorized_preview(
                   workspace(),
                   [
                     source("github", "ca-github"),
                     source("gmail", "ca-gmail"),
                     source("googlecalendar", "ca-calendar")
                   ],
                   href,
                   nil
                 )
      end

      assert {:error, {:bad_request, _}} =
               authorized_preview(
                 workspace(),
                 [source("github", "ca-github")],
                 nil,
                 nil
               )

      refute_received {:execute, _, _, _, _, _}
      refute_received {:proxy_session, _, _, _}
    end

    test "never reads through a non-matching or disabled account" do
      disabled = Map.put(source("github", "ca-github"), "enabled", false)

      assert {:error, :not_found} =
               authorized_preview(
                 workspace(),
                 [source("linear", "ca-linear"), disabled],
                 "https://github.com/AFK-surf/Comma/pull/845",
                 "ca-linear"
               )

      assert {:error, :not_found} =
               authorized_preview(
                 workspace(),
                 [source("github", "ca-github")],
                 "https://linear.app/comma/issue/COMMA-143",
                 "ca-github"
               )

      refute_received {:execute, _, _, _, _, _}
    end

    test "maps provider failures to an unavailable error" do
      respond({:ok, %{"successful" => false, "error" => "rate limited"}})

      assert {:error, {:unavailable, {:provider_failed, "rate limited"}}} =
               authorized_preview(
                 workspace(),
                 [source("github", "ca-github")],
                 "https://github.com/AFK-surf/Comma/pull/845",
                 "ca-github"
               )

      respond({:error, :timeout})

      assert {:error, {:unavailable, :timeout}} =
               authorized_preview(
                 workspace(),
                 [source("notion", "ca-notion")],
                 "https://www.notion.so/4b8e7d0d9f1a4ed89d6ba8d11080a812",
                 "ca-notion"
               )
    end
  end

  defp respond(response),
    do: SystemsRuntime.put_env(:comma_web, :recommendation_link_preview_test_response, response)

  defp respond_queue(responses),
    do: SystemsRuntime.put_env(:comma_web, :recommendation_link_preview_test_responses, responses)

  test "production preview never borrows a group Composio account without viewer consent" do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    workspace = Map.put(workspace(), "owner_user_id", "viewer-no-consent")
    viewer = workspace["owner_user_id"]

    for href <- [
          "https://workspace.slack.com/archives/C01234567/p1786900000000200",
          "https://drive.google.com/file/d/1AbC_dEf-9/view",
          "https://www.google.com/calendar/event?eid=ZXZ0MTIzIHphbndlaUBjb21tYS5sb2NhbA"
        ] do
      assert {:error, :not_found} =
               CommaWeb.RecommendationLinkPreview.preview_connected(
                 workspace,
                 href,
                 "unconsented-group-account",
                 viewer
               )
    end

    # Outlook collection exists on main, but these opaque web links do not
    # establish a resource ID suitable for a bounded, authorized Graph read.
    for href <- [
          "https://outlook.office.com/mail/deeplink/read/opaque",
          "https://outlook.office.com/calendar/item/opaque",
          "https://mail.google.com/mail/#inbox/opaque"
        ] do
      assert {:error, :not_found} =
               CommaWeb.RecommendationLinkPreview.parse_href(href)
    end
  end

  describe "still.fail chats" do
    defmodule FakeStillfailPort do
      @behaviour SalixIM.Ports.StationHostedTasks

      @impl true
      def read(_scope, _station_id, thread, opts) do
        case SystemsRuntime.get_env(:comma_web, {:stillfail_preview_read, thread}) do
          fun when is_function(fun, 1) -> fun.(opts)
          response -> response || {:error, :device_offline}
        end
      end

      @impl true
      def say(_scope, _station_id, _thread, _text, _key, _requester, _opts \\ %{}),
        do: {:error, :not_supported}

      @impl true
      def workspace_names(_group_id),
        do: {:ok, %{"dev-sf-1" => "pengx17"}}
    end

    test "reads recent messages for owner, degrades gracefully when offline, and rejects non-owners" do
      owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
      prev_port = SystemsRuntime.get_env(:salix_im, :station_hosted_tasks_mod)
      SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, FakeStillfailPort)

      suffix = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      tenant_id = "ten-sf-#{suffix}"
      group_id = "grp-sf-#{suffix}"

      workspace = %{
        "id" => "wsp-sf-#{suffix}",
        "default_group_id" => group_id,
        "salix_tenant_id" => tenant_id,
        "owner_user_id" => "usr-owner"
      }

      {:ok, station} = SalixStore.StillfailStations.ensure(tenant_id, group_id, "dev-sf-1")

      on_exit(fn ->
        if is_nil(prev_port),
          do: SystemsRuntime.delete_env(:salix_im, :station_hosted_tasks_mod),
          else: SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, prev_port)

        SystemsRuntime.delete_env(:comma_web, {:stillfail_preview_read, "chat:c-online"})
        SystemsRuntime.delete_env(:comma_web, {:stillfail_preview_read, "chat:c-offline"})
        SalixStore.StationTaskIndex.delete_station(station.id)
        Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
      end)

      online_url = "https://app.youdid.wtf/o/ws/#{station.id}/chat%3Ac-online"
      offline_url = "https://app.youdid.wtf/o/ws/#{station.id}/chat%3Ac-offline"

      assert {:ok, _} =
               SalixStore.StationTaskIndex.apply_page(station, "dev-sf-1", %{
                 "epoch" => "e1",
                 "since" => 0,
                 "reset" => true,
                 "rows" => [
                   %{
                     "thread" => "chat:c-online",
                     "rev" => 1,
                     "title" => "Duo monoid 发热排查",
                     "status" => "needs_review",
                     "created_by" => "owner@comma.test",
                     "created_at" => 1_000,
                     "last_activity_at" => 1_795_580_000_000,
                     "attention" => "need",
                     "waits_for" => ["owner@comma.test"],
                     "labels" => ["card:options"],
                     "note" => "决定是否重签重装",
                     "url" => online_url
                   },
                   %{
                     "thread" => "chat:c-offline",
                     "rev" => 2,
                     "title" => "Offline station chat",
                     "status" => "in_progress",
                     "created_by" => "owner@comma.test",
                     "created_at" => 1_000,
                     "last_activity_at" => 1_795_580_005_000,
                     "note" => "Waiting on build",
                     "url" => offline_url
                   }
                 ]
               })

      SystemsRuntime.put_env(
        :comma_web,
        {:stillfail_preview_read, "chat:c-online"},
        {:ok,
         %{
           "through" => 2,
           "messages" => [
             %{
               "seq" => 1,
               "author_kind" => "person",
               "author" => "owner@comma.test",
               "text" => "帮我排查一下手机发烫的原因",
               "at" => 1_795_579_900_000
             },
             %{
               "seq" => 2,
               "author_kind" => "agent",
               "author" => "agent",
               "text" => "定位到轮询间隔太短，已修完并通过单测。",
               "at" => 1_795_580_000_000,
               "card" => %{
                 "type" => "options",
                 "options" => [
                   %{"label" => "重签并安装"},
                   %{"label" => "先不装"}
                 ]
               }
             }
           ]
         }}
      )

      SystemsRuntime.put_env(
        :comma_web,
        {:stillfail_preview_read, "chat:c-offline"},
        {:error, :device_offline}
      )

      assert {:ok, preview} =
               RecommendationLinkPreview.preview_connected(
                 workspace,
                 online_url,
                 nil,
                 "usr-owner"
               )

      assert preview["kind"] == "stillfail_chat"
      assert preview["title"] == "Duo monoid 发热排查"
      assert preview["stationName"] == "pengx17"
      assert preview["status"] == "need"
      assert preview["note"] == "决定是否重签重装"
      assert preview["offline"] == false
      assert length(preview["messages"]) == 2
      assert List.last(preview["messages"])["card"]["options"] == ["重签并安装", "先不装"]

      assert {:ok, offline_preview} =
               RecommendationLinkPreview.preview_connected(
                 workspace,
                 offline_url,
                 nil,
                 "usr-owner"
               )

      assert offline_preview["kind"] == "stillfail_chat"
      assert offline_preview["status"] == "running"
      assert offline_preview["offline"] == true
      assert offline_preview["messages"] == []

      assert {:error, :not_found} =
               RecommendationLinkPreview.preview_connected(
                 workspace,
                 online_url,
                 nil,
                 "other-user"
               )

      refute CommaWeb.WebLinkPreview.public_page?(online_url)
    end
  end

  defp workspace,
    do: %{"id" => "wsp-1", "default_group_id" => "grp-1", "salix_tenant_id" => "ten-1"}

  # Answers by Web API path. A `{status, body}` answer sets the HTTP status.
  # Every request reports its path, query and authorization to the test.
  defp slack_api(answers) do
    test_pid = SystemsRuntime.Proc.self()

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      SystemsRuntime.Proc.send(
        test_pid,
        {:slack, conn.request_path, conn.query_params,
         Plug.Conn.get_req_header(conn, "authorization")}
      )

      case Map.fetch(answers, conn.request_path) do
        {:ok, fun} when is_function(fun, 1) ->
          case fun.(conn.query_params) do
            {status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
            body -> Req.Test.json(conn, body)
          end

        {:ok, {status, body}} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

        {:ok, body} ->
          Req.Test.json(conn, body)

        :error ->
          Req.Test.json(conn, %{"ok" => false, "error" => "unknown_method"})
      end
    end)
  end

  defp managed_slack(binding_id) do
    %{
      "appId" => "slack",
      "appName" => "Slack",
      "connectionId" => binding_id,
      "enabled" => true,
      "kind" => "managed_oauth",
      "toolkit" => "slack"
    }
  end

  defp source(toolkit, connection_id) do
    %{
      "appId" => toolkit,
      "appName" => String.capitalize(toolkit),
      "connectionId" => connection_id,
      "enabled" => true,
      "kind" => "composio",
      "toolkit" => toolkit
    }
  end

  defp authorized_preview(workspace, sources, href, source_id) do
    viewer = workspace["owner_user_id"] || "test-viewer"
    workspace = Map.put(workspace, "owner_user_id", viewer)
    CommaWeb.RecommendationLinkPreview.preview(workspace, sources, href, source_id, viewer)
  end
end
