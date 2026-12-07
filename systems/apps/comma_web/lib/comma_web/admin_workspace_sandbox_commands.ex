defmodule CommaWeb.AdminWorkspaceSandboxCommands do
  @moduledoc """
  Comma Admin commands for a personal (`standard`) Workspace's always-on
  sandboxes, stored on its own quota tenant `workspace.salix_tenant_id` in
  `salix_store.tenant_configs` (`SalixWeb.CodingSandboxes.Keepalive`):

    * `GET /v1/comma/admin/users/:id/workspaces/always-on` reads the
      always-on seats (`limit`, `revision`, `always_on_max`, `occupied`) and
      the active workloads holding a seat (ids, kind, Group, state and times
      only, never Task content).
    * `PUT /v1/comma/admin/users/:id/workspaces/always-on-limit` sets the
      always-on seats (`limit` 0..1000) at `expected_revision`; another
      revision answers `{:revision_conflict, current}`.
    * `POST /v1/comma/admin/users/:id/workspaces/always-on/:workload_id/release`
      releases every lease of a sandbox holding a seat of the Workspace; it
      runs on by its idle rules.

  Only a signed-in human Comma admin may read or write; the deployment bearer
  (`:ops`) gets `forbidden`. Each write is a receipted Admin command
  (`Comma.Admin.run_human_receipted_external_command/8`) on
  `target_type: "user_workspace"`, `target_id: user_id`.
  """

  alias SalixWeb.CodingSandboxes.Keepalive

  @target_type "user_workspace"
  @set_always_on_action "set_workspace_always_on_limit"
  @release_always_on_action "release_workspace_always_on_sandbox"
  @always_on_limit_fields ~w(limit expected_revision reason idempotency_key confirmation)
  @release_fields ~w(reason idempotency_key confirmation)
  # Same operator-facing estimate as AdminOrganizationCommands (USD 0.1192/h * 720h).
  @estimated_monthly_credits_per_seat 119_200 * 720

  @unprocessable ~w(invalid_limit invalid_expected_revision)a

  def set_always_on_action, do: @set_always_on_action
  def release_always_on_action, do: @release_always_on_action

  @spec http_status(term()) :: pos_integer() | nil
  def http_status(reason) when reason in @unprocessable, do: 422
  def http_status(:sandboxes_unavailable), do: 503
  def http_status(:admin_user_not_found), do: 404
  def http_status(_reason), do: nil

  @spec telemetry_outcome(term()) :: :conflict | :rejected | :unavailable | nil
  def telemetry_outcome(:invalid_workspace_sandbox_command), do: :rejected
  def telemetry_outcome({:revision_conflict, _current}), do: :conflict

  def telemetry_outcome(reason) do
    case http_status(reason) do
      422 -> :rejected
      503 -> :unavailable
      _ -> nil
    end
  end

  @doc "The always-on sandboxes of `user_id`'s ready personal Workspace."
  @spec always_on(Plug.Conn.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def always_on(conn, user_id) do
    with_human_admin(conn, fn ->
      with {:ok, workspace} <- Comma.Admin.user_workspace_tenant(user_id) do
        salix(fn ->
          tenant = workspace["salix_tenant_id"]
          usage = seats().usage(tenant)

          {:ok,
           %{
             "user_id" => user_id,
             "workspace_id" => workspace["workspace_id"],
             "salix_tenant_id" => tenant,
             "always_on_limit" => usage["limit"],
             "always_on_revision" => usage["revision"],
             "always_on_max" => SalixStore.CodingSandboxes.always_on_max(),
             "occupied" => usage["occupied"],
             "estimated_monthly_credits_per_seat" => @estimated_monthly_credits_per_seat,
             "workloads" => Enum.map(usage["workloads"], &public_workload/1)
           }}
        end)
      end
    end)
  end

  @doc "Set the always-on seats of `user_id`'s ready personal Workspace at `expected_revision`."
  @spec set_always_on_limit(Plug.Conn.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def set_always_on_limit(conn, user_id) do
    receipted_sandbox_command(
      conn,
      @set_always_on_action,
      user_id,
      &prepare_always_on_limit(&1, user_id),
      &execute_always_on_limit/2
    )
  end

  @doc "Release the always-on leases of sandbox `workload_id` of `user_id`'s personal Workspace."
  @spec release_always_on(Plug.Conn.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def release_always_on(conn, user_id, workload_id) do
    receipted_sandbox_command(
      conn,
      @release_always_on_action,
      user_id,
      &prepare_release(&1, user_id, workload_id),
      &execute_release/2
    )
  end

  defp receipted_sandbox_command(conn, action, user_id, prepare, execute) do
    with_human_admin(conn, fn actor ->
      salix(fn ->
        Comma.Admin.run_human_receipted_external_command(
          actor,
          action,
          sandbox_body(conn),
          @target_type,
          user_id,
          fn attrs, _actor, _contract -> prepare.(attrs) end,
          execute,
          fn command_id, _command ->
            case Comma.Admin.receipt_result(command_id) do
              {:ok, result} -> {:already_applied, result}
              {:error, _reason} = error -> error
            end
          end
        )
      end)
    end)
  end

  defp prepare_always_on_limit(attrs, user_id) do
    with :ok <- only_fields(attrs, @always_on_limit_fields),
         {:ok, limit} <- always_on_limit(attrs["limit"]),
         {:ok, expected} <- expected_revision(attrs["expected_revision"]),
         {:ok, workspace} <- Comma.Admin.user_workspace_tenant(user_id) do
      {:ok,
       %{
         command: %{
           user_id: user_id,
           workspace_id: workspace["workspace_id"],
           tenant: workspace["salix_tenant_id"],
           limit: limit,
           expected_revision: expected
         },
         target_type: @target_type,
         target_id: user_id,
         expected_confirmation: "WORKSPACE-ALWAYS-ON #{user_id} #{limit}",
         fingerprint: %{
           "user_id" => user_id,
           "workspace_id" => workspace["workspace_id"],
           "limit" => limit,
           "expected_revision" => expected
         }
       }}
    end
  end

  defp prepare_release(attrs, user_id, workload_id) do
    with :ok <- only_fields(attrs, @release_fields),
         true <- bounded_id?(workload_id) || {:error, :not_found},
         {:ok, workspace} <- Comma.Admin.user_workspace_tenant(user_id) do
      {:ok,
       %{
         command: %{
           user_id: user_id,
           workspace_id: workspace["workspace_id"],
           tenant: workspace["salix_tenant_id"],
           workload_id: workload_id
         },
         target_type: @target_type,
         target_id: user_id,
         expected_confirmation: "RELEASE #{workload_id}",
         fingerprint: %{
           "user_id" => user_id,
           "workspace_id" => workspace["workspace_id"],
           "workload_id" => workload_id
         }
       }}
    end
  end

  defp execute_always_on_limit(command_id, command) do
    with {:ok, applied} <-
           seats().put_limit(command.tenant, command.limit,
             expected_revision: command.expected_revision,
             command_id: command_id
           ) do
      before = %{"limit" => applied["previous_limit"], "revision" => applied["revision"] - 1}
      after_ = Map.take(applied, ["limit", "revision"])

      result = %{
        "command_id" => command_id,
        "user_id" => command.user_id,
        "workspace_id" => command.workspace_id,
        "always_on_limit" => applied["limit"],
        "always_on_revision" => applied["revision"],
        "previous_limit" => applied["previous_limit"]
      }

      receipt(command_id, before, after_, result)
    end
  end

  defp execute_release(command_id, command) do
    with {:ok, released} <-
           seats().release_workload(command.tenant, command.workload_id, command_id: command_id) do
      result = %{
        "command_id" => command_id,
        "user_id" => command.user_id,
        "workspace_id" => command.workspace_id,
        "workload_id" => command.workload_id,
        "released" => released
      }

      receipt(
        command_id,
        %{"workload_id" => command.workload_id},
        %{"released" => released},
        result
      )
    end
  end

  defp receipt(command_id, before, applied, result) do
    evidence = %{"before" => before, "after" => applied, "result" => result}

    with :ok <- Comma.Admin.record_receipt(command_id, evidence), do: {:ok, result}
  end

  defp seats, do: SystemsRuntime.get_env(:comma_web, :admin_workspace_seats, Keepalive)

  defp public_workload(workload) do
    Map.take(workload, ~w(workload_id kind group_id state keepalive_until started_at task_count))
  end

  defp always_on_limit(value) when is_integer(value) and value >= 0 do
    if value <= SalixStore.CodingSandboxes.always_on_max(),
      do: {:ok, value},
      else: {:error, :invalid_limit}
  end

  defp always_on_limit(_value), do: {:error, :invalid_limit}

  defp expected_revision(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp expected_revision(_value), do: {:error, :invalid_expected_revision}

  defp bounded_id?(value),
    do: is_binary(value) and byte_size(value) in 1..200 and String.printable?(value)

  defp only_fields(attrs, fields) do
    if Enum.all?(Map.keys(attrs), &(&1 in fields)),
      do: :ok,
      else: {:error, :invalid_workspace_sandbox_command}
  end

  defp sandbox_body(conn) do
    body = (conn.body_params || %{}) |> Map.delete("admin_command_id")

    case {body["idempotency_key"], Plug.Conn.get_req_header(conn, "idempotency-key")} do
      {nil, [key | _]} -> Map.put(body, "idempotency_key", key)
      _ -> body
    end
  end

  defp salix(fun) do
    fun.()
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error, Ecto.QueryError] ->
      {:error, :sandboxes_unavailable}
  catch
    :exit, _ -> {:error, :sandboxes_unavailable}
  end

  defp with_human_admin(conn, fun) when is_function(fun, 0),
    do: with_human_admin(conn, fn _actor -> fun.() end)

  defp with_human_admin(conn, fun) do
    case {conn.assigns[:admin_actor], conn.assigns[:comma_user]} do
      {:comma_user, actor} when is_map(actor) -> fun.(actor)
      _ -> {:error, :forbidden}
    end
  end
end
