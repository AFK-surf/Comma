defmodule SalixStore.Repo.Migrations.CutoverSlackGroupTriage do
  use Ecto.Migration

  @disable_ddl_transaction true
  @updated_by "migration:cutover_slack_group_triage"

  # One-time idempotent cutover of legacy Slack triage channel configurations
  # (`slack_triage_channels`) into the Slack group triage tables
  # (`slack_group_triage_sources`, `slack_group_triage_chats`), plus cleanup of
  # retired `triage_follow_up` schedules.
  #
  # Also records each migrated `tenant_id` in `slack_group_triage_tenants`
  # (`ON CONFLICT DO NOTHING`) as a rolling-deploy fence:
  # - Zero double-reply during rolling deploy holds when N-1 already includes
  #   PR #7114 (which reads `slack_group_triage_tenants`, e.g. Staging).
  # - Environments still on a release predating #7114 (such as `origin/prod` @
  #   `3e7326e01b`) must first roll a release containing #7114 before deploying
  #   this migration, or else accept a bounded rolling-deploy double-reply
  #   window.
  # - On rollback, fenced N-1 pods continue serving those tenants on GroupTriage.
  def up do
    :ok = run(repo: repo())
  end

  def down do
    :ok
  end

  @doc false
  def run(opts \\ []) do
    repo = Keyword.get(opts, :repo, SalixStore.Repo)

    # Always clean up retired legacy `triage_follow_up` schedules so
    # `SalixCluster.Schedules` never logs `:unknown_schedule_receiver`.
    repo.query!("DELETE FROM schedules WHERE receiver = 'triage_follow_up'", [])

    case repo.query!(
           """
           SELECT DISTINCT tenant_id, group_id, connect_id
           FROM slack_triage_channels
           ORDER BY tenant_id, group_id, connect_id
           """,
           []
         ) do
      %{rows: []} ->
        :ok

      %{rows: connects} ->
        if Keyword.get(opts, :ensure_store, true) do
          {:ok, _} = Application.ensure_all_started(:salix_store)
        end

        resolved =
          connects
          |> Enum.reduce([], fn [tenant_id, group_id, connect_id], acc ->
            case resolve_connect(tenant_id, group_id, connect_id, opts) do
              {:ok, entry} -> [entry | acc]
              :skipped -> acc
            end
          end)
          |> Enum.sort_by(fn entry ->
            {if(entry.triage_enabled, do: 0, else: 1), entry.tenant_id, entry.group_id,
             entry.connect_id}
          end)

        migrated_tenants =
          Enum.reduce(resolved, MapSet.new(), fn entry, acc ->
            migrate_resolved_connect(repo, entry)
            MapSet.put(acc, entry.tenant_id)
          end)

        Enum.each(migrated_tenants, fn tenant_id ->
          repo.query!(
            """
            INSERT INTO slack_group_triage_tenants (tenant_id, updated_by, inserted_at, updated_at)
            VALUES ($1, $2, NOW(), NOW())
            ON CONFLICT DO NOTHING
            """,
            [tenant_id, @updated_by]
          )
        end)

        :ok
    end
  end

  defp resolve_connect(tenant_id, group_id, connect_id, opts) do
    group_reader = Keyword.get(opts, :group_reader, &fetch_group/2)
    connect_reader = Keyword.get(opts, :connect_reader, &fetch_active_slack_connect/3)

    case group_reader.(group_id, tenant_id) do
      {:ok, %{"router_agent_id" => router_agent_id}}
      when is_binary(router_agent_id) and router_agent_id != "" ->
        case connect_reader.(group_id, connect_id, tenant_id) do
          {:ok, %{"tenant_id" => ^tenant_id} = connect} ->
            {:ok,
             %{
               tenant_id: tenant_id,
               group_id: group_id,
               connect_id: connect_id,
               router_agent_id: router_agent_id,
               triage_enabled: connect["triage_enabled"] == true
             }}

          {:ok, _mismatched_connect} ->
            :skipped

          {:error, :not_found} ->
            :skipped

          {:error, reason} ->
            raise "cutover_slack_group_triage failed reading connect #{connect_id} for group #{group_id}: #{inspect(reason)}"
        end

      {:ok, _group_without_router} ->
        :skipped

      {:error, :not_found} ->
        :skipped

      {:error, reason} ->
        raise "cutover_slack_group_triage failed reading group #{group_id} for tenant #{tenant_id}: #{inspect(reason)}"
    end
  end

  defp migrate_resolved_connect(repo, %{
         tenant_id: tenant_id,
         group_id: group_id,
         connect_id: connect_id,
         router_agent_id: router_agent_id,
         triage_enabled: triage_enabled
       }) do
    %{rows: channels} =
      repo.query!(
        """
        SELECT channel_id, channel_name, enabled
        FROM slack_triage_channels
        WHERE tenant_id = $1 AND group_id = $2 AND connect_id = $3
        ORDER BY enabled DESC, updated_at DESC, channel_id ASC
        """,
        [tenant_id, group_id, connect_id]
      )

    repo.query!(
      """
      INSERT INTO slack_group_triage_sources
        (tenant_id, provider, connect_id, group_id, router_agent_id, enabled, updated_by,
         inserted_at, updated_at)
      VALUES ($1, 'slack', $2, $3, $4, $5, $6, NOW(), NOW())
      ON CONFLICT DO NOTHING
      """,
      [
        tenant_id,
        connect_id,
        group_id,
        router_agent_id,
        triage_enabled,
        @updated_by
      ]
    )

    Enum.each(channels, fn [channel_id, channel_name, enabled] ->
      insert_chat(
        repo,
        tenant_id,
        connect_id,
        group_id,
        channel_id,
        channel_name,
        enabled == true
      )
    end)
  end

  defp insert_chat(repo, tenant_id, connect_id, group_id, channel_id, channel_name, true) do
    case repo.query!(
           """
           INSERT INTO slack_group_triage_chats
             (tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
              inserted_at, updated_at)
           VALUES ($1, 'slack', $2, $3, $4, $5, true, NOW(), NOW())
           ON CONFLICT DO NOTHING
           """,
           [tenant_id, connect_id, channel_id, group_id, channel_name || ""]
         ) do
      %{num_rows: 1} ->
        :ok

      %{num_rows: 0} ->
        # Either this (tenant_id, 'slack', connect_id, chat_id) row already exists
        # (idempotent rerun: PK conflict ignores this fallback too), or another
        # connect already holds `slack_group_triage_chats_active_owner_idx` for
        # this channel (fallback stores it paused so migration never fails).
        repo.query!(
          """
          INSERT INTO slack_group_triage_chats
            (tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
             inserted_at, updated_at)
          VALUES ($1, 'slack', $2, $3, $4, $5, false, NOW(), NOW())
          ON CONFLICT DO NOTHING
          """,
          [tenant_id, connect_id, channel_id, group_id, channel_name || ""]
        )

        :ok
    end
  end

  defp insert_chat(repo, tenant_id, connect_id, group_id, channel_id, channel_name, false) do
    repo.query!(
      """
      INSERT INTO slack_group_triage_chats
        (tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
         inserted_at, updated_at)
      VALUES ($1, 'slack', $2, $3, $4, $5, false, NOW(), NOW())
      ON CONFLICT DO NOTHING
      """,
      [tenant_id, connect_id, channel_id, group_id, channel_name || ""]
    )

    :ok
  end

  defp fetch_group(group_id, tenant_id) do
    if SalixStore.Ids.valid_group_id?(group_id) do
      case SalixStore.CasRecord.get(SalixStore.Keys.ctl_group(group_id)) do
        {:ok, %{"group_id" => ^group_id, "tenant_id" => owner_tenant_id} = group} ->
          if SalixStore.Ids.valid_group_id_for_tenant?(group_id, owner_tenant_id) and
               is_binary(group["router_conversation_id"]) and
               String.trim(group["router_conversation_id"]) != "" and
               owner_tenant_id == String.trim(tenant_id) do
            {:ok, group}
          else
            {:error, :not_found}
          end

        {:ok, _other_group} ->
          {:error, :not_found}

        {:error, :not_found} ->
          {:error, :not_found}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :not_found}
    end
  end

  defp fetch_active_slack_connect(group_id, connect_id, tenant_id) do
    case SalixStore.CasRecord.get(
           SalixStore.Keys.ctl_im_connect(group_id, String.trim(connect_id))
         ) do
      {:ok, %{"provider" => "slack", "tenant_id" => ^tenant_id} = rec} ->
        if is_nil(rec["deleted_at"]) and is_nil(rec["disabled_at"]) and rec["owner_only"] != true do
          {:ok, rec}
        else
          {:error, :not_found}
        end

      {:ok, _other_connect} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
