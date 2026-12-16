defmodule BillingCore.Repo.Migrations.CreateBillingHostedModelPolicies do
  use Ecto.Migration

  # Hosted model policies (`BillingCore.HostedModels`, docs/billing-models.md).
  # One small table read by primary key only: no secondary or GIN index.
  #
  # Seeds: the Comma Personal package gets the DeepSeek V4.1 Flash allowlist.
  # Team Workspace, CFT, and the free personal class start `unrestricted`, so
  # this release changes no current account. An admin moves
  # `class:team_workspace` to the allowlist after organization overrides exist.
  #
  # Every write takes its revision from one sequence, so a revision is never
  # reused, even after an organization override is removed and created again.
  def up do
    execute("CREATE SEQUENCE billing_hosted_model_policies_revision_seq AS bigint")

    execute("""
    CREATE TABLE billing_hosted_model_policies (
      key text PRIMARY KEY,
      policy jsonb NOT NULL CHECK (pg_column_size(policy) <= 16384),
      revision bigint NOT NULL
        DEFAULT nextval('billing_hosted_model_policies_revision_seq') CHECK (revision > 0),
      updated_at timestamptz NOT NULL,
      updated_by_command_id text
    )
    """)

    execute("""
    ALTER SEQUENCE billing_hosted_model_policies_revision_seq
      OWNED BY billing_hosted_model_policies.revision
    """)

    execute("""
    INSERT INTO billing_hosted_model_policies (key, policy, updated_at)
    VALUES
      ('package:comma_personal',
       '{"mode": "allowlist", "models": ["deepseek-flash", "deepseek-v4.1-flash-1214", "deepseek-v4-1-flash-1017", "deepseek-v4.1-flash"], "families": [], "default_model": "deepseek-flash"}'::jsonb,
       now()),
      ('class:team_workspace', '{"mode": "unrestricted"}'::jsonb, now()),
      ('class:cft', '{"mode": "unrestricted"}'::jsonb, now()),
      ('class:personal_free', '{"mode": "unrestricted"}'::jsonb, now())
    ON CONFLICT (key) DO NOTHING
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS billing_hosted_model_policies")
    execute("DROP SEQUENCE IF EXISTS billing_hosted_model_policies_revision_seq")
  end
end
