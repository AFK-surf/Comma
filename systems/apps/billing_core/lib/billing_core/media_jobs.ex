defmodule BillingCore.MediaJobs do
  @moduledoc """
  Holds credits for one paid media job from its start to its end.

  A job is `reserved`, then `submitted` once the provider has accepted it, and
  ends `succeeded` or `failed`. `billing_media_jobs` records which grants hold
  how many credits for it, and `credit_grants.held_credits` is the sum of the
  holds on a grant. Everything else spends `remaining_credits - held_credits`
  and never reads this table.

  A hold is not a charge: it writes no ledger row and starts no top-up. Success
  releases the hold and charges the real usage through
  `BillingCore.RepoCharges`, first from the grants that held it, even if they
  were revoked, suspended, or expired since. Usage and price are those of the
  time the job was reserved. Failure only releases the hold.

  The hold covers every usage up to the job's `list_credits`, whatever the
  account's rounding remainder is when the job settles. That usage is never
  paid by other grants and never becomes grace.

  `lease_expires_at` and `deadline_at` are independent. An expired lease lets
  another worker take the job over and ask the provider for its result
  (`claim_expired_leases/1`); it never releases credits. The deadline ends the
  job as `failed`: at the next `expire_overdue/1`, or at a submission or a
  settlement that comes first.

  Lock order: `billing_media_jobs` row -> the locks of `BillingCore.RepoCharges`
  in its order (source key, accounts, `credit_grants` in settlement order).
  """

  alias BillingCore.{RepoCharges, TeamWorkspacePools}
  alias BillingCore.Entitlements.Policy

  @default_lease_seconds 300
  @grant_page_size 512
  @default_sweep_limit 100

  @columns ~w(id billing_account_id payer_billing_account_id idempotency_key status
              resource_kind provider sku catalog_model channel list_credits reserved_credits
              allocations
              provider_job_id lease_expires_at deadline_at settled_credits failure_reason
              inserted_at updated_at)a
  @returning Enum.map_join(@columns, ", ", &Atom.to_string/1)

  @resource ~w(resource_kind provider sku catalog_model channel)a

  # What a retry with the same idempotency key must repeat.
  @identity [:list_credits | @resource]

  @type job :: %{required(atom()) => term()}

  @doc """
  Holds the credits that `list_credits` of usage can cost and creates the job.

  Requires `:billing_account_id`, `:idempotency_key`, `:resource_kind`,
  `:provider`, `:sku`, `:list_credits` (the upper bound at list price, before
  any grant multiplier), and `:deadline_at`. Optional: `:catalog_model`,
  `:channel`, `:lease_seconds`.

  A retry with the same key returns the first job with `idempotent: true` and
  holds nothing more. Either the whole amount is held or nothing is. A new job
  whose deadline has passed is refused with `:deadline_exceeded`.
  """
  @spec acquire(map()) :: {:ok, job()} | {:error, term()}
  def acquire(attrs) when is_map(attrs) do
    {repo, sql} = runtime(attrs)
    request = request!(attrs)

    repo.transaction(fn ->
      sql.query!(
        repo,
        "SELECT pg_advisory_xact_lock(hashtext($1), hashtext($2))",
        [request.billing_account_id, "media_job_request:" <> request.idempotency_key]
      )

      case find(repo, sql, request) do
        nil ->
          reserve(repo, sql, request, now(attrs))

        job ->
          if Map.take(job, @identity) == Map.take(request, @identity),
            do: Map.put(job, :idempotent, true),
            else: repo.rollback(:idempotency_conflict)
      end
    end)
  end

  @doc """
  Records that the provider accepted the job and renews its lease.

  Requires `:provider_job_id`. Repeating the call with the same id renews the
  lease again; another id is refused, so one job never pays for two. A job past
  its deadline ends as `failed` instead.
  """
  @spec mark_submitted(String.t(), map()) :: {:ok, job()} | {:error, term()}
  def mark_submitted(job_id, attrs) do
    {repo, sql} = runtime(attrs)
    provider_job_id = required_string!(attrs, :provider_job_id)

    repo.transaction(fn ->
      job = lock_job(repo, sql, job_id)
      now = now(attrs)

      cond do
        job.status in ["succeeded", "failed"] ->
          {:error, closed(job.status)}

        overdue?(job, now) ->
          expire_locked(repo, sql, job, now)

        job.provider_job_id not in [nil, provider_job_id] ->
          {:error, :provider_job_conflict}

        true ->
          submitted =
            update_job!(
              repo,
              sql,
              job_id,
              "status = 'submitted', provider_job_id = $3, lease_expires_at = $4",
              now,
              [provider_job_id, lease_end(attrs, now)]
            )

          {:ok, Map.put(submitted, :idempotent, job.status == "submitted")}
      end
    end)
    |> unwrap()
  end

  @doc """
  Ends the job as `succeeded` and charges its real usage.

  `attrs` holds the usage as `BillingCore.RepoCharges.charge_meter_event/1`
  takes it (`:meter_components`, or `:quantity`, `:component`, and
  `:meter_unit`) and its attribution. The job decides the account, resource,
  channel, time, and source key. Usage above the hold is charged as ordinary
  usage. A repeated call charges nothing more. A job past its deadline is not
  charged: it ends as `failed`.

  A `reserved` job can settle too: a provider that answers at once has no job id.
  """
  @spec settle(String.t(), map()) :: {:ok, job()} | {:error, term()}
  def settle(job_id, attrs) do
    {repo, sql} = runtime(attrs)

    with {:ok, job} <- get(job_id, attrs),
         {:ok, charge} <-
           attrs
           |> Map.merge(Map.take(job, [:billing_account_id | @resource]))
           |> Map.merge(%{
             repo: repo,
             sql_runner: sql,
             now: attrs[:now],
             media_job_id: job_id,
             source_key: source_key(job_id),
             metered_at: job.inserted_at,
             ensure_account: false
           })
           |> RepoCharges.charge_meter_event(),
         {:ok, job} <- get(job_id, attrs) do
      {:ok, Map.put(job, :idempotent, charge[:idempotent] == true)}
    end
  end

  @doc "Ends the job as `failed` and releases its credits. It writes no ledger row."
  @spec fail(String.t(), map()) :: {:ok, job()} | {:error, term()}
  def fail(job_id, attrs \\ %{}) do
    {repo, sql} = runtime(attrs)

    repo.transaction(fn ->
      case lock_job(repo, sql, job_id) do
        %{status: "failed"} = job ->
          Map.put(job, :idempotent, true)

        %{status: "succeeded"} ->
          repo.rollback(closed("succeeded"))

        job ->
          repo
          |> fail_locked(sql, job, now(attrs), to_string(attrs[:reason] || "failed"))
          |> Map.put(:idempotent, false)
      end
    end)
  end

  # One result, whether the sweeper or this call ended the job. It is a value and
  # not a rollback, so that the release commits.
  defp expire_locked(repo, sql, job, now) do
    fail_locked(repo, sql, job, now, "deadline_exceeded")
    {:error, closed("failed")}
  end

  defp fail_locked(repo, sql, job, now, reason) do
    held = release_holds(repo, sql, job, now)
    TeamWorkspacePools.reconcile_released_holds!(repo, held)
    if job.allocations != [], do: project_balance(repo, sql, job, now)
    update_job!(repo, sql, job.id, "status = 'failed', failure_reason = $3", now, [reason])
  end

  defp overdue?(%{deadline_at: deadline_at}, now), do: DateTime.compare(deadline_at, now) != :gt

  @doc "Ends a job that its owner stopped (`fail/2`)."
  @spec cancel(String.t(), map()) :: {:ok, job()} | {:error, term()}
  def cancel(job_id, attrs \\ %{}), do: fail(job_id, Map.put_new(attrs, :reason, "cancelled"))

  @spec get(String.t(), map()) :: {:ok, job()} | {:error, :media_job_not_found}
  def get(job_id, attrs \\ %{}) do
    {repo, sql} = runtime(attrs)

    case sql.query!(repo, "SELECT #{@returning} FROM billing_media_jobs WHERE id = $1", [job_id]).rows do
      [row] -> {:ok, to_job(row)}
      [] -> {:error, :media_job_not_found}
    end
  end

  @doc """
  Gives the caller the open jobs whose lease ended and whose deadline did not.

  The caller renews the lease by claiming, asks the provider for the result,
  and then settles or fails the job. A claim changes no status and no credits.
  Two workers never claim the same lease.
  """
  @spec claim_expired_leases(map()) :: {:ok, [job()]}
  def claim_expired_leases(attrs \\ %{}) do
    {repo, sql} = runtime(attrs)
    now = now(attrs)

    rows =
      sql.query!(
        repo,
        """
        UPDATE billing_media_jobs
        SET lease_expires_at = $2, updated_at = $1
        WHERE id IN (
          SELECT id FROM billing_media_jobs
          WHERE status IN ('reserved', 'submitted')
            AND lease_expires_at <= $1 AND deadline_at > $1
          ORDER BY lease_expires_at, id
          LIMIT $3
          FOR UPDATE SKIP LOCKED
        )
        RETURNING #{@returning}
        """,
        [now, lease_end(attrs, now), attrs[:limit] || @default_sweep_limit]
      ).rows

    {:ok, Enum.map(rows, &to_job/1)}
  end

  @doc """
  Fails open jobs past their deadline, each in its own transaction, and returns
  how many ended and how many could not be ended. A job that settles first stays
  `succeeded`.
  """
  @spec expire_overdue(map()) :: %{expired: non_neg_integer(), failed: non_neg_integer()}
  def expire_overdue(attrs \\ %{}) do
    {repo, sql} = runtime(attrs)
    now = now(attrs)

    sql.query!(
      repo,
      """
      SELECT id FROM billing_media_jobs
      WHERE status IN ('reserved', 'submitted') AND deadline_at <= $1
      ORDER BY deadline_at, id
      LIMIT $2
      """,
      [now, attrs[:limit] || @default_sweep_limit]
    ).rows
    |> Enum.reduce(%{expired: 0, failed: 0}, fn [id], summary ->
      case expire(id, Map.merge(attrs, %{now: now, reason: "deadline_exceeded"})) do
        {:ok, %{idempotent: false}} -> Map.update!(summary, :expired, &(&1 + 1))
        {:ok, _already_failed} -> summary
        {:error, :media_job_succeeded} -> summary
        {:error, _reason} -> Map.update!(summary, :failed, &(&1 + 1))
      end
    end)
  end

  # One job that cannot be ended must not keep the later ones held.
  defp expire(id, attrs) do
    fail(id, attrs)
  rescue
    exception -> {:error, exception}
  end

  @doc false
  # Runs `charge` for a job inside the transaction of `RepoCharges`, so that the
  # release, the ledger row, and the job's end commit together.
  def settle_in_transaction(repo, sql, %{media_job_id: job_id} = event, charge) do
    job = lock_job(repo, sql, job_id)
    now = now(event)

    cond do
      job.status == "succeeded" ->
        {:ok, %{idempotent: true}}

      job.status == "failed" ->
        {:error, closed("failed")}

      overdue?(job, now) ->
        expire_locked(repo, sql, job, now)

      true ->
        # A charge takes this lock before its accounts. The release locks the
        # accounts, so it must come second here too.
        RepoCharges.lock_idempotency_key(repo, sql, event)
        held = release_holds(repo, sql, job, now)

        result =
          event
          |> Map.drop([:media_job_id, :now])
          |> Map.put(:held_grants, held)
          |> charge.()

        # `charge` did this already if it reached the grants.
        TeamWorkspacePools.reconcile_released_holds!(repo, held)

        # The payer's balance now lacks the hold. A charge that another account
        # paid, or that cost nothing, did not write this projection.
        if job.allocations != [], do: project_balance(repo, sql, job, now)

        update_job!(repo, sql, job_id, "status = 'succeeded', settled_credits = $3", now, [
          charged_credits(result)
        ])

        result
    end
  end

  defp charged_credits({:ok, charge}), do: charge.charged_credits
  defp charged_credits({_outcome, charge, _event}), do: charge.charged_credits

  defp reserve(repo, sql, request, now) do
    if overdue?(request, now), do: repo.rollback(:deadline_exceeded)
    event = Map.put(request, :metered_at, now)

    {payer, allocations} =
      case payer(repo, sql, event) do
        {:unlimited, account} ->
          {account, []}

        {:metered, account} ->
          {account, hold(repo, sql, event, account, {:at_most, request.list_credits, 1})}
      end

    reserved = allocations |> Enum.map(& &1["credits"]) |> Enum.sum()

    [row] =
      sql.query!(
        repo,
        """
        INSERT INTO billing_media_jobs (
          id, billing_account_id, payer_billing_account_id, idempotency_key, status,
          resource_kind, provider, sku, catalog_model, channel, list_credits,
          reserved_credits, allocations, lease_expires_at, deadline_at, inserted_at, updated_at
        ) VALUES ($1, $2, $3, $4, 'reserved', $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $15)
        RETURNING #{@returning}
        """,
        [
          id(),
          request.billing_account_id,
          payer,
          request.idempotency_key,
          request.resource_kind,
          request.provider,
          request.sku,
          request.catalog_model,
          request.channel,
          request.list_credits,
          reserved,
          allocations,
          lease_end(request, now),
          request.deadline_at,
          now
        ]
      ).rows

    job = to_job(row)
    if allocations != [], do: project_balance(repo, sql, job, now)
    Map.put(job, :idempotent, false)
  end

  # Whose grants pay, as `RepoCharges` decides it, with the account locks taken
  # in its order.
  defp payer(repo, sql, %{billing_account_id: account} = event) do
    if TeamWorkspacePools.team_workspace_account?(account) do
      pool = member_pool(repo, sql, account, "") || repo.rollback(:account_inactive)
      lock_active_account!(repo, sql, pool)

      # Read again under the lock: a suspension or a new pool came first.
      if member_pool(repo, sql, account, "FOR SHARE") != pool,
        do: repo.rollback(:account_inactive)

      {:metered, pool}
    else
      lock_active_account!(repo, sql, account)

      if RepoCharges.active_entitlement(repo, sql, event).mode == :unlimited_metered do
        {:unlimited, account}
      else
        with true <- TeamWorkspacePools.org_account?(account),
             {:ok, %{pool_billing_account_id: pool}} <-
               TeamWorkspacePools.find_shared_org_pool(repo, sql, account) do
          lock_active_account!(repo, sql, pool)
          {:metered, pool}
        else
          _own_grants -> {:metered, account}
        end
      end
    end
  end

  defp member_pool(repo, sql, account, lock) do
    case sql.query!(
           repo,
           """
           SELECT pool_billing_account_id FROM team_workspace_member_caps
           WHERE member_billing_account_id = $1 AND status = 'active'
           #{lock}
           """,
           [account]
         ).rows do
      [[pool]] -> pool
      [] -> nil
    end
  end

  defp lock_active_account!(repo, sql, account) do
    case lock_account(repo, sql, account) do
      "active" -> :ok
      nil -> repo.rollback(:missing_account)
      _status -> repo.rollback(:account_inactive)
    end
  end

  defp lock_account(repo, sql, account) do
    case sql.query!(
           repo,
           "SELECT status FROM billing_accounts WHERE id = $1 FOR NO KEY UPDATE",
           [account]
         ).rows do
      [[status]] -> status
      [] -> nil
    end
  end

  # Holds, grant by grant in settlement order, the most that the job can cost
  # there, or all that the grant has available. The last hold covers the rest. A
  # grant that is held whole leaves the next page's query, so pages need no cursor.
  #
  # `list` is the list price that reaches a grant, as an exact ratio:
  # `:at_most` on the first grant, and `:below` (a bound never reached) after it.
  defp hold(_repo, _sql, _event, _payer, {_bound, 0, _denominator}), do: []

  defp hold(repo, sql, event, payer, list) do
    page =
      sql.query!(
        repo,
        """
        SELECT id, remaining_credits - held_credits, policy_snapshot
        FROM credit_grants
        WHERE billing_account_id = $1
          AND remaining_credits > 0
          AND remaining_credits > held_credits
          AND status = 'active'
          AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
          AND #{BillingCore.Credits.pays_for_sql("$3", event.channel)}
        ORDER BY expires_at NULLS LAST, priority, valid_from, id
        LIMIT #{@grant_page_size}
        FOR UPDATE
        """,
        [payer, event.metered_at, event.resource_kind]
      ).rows

    if page == [], do: repo.rollback(:insufficient_credits)

    {held, list} =
      Enum.reduce_while(page, {[], list}, fn [id, available, policy], {held, list} ->
        {credits, list} = grant_hold(available, multiplier(policy, event), list)

        sql.query!(
          repo,
          "UPDATE credit_grants SET held_credits = held_credits + $2, updated_at = now() WHERE id = $1",
          [id, credits]
        )

        held = [%{"grant_id" => id, "credits" => credits} | held]
        if elem(list, 1) == 0, do: {:halt, {held, list}}, else: {:cont, {held, list}}
      end)

    Enum.reverse(held) ++ hold(repo, sql, event, payer, list)
  end

  # The credits held on one grant and the list price it can leave for the next.
  #
  # The account's rounding remainder when the job settles is unknown but below 1,
  # and the first grant pays it before any usage. So that grant owes at most
  # `floor(remainder + list * multiplier) <= ceil(list * multiplier)`, and if it
  # is spent it pays for more than `(available - 1) / multiplier` of the usage.
  # Later grants owe no remainder, only `floor` of an amount below the bound.
  defp grant_hold(available, {up, down}, {bound, list, denominator}) do
    owed = list * up
    scale = denominator * down
    ceiling = div(owed + scale - 1, scale)

    {needed, paid} =
      case bound do
        :at_most -> {ceiling, available - 1}
        :below -> {max(ceiling - 1, 1), available}
      end

    if needed <= available do
      {needed, {:below, 0, 1}}
    else
      rest = owed - paid * scale
      divisor = Integer.gcd(rest, denominator * up)
      {available, {:below, div(rest, divisor), div(denominator * up, divisor)}}
    end
  end

  defp multiplier(policy, event) do
    case Policy.credit_multiplier(policy, event.resource_kind, event.sku, event.catalog_model,
           channel: event.channel
         ) do
      %Decimal{coef: coefficient, exp: exponent} when exponent >= 0 ->
        {coefficient * Integer.pow(10, exponent), 1}

      %Decimal{coef: coefficient, exp: exponent} ->
        {coefficient, Integer.pow(10, -exponent)}
    end
  end

  # Takes the account locks first, as every charge does, then the grants in the
  # settlement order that `allocations` keeps. Returns what `RepoCharges` and
  # `TeamWorkspacePools.reconcile_released_holds!/2` need to know about the holds.
  defp release_holds(repo, sql, job, now) do
    held = %{
      job_id: job.id,
      payer_id: job.payer_billing_account_id,
      list_credits: job.list_credits,
      allocations: job.allocations,
      reconcile_grant_ids: [],
      now: now
    }

    if job.allocations == [],
      do: held,
      else: %{held | reconcile_grant_ids: release_allocations(repo, sql, job)}
  end

  defp release_allocations(repo, sql, job) do
    member? = TeamWorkspacePools.team_workspace_account?(job.billing_account_id)
    unless member?, do: lock_account(repo, sql, job.billing_account_id)

    if member? or job.payer_billing_account_id != job.billing_account_id,
      do: lock_account(repo, sql, job.payer_billing_account_id)

    Enum.flat_map(job.allocations, fn %{"grant_id" => grant_id, "credits" => credits} ->
      [[reconcile?]] =
        sql.query!(
          repo,
          """
          UPDATE credit_grants
          SET held_credits = held_credits - $2, updated_at = now()
          WHERE id = $1
          RETURNING COALESCE(metadata ? 'reconcile_on_release', false)
          """,
          [grant_id, credits]
        ).rows

      if reconcile?, do: [grant_id], else: []
    end)
  end

  defp project_balance(repo, sql, job, now),
    do: TeamWorkspacePools.recompute_pool_balance!(repo, job.payer_billing_account_id, now, sql)

  defp find(repo, sql, request) do
    case sql.query!(
           repo,
           """
           SELECT #{@returning} FROM billing_media_jobs
           WHERE billing_account_id = $1 AND idempotency_key = $2
           """,
           [request.billing_account_id, request.idempotency_key]
         ).rows do
      [row] -> to_job(row)
      [] -> nil
    end
  end

  defp lock_job(repo, sql, job_id) do
    case sql.query!(
           repo,
           "SELECT #{@returning} FROM billing_media_jobs WHERE id = $1 FOR UPDATE",
           [job_id]
         ).rows do
      [row] -> to_job(row)
      [] -> repo.rollback(:media_job_not_found)
    end
  end

  defp update_job!(repo, sql, job_id, assignments, now, params) do
    [row] =
      sql.query!(
        repo,
        """
        UPDATE billing_media_jobs SET #{assignments}, updated_at = $2
        WHERE id = $1
        RETURNING #{@returning}
        """,
        [job_id, now | params]
      ).rows

    to_job(row)
  end

  defp closed("succeeded"), do: :media_job_succeeded
  defp closed("failed"), do: :media_job_failed

  defp to_job(row), do: @columns |> Enum.zip(row) |> Map.new()

  defp request!(attrs) do
    list_credits = attrs[:list_credits]

    unless is_integer(list_credits) and list_credits >= 0,
      do: raise(ArgumentError, "list_credits must be a nonnegative integer")

    %DateTime{} = deadline_at = attrs[:deadline_at] || raise(ArgumentError, "missing deadline_at")

    ~w(billing_account_id idempotency_key resource_kind provider sku)a
    |> Map.new(&{&1, required_string!(attrs, &1)})
    |> Map.merge(%{
      catalog_model: attrs[:catalog_model],
      channel: attrs[:channel] && to_string(attrs[:channel]),
      list_credits: list_credits,
      deadline_at: deadline_at,
      lease_seconds: attrs[:lease_seconds]
    })
  end

  defp required_string!(attrs, key) do
    case attrs[key] do
      value when value in [nil, ""] -> raise ArgumentError, "missing media job field #{key}"
      value -> to_string(value)
    end
  end

  defp lease_end(attrs, now),
    do: DateTime.add(now, attrs[:lease_seconds] || @default_lease_seconds, :second)

  defp source_key(job_id), do: "media_job:" <> job_id

  defp runtime(attrs) do
    {attrs[:repo] || SystemsRuntime.fetch_env!(:billing_core, :repo),
     attrs[:sql_runner] || Ecto.Adapters.SQL}
  end

  # Read it after the locks: a wait can pass a deadline.
  defp now(attrs), do: attrs[:now] || SystemsClock.utc_now()

  defp unwrap({:ok, result}), do: result
  defp unwrap({:error, _reason} = error), do: error

  defp id,
    do: "media_job_" <> (SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower))
end
