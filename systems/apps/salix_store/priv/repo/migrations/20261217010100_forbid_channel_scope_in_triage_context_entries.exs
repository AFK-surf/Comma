defmodule SalixStore.Repo.Migrations.ForbidChannelScopeInTriageContextEntries do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true
  @c "triage_context_entries_no_channel_scope"
  @expected_def "CHECK (((COALESCE((payload ->> 'knowledge_scope'::text), ''::text) <> 'channel'::text) IS TRUE))"

  def up do
    case state() do
      [[true, d]] ->
        assert_def!(d, true)

      [[false, d]] ->
        assert_def!(d, false)
        ddl!("ALTER TABLE triage_context_entries VALIDATE CONSTRAINT #{@c}")

      [] ->
        ddl!(
          "ALTER TABLE triage_context_entries ADD CONSTRAINT #{@c} CHECK ((COALESCE(payload->>'knowledge_scope', '') <> 'channel') IS TRUE) NOT VALID"
        )

        ddl!("ALTER TABLE triage_context_entries VALIDATE CONSTRAINT #{@c}")
    end

    case state() do
      [[true, d]] -> assert_def!(d, true)
      other -> raise "#{@c} invalid: #{inspect(other)}"
    end
  end

  def down, do: ddl!("ALTER TABLE triage_context_entries DROP CONSTRAINT IF EXISTS #{@c}")
  defp ddl!(s), do: repo().query!("DO $$ BEGIN SET LOCAL lock_timeout = '5s'; #{s}; END $$", [])

  defp state do
    repo().query!(
      "SELECT convalidated, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'triage_context_entries'::regclass AND conname = $1",
      [@c]
    ).rows
  end

  defp assert_def!(d, validated?) do
    expected = if validated?, do: @expected_def, else: "#{@expected_def} NOT VALID"
    normalized = d |> String.replace(~r/\s+/, " ") |> String.trim()
    unless normalized == expected, do: raise("#{@c} incompatible: #{d}")
  end
end
