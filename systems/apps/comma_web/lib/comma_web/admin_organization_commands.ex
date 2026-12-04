defmodule CommaWeb.AdminOrganizationCommands do
  @moduledoc """
  Comma Admin writes on a Comma for Teams Organization's Team Workspace pool:

    * `POST /v1/comma/admin/organizations/:org_id/pool-grants` grants
      `seats * credits_per_seat` pool credits for each of `months` UTC
      calendar months from `start_month`
      (`BillingCommerce.TeamWorkspacePool.grant_monthly_manual_pool/1`).
    * `POST /v1/comma/admin/organizations/:org_id/pool-grants/:command_id/void`
      voids the future, not yet issued months of the grant `command_id`
      (`void_planned_manual_allocations/1`).

  Only a signed-in human Comma admin may write; the deployment bearer
  (`:ops`) gets `forbidden`. Each write is a receipted Admin command
  (`Comma.Admin.run_human_receipted_external_command/8`): it needs `reason`,
  `idempotency_key`, and the exact `confirmation`, records an audit event on
  `target_type: "organization"`, and replays its receipt for the same key.

  The request names only the business intent. The server reads the
  Organization and its billing account from CFT, and billing derives the
  credits from the pool's `credits_per_seat`. A body field outside the
  contract is refused (`invalid_org_pool_grant`).
  """

  alias BillingCommerce.TeamWorkspacePool
  alias Comma.Admin.Organizations
  alias Comma.Ports.CftBridge

  @grant_fields ~w(seats start_month months reason idempotency_key confirmation)
  @void_fields ~w(reason idempotency_key confirmation)
  @max_seats 10_000
  @max_months 36

  @conflict ~w(
    month_already_funded overlapping_pool_window org_has_paid_coverage
    org_billing_account_mismatch ambiguous_org_billing_account idempotency_conflict
  )a
  @unprocessable ~w(
    start_month_in_past start_month_too_far invalid_seats invalid_months
    invalid_start_month invalid_credits_per_seat
  )a

  @doc "The HTTP status of a domain error of these commands, or nil for the shared Admin mapping."
  @spec http_status(term()) :: pos_integer() | nil
  def http_status(reason) when reason in @conflict, do: 409
  def http_status(reason) when reason in @unprocessable, do: 422

  def http_status(reason) when reason in [:bft_subsystem_unavailable, :billing_unavailable],
    do: 503

  def http_status(_reason), do: nil

  @doc "The Admin command telemetry outcome of a domain error of these commands, or nil."
  @spec telemetry_outcome(term()) :: :conflict | :rejected | :unavailable | nil
  def telemetry_outcome(:invalid_org_pool_grant), do: :rejected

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

  defp only_fields(attrs, fields) do
    if Enum.all?(Map.keys(attrs), &(&1 in fields)),
      do: :ok,
      else: {:error, :invalid_org_pool_grant}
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
