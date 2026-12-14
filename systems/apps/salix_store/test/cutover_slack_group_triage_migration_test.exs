defmodule SalixStore.CutoverSlackGroupTriageMigrationTest do
  use ExUnit.Case, async: false

  alias SalixStore.{CasRecord, Ids, Keys, Repo}

  Code.require_file(
    "../priv/repo/migrations/20261214050000_cutover_slack_group_triage.exs",
    __DIR__
  )

  alias SalixStore.Repo.Migrations.CutoverSlackGroupTriage

  @ulid "01ARZ3NDEKTSV4RRFFQ69G5FAV"

  setup do
    Repo.query!("DELETE FROM slack_group_triage_batches")
    Repo.query!("DELETE FROM slack_group_triage_chats")
    Repo.query!("DELETE FROM slack_group_triage_sources")
    Repo.query!("DELETE FROM slack_group_triage_tenants")
    Repo.query!("DELETE FROM slack_triage_channels")
    Repo.query!("DELETE FROM schedules WHERE id LIKE 'sch_cutover_%'")
    :ok
  end

  test "skips cleanly when slack_triage_channels is empty and still deletes triage_follow_up schedules" do
    insert_schedule("sch_cutover_followup", "triage_follow_up")
    insert_schedule("sch_cutover_agent", "agent")

    assert :ok ==
             CutoverSlackGroupTriage.run(
               repo: Repo,
               ensure_store: false,
               group_reader: fn _, _ -> flunk("must not read groups when table is empty") end,
               connect_reader: fn _, _, _ ->
                 flunk("must not read connects when table is empty")
               end
             )

    assert Repo.query!("SELECT count(*) FROM slack_group_triage_sources").rows == [[0]]
    assert Repo.query!("SELECT count(*) FROM slack_group_triage_chats").rows == [[0]]
    assert Repo.query!("SELECT count(*) FROM slack_group_triage_tenants").rows == [[0]]

    assert Repo.query!(
             "SELECT id, receiver FROM schedules WHERE id LIKE 'sch_cutover_%' ORDER BY id"
           ).rows == [["sch_cutover_agent", "agent"]]
  end

  test "migrates enabled and paused sources and chats, writes rollout fence, and is idempotent" do
    tenant = "tnt_cutover_1"
    group_a = "grp_cutover_a"
    group_b = "grp_cutover_b"
    group_deleted = "grp_cutover_deleted"

    insert_legacy_channel(tenant, group_a, "con_a", "C100", "general", true)
    insert_legacy_channel(tenant, group_a, "con_a", "C200", "alerts", false)
    insert_legacy_channel(tenant, group_b, "con_b", "C300", "ops", true)
    insert_legacy_channel(tenant, group_deleted, "con_del", "C999", "gone", true)

    groups = %{
      {group_a, tenant} => {:ok, %{"router_agent_id" => "agt_router_a"}},
      {group_b, tenant} => {:ok, %{"router_agent_id" => "agt_router_b"}}
    }

    connects = %{
      {group_a, "con_a", tenant} =>
        {:ok, %{"tenant_id" => tenant, "provider" => "slack", "triage_enabled" => true}},
      {group_b, "con_b", tenant} =>
        {:ok, %{"tenant_id" => tenant, "provider" => "slack", "triage_enabled" => false}}
    }

    opts = [
      repo: Repo,
      ensure_store: false,
      group_reader: fn g, t -> Map.get(groups, {g, t}, {:error, :not_found}) end,
      connect_reader: fn g, c, t -> Map.get(connects, {g, c, t}, {:error, :not_found}) end
    ]

    assert :ok == CutoverSlackGroupTriage.run(opts)

    sources =
      Repo.query!(
        "SELECT tenant_id, connect_id, group_id, router_agent_id, enabled FROM slack_group_triage_sources ORDER BY connect_id"
      ).rows

    assert sources == [
             [tenant, "con_a", group_a, "agt_router_a", true],
             [tenant, "con_b", group_b, "agt_router_b", false]
           ]

    chats =
      Repo.query!(
        "SELECT connect_id, chat_id, chat_name, enabled FROM slack_group_triage_chats ORDER BY connect_id, chat_id"
      ).rows

    assert chats == [
             ["con_a", "C100", "general", true],
             ["con_a", "C200", "alerts", false],
             ["con_b", "C300", "ops", true]
           ]

    tenants =
      Repo.query!("SELECT tenant_id FROM slack_group_triage_tenants ORDER BY tenant_id").rows

    assert tenants == [[tenant]]

    # Running a second time is completely idempotent and preserves existing rows.
    Repo.query!(
      "UPDATE slack_group_triage_sources SET enabled = false WHERE connect_id = 'con_a'"
    )

    assert :ok == CutoverSlackGroupTriage.run(opts)

    assert Repo.query!(
             "SELECT enabled FROM slack_group_triage_sources WHERE connect_id = 'con_a'"
           ).rows == [[false]]

    assert Repo.query!("SELECT count(*) FROM slack_group_triage_chats").rows == [[3]]
    assert Repo.query!("SELECT count(*) FROM slack_group_triage_tenants").rows == [[1]]
  end

  test "prioritizes triage_enabled=true connect over earlier-ID triage_enabled=false connect on channel conflict" do
    tenant = "tnt_cutover_conflict"
    group_a = "grp_conflict_a"
    group_b = "grp_conflict_b"

    # con_1 sorts before con_2, but con_1 has triage_enabled: false and con_2 has triage_enabled: true.
    insert_legacy_channel(tenant, group_a, "con_1", "CSHARED", "shared", true)
    insert_legacy_channel(tenant, group_b, "con_2", "CSHARED", "shared", true)

    opts = [
      repo: Repo,
      ensure_store: false,
      group_reader: fn
        ^group_a, ^tenant -> {:ok, %{"router_agent_id" => "agt_1"}}
        ^group_b, ^tenant -> {:ok, %{"router_agent_id" => "agt_2"}}
      end,
      connect_reader: fn
        ^group_a, "con_1", ^tenant ->
          {:ok, %{"tenant_id" => tenant, "provider" => "slack", "triage_enabled" => false}}

        ^group_b, "con_2", ^tenant ->
          {:ok, %{"tenant_id" => tenant, "provider" => "slack", "triage_enabled" => true}}
      end
    ]

    assert :ok == CutoverSlackGroupTriage.run(opts)

    assert Repo.query!(
             "SELECT connect_id, chat_id, enabled FROM slack_group_triage_chats ORDER BY connect_id"
           ).rows == [
             ["con_1", "CSHARED", false],
             ["con_2", "CSHARED", true]
           ]

    # Re-running keeps con_2 enabled and con_1 paused.
    assert :ok == CutoverSlackGroupTriage.run(opts)

    assert Repo.query!(
             "SELECT connect_id, chat_id, enabled FROM slack_group_triage_chats ORDER BY connect_id"
           ).rows == [
             ["con_1", "CSHARED", false],
             ["con_2", "CSHARED", true]
           ]
  end

  test "raises on transient group or connect read errors instead of silently skipping" do
    tenant = "tnt_cutover_err"
    group = "grp_cutover_err"
    insert_legacy_channel(tenant, group, "con_err", "C_ERR", "err", true)

    assert_raise RuntimeError, ~r/failed reading group/, fn ->
      CutoverSlackGroupTriage.run(
        repo: Repo,
        ensure_store: false,
        group_reader: fn ^group, ^tenant -> {:error, :unavailable} end,
        connect_reader: fn _, _, _ -> flunk("must not read connect after group error") end
      )
    end

    assert_raise RuntimeError, ~r/failed reading connect/, fn ->
      CutoverSlackGroupTriage.run(
        repo: Repo,
        ensure_store: false,
        group_reader: fn ^group, ^tenant -> {:ok, %{"router_agent_id" => "agt_err"}} end,
        connect_reader: fn ^group, "con_err", ^tenant -> {:error, :unavailable} end
      )
    end

    assert Repo.query!("SELECT count(*) FROM slack_group_triage_sources").rows == [[0]]
    assert Repo.query!("SELECT count(*) FROM slack_group_triage_tenants").rows == [[0]]
  end

  test "reads real CasRecord group and connect records without injected readers" do
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_agent_id = Ids.new_agent_id(group_id)
    connect_active = "con_cas_active"
    connect_disabled = "con_cas_disabled"

    {:ok, _} =
      CasRecord.create(Keys.ctl_group(group_id), %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "router_agent_id" => router_agent_id,
        "router_conversation_id" => "conv_router_1"
      })

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(group_id, connect_active), %{
        "connect_id" => connect_active,
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "provider" => "slack",
        "triage_enabled" => true
      })

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(group_id, connect_disabled), %{
        "connect_id" => connect_disabled,
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "provider" => "slack",
        "triage_enabled" => true,
        "disabled_at" => "2026-12-01T00:00:00Z"
      })

    insert_legacy_channel(tenant_id, group_id, connect_active, "C_CAS_1", "cas-live", true)
    insert_legacy_channel(tenant_id, group_id, connect_disabled, "C_CAS_2", "cas-off", true)

    assert :ok == CutoverSlackGroupTriage.run(repo: Repo, ensure_store: false)

    assert Repo.query!(
             "SELECT connect_id, router_agent_id, enabled FROM slack_group_triage_sources WHERE tenant_id = $1",
             [tenant_id]
           ).rows == [[connect_active, router_agent_id, true]]

    assert Repo.query!(
             "SELECT connect_id, chat_id, chat_name, enabled FROM slack_group_triage_chats WHERE tenant_id = $1",
             [tenant_id]
           ).rows == [[connect_active, "C_CAS_1", "cas-live", true]]

    assert Repo.query!(
             "SELECT tenant_id FROM slack_group_triage_tenants WHERE tenant_id = $1",
             [tenant_id]
           ).rows == [[tenant_id]]
  end

  defp insert_legacy_channel(tenant_id, group_id, connect_id, channel_id, channel_name, enabled) do
    Repo.query!(
      """
      INSERT INTO slack_triage_channels
        (tenant_id, group_id, connect_id, channel_id, installation_generation, workspace_id,
         channel_name, channel_generation, enabled, provisioned_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, 'T1', $6, $5, $7, NOW(), NOW())
      """,
      [tenant_id, group_id, connect_id, channel_id, @ulid, channel_name, enabled]
    )
  end

  defp insert_schedule(id, receiver) do
    Repo.query!(
      """
      INSERT INTO schedules (id, receiver, status, attrs, created_at, next_fire_at)
      VALUES ($1, $2, 'active', '{}'::jsonb, 1700000000, 1700000000)
      """,
      [id, receiver]
    )
  end
end
