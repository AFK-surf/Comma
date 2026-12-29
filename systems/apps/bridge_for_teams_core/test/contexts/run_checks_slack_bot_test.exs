defmodule BridgeForTeams.RunChecksSlackBotTest do
  use BridgeForTeams.DataCase, async: false
  use SystemsClock.Case, async: false

  alias BridgeForTeams.{Observability, OnboardingStatus, Orgs, Projects, RunChecks}

  defmodule StubClient do
    @moduledoc false
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    def list_group_im_connects(_group_id, "slack") do
      {:ok, SystemsRuntime.get_env(:bridge_for_teams_core, :test_slack_bot_connects, [])}
    end

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}

    def slack_bot_health(params) do
      case SystemsRuntime.get_env(:bridge_for_teams_core, :test_slack_bot_health_fn) do
        fun when is_function(fun, 1) -> fun.(params)
        other -> other
      end
    end

    def get_group(group_id),
      do: {:ok, %{"group_id" => group_id, "router_agent_id" => "agt_router_1"}}

    def meeting_calendar_policy(_params), do: {:error, :calendar_policy_not_configured}
  end

  setup do
    previous_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, StubClient)

    on_exit(fn ->
      if previous_client,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous_client),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)

      SystemsRuntime.delete_env(:bridge_for_teams_core, :test_slack_bot_connects)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :test_slack_bot_health_fn)
    end)

    {:ok, org} = Orgs.create_org(%{name: "Slack Checks Org", slug: "slack-checks-org"})
    {:ok, project} = Projects.create_project(org.id, %{"name" => "Swarm A", "slug" => "swarm-a"})

    {:ok, org: org, project: project}
  end

  defp slack_connect(overrides \\ %{}) do
    Map.merge(
      %{
        "connect_id" => "con_slack_1",
        "provider" => "slack",
        "app_id" => "A01234567",
        "signing_secret_configured" => true,
        "oauth_completed_at" => 1_700_000_000_000,
        "oauth_bot_scopes" => %{
          "status" => "known",
          "scopes" => RunChecks.required_slack_bot_scopes(),
          "observed_at" => 1_700_000_000_000
        }
      },
      overrides
    )
  end

  defp gate_by_id(result, id) do
    Enum.find(result.gates, &(&1.gate_id == id))
  end

  test "all 4 gates pass and Observability records slack_bot under project subject",
       %{org: org, project: project} do
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_connects, [slack_connect()])

    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:ok,
       %{
         "ok" => true,
         "token_live" => true,
         "bot_id" => "B012345",
         "workspace_id" => "T012345",
         "channels_joined" => 3,
         "channels_truncated" => false,
         "checked_at" => "2026-12-29T00:00:00Z"
       }}
    end)

    assert {:ok, result} = RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")
    assert result.surface == "slack_bot"
    assert Enum.map(result.gates, & &1.gate_id) == RunChecks.slack_bot_gate_ids()
    assert Enum.all?(result.gates, &(&1.status == :ok))
    assert gate_by_id(result, "channels_joined").evidence["channels_joined"] == 3

    assert {:ok, persisted} = Observability.record_run_checks(result)
    assert persisted.surface == "slack_bot"
    assert persisted.subject_type == "project"
    assert persisted.subject_id == project.id
    assert persisted.status == "ok"
  end

  test "scopes gate fails and lists exact missing core scopes including groups:read",
       %{org: org, project: project} do
    partial_scopes =
      RunChecks.required_slack_bot_scopes() -- ["channels:join", "groups:read", "groups:history"]

    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_connects, [
      slack_connect(%{
        "oauth_bot_scopes" => %{"status" => "known", "scopes" => partial_scopes}
      })
    ])

    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:ok,
       %{
         "ok" => true,
         "token_live" => true,
         "bot_id" => "B012345",
         "workspace_id" => "T012345",
         "channels_joined" => 2,
         "channels_truncated" => false
       }}
    end)

    assert {:ok, result} = RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")
    scopes_gate = gate_by_id(result, "scopes")
    assert scopes_gate.status == :fail
    assert scopes_gate.reason_class == :missing_scopes

    assert scopes_gate.evidence["missing_scopes"] == [
             "channels:join",
             "groups:history",
             "groups:read"
           ]

    assert scopes_gate.next_action =~ "groups:read"
  end

  test "token_live gate fails on definite token_invalid and skips channels_joined",
       %{org: org, project: project} do
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_connects, [slack_connect()])

    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:error, :token_invalid}
    end)

    assert {:ok, result} = RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")
    assert gate_by_id(result, "credentials").status == :ok
    assert gate_by_id(result, "token_live").status == :fail
    assert gate_by_id(result, "token_live").reason_class == :token_invalid
    assert gate_by_id(result, "channels_joined").status == :skipped
    assert gate_by_id(result, "channels_joined").reason_class == :token_not_verified
  end

  test "token_live gate returns skipped on unavailable and preserves slack_api_error without reinstall prompt",
       %{org: org, project: project} do
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_connects, [slack_connect()])

    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:error, :unavailable}
    end)

    assert {:ok, result} = RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")
    token_gate = gate_by_id(result, "token_live")
    assert token_gate.status == :skipped
    assert token_gate.reason_class == :unavailable
    refute token_gate.next_action =~ "Reinstall"

    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:error, {:slack_api_error, "ekm_access_denied"}}
    end)

    assert {:ok, api_err_res} =
             RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")

    api_gate = gate_by_id(api_err_res, "token_live")
    assert api_gate.status == :fail
    assert api_gate.reason_class == :slack_api_error
    assert api_gate.evidence["failure"] == "ekm_access_denied"
    refute api_gate.next_action =~ "Reinstall"
  end

  test "channels_joined handles 0 channels, truncated empty page, and truncated positive count accurately",
       %{org: org, project: project} do
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_connects, [slack_connect()])

    # 1. Exact 0 channels -> needs_manual
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:ok,
       %{
         "ok" => true,
         "token_live" => true,
         "bot_id" => "B012345",
         "workspace_id" => "T012345",
         "channels_joined" => 0,
         "channels_truncated" => false
       }}
    end)

    assert {:ok, zero_res} =
             RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")

    zero_gate = gate_by_id(zero_res, "channels_joined")
    assert zero_gate.status == :needs_manual
    assert zero_gate.reason_class == :no_channels_joined
    assert zero_gate.evidence["channels_joined"] == 0
    assert zero_gate.next_action =~ "/invite"

    # 2. 0 channels but truncated -> skipped (never claims 0 channels)
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:ok,
       %{
         "ok" => true,
         "token_live" => true,
         "bot_id" => "B012345",
         "workspace_id" => "T012345",
         "channels_joined" => 0,
         "channels_truncated" => true
       }}
    end)

    assert {:ok, trunc_zero} =
             RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")

    tz_gate = gate_by_id(trunc_zero, "channels_joined")
    assert tz_gate.status == :skipped
    assert tz_gate.reason_class == :channels_list_truncated
    assert tz_gate.evidence["truncated"] in [true, "true"]

    # 3. Positive count with truncation -> "at least N"
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:ok,
       %{
         "ok" => true,
         "token_live" => true,
         "bot_id" => "B012345",
         "workspace_id" => "T012345",
         "channels_joined" => 200,
         "channels_truncated" => true
       }}
    end)

    assert {:ok, trunc_pos} =
             RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")

    tp_gate = gate_by_id(trunc_pos, "channels_joined")
    assert tp_gate.status == :ok
    assert tp_gate.next_action =~ "at least 200"
  end

  test "existing run_slack_calendar remains unaffected", %{org: org, project: project} do
    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_connects, [slack_connect()])

    assert {:ok, cal_result} =
             RunChecks.run_slack_calendar(org.id, project.id, connect_id: "con_slack_1")

    assert cal_result.surface == "slack_calendar"
    assert [%{gate_id: "bot.calendar"}] = cal_result.gates
  end

  test "required_slack_bot_scopes delegates to OnboardingStatus and scopes_unknown reports empty missing_scopes",
       %{org: org, project: project} do
    assert RunChecks.required_slack_bot_scopes() == OnboardingStatus.required_slack_bot_scopes()
    assert length(RunChecks.required_slack_bot_scopes()) == length(SalixIM.SlackScopes.bot())

    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_connects, [
      slack_connect(%{"oauth_bot_scopes" => %{"status" => "unknown"}})
    ])

    SystemsRuntime.put_env(:bridge_for_teams_core, :test_slack_bot_health_fn, fn _params ->
      {:ok,
       %{
         "ok" => true,
         "token_live" => true,
         "bot_id" => "B012345",
         "workspace_id" => "T012345",
         "channels_joined" => 1,
         "channels_truncated" => false
       }}
    end)

    assert {:ok, result} = RunChecks.run_slack_bot(org.id, project.id, connect_id: "con_slack_1")
    scopes_gate = gate_by_id(result, "scopes")
    assert scopes_gate.status == :fail
    assert scopes_gate.reason_class == :scopes_unknown
    assert scopes_gate.evidence["required_scopes"] == OnboardingStatus.required_slack_bot_scopes()
    assert scopes_gate.evidence["missing_scopes"] == []
  end
end
