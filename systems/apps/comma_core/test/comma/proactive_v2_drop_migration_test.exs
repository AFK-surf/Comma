defmodule Comma.ProactiveV2DropMigrationTest do
  use SystemsClock.Case, async: false
  alias Comma.Data.RecommendationProfile

  @version 20_261_221_120_000
  @migration_file Path.expand(
                    "../../priv/release_migrations/20261221120000_drop_proactive_v2_shadow_tables.exs",
                    __DIR__
                  )

  defmodule MigrationRepo do
    use Ecto.Repo, otp_app: :comma_core, adapter: Ecto.Adapters.Postgres
  end

  setup do
    schema = "proactive_v2_drop_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    base_config =
      Comma.Repo.config()
      |> Keyword.put(:pool, DBConnection.ConnectionPool)
      |> Keyword.put(:pool_size, 3)

    # Create the schema and copy the table definitions from public before the
    # pool opens connections locked strictly to `search_path: schema` (never
    # falling through to `public` on idempotent `DROP TABLE IF EXISTS` reruns).
    {:ok, creator} = MigrationRepo.start_link(Keyword.put(base_config, :pool_size, 1))
    MigrationRepo.query!("CREATE SCHEMA #{schema}")

    for table <-
          ~w(comma_recommendation_profiles comma_proactive_v2_states comma_proactive_v2_notes) do
      MigrationRepo.query!("CREATE TABLE #{schema}.#{table} (LIKE public.#{table} INCLUDING ALL)")
    end

    Supervisor.stop(creator)

    config = Keyword.put(base_config, :parameters, search_path: schema)
    repo = start_supervised!({MigrationRepo, config})

    on_exit(fn ->
      if SystemsRuntime.Proc.alive?(repo), do: Supervisor.stop(repo)
      {:ok, cleanup} = MigrationRepo.start_link(Keyword.put(base_config, :pool_size, 1))
      MigrationRepo.query!("DROP SCHEMA #{schema} CASCADE")
      Supervisor.stop(cleanup)
    end)

    Code.require_file(@migration_file)
    %{schema: schema}
  end

  test "drops retired Proactive V2 tables and column idempotently, preserves profiles, and restores cleanly on down",
       %{schema: schema} do
    now = SystemsClock.utc_now()

    profile =
      MigrationRepo.insert!(%RecommendationProfile{
        workspace_id: "wsp_proactive_v2_drop",
        user_id: "usr_proactive_v2_drop",
        sources: [%{"connectionId" => "conn_keep", "enabled" => true}],
        requested_generation: 2,
        published_generation: 1,
        proactive_reset_generation: 3,
        snapshot: %{"preserved" => "active profile"},
        agent_id: "agt_keep",
        session_id: "ses_keep",
        schedule_id: "sch_keep"
      })

    {:ok, profile_uuid} = Ecto.UUID.dump(profile.id)

    MigrationRepo.query!(
      """
      UPDATE comma_recommendation_profiles
      SET proactive_v2_revocation_generation = 7
      WHERE id = $1
      """,
      [profile_uuid]
    )

    MigrationRepo.query!(
      """
      INSERT INTO comma_proactive_v2_states
        (profile_id, workspace_id, user_id, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $4)
      """,
      [profile_uuid, profile.workspace_id, profile.user_id, now]
    )

    MigrationRepo.query!(
      """
      INSERT INTO comma_proactive_v2_notes
        (id, profile_id, workspace_id, user_id, lane, text, valid_at, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, 'hot', 'retired note', $5, $5, $5)
      """,
      ["note_retired_1", profile_uuid, profile.workspace_id, profile.user_id, now]
    )

    assert :ok =
             Ecto.Migrator.up(
               MigrationRepo,
               @version,
               Comma.Repo.Migrations.DropProactiveV2ShadowTables,
               prefix: schema,
               log: false
             )

    refute table_exists?(schema, "comma_proactive_v2_states")
    refute table_exists?(schema, "comma_proactive_v2_notes")

    refute column_exists?(
             schema,
             "comma_recommendation_profiles",
             "proactive_v2_revocation_generation"
           )

    assert MigrationRepo.get!(RecommendationProfile, profile.id) == profile

    # Re-running `up/0` without a ledger row exercises `IF EXISTS` idempotency.
    MigrationRepo.query!("DELETE FROM #{schema}.schema_migrations WHERE version = $1", [@version])

    assert :ok =
             Ecto.Migrator.up(
               MigrationRepo,
               @version,
               Comma.Repo.Migrations.DropProactiveV2ShadowTables,
               prefix: schema,
               log: false
             )

    refute table_exists?(schema, "comma_proactive_v2_states")
    refute table_exists?(schema, "comma_proactive_v2_notes")

    refute column_exists?(
             schema,
             "comma_recommendation_profiles",
             "proactive_v2_revocation_generation"
           )

    assert MigrationRepo.get!(RecommendationProfile, profile.id) == profile

    # `down/0` recreates both empty tables (with indexes and check constraints)
    # and restores `proactive_v2_revocation_generation` with default 0.
    assert :ok =
             Ecto.Migrator.down(
               MigrationRepo,
               @version,
               Comma.Repo.Migrations.DropProactiveV2ShadowTables,
               prefix: schema,
               log: false
             )

    assert table_exists?(schema, "comma_proactive_v2_states")
    assert table_exists?(schema, "comma_proactive_v2_notes")

    assert column_exists?(
             schema,
             "comma_recommendation_profiles",
             "proactive_v2_revocation_generation"
           )

    assert MigrationRepo.query!("SELECT COUNT(*) FROM comma_proactive_v2_states").rows == [[0]]
    assert MigrationRepo.query!("SELECT COUNT(*) FROM comma_proactive_v2_notes").rows == [[0]]

    assert MigrationRepo.query!(
             "SELECT proactive_v2_revocation_generation FROM comma_recommendation_profiles WHERE id = $1",
             [profile_uuid]
           ).rows == [[0]]

    assert MigrationRepo.get!(RecommendationProfile, profile.id) == profile

    assert MapSet.subset?(
             MapSet.new([
               "comma_proactive_v2_states_pkey",
               "comma_proactive_v2_states_user_id_index",
               "comma_proactive_v2_notes_pkey",
               "comma_proactive_v2_notes_profile_status_updated_index",
               "comma_proactive_v2_notes_profile_lane_status_index",
               "comma_proactive_v2_notes_profile_check_at_index"
             ]),
             schema_indexes(schema)
           )

    assert MapSet.subset?(
             MapSet.new([
               "comma_proactive_v2_states_sent_digests_bytes",
               "comma_proactive_v2_states_shadow_decisions_bytes",
               "comma_proactive_v2_states_dirty_nonneg",
               "comma_proactive_v2_states_daily_calls_nonneg",
               "comma_proactive_v2_states_daily_decisions_nonneg",
               "comma_proactive_v2_notes_lane_check",
               "comma_proactive_v2_notes_status_check",
               "comma_proactive_v2_notes_speaker_tag_check",
               "comma_proactive_v2_notes_trust_check",
               "comma_proactive_v2_notes_visibility_check",
               "comma_proactive_v2_notes_text_bytes",
               "comma_proactive_v2_notes_anchor_bytes",
               "comma_proactive_v2_notes_when_to_act_bytes",
               "comma_proactive_v2_notes_invalid_reason_bytes",
               "comma_proactive_v2_notes_invalid_consistency"
             ]),
             schema_check_constraints(schema)
           )

    # Re-applying `up/0` after `down/0` cleans everything back up cleanly.
    assert :ok =
             Ecto.Migrator.up(
               MigrationRepo,
               @version,
               Comma.Repo.Migrations.DropProactiveV2ShadowTables,
               prefix: schema,
               log: false
             )

    refute table_exists?(schema, "comma_proactive_v2_states")
    refute table_exists?(schema, "comma_proactive_v2_notes")

    refute column_exists?(
             schema,
             "comma_recommendation_profiles",
             "proactive_v2_revocation_generation"
           )

    assert MigrationRepo.get!(RecommendationProfile, profile.id) == profile

    # Verify the test database's public schema was never touched.
    assert table_exists?("public", "comma_proactive_v2_states")
    assert table_exists?("public", "comma_proactive_v2_notes")

    assert column_exists?(
             "public",
             "comma_recommendation_profiles",
             "proactive_v2_revocation_generation"
           )
  end

  defp table_exists?(schema, table) do
    %{rows: [[exists?]]} =
      MigrationRepo.query!(
        """
        SELECT EXISTS (
          SELECT 1
          FROM information_schema.tables
          WHERE table_schema = $1 AND table_name = $2
        )
        """,
        [schema, table]
      )

    exists?
  end

  defp column_exists?(schema, table, column) do
    %{rows: [[exists?]]} =
      MigrationRepo.query!(
        """
        SELECT EXISTS (
          SELECT 1
          FROM information_schema.columns
          WHERE table_schema = $1 AND table_name = $2 AND column_name = $3
        )
        """,
        [schema, table, column]
      )

    exists?
  end

  defp schema_indexes(schema) do
    %{rows: rows} =
      MigrationRepo.query!(
        """
        SELECT indexname
        FROM pg_indexes
        WHERE schemaname = $1
          AND tablename IN ('comma_proactive_v2_states', 'comma_proactive_v2_notes')
        """,
        [schema]
      )

    MapSet.new(rows, fn [name] -> name end)
  end

  defp schema_check_constraints(schema) do
    %{rows: rows} =
      MigrationRepo.query!(
        """
        SELECT c.conname
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = $1
          AND c.contype = 'c'
          AND t.relname IN ('comma_proactive_v2_states', 'comma_proactive_v2_notes')
        """,
        [schema]
      )

    MapSet.new(rows, fn [name] -> name end)
  end
end
