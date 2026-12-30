defmodule BridgeForTeamsWeb.ProjectIMConnectControllerTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeams.CLI.Login, as: CLILogin
  alias BridgeForTeams.{Agents, Memberships}
  alias BridgeForTeamsWeb.DashboardEndpoint

  defmodule SlackConnectSalixClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    @moduledoc false

    def child_spec(_opts) do
      %{id: __MODULE__, start: {Agent, :start_link, [fn -> [] end, [name: __MODULE__]]}}
    end

    def list_group_im_connects(group_id, provider) do
      connects =
        Agent.get(__MODULE__, fn connects ->
          connects
          |> Enum.filter(&(provider in [nil, &1["provider"]]))
          |> Enum.map(&Map.put_new(&1, "group_id", group_id))
        end)

      {:ok, connects}
    end

    def create_slack_im_connect(_tenant_id, group_id, attrs) do
      connect =
        attrs
        |> Map.take(~w(app_id client_id app_name inbound_agent_id))
        |> Map.merge(%{
          "connect_id" => "conn_slack_1",
          "provider" => "slack",
          "group_id" => group_id,
          "oauth_url" => "https://slack.example.test/oauth?connect_id=conn_slack_1",
          "bot_user_id" => "UWORKERBOT",
          "bot_username" => "project_worker_bot",
          "client_secret_configured" => Map.has_key?(attrs, "client_secret"),
          "signing_secret_configured" => Map.has_key?(attrs, "signing_secret")
        })

      Agent.update(__MODULE__, fn connects -> [connect | connects] end)
      {:ok, connect}
    end

    def update_slack_im_connect(_tenant_id, group_id, connect_id, attrs) do
      case validate_fake_exemptions(attrs) do
        :ok ->
          do_update_slack_im_connect(group_id, connect_id, attrs)

        {:error, _} = error ->
          error
      end
    end

    defp validate_fake_exemptions(attrs) do
      Enum.reduce_while(
        ["trusted_internal_chat_ids", "trusted_external_user_ids"],
        :ok,
        fn key, :ok ->
          case Map.fetch(attrs, key) do
            :error ->
              {:cont, :ok}

            {:ok, list} when is_list(list) ->
              cond do
                not Enum.all?(list, &is_binary/1) ->
                  {:halt, {:error, {:bad_request, "#{key} must be a list of strings"}}}

                length(Enum.uniq(list)) > 200 ->
                  {:halt, {:error, {:bad_request, "#{key} has more than 200 entries"}}}

                true ->
                  {:cont, :ok}
              end

            {:ok, _} ->
              {:halt, {:error, {:bad_request, "#{key} must be a list of strings"}}}
          end
        end
      )
    end

    defp do_update_slack_im_connect(group_id, connect_id, attrs) do
      updated =
        Agent.get_and_update(__MODULE__, fn connects ->
          connect =
            connects
            |> Enum.find(&(&1["connect_id"] == connect_id))
            |> case do
              nil ->
                nil

              existing ->
                existing
                |> Map.merge(
                  Map.take(
                    attrs,
                    ~w(app_id client_id app_name inbound_agent_id auto_join_public_channels trusted_internal_chat_ids trusted_external_user_ids)
                  )
                )
                |> Map.put("group_id", group_id)
                |> maybe_put_configured("client_secret_configured", attrs, "client_secret")
                |> maybe_put_configured("signing_secret_configured", attrs, "signing_secret")
            end

          if connect do
            {connect,
             Enum.map(connects, &if(&1["connect_id"] == connect_id, do: connect, else: &1))}
          else
            {nil, connects}
          end
        end)

      if updated, do: {:ok, updated}, else: {:error, :not_found}
    end

    def disable_im_connect(_tenant_id, _group_id, connect_id) do
      update_connect(connect_id, &Map.put(&1, "disabled_at", "2026-06-26T00:00:00Z"))
    end

    def set_im_connect_member_scope(_tenant_id, _group_id, connect_id, scope) do
      with :ok <- update_connect(connect_id, &Map.put(&1, "member_scope", scope)) do
        {:ok,
         Agent.get(__MODULE__, fn connects ->
           Enum.find(connects, &(&1["connect_id"] == connect_id))
         end)}
      end
    end

    def enable_im_connect(_tenant_id, _group_id, connect_id) do
      update_connect(connect_id, &Map.put(&1, "disabled_at", nil))
    end

    def delete_im_connect(_tenant_id, _group_id, connect_id) do
      Agent.update(__MODULE__, fn connects ->
        Enum.reject(connects, &(&1["connect_id"] == connect_id))
      end)

      :ok
    end

    defp update_connect(connect_id, fun) do
      found? =
        Agent.get_and_update(__MODULE__, fn connects ->
          found? = Enum.any?(connects, &(&1["connect_id"] == connect_id))

          {found?,
           Enum.map(connects, &if(&1["connect_id"] == connect_id, do: fun.(&1), else: &1))}
        end)

      if found?, do: :ok, else: {:error, :not_found}
    end

    defp maybe_put_configured(connect, field, attrs, credential_field) do
      if Map.has_key?(attrs, credential_field) do
        Map.put(connect, field, true)
      else
        connect
      end
    end
  end

  defmodule SlackConnectUnavailableClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    @moduledoc false

    def list_group_im_connects(_group_id, _provider), do: {:error, :unavailable}
  end

  defmodule SlackConnectAppInUseClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    @moduledoc false

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}

    def create_slack_im_connect(_tenant_id, _group_id, _attrs),
      do: {:error, {:bad_request, "slack app_id is already used by another connect"}}
  end

  setup do
    previous_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    on_exit(fn ->
      if previous_client do
        SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous_client)
      else
        SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
      end
    end)

    start_supervised!(SlackConnectSalixClient)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, SlackConnectSalixClient)

    %{user: user, org: org} = org_with_owner_fixture(org: %{slug: "acme", name: "Acme"})

    {:ok, project} =
      BridgeForTeams.TestSupport.CanonicalAgentClient.create_provisioned_project(org.id, %{
        "name" => "Support",
        "slug" => "support"
      })

    [router] = Agents.list_agents(project.id)
    {:ok, %{token: token, session: session}} = Sessions.create(user, device: "bft-cli")
    {:ok, _grants} = CLILogin.grant_cli_session_orgs(session, [org.id], user.id)

    %{
      user: user,
      org: org,
      project: project,
      inbound_agent_id: router.salix_agent_id,
      token: token
    }
  end

  test "project Slack connect API uses ProjectIMConnects lifecycle and redacts secrets", %{
    org: org,
    project: project,
    inbound_agent_id: inbound_agent_id,
    token: token
  } do
    base = project_slack_path(org.slug, project.slug)

    initial = api(:get, base, token) |> json_data()
    assert initial["mode"] == "project_im_connects_list"
    assert initial["provider"] == "slack"
    assert initial["connects"] == []

    create = api(:post, base, token, slack_create_body(inbound_agent_id))
    assert create.status == 200
    refute create.resp_body =~ "client-secret-value"
    refute create.resp_body =~ "signing-secret-value"
    created = json_data(create)

    assert created["mode"] == "project_im_connect_create"
    assert created["connect"]["connect_id"] == "conn_slack_1"
    assert created["connect"]["app_id"] == "A123"
    assert created["connect"]["inbound_agent_id"] == inbound_agent_id
    assert created["connect"]["bot_user_id"] == "UWORKERBOT"
    assert created["connect"]["bot_username"] == "project_worker_bot"
    assert created["connect"]["client_secret_configured"] == true
    assert created["connect"]["signing_secret_configured"] == true
    assert created["connect"]["install_status"] == "pending_oauth"
    assert created["oauth_url"] =~ "conn_slack_1"
    refute Map.has_key?(created["connect"], "client_secret")
    refute Map.has_key?(created["connect"], "signing_secret")

    disabled = api(:post, base <> "/conn_slack_1/disable", token, %{}) |> json_data()
    assert disabled["mode"] == "project_im_connect_disable"
    assert disabled["connect"]["disabled_at"]
    assert disabled["connect"]["install_status"] == "disabled"

    enabled = api(:post, base <> "/conn_slack_1/enable", token, %{}) |> json_data()
    assert enabled["mode"] == "project_im_connect_enable"
    assert is_nil(enabled["connect"]["disabled_at"])
    assert enabled["connect"]["install_status"] == "pending_oauth"

    deleted = api(:delete, base <> "/conn_slack_1", token) |> json_data()
    assert deleted["mode"] == "project_im_connect_delete"
    assert deleted["connect_id"] == "conn_slack_1"
    assert deleted["connects"] == []
  end

  test "project Slack connect API binds a connection to Tasks without resubmitting credentials",
       %{
         org: org,
         project: project,
         inbound_agent_id: inbound_agent_id,
         token: token
       } do
    base = project_slack_path(org.slug, project.slug)

    created = api(:post, base, token, slack_create_body(inbound_agent_id)) |> json_data()
    assert created["connect"]["client_secret_configured"] == true
    assert created["connect"]["signing_secret_configured"] == true

    updated =
      api(:patch, base <> "/conn_slack_1", token, %{"inbound_tasks" => %{}})
      |> json_data()

    assert updated["mode"] == "project_im_connect_update"
    assert updated["connect"]["connect_id"] == "conn_slack_1"

    assert updated["connect"]["inbound_agent_id"] == inbound_agent_id

    assert updated["connect"]["app_id"] == "A123"
    assert updated["connect"]["client_secret_configured"] == true
    assert updated["connect"]["signing_secret_configured"] == true
    refute updated["connect"]["client_secret"]
    refute updated["connect"]["signing_secret"]
  end

  test "project Slack connect API turns off joining new public channels alone", %{
    org: org,
    project: project,
    inbound_agent_id: inbound_agent_id,
    token: token
  } do
    base = project_slack_path(org.slug, project.slug)
    _created = api(:post, base, token, slack_create_body(inbound_agent_id)) |> json_data()

    updated =
      api(:patch, base <> "/conn_slack_1", token, %{"auto_join_public_channels" => false})
      |> json_data()

    assert updated["mode"] == "project_im_connect_update"
    assert updated["connect"]["auto_join_public_channels"] == false
    assert updated["connect"]["inbound_agent_id"] == inbound_agent_id

    missing = api(:patch, base <> "/conn_slack_1", token, %{})
    assert missing.status == 400
    assert Jason.decode!(missing.resp_body)["error"]["code"] == "missing_inbound_agent"

    # Whose people the workspace's people are changes alone too.
    updated =
      api(:patch, base <> "/conn_slack_1", token, %{"member_scope" => "external"})
      |> json_data()

    assert updated["connect"]["member_scope"] == "external"
    assert updated["connect"]["auto_join_public_channels"] == false

    invalid = api(:patch, base <> "/conn_slack_1", token, %{"member_scope" => "everyone"})
    assert invalid.status == 400
    assert Jason.decode!(invalid.resp_body)["error"]["code"] == "invalid_member_scope"

    # Audience exemptions can be set, cleared, and reject invalid inputs with 400.
    exempted =
      api(:patch, base <> "/conn_slack_1", token, %{
        "trusted_internal_chat_ids" => ["C_TRUSTED_1"],
        "trusted_external_user_ids" => ["U_PARTNER_1"]
      })
      |> json_data()

    assert exempted["connect"]["trusted_internal_chat_ids"] == ["C_TRUSTED_1"]
    assert exempted["connect"]["trusted_external_user_ids"] == ["U_PARTNER_1"]

    cleared =
      api(:patch, base <> "/conn_slack_1", token, %{
        "trusted_internal_chat_ids" => [],
        "trusted_external_user_ids" => []
      })
      |> json_data()

    assert cleared["connect"]["trusted_internal_chat_ids"] == []
    assert cleared["connect"]["trusted_external_user_ids"] == []

    bad_type =
      api(:patch, base <> "/conn_slack_1", token, %{
        "trusted_internal_chat_ids" => "C_NOT_A_LIST"
      })

    assert bad_type.status == 400

    too_many =
      api(:patch, base <> "/conn_slack_1", token, %{
        "trusted_external_user_ids" => Enum.map(1..201, &"U_#{&1}")
      })

    assert too_many.status == 400

    # Combined PATCH validates every field before writing: invalid exemptions
    # must not mutate auto_join_public_channels on a 400 response.
    combined_invalid =
      api(:patch, base <> "/conn_slack_1", token, %{
        "auto_join_public_channels" => true,
        "trusted_external_user_ids" => Enum.map(1..201, &"U_#{&1}")
      })

    assert combined_invalid.status == 400

    %{"connects" => [refreshed]} = api(:get, base, token) |> json_data()
    assert refreshed["auto_join_public_channels"] == false

    # Malformed inbound_tasks in a combined PATCH must return 400 and not persist exemptions.
    malformed_inbound =
      api(:patch, base <> "/conn_slack_1", token, %{
        "inbound_tasks" => "bad",
        "trusted_internal_chat_ids" => ["C_BAD_TEST"]
      })

    assert malformed_inbound.status == 400
    %{"connects" => [refreshed_after]} = api(:get, base, token) |> json_data()
    refute "C_BAD_TEST" in List.wrap(refreshed_after["trusted_internal_chat_ids"])

    # Valid inbound_agent_id combined with malformed inbound_tasks must still return 400 and not write.
    malformed_both =
      api(:patch, base <> "/conn_slack_1", token, %{
        "inbound_agent_id" => inbound_agent_id,
        "inbound_tasks" => "bad",
        "trusted_internal_chat_ids" => ["C_BAD_BOTH"]
      })

    assert malformed_both.status == 400
    %{"connects" => [refreshed_both]} = api(:get, base, token) |> json_data()
    refute "C_BAD_BOTH" in List.wrap(refreshed_both["trusted_internal_chat_ids"])
  end

  test "project Slack connect API enforces project read and write permissions", %{
    org: org,
    project: project,
    inbound_agent_id: inbound_agent_id
  } do
    member = user_fixture(email: "slack-connect-member@example.com")
    {:ok, _membership} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _project_membership} = Memberships.put_project_member(project.id, member.id, "user")

    {:ok, %{token: member_token, session: member_session}} =
      Sessions.create(member, device: "bft-cli")

    {:ok, _grants} = CLILogin.grant_cli_session_orgs(member_session, [org.id], member.id)

    base = project_slack_path(org.slug, project.slug)

    assert api(:get, base, member_token).status == 200

    create = api(:post, base, member_token, slack_create_body(inbound_agent_id))
    assert create.status == 403
    assert %{"ok" => false, "error" => %{"code" => "forbidden"}} = Jason.decode!(create.resp_body)
  end

  defp project_slack_path(org, project) do
    "/v1/orgs/#{org}/projects/#{project}/im/slack/connects"
  end

  defp slack_create_body(inbound_agent_id) do
    %{
      "app_id" => "A123",
      "client_id" => "123.abc",
      "client_secret" => "client-secret-value",
      "signing_secret" => "signing-secret-value",
      "app_name" => "Project Worker",
      "inbound_agent_id" => inbound_agent_id
    }
  end

  defp api(method, path, token, body \\ nil) do
    body = if is_nil(body), do: nil, else: Jason.encode!(body)

    method
    |> build_conn(path, body)
    |> put_req_header("accept", "application/json")
    |> maybe_put_json_content_type(body)
    |> put_req_header("authorization", "Bearer #{token}")
    |> DashboardEndpoint.call([])
  end

  defp maybe_put_json_content_type(conn, nil), do: conn

  defp maybe_put_json_content_type(conn, _body),
    do: put_req_header(conn, "content-type", "application/json")

  defp json_data(conn) do
    assert conn.status == 200
    assert %{"ok" => true, "data" => data} = Jason.decode!(conn.resp_body)
    data
  end
end
