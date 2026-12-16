defmodule BridgeForTeams.TeamWorkspaceBindings do
  @moduledoc """
  Organization member <-> Team Comma Workspace binding state machine,
  crash-recoverable revocation, and per-member credit cap management
  (team-workspace-design-v3.md §2.3.3, §3.1).
  """

  import Ecto.Query

  alias BillingCore.TeamWorkspacePools

  alias BridgeForTeams.{
    Memberships,
    Observability,
    OrgCommaAccounts,
    Outbox,
    Repo,
    TeamWorkspaceInvites
  }

  alias BridgeForTeams.Schema.{
    AuditLog,
    Organization,
    OrgMemberCommaBinding,
    OrgMembership,
    ReconcileOutbox,
    User
  }

  alias BridgeForTeams.Workers.TeamWorkspaceSync

  @email_pattern ~r/^[^\s@]+@[^\s@]+$/
  @credits_per_usd 1_000_000
  @max_cap_credits 9_223_372_036_854_775_807
  @max_cap_usd_decimal Decimal.new(1, @max_cap_credits, -6)
  @max_usd_str_len 32
  @max_usd_exp 18
  @credit_cap_aggregate "team_workspace_credit_cap"
  @credit_cap_op "update_member_credit_cap"
  @credit_cap_inflight_key :bft_credit_cap_inflight
  @max_settle_steps 100
  @last_error_limit 255

  @doc """
  Return all bindings for an org keyed by `user_id`, with the inviting admin
  (`bound_by_user`) preloaded.
  """
  @spec list_org_bindings_by_user(Ecto.UUID.t()) :: %{Ecto.UUID.t() => OrgMemberCommaBinding.t()}
  def list_org_bindings_by_user(org_id) when is_binary(org_id) do
    from(b in OrgMemberCommaBinding, where: b.org_id == ^org_id, preload: [:bound_by_user])
    |> Repo.all()
    |> Map.new(&{&1.user_id, &1})
  end

  @doc "Fetch a member's binding in an org, if any."
  @spec get_binding(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, OrgMemberCommaBinding.t()} | {:error, :not_found}
  def get_binding(org_id, user_id) when is_binary(org_id) and is_binary(user_id) do
    case Repo.get_by(OrgMemberCommaBinding, org_id: org_id, user_id: user_id) do
      nil -> {:error, :not_found}
      %OrgMemberCommaBinding{} = binding -> {:ok, binding}
    end
  end

  @doc """
  Bind (or rebind) an org member to a Comma email address.

  Phase 1 consent gate:
    * When `comma_user_id` is supplied in `opts`, the binding enters
      `"pending_acceptance"` directly so the user can accept/decline in Comma.
    * When `comma_user_id` is nil, the binding enters `"pending_signup"` and
      transitions to `"pending_acceptance"` once Comma calls
      `BridgeForTeams.TeamWorkspaceBridge.claim_pending_bindings/2`.

  Rebinding an active/provisioning member to a different Comma email atomically
  bumps `binding_version` (`old + 1` for the old workspace's durable suspend
  job, `old + 2` for the new pending binding), preserves current-month usage
  windows (keyed by `(org_id, bft_user_id, window_id)`), and synchronously
  suspends the old workspace after commit.

  A binding never takes a Comma account another member holds
  (`BridgeForTeams.OrgCommaAccounts`): `{:error, :comma_account_in_use}`.

  Every new or changed binding enqueues an invitation email in the same
  transaction (`BridgeForTeams.TeamWorkspaceInvites`). The org and inviting
  admin send limits apply first: over the limit, nothing is written and the
  result is `{:error, :invite_rate_limited}`.
  """
  @spec bind_member(Organization.t(), Ecto.UUID.t(), String.t(), keyword()) ::
          {:ok, OrgMemberCommaBinding.t(), :bound | :rebound | :unchanged | :pending_sync}
          | {:error, term()}
  def bind_member(%Organization{} = org, user_id, comma_email, opts \\ [])
      when is_binary(user_id) and is_list(opts) do
    normalized_email = OrgMemberCommaBinding.normalize_email(comma_email)
    comma_user_id = trim_or_nil(Keyword.get(opts, :comma_user_id))
    now = Keyword.get(opts, :at) || SystemsClock.utc_now()

    with :ok <- validate_email(normalized_email) do
      tx_result =
        Repo.transaction(fn ->
          # The org row lock first (`OrgCommaAccounts`), then the member and the
          # binding: a removal that took the lock first is seen here.
          with :ok <- OrgCommaAccounts.lock_org(org.id),
               :ok <- BridgeForTeams.TeamWorkspaceSeats.check_capacity(org, :activate),
               {:ok, _role} <- require_bindable_member(org.id, user_id),
               :ok <- claim_account(org.id, user_id, comma_user_id) do
            existing =
              from(b in OrgMemberCommaBinding,
                where: b.org_id == ^org.id and b.user_id == ^user_id,
                lock: "FOR UPDATE"
              )
              |> Repo.one()

            do_bind_in_tx(org, user_id, existing, normalized_email, comma_user_id, now, opts)
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      case tx_result do
        {:ok, {:unchanged, binding}} ->
          {:ok, binding, :unchanged}

        {:ok, {:pending_sync, binding}} ->
          {:ok, binding, :pending_sync}

        {:ok, {:bound, binding, nil}} ->
          {:ok, binding, :bound}

        {:ok, {:rebound, binding, {outbox_row, suspend_payload}}} ->
          case TeamWorkspaceSync.settle_after_commit(outbox_row, suspend_payload) do
            :converged -> {:ok, binding, :rebound}
            {:pending_sync, _reason} -> {:ok, binding, :pending_sync}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Crash-recoverable revocation of a member's Team Comma Workspace binding.

  Step 1 (atomic in `BridgeForTeams.Repo.transaction`):
    * Increment `binding_version`, set status to `"unbound"` (or `opts[:status]`),
      stamp `revoked_at`.
    * Insert durable `TeamWorkspaceSync` retry row in `reconcile_outbox`.
    * Record `org_member.comma_unbound` audit log.

  Step 2 (after commit):
    * Synchronously cut off `BillingCore.TeamWorkspacePools.suspend_member_cap/1`
      and `CommaTeamWorkspace.suspend_member_workspace/1`.
    * If both confirm online, mark the outbox row done and return
      `{:ok, binding, :converged}`; if Comma is offline, leave the outbox row
      pending for background retry and return `{:ok, binding, :pending_sync}`.
  """
  @spec unbind_member(Organization.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, OrgMemberCommaBinding.t(), :converged | :pending_sync} | {:error, term()}
  def unbind_member(%Organization{} = org, user_id, opts \\ [])
      when is_binary(user_id) and is_list(opts) do
    case unbind_member_in_tx(org, user_id, opts) do
      {:ok, {binding, outbox_row, suspend_payload}} ->
        case TeamWorkspaceSync.settle_after_commit(outbox_row, suspend_payload) do
          :converged -> {:ok, binding, :converged}
          {:pending_sync, _reason} -> {:ok, binding, :pending_sync}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Step 1 of `unbind_member/3` (the revocation transaction), for a caller that
  already holds a transaction (it opens a nested one). After the outer
  transaction commits, pass `{outbox_row, suspend_payload}` to
  `settle_cascade_suspend/1`.
  """
  @spec unbind_member_in_tx(Organization.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, {OrgMemberCommaBinding.t(), ReconcileOutbox.t(), map()}} | {:error, term()}
  def unbind_member_in_tx(%Organization{} = org, user_id, opts \\ [])
      when is_binary(user_id) and is_list(opts) do
    target_status = Keyword.get(opts, :status, "unbound")
    now = Keyword.get(opts, :at) || SystemsClock.utc_now()

    Repo.transaction(fn ->
      existing =
        from(b in OrgMemberCommaBinding,
          where: b.org_id == ^org.id and b.user_id == ^user_id,
          lock: "FOR UPDATE"
        )
        |> Repo.one()

      case existing do
        nil ->
          Repo.rollback(:not_found)

        %OrgMemberCommaBinding{} = binding ->
          revoke_binding_in_tx(org.id, binding, target_status, now, opts)
      end
    end)
  end

  @doc """
  Send a pending binding's invitation email again.

  Only `pending_signup` and `pending_acceptance` bindings take a resend
  (`{:error, :not_pending}` otherwise). The binding's resend cooldown and the
  org and inviting admin send limits apply (`{:error, :invite_cooldown}`,
  `{:error, :invite_rate_limited}`). The binding itself does not change.
  """
  @spec resend_binding_invite(Organization.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, OrgMemberCommaBinding.t()} | {:error, term()}
  def resend_binding_invite(%Organization{} = org, user_id, opts \\ [])
      when is_binary(user_id) and is_list(opts) do
    Repo.transaction(fn ->
      with :ok <- OrgCommaAccounts.lock_org(org.id),
           :ok <- BridgeForTeams.TeamWorkspaceSeats.check_capacity(org, :activate),
           binding = lock_pending_binding(org.id, user_id),
           :ok <- TeamWorkspaceInvites.check_cooldown(binding.id, :resend),
           :ok <-
             TeamWorkspaceInvites.check_send_limits(org.id, Keyword.get(opts, :actor_user_id)),
           {:ok, _invite} <- TeamWorkspaceInvites.enqueue_in_tx(binding, "resend"),
           {:ok, _audit} <-
             maybe_record_audit(org.id, "org_member.comma_invite_resent", user_id, opts, %{
               "target_user_id" => user_id,
               "binding_id" => binding.id,
               "binding_version" => binding.binding_version,
               "status" => binding.status
             }) do
        binding
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Withdraw a pending invitation: the binding becomes `"unbound"` with
  `binding_version + 1`, so a later accept of the old version is refused, and
  the usual durable suspend row is enqueued (see `unbind_member/3`). Only
  `pending_signup` and `pending_acceptance` bindings can be withdrawn
  (`{:error, :not_pending}` otherwise).
  """
  @spec revoke_binding_invite(Organization.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, OrgMemberCommaBinding.t(), :converged | :pending_sync} | {:error, term()}
  def revoke_binding_invite(%Organization{} = org, user_id, opts \\ [])
      when is_binary(user_id) and is_list(opts) do
    now = Keyword.get(opts, :at) || SystemsClock.utc_now()
    opts = Keyword.put(opts, :audit_action, "org_member.comma_invite_revoked")

    tx_result =
      Repo.transaction(fn ->
        binding = lock_pending_binding(org.id, user_id)
        revoke_binding_in_tx(org.id, binding, "unbound", now, opts)
      end)

    case tx_result do
      {:ok, {binding, outbox_row, suspend_payload}} ->
        case TeamWorkspaceSync.settle_after_commit(outbox_row, suspend_payload) do
          :converged -> {:ok, binding, :converged}
          {:pending_sync, _reason} -> {:ok, binding, :pending_sync}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Transactional hook called inside `BridgeForTeams.Memberships.remove_org_member/3`.

  If the removed member has an active/pending/provisioning/suspended binding,
  atomically bumps `binding_version`, transitions status to `"suspended"`, and
  enqueues the durable `TeamWorkspaceSync` row in the same transaction.
  Returns `{:ok, nil}` when no binding exists, or `{:ok, {outbox_row, payload}}`
  for post-commit online settlement via `settle_cascade_suspend/1`.
  """
  @spec cascade_suspend_in_tx(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, nil | {BridgeForTeams.Schema.ReconcileOutbox.t(), map()}} | {:error, term()}
  def cascade_suspend_in_tx(org_id, user_id, opts \\ [])
      when is_binary(org_id) and is_binary(user_id) do
    now = Keyword.get(opts, :at) || SystemsClock.utc_now()

    existing =
      from(b in OrgMemberCommaBinding,
        where: b.org_id == ^org_id and b.user_id == ^user_id,
        lock: "FOR UPDATE"
      )
      |> Repo.one()

    case existing do
      nil ->
        {:ok, nil}

      %OrgMemberCommaBinding{status: "unbound"} ->
        {:ok, nil}

      %OrgMemberCommaBinding{} = binding ->
        new_version = binding.binding_version + 1

        attrs = %{
          status: "suspended",
          binding_version: new_version,
          revoked_at: now
        }

        with {:ok, updated} <- binding |> OrgMemberCommaBinding.changeset(attrs) |> Repo.update(),
             suspend_params = %{
               binding_id: updated.id,
               binding_version: new_version,
               revoked_from_version: binding.binding_version,
               org_id: org_id,
               bft_user_id: user_id,
               target_workspace_id: binding.team_workspace_id,
               target_comma_user_id: binding.comma_user_id,
               op: "suspend",
               idempotency_key: "bft:suspend:#{updated.id}:v#{new_version}"
             },
             {:ok, outbox_row} <- TeamWorkspaceSync.enqueue_suspend(suspend_params) do
          {:ok, {outbox_row, suspend_params}}
        end
    end
  end

  @doc "Execute online cutover after `Memberships.remove_org_member/3` commits."
  @spec settle_cascade_suspend(nil | {BridgeForTeams.Schema.ReconcileOutbox.t(), map()}) ::
          :ok | :converged | {:pending_sync, term()}
  def settle_cascade_suspend(nil), do: :ok

  def settle_cascade_suspend({outbox_row, suspend_payload}) do
    TeamWorkspaceSync.settle_after_commit(outbox_row, suspend_payload)
  end

  @doc """
  Update a bound member's monthly credit cap (in micro-credits, USD, or reset
  to the org pool default) via a per-member FIFO serialized outbox protocol
  (`aggregate: "team_workspace_credit_cap"`, `op: "update_member_credit_cap"`).

  `BillingCore.Repo` and `BridgeForTeams.Repo` are independent repositories, so
  cross-repo consistency is achieved via eventual consistency over the durable
  FIFO outbox rather than a single-DB distributed transaction:
    * Step 1 validates membership and cap parameters (failing fast with zero
      outbox/Billing/audit side effects on invalid inputs), locks the active
      binding `FOR UPDATE`, assigns a strictly monotonic per-member `"seq"`,
      and enqueues the durable outbox row.
    * Step 2 settles the member's FIFO queue under a per-member transaction-
      scoped Postgres advisory lock (`pg_advisory_xact_lock`), checking the
      active binding generation before mutating BillingCore and persisting
      `billing_committed: true` + resolved cap on audit failure so retries
      backfill the deduplicated `audit_logs` row without re-mutating Billing.
    * Permanent errors (`:not_found`, `:invalid_cap`, `:stale_binding_version`)
      mark the outbox row `"failed"` with zero `"ok"` audit records.
  """
  @spec update_member_credit_cap(Organization.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_member_credit_cap(%Organization{} = org, user_id, params, opts \\ [])
      when is_binary(user_id) and is_map(params) and is_list(opts) do
    with {:ok, %{binding_id: binding_id, op_id: op_id}} <-
           enqueue_member_credit_cap(org, user_id, params, opts) do
      settle_credit_cap_aggregate(binding_id, op_id)
    end
  end

  @doc """
  Step 1 of `update_member_credit_cap/4`: validate and enqueue the durable
  FIFO row. A caller that already holds a transaction may call it (it opens a
  nested one) and must call `settle_credit_cap_aggregate/2` with the returned
  ids only after its transaction commits.
  """
  @spec enqueue_member_credit_cap(Organization.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, %{binding_id: Ecto.UUID.t(), op_id: String.t()}} | {:error, term()}
  def enqueue_member_credit_cap(%Organization{} = org, user_id, params, opts \\ [])
      when is_binary(user_id) and is_map(params) and is_list(opts) do
    op_id = Keyword.get(opts, :request_id) || "cap:" <> SystemsRuntime.Proc.uuid()

    with {:ok, _role} <- require_org_member(org.id, user_id),
         {:ok, cap_opts} <- parse_cap_params(params, opts),
         {:ok, binding} <- enqueue_credit_cap_update(org.id, user_id, op_id, cap_opts, opts) do
      {:ok, %{binding_id: binding.id, op_id: op_id}}
    end
  end

  @doc """
  Drain pending FIFO credit-cap updates for `binding_id` until `target_op_id`
  settles or the head of line hits a transient failure.
  """
  @spec settle_credit_cap_aggregate(Ecto.UUID.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def settle_credit_cap_aggregate(binding_id, target_op_id)
      when is_binary(binding_id) and is_binary(target_op_id) do
    do_settle_credit_cap_aggregate(binding_id, target_op_id, @max_settle_steps)
  end

  @doc """
  Best-effort FIFO drain of all pending credit-cap updates for `binding_id`
  before suspending, rebinding, or deleting a member's Team Workspace.
  """
  @spec settle_pending_credit_caps(Ecto.UUID.t() | nil) :: :ok | {:error, {:transient, term()}}
  def settle_pending_credit_caps(binding_id) when is_binary(binding_id) and binding_id != "" do
    do_settle_pending_credit_caps(binding_id, @max_settle_steps)
  end

  def settle_pending_credit_caps(_), do: :ok

  @doc """
  Reconciler entry point for `"update_member_credit_cap"` outbox rows.
  Processes the eligible pending row for `binding_id` (enforcing FIFO across
  uncommitted Billing mutations while allowing already-`billing_committed` rows
  and subsequent rows to advance independently) under the per-member
  transaction-scoped advisory lock, returning `1` if advanced (`done`/`failed`)
  or `0` if empty or transiently deferred.
  """
  @spec reconcile_credit_cap_head(Ecto.UUID.t(), Ecto.UUID.t() | nil) :: 0 | 1
  def reconcile_credit_cap_head(binding_id, row_id \\ nil) when is_binary(binding_id) do
    opts = if is_binary(row_id), do: [row_id: row_id], else: []

    case process_next_credit_cap(binding_id, opts) do
      {:advanced, _op_id, _result} -> 1
      :empty -> 0
      {:transient, _op_id, _reason} -> 0
    end
  end

  defp enqueue_credit_cap_update(org_id, user_id, op_id, cap_opts, opts) do
    case Repo.transaction(fn ->
           binding =
             from(b in OrgMemberCommaBinding,
               where: b.org_id == ^org_id and b.user_id == ^user_id,
               lock: "FOR UPDATE"
             )
             |> Repo.one()

           case binding do
             %OrgMemberCommaBinding{status: "active"} = active ->
               existing_row =
                 from(r in ReconcileOutbox,
                   where:
                     r.aggregate == @credit_cap_aggregate and r.aggregate_id == ^active.id and
                       r.op == @credit_cap_op and fragment("?->>'op_id' = ?", r.payload, ^op_id),
                   limit: 1
                 )
                 |> Repo.one()

               if existing_row do
                 active
               else
                 now_us = DateTime.to_unix(SystemsClock.utc_now(), :microsecond)

                 {next_seq, max_outbox_commit_at_us} =
                   from(r in ReconcileOutbox,
                     where:
                       r.aggregate == @credit_cap_aggregate and r.aggregate_id == ^active.id and
                         r.op == @credit_cap_op,
                     select: {
                       fragment("COALESCE(MAX((?->>'seq')::bigint), 0) + 1", r.payload),
                       fragment("COALESCE(MAX((?->>'commit_at_us')::bigint), 0)", r.payload)
                     }
                   )
                   |> Repo.one()

                 case current_billing_cap_updated_at_us(
                        org_id,
                        user_id,
                        active.id,
                        active.binding_version
                      ) do
                   {:ok, billing_updated_at_us} ->
                     floor_us = max(max_outbox_commit_at_us, billing_updated_at_us)
                     commit_at_us = max(now_us, floor_us + 1)

                     payload = %{
                       "op_id" => op_id,
                       "seq" => next_seq,
                       "commit_at_us" => commit_at_us,
                       "org_id" => org_id,
                       "user_id" => user_id,
                       "binding_version" => active.binding_version,
                       "cap_credits" => Keyword.get(cap_opts, :cap_credits),
                       "reset_to_default" => Keyword.get(cap_opts, :reset_to_default, false),
                       "actor_user_id" => Keyword.get(opts, :actor_user_id),
                       "actor_label" => Keyword.get(opts, :actor_label),
                       "audit" => audit_enabled?(opts),
                       "audit_metadata" => caller_audit_metadata(opts)
                     }

                     case Outbox.enqueue(
                            @credit_cap_aggregate,
                            active.id,
                            @credit_cap_op,
                            payload
                          ) do
                       {:ok, _row} -> active
                       {:error, reason} -> Repo.rollback(reason)
                     end

                   {:error, transient_reason} ->
                     Repo.rollback({:transient, transient_reason})
                 end
               end

             _ ->
               Repo.rollback(:not_found)
           end
         end) do
      {:ok, binding} -> {:ok, binding}
      {:error, reason} -> {:error, reason}
    end
  end

  defp do_settle_credit_cap_aggregate(binding_id, target_op_id, 0) do
    case lookup_settled_credit_cap_result(binding_id, target_op_id) do
      {:settled, result} -> result
      :pending -> {:error, {:transient, :credit_cap_queue_busy}}
    end
  end

  defp do_settle_credit_cap_aggregate(binding_id, target_op_id, steps_left) do
    case lookup_settled_credit_cap_result(binding_id, target_op_id) do
      {:settled, result} ->
        result

      :pending ->
        case process_next_credit_cap(binding_id, target_op_id: target_op_id) do
          {:advanced, ^target_op_id, result} ->
            result

          {:advanced, _earlier_op_id, _earlier_result} ->
            do_settle_credit_cap_aggregate(binding_id, target_op_id, steps_left - 1)

          {:transient, _op_id, reason} ->
            case lookup_settled_credit_cap_result(binding_id, target_op_id) do
              {:settled, result} -> result
              :pending -> {:error, {:transient, reason}}
            end

          :empty ->
            case lookup_settled_credit_cap_result(binding_id, target_op_id) do
              {:settled, result} -> result
              :pending -> {:error, {:transient, :credit_cap_not_settled}}
            end
        end
    end
  end

  defp do_settle_pending_credit_caps(binding_id, 0) do
    if has_uncommitted_pending_credit_caps?(binding_id),
      do: {:error, {:transient, :credit_cap_queue_busy}},
      else: :ok
  end

  defp do_settle_pending_credit_caps(binding_id, steps_left) do
    case process_next_credit_cap(binding_id, uncommitted_only: true) do
      {:advanced, _op_id, _result} ->
        do_settle_pending_credit_caps(binding_id, steps_left - 1)

      :empty ->
        :ok

      {:transient, op_id, reason} ->
        if is_binary(op_id) and credit_cap_billing_committed?(binding_id, op_id) do
          do_settle_pending_credit_caps(binding_id, steps_left - 1)
        else
          if has_uncommitted_pending_credit_caps?(binding_id),
            do: {:error, {:transient, reason}},
            else: :ok
        end
    end
  end

  defp credit_cap_billing_committed?(binding_id, op_id) do
    from(r in ReconcileOutbox,
      where:
        r.aggregate == @credit_cap_aggregate and r.aggregate_id == ^binding_id and
          r.op == @credit_cap_op and fragment("?->>'op_id' = ?", r.payload, ^op_id) and
          fragment("COALESCE((?->>'billing_committed')::boolean, false) = true", r.payload)
    )
    |> Repo.exists?()
  end

  defp current_billing_cap_updated_at_us(org_id, user_id, binding_id, binding_version) do
    try do
      case Ecto.Adapters.SQL.query(
             BillingCore.Repo,
             """
             SELECT updated_at
             FROM team_workspace_member_caps
             WHERE org_id = $1 AND bft_user_id = $2 AND binding_id = $3 AND binding_version = $4
             LIMIT 1
             """,
             [org_id, user_id, binding_id, binding_version]
           ) do
        {:ok, %{rows: [[updated_at]]}} ->
          {:ok, datetime_to_unix_us(updated_at) || 0}

        {:ok, %{rows: []}} ->
          {:ok, 0}

        {:error, reason} ->
          {:error, {:billing_probe_error, reason}}
      end
    rescue
      e -> {:error, {:billing_probe_exception, e.__struct__}}
    catch
      kind, reason -> {:error, {:billing_probe_exit, {kind, reason}}}
    end
  end

  defp has_uncommitted_pending_credit_caps?(binding_id) do
    from(r in ReconcileOutbox,
      where:
        r.aggregate == @credit_cap_aggregate and r.aggregate_id == ^binding_id and
          r.op == @credit_cap_op and r.status == "pending" and
          fragment("COALESCE((?->>'billing_committed')::boolean, false) = false", r.payload)
    )
    |> Repo.exists?()
  end

  defp process_next_credit_cap(binding_id, opts) do
    Process.delete(@credit_cap_inflight_key)

    tx_result =
      try do
        Repo.transaction(fn ->
          Repo.query!("SELECT pg_advisory_xact_lock(hashtext('bft_credit_cap:' || $1))", [
            binding_id
          ])

          head = select_next_credit_cap_row(binding_id, opts)

          case head do
            nil -> :empty
            %ReconcileOutbox{} = row -> apply_credit_cap_row_in_tx(row)
          end
        end)
      rescue
        e ->
          case Process.get(@credit_cap_inflight_key) do
            {row_id, op_id, committed_cap} ->
              {:exception, row_id, op_id, {:credit_cap_tx_exception, e.__struct__}, committed_cap}

            _ ->
              {:exception, nil, nil, {:credit_cap_tx_exception, e.__struct__}, nil}
          end
      catch
        kind, reason ->
          case Process.get(@credit_cap_inflight_key) do
            {row_id, op_id, committed_cap} ->
              {:exception, row_id, op_id, {:credit_cap_tx_exit, {kind, reason}}, committed_cap}

            _ ->
              {:exception, nil, nil, {:credit_cap_tx_exit, {kind, reason}}, nil}
          end
      after
        Process.delete(@credit_cap_inflight_key)
      end

    case tx_result do
      {:ok, outcome} ->
        outcome

      {:exception, row_id, op_id, reason, committed_cap} ->
        if is_binary(row_id), do: defer_credit_cap_row_by_id(row_id, reason, committed_cap)
        {:transient, op_id, reason}

      {:error, reason} ->
        {:transient, nil, reason}
    end
  end

  defp select_next_credit_cap_row(binding_id, opts) do
    base =
      from(r in ReconcileOutbox,
        where:
          r.aggregate == @credit_cap_aggregate and r.aggregate_id == ^binding_id and
            r.op == @credit_cap_op and r.status == "pending",
        order_by: [
          asc: fragment("COALESCE((?->>'seq')::bigint, 0)", r.payload),
          asc: r.created_at,
          asc: r.id
        ],
        limit: 1
      )

    query =
      cond do
        Keyword.get(opts, :uncommitted_only, false) ->
          from(r in base,
            where:
              fragment("COALESCE((?->>'billing_committed')::boolean, false) = false", r.payload)
          )

        is_binary(opts[:row_id]) ->
          target_row_id = opts[:row_id]

          from(r in base,
            where:
              fragment("COALESCE((?->>'billing_committed')::boolean, false) = false", r.payload) or
                r.id == ^target_row_id
          )

        is_binary(opts[:target_op_id]) ->
          target_op_id = opts[:target_op_id]

          from(r in base,
            where:
              fragment("COALESCE((?->>'billing_committed')::boolean, false) = false", r.payload) or
                fragment("?->>'op_id' = ?", r.payload, ^target_op_id)
          )

        true ->
          base
      end

    Repo.one(query)
  end

  defp apply_credit_cap_row_in_tx(%ReconcileOutbox{} = row) do
    payload = row.payload || %{}
    op_id = payload["op_id"]
    org_id = payload["org_id"]
    user_id = payload["user_id"]

    if is_binary(op_id) and is_binary(org_id) and is_binary(user_id) do
      cap_opts =
        if payload["reset_to_default"] == true do
          [reset_to_default: true, actor_user_id: payload["actor_user_id"]]
        else
          [cap_credits: payload["cap_credits"], actor_user_id: payload["actor_user_id"]]
        end

      audit_opts = [
        audit: payload["audit"] == true,
        actor_user_id: payload["actor_user_id"],
        actor_label: payload["actor_label"],
        audit_metadata: payload["audit_metadata"],
        request_id: op_id
      ]

      if payload["billing_committed"] == true do
        updated_cap = %{
          cap_credits: Map.get(payload, "resolved_cap_credits", payload["cap_credits"]),
          cap_is_custom:
            Map.get(payload, "resolved_cap_is_custom", payload["reset_to_default"] != true)
        }

        Process.put(@credit_cap_inflight_key, {row.id, op_id, updated_cap})

        finish_credit_cap_audit_in_tx(
          row,
          org_id,
          user_id,
          op_id,
          updated_cap,
          cap_opts,
          audit_opts
        )
      else
        Process.put(@credit_cap_inflight_key, {row.id, op_id, nil})
        expected_version = payload["binding_version"]
        commit_at_us = payload["commit_at_us"]

        case detect_billing_committed_cap(
               org_id,
               user_id,
               row.aggregate_id,
               expected_version,
               commit_at_us
             ) do
          {:committed, updated_cap} ->
            Process.put(@credit_cap_inflight_key, {row.id, op_id, updated_cap})

            finish_credit_cap_audit_in_tx(
              row,
              org_id,
              user_id,
              op_id,
              updated_cap,
              cap_opts,
              audit_opts
            )

          {:transient, probe_reason} ->
            defer_credit_cap_row(row, probe_reason)
            {:transient, op_id, probe_reason}

          :not_committed ->
            case Repo.get(OrgMemberCommaBinding, row.aggregate_id) do
              %OrgMemberCommaBinding{status: "active", binding_version: ^expected_version} ->
                billing_cap_opts =
                  if is_integer(commit_at_us) do
                    Keyword.put(cap_opts, :at, DateTime.from_unix!(commit_at_us, :microsecond))
                  else
                    cap_opts
                  end

                billing_result =
                  try do
                    TeamWorkspacePools.update_member_cap(org_id, user_id, billing_cap_opts)
                  rescue
                    e -> {:error, {:billing_exception, e.__struct__}}
                  catch
                    kind, reason -> {:error, {:billing_exit, {kind, reason}}}
                  end

                case billing_result do
                  {:ok, updated_cap} ->
                    Process.put(@credit_cap_inflight_key, {row.id, op_id, updated_cap})

                    finish_credit_cap_audit_in_tx(
                      row,
                      org_id,
                      user_id,
                      op_id,
                      updated_cap,
                      cap_opts,
                      audit_opts
                    )

                  {:error, perm_reason} when perm_reason in [:not_found, :invalid_cap] ->
                    mark_credit_cap_row(row, "failed", inspect(perm_reason))
                    {:advanced, op_id, {:error, perm_reason}}

                  {:error, transient_reason} ->
                    defer_credit_cap_row(row, transient_reason)
                    {:transient, op_id, transient_reason}
                end

              _stale_or_inactive ->
                mark_credit_cap_row(row, "failed", ":stale_binding_version")
                {:advanced, op_id, {:error, :stale_binding_version}}
            end
        end
      end
    else
      mark_credit_cap_row(row, "failed", "invalid_credit_cap_payload")
      {:advanced, op_id, {:error, :invalid_credit_cap_payload}}
    end
  end

  defp detect_billing_committed_cap(org_id, user_id, binding_id, binding_version, commit_at_us)
       when is_binary(org_id) and is_binary(user_id) and is_binary(binding_id) and
              is_integer(binding_version) and is_integer(commit_at_us) do
    try do
      case Ecto.Adapters.SQL.query(
             BillingCore.Repo,
             """
             SELECT cap_credits, cap_is_custom, updated_at
             FROM team_workspace_member_caps
             WHERE org_id = $1 AND bft_user_id = $2 AND binding_id = $3 AND binding_version = $4
             LIMIT 1
             """,
             [org_id, user_id, binding_id, binding_version]
           ) do
        {:ok, %{rows: [[cap_credits, cap_is_custom, updated_at]]}} ->
          if datetime_to_unix_us(updated_at) == commit_at_us do
            {:committed,
             %{
               cap_credits: normalize_billing_int(cap_credits),
               cap_is_custom: cap_is_custom == true
             }}
          else
            :not_committed
          end

        {:ok, %{rows: []}} ->
          :not_committed

        {:error, reason} ->
          {:transient, {:billing_probe_error, reason}}
      end
    rescue
      e -> {:transient, {:billing_probe_exception, e.__struct__}}
    catch
      kind, reason -> {:transient, {:billing_probe_exit, {kind, reason}}}
    end
  end

  defp detect_billing_committed_cap(_, _, _, _, _), do: :not_committed

  defp datetime_to_unix_us(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)

  defp datetime_to_unix_us(%NaiveDateTime{} = ndt) do
    ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond)
  end

  defp datetime_to_unix_us(_), do: nil

  defp normalize_billing_int(v) when is_integer(v), do: v
  defp normalize_billing_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp normalize_billing_int(v), do: v

  defp finish_credit_cap_audit_in_tx(
         row,
         org_id,
         user_id,
         op_id,
         updated_cap,
         cap_opts,
         audit_opts
       ) do
    Repo.query!("SAVEPOINT bft_credit_cap_audit")

    audit_result =
      try do
        record_credit_cap_audit_dedup(
          org_id,
          user_id,
          op_id,
          updated_cap,
          cap_opts,
          audit_opts
        )
      rescue
        e -> {:error, {:credit_cap_tx_exception, e.__struct__}}
      catch
        kind, reason -> {:error, {:credit_cap_tx_exit, {kind, reason}}}
      end

    case audit_result do
      :ok ->
        Repo.query!("RELEASE SAVEPOINT bft_credit_cap_audit")
        mark_credit_cap_row(row, "done", nil, updated_cap)
        {:advanced, op_id, {:ok, updated_cap}}

      {:error, audit_reason} ->
        # Roll back only the audit savepoint so the outer transaction remains
        # healthy and still holds the per-member advisory lock: atomically
        # persist `billing_committed: true`, resolved cap, attempts + 1, and
        # `last_tried_at_ms`.
        Repo.query!("ROLLBACK TO SAVEPOINT bft_credit_cap_audit")
        Repo.query!("RELEASE SAVEPOINT bft_credit_cap_audit")
        defer_credit_cap_row(row, audit_reason, updated_cap)
        {:transient, op_id, audit_reason}
    end
  end

  defp mark_credit_cap_row(%ReconcileOutbox{} = row, status, last_error, updated_cap \\ nil) do
    attrs = %{
      status: status,
      attempts: row.attempts + 1,
      last_error: clamp_error(last_error),
      processed_at: SystemsClock.utc_now()
    }

    attrs =
      if is_map(updated_cap) do
        Map.put(attrs, :payload, maybe_put_billing_committed(row.payload || %{}, updated_cap))
      else
        attrs
      end

    row
    |> ReconcileOutbox.changeset(attrs)
    |> Repo.update!()
  end

  defp defer_credit_cap_row(%ReconcileOutbox{} = row, reason, committed_cap \\ nil) do
    payload = row.payload || %{}

    prev_ms =
      case Map.get(payload, "last_tried_at_ms") do
        v when is_integer(v) -> v
        _ -> 0
      end

    tried_at_ms = max(SystemsClock.system_time(:millisecond), prev_ms + 1)

    updated_payload =
      payload
      |> Map.put("last_tried_at_ms", tried_at_ms)
      |> maybe_put_billing_committed(committed_cap)

    row
    |> ReconcileOutbox.changeset(%{
      status: "pending",
      attempts: row.attempts + 1,
      payload: updated_payload,
      last_error: clamp_error("transient: #{inspect(reason)}")
    })
    |> Repo.update!()
  end

  defp defer_credit_cap_row_by_id(row_id, reason, committed_cap) do
    try do
      Repo.transaction(fn ->
        case from(r in ReconcileOutbox,
               where: r.id == ^row_id and r.status == "pending",
               lock: "FOR UPDATE SKIP LOCKED"
             )
             |> Repo.one() do
          %ReconcileOutbox{} = row -> defer_credit_cap_row(row, reason, committed_cap)
          nil -> :ok
        end
      end)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  defp maybe_put_billing_committed(
         payload,
         %{cap_credits: cap_credits, cap_is_custom: cap_is_custom}
       ) do
    payload
    |> Map.put("billing_committed", true)
    |> Map.put("resolved_cap_credits", cap_credits)
    |> Map.put("resolved_cap_is_custom", cap_is_custom)
  end

  defp maybe_put_billing_committed(payload, _), do: payload

  defp lookup_settled_credit_cap_result(binding_id, target_op_id) do
    row =
      from(r in ReconcileOutbox,
        where:
          r.aggregate == @credit_cap_aggregate and r.aggregate_id == ^binding_id and
            r.op == @credit_cap_op and fragment("?->>'op_id' = ?", r.payload, ^target_op_id),
        limit: 1
      )
      |> Repo.one()

    case row do
      %ReconcileOutbox{status: "done", payload: payload} ->
        payload = payload || %{}

        {:settled,
         {:ok,
          %{
            cap_credits: Map.get(payload, "resolved_cap_credits", payload["cap_credits"]),
            cap_is_custom:
              Map.get(payload, "resolved_cap_is_custom", payload["reset_to_default"] != true)
          }}}

      %ReconcileOutbox{status: "failed", last_error: ":not_found"} ->
        {:settled, {:error, :not_found}}

      %ReconcileOutbox{status: "failed", last_error: ":invalid_cap"} ->
        {:settled, {:error, :invalid_cap}}

      %ReconcileOutbox{status: "failed", last_error: ":stale_binding_version"} ->
        {:settled, {:error, :stale_binding_version}}

      %ReconcileOutbox{status: "failed", last_error: "invalid_credit_cap_payload"} ->
        {:settled, {:error, :invalid_credit_cap_payload}}

      _ ->
        :pending
    end
  end

  defp clamp_error(nil), do: nil
  defp clamp_error(text) when is_binary(text), do: String.slice(text, 0, @last_error_limit)

  defp record_credit_cap_audit_dedup(org_id, user_id, op_id, updated_cap, cap_opts, opts) do
    if audit_enabled?(opts) do
      already_recorded? =
        from(a in AuditLog,
          where:
            a.org_id == ^org_id and a.action == "org_member.credit_cap_updated" and
              a.request_id == ^op_id
        )
        |> Repo.exists?()

      if already_recorded? do
        :ok
      else
        case maybe_record_audit(
               org_id,
               "org_member.credit_cap_updated",
               user_id,
               Keyword.put(opts, :request_id, op_id),
               %{
                 "target_user_id" => user_id,
                 "op_id" => op_id,
                 "cap_credits" => updated_cap.cap_credits,
                 "cap_is_custom" => updated_cap.cap_is_custom,
                 "reset_to_default" => Keyword.get(cap_opts, :reset_to_default, false)
               }
             ) do
          {:ok, _audit} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end
    else
      :ok
    end
  end

  # ---- internal ----

  defp claim_account(_org_id, _user_id, nil), do: :ok

  defp claim_account(org_id, user_id, comma_user_id),
    do: OrgCommaAccounts.claim(org_id, user_id, comma_user_id)

  defp do_bind_in_tx(org, user_id, nil, normalized_email, comma_user_id, now, opts) do
    check_invite_limits_in_tx(org.id, opts)
    initial_status = initial_bind_status(comma_user_id, opts)

    changeset =
      %OrgMemberCommaBinding{}
      |> OrgMemberCommaBinding.changeset(%{
        org_id: org.id,
        user_id: user_id,
        comma_email: normalized_email,
        comma_user_id: comma_user_id,
        binding_version: 1,
        status: initial_status,
        bound_by_user_id: Keyword.get(opts, :actor_user_id),
        bound_at: now,
        initial_cap_credits: Keyword.get(opts, :initial_cap_credits)
      })

    with {:ok, binding} <- Repo.insert(changeset),
         {:ok, _audit} <-
           maybe_record_audit(org.id, "org_member.comma_bound", user_id, opts, %{
             "target_user_id" => user_id,
             "binding_id" => binding.id,
             "binding_version" => binding.binding_version,
             "status" => binding.status
           }),
         {:ok, _invite} <- enqueue_invite_in_tx(binding, "invite") do
      {:bound, binding, nil}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp do_bind_in_tx(
         org,
         user_id,
         %OrgMemberCommaBinding{} = existing,
         normalized_email,
         comma_user_id,
         now,
         opts
       ) do
    same_email? = existing.comma_email == normalized_email

    active_like? =
      existing.status in ["pending_signup", "pending_acceptance", "provisioning", "active"]

    if same_email? and active_like? and
         (is_nil(comma_user_id) or existing.comma_user_id == comma_user_id) do
      if pending_sync_exists?(existing.id) do
        {:pending_sync, existing}
      else
        {:unchanged, existing}
      end
    else
      check_invite_limits_in_tx(org.id, opts)

      needs_old_suspend? =
        existing.status in ["active", "provisioning", "pending_acceptance"] and
          (is_binary(existing.team_workspace_id) or is_binary(existing.comma_user_id))

      {suspend_info, new_version} =
        if needs_old_suspend? do
          suspend_version = existing.binding_version + 1

          suspend_params = %{
            binding_id: existing.id,
            binding_version: suspend_version,
            revoked_from_version: existing.binding_version,
            org_id: org.id,
            bft_user_id: user_id,
            target_workspace_id: existing.team_workspace_id,
            target_comma_user_id: existing.comma_user_id,
            op: "suspend",
            idempotency_key: "bft:suspend:#{existing.id}:v#{suspend_version}"
          }

          case TeamWorkspaceSync.enqueue_suspend(suspend_params) do
            {:ok, outbox_row} -> {{outbox_row, suspend_params}, suspend_version + 1}
            {:error, reason} -> Repo.rollback(reason)
          end
        else
          {nil, existing.binding_version + 1}
        end

      new_status = initial_bind_status(comma_user_id, opts)

      changeset =
        existing
        |> OrgMemberCommaBinding.changeset(%{
          comma_email: normalized_email,
          comma_user_id: comma_user_id,
          team_workspace_id: nil,
          team_billing_account_id: nil,
          binding_version: new_version,
          status: new_status,
          bound_by_user_id: Keyword.get(opts, :actor_user_id),
          bound_at: now,
          accepted_at: nil,
          revoked_at: nil,
          initial_cap_credits: Keyword.get(opts, :initial_cap_credits)
        })

      with {:ok, updated} <- Repo.update(changeset),
           {:ok, _audit} <-
             maybe_record_audit(org.id, "org_member.comma_bound", user_id, opts, %{
               "target_user_id" => user_id,
               "binding_id" => updated.id,
               "binding_version" => updated.binding_version,
               "status" => updated.status,
               "rebound" => needs_old_suspend?
             }),
           {:ok, _invite} <- enqueue_invite_in_tx(updated, "invite") do
        if needs_old_suspend?,
          do: {:rebound, updated, suspend_info},
          else: {:bound, updated, nil}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end
  end

  defp revoke_binding_in_tx(org_id, %OrgMemberCommaBinding{} = binding, target_status, now, opts) do
    new_version = binding.binding_version + 1

    changeset =
      binding
      |> OrgMemberCommaBinding.changeset(%{
        status: target_status,
        binding_version: new_version,
        revoked_at: now
      })

    suspend_params = %{
      binding_id: binding.id,
      binding_version: new_version,
      revoked_from_version: binding.binding_version,
      org_id: org_id,
      bft_user_id: binding.user_id,
      target_workspace_id: binding.team_workspace_id,
      target_comma_user_id: binding.comma_user_id,
      op: "suspend",
      idempotency_key: "bft:suspend:#{binding.id}:v#{new_version}"
    }

    with {:ok, updated} <- Repo.update(changeset),
         {:ok, outbox_row} <- TeamWorkspaceSync.enqueue_suspend(suspend_params),
         {:ok, _audit} <-
           maybe_record_audit(
             org_id,
             Keyword.get(opts, :audit_action, "org_member.comma_unbound"),
             binding.user_id,
             opts,
             %{
               "target_user_id" => binding.user_id,
               "binding_id" => updated.id,
               "binding_version" => updated.binding_version,
               "status" => updated.status
             }
           ) do
      {updated, outbox_row, suspend_params}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp check_invite_limits_in_tx(org_id, opts) do
    case TeamWorkspaceInvites.check_send_limits(org_id, Keyword.get(opts, :actor_user_id)) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # A new invitation starts the binding's resend cooldown.
  defp enqueue_invite_in_tx(%OrgMemberCommaBinding{} = binding, "invite") do
    :ok = TeamWorkspaceInvites.check_cooldown(binding.id, :start)
    TeamWorkspaceInvites.enqueue_in_tx(binding, "invite")
  end

  defp lock_pending_binding(org_id, user_id) do
    from(b in OrgMemberCommaBinding,
      where: b.org_id == ^org_id and b.user_id == ^user_id,
      lock: "FOR UPDATE"
    )
    |> Repo.one()
    |> case do
      nil ->
        Repo.rollback(:not_found)

      %OrgMemberCommaBinding{status: status} = binding ->
        if status in TeamWorkspaceInvites.pending_statuses(),
          do: binding,
          else: Repo.rollback(:not_pending)
    end
  end

  defp initial_bind_status(comma_user_id, opts) do
    case Keyword.get(opts, :initial_status) do
      status when status in ["pending_signup", "pending_acceptance"] ->
        status

      _ ->
        if is_binary(comma_user_id) and comma_user_id != "",
          do: "pending_acceptance",
          else: "pending_signup"
    end
  end

  defp validate_email(email) when is_binary(email) do
    if Regex.match?(@email_pattern, email), do: :ok, else: {:error, :invalid_email}
  end

  defp validate_email(_), do: {:error, :invalid_email}

  defp require_org_member(org_id, user_id) do
    case Memberships.org_role(org_id, user_id) do
      {:ok, role} -> {:ok, role}
      {:error, :not_found} -> {:error, :member_not_found}
    end
  end

  # Read under the org row lock: an active organization, a member of it, and
  # an active user.
  defp require_bindable_member(org_id, user_id) do
    from(m in OrgMembership,
      join: o in Organization,
      on: o.id == m.org_id,
      join: u in User,
      on: u.id == m.user_id,
      where: m.org_id == ^org_id and m.user_id == ^user_id,
      select: {m.role, o.status, u.status}
    )
    |> Repo.one()
    |> case do
      {role, "active", "active"} -> {:ok, role}
      {_role, "active", _user_status} -> {:error, :member_inactive}
      {_role, _org_status, _user_status} -> {:error, :org_inactive}
      nil -> {:error, :member_not_found}
    end
  end

  defp parse_cap_params(params, opts) do
    actor_user_id = Keyword.get(opts, :actor_user_id)
    reset? = params["reset_to_default"] == true or params[:reset_to_default] == true
    raw_credits = Map.get(params, "cap_credits", Map.get(params, :cap_credits))
    raw_usd = Map.get(params, "cap_usd", Map.get(params, :cap_usd))

    cond do
      reset? ->
        {:ok, [reset_to_default: true, actor_user_id: actor_user_id]}

      not is_nil(raw_credits) ->
        case parse_non_neg_int(raw_credits) do
          {:ok, credits} -> {:ok, [cap_credits: credits, actor_user_id: actor_user_id]}
          :error -> {:error, :invalid_cap}
        end

      not is_nil(raw_usd) ->
        case parse_non_neg_usd(raw_usd) do
          {:ok, credits} -> {:ok, [cap_credits: credits, actor_user_id: actor_user_id]}
          :error -> {:error, :invalid_cap}
        end

      true ->
        {:error, :invalid_cap}
    end
  end

  defp parse_non_neg_int(v) when is_integer(v) and v >= 0 and v <= @max_cap_credits, do: {:ok, v}

  defp parse_non_neg_int(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {int, ""} when int >= 0 and int <= @max_cap_credits -> {:ok, int}
      _ -> :error
    end
  end

  defp parse_non_neg_int(_), do: :error

  defp pending_sync_exists?(binding_id) when is_binary(binding_id) do
    from(r in ReconcileOutbox,
      where:
        r.aggregate == "team_workspace_binding" and r.aggregate_id == ^binding_id and
          r.op == "team_workspace_sync" and r.status == "pending"
    )
    |> Repo.exists?()
  end

  defp parse_non_neg_usd(v) when is_integer(v) and v >= 0 do
    scale_usd_decimal(Decimal.new(v))
  end

  defp parse_non_neg_usd(v) when is_float(v) and v >= 0.0 do
    try do
      scale_usd_decimal(Decimal.from_float(v))
    rescue
      _ -> :error
    end
  end

  defp parse_non_neg_usd(v) when is_binary(v) do
    trimmed = String.trim(v)

    if trimmed != "" and byte_size(trimmed) <= @max_usd_str_len do
      case Decimal.parse(trimmed) do
        {%Decimal{coef: coef, exp: exp} = dec, ""}
        when is_integer(coef) and is_integer(exp) and abs(exp) <= @max_usd_exp ->
          scale_usd_decimal(dec)

        _ ->
          :error
      end
    else
      :error
    end
  end

  defp parse_non_neg_usd(_), do: :error

  defp scale_usd_decimal(%Decimal{} = dec) do
    if Decimal.compare(dec, Decimal.new(0)) in [:eq, :gt] and
         Decimal.compare(dec, @max_cap_usd_decimal) in [:eq, :lt] do
      credits =
        dec
        |> Decimal.mult(Decimal.new(@credits_per_usd))
        |> Decimal.round(0, :half_up)
        |> Decimal.to_integer()

      if credits >= 0 and credits <= @max_cap_credits, do: {:ok, credits}, else: :error
    else
      :error
    end
  end

  defp maybe_record_audit(org_id, action, user_id, opts, metadata) do
    if audit_enabled?(opts) do
      audit_attrs = %{
        org_id: org_id,
        actor_user_id: Keyword.get(opts, :actor_user_id),
        actor_label: Keyword.get(opts, :actor_label),
        action: action,
        resource_type: "org_member",
        resource_id: user_id,
        resource_label: "Org member #{String.slice(user_id, 0, 8)}",
        result: "ok",
        request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
        # The row's own facts win: its `binding_id` is the target binding.
        metadata: Map.merge(caller_audit_metadata(opts), metadata),
        redacted_diff: %{}
      }

      recorder =
        SystemsRuntime.get_env(
          :bridge_for_teams_core,
          :team_workspace_audit_recorder,
          &Observability.record_audit/1
        )

      recorder.(audit_attrs)
    else
      {:ok, nil}
    end
  end

  # Caller facts stamped on every row, e.g. `TeamWorkspaceAdminAuth.audit_opts/1`.
  defp caller_audit_metadata(opts) do
    case Keyword.get(opts, :audit_metadata) do
      %{} = metadata -> metadata
      _ -> %{}
    end
  end

  defp audit_enabled?(opts) do
    Keyword.get(opts, :audit, false) ||
      is_binary(Keyword.get(opts, :actor_user_id)) ||
      is_binary(Keyword.get(opts, :actor_label))
  end

  defp trim_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_or_nil(_), do: nil
end
