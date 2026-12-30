defmodule SalixStore.Repo.Migrations.RetirePersonalMeshServiceRoutesAndDeadAgentVMMTables do
  use Ecto.Migration

  # Leave personal_mesh_rate_buckets unfenced during rolling expand so any old Pod
  # serving GetSnapshot cannot fail on a rate-bucket UPSERT; it is verified empty
  # below and dropped in the follow-up contract migration.
  @retired_write_fenced_tables ~w(
    personal_meshes
    personal_mesh_members
    personal_mesh_tombstones
    personal_mesh_invites
    personal_mesh_operations
    personal_mesh_endpoints
    personal_mesh_registry_audit
    service_exports
    service_imports
    service_routes
    service_route_audit
    agent_vmm_trust_anchors
    agent_vmm_membership_credentials
    agent_vmm_route_capabilities
  )

  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    execute("""
    CREATE OR REPLACE FUNCTION reject_retired_agent_vmm_domain_write() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'table % is retired', TG_TABLE_NAME;
    END
    $$
    """)

    # 1. Fence INSERT/UPDATE first so no new rows can land while verifying zero active data.
    # DELETE remains permitted so rolling pods and tenant erasure stay intact until contract DROP.
    for table <- @retired_write_fenced_tables do
      execute("DROP TRIGGER IF EXISTS #{table}_retired_write ON #{table}")

      execute("""
      CREATE TRIGGER #{table}_retired_write
      BEFORE INSERT OR UPDATE ON #{table}
      FOR EACH ROW EXECUTE FUNCTION reject_retired_agent_vmm_domain_write()
      """)
    end

    # 2. Fail-closed zero-active-row guard before retiring ServiceRoutes / PersonalMesh.
    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM service_exports WHERE revoked_at IS NULL LIMIT 1) THEN
        RAISE EXCEPTION 'active service_exports rows exist; cannot retire ServiceRoutes';
      END IF;
      IF EXISTS (SELECT 1 FROM service_imports WHERE revoked_at IS NULL LIMIT 1) THEN
        RAISE EXCEPTION 'active service_imports rows exist; cannot retire ServiceRoutes';
      END IF;
      IF EXISTS (SELECT 1 FROM personal_meshes LIMIT 1) THEN
        RAISE EXCEPTION 'personal_meshes rows exist; cannot retire PersonalMesh';
      END IF;
      IF EXISTS (SELECT 1 FROM personal_mesh_members LIMIT 1) THEN
        RAISE EXCEPTION 'personal_mesh_members rows exist; cannot retire PersonalMesh';
      END IF;
      IF EXISTS (SELECT 1 FROM personal_mesh_rate_buckets LIMIT 1) THEN
        RAISE EXCEPTION 'personal_mesh_rate_buckets rows exist; cannot retire PersonalMesh';
      END IF;
    END
    $$
    """)

    # 3. Drop ServiceRoutes -> compute_workloads foreign keys LAST to minimize
    # ACCESS EXCLUSIVE lock duration on compute_workloads in PostgreSQL 17.
    execute(
      "ALTER TABLE service_exports DROP CONSTRAINT IF EXISTS service_exports_workload_id_fkey"
    )

    execute(
      "ALTER TABLE service_imports DROP CONSTRAINT IF EXISTS service_imports_destination_workload_id_fkey"
    )
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    for table <- @retired_write_fenced_tables do
      execute("DROP TRIGGER IF EXISTS #{table}_retired_write ON #{table}")
    end

    execute("DROP FUNCTION IF EXISTS reject_retired_agent_vmm_domain_write()")
  end
end
