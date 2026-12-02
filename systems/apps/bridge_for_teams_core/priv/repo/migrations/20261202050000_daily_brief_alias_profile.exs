defmodule BridgeForTeams.Repo.Migrations.DailyBriefAliasProfile do
  use Ecto.Migration

  # A member's role, duties, and exclusions are stored as daily_brief_aliases
  # rows so personal daily briefs and Jev recall can scope work by ownership.
  def up do
    drop constraint(:daily_brief_aliases, :daily_brief_aliases_term)

    create constraint(:daily_brief_aliases, :daily_brief_aliases_term,
             check:
               "btrim(term) <> '' AND length(term) <= 128 AND " <>
                 "kind IN ('name', 'handle', 'project', 'channel', 'channel_bots', 'channel_off', 'github', 'role', 'duty', 'exclusion')"
           )
  end

  def down do
    execute "DELETE FROM daily_brief_aliases WHERE kind IN ('role', 'duty', 'exclusion')"
    drop constraint(:daily_brief_aliases, :daily_brief_aliases_term)

    create constraint(:daily_brief_aliases, :daily_brief_aliases_term,
             check:
               "btrim(term) <> '' AND length(term) <= 128 AND " <>
                 "kind IN ('name', 'handle', 'project', 'channel', 'channel_bots', 'channel_off', 'github')"
           )
  end
end
