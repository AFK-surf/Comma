defmodule Comma.PersonalMeetingsTest.Salix do
  def resolve_workspace_scope(workspace), do: {:ok, workspace}

  def join_personal_meeting(workspace, user, params) do
    if pid = SystemsRuntime.get_env(:comma_core, :personal_meetings_test_pid) do
      send(pid, {:join_personal_meeting, workspace["default_group_id"], user["id"], params})
    end

    {:ok,
     %{
       "meeting_id" => "mtg-test-1",
       "status" => "joining",
       "provider" => "comma",
       "bot_name" => params["bot_name"],
       "meet_url" => params["meet_url"]
     }}
  end

  def leave_personal_meeting(workspace, meeting_id) do
    {:ok,
     %{
       "meeting_id" => meeting_id,
       "group_id" => workspace["default_group_id"],
       "status" => "leaving"
     }}
  end

  def list_personal_meetings(_workspace, opts) do
    {:ok, %{"meetings" => [], "limit" => opts[:limit], "status" => opts[:status]}}
  end
end

defmodule Comma.PersonalMeetingsTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.Comma"], epoch: ~U[2026-12-02 06:00:00Z]

  alias Comma.{Accounts, PersonalMeetings, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.Ids

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    prior_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    prior_pid = SystemsRuntime.get_env(:comma_core, :personal_meetings_test_pid)
    SystemsRuntime.put_env(:comma_core, :salix_client, __MODULE__.Salix)
    SystemsRuntime.put_env(:comma_core, :personal_meetings_test_pid, self())

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_core, :salix_client, prior_client)

      if prior_pid,
        do: SystemsRuntime.put_env(:comma_core, :personal_meetings_test_pid, prior_pid),
        else: SystemsRuntime.delete_env(:comma_core, :personal_meetings_test_pid)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "lin-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test",
        "name" => "Lin"
      })

    {:ok, user} = Accounts.update_user(user["id"], %{"locale" => "zh-CN"})

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "web", client_platform: "macos")

    personal = insert_workspace(user["id"], "standard")
    team = insert_workspace(user["id"], "team")
    guest = insert_workspace(user["id"], "guest")

    %{user: user, session: session, personal: personal, team: team, guest: guest}
  end

  test "returns defaults and updates personal meeting settings with optimistic revision locking",
       %{user: user, session: session, personal: personal} do
    group_id = personal.salix_group_id

    assert {:ok, initial} = PersonalMeetings.get_settings(user, session, group_id)
    assert initial["enabled"] == false
    assert initial["bot_name"] == nil
    assert initial["effective_bot_name"] == "Lin 的 Comma"
    assert initial["caption_language"] == "auto"
    assert initial["calendar_autojoin_mode"] == "off"
    assert initial["prefer_local_when_desktop_active"] == true
    assert initial["retain_audio"] == true
    assert initial["revision"] == 0

    assert {:ok, %{"enabled" => false}} = PersonalMeetings.lookup_for_group(group_id, user["id"])

    assert {:ok, saved} =
             PersonalMeetings.update_settings(user, session, group_id, %{
               "enabled" => true,
               "bot_name" => "  Lin\nBot  ",
               "caption_language" => "cmn-Hans-CN",
               "calendar_autojoin_mode" => "external_only",
               "prefer_local_when_desktop_active" => false,
               "retain_audio" => false,
               "revision" => 0
             })

    assert saved["enabled"] == true
    assert saved["bot_name"] == "Lin Bot"
    assert saved["effective_bot_name"] == "Lin Bot"
    assert saved["caption_language"] == "cmn-Hans-CN"
    assert saved["calendar_autojoin_mode"] == "external_only"
    assert saved["prefer_local_when_desktop_active"] == false
    assert saved["retain_audio"] == false
    assert saved["revision"] == 1

    assert {:ok, %{"enabled" => true, "bot_name" => "Lin Bot"}} =
             PersonalMeetings.lookup_for_group(group_id, user["id"])

    assert {:error, :conflict} =
             PersonalMeetings.update_settings(user, session, group_id, %{
               "bot_name" => "Stale",
               "revision" => 0
             })

    assert {:error, :invalid_personal_meeting_settings} =
             PersonalMeetings.update_settings(user, session, group_id, %{
               "calendar_autojoin_mode" => "bogus"
             })
  end

  test "rejects team and guest workspaces for settings and join",
       %{user: user, session: session, team: team, guest: guest} do
    assert {:error, :team_workspace_not_supported} =
             PersonalMeetings.get_settings(user, session, team.salix_group_id)

    assert {:error, :guest_workspace_not_supported} =
             PersonalMeetings.get_settings(user, session, guest.salix_group_id)

    assert {:error, :team_workspace_not_supported} =
             PersonalMeetings.join(user, session, team.salix_group_id, %{
               "meet_url" => "https://meet.google.com/abc-defg-hij"
             })

    assert {:error, :guest_workspace_not_supported} =
             PersonalMeetings.join(user, session, guest.salix_group_id, %{
               "meet_url" => "https://meet.google.com/abc-defg-hij"
             })
  end

  test "join rejects when disabled by default, then resolves saved settings after opt-in",
       %{user: user, session: session, personal: personal} do
    group_id = personal.salix_group_id

    assert {:error, :personal_meeting_bot_disabled} =
             PersonalMeetings.join(user, session, group_id, %{
               "meet_url" => "https://meet.google.com/abc-defg-hij",
               "title" => "Weekly Sync"
             })

    assert {:ok, _} =
             PersonalMeetings.update_settings(user, session, group_id, %{
               "enabled" => true,
               "bot_name" => "My Personal Bot",
               "retain_audio" => false
             })

    assert {:ok, %{"meeting_id" => "mtg-test-1", "bot_name" => "My Personal Bot"}} =
             PersonalMeetings.join(user, session, group_id, %{
               "meet_url" => "https://meet.google.com/abc-defg-hij",
               "title" => "Weekly Sync"
             })

    assert_received {:join_personal_meeting, ^group_id, _,
                     %{
                       "bot_name" => "My Personal Bot",
                       "retain_audio" => false,
                       "language" => "zh-CN"
                     }}
  end

  defp insert_workspace(user_id, kind) do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    ws =
      Repo.insert!(%Workspace{
        id: "wsp_pm_#{kind}_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user_id,
        kind: kind,
        org_id:
          if(kind == "team", do: "org_pm_#{SystemsRuntime.Proc.unique_integer([:positive])}"),
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "pm-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: if(kind == "guest", do: nil, else: Ids.new_agent_id(group)),
        billing_owner_id: "pm-test",
        name: "PM Workspace #{kind}",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: ws.id,
      user_id: user_id,
      role: "owner",
      status: "active"
    })

    ws
  end
end
