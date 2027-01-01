defmodule Comma.Synchronicity do
  @moduledoc """
  Provisioning of Comma Workspaces into the Synchronicity control plane.

  Each Comma Workspace maps to one Synchronicity org + one default network. The
  Workspace's owner authenticates over Comma OIDC (their identity anchors to a
  single shared hub provider), so a later dashboard sign-in lands on the
  pre-created account inside the Workspace's org.

  `Comma.Workers.SynchronicityProvision` runs after Workspace readiness, on
  its own queue. Synchronicity failure affects only Drive operations. The
  worker calls `provision_workspace/1` to store `sync_org_id`/`sync_network_id`, and
  then `ensure_agent_key/1`, which mints the member org key the Salix agent
  reaches the Workspace's Drive with and stores it as the Workspace group's
  Salix Drive binding (`Salix.Control.DriveBindings`, through
  `Comma.Salix.Client`). Salix owns the binding from then on: its dashboard
  shows it beside bindings operators entered by hand, and its agent mount
  (`SalixAgent.DriveMount`) is what reads it. Comma reads the row as stored
  (`drive_binding/1`), not the enabled handle the mount uses, so a row an
  operator disabled or took over is a row that exists and is left alone.
  """

  import Ecto.Query

  require Logger

  alias Comma.Accounts
  alias Comma.Data.Workspace
  alias Comma.Repo
  alias Comma.Salix.Client, as: Salix
  alias Comma.Synchronicity.Singleflight

  @max_provision_limit 1_000
  # Cooldown for automatic self-heal enqueues from read paths (`status/1` and
  # hosted Drive browse), so a permanently failing Workspace cannot trigger a
  # retry storm while still allowing explicit operator `enqueue/1` retries.
  @auto_enqueue_cooldown_seconds 600

  # The name the minted key carries in the org's key list, beside keys people
  # minted in the dashboard.
  @agent_key_name "comma-agent"

  # The space the Comma desktop app publishes as the install's Drive
  # (`clients/apps/electron/src/main/modules/electron-main.module.ts`,
  # `defaultSpace.id`), and the one network a Workspace org holds.
  @default_space "comma-drive"
  @default_network "default"
  # The binding source Comma writes; an operator's row says `manual`.
  @binding_source "comma"
  @singleflight_budget_ms 25_000
  @http_budget_ms 24_000

  @doc "Queue Drive setup for an active standard Workspace, including retries after repair."
  def enqueue(workspace_id) when is_binary(workspace_id) do
    case Repo.get(Workspace, workspace_id) do
      %Workspace{status: "active", kind: "standard"} ->
        if configured?() do
          Oban.insert(
            Comma.Oban,
            Comma.Workers.SynchronicityProvision.new(%{"workspace_id" => workspace_id})
          )
        else
          {:ok, :skipped}
        end

      %Workspace{} ->
        {:ok, :skipped}

      nil ->
        {:error, :workspace_not_found}
    end
  end

  @spec provision_workspace(Workspace.t()) ::
          Comma.Synchronicity.Client.ok()
          | Comma.Synchronicity.Client.error()
          | {:error, :owner_not_found}
          | {:error, :workspace_not_found}
  def provision_workspace(%Workspace{} = workspace) do
    deadline_ms = effective_deadline_ms(@singleflight_budget_ms)

    Singleflight.run(
      {:provision_workspace, workspace.id},
      fn ->
        case owner(workspace.owner_user_id) do
          {:ok, owner} ->
            measured(:synchronicity_provision, fn ->
              with {:ok, current_ws} <- fetch_workspace(workspace.id),
                   {:ok, %{sync_org_id: org_id, sync_network_id: network_id} = result} <-
                     run_client_within_budget(deadline_ms, fn ->
                       client().provision_workspace(
                         current_ws.id,
                         current_ws.name || "Workspace",
                         owner
                       )
                     end),
                   :ok <-
                     verify_workspace_snapshot(
                       current_ws.id,
                       current_ws.sync_org_id,
                       current_ws.sync_network_id
                     ),
                   :ok <- maybe_invalidate_stale_binding(current_ws, result),
                   :ok <-
                     persist_sync_ids(
                       current_ws.id,
                       current_ws.sync_org_id,
                       current_ws.sync_network_id,
                       org_id,
                       network_id
                     ) do
                {:ok, result}
              end
            end)

          {:error, :not_found} ->
            {:error, :owner_not_found}
        end
      end,
      deadline_ms: deadline_ms
    )
  end

  @doc """
  Guarantees the Workspace's group holds a Drive binding Comma minted: a
  member org key for the Workspace's Synchronicity org, minted through the
  provisioning secret and stored as the group's `Salix.Control.DriveBindings`
  row with `source: "comma"`. Idempotent: a complete Comma-minted binding is
  left alone, and so is any row an operator owns (`source: "manual"`) or
  disabled (`enabled: false`). A group with no row or an incomplete enabled
  `"comma"` row is repaired or minted without overwriting operator-owned or
  disabled rows.

  Minting is not itself idempotent on the control plane, so a key that
  cannot be stored is revoked again rather than left as an orphan. A
  Comma-minted binding may also carry `retired_key_ids`, keys of earlier
  rotations whose revocation the control plane has not confirmed; this call
  retries those and answers `{:error, {:retryable, {:revoke_pending, ...}}}`
  while any remains, so the Drive job keeps retrying.
  """
  @spec ensure_agent_key(Workspace.t(), map() | nil) ::
          {:ok, :present | :minted | :manual}
          | Comma.Synchronicity.Client.key_error()
          | {:error, :owner_not_found}
          | {:error, :workspace_not_found}
          | {:error, :not_configured}
          | {:error, {:retryable, {:revoke_pending, %{key_ids: [String.t()], reason: term()}}}}
          | {:error, term()}
  def ensure_agent_key(%Workspace{id: workspace_id}, provisioned \\ nil) do
    with true <- configured?() || {:error, :not_configured},
         {:ok, workspace} <- fetch_workspace(workspace_id),
         :ok <- verify_workspace_matches_provisioned(workspace, provisioned) do
      provisioned_org_id = is_map(provisioned) && present_or_nil(provisioned[:sync_org_id])
      require_org_id_match? = is_binary(provisioned_org_id)
      target_org_id = provisioned_org_id || present_or_nil(workspace.sync_org_id)
      target_org_slug = is_map(provisioned) && present_or_nil(provisioned[:sync_org_slug])

      case Salix.drive_binding(workspace_scope(workspace)) do
        {:ok, %{"source" => @binding_source, "enabled" => false} = binding} ->
          settle_retired_keys(workspace, retired_key_ids(binding), :present)

        {:ok, %{"source" => @binding_source} = binding} ->
          cond do
            binding_org_mismatch?(
              binding,
              target_org_id,
              target_org_slug,
              require_org_id_match?
            ) ->
              mint_agent_key(workspace, binding, target_org_id)

            incomplete_comma_binding?(binding) ->
              repair_comma_binding(workspace, binding, target_org_id)

            true ->
              settle_retired_keys(workspace, retired_key_ids(binding), :present)
          end

        {:ok, _operator_owned} ->
          {:ok, :manual}

        {:error, :not_found} ->
          mint_agent_key(workspace, nil, target_org_id)

        {:error, reason} ->
          {:error, {:retryable, {:drive_binding, reason}}}
      end
    end
  end

  defp verify_workspace_matches_provisioned(%Workspace{} = workspace, provisioned)
       when is_map(provisioned) do
    expected_org_id = present_or_nil(provisioned[:sync_org_id])
    expected_network_id = present_or_nil(provisioned[:sync_network_id])

    org_mismatch? =
      is_binary(expected_org_id) and present_or_nil(workspace.sync_org_id) != expected_org_id

    network_mismatch? =
      is_binary(expected_network_id) and
        present_or_nil(workspace.sync_network_id) != expected_network_id

    if org_mismatch? or network_mismatch?,
      do: {:error, {:retryable, :concurrent_workspace_update}},
      else: :ok
  end

  defp verify_workspace_matches_provisioned(_workspace, _provisioned), do: :ok

  @doc """
  Replaces the Workspace's Comma-minted agent key with a fresh one and revokes
  the old one. An operator action, for a key believed leaked:
  `bin/comma rpc 'Comma.Synchronicity.rotate_agent_key("wsp_...")'`. A binding
  an operator owns is not touched.

  `{:ok, :minted}` means both halves happened: the new key is stored and
  the old one is revoked. When the control plane does not confirm the
  revocation, the new key is still stored (the agent is already on it) and
  the old key's id is kept in the binding's `retired_key_ids`; the answer is
  `{:error, {:retryable, {:revoke_pending, %{key_ids: [...], reason: ...}}}}`
  and the old key must be treated as still valid. Run this again, or enqueue
  Drive setup, to retry the revocation; or revoke the listed
  key in the Synchronicity dashboard.
  """
  @spec rotate_agent_key(String.t()) ::
          {:ok, :minted | :manual}
          | Comma.Synchronicity.Client.key_error()
          | {:error, :owner_not_found}
          | {:error, :workspace_not_found}
          | {:error, :not_configured}
          | {:error, {:retryable, {:revoke_pending, %{key_ids: [String.t()], reason: term()}}}}
          | {:error, term()}
  def rotate_agent_key(workspace_id) when is_binary(workspace_id) do
    with true <- configured?() || {:error, :not_configured},
         {:ok, workspace} <- fetch_workspace(workspace_id) do
      case Salix.drive_binding(workspace_scope(workspace)) do
        {:ok, %{"source" => @binding_source} = binding} ->
          mint_agent_key(workspace, binding, present_or_nil(workspace.sync_org_id))

        {:ok, _operator_owned} ->
          {:ok, :manual}

        {:error, :not_found} ->
          mint_agent_key(workspace, nil, present_or_nil(workspace.sync_org_id))

        {:error, reason} ->
          {:error, {:retryable, {:drive_binding, reason}}}
      end
    end
  end

  @doc """
  Queues Drive provisioning for an active standard Workspace when automatic
  self-heal detects missing Synchronicity ids, a missing Salix Drive binding,
  or an incomplete enabled `"comma"` binding.

  Deduplicates against in-flight jobs and cools down for 10 minutes after a
  recent cancelled or discarded attempt so read paths cannot cause a retry
  storm, while excluding `:completed` jobs so a Workspace whose binding later
  disappears can self-heal immediately. Explicit operator repair still uses
  `enqueue/1`, which retries immediately after a cancelled or discarded job.
  """
  @spec ensure_enqueued(Workspace.t()) :: {:ok, Oban.Job.t() | :skipped} | {:error, term()}
  def ensure_enqueued(%Workspace{id: workspace_id, status: "active", kind: "standard"}) do
    if configured?() do
      Oban.insert(
        Comma.Oban,
        Comma.Workers.SynchronicityProvision.new(
          %{"workspace_id" => workspace_id},
          unique: [
            period: @auto_enqueue_cooldown_seconds,
            fields: [:worker, :args],
            states: [
              :suspended,
              :available,
              :scheduled,
              :executing,
              :retryable,
              :cancelled,
              :discarded
            ],
            timestamp: :scheduled_at
          ]
        )
      )
    else
      {:ok, :skipped}
    end
  end

  def ensure_enqueued(_workspace), do: {:ok, :skipped}

  @doc """
  Triggers a fresh background reprovisioning check after an explicit
  control-plane mismatch (`:not_provisioned` on `enroll_device` or `:auth` on a
  Comma-managed Drive key). Invalidates any in-flight `provision_workspace`
  Singleflight entry and, when a main job is already `:executing`, queues at
  most one bounded `"recheck" => true` follow-up job so the workspace receives
  a fresh post-failure verification without read-path enqueue storms.
  """
  @spec request_reprovision(Workspace.t()) :: {:ok, Oban.Job.t() | :skipped} | {:error, term()}
  def request_reprovision(%Workspace{id: workspace_id, status: "active", kind: "standard"} = ws) do
    if configured?() do
      Singleflight.invalidate({:provision_workspace, workspace_id})

      case ensure_enqueued(ws) do
        {:ok, %Oban.Job{conflict?: true, state: "executing"}} ->
          Oban.insert(
            Comma.Oban,
            Comma.Workers.SynchronicityProvision.new(
              %{"workspace_id" => workspace_id, "recheck" => true},
              unique: [
                period: :infinity,
                fields: [:worker, :args],
                states: [:suspended, :available, :scheduled, :executing, :retryable]
              ]
            )
          )

        other ->
          other
      end
    else
      {:ok, :skipped}
    end
  end

  def request_reprovision(_workspace), do: {:ok, :skipped}

  @doc """
  Best-effort self-heal when a Drive read receives `{:error, :auth}` (`401`) on
  a group's binding: atomically invalidates an enabled Comma-managed key under
  a row-locked `if_api_key` CAS against `failed_api_key` and enqueues a fresh
  reprovisioning check. Late `401`s carrying an older key after background
  rotation has already installed a new key are ignored, and operator-owned
  (`"manual"`) or disabled bindings are never touched.
  """
  @spec handle_drive_auth_failure_for_group(String.t() | nil, String.t() | nil) ::
          {:ok, Oban.Job.t() | :skipped} | {:error, term()}
  def handle_drive_auth_failure_for_group(group_id, failed_api_key)
      when is_binary(group_id) and group_id != "" and is_binary(failed_api_key) do
    if configured?() and present_string?(failed_api_key) do
      case Repo.one(
             from(w in Workspace,
               where:
                 w.salix_group_id == ^group_id and w.kind == "standard" and w.status == "active",
               limit: 1
             )
           ) do
        %Workspace{} = workspace ->
          patch = %{
            "invalidate_comma_key" => true,
            "if_api_key" => failed_api_key,
            "api_key" => "",
            "api_key_id" => "",
            "source" => @binding_source,
            "if_comma_enabled" => true
          }

          case Salix.put_drive_binding(workspace_scope(workspace), patch) do
            {:ok, _stored} ->
              request_reprovision(workspace)

            {:error, :stale_api_key} ->
              handle_stale_auth_failure(workspace)

            {:error, :operator_owned} ->
              {:ok, :skipped}

            _ ->
              {:ok, :skipped}
          end

        nil ->
          {:ok, :skipped}
      end
    else
      {:ok, :skipped}
    end
  end

  def handle_drive_auth_failure_for_group(_group_id, _failed_api_key), do: {:ok, :skipped}

  defp handle_stale_auth_failure(%Workspace{} = workspace) do
    case Salix.drive_binding(workspace_scope(workspace)) do
      {:ok, %{"source" => @binding_source, "enabled" => enabled} = current}
      when enabled != false ->
        if present_string?(current["api_key"]) do
          # Background self-heal already rotated to a fresh key; leave it intact.
          {:ok, :skipped}
        else
          # Another request already invalidated the dead key; ensure a job exists without
          # disturbing an executing job with a redundant recheck.
          ensure_enqueued(workspace)
        end

      {:error, :not_found} ->
        ensure_enqueued(workspace)

      _ ->
        {:ok, :skipped}
    end
  end

  @doc """
  Verifies that an enabled Comma-managed Drive binding's `sync_org_id` still
  matches the active standard Workspace owning `group_id`. When both sides carry
  non-blank org ids and they disagree, queues background reprovisioning and
  returns `{:error, :not_configured}` so mounts never read from a stale org.
  Blank `binding_sync_org_id` returns `:ok` for rolling-upgrade compatibility.
  """
  @spec validate_group_binding_org(String.t() | nil, String.t() | nil) ::
          :ok | {:error, :not_configured | :unavailable}
  def validate_group_binding_org(group_id, binding_sync_org_id)
      when is_binary(group_id) and group_id != "" and is_binary(binding_sync_org_id) do
    if configured?() and present_string?(binding_sync_org_id) do
      try do
        case Repo.one(
               from(w in Workspace,
                 where:
                   w.salix_group_id == ^group_id and w.kind == "standard" and w.status == "active",
                 limit: 1
               )
             ) do
          %Workspace{sync_org_id: ws_org_id} = ws when is_binary(ws_org_id) ->
            if present_string?(ws_org_id) and
                 String.trim(ws_org_id) != String.trim(binding_sync_org_id) do
              try do
                _ = ensure_enqueued(ws)
              rescue
                _ -> :ok
              catch
                _, _ -> :ok
              end

              {:error, :not_configured}
            else
              :ok
            end

          _ ->
            :ok
        end
      rescue
        _ -> {:error, :unavailable}
      end
    else
      :ok
    end
  end

  def validate_group_binding_org(_group_id, _binding_sync_org_id), do: :ok

  @doc """
  Queues Drive provisioning for the active standard Workspace that owns
  `group_id` when its Synchronicity ids or Salix Drive binding row are missing.
  Respects existing operator-owned or disabled bindings.
  """
  @spec ensure_enqueued_for_group(String.t() | nil) ::
          {:ok, Oban.Job.t() | :skipped} | {:error, term()}
  def ensure_enqueued_for_group(group_id) when is_binary(group_id) and group_id != "" do
    if configured?() do
      case Repo.one(
             from(w in Workspace,
               where:
                 w.salix_group_id == ^group_id and w.kind == "standard" and w.status == "active",
               limit: 1
             )
           ) do
        %Workspace{} = workspace ->
          case Salix.drive_binding(workspace_scope(workspace)) do
            {:ok, binding} ->
              if incomplete_comma_binding?(binding) or
                   stale_comma_binding_org?(binding, workspace),
                 do: ensure_enqueued(workspace),
                 else: {:ok, :skipped}

            {:error, :not_found} ->
              ensure_enqueued(workspace)

            {:error, _reason} ->
              if is_nil(workspace.sync_org_id) or is_nil(workspace.sync_network_id),
                do: ensure_enqueued(workspace),
                else: {:ok, :skipped}
          end

        nil ->
          {:ok, :skipped}
      end
    else
      {:ok, :skipped}
    end
  end

  def ensure_enqueued_for_group(_group_id), do: {:ok, :skipped}

  @doc "Provision one Workspace by its Comma-owned id, including its Salix Drive binding."
  @spec provision_workspace_by_id(String.t()) ::
          Comma.Synchronicity.Client.ok()
          | Comma.Synchronicity.Client.error()
          | {:error, :owner_not_found}
          | {:error, :workspace_not_found}
          | {:error, term()}
  def provision_workspace_by_id(workspace_id) when is_binary(workspace_id) do
    case Repo.get(Workspace, workspace_id) do
      %Workspace{} = workspace -> provision_and_bind(workspace)
      nil -> {:error, :workspace_not_found}
    end
  end

  @doc """
  Provision a bounded batch of non-deleted Workspaces whose local
  Synchronicity org or network id is missing.

  Successful rows are persisted before the next row is attempted, so a batch
  with failures is resumable. The returned summary is bounded by `limit` and
  contains only failed Workspace ids and classified reasons.
  """
  @spec provision_missing(pos_integer()) :: {:ok, map()} | {:error, map() | :invalid_limit}
  def provision_missing(limit) when is_integer(limit) and limit in 1..@max_provision_limit do
    query =
      from(w in Workspace,
        where:
          w.kind == "standard" and w.status != "deleted" and
            (is_nil(w.sync_org_id) or is_nil(w.sync_network_id)),
        order_by: [asc: w.id],
        limit: ^limit
      )

    provision_batch(Repo.all(query))
  end

  def provision_missing(_limit), do: {:error, :invalid_limit}

  @doc """
  Refresh a bounded page of all non-deleted standard Workspaces, including mapped rows.
  Repeat with the returned last_workspace_id as after_id. Retry failed ids
  before advancing. An empty page ends the scan.
  """
  def refresh_all(limit, after_id \\ nil)

  def refresh_all(limit, after_id)
      when is_integer(limit) and limit in 1..@max_provision_limit and
             (is_nil(after_id) or (is_binary(after_id) and byte_size(after_id) > 0)) do
    query =
      from(w in Workspace,
        where: w.kind == "standard" and w.status != "deleted",
        order_by: [asc: w.id],
        limit: ^limit
      )

    query = if is_nil(after_id), do: query, else: where(query, [w], w.id > ^after_id)
    workspaces = Repo.all(query)
    {outcome, summary} = provision_batch(workspaces)

    last_id =
      case List.last(workspaces) do
        nil -> nil
        workspace -> workspace.id
      end

    {outcome, Map.put(summary, :last_workspace_id, last_id)}
  end

  def refresh_all(_limit, _after_id), do: {:error, :invalid_refresh_options}

  defp provision_batch(workspaces) do
    {succeeded, failures} =
      Enum.reduce(workspaces, {0, []}, fn workspace, {succeeded, failures} ->
        case provision_and_bind(workspace) do
          {:ok, _result} ->
            {succeeded + 1, failures}

          {:error, reason} ->
            {succeeded, [%{workspace_id: workspace.id, reason: reason} | failures]}
        end
      end)

    failures = Enum.reverse(failures)

    summary = %{
      processed: length(workspaces),
      succeeded: succeeded,
      failed: length(failures),
      failures: failures
    }

    if failures == [], do: {:ok, summary}, else: {:error, summary}
  end

  defp provision_and_bind(%Workspace{} = workspace) do
    with {:ok, result} <- provision_workspace(workspace),
         {:ok, _agent_key} <- maybe_ensure_agent_key(workspace, result) do
      {:ok, result}
    end
  end

  defp maybe_ensure_agent_key(
         %Workspace{status: "active", kind: "standard", salix_group_id: group_id} = workspace,
         provisioned
       )
       when is_binary(group_id) and group_id != "" do
    case ensure_agent_key(workspace, provisioned) do
      {:error, {:retryable, {:drive_binding, :salix_client_not_configured}}} ->
        {:ok, :skipped}

      other ->
        other
    end
  end

  defp maybe_ensure_agent_key(_workspace, _provisioned), do: {:ok, :skipped}

  @doc """
  Enrolls the current user's device (its public node key `nk`) into their
  Workspace's assigned Synchronicity network, resolved server-side. Backs the
  session endpoint `PUT /v1/comma/me/synchronicity/devices/current`. The Workspace
  must already be provisioned (its `sync_network_id` filled by convergence).
  """
  @spec enroll_device(String.t(), String.t() | nil, String.t() | nil, keyword()) ::
          Comma.Synchronicity.Client.device_ok()
          | Comma.Synchronicity.Client.device_error()
          | {:error, :not_configured}
          | {:error, :workspace_not_found}
          | {:error, :team_workspace_device_enroll_forbidden}
          | {:error, :owner_not_found}
  def enroll_device(user_id, nk, label, opts \\ []) when is_binary(user_id) and is_list(opts) do
    if configured?() do
      with {:ok, nk} <- present(nk, :nk),
           {:ok, label} <- present(label, :label) do
        deadline_ms = SystemsClock.monotonic_time(:millisecond) + @singleflight_budget_ms

        case Keyword.get(opts, :workspace_id) do
          workspace_id when is_binary(workspace_id) and workspace_id != "" ->
            Singleflight.run(
              {:enroll_device, workspace_id, nk, label, user_id},
              fn ->
                do_enroll_device(user_id, workspace_id, nk, label, deadline_ms, false)
              end,
              deadline_ms: deadline_ms
            )

          workspace_opt ->
            Singleflight.run(
              {:enroll_device_default, user_id, nk, label},
              fn ->
                do_enroll_device(user_id, workspace_opt, nk, label, deadline_ms, true)
              end,
              deadline_ms: deadline_ms
            )
        end
      end
    else
      {:error, :not_configured}
    end
  end

  defp do_enroll_device(user_id, workspace_opt, nk, label, deadline_ms, coalesce_workspace?) do
    with {:ok, workspace} <- enroll_workspace(user_id, workspace_opt),
         :ok <- provisioned(workspace),
         {:ok, owner} <- owner_or_error(user_id) do
      if coalesce_workspace? do
        Singleflight.run(
          {:enroll_device, workspace.id, nk, label, user_id},
          fn ->
            execute_enroll_device(workspace, nk, label, owner, deadline_ms)
          end,
          deadline_ms: deadline_ms
        )
      else
        execute_enroll_device(workspace, nk, label, owner, deadline_ms)
      end
    end
  end

  defp execute_enroll_device(workspace, nk, label, owner, deadline_ms) do
    result =
      measured(:synchronicity_enroll, fn ->
        run_client_within_budget(deadline_ms, fn ->
          client().enroll_device(workspace.id, nk, label, owner)
        end)
      end)

    if result == {:error, :not_provisioned} do
      _ = request_reprovision(workspace)
    end

    result
  end

  defp enroll_workspace(user_id, nil), do: workspace_for_owner(user_id)
  defp enroll_workspace(user_id, ""), do: workspace_for_owner(user_id)

  defp enroll_workspace(user_id, workspace_id) when is_binary(workspace_id) do
    case Repo.get(Workspace, workspace_id) do
      %Workspace{owner_user_id: ^user_id, status: status, kind: "team"}
      when status != "deleted" ->
        {:error, :team_workspace_device_enroll_forbidden}

      %Workspace{owner_user_id: ^user_id, status: status, kind: "standard"} = workspace
      when status != "deleted" ->
        {:ok, workspace}

      _ ->
        {:error, :workspace_not_found}
    end
  end

  @doc """
  Reports this user's Synchronicity provisioning state for the client's runtime
  supervisor: whether the integration is configured, whether their Workspace is
  provisioned (its network assigned), and that network id. A local read with no
  S2S call. Backs `GET /v1/comma/me/synchronicity/status`.
  """
  @spec status(String.t(), keyword()) ::
          {:ok,
           %{
             configured: boolean(),
             provisioned: boolean(),
             status: String.t(),
             network_id: String.t() | nil,
             org_slug: String.t() | nil,
             agent_access: boolean()
           }}
          | {:error, :workspace_not_found | :team_workspace_device_enroll_forbidden}
  def status(user_id, opts \\ []) when is_binary(user_id) and is_list(opts) do
    if configured?() do
      case enroll_workspace(user_id, Keyword.get(opts, :workspace_id)) do
        {:ok, %Workspace{sync_network_id: network_id} = workspace} when is_binary(network_id) ->
          {agent_access, org_slug, binding_needs_enqueue?} = binding_status(workspace)

          if is_nil(workspace.sync_org_id) or binding_needs_enqueue? do
            _ = ensure_enqueued(workspace)
          end

          {:ok,
           %{
             configured: true,
             provisioned: true,
             status: "ready",
             network_id: network_id,
             org_slug: org_slug,
             agent_access: agent_access
           }}

        {:ok, %Workspace{} = workspace} ->
          _ = ensure_enqueued(workspace)

          {:ok,
           %{
             configured: true,
             provisioned: false,
             status: "provisioning",
             network_id: nil,
             org_slug: nil,
             agent_access: false
           }}

        {:error, _reason} = error ->
          error
      end
    else
      {:ok,
       %{
         configured: false,
         provisioned: false,
         status: "unconfigured",
         network_id: nil,
         org_slug: nil,
         agent_access: false
       }}
    end
  end

  @doc "Whether provisioning is configured on this deployment."
  @spec configured?() :: boolean()
  def configured?, do: SystemsRuntime.get_env(:comma_core, :synchronicity) != nil

  @doc false
  def config! do
    case SystemsRuntime.get_env(:comma_core, :synchronicity) do
      nil ->
        raise "Synchronicity provisioning is not configured (set comma.synchronicity in config.json)"

      config ->
        %{
          base_url: Keyword.fetch!(config, :base_url),
          provisioning_secret: Keyword.fetch!(config, :provisioning_secret),
          req_options: Keyword.get(config, :req_options, [])
        }
    end
  end

  defp owner(user_id) do
    case Accounts.get_user(user_id) do
      {:ok, user} ->
        {:ok, %{subject: user["id"], email: user["email"], name: user["name"]}}

      {:error, _reason} ->
        {:error, :not_found}
    end
  end

  defp owner_or_error(user_id) do
    case owner(user_id) do
      {:ok, owner} -> {:ok, owner}
      {:error, :not_found} -> {:error, :owner_not_found}
    end
  end

  defp present(value, _field) when is_binary(value) and value != "", do: {:ok, value}
  defp present(_value, field), do: {:error, {:invalid, field}}

  defp workspace_for_owner(user_id) do
    query =
      from(workspace in Workspace,
        where:
          workspace.owner_user_id == ^user_id and workspace.kind == "standard" and
            workspace.status != "deleted",
        order_by: [
          asc: fragment("CASE WHEN ? = 'active' THEN 0 ELSE 1 END", workspace.status),
          asc: workspace.inserted_at,
          asc: workspace.id
        ],
        limit: 1
      )

    case Repo.one(query) do
      %Workspace{} = workspace -> {:ok, workspace}
      nil -> {:error, :workspace_not_found}
    end
  end

  defp provisioned(%Workspace{sync_network_id: id}) when is_binary(id), do: :ok
  defp provisioned(_workspace), do: {:error, :not_provisioned}

  defp effective_deadline_ms(budget_ms) when is_integer(budget_ms) and budget_ms >= 0 do
    local_deadline = SystemsClock.monotonic_time(:millisecond) + budget_ms

    case Process.get(:synchronicity_http_deadline_ms) do
      caller_deadline when is_integer(caller_deadline) -> min(local_deadline, caller_deadline)
      _ -> local_deadline
    end
  end

  defp check_caller_deadline do
    case Process.get(:synchronicity_http_deadline_ms) do
      caller_deadline when is_integer(caller_deadline) ->
        if SystemsClock.monotonic_time(:millisecond) >= caller_deadline,
          do: {:error, {:retryable, :timeout}},
          else: :ok

      _ ->
        :ok
    end
  end

  defp run_client_within_budget(deadline_ms, fun) when is_integer(deadline_ms) do
    remaining_ms = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining_ms <= 0 do
      {:error, {:retryable, :singleflight_timeout}}
    else
      bounded_fun = fn ->
        prev = Process.put(:synchronicity_http_deadline_ms, deadline_ms)

        try do
          fun.()
        after
          if is_nil(prev),
            do: Process.delete(:synchronicity_http_deadline_ms),
            else: Process.put(:synchronicity_http_deadline_ms, prev)
        end
      end

      if remaining_ms < @http_budget_ms do
        case SystemsClock.run_bounded(bounded_fun, remaining_ms) do
          {:ok, result} -> result
          :timeout -> {:error, {:retryable, :singleflight_timeout}}
          {:exit, {kind, reason}} -> :erlang.raise(kind, reason, [])
          {:exit, reason} -> exit(reason)
        end
      else
        bounded_fun.()
      end
    end
  end

  defp verify_workspace_snapshot(workspace_id, prev_org_id, prev_network_id) do
    case Repo.get(Workspace, workspace_id) do
      %Workspace{status: status, sync_org_id: cur_org_id, sync_network_id: cur_net_id}
      when status != "deleted" ->
        if cur_org_id == prev_org_id and cur_net_id == prev_network_id,
          do: :ok,
          else: {:error, {:retryable, :concurrent_workspace_update}}

      _ ->
        {:error, :workspace_not_found}
    end
  end

  defp maybe_invalidate_stale_binding(
         %Workspace{
           sync_org_id: prev_org_id,
           sync_network_id: prev_network_id,
           salix_group_id: group_id
         } = workspace,
         %{sync_org_id: new_org_id, sync_network_id: new_network_id} = result
       )
       when is_binary(group_id) and group_id != "" do
    org_changed? =
      (present_string?(prev_org_id) and prev_org_id != new_org_id) or
        (present_string?(prev_network_id) and prev_network_id != new_network_id)

    target_slug = present_or_nil(result[:sync_org_slug])

    if org_changed? or is_nil(prev_org_id) or is_binary(target_slug) do
      case Salix.drive_binding(workspace_scope(workspace)) do
        {:ok, %{"source" => @binding_source, "enabled" => false}} ->
          :ok

        {:ok, %{"source" => @binding_source} = binding} ->
          stored_org_id = present_or_nil(binding["sync_org_id"])
          stored_slug = present_or_nil(binding["org_slug"])

          already_matches_target? =
            stored_org_id == new_org_id and
              (is_nil(target_slug) or stored_slug == target_slug)

          needs_invalidation? =
            not already_matches_target? and
              (org_changed? or
                 (is_binary(stored_org_id) and stored_org_id != new_org_id) or
                 (is_binary(target_slug) and is_binary(stored_slug) and stored_slug != target_slug))

          if needs_invalidation? do
            with :ok <- verify_workspace_snapshot(workspace.id, prev_org_id, prev_network_id) do
              invalidate_comma_binding(workspace, binding, new_org_id)
            end
          else
            :ok
          end

        {:ok, _operator_owned} ->
          :ok

        {:error, reason} when reason in [:not_found, :salix_client_not_configured] ->
          :ok

        {:error, reason} ->
          {:error, {:retryable, {:drive_binding, reason}}}
      end
    else
      :ok
    end
  end

  defp maybe_invalidate_stale_binding(_workspace, _result), do: :ok

  defp invalidate_comma_binding(%Workspace{} = workspace, binding, new_org_id) do
    if not present_string?(binding["org_slug"]) do
      :ok
    else
      patch =
        %{
          "invalidate_comma_key" => true,
          "api_key" => "",
          "api_key_id" => "",
          "add_retired_key_ids" => List.wrap(present_or_nil(binding["api_key_id"])),
          "source" => @binding_source,
          "if_comma_enabled" => true
        }
        |> Map.merge(snapshot_cas_attrs(binding))
        |> then(fn map ->
          if present_string?(new_org_id), do: Map.put(map, "sync_org_id", new_org_id), else: map
        end)

      case Salix.put_drive_binding(workspace_scope(workspace), patch) do
        {:ok, _} ->
          :ok

        {:error, :concurrent_binding_update} ->
          {:error, {:retryable, :concurrent_workspace_update}}

        {:error, :operator_owned} ->
          :ok

        {:error, :salix_client_not_configured} ->
          :ok

        {:error, reason} ->
          {:error, {:retryable, {:drive_binding, reason}}}
      end
    end
  end

  defp persist_sync_ids(workspace_id, prev_org_id, prev_network_id, org_id, network_id)
       when is_binary(org_id) and is_binary(network_id) do
    query =
      from(w in Workspace,
        where:
          w.id == ^workspace_id and w.status != "deleted" and
            fragment("? IS NOT DISTINCT FROM ?", w.sync_org_id, ^prev_org_id) and
            fragment("? IS NOT DISTINCT FROM ?", w.sync_network_id, ^prev_network_id)
      )

    case Repo.update_all(
           query,
           set: [
             sync_org_id: org_id,
             sync_network_id: network_id,
             updated_at: SystemsClock.timestamp(:utc_datetime_usec)
           ]
         ) do
      {1, _} ->
        :ok

      {0, _} ->
        case Repo.get(Workspace, workspace_id) do
          %Workspace{status: status} when status != "deleted" ->
            {:error, {:retryable, :concurrent_workspace_update}}

          _ ->
            {:error, :workspace_not_found}
        end
    end
  end

  # ---- agent key ----

  defp fetch_workspace(workspace_id) do
    case Repo.get(Workspace, workspace_id) do
      %Workspace{status: "deleted"} -> {:error, :workspace_not_found}
      %Workspace{} = workspace -> {:ok, workspace}
      nil -> {:error, :workspace_not_found}
    end
  end

  # The shape `Comma.Salix.Client` takes: the binding lives under the
  # Workspace's default group.
  defp workspace_scope(%Workspace{} = workspace) do
    %{
      "id" => workspace.id,
      "salix_tenant_id" => workspace.salix_tenant_id,
      "default_group_id" => workspace.salix_group_id
    }
  end

  # The agent can reach the Drive: a stored binding that is enabled and
  # carries a key, whoever wrote it. Returns whether background self-heal
  # should be enqueued so `status/2` enqueues at most once per request.
  defp binding_status(workspace) do
    case Salix.drive_binding(workspace_scope(workspace)) do
      {:ok, binding} ->
        org_slug = if present_string?(binding["org_slug"]), do: binding["org_slug"], else: nil

        cond do
          incomplete_comma_binding?(binding) ->
            {false, nil, true}

          stale_comma_binding_org?(binding, workspace) ->
            {false, nil, true}

          true ->
            {binding["enabled"] != false and present_string?(binding["api_key"]), org_slug, false}
        end

      {:error, :not_found} ->
        {false, nil, true}

      _ ->
        {false, nil, false}
    end
  end

  defp stale_comma_binding_org?(%{"source" => @binding_source} = binding, %Workspace{
         sync_org_id: ws_org_id
       }) do
    stored_org_id = present_or_nil(binding["sync_org_id"])
    target_org_id = present_or_nil(ws_org_id)

    binding["enabled"] != false and is_binary(stored_org_id) and is_binary(target_org_id) and
      stored_org_id != target_org_id
  end

  defp stale_comma_binding_org?(_binding, _workspace), do: false

  defp incomplete_comma_binding?(%{"source" => @binding_source} = binding) do
    binding["enabled"] != false and
      (binding["configured"] == false or
         binding["api_key_configured"] == false or
         not effective_base_url_present?(binding) or
         not present_string?(binding["org_slug"]) or
         not present_string?(binding["network"]) or
         not present_string?(binding["space"]) or
         (not Map.has_key?(binding, "api_key_configured") and
            not present_string?(binding["api_key"])))
  end

  defp incomplete_comma_binding?(_binding), do: false

  defp effective_base_url_present?(binding) do
    if Map.has_key?(binding, "effective_base_url"),
      do: present_string?(binding["effective_base_url"]),
      else: present_string?(binding["base_url"])
  end

  defp present_string?(value), do: is_binary(value) and String.trim(value) != ""

  defp present_or_nil(value) do
    if present_string?(value), do: String.trim(value), else: nil
  end

  defp binding_org_mismatch?(binding, target_org_id, target_org_slug, require_org_id_match?) do
    stored_org_id = present_or_nil(binding["sync_org_id"])
    stored_org_slug = present_or_nil(binding["org_slug"])

    org_id_mismatch? =
      cond do
        require_org_id_match? and is_binary(target_org_id) ->
          stored_org_id != target_org_id

        is_binary(stored_org_id) and is_binary(target_org_id) ->
          stored_org_id != target_org_id

        true ->
          false
      end

    org_id_mismatch? or (is_binary(target_org_slug) and stored_org_slug != target_org_slug)
  end

  defp snapshot_cas_attrs(nil), do: %{"if_not_exists" => true}

  defp snapshot_cas_attrs(binding) when is_map(binding) do
    %{
      "if_prev_api_key_id" => String.trim(to_string(binding["api_key_id"] || "")),
      "if_prev_sync_org_id" => String.trim(to_string(binding["sync_org_id"] || "")),
      "if_prev_org_slug" => String.trim(to_string(binding["org_slug"] || ""))
    }
  end

  defp repair_comma_binding(%Workspace{} = workspace, binding, target_org_id) do
    if present_string?(binding["api_key"]) and present_string?(binding["org_slug"]) and
         binding["api_key_configured"] != false do
      patch =
        %{
          "fill_defaults" => true,
          "default_base_url" => config!().base_url,
          "source" => @binding_source,
          "enabled" => true,
          "if_comma_enabled" => true
        }
        |> Map.merge(snapshot_cas_attrs(binding))

      case Salix.put_drive_binding(workspace_scope(workspace), patch) do
        {:ok, stored} ->
          settle_retired_keys(workspace, retired_key_ids(stored), :present)

        {:error, :concurrent_binding_update} ->
          {:error, {:retryable, :concurrent_workspace_update}}

        {:error, :operator_owned} ->
          {:ok, :manual}

        {:error, reason} ->
          {:error, {:retryable, {:drive_binding, reason}}}
      end
    else
      mint_agent_key(workspace, binding, target_org_id)
    end
  end

  defp retired_key_ids(binding) when is_map(binding) do
    binding["retired_key_ids"]
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  defp retired_key_ids(_binding), do: []

  # Mints a key for the Workspace's org and stores it as the group's Drive
  # binding. `prev_binding` (nil for a first key) supplies exact row-lock CAS
  # preconditions and any replaced/retired key ids before revocation is
  # attempted, so a concurrent rotation or org rebuild is never clobbered. A key
  # the binding store refuses is revoked again rather than orphaned.
  defp mint_agent_key(%Workspace{} = workspace, prev_binding, target_org_id) do
    with :ok <- check_caller_deadline(),
         {:ok, owner} <- owner_or_error(workspace.owner_user_id),
         :ok <- check_caller_deadline() do
      case measured(:synchronicity_agent_key, fn ->
             client().mint_api_key(workspace.id, owner, @agent_key_name)
           end) do
        {:ok, key} ->
          store_minted_agent_key(workspace, prev_binding, target_org_id, key)

        {:error, {:invalid, {:malformed_success_body, orphan_key_id}}} ->
          revoke_orphan(workspace.id, orphan_key_id)
          {:error, {:invalid, :malformed_success_body}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp store_minted_agent_key(%Workspace{} = workspace, prev_binding, target_org_id, key) do
    replaced_key_id = if is_map(prev_binding), do: prev_binding["api_key_id"], else: nil

    retired =
      (retired_key_ids(prev_binding) ++ List.wrap(replaced_key_id))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    minted_org_id = present_or_nil(key[:org_id])

    cond do
      is_nil(minted_org_id) ->
        revoke_orphan(workspace.id, key.key_id)
        {:error, {:invalid, :malformed_success_body}}

      (present_string?(target_org_id) and minted_org_id != String.trim(target_org_id)) or
          not workspace_matches_org?(workspace.id, minted_org_id) ->
        revoke_orphan(workspace.id, key.key_id)
        {:error, {:retryable, :concurrent_workspace_update}}

      true ->
        binding =
          %{
            "base_url" => config!().base_url,
            "org_slug" => key.org_slug,
            "sync_org_id" => minted_org_id,
            "network" =>
              if(is_binary(key.network) and key.network != "",
                do: key.network,
                else: @default_network
              ),
            "space" => @default_space,
            "api_key" => key.token,
            "api_key_id" => key.key_id,
            "add_retired_key_ids" => retired,
            "source" => @binding_source,
            "enabled" => true,
            "if_comma_enabled" => true
          }
          |> Map.merge(snapshot_cas_attrs(prev_binding))

        case Salix.put_drive_binding(workspace_scope(workspace), binding) do
          {:ok, stored} ->
            to_settle =
              case retired_key_ids(stored) do
                [] -> retired
                stored_retired -> stored_retired
              end

            settle_retired_keys(workspace, to_settle, :minted)

          {:error, :concurrent_binding_update} ->
            revoke_orphan(workspace.id, key.key_id)
            {:error, {:retryable, :concurrent_workspace_update}}

          {:error, :operator_owned} ->
            revoke_orphan(workspace.id, key.key_id)
            {:ok, :manual}

          {:error, reason} ->
            revoke_orphan(workspace.id, key.key_id)
            {:error, {:retryable, {:drive_binding, reason}}}
        end
    end
  end

  defp workspace_matches_org?(workspace_id, target_org_id) do
    Repo.exists?(
      from(w in Workspace,
        where:
          w.id == ^workspace_id and w.status != "deleted" and
            w.sync_org_id == ^target_org_id
      )
    )
  end

  # Revokes every retired key and removes only the confirmed-revoked ids from
  # the locked row via `remove_retired_key_ids`, so concurrent rotations adding
  # new retired ids are never clobbered. `:not_found` is gone.
  defp settle_retired_keys(_workspace, [], outcome), do: {:ok, outcome}

  defp settle_retired_keys(%Workspace{} = workspace, retired, outcome) do
    revoke_deadline_ms = effective_deadline_ms(60_000)

    {revoked_ids, tried_failed_ids, untried_ids, reasons} =
      Enum.reduce(retired, {[], [], [], []}, fn key_id,
                                                {revoked, tried_failed, untried, reasons} ->
        if SystemsClock.monotonic_time(:millisecond) >= revoke_deadline_ms do
          {revoked, tried_failed, [key_id | untried], [:revoke_budget_exceeded | reasons]}
        else
          prev_deadline = Process.put(:synchronicity_http_deadline_ms, revoke_deadline_ms)

          res =
            try do
              client().revoke_api_key(workspace.id, key_id)
            after
              if is_nil(prev_deadline),
                do: Process.delete(:synchronicity_http_deadline_ms),
                else: Process.put(:synchronicity_http_deadline_ms, prev_deadline)
            end

          case res do
            :ok -> {[key_id | revoked], tried_failed, untried, reasons}
            {:error, :not_found} -> {[key_id | revoked], tried_failed, untried, reasons}
            {:error, reason} -> {revoked, [key_id | tried_failed], untried, [reason | reasons]}
          end
        end
      end)

    revoked_ids = Enum.reverse(revoked_ids)
    tried_failed_ids = Enum.reverse(tried_failed_ids)
    untried_ids = Enum.reverse(untried_ids)
    remaining = untried_ids ++ tried_failed_ids

    if revoked_ids != [] or (tried_failed_ids != [] and untried_ids != []) do
      case Salix.put_drive_binding(workspace_scope(workspace), %{
             "remove_retired_key_ids" => revoked_ids,
             "defer_retired_key_ids" => tried_failed_ids,
             "source" => @binding_source,
             "if_comma_source" => true
           }) do
        {:ok, _stored} ->
          :ok

        {:error, :operator_owned} ->
          :ok

        {:error, reason} ->
          # The row keeps the longer list; a revoked key answers
          # `:not_found` on the retry, so nothing is lost.
          Logger.warning(
            "synchronicity agent key retirement not recorded workspace=#{workspace.id} reason=#{inspect(reason)}"
          )
      end
    end

    case remaining do
      [] ->
        {:ok, outcome}

      key_ids ->
        reason = List.last(reasons)

        Logger.warning(
          "synchronicity agent key revoke pending workspace=#{workspace.id} keys=#{inspect(key_ids)} reason=#{inspect(reason)}"
        )

        {:error, {:retryable, {:revoke_pending, %{key_ids: key_ids, reason: reason}}}}
    end
  end

  # A key minted but never stored: revoke it; failing that, name it, since
  # no row will ever retry it.
  defp revoke_orphan(workspace_id, key_id) do
    case client().revoke_api_key(workspace_id, key_id) do
      :ok ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "synchronicity agent key orphaned workspace=#{workspace_id} key=#{key_id} reason=#{inspect(reason)}: revoke it in the Synchronicity dashboard"
        )

        :ok
    end
  end

  @doc false
  def measured(operation, fun) do
    started_at = SystemsClock.monotonic_time()

    try do
      result = fun.()
      emit_operation(operation, outcome(result), started_at)
      result
    catch
      kind, reason ->
        emit_operation(operation, :error, started_at)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp emit_operation(operation, outcome, started_at) do
    CommaProduct.Telemetry.emit_operation(
      operation,
      outcome,
      SystemsClock.monotonic_time() - started_at
    )
  end

  defp outcome({:ok, _result}), do: :ok
  defp outcome({:error, :explicit_link_required}), do: :conflict
  defp outcome({:error, {:invalid, {:conflict, _code}}}), do: :conflict
  defp outcome({:error, {:retryable, {:status, 429}}}), do: :rate_limited
  defp outcome({:error, {:retryable, _reason}}), do: :unavailable

  defp outcome({:error, reason}) when reason in [:owner_not_found, :workspace_not_found],
    do: :not_found

  defp outcome({:error, :auth}), do: :rejected
  defp outcome({:error, :not_provisioned}), do: :rejected
  defp outcome({:error, {:invalid, _reason}}), do: :rejected

  defp outcome({:error, reason})
       when reason in [
              :hosting_disabled,
              :browse_disabled,
              :no_cloud_attached,
              :no_device_attached
            ],
       do: :unavailable

  defp outcome({:error, :precondition}), do: :conflict
  defp outcome({:error, reason}) when reason in [:too_large, :over_budget], do: :rejected
  defp outcome(:ok), do: :ok
  defp outcome(_result), do: :other

  defp client,
    do: SystemsRuntime.get_env(:comma_core, :synchronicity_client, Comma.Synchronicity.HTTP)
end
