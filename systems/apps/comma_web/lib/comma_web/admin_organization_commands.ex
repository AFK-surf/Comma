defmodule CommaWeb.AdminOrganizationCommands do
  @moduledoc """
  Comma Admin commands on a Comma for Teams Organization. Its Team
  Workspace pool:

    * `POST /v1/comma/admin/organizations/:org_id/pool-grants` grants
      `seats * credits_per_seat` pool credits for each of `months` UTC
      calendar months from `start_month`
      (`BillingCommerce.TeamWorkspacePool.grant_monthly_manual_pool/1`).
    * `POST /v1/comma/admin/organizations/:org_id/pool-grants/:command_id/void`
      voids the future, not yet issued months of the grant `command_id`
      (`void_planned_manual_allocations/1`).

  Its sandboxes, on its quota tenant `org.salix_tenant_id`
  (`SalixWeb.CodingSandboxes.Keepalive`):

    * `GET /v1/comma/admin/organizations/:org_id/sandboxes` reads the
      always-on seats, the seats in use (`workloads`: ids, kind, Group,
      state and times only, never Task content), the live sandbox limit, and
      whether billing still has the legacy unlimited grant.
    * `PUT .../sandboxes/always-on-limit` sets the always-on seats
      (`limit` 0..1000) at `expected_revision`; another revision answers
      `{:revision_conflict, current}`.
    * `PUT .../sandboxes/max-sandboxes` sets the live sandbox limit
      (`limit` 1..100), or the deployment default with `limit: null`.
    * `POST .../sandboxes/always-on/:workload_id/release` releases every
      lease of a sandbox that holds a seat of the Organization; it runs on
      by its idle rules.

  A sandbox write records `before`, `after`, and its answer on its audit
  event (`Comma.Admin.record_receipt/2`). The same idempotency key answers
  that receipt again and never writes again: a later change stays. A write
  whose answer was lost after Salix committed converges when its key runs
  again: Salix keeps each write's first answer as the command's receipt in
  the write's transaction and answers it again without writing.
  `release` answers `released: 0` for a sandbox of the Organization that no
  longer holds a lease, and `not_found` for one of another Organization.

  Only a signed-in human Comma admin may read the sandboxes or write; the
  deployment bearer (`:ops`) gets `forbidden`. Each write is a receipted Admin command
  (`Comma.Admin.run_human_receipted_external_command/8`): it needs `reason`,
  `idempotency_key` (or the `Idempotency-Key` header for a sandbox write),
  and the exact `confirmation`, records an audit event on
  `target_type: "organization"`, and replays its receipt for the same key.

  The request names only the business intent. The server reads the
  Organization and its billing account from CFT, and billing derives the
  credits from the pool's `credits_per_seat`. A body field outside the
  contract is refused (`invalid_org_pool_grant`, `invalid_org_sandbox_command`).
  """

  alias BillingCommerce.TeamWorkspacePool
  alias Comma.Admin.Organizations
  alias Comma.Ports.CftBridge
  alias SalixWeb.CodingSandboxes.Keepalive
  alias SalixWeb.L4ES

  @grant_fields ~w(seats start_month months reason idempotency_key confirmation)
  @void_fields ~w(reason idempotency_key confirmation)
  @always_on_limit_fields ~w(limit expected_revision reason idempotency_key confirmation)
  @max_sandboxes_fields ~w(limit reason idempotency_key confirmation)
  @release_fields ~w(reason idempotency_key confirmation)
  @set_always_on_action "set_org_always_on_limit"
  @set_max_sandboxes_action "set_org_max_sandboxes"
  @release_always_on_action "release_org_always_on_sandbox"
  # An estimate for operators, not a price: always-on time has no SKU price
  # yet (docs/billing-models.md#sandbox-starts). USD 0.1192 an hour for 720
  # hours, in credits (1 USD = 1,000,000).
  @estimated_monthly_credits_per_seat 119_200 * 720
  @max_seats 10_000
  @max_months 36

  @conflict ~w(
    month_already_funded overlapping_pool_window org_has_paid_coverage
    org_billing_account_mismatch ambiguous_org_billing_account idempotency_conflict
    org_has_no_salix_tenant
  )a
  @unprocessable ~w(
    start_month_in_past start_month_too_far invalid_seats invalid_months
    invalid_start_month invalid_credits_per_seat invalid_limit invalid_expected_revision
  )a

  @doc "The HTTP status of a domain error of these commands, or nil for the shared Admin mapping."
  @spec http_status(term()) :: pos_integer() | nil
  def http_status(reason) when reason in @conflict, do: 409
  def http_status(reason) when reason in @unprocessable, do: 422

  def http_status(reason)
      when reason in [:bft_subsystem_unavailable, :billing_unavailable, :sandboxes_unavailable],
      do: 503

  def http_status(_reason), do: nil

  @doc "The Admin command telemetry outcome of a domain error of these commands, or nil."
  @spec telemetry_outcome(term()) :: :conflict | :rejected | :unavailable | nil
  def telemetry_outcome(reason)
      when reason in [:invalid_org_pool_grant, :invalid_org_sandbox_command],
      do: :rejected

  def telemetry_outcome({:revision_conflict, _current}), do: :conflict

  def telemetry_outcome(reason) do
    case http_status(reason) do
      409 -> :conflict
      422 -> :rejected
      503 -> :unavailable
      nil -> nil
    end
  end

  @doc "Grant monthly pool credits to `org_id` (see the module doc)."
  @spec grant(Plug.Conn.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def grant(conn, org_id) do
    with_human_admin(conn, fn actor ->
      infrastructure_boundary(fn ->
        Comma.Admin.run_human_receipted_external_command(
          actor,
          Organizations.grant_action(),
          body(conn),
          Organizations.target_type(),
          org_id,
          fn attrs, _actor, _contract -> prepare_grant(attrs, org_id) end,
          fn command_id, command -> execute_grant(command_id, command) end,
          fn command_id, command ->
            case billing(fn -> execute_grant(command_id, command) end) do
              {:ok, result} -> {:already_applied, result}
              {:error, _reason} = error -> error
            end
          end
        )
      end)
    end)
  end

  @doc "Void the future months of the grant `grant_command_id` of `org_id`."
  @spec void(Plug.Conn.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def void(conn, org_id, grant_command_id) do
    with_human_admin(conn, fn actor ->
      infrastructure_boundary(fn ->
        Comma.Admin.run_human_receipted_external_command(
          actor,
          Organizations.void_action(),
          body(conn),
          Organizations.target_type(),
          org_id,
          fn attrs, _actor, _contract -> prepare_void(attrs, org_id, grant_command_id) end,
          fn command_id, command -> execute_void(command_id, command) end,
          fn command_id, command ->
            case billing(fn -> execute_void(command_id, command) end) do
              {:ok, result} -> {:already_applied, result}
              {:error, _reason} = error -> error
            end
          end
        )
      end)
    end)
  end

  def set_always_on_action, do: @set_always_on_action
  def set_max_sandboxes_action, do: @set_max_sandboxes_action
  def release_always_on_action, do: @release_always_on_action

  @doc "The sandboxes of `org_id` for a human Comma admin (see the module doc)."
  @spec sandboxes(Plug.Conn.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def sandboxes(conn, org_id) do
    with_human_admin(conn, fn ->
      with {:ok, org} <- CftBridge.get_org_for_admin(org_id),
           {:ok, tenant} <- quota_tenant(org) do
        salix(fn ->
          usage = Keepalive.usage(tenant)
          {:ok, limit} = L4ES.sandbox_limit(tenant)

          {:ok,
           %{
             "org_id" => org.id,
             "slug" => org.slug,
             "name" => org.name,
             "salix_tenant_id" => tenant,
             "legacy_unlimited" => Organizations.legacy_unlimited(org),
             "always_on_limit" => usage["limit"],
             "always_on_revision" => usage["revision"],
             "always_on_max" => SalixStore.CodingSandboxes.always_on_max(),
             "occupied" => usage["occupied"],
             "max_sandboxes" => limit["effective"],
             "max_sandboxes_override" => limit["override"],
             "max_sandboxes_default" => limit["default"],
             "max_sandboxes_ceiling" => L4ES.max_sandboxes_ceiling(),
             "estimated_monthly_credits_per_seat" => @estimated_monthly_credits_per_seat,
             "workloads" => Enum.map(usage["workloads"], &public_workload/1)
           }}
        end)
      end
    end)
  end

  @doc "Set the always-on seats of `org_id` at `expected_revision`."
  @spec set_always_on_limit(Plug.Conn.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def set_always_on_limit(conn, org_id) do
    receipted_sandbox_command(
      conn,
      @set_always_on_action,
      org_id,
      &prepare_always_on_limit(&1, org_id),
      &execute_always_on_limit/2
    )
  end

  @doc "Set the live sandbox limit of `org_id`, or the deployment default."
  @spec set_max_sandboxes(Plug.Conn.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def set_max_sandboxes(conn, org_id) do
    receipted_sandbox_command(
      conn,
      @set_max_sandboxes_action,
      org_id,
      &prepare_max_sandboxes(&1, org_id),
      &execute_max_sandboxes/2
    )
  end

  @doc "Release the always-on leases of sandbox `workload_id` of `org_id`."
  @spec release_always_on(Plug.Conn.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def release_always_on(conn, org_id, workload_id) do
    receipted_sandbox_command(
      conn,
      @release_always_on_action,
      org_id,
      &prepare_release(&1, org_id, workload_id),
      &execute_release/2
    )
  end

  # A replay of a key that succeeded answers the receipt recorded with the
  # write and never writes again: running `put_limit` again would undo a
  # later change. As for a pool grant, a database failure in the executor
  # raises and leaves the audit event `started`; the same key runs it again
  # after the lease, and Salix answers it from the command's receipt
  # (`command_id:`) without writing again: a later command's write stays.
  defp receipted_sandbox_command(conn, action, org_id, prepare, execute) do
    with_human_admin(conn, fn actor ->
      salix(fn ->
        Comma.Admin.run_human_receipted_external_command(
          actor,
          action,
          sandbox_body(conn),
          Organizations.target_type(),
          org_id,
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

  defp prepare_always_on_limit(attrs, org_id) do
    with :ok <- only_fields(attrs, @always_on_limit_fields, :invalid_org_sandbox_command),
         {:ok, limit} <- always_on_limit(attrs["limit"]),
         {:ok, expected} <- expected_revision(attrs["expected_revision"]),
         {:ok, org} <- CftBridge.get_org_for_admin(org_id),
         {:ok, tenant} <- quota_tenant(org) do
      {:ok,
       %{
         command: %{org_id: org.id, tenant: tenant, limit: limit, expected_revision: expected},
         target_type: Organizations.target_type(),
         target_id: org.id,
         expected_confirmation: "ALWAYS-ON #{org.id} #{limit}",
         fingerprint: %{"org_id" => org.id, "limit" => limit, "expected_revision" => expected}
       }}
    end
  end

  defp prepare_max_sandboxes(attrs, org_id) do
    with :ok <- only_fields(attrs, @max_sandboxes_fields, :invalid_org_sandbox_command),
         {:ok, limit} <- max_sandboxes(attrs),
         {:ok, org} <- CftBridge.get_org_for_admin(org_id),
         {:ok, tenant} <- quota_tenant(org) do
      label = if is_nil(limit), do: "default", else: limit

      {:ok,
       %{
         command: %{org_id: org.id, tenant: tenant, limit: limit},
         target_type: Organizations.target_type(),
         target_id: org.id,
         expected_confirmation: "MAX-SANDBOXES #{org.id} #{label}",
         fingerprint: %{"org_id" => org.id, "limit" => label}
       }}
    end
  end

  defp prepare_release(attrs, org_id, workload_id) do
    with :ok <- only_fields(attrs, @release_fields, :invalid_org_sandbox_command),
         true <- bounded_id?(workload_id) || {:error, :not_found},
         {:ok, org} <- CftBridge.get_org_for_admin(org_id),
         {:ok, tenant} <- quota_tenant(org) do
      {:ok,
       %{
         command: %{org_id: org.id, tenant: tenant, workload_id: workload_id},
         target_type: Organizations.target_type(),
         target_id: org.id,
         expected_confirmation: "RELEASE #{workload_id}",
         fingerprint: %{"org_id" => org.id, "workload_id" => workload_id}
       }}
    end
  end

  # Each write passes its command id: Salix keeps the first answer as the
  # command's receipt in the write's transaction, so a retry of a command
  # whose answer was lost gets that answer back and writes nothing. `before`
  # is read under the write's lock.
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
        "org_id" => command.org_id,
        "always_on_limit" => applied["limit"],
        "always_on_revision" => applied["revision"],
        "previous_limit" => applied["previous_limit"]
      }

      receipt(command_id, before, after_, result)
    end
  end

  defp execute_max_sandboxes(command_id, command) do
    with {:ok, applied} <-
           sandbox_limit().put_sandbox_limit(command.tenant, command.limit,
             command_id: command_id
           ) do
      result = %{
        "command_id" => command_id,
        "org_id" => command.org_id,
        "max_sandboxes" => applied["effective"],
        "max_sandboxes_override" => applied["override"],
        "max_sandboxes_default" => applied["default"],
        "previous_override" => applied["previous_override"]
      }

      receipt(
        command_id,
        %{"override" => applied["previous_override"]},
        Map.take(applied, ["override", "default", "effective"]),
        result
      )
    end
  end

  defp execute_release(command_id, command) do
    with {:ok, released} <-
           seats().release_workload(command.tenant, command.workload_id, command_id: command_id) do
      result = %{
        "command_id" => command_id,
        "org_id" => command.org_id,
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

  # `Keepalive` and `L4ES`; a test may put a module with the same functions in
  # `:comma_web, :admin_org_seats` or `:admin_org_sandbox_limit` to lose the
  # answer after Salix commits.
  defp seats, do: SystemsRuntime.get_env(:comma_web, :admin_org_seats, Keepalive)

  defp sandbox_limit,
    do: SystemsRuntime.get_env(:comma_web, :admin_org_sandbox_limit, L4ES)

  defp public_workload(workload) do
    Map.take(workload, ~w(workload_id kind group_id state keepalive_until started_at task_count))
  end

  defp quota_tenant(%{salix_tenant_id: tenant}) when is_binary(tenant) and tenant != "",
    do: {:ok, tenant}

  defp quota_tenant(_org), do: {:error, :org_has_no_salix_tenant}

  defp always_on_limit(value) when is_integer(value) and value >= 0,
    do:
      if(value <= SalixStore.CodingSandboxes.always_on_max(),
        do: {:ok, value},
        else: {:error, :invalid_limit}
      )

  defp always_on_limit(_value), do: {:error, :invalid_limit}

  defp expected_revision(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp expected_revision(_value), do: {:error, :invalid_expected_revision}

  defp max_sandboxes(%{"limit" => nil}), do: {:ok, nil}

  defp max_sandboxes(%{"limit" => value}) when is_integer(value) and value >= 1 do
    if value <= L4ES.max_sandboxes_ceiling(), do: {:ok, value}, else: {:error, :invalid_limit}
  end

  defp max_sandboxes(_attrs), do: {:error, :invalid_limit}

  defp bounded_id?(value),
    do: is_binary(value) and byte_size(value) in 1..200 and String.printable?(value)

  # The command envelope; the `Idempotency-Key` header stands for a missing
  # `idempotency_key`.
  defp sandbox_body(conn) do
    body = body(conn)

    case {body["idempotency_key"], Plug.Conn.get_req_header(conn, "idempotency-key")} do
      {nil, [key | _]} -> Map.put(body, "idempotency_key", key)
      _ -> body
    end
  end

  # A database that does not answer is 503, never 500.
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

  defp body(conn), do: (conn.body_params || %{}) |> Map.delete("admin_command_id")

  defp prepare_grant(attrs, org_id) do
    with :ok <- only_fields(attrs, @grant_fields),
         {:ok, seats} <- bounded_integer(attrs["seats"], @max_seats, :invalid_seats),
         {:ok, months} <- bounded_integer(attrs["months"], @max_months, :invalid_months),
         {:ok, start_month} <- start_month(attrs["start_month"]),
         {:ok, org} <- CftBridge.get_org_for_admin(org_id) do
      {:ok,
       %{
         command: %{
           org_id: org.id,
           org_billing_account_id: org.billing_account_id,
           seats: seats,
           start_month: start_month,
           months: months
         },
         target_type: Organizations.target_type(),
         target_id: org.id,
         expected_confirmation:
           "grant-org-monthly-pool:#{org.slug}:#{start_month}:#{months}:#{seats}",
         fingerprint: %{
           "org_id" => org.id,
           "seats" => seats,
           "start_month" => start_month,
           "months" => months
         }
       }}
    end
  end

  defp prepare_void(attrs, org_id, grant_command_id) do
    with :ok <- only_fields(attrs, @void_fields),
         {:ok, grant_command_id} <- command_id(grant_command_id),
         {:ok, org} <- CftBridge.get_org_for_admin(org_id),
         true <- Organizations.grant_command?(org.id, grant_command_id) || {:error, :not_found} do
      {:ok,
       %{
         command: %{org_id: org.id, grant_command_id: grant_command_id},
         target_type: Organizations.target_type(),
         target_id: org.id,
         expected_confirmation: "void-org-monthly-pool:#{org.slug}:#{grant_command_id}",
         fingerprint: %{"org_id" => org.id, "grant_command_id" => grant_command_id}
       }}
    end
  end

  defp execute_grant(command_id, command) do
    command
    |> Map.put(:manual_ref_prefix, Organizations.manual_ref_prefix(command_id))
    |> pool().grant_monthly_manual_pool()
    |> case do
      {:ok, result} -> {:ok, public_grant(command_id, result)}
      {:error, _reason} = error -> error
    end
  end

  defp execute_void(command_id, command) do
    %{
      org_id: command.org_id,
      manual_ref_prefix: Organizations.manual_ref_prefix(command.grant_command_id)
    }
    |> pool().void_planned_manual_allocations()
    |> case do
      {:ok, result} -> {:ok, public_void(command_id, command.grant_command_id, result)}
      {:error, _reason} = error -> error
    end
  end

  # The executor of a command lets a database failure raise: the audit event
  # stays `started`, and its lease lets the same key run the command again
  # (billing replays a write it already committed). A replay of a succeeded
  # command may answer `billing_unavailable` instead.
  defp billing(fun) do
    fun.()
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error, Ecto.QueryError] ->
      {:error, :billing_unavailable}
  catch
    :exit, _ -> {:error, :billing_unavailable}
  end

  # The request answers 503 for a database failure, never 500. Other errors
  # are programming errors and still raise.
  defp infrastructure_boundary(fun), do: billing(fun)

  # `BillingCommerce.TeamWorkspacePool`; a test may put a module with the same
  # two functions in `:comma_web, :admin_org_pool` to fail after billing commits.
  defp pool,
    do: SystemsRuntime.get_env(:comma_web, :admin_org_pool, TeamWorkspacePool)

  defp public_grant(command_id, result) do
    %{
      "command_id" => command_id,
      "org_id" => result.org_id,
      "org_billing_account_id" => result.org_billing_account_id,
      "pool_billing_account_id" => result.pool_billing_account_id,
      "manual_ref_prefix" => result.manual_ref_prefix,
      "seats" => result.seats,
      "credits_per_month" => result.credits_per_month,
      "start_month" => result.start_month,
      "months" => result.months,
      "idempotent" => result.idempotent,
      "allocations" => Enum.map(result.allocations, &public_allocation/1)
    }
  end

  defp public_void(command_id, grant_command_id, result) do
    %{
      "command_id" => command_id,
      "grant_command_id" => grant_command_id,
      "org_id" => result.org_id,
      "newly_voided" => result.newly_voided,
      "voided" => Enum.map(result.voided, &public_allocation/1),
      "preserved_active" => Enum.map(result.preserved_active, &public_allocation/1)
    }
  end

  defp public_allocation(allocation) do
    %{
      "allocation_id" => allocation[:allocation_id],
      "window_id" => allocation[:window_id],
      "month" => allocation[:month],
      "period_start" => iso8601(allocation[:period_start]),
      "period_end" => iso8601(allocation[:period_end]),
      "credits" => allocation[:credits],
      "status" => allocation[:status],
      "grant_id" => allocation[:grant_id]
    }
  end

  defp only_fields(attrs, fields, error \\ :invalid_org_pool_grant) do
    if Enum.all?(Map.keys(attrs), &(&1 in fields)),
      do: :ok,
      else: {:error, error}
  end

  defp bounded_integer(value, max, _error) when is_integer(value) and value >= 1 and value <= max,
    do: {:ok, value}

  defp bounded_integer(_value, _max, error), do: {:error, error}

  defp start_month(value) when is_binary(value) do
    if Regex.match?(~r/\A\d{4}-(0[1-9]|1[0-2])\z/, value),
      do: {:ok, value},
      else: {:error, :invalid_start_month}
  end

  defp start_month(_value), do: {:error, :invalid_start_month}

  defp command_id(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = value), do: DateTime.to_iso8601(value)
end
