defmodule BridgeForTeamsWeb.DashboardAPISlackOnboardingReportTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Memberships, Projects}
  alias BridgeForTeams.TestSupport.CanonicalAgentClient

  setup %{conn: conn} do
    %{conn: conn, user: user, org: org} = register_and_log_in_user(%{conn: conn})

    {:ok, project} =
      CanonicalAgentClient.create_provisioned_project(org.id, %{
        "name" => "Onboarding swarm",
        "slug" => "onboarding-swarm"
      })

    on_exit(fn ->
      SystemsRuntime.delete_env(:bridge_for_teams_web, :slack_onboarding_report_trigger)
    end)

    %{conn: conn, user: user, org: org, project: project}
  end

  defp report_path(org, project),
    do: "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/slack-onboarding-report"

  test "queues onboarding report activation with admin email default and strict string params", %{
    conn: conn,
    user: user,
    org: org,
    project: project
  } do
    parent = self()

    SystemsRuntime.put_env(
      :bridge_for_teams_web,
      :slack_onboarding_report_trigger,
      fn ref, params ->
        send(parent, {:triggered, ref, params})

        {:ok,
         %{
           "status" => "queued",
           "inserted" => true,
           "connect_id" => ref["connect_id"],
           "channel_ids" => params["channel_ids"],
           "delivery_mode" => "dm",
           "recipient_user_id" => "U01ADMIN",
           "report_id" => "r_abc",
           "source_message_id" => "im_provider:slack:conn_1:onboarding_report:r_abc"
         }}
      end
    )

    resp =
      conn
      |> post(report_path(org, project), %{
        "connect_id" => "conn_1",
        "channel_ids" => ["C01OPS001"]
      })
      |> json_response(200)

    assert resp["data"]["status"] == "queued"
    assert resp["data"]["inserted"] == true
    assert resp["data"]["delivery_mode"] == "dm"

    assert_received {:triggered, ref, params}
    assert ref == %{"group_id" => project.salix_group_id, "connect_id" => "conn_1"}
    assert params["channel_ids"] == ["C01OPS001"]
    assert params["recipient_email"] == user.email
    refute Map.has_key?(params, "recipient_name")
    refute Map.has_key?(params, "channels")
  end

  test "rejects non-string or malformed params with 422 without calling Salix", %{
    conn: conn,
    org: org,
    project: project
  } do
    parent = self()

    SystemsRuntime.put_env(
      :bridge_for_teams_web,
      :slack_onboarding_report_trigger,
      fn ref, params ->
        send(parent, {:unexpected_call, ref, params})
        {:ok, %{}}
      end
    )

    for {payload, expected_code} <- [
          {%{"channel_ids" => ["C01OPS001"]}, "missing_connect_id"},
          {%{"connect_id" => %{"bad" => 1}, "channel_ids" => ["C01OPS001"]},
           "missing_connect_id"},
          {%{"connect_id" => "conn_1", "channel_ids" => [%{"id" => "C01OPS001"}]},
           "invalid_channels"},
          {%{"connect_id" => "conn_1", "channel_ids" => ["bad-id"]}, "invalid_channels"},
          {%{"connect_id" => "conn_1", "channel_ids" => ["C01AAA111", "C01BBB222", "C01CCC333"]},
           "too_many_channels"},
          {%{"connect_id" => "conn_1", "channel_ids" => ["C01OPS001"], "report_id" => ["bad"]},
           "invalid_report_id"},
          {%{
             "connect_id" => "conn_1",
             "channel_ids" => ["C01OPS001"],
             "report_id" => "bad id\nwith newline"
           }, "invalid_report_id"},
          {%{
             "connect_id" => "conn_1",
             "channel_ids" => ["C01OPS001"],
             "report_id" => String.duplicate("x", 65)
           }, "invalid_report_id"},
          {%{"connect_id" => "conn_1", "channel_ids" => ["C01OPS001"], "report_id" => ""},
           "invalid_report_id"},
          {%{"connect_id" => "conn_1", "channel_ids" => ["C01OPS001"], "report_id" => "   "},
           "invalid_report_id"},
          {%{"connect_id" => "conn_1", "channel_ids" => ["C01OPS001"], "report_id" => " r_1"},
           "invalid_report_id"},
          {%{"connect_id" => "conn_1", "channel_ids" => ["C01OPS001"], "report_id" => "r_1\n"},
           "invalid_report_id"}
        ] do
      resp = conn |> post(report_path(org, project), payload) |> json_response(422)
      assert resp["error"]["code"] == expected_code
    end

    refute_received {:unexpected_call, _, _}

    valid_64 = String.duplicate("a", 64)

    SystemsRuntime.put_env(
      :bridge_for_teams_web,
      :slack_onboarding_report_trigger,
      fn _ref, params ->
        assert params["report_id"] == valid_64
        {:ok, %{"status" => "queued", "inserted" => true, "report_id" => valid_64}}
      end
    )

    ok_resp =
      conn
      |> post(report_path(org, project), %{
        "connect_id" => "conn_1",
        "channel_ids" => ["C01OPS001"],
        "report_id" => valid_64
      })
      |> json_response(200)

    assert ok_resp["data"]["report_id"] == valid_64
  end

  test "returns 404 for unknown/cross-project connect_id and maps recipient/channel errors", %{
    conn: conn,
    org: org,
    project: project
  } do
    {:ok, other_project} =
      CanonicalAgentClient.create_provisioned_project(org.id, %{
        "name" => "Other Swarm",
        "slug" => "other-swarm"
      })

    {:ok, other_connect} =
      SalixIM.ProviderConnects.create_slack_im_connect(
        org.salix_tenant_id,
        other_project.salix_group_id,
        %{
          "app_id" => "A01CROSS#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "client_id" => "cid_cross",
          "client_secret" => "csec_cross",
          "signing_secret" => "ssec_cross"
        }
      )

    other_connect_id = other_connect["connect_id"]

    assert {:ok, %{"connect_id" => ^other_connect_id}} =
             SalixIM.ProviderConnects.get_active_connect_by_id(
               other_project.salix_group_id,
               other_connect_id,
               "slack"
             )

    resp =
      conn
      |> post(report_path(org, project), %{
        "connect_id" => other_connect_id,
        "channel_ids" => ["C01OPS001"]
      })
      |> json_response(404)

    assert resp["error"]["code"] == "connect_not_found"

    SystemsRuntime.put_env(
      :bridge_for_teams_web,
      :slack_onboarding_report_trigger,
      fn _ref, _params -> {:error, :recipient_not_internal_human} end
    )

    resp =
      conn
      |> post(report_path(org, project), %{
        "connect_id" => "conn_1",
        "channel_ids" => ["C01OPS001"]
      })
      |> json_response(403)

    assert resp["error"]["code"] == "recipient_not_internal_human"

    SystemsRuntime.put_env(
      :bridge_for_teams_web,
      :slack_onboarding_report_trigger,
      fn _ref, _params -> {:error, {:channel_not_accessible, "C01OPS001"}} end
    )

    resp =
      conn
      |> post(report_path(org, project), %{
        "connect_id" => "conn_1",
        "channel_ids" => ["C01OPS001"]
      })
      |> json_response(422)

    assert resp["error"]["code"] == "channel_not_accessible"
    assert resp["error"]["details"]["channel_id"] == "C01OPS001"
  end

  test "returns 403 for non-admin swarm member, 404 for archived project, and 503 when unavailable",
       %{
         conn: conn,
         org: org,
         project: project
       } do
    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

    member_conn = log_in_user(build_conn(), member)

    resp =
      member_conn
      |> post(report_path(org, project), %{
        "connect_id" => "conn_1",
        "channel_ids" => ["C01OPS001"]
      })
      |> json_response(403)

    assert resp["error"]["code"] == "forbidden"

    SystemsRuntime.put_env(
      :bridge_for_teams_web,
      :slack_onboarding_report_trigger,
      fn _ref, _params -> {:error, :unavailable} end
    )

    resp =
      conn
      |> post(report_path(org, project), %{
        "connect_id" => "conn_1",
        "channel_ids" => ["C01OPS001"]
      })
      |> json_response(503)

    assert resp["error"]["code"] == "runtime_unavailable"

    {:ok, archived} = Projects.archive_project(project)

    resp =
      conn
      |> post(report_path(org, archived), %{
        "connect_id" => "conn_1",
        "channel_ids" => ["C01OPS001"]
      })
      |> json_response(404)

    assert resp["error"]["code"] == "project_not_found"
  end

  test "deduplicates identical onboarding report triggers against the real Router conversation",
       %{
         project: project
       } do
    connect = %{
      "provider" => "slack",
      "group_id" => project.salix_group_id,
      "connect_id" => "conn_dedupe_real",
      "workspace_id" => "T01DEDUPE",
      "workspace_name" => "Acme Dedupe",
      "bot_user_id" => "U01BOTDEDUPE"
    }

    internal_user = %{
      "id" => "U01REALHUMAN",
      "team_id" => "T01DEDUPE",
      "name" => "lin",
      "real_name" => "Lin Chen",
      "deleted" => false,
      "is_bot" => false,
      "is_app_user" => false,
      "is_restricted" => false,
      "is_ultra_restricted" => false,
      "is_stranger" => false,
      "is_invited_user" => false,
      "profile" => %{"email" => "lin@example.com", "display_name" => "Lin"}
    }

    joined_channel = %{
      "id" => "C01DEDUPE01",
      "name" => "ops-alerts",
      "is_channel" => true,
      "is_im" => false,
      "is_mpim" => false,
      "is_archived" => false,
      "is_member" => true
    }

    opts = [
      fetch_user: fn _c, "U01REALHUMAN" -> {:ok, internal_user} end,
      fetch_channel: fn _c, "C01DEDUPE01" -> {:ok, joined_channel} end
    ]

    params = %{
      "channel_ids" => ["C01DEDUPE01"],
      "recipient_user_id" => "U01REALHUMAN"
    }

    assert {:ok, first} = SalixIM.SlackOnboardingReport.trigger(connect, params, opts)
    assert first["status"] == "queued"
    assert first["inserted"] == true

    assert {:ok, second} = SalixIM.SlackOnboardingReport.trigger(connect, params, opts)
    assert second["status"] == "already_queued"
    assert second["inserted"] == false
    assert second["source_message_id"] == first["source_message_id"]

    {:ok, conv} = SalixIM.RouterConversationInput.ensure(project.salix_group_id)

    {:ok, page} =
      SalixIM.Conversations.list_group_conversation_message_page(
        project.salix_group_id,
        conv["conversation_id"]
      )

    matching =
      Enum.filter(page["messages"] || [], fn msg ->
        get_in(msg, ["metadata", "event_type"]) == "onboarding_report"
      end)

    assert length(matching) == 1
  end
end
