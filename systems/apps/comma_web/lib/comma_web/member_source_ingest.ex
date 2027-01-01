defmodule CommaWeb.MemberSourceIngest do
  @moduledoc """
  Collects one owner's member sources into the member source item pool, then
  queues the pool's consumers when items arrived, changed or still wait.

  Collection reuses the Routine member collector and its official-API reads.
  It runs every 15 minutes, when Routine needs newer items, and when a provider
  trigger signals that one source changed (`CommaWeb.MemberSourceTriggers`).
  """
  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 3,
    unique: [period: :infinity, fields: [:worker, :args], states: :incomplete]

  require Logger
  import Ecto.Query, only: [from: 2]
  alias Comma.Accounts.AuthSession
  alias Comma.{MemberSourceItems, RecommendationDraft, RecommendationMemberSelection}
  alias Comma.Recommendations
  alias Comma.Data.RecommendationProfile
  alias CommaWeb.{HomeMail, MemberSourceTriggers, Proactive, ProactiveCheck, ProactiveWatch}
  alias CommaWeb.{RecommendationRuntime, RecommendationSourceCollector}
  alias SalixIM.{ConversationIds, Conversations, GroupDirectory}

  # Adaptive polling intervals:
  # - Active polling sources: 15 minutes (at most 96 bounded collections/day).
  # - Webhook-backed profiles (all enabled sources have active triggers): 60m fallback.
  # - Billing cooldown active: 2h -> 6h -> 20h (matches ProactiveCheck stepped cooldown;
  #   background ingest and webhook reads skip external API calls until expiry or recovery,
  #   combined with reconnect backoff via `max/2`).
  # - All enabled sources failing with permanent reconnect/identity errors: 1h -> 6h -> 24h.
  # - Zero enabled sources: 24 hours (keeps daily portrait/glossary alive without 96x/day churn).
  @interval_s 15 * 60
  @webhook_interval_s 60 * 60
  @billing_cooldown_interval_s 2 * 60 * 60
  @reconnect_backoff_short_s 60 * 60
  @reconnect_backoff_medium_s 6 * 60 * 60
  @reconnect_backoff_long_s 24 * 60 * 60
  @zero_source_interval_s 24 * 60 * 60
  @zero_source_active_window_s 7 * 24 * 60 * 60
  @signal_max_retries 3
  @signal_lock_ttl_ms 120_000

  def interval_s, do: @interval_s

  # Home entry starts the chain and never a second one: it joins any waiting or
  # running collection. The chain continues while the owner holds the
  # workspace; a later entry restarts a chain that stopped.
  def enqueue(user, session, group) do
    with {:ok, workspace} <- Comma.Workspaces.authorize_group(user, session, group),
         true <- workspace["owner_user_id"] == user["id"] do
      _ = retire_legacy_defaults(user, session, group)

      with {:ok, job} <- insert(%{"group_id" => group, "user_id" => user["id"]}) do
        maybe_wake_after_billing_recovery(workspace, user["id"], group, job)
        :ok
      end
    else
      false -> {:error, :comma_owner_authority_required}
      error -> error
    end
  end

  @doc """
  Pulls a far-out scheduled collection job forward to run now when the member
  enables or reconnects a source in Settings or Plugins.
  """
  def wake(group, owner) when is_binary(group) and is_binary(owner) do
    now = SystemsClock.utc_now()

    {updated, _} =
      from(j in Oban.Job,
        where:
          j.worker == "CommaWeb.MemberSourceIngest" and
            j.state == "scheduled" and
            fragment("? = ?", j.args, ^%{"group_id" => group, "user_id" => owner})
      )
      |> Comma.Repo.update_all(set: [state: "available", scheduled_at: now])

    if updated == 0 do
      revivable? =
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and
              j.state in ["discarded", "cancelled"] and
              fragment("? = ?", j.args, ^%{"group_id" => group, "user_id" => owner}),
          limit: 1
        )
        |> Comma.Repo.exists?()

      if revivable? do
        _ =
          insert(%{"group_id" => group, "user_id" => owner},
            unique: [
              period: :infinity,
              fields: [:worker, :args],
              states: [:available, :scheduled, :executing]
            ]
          )
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  def wake(_group, _owner), do: :ok

  defp maybe_wake_after_billing_recovery(
         workspace,
         owner,
         group,
         %Oban.Job{conflict?: true, state: "scheduled"} = job
       ) do
    now = SystemsClock.utc_now()

    with {:ok, profile} <- Recommendations.get_runtime_profile(workspace["id"], owner),
         {:wake, denial_id} <- billing_recovery_wake_key(profile, workspace, now, job) do
      wake_for_billing_recovery(group, owner, denial_id)
    else
      _ -> :ok
    end
  end

  defp maybe_wake_after_billing_recovery(_workspace, _owner, _group, _job), do: :ok

  defp billing_recovery_wake_key(profile, workspace, now, job) do
    billing_deferred? = match?(%{"billing_cooldown_scheduled" => true}, job.meta)

    recovered_denial_id =
      case job.meta do
        %{"billing_recovered_denial_id" => id} when is_binary(id) and id != "" -> id
        _ -> nil
      end

    with [_ | _] = enabled <- MemberSourceItems.enabled_source_ids(profile),
         false <- all_permanent_reconnect?(enabled, MemberSourceItems.states(profile.id)) do
      case ProactiveCheck.billing_cooldown_state(profile.id, now) do
        %{remaining_s: remaining_s, denial_id: denial_id} when remaining_s > 0 ->
          if recovered_denial_id != denial_id and ProactiveCheck.billing_recovered?(workspace),
            do: {:wake, denial_id},
            else: :skip

        _ ->
          if billing_deferred?, do: {:wake, nil}, else: :skip
      end
    else
      _ -> :skip
    end
  end

  defp wake_for_billing_recovery(group, owner, denial_id) do
    now = SystemsClock.utc_now()
    args = %{"group_id" => group, "user_id" => owner}

    {query, meta} =
      case denial_id do
        id when is_binary(id) ->
          q =
            from(j in Oban.Job,
              where:
                j.worker == "CommaWeb.MemberSourceIngest" and
                  j.state == "scheduled" and
                  fragment("? = ?", j.args, ^args) and
                  fragment("coalesce(?->>'billing_recovered_denial_id', '') != ?", j.meta, ^id)
            )

          {q, %{"billing_cooldown_scheduled" => false, "billing_recovered_denial_id" => id}}

        nil ->
          q =
            from(j in Oban.Job,
              where:
                j.worker == "CommaWeb.MemberSourceIngest" and
                  j.state == "scheduled" and
                  fragment("? = ?", j.args, ^args) and
                  fragment("coalesce(?->>'billing_cooldown_scheduled', 'false') = 'true'", j.meta)
            )

          {q, %{"billing_cooldown_scheduled" => false}}
      end

    from(j in query,
      update: [
        set: [
          state: "available",
          scheduled_at: ^now,
          meta: fragment("coalesce(?, '{}'::jsonb) || ?::jsonb", j.meta, ^meta)
        ]
      ]
    )
    |> Comma.Repo.update_all([])

    :ok
  rescue
    _ -> :ok
  end

  defp retire_legacy_defaults(user, session, group) do
    with {:ok, _workspace, ctx, _home} <- HomeMail.context(user, session, group) do
      ProactiveWatch.retire_defaults(ctx, user["id"])
    else
      _ -> :ok
    end
  end

  @doc """
  Schedules one read of a single source at `at`, after its provider signaled
  a change. A read that already waits for the source absorbs the signal.
  """
  def enqueue_source(profile_id, source_id, at) do
    args = %{"profile_id" => profile_id, "source_id" => source_id}

    case with_signal_lock(profile_id, source_id, fn ->
           now = SystemsClock.utc_now()
           now_ms = DateTime.to_unix(now, :millisecond)

           scheduled_at =
             if Comma.Repo.exists?(active_executing_signal_query(args, now_ms, nil, true)) do
               Enum.max(
                 [at, DateTime.add(now, MemberSourceTriggers.spacing_s(), :second)],
                 DateTime
               )
             else
               at
             end

           insert(args,
             scheduled_at: scheduled_at,
             unique: [
               period: :infinity,
               fields: [:worker, :args],
               states: [:available, :scheduled, :retryable]
             ]
           )
         end) do
      {:ok, result} -> result
      {:error, _} = error -> error
    end
  end

  defp with_signal_lock(profile_id, source_id, fun)
       when is_binary(profile_id) and is_binary(source_id) and is_function(fun, 0) do
    Comma.Repo.transaction(fn ->
      Ecto.Adapters.SQL.query!(
        Comma.Repo,
        "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
        ["member_source_ingest_signal:" <> profile_id <> ":" <> source_id]
      )

      fun.()
    end)
  end

  defp active_executing_signal_query(args, now_ms, exclude_job_id, include_unclaimed?) do
    base =
      from(j in Oban.Job,
        where:
          j.worker == "CommaWeb.MemberSourceIngest" and
            j.state == "executing" and
            fragment("? = ?", j.args, ^args),
        limit: 1
      )

    base =
      if include_unclaimed? do
        legacy_cutoff = DateTime.from_unix!(now_ms - @signal_lock_ttl_ms, :millisecond)

        from(j in base,
          where:
            fragment(
              "(CASE WHEN (?->>'signal_lock_until_ms') ~ '^[0-9]+$' THEN (?->>'signal_lock_until_ms')::bigint ELSE 0 END) > ?",
              j.meta,
              j.meta,
              ^now_ms
            ) or
              (fragment("(?->>'signal_lock_until_ms') IS NULL", j.meta) and
                 (is_nil(j.attempted_at) or j.attempted_at >= ^legacy_cutoff))
        )
      else
        from(j in base,
          where:
            fragment(
              "(CASE WHEN (?->>'signal_lock_until_ms') ~ '^[0-9]+$' THEN (?->>'signal_lock_until_ms')::bigint ELSE 0 END) > ?",
              j.meta,
              j.meta,
              ^now_ms
            )
        )
      end

    if is_integer(exclude_job_id),
      do: from(j in base, where: j.id != ^exclude_job_id),
      else: base
  end

  defp pending_signal_jobs_for_update(args, exclude_job_id) do
    query =
      from(j in Oban.Job,
        where:
          j.worker == "CommaWeb.MemberSourceIngest" and
            j.state in ["available", "scheduled", "retryable"] and
            fragment("? = ?", j.args, ^args),
        order_by: [asc: j.id],
        lock: "FOR UPDATE"
      )

    if is_integer(exclude_job_id),
      do: from(j in query, where: j.id != ^exclude_job_id),
      else: query
  end

  @doc false
  def coalesce_pending_signal_job(args, target_at, retry_count, exclude_job_id) do
    now = SystemsClock.utc_now()

    case Comma.Repo.all(pending_signal_jobs_for_update(args, exclude_job_id)) do
      [keep | extras] = all_pending ->
        merged_retry =
          all_pending
          |> Enum.map(&signal_retry_count(&1.meta))
          |> Enum.max()
          |> max(retry_count)

        merged_at =
          all_pending
          |> Enum.map(& &1.scheduled_at)
          |> Enum.reject(&is_nil/1)
          |> then(&[target_at | &1])
          |> Enum.max(DateTime)

        {updated, _} =
          from(j in Oban.Job,
            where: j.id == ^keep.id and j.state in ["available", "scheduled", "retryable"],
            update: [
              set: [
                state: "scheduled",
                scheduled_at: ^merged_at,
                meta:
                  fragment(
                    "coalesce(?, '{}'::jsonb) || ?::jsonb",
                    j.meta,
                    ^%{"signal_retry_count" => merged_retry}
                  )
              ]
            ]
          )
          |> Comma.Repo.update_all([])

        if updated == 1 do
          if extras != [] do
            extra_ids = Enum.map(extras, & &1.id)

            from(j in Oban.Job,
              where: j.id in ^extra_ids and j.state in ["available", "scheduled", "retryable"]
            )
            |> Comma.Repo.update_all(set: [state: "cancelled", cancelled_at: now])
          end

          {:ok, keep.id}
        else
          {:error, :coalesce_update_missed}
        end

      [] ->
        meta = if retry_count > 0, do: %{"signal_retry_count" => retry_count}, else: %{}

        case insert(args,
               scheduled_at: target_at,
               meta: meta,
               unique: [
                 period: :infinity,
                 fields: [:worker, :args],
                 states: [:available, :scheduled, :retryable]
               ]
             ) do
          {:ok, %Oban.Job{id: id, conflict?: true}} ->
            case Comma.Repo.one(
                   from(j in Oban.Job,
                     where: j.id == ^id and j.state in ["available", "scheduled", "retryable"],
                     lock: "FOR UPDATE"
                   )
                 ) do
              %Oban.Job{} = existing ->
                merged_retry = max(signal_retry_count(existing.meta), retry_count)
                merged_at = Enum.max([existing.scheduled_at || target_at, target_at], DateTime)

                {updated, _} =
                  from(j in Oban.Job,
                    where: j.id == ^id and j.state in ["available", "scheduled", "retryable"],
                    update: [
                      set: [
                        state: "scheduled",
                        scheduled_at: ^merged_at,
                        meta:
                          fragment(
                            "coalesce(?, '{}'::jsonb) || ?::jsonb",
                            j.meta,
                            ^%{"signal_retry_count" => merged_retry}
                          )
                      ]
                    ]
                  )
                  |> Comma.Repo.update_all([])

                if updated == 1, do: {:ok, id}, else: {:error, :coalesce_conflict_missed}

              nil ->
                {:error, :coalesce_conflict_missed}
            end

          {:ok, %Oban.Job{id: id}} ->
            {:ok, id}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp clear_own_signal_lease(false, _job_id, _attempt), do: :ok

  defp clear_own_signal_lease(true, job_id, attempt) do
    {updated, _} =
      from(j in Oban.Job,
        where: j.id == ^job_id and j.state == "executing" and j.attempt == ^attempt,
        update: [
          set: [
            meta:
              fragment(
                "coalesce(?, '{}'::jsonb) || ?::jsonb",
                j.meta,
                ^%{"signal_lock_until_ms" => 0, "signal_lock_token" => nil}
              )
          ]
        ]
      )
      |> Comma.Repo.update_all([])

    if updated == 1, do: :ok, else: :claim_lost
  end

  defp acquire_own_signal_lease(job_id, attempt, lock_until_ms, now_ms, max_retry) do
    claim_token = "#{job_id}:#{attempt}:#{now_ms}"

    {updated, _} =
      from(j in Oban.Job,
        where: j.id == ^job_id and j.state == "executing" and j.attempt == ^attempt,
        update: [
          set: [
            meta:
              fragment(
                "coalesce(?, '{}'::jsonb) || ?::jsonb",
                j.meta,
                ^%{
                  "signal_lock_until_ms" => lock_until_ms,
                  "signal_lock_token" => claim_token,
                  "signal_retry_count" => max_retry
                }
              )
          ]
        ]
      )
      |> Comma.Repo.update_all([])

    if updated == 1, do: {:ok, claim_token}, else: :claim_lost
  end

  @doc false
  def claim_signal_execution(
        %Oban.Job{
          id: job_id,
          state: state,
          attempt: attempt,
          meta: meta,
          scheduled_at: job_scheduled_at
        },
        profile_id,
        source_id
      )
      when is_binary(profile_id) and is_binary(source_id) do
    persisted_executing? = state == "executing"
    args = %{"profile_id" => profile_id, "source_id" => source_id}
    job_retry_count = signal_retry_count(meta)

    if persisted_executing? and (not is_integer(job_id) or not is_integer(attempt)) do
      :claim_lost
    else
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      lock_until_ms = now_ms + @signal_lock_ttl_ms

      case with_signal_lock(profile_id, source_id, fn ->
             if Comma.Repo.exists?(active_executing_signal_query(args, now_ms, job_id, false)) do
               case clear_own_signal_lease(persisted_executing?, job_id, attempt) do
                 :claim_lost ->
                   :claim_lost

                 :ok ->
                   defer_at = DateTime.add(now, MemberSourceTriggers.spacing_s(), :second)

                   case coalesce_pending_signal_job(args, defer_at, job_retry_count, job_id) do
                     {:ok, _id} ->
                       :deferred

                     {:error, reason} ->
                       Comma.Repo.rollback({:signal_defer_persist_failed, reason})
                   end
               end
             else
               if persisted_executing? do
                 pending_jobs = Comma.Repo.all(pending_signal_jobs_for_update(args, job_id))

                 max_retry =
                   pending_jobs
                   |> Enum.map(&signal_retry_count(&1.meta))
                   |> then(&[job_retry_count | &1])
                   |> Enum.max()

                 max_scheduled_at =
                   [job_scheduled_at | Enum.map(pending_jobs, & &1.scheduled_at)]
                   |> Enum.reject(&is_nil/1)
                   |> case do
                     [] -> nil
                     dates -> Enum.max(dates, DateTime)
                   end

                 if not is_nil(max_scheduled_at) and
                      DateTime.compare(max_scheduled_at, now) == :gt do
                   case clear_own_signal_lease(true, job_id, attempt) do
                     :claim_lost ->
                       :claim_lost

                     :ok ->
                       case coalesce_pending_signal_job(args, max_scheduled_at, max_retry, job_id) do
                         {:ok, _id} ->
                           :deferred

                         {:error, reason} ->
                           Comma.Repo.rollback({:signal_defer_persist_failed, reason})
                       end
                   end
                 else
                   case acquire_own_signal_lease(
                          job_id,
                          attempt,
                          lock_until_ms,
                          now_ms,
                          max_retry
                        ) do
                     :claim_lost ->
                       :claim_lost

                     {:ok, claim_token} ->
                       if pending_jobs != [] do
                         pending_ids = Enum.map(pending_jobs, & &1.id)

                         from(j in Oban.Job,
                           where:
                             j.id in ^pending_ids and
                               j.state in ["available", "scheduled", "retryable"]
                         )
                         |> Comma.Repo.update_all(set: [state: "cancelled", cancelled_at: now])
                       end

                       {:ok, claim_token, max_retry}
                   end
                 end
               else
                 {:ok, nil, job_retry_count}
               end
             end
           end) do
        {:ok, result} -> result
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp release_signal_lock(job_id, attempt, claim_token)
       when is_integer(job_id) and is_integer(attempt) and is_binary(claim_token) do
    {updated, _} =
      from(j in Oban.Job,
        where:
          j.id == ^job_id and
            j.state == "executing" and
            j.attempt == ^attempt and
            fragment("?->>'signal_lock_token' = ?", j.meta, ^claim_token),
        update: [
          set: [
            meta:
              fragment(
                "coalesce(?, '{}'::jsonb) || ?::jsonb",
                j.meta,
                ^%{"signal_lock_until_ms" => 0, "signal_lock_token" => nil}
              )
          ]
        ]
      )
      |> Comma.Repo.update_all([])

    updated
  end

  defp release_signal_lock(_job_id, _attempt, _claim_token), do: 0

  @doc false
  def finish_signal_execution(
        job,
        profile_id,
        source_id,
        claim_token,
        effective_retry_count,
        transient_failure
      ) do
    args = %{"profile_id" => profile_id, "source_id" => source_id}
    {transient_reason, retry_after_ms} = normalize_signal_transient(transient_failure)

    case with_signal_lock(profile_id, source_id, fn ->
           ownership_ok? =
             if job.state == "executing" do
               release_signal_lock(job.id, job.attempt, claim_token) == 1
             else
               true
             end

           if ownership_ok? and is_binary(transient_reason) and
                effective_retry_count < @signal_max_retries do
             now = SystemsClock.utc_now()
             next_retry = effective_retry_count + 1
             delay_s = signal_retry_delay_s(next_retry, retry_after_ms)
             retry_at = DateTime.add(now, delay_s, :second)

             case coalesce_pending_signal_job(args, retry_at, next_retry, job.id) do
               {:ok, _id} -> :ok
               {:error, reason} -> Comma.Repo.rollback({:signal_retry_persist_failed, reason})
             end
           else
             :ok
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_signal_transient(%{reason: reason, retry_after_ms: ms}) when is_binary(reason),
    do: {reason, if(is_integer(ms) and ms > 0, do: ms, else: nil)}

  defp normalize_signal_transient(reason) when is_binary(reason), do: {reason, nil}
  defp normalize_signal_transient(_other), do: {nil, nil}

  defp signal_retry_count(%{"signal_retry_count" => count})
       when is_integer(count) and count >= 0,
       do: count

  defp signal_retry_count(_meta), do: 0

  defp signal_retry_backoff_s(1), do: 10
  defp signal_retry_backoff_s(2), do: 25
  defp signal_retry_backoff_s(_), do: 45

  defp signal_retry_delay_s(next_retry, retry_after_ms)
       when is_integer(retry_after_ms) and retry_after_ms > 0 do
    hint_s = min(div(retry_after_ms + 999, 1_000) + 1, 61)

    if next_retry == 1 do
      max(hint_s, 2)
    else
      max(signal_retry_backoff_s(next_retry), hint_s)
    end
  end

  defp signal_retry_delay_s(next_retry, _retry_after_ms), do: signal_retry_backoff_s(next_retry)

  @impl Oban.Worker
  def timeout(_job), do: 120_000

  @impl Oban.Worker
  def backoff(_job), do: 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"reconcile_chains" => true}}) do
    reconcile_stalled_chains()
    :ok
  end

  def perform(%Oban.Job{args: %{"profile_id" => profile_id, "source_id" => source_id}} = job) do
    # Every line of this job names whose source it reads.
    Logger.metadata(profile_id: profile_id, source_id: source_id)

    case claim_signal_execution(job, profile_id, source_id) do
      :deferred ->
        Logger.info("member_source_ingest signal deferred reason=concurrent_or_backoff")
        :ok

      :claim_lost ->
        :ok

      {:error, reason} ->
        {:error, reason}

      {:ok, claim_token, effective_retry_count} ->
        try do
          transient_reason =
            with %RecommendationProfile{} = profile <-
                   Comma.Repo.get(RecommendationProfile, profile_id),
                 Logger.metadata(user_id: profile.user_id, workspace_id: profile.workspace_id),
                 {:ok, %{"status" => "active"} = user} <- Comma.Accounts.get_user(profile.user_id),
                 {:ok, workspace} <- Comma.Workspaces.authorize(user, %{}, profile.workspace_id),
                 true <- workspace["owner_user_id"] == profile.user_id,
                 {:ok, true} <-
                   Proactive.automatic?(workspace["default_group_id"], profile.user_id) do
              case billing_cooldown_gate(workspace, profile.user_id, SystemsClock.utc_now()) do
                :proceed ->
                  run_signal_ingest(workspace, profile.user_id, source_id, false)

                {:recovered, _denial_id} ->
                  run_signal_ingest(workspace, profile.user_id, source_id, true)

                {:skip, _profile, _remaining_s} ->
                  nil
              end
            else
              # The profile or the owner's access is gone, or the owner turned
              # automatic messages off. Nothing is read.
              _ -> nil
            end

          finish_signal_execution(
            job,
            profile_id,
            source_id,
            claim_token,
            effective_retry_count,
            transient_reason
          )
        after
          release_signal_lock(job.id, job.attempt, claim_token)
        end
    end
  end

  def perform(%Oban.Job{args: %{"group_id" => group, "user_id" => owner}}) do
    # Every line of this job names whose collection it is.
    Logger.metadata(user_id: owner, group_id: group)

    with {:ok, workspace, ctx, home} <- HomeMail.context(%{"id" => owner}, %{}, group),
         Logger.metadata(workspace_id: workspace["id"]),
         true <- workspace["owner_user_id"] == owner,
         # The chain collects for the owner's automatic messages. While they are
         # off it stops; turning them on starts it again.
         {:ok, true} <- Proactive.automatic?(group, owner) do
      # Task matters the owner already answered in the Task close here.
      CommaWeb.ProactiveTask.reconcile(ctx, home, owner)

      now = SystemsClock.utc_now()

      {delay_s, meta} =
        case billing_cooldown_gate(workspace, owner, now) do
          {:skip, profile, remaining_s} ->
            Logger.info(
              "member_source_ingest skipped reason=billing_cooldown remaining_s=#{remaining_s}"
            )

            {delay_s, billing_deferred?} =
              interval_with_billing_flag(
                profile,
                MemberSourceItems.states(profile.id),
                remaining_s,
                now
              )

            {delay_s,
             if(billing_deferred?, do: %{"billing_cooldown_scheduled" => true}, else: %{})}

          mode ->
            recovered_denial_id =
              case mode do
                {:recovered, denial_id} -> denial_id
                :proceed -> nil
              end

            bypass_billing? = not is_nil(recovered_denial_id)

            case ingest(workspace, owner,
                   proactive: true,
                   bypass_billing_cooldown: bypass_billing?
                 ) do
              {:ok, outcome} ->
                Logger.info("member_source_ingest outcome=#{inspect(outcome)}")

              {:error, reason} ->
                Logger.warning("member_source_ingest failed reason=#{inspect(reason, limit: 3)}")
            end

            {delay_s, billing_deferred?} =
              next_poll_interval(workspace, owner, bypass_billing_cooldown: bypass_billing?)

            meta =
              %{}
              |> then(
                &if(billing_deferred?,
                  do: Map.put(&1, "billing_cooldown_scheduled", true),
                  else: &1
                )
              )
              |> then(
                &if(recovered_denial_id,
                  do: Map.put(&1, "billing_recovered_denial_id", recovered_denial_id),
                  else: &1
                )
              )

            {delay_s, meta}
        end

      # The running collection is incomplete itself, so its successor is unique
      # only among scheduled collections. Two chains that meet there merge.
      with {:ok, _job} <-
             insert(%{"group_id" => group, "user_id" => owner},
               schedule_in: delay_s,
               meta: meta,
               unique: [period: :infinity, fields: [:worker, :args], states: [:scheduled]]
             ),
           do: :ok
    else
      # The owner no longer holds this workspace or turned automatic messages
      # off. The chain stops.
      false -> :ok
      {:ok, false} -> :ok
      {:error, reason} when reason in [:forbidden, :not_found] -> :ok
      error -> error
    end
  end

  defp insert(args, opts \\ []), do: args |> new(opts) |> then(&Oban.insert(Comma.Oban, &1))

  @doc """
  Collects the member's enabled sources once and records them in the pool.
  This is the only member source read path; Routine and every consumer read
  the pool. Options: `:source_ids` reads only those enabled sources,
  `proactive: true` (the owner has automatic messages on) keeps the source
  triggers and queues the proactive consumer, and the collector's
  `:collection_timeout_ms`.
  """
  def ingest(workspace, owner, opts \\ []) do
    case do_ingest(workspace, owner, opts) do
      {:ok, counts, _collection} -> {:ok, counts}
      other -> other
    end
  end

  defp do_ingest(workspace, owner, opts) do
    with {:ok, profile} <- Recommendations.get_runtime_profile(workspace["id"], owner),
         enabled = MemberSourceItems.enabled_source_ids(profile),
         read = Enum.filter(enabled, &(is_nil(opts[:source_ids]) or &1 in opts[:source_ids])) do
      if enabled == [] and not MemberSourceItems.has_external_pooled_data?(profile.id) do
        if opts[:proactive] == true do
          bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true
          now = SystemsClock.utc_now()

          if zero_source_owner_recently_active?(workspace, owner, now) do
            # The portrait and glossary can still learn from Home messages,
            # memory notes, and Tasks even without external sources.
            CommaWeb.MemberPortrait.enqueue(profile, bypass_billing_cooldown: bypass_billing?)

            CommaWeb.MemberGlossary.enqueue(workspace["id"],
              bypass_billing_cooldown: bypass_billing?
            )

            if has_confirmed_portrait_interests?(workspace) do
              CommaWeb.ProactiveDreamer.enqueue(profile, bypass_billing_cooldown: bypass_billing?)
            end
          end

          # Drain any existing pending or due open-web work even outside active exploration windows.
          {pending?, due?} = MemberSourceItems.proactive_work(profile, now)

          if pending? do
            _ = ProactiveCheck.enqueue(profile.id, bypass_billing_cooldown: bypass_billing?)
          else
            ProactiveCheck.schedule_wakeup(
              profile.id,
              SystemsClock.system_time(:millisecond),
              bypass_billing_cooldown: bypass_billing?
            )
          end

          if due?, do: _ = enqueue_due(profile, bypass_billing?, opts)
        end

        {:ok, %{new: 0, changed: 0}, nil}
      else
        with {:ok, collection} <- read(workspace, profile, owner, read, opts),
             {:ok, counts} <-
               record(
                 profile.id,
                 pool(collection),
                 enabled,
                 profile.proactive_reset_generation,
                 opts
               ) do
          if opts[:manual_refresh] != true and
               Enum.any?(collection.facts, &(&1["toolkit"] == "slack")),
             do: notify_slack(workspace["default_group_id"])

          # Triggers and the proactive consumer serve the owner's automatic
          # messages. Arrivals that Routine records wait for the next chain run.
          if opts[:proactive] == true do
            bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true
            if enabled != [], do: MemberSourceTriggers.ensure(workspace, profile.id)

            if enabled != [] or
                 zero_source_owner_recently_active?(workspace, owner, SystemsClock.utc_now()) do
              # The portrait tells the consumer which arrivals are the owner's.
              CommaWeb.MemberPortrait.enqueue(profile, bypass_billing_cooldown: bypass_billing?)
              # The same day's glossary refresh reads the same Home conversation.
              CommaWeb.MemberGlossary.enqueue(workspace["id"],
                bypass_billing_cooldown: bypass_billing?
              )

              # What the owner left open in their own Slack messages, for the notebook.
              if has_enabled_slack?(profile),
                do:
                  CommaWeb.OpenThreads.enqueue(profile, bypass_billing_cooldown: bypass_billing?)

              if has_confirmed_portrait_interests?(workspace) do
                CommaWeb.ProactiveDreamer.enqueue(profile,
                  bypass_billing_cooldown: bypass_billing?
                )
              end
            end

            {pending?, due?} =
              cond do
                opts[:source_ids] -> {MemberSourceItems.pending?(profile.id), false}
                true -> MemberSourceItems.proactive_work(profile, SystemsClock.utc_now())
              end

            ordinary_result =
              if pending? or (enabled != [] and CommaWeb.ProactiveMeetingPrep.due?(profile.id)) do
                with {:ok, _job} <-
                       ProactiveCheck.enqueue(profile.id,
                         bypass_billing_cooldown: bypass_billing?
                       ),
                     do: {:ok, counts, collection}
              else
                ProactiveCheck.schedule_wakeup(
                  profile.id,
                  SystemsClock.system_time(:millisecond),
                  bypass_billing_cooldown: bypass_billing?
                )

                {:ok, counts, collection}
              end

            case due? && enqueue_due(profile, bypass_billing?, opts) do
              {:error, _} -> {:error, :due_enqueue_failed}
              _ -> ordinary_result
            end
          else
            {:ok, counts, collection}
          end
        end
      end
    else
      {:error, :not_found} -> {:ok, :idle}
    end
  end

  defp enqueue_due(profile, bypass_billing?, opts) do
    enqueue = opts[:enqueue_due] || (&ProactiveCheck.enqueue_due_threads/2)
    enqueue.(profile, bypass_billing?)
  rescue
    _ -> {:error, :due_enqueue_failed}
  catch
    :exit, _ -> {:error, :due_enqueue_failed}
  end

  defp zero_source_owner_recently_active?(workspace, owner, now) do
    cutoff = DateTime.add(now, -@zero_source_active_window_s, :second)
    cutoff_ms = DateTime.to_unix(cutoff, :millisecond)

    recent_auth_session?(owner, cutoff) or recent_home_activity?(workspace, cutoff_ms)
  end

  defp has_confirmed_portrait_interests?(workspace) when is_map(workspace) do
    workspace
    |> CommaWeb.StandingMemoryAdapter.closed_portrait_statements()
    |> CommaWeb.MemberPortrait.closed_discovery_interests() != []
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp recent_auth_session?(owner, cutoff) when is_binary(owner) do
    Comma.Repo.exists?(
      from(s in AuthSession,
        where: s.user_id == ^owner and s.last_seen_at >= ^cutoff
      )
    )
  end

  defp recent_auth_session?(_owner, _cutoff), do: false

  defp recent_home_activity?(workspace, cutoff_ms) do
    with group when is_binary(group) <- workspace["default_group_id"],
         {:ok, group_record} <- GroupDirectory.get_group(group),
         {:ok, home} <- ConversationIds.group_router(group_record),
         {:ok, record} <- Conversations.get_group_conversation_record(group, home) do
      home_updated_ms(record["updated_at"] || record["created_at"]) >= cutoff_ms
    else
      nil -> false
      {:error, :not_found} -> false
      {:error, :router_conversation_id_required} -> false
      {:error, :invalid_router_conversation_id} -> false
      _ -> true
    end
  end

  # Legacy conversation records store `created_at` in Unix seconds while
  # `ConversationActor` advances `updated_at` in Unix milliseconds.
  defp home_updated_ms(ts) when is_integer(ts) and ts > 0 and ts < 10_000_000_000, do: ts * 1_000
  defp home_updated_ms(ms) when is_integer(ms), do: ms
  defp home_updated_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

  defp home_updated_ms(%NaiveDateTime{} = dt) do
    dt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)
  end

  defp home_updated_ms(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _ -> 0
    end
  end

  defp home_updated_ms(_), do: 0

  defp run_signal_ingest(workspace, user_id, source_id, bypass_billing?) do
    opts =
      [source_ids: [source_id], proactive: true, signal: true]
      |> then(fn list ->
        if bypass_billing?, do: Keyword.put(list, :bypass_billing_cooldown, true), else: list
      end)

    case do_ingest(workspace, user_id, opts) do
      {:ok, outcome, collection} ->
        case signal_transient_failure(collection, source_id) do
          nil ->
            Logger.info("member_source_ingest signal outcome=#{inspect(outcome)}")
            nil

          %{reason: reason, retry_after_ms: retry_after_ms} = transient ->
            Logger.warning(
              "member_source_ingest signal transient_failure source_id=#{source_id} reason=#{reason} retry_after_ms=#{inspect(retry_after_ms)}"
            )

            transient
        end

      {:ok, :idle} ->
        Logger.info("member_source_ingest signal outcome=:idle")
        nil

      {:error, reason} ->
        Logger.warning("member_source_ingest signal failed reason=#{inspect(reason, limit: 3)}")
        nil
    end
  end

  defp signal_transient_failure(%{failures: failures}, source_id) when is_list(failures) do
    case Enum.filter(failures, &(&1["sourceId"] == source_id and &1["transient"] == true)) do
      [] ->
        nil

      [first | _] = matched ->
        retry_after_ms =
          matched
          |> Enum.map(& &1["retryAfterMs"])
          |> Enum.filter(&(is_integer(&1) and &1 > 0))
          |> case do
            [] -> nil
            values -> Enum.max(values)
          end

        %{
          reason: first["message"] || first["class"] || "transient",
          retry_after_ms: retry_after_ms
        }
    end
  end

  defp signal_transient_failure(_collection, _source_id), do: nil

  defp billing_cooldown_gate(workspace, owner, now) do
    case Recommendations.get_runtime_profile(workspace["id"], owner) do
      {:ok, profile} ->
        case ProactiveCheck.billing_cooldown_state(profile.id, now) do
          %{remaining_s: remaining_s, denial_id: denial_id} when remaining_s > 0 ->
            if ProactiveCheck.billing_recovered?(workspace),
              do: {:recovered, denial_id},
              else: {:skip, profile, remaining_s}

          _ ->
            :proceed
        end

      _ ->
        :proceed
    end
  end

  defp next_poll_interval(workspace, owner, opts) do
    now = SystemsClock.utc_now()
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

    case Recommendations.get_runtime_profile(workspace["id"], owner) do
      {:ok, profile} ->
        states = MemberSourceItems.states(profile.id)

        billing_delay_s =
          if bypass_billing?,
            do: 0,
            else: ProactiveCheck.billing_cooldown_remaining_s(profile.id, now)

        interval_with_billing_flag(profile, states, billing_delay_s, now)

      _ ->
        {@zero_source_interval_s, false}
    end
  end

  @doc false
  def next_interval_s(profile, states, billing_cooldown?, now \\ SystemsClock.utc_now()) do
    {delay_s, _billing_deferred?} =
      interval_with_billing_flag(profile, states, billing_cooldown?, now)

    delay_s
  end

  defp interval_with_billing_flag(profile, states, billing_cooldown?, now) do
    enabled = MemberSourceItems.enabled_source_ids(profile)

    if enabled == [] do
      {@zero_source_interval_s, false}
    else
      enabled_states = enabled_source_states(enabled, states)

      base_s =
        cond do
          all_permanent_reconnect?(enabled, enabled_states) ->
            reconnect_backoff_s(enabled_states, now)

          length(enabled_states) == length(enabled) and
              Enum.all?(enabled_states, &healthy_webhook_state?/1) ->
            @webhook_interval_s

          true ->
            @interval_s
        end

      billing_s =
        case billing_cooldown? do
          true -> @billing_cooldown_interval_s
          delay when is_integer(delay) and delay > 0 -> delay
          _ -> 0
        end

      {max(base_s, billing_s), billing_s > base_s}
    end
  end

  defp enabled_source_states(enabled, states) do
    by_id = Map.new(states, &{&1.source_id, &1})
    for id <- enabled, state = by_id[id], do: state
  end

  defp all_permanent_reconnect?(enabled, states) do
    enabled_states = enabled_source_states(enabled, states)

    length(enabled_states) == length(enabled) and
      Enum.all?(enabled_states, &permanent_reconnect_state?/1)
  end

  defp permanent_reconnect_state?(%{failure: %{"class" => class}} = state)
       when class in ~w(reconnect identity) do
    is_nil(state.collected_at) or
      is_nil(state.attempted_at) or
      DateTime.compare(state.attempted_at, state.collected_at) == :gt
  end

  defp permanent_reconnect_state?(_state), do: false

  defp healthy_webhook_state?(%{failure: nil, trigger_id: trigger_id} = state)
       when is_binary(trigger_id) and trigger_id != "",
       do: MemberSourceTriggers.full_coverage?(Map.get(state, :toolkit))

  defp healthy_webhook_state?(_state), do: false

  defp reconnect_backoff_s(states, now) do
    since =
      states
      |> Enum.map(&(&1.collected_at || &1.baseline_at || &1.attempted_at || now))
      |> Enum.max(DateTime, fn -> now end)

    age_s = max(DateTime.diff(now, since, :second), 0)

    cond do
      age_s >= 12 * 3_600 -> @reconnect_backoff_long_s
      age_s >= 2 * 3_600 -> @reconnect_backoff_medium_s
      true -> @reconnect_backoff_short_s
    end
  end

  @doc false
  def reconcile_stalled_chains(limit \\ 200) do
    active_pairs =
      from(j in Oban.Job,
        where:
          j.worker == "CommaWeb.MemberSourceIngest" and
            j.state in ["available", "scheduled", "executing"] and
            fragment(
              "(? ->> 'group_id') IS NOT NULL AND (? ->> 'user_id') IS NOT NULL",
              j.args,
              j.args
            ),
        select: {fragment("?->>'group_id'", j.args), fragment("?->>'user_id'", j.args)}
      )
      |> Comma.Repo.all()
      |> MapSet.new()

    candidates =
      from(p in RecommendationProfile,
        join: w in Comma.Data.Workspace,
        on: w.id == p.workspace_id,
        where:
          w.status == "active" and
            w.owner_user_id == p.user_id and
            not is_nil(w.salix_group_id) and
            fragment("jsonb_array_length(coalesce(?, '[]'::jsonb)) > 0", p.sources),
        select: {w.salix_group_id, p.user_id, p.sources},
        limit: ^limit
      )
      |> Comma.Repo.all()

    Enum.reduce(candidates, 0, fn {group_id, user_id, sources}, revived ->
      enabled? = Enum.any?(sources || [], &(&1["enabled"] == true))

      if enabled? and not MapSet.member?(active_pairs, {group_id, user_id}) and
           match?({:ok, true}, Proactive.automatic?(group_id, user_id)) do
        case insert(%{"group_id" => group_id, "user_id" => user_id},
               unique: [
                 period: :infinity,
                 fields: [:worker, :args],
                 states: [:available, :scheduled, :executing]
               ]
             ) do
          {:ok, _} -> revived + 1
          _ -> revived
        end
      else
        revived
      end
    end)
  rescue
    e ->
      Logger.warning(
        "member_source_ingest reconcile_stalled_chains failed: #{Exception.message(e)}"
      )

      0
  end

  defp notify_slack(group) do
    with {:ok, _} <- Comma.Workspaces.sole_owner_user_id(group),
         {:ok, w} <- SalixStore.HomeWidgets.get_active_by_seed_key(group, "app:slack"),
         true <- Comma.HomeOnboarding.slack_starter?(w) do
      event = Map.take(w, ~w(space_id view_rev revision ui_ref))
      payload = Map.merge(event, %{"widget" => w, "widget_id" => w["id"]})
      SalixStore.HomeEvents.broadcast(group, "widget.ui_refreshed", payload)
    end
  end

  defp has_enabled_slack?(profile),
    do: MemberSourceItems.enabled_source_ids(profile, "slack") != []

  # Enqueue a one-time Day-1 first-5-minute audit atomically inside the locked
  # profile transaction whenever a core source transitions from unbaselined to
  # baselined with non-empty current keys.
  defp enqueue_first_audits_in_tx!(
         profile,
         collected_ids,
         prior_baselined_ids,
         bypass_billing?,
         enqueue_fn
       ) do
    core = CommaWeb.ProactiveFirstAudit.core_toolkits()
    collected_set = MapSet.new(collected_ids)
    enabled_set = MapSet.new(MemberSourceItems.enabled_source_ids(profile))

    profile.id
    |> MemberSourceItems.states()
    |> Enum.each(fn state ->
      first_baseline? =
        MapSet.member?(enabled_set, state.source_id) and
          MapSet.member?(collected_set, state.source_id) and
          not MapSet.member?(prior_baselined_ids, state.source_id) and
          state.toolkit in core and
          not is_nil(state.baseline_at) and
          is_list(state.current_keys) and
          state.current_keys != []

      if first_baseline? do
        case enqueue_fn.(
               profile,
               state.source_id,
               bypass_billing_cooldown: bypass_billing?
             ) do
          {:ok, _} -> :ok
          {:error, reason} -> Comma.Repo.rollback({:first_audit_enqueue_failed, reason})
          other -> Comma.Repo.rollback({:first_audit_enqueue_failed, other})
        end
      end
    end)

    :ok
  end

  # Binding and reset-generation checks share the lock used by settings and
  # source purges. A read that completed before a rebind or reset cannot restore
  # old evidence or stamp fresh lane baselines.
  @doc false
  def record_in_tx(profile_id, collection, enabled, expected_reset_generation, opts \\ []),
    do: record(profile_id, collection, enabled, expected_reset_generation, opts)

  defp record(profile_id, collection, enabled, expected_reset_generation, opts) do
    proactive? = opts[:proactive] == true or opts[:first_audit_proactive] == true
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

    enqueue_fn =
      Keyword.get(opts, :first_audit_enqueue_fn, &CommaWeb.ProactiveFirstAudit.enqueue/3)

    subject_valid_fn =
      Keyword.get(opts, :subject_valid_fn, &RecommendationRuntime.member_subjects_valid?/2)

    Comma.Repo.transaction(fn ->
      profile =
        Comma.Repo.one!(
          from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
        )

      if is_integer(expected_reset_generation) and
           profile.proactive_reset_generation != expected_reset_generation do
        %{new: 0, changed: 0}
      else
        prior_baselined_ids =
          if proactive? do
            profile_id
            |> MemberSourceItems.states()
            |> Enum.filter(&(not is_nil(&1.baseline_at)))
            |> MapSet.new(& &1.source_id)
          else
            MapSet.new()
          end

        watermarks = MemberSourceItems.read_watermarks(profile_id)
        batch_collected_at = collection[:collected_at_ms]

        fresh_collected =
          Map.filter(collection.collected, fn {id, source} ->
            read_ms = source["collected_at"] || batch_collected_at
            prev_ms = watermarks[id]
            not (is_integer(read_ms) and is_integer(prev_ms) and read_ms < prev_ms)
          end)

        fresh_failed =
          Map.filter(collection.failed, fn {id, failure} ->
            read_ms = failure["collected_at"] || batch_collected_at
            prev_ms = watermarks[id]
            not (is_integer(read_ms) and is_integer(prev_ms) and read_ms < prev_ms)
          end)

        collected =
          Map.filter(fresh_collected, fn {id, source} ->
            subject_valid_fn.(profile, %{id => source["subject"]})
          end)

        withdrawn = Map.keys(fresh_collected) -- Map.keys(collected)

        :ok =
          MemberSourceItems.retain_sources(
            profile.id,
            MemberSourceItems.enabled_source_ids(profile) -- withdrawn,
            removed_source_ids: withdrawn
          )

        {:ok, counts} =
          MemberSourceItems.record(
            profile_id,
            %{
              collected: collected,
              failed: fresh_failed,
              collected_at_ms: batch_collected_at
            },
            enabled
          )

        if proactive? do
          :ok =
            enqueue_first_audits_in_tx!(
              profile,
              Map.keys(collected),
              prior_baselined_ids,
              bypass_billing?,
              enqueue_fn
            )
        end

        counts
      end
    end)
  end

  defp read(_workspace, _profile, _owner, [], _opts), do: {:ok, %{facts: [], failures: []}}

  defp read(workspace, profile, owner, source_ids, opts) do
    sync_cursors = MemberSourceItems.sync_cursors(profile.id)
    signal? = Keyword.get(opts, :signal, false) == true

    sources =
      profile.sources
      |> Enum.filter(&(&1["connectionId"] in source_ids))
      |> then(&with_targets(workspace, &1))
      |> Enum.map(fn source ->
        source =
          case Map.get(sync_cursors, source["connectionId"]) do
            %{} = cursor -> Map.put(source, "syncCursor", cursor)
            nil -> source
          end

        if signal?, do: Map.put(source, "syncSignal", true), else: source
      end)

    RecommendationSourceCollector.collect(
      workspace,
      sources,
      opts |> Keyword.take([:collection_timeout_ms]) |> Keyword.put(:member_user_id, owner)
    )
  end

  @doc """
  The pool's current items in the collection shape Routine consumes. Options:
  `:max_age_s` and the collector's `:collection_timeout_ms`.
  """
  def collection(workspace, profile, opts) do
    started = SystemsClock.monotonic_time(:millisecond)

    with {:ok, sources} <-
           pooled(workspace, profile, MemberSourceItems.enabled_source_ids(profile), opts) do
      {:ok,
       %{
         facts: for(%{collected: true} = source <- sources, do: fact(source)),
         failures:
           for(
             %{state: %{failure: %{} = failure} = state} <- sources,
             do: Map.put(failure, "sourceId", state.source_id)
           ),
         duration_ms: SystemsClock.monotonic_time(:millisecond) - started
       }}
    end
  end

  # The owner's portrait names where their work is reported; the Slack and
  # GitHub reads add those places hourly (`CommaWeb.MemberPortrait.targets/1`).
  defp with_targets(workspace, sources) do
    targets =
      workspace |> CommaWeb.MemberPortrait.statements() |> CommaWeb.MemberPortrait.targets()

    now = SystemsClock.utc_now()
    Enum.map(sources, &CommaWeb.MemberPortrait.with_targets(&1, targets, now))
  end

  # Re-collect only enabled sources that are missing, failed, older than
  # `:max_age_s`, or whose member account binding changed. Fresh, healthy
  # sibling sources are reused directly from the pool without duplicate API reads.
  defp pooled(workspace, profile, enabled, opts) do
    sources = current(profile.id, enabled)

    stale_ids =
      stale_source_ids(
        profile,
        enabled,
        sources,
        opts[:max_age_s],
        SystemsClock.utc_now()
      )

    if stale_ids == [] do
      {:ok, sources}
    else
      ingest_opts =
        opts
        |> Keyword.take([:collection_timeout_ms])
        |> Keyword.put(:source_ids, stale_ids)

      with {:ok, _} <- ingest(workspace, profile.user_id, ingest_opts),
           do: {:ok, current(profile.id, enabled)}
    end
  end

  @doc false
  def stale_source_ids(profile, enabled, sources, max_age_s, now \\ SystemsClock.utc_now()) do
    cutoff =
      if is_integer(max_age_s) and max_age_s > 0,
        do: DateTime.add(now, -max_age_s, :second),
        else: nil

    by_id = Map.new(sources, &{&1.state.source_id, &1})

    Enum.filter(enabled, fn id ->
      case by_id[id] do
        %{collected: true, state: %{attempted_at: %DateTime{} = attempted_at} = state} ->
          stale? = not is_nil(cutoff) and DateTime.compare(attempted_at, cutoff) == :lt

          valid_subject? =
            case state.subject do
              %{} = subject ->
                RecommendationRuntime.member_subjects_valid?(profile, %{id => subject})

              _ ->
                true
            end

          stale? or not valid_subject?

        _ ->
          true
      end
    end)
  end

  defp current(profile_id, enabled),
    do: Enum.filter(MemberSourceItems.current(profile_id), &(&1.state.source_id in enabled))

  # One pooled source as a collected fact. Consented mail keeps identities the
  # mail Task projection and Routine attention items read. Items already settled
  # as resolved, dismissed, duplicate or unowned at this version are left out so
  # Routine never re-recommends closed work.
  defp fact(%{state: state, items: items}) do
    eligible = Enum.filter(items, &SalixStore.ProactiveKernel.routine_candidate?(&1.attention))

    bound =
      if is_map(state.bound),
        do: Map.drop(state.bound, ~w(answeredThreads syncCursor)),
        else: state.bound

    prior_urls =
      eligible
      |> Enum.reduce(%{}, fn item, acc ->
        case item.provider_ids do
          %{"_prior_urls" => [_ | _] = urls} -> Map.put(acc, item.url, urls)
          _ -> acc
        end
      end)

    fact = %{
      "sourceId" => state.source_id,
      "appId" => state.toolkit,
      "toolkit" => state.toolkit,
      "appName" => state.app,
      "memberSubject" => state.subject,
      "bound" => bound,
      "items" => Enum.map(eligible, &candidate/1),
      "itemUpdatedAtMs" =>
        Map.new(eligible, &{&1.url, Comma.Recommendations.handled_item_version_ms(&1)}),
      "data" =>
        if(state.toolkit in ~w(gmail outlook),
          do: fact_mail_data(eligible),
          else: %{}
        )
    }

    if map_size(prior_urls) > 0, do: Map.put(fact, "priorUrls", prior_urls), else: fact
  end

  defp fact_mail_data(eligible) do
    {events, mails} = Enum.split_with(eligible, &calendar_pool_item?/1)

    %{
      "messages" =>
        Enum.map(mails, fn item ->
          %{
            "webUrl" => item.url,
            "threadId" => item.provider_ids["threadId"],
            "messageId" => item.provider_ids["messageId"]
          }
        end),
      "items" =>
        Enum.map(events, fn item ->
          %{"webUrl" => item.url, "id" => item.provider_ids["eventId"]}
        end)
    }
  end

  defp calendar_pool_item?(item) do
    facts = if is_map(item.facts), do: item.facts, else: %{}
    pids = if is_map(item.provider_ids), do: item.provider_ids, else: %{}
    facts["kind"] == "event" or (is_binary(pids["eventId"]) and pids["eventId"] != "")
  end

  defp candidate(item) do
    base = %{
      "title" => item.title,
      "url" => item.url,
      "excerpt" => item.excerpt,
      "relationship" => item.relationship,
      "recipient" => item.recipient,
      "context" => item.context,
      "facts" => item.facts,
      "quote" => item.quote,
      "sourceVersion" => item.fingerprint
    }

    case item.attention do
      %{} = att ->
        due = get_in(att, ["assessment", "due"])

        summary =
          att
          |> Map.take(~w(role outcome urgency due_at))
          |> then(&if(is_binary(due) and due != "", do: Map.put(&1, "due", due), else: &1))

        if map_size(summary) > 0, do: Map.put(base, "attention", summary), else: base

      _ ->
        base
    end
  end

  @doc """
  After the mail Task projection removed handled or finished mail, the pooled
  mail candidates follow the mail that remains.
  """
  def keep_mail(collection) do
    facts =
      Enum.map(collection.facts, fn
        %{"toolkit" => toolkit, "items" => items, "data" => data} = fact
        when toolkit in ~w(gmail outlook) ->
          inner = mail_data(data)

          mail_urls = MapSet.new(inner["messages"] || [], & &1["webUrl"])
          event_urls = MapSet.new(inner["items"] || [], & &1["webUrl"])
          urls = MapSet.union(mail_urls, event_urls)
          Map.put(fact, "items", Enum.filter(items, &MapSet.member?(urls, &1["url"])))

        fact ->
          fact
      end)

    %{collection | facts: facts}
  end

  @doc """
  The member context of a pooled collection. As in collection, an item is a
  candidate only when the run admitted its URL as evidence of its source.
  """
  def context(collection, evidence),
    do:
      RecommendationDraft.prepare_pool(
        Enum.map(collection.facts, fn fact ->
          admitted = MapSet.new(evidence[fact["sourceId"]] || [])

          %{
            source: Map.take(fact, ~w(sourceId toolkit appName)),
            items: Enum.filter(fact["items"] || [], &MapSet.member?(admitted, &1["url"]))
          }
        end)
      )

  # The pool's view of one collection: each collected source with its
  # normalized candidates and any partial-read warning, and each failed source.
  defp pool(collection) do
    failures =
      Map.new(collection.failures, &{&1["sourceId"], Map.take(&1, ~w(appId class message))})

    items = items(collection.facts)

    collected =
      Map.new(collection.facts, fn fact ->
        {fact["sourceId"],
         %{
           "toolkit" => fact["toolkit"],
           "app" => fact["appName"],
           "subject" => fact["memberSubject"],
           "bound" => fact["bound"],
           "lanes" => fact["lanes"] || [],
           "answered_threads" => fact["answeredThreads"] || %{},
           "incremental" => fact["incremental"] == true,
           "removed_thread_ids" => fact["removedThreadIds"] || [],
           "removed_message_ids" => fact["removedMessageIds"] || [],
           "sync_cursor" => fact["syncCursor"],
           "collected_at" => fact["collectedAt"],
           "warning" => failures[fact["sourceId"]],
           "items" => items[fact["sourceId"]] || []
         }}
      end)

    %{
      collected: collected,
      failed: Map.drop(failures, Map.keys(collected)),
      collected_at_ms: collection[:collected_at_ms]
    }
  end

  @doc """
  Every admitted member candidate of each collected source, normalized once,
  as pool item attributes grouped by source ID.
  """
  def items(facts) do
    context = RecommendationDraft.prepare(facts, Recommendations.source_evidence(facts), "member")

    context
    |> RecommendationMemberSelection.candidates()
    |> Enum.flat_map(fn candidate ->
      fact = context.sources[candidate["source"]]

      if is_binary(fact["sourceId"]) and is_binary(candidate["url"]),
        do: [{fact["sourceId"], item(candidate, fact)}],
        else: []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp item(candidate, fact) do
    prompt_context = RecommendationDraft.prompt_context(candidate)

    provider_ids = provider_ids(fact, candidate)

    %{
      "item_key" => digest(candidate["url"]),
      "toolkit" => fact["toolkit"],
      "app" => fact["appName"],
      "url" => candidate["url"],
      "title" => candidate["title"],
      "excerpt" => candidate["excerpt"],
      "context" => candidate["context"],
      "prompt_context" => prompt_context,
      "quote" => candidate["quote"],
      "relationship" => candidate["relationship"],
      "recipient" => candidate["recipient"],
      "facts" => candidate["facts"] || %{},
      "provider_ids" => provider_ids
    }
  end

  @doc false
  # Preserve a Graph/Lark id only when the original, collected resource's URL
  # (and for shared-permalink Lark chats, messageTimestamp/excerpt) uniquely
  # matches the admitted candidate. Never decode an id from the URL or guess
  # a sibling message's id.
  def provider_ids(fact, %{} = candidate) do
    do_provider_ids(fact, candidate["url"], candidate)
  end

  def provider_ids(fact, url) when is_binary(url) do
    do_provider_ids(fact, url, nil)
  end

  defp do_provider_ids(fact, url, candidate) do
    data = mail_data(fact["data"])

    mail =
      if fact["toolkit"] in ~w(gmail outlook),
        do: Enum.find(data["messages"] || [], &(is_map(&1) and &1["webUrl"] == url)) || %{},
        else: %{}

    lark =
      if fact["toolkit"] in ~w(feishu lark),
        do: match_lark_record(get_in(data, ["messages", "matches"]) || [], url, candidate),
        else: %{}

    event =
      if fact["toolkit"] == "outlook",
        do: Enum.find(data["items"] || [], &(is_map(&1) and &1["webUrl"] == url)) || %{},
        else: %{}

    Map.take(mail, ~w(threadId messageId))
    |> Map.merge(Map.take(lark, ~w(threadId messageId)))
    |> Map.merge(if(is_binary(event["id"]), do: %{"eventId" => event["id"]}, else: %{}))
  end

  defp match_lark_record(matches, url, candidate) when is_list(matches) do
    same_url = Enum.filter(matches, &(is_map(&1) and &1["permalink"] == url))

    case same_url do
      [] ->
        %{}

      [only] ->
        only

      several when is_map(candidate) ->
        cand_ts = get_in(candidate, ["facts", "messageTimestamp"])
        cand_excerpt = candidate["excerpt"]

        by_ts =
          if is_binary(cand_ts) and cand_ts != "",
            do: Enum.filter(several, &(&1["messageTimestamp"] == cand_ts)),
            else: several

        by_excerpt =
          if is_binary(cand_excerpt) and cand_excerpt != "" do
            Enum.filter(by_ts, &(String.slice(&1["text"] || "", 0, 1_200) == cand_excerpt))
          else
            by_ts
          end

        case {by_excerpt, by_ts} do
          {[exact], _} -> exact
          {_, [exact_ts]} when is_binary(cand_ts) and cand_ts != "" -> exact_ts
          _ -> %{}
        end

      _several ->
        %{}
    end
  end

  defp match_lark_record(_matches, _url, _candidate), do: %{}

  # A bounded collection wraps large source data; the mail list is inside.
  defp mail_data(%{"_comma" => %{}, "value" => %{} = value}), do: value
  defp mail_data(%{} = data), do: data
  defp mail_data(_data), do: %{}

  defp digest(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
end
