defmodule Comma.Repo.Migrations.DropProactiveV2ShadowTables do
  @moduledoc """
  Retire the Proactive V2 shadow tables (`comma_proactive_v2_states` and
  `comma_proactive_v2_notes`) and `comma_recommendation_profiles.proactive_v2_revocation_generation`.
  No runtime reads or writes these tables or this column.

  Before a contract operation selects this step, the operator confirms that
  every running instance of the environment is on a release without readers or
  writers for these tables or column. `down` recreates the empty tables and
  default column.
  """
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("DROP TABLE IF EXISTS comma_proactive_v2_notes")
    execute("DROP TABLE IF EXISTS comma_proactive_v2_states")

    execute(
      "ALTER TABLE comma_recommendation_profiles DROP COLUMN IF EXISTS proactive_v2_revocation_generation"
    )
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    create table(:comma_proactive_v2_states, primary_key: false) do
      add(
        :profile_id,
        references(:comma_recommendation_profiles, type: :binary_id, on_delete: :delete_all),
        primary_key: true
      )

      add(:workspace_id, :text, null: false)
      add(:user_id, :text, null: false)
      add(:state_generation, :integer, null: false, default: 0)
      add(:cursor_at, :utc_datetime_usec)
      add(:cursor_item_id, :binary_id)
      add(:last_wake_at, :utc_datetime_usec)
      add(:last_dream_at, :utc_datetime_usec)
      add(:dirty_notes_count, :integer, null: false, default: 0)
      add(:daily_call_date, :text)
      add(:daily_calls, :integer, null: false, default: 0)
      add(:daily_decision_date, :text)
      add(:daily_decisions, :integer, null: false, default: 0)
      add(:wake_locked_until, :utc_datetime_usec)
      add(:dream_locked_until, :utc_datetime_usec)
      add(:sent_digests, :map, null: false, default: fragment("'[]'::jsonb"))
      add(:shadow_decisions, :map, null: false, default: fragment("'[]'::jsonb"))

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:comma_proactive_v2_states, [:user_id]))

    create(
      constraint(:comma_proactive_v2_states, :comma_proactive_v2_states_sent_digests_bytes,
        check:
          "jsonb_typeof(sent_digests) = 'array' AND octet_length(sent_digests::text) <= 65536"
      )
    )

    create(
      constraint(:comma_proactive_v2_states, :comma_proactive_v2_states_shadow_decisions_bytes,
        check:
          "jsonb_typeof(shadow_decisions) = 'array' AND octet_length(shadow_decisions::text) <= 131072"
      )
    )

    create(
      constraint(:comma_proactive_v2_states, :comma_proactive_v2_states_dirty_nonneg,
        check: "dirty_notes_count >= 0"
      )
    )

    create(
      constraint(:comma_proactive_v2_states, :comma_proactive_v2_states_daily_calls_nonneg,
        check: "daily_calls >= 0"
      )
    )

    create(
      constraint(:comma_proactive_v2_states, :comma_proactive_v2_states_daily_decisions_nonneg,
        check: "daily_decisions >= 0"
      )
    )

    create table(:comma_proactive_v2_notes, primary_key: false) do
      add(:id, :text, primary_key: true)

      add(
        :profile_id,
        references(:comma_recommendation_profiles, type: :binary_id, on_delete: :delete_all),
        null: false
      )

      add(:workspace_id, :text, null: false)
      add(:user_id, :text, null: false)
      add(:lane, :text, null: false)
      add(:kind, :text, null: false, default: "observation")
      add(:status, :text, null: false, default: "open")
      add(:text, :text, null: false)
      add(:speaker_tag, :text, null: false, default: "BY_OTHER")
      add(:trust, :text, null: false, default: "trusted")
      add(:visibility, :text, null: false, default: "public")
      add(:cite_ids, {:array, :text}, null: false, default: fragment("'{}'::text[]"))
      add(:source_ids, {:array, :text}, null: false, default: fragment("'{}'::text[]"))
      add(:toolkits, {:array, :text}, null: false, default: fragment("'{}'::text[]"))
      add(:anchor, :map, null: false, default: fragment("'{}'::jsonb"))
      add(:check_at, :date)
      add(:when_to_act, :text)
      add(:valid_at, :utc_datetime_usec, null: false)
      add(:invalid_at, :utc_datetime_usec)
      add(:invalid_reason, :text)
      add(:from_dream, :boolean, null: false, default: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      index(:comma_proactive_v2_notes, [:profile_id, :status, :updated_at],
        name: :comma_proactive_v2_notes_profile_status_updated_index
      )
    )

    create(
      index(:comma_proactive_v2_notes, [:profile_id, :lane, :status, :updated_at],
        name: :comma_proactive_v2_notes_profile_lane_status_index
      )
    )

    create(
      index(:comma_proactive_v2_notes, [:profile_id, :check_at],
        where: "status IN ('open', 'archived') AND check_at IS NOT NULL",
        name: :comma_proactive_v2_notes_profile_check_at_index
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_lane_check,
        check: "lane IN ('pref', 'hot')"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_status_check,
        check: "status IN ('open', 'archived', 'closed', 'invalidated', 'merged')"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_speaker_tag_check,
        check: "speaker_tag IN ('BY_OWNER', 'BY_OTHER', 'MIXED')"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_trust_check,
        check: "trust IN ('trusted', 'external_untrusted')"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_visibility_check,
        check: "visibility IN ('private', 'public')"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_text_bytes,
        check: "octet_length(text) <= 1024"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_anchor_bytes,
        check: "jsonb_typeof(anchor) = 'object' AND octet_length(anchor::text) <= 4096"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_when_to_act_bytes,
        check: "when_to_act IS NULL OR octet_length(when_to_act) <= 256"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_invalid_reason_bytes,
        check: "invalid_reason IS NULL OR octet_length(invalid_reason) <= 256"
      )
    )

    create(
      constraint(:comma_proactive_v2_notes, :comma_proactive_v2_notes_invalid_consistency,
        check:
          "(status = 'invalidated' AND invalid_at IS NOT NULL) OR (status <> 'invalidated' AND invalid_at IS NULL)"
      )
    )

    alter table(:comma_recommendation_profiles) do
      add(:proactive_v2_revocation_generation, :integer, null: false, default: 0)
    end
  end
end
