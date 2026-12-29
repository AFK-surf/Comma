defmodule BillingCore.MediaJobsTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{Accounts, Credits, FeeControl, MediaJobs, Repo, RepoCharges}
  alias BillingCore.TeamWorkspacePools
  alias Ecto.Adapters.SQL

  @start ~U[2026-06-17 00:00:00.000000Z]
  @now ~U[2026-06-17 01:00:00.000000Z]
  @deadline ~U[2026-06-17 02:00:00.000000Z]
  @soon ~U[2026-06-18 00:00:00.000000Z]
  @sku "video-model"

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    Ecto.Migrator.run(Repo, :up, all: true)
    :ok
  end

  # `:committed` tests race real connections, so they commit and delete their rows.
  setup tags do
    account = "ba_media_#{unique()}"

    if tags[:committed] do
      SQL.Sandbox.mode(Repo, :auto)
      on_exit(fn -> delete_committed!(account) end)
    else
      owner = SQL.Sandbox.start_owner!(Repo, shared: true)
      on_exit(fn -> SQL.Sandbox.stop_owner(owner) end)
    end

    for kind <- ["media", "llm"], do: price!(kind)
    %{account: account!(account)}
  end

  describe "a job's life" do
    test "holds, submits, and settles the real usage once", %{account: account} do
      grant!(account, "g", 100)

      assert {:ok, job} = acquire(account, 40)
      assert %{status: "reserved", reserved_credits: 40, idempotent: false} = job
      assert job.allocations == [%{"grant_id" => gid(account, "g"), "credits" => 40}]
      assert grants(account) == %{"g" => {100, 40}}
      assert balance(account) == 60
      assert ledger(account) == []

      assert {:ok, submitted} = MediaJobs.mark_submitted(job.id, opts(%{provider_job_id: "p1"}))
      assert %{status: "submitted", provider_job_id: "p1"} = submitted

      assert {:ok, %{status: "succeeded", settled_credits: 25, idempotent: false}} =
               settle(job, 25)

      assert grants(account) == %{"g" => {75, 0}}
      assert balance(account) == 75
      assert [["media_job:" <> _, 25, 0, "charged"]] = ledger(account)

      assert {:ok, %{settled_credits: 25, idempotent: true}} = settle(job, 99)
      assert {:error, :media_job_succeeded} = MediaJobs.fail(job.id, opts())
      assert {:error, :media_job_succeeded} = submit(job, "p1")
      assert grants(account) == %{"g" => {75, 0}}
      assert length(ledger(account)) == 1
    end

    test "failure releases everything, writes no ledger row, and is final", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 40)

      assert {:ok, %{status: "failed", failure_reason: "provider_error", idempotent: false}} =
               MediaJobs.fail(job.id, opts(%{reason: :provider_error}))

      assert {:ok, %{status: "failed", failure_reason: "provider_error", idempotent: true}} =
               MediaJobs.cancel(job.id, opts())

      assert {:error, :media_job_failed} = settle(job, 10)
      assert grants(account) == %{"g" => {100, 0}}
      assert balance(account) == 100
      assert ledger(account) == []
    end

    test "a retried acquire holds once and a changed request is refused", %{account: account} do
      grant!(account, "g", 100)
      assert {:ok, job} = acquire(account, 40, %{idempotency_key: "same"})

      assert {:ok, %{idempotent: true} = again} =
               acquire(account, 40, %{idempotency_key: "same"})

      assert again.id == job.id

      assert {:error, :idempotency_conflict} =
               acquire(account, 40, %{idempotency_key: "same", sku: "another"})

      assert {:error, :idempotency_conflict} = acquire(account, 41, %{idempotency_key: "same"})

      assert grants(account) == %{"g" => {100, 40}}
    end

    test "one job binds one provider job, and repeating it renews the lease", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 1, %{lease_seconds: 60})
      assert {:ok, first} = submit(job, "p1")

      later = DateTime.add(@now, 30, :second)

      assert {:ok, renewed} =
               MediaJobs.mark_submitted(job.id, opts(%{provider_job_id: "p1", now: later}))

      assert DateTime.diff(renewed.lease_expires_at, first.lease_expires_at) == 30
      assert {:error, :provider_job_conflict} = submit(job, "p2")
      assert {:error, :media_job_not_found} = MediaJobs.fail("media_job_none", opts())
    end

    test "insufficient credits hold nothing", %{account: account} do
      grant!(account, "a", 10, expires_at: @soon)
      grant!(account, "b", 10)

      assert {:error, :insufficient_credits} = acquire(account, 21)
      assert grants(account) == %{"a" => {10, 0}, "b" => {10, 0}}
      assert {:ok, _job} = acquire(account, 20)
      assert {:error, :insufficient_credits} = acquire(account, 1)
    end

    test "an inactive account starts no job", %{account: account} do
      grant!(account, "g", 10)
      rows("UPDATE billing_accounts SET status = 'suspended' WHERE id = $1", [account])
      assert {:error, :account_inactive} = acquire(account, 1)
      assert {:error, :missing_account} = acquire("ba_media_absent", 1)
    end

    test "an unlimited account holds nothing and settles at 0", %{account: account} do
      grant!(account, "free", 0, usage: %{"mode" => "unlimited_metered"})
      assert {:ok, %{reserved_credits: 0, allocations: []} = job} = acquire(account, 500)
      assert {:ok, %{status: "succeeded", settled_credits: 0}} = settle(job, 500)
      assert [[_key, 0, 0, "unlimited_metered"]] = ledger(account)
    end
  end

  describe "holds across grants" do
    test "each grant holds its own discounted upper bound", %{account: account} do
      # 10 credits at 0.125 pay at least 72 of the list price, after a rounding
      # remainder below 1. The other 29 cost less than 14.5 + 0.5 credits.
      grant!(account, "first", 10, expires_at: @soon, multiplier: "0.125")
      grant!(account, "second", 100, multiplier: "0.5")
      grant!(account, "third", 100, priority: 9)

      assert {:ok, job} = acquire(account, 101)
      assert Enum.map(job.allocations, & &1["credits"]) == [10, 14]
      assert job.reserved_credits == 24
      assert grants(account) == %{"first" => {10, 10}, "second" => {100, 14}, "third" => {100, 0}}

      assert {:ok, %{settled_credits: 20}} = settle(job, 101)
      assert grants(account) == %{"first" => {0, 0}, "second" => {90, 0}, "third" => {100, 0}}
      assert remainder(account) == Decimal.new("0.5")
    end

    test "jobs on one rounding remainder never pay from other credits", %{account: account} do
      grant!(account, "small", 1, expires_at: @soon, multiplier: "0.125")
      grant!(account, "full_price", 100)

      {:ok, first} = acquire(account, 7)
      assert {:ok, %{settled_credits: 0}} = settle(first, 7)
      assert remainder(account) == Decimal.new("0.875")

      {:ok, second} = acquire(account, 8)
      assert {:ok, %{settled_credits: 1}} = settle(second, 8)
      assert grants(account) == %{"small" => {0, 0}, "full_price" => {100, 0}}
      assert remainder(account) == Decimal.new("0.875")

      assert [[_, 0, 0, "charged"], [_, 1, 0, "charged"]] =
               Enum.sort_by(ledger(account), &Enum.at(&1, 1))
    end

    test "usage up to the limit stays in its hold for every remainder", %{account: base} do
      for {plans, p} <-
            Enum.with_index([
              [{1, "0.125"}],
              [{1, "0.125"}, {50, "1"}],
              [{3, "0.125"}, {2, "0.5"}, {50, "0.4"}],
              [{2, "1"}, {1, "2.5"}, {50, "0.125"}]
            ]),
          limit <- [1, 8, 13, 25],
          left <- ["0", "0.001", "0.5", "0.999"],
          used <- Enum.uniq([limit, limit - 1]) do
        account = account!("#{base}_#{p}_#{limit}_#{left}_#{used}")

        for {{credits, multiplier}, i} <- Enum.with_index(plans),
            do: grant!(account, "g#{i}", credits, priority: i, multiplier: multiplier)

        case acquire(account, limit) do
          {:error, :insufficient_credits} ->
            assert plans == [{1, "0.125"}] and limit > 8

          {:ok, job} ->
            # Nothing but the hold can pay, and the remainder changed since.
            grant!(account, "other", 1_000, priority: -1)

            rows(
              "UPDATE credit_grants SET status = 'revoked' WHERE billing_account_id = $1 AND source_id <> 'other'",
              [account]
            )

            put_remainder!(account, left)

            assert {:ok, %{settled_credits: settled}} = settle(job, used)
            assert settled <= job.reserved_credits
            assert grants(account)["other"] == {1_000, 0}
            assert [[_key, ^settled, 0, "charged"]] = ledger(account)
            assert Decimal.lt?(remainder(account), 1)
        end
      end
    end

    test "a higher limit does not change what the same usage costs", %{account: base} do
      costs =
        for limit <- [8, 9] do
          account = account!("#{base}_#{limit}")
          grant!(account, "a", 1, expires_at: @soon, multiplier: "0.125")
          grant!(account, "b", 100)
          put_remainder!(account, "0.875")
          {:ok, job} = acquire(account, limit)
          assert {:ok, %{settled_credits: 1}} = settle(job, 8)
          {grants(account), remainder(account)}
        end

      expected = {%{"a" => {0, 0}, "b" => {100, 0}}, Decimal.new("0.875")}
      assert costs == [expected, expected]
    end

    test "no limit changes the cost of a usage below it", %{account: base} do
      for {plans, p} <-
            Enum.with_index([
              [{1, "0.125"}, {100, "1"}],
              [{3, "0.125"}, {2, "0.5"}, {100, "1"}],
              [{2, "1"}, {1, "2.5"}, {4, "0.125"}, {100, "0.4"}]
            ]),
          left <- ["0", "0.5", "0.875"],
          used <- [1, 8, 9, 16, 24, 25] do
        costs =
          for more <- [0, 1, 7, 40] do
            account = account!("#{base}_#{p}_#{left}_#{used}_#{more}")

            for {{credits, multiplier}, i} <- Enum.with_index(plans),
                do: grant!(account, "g#{i}", credits, priority: i, multiplier: multiplier)

            put_remainder!(account, left)
            {:ok, job} = acquire(account, used + more)
            {:ok, %{settled_credits: settled}} = settle(job, used)
            assert [[_key, ^settled, 0, "charged"]] = ledger(account)
            {settled, grants(account), Decimal.normalize(remainder(account))}
          end

        assert [_one_cost] = Enum.uniq(costs)
      end
    end

    test "only the usage above the limit leaves the hold", %{account: account} do
      grant!(account, "small", 100, expires_at: @soon, multiplier: "0.125")
      {:ok, job} = acquire(account, 8)
      {:ok, _} = reduce(account, "small", 100)
      grant!(account, "full_price", 100)
      put_remainder!(account, "0.875")

      # 1 + 0.875 for the first 8, then 3 at full price: 1 + 3.875.
      assert {:ok, %{settled_credits: 4}} = settle(job, 11)
      assert grants(account) == %{"small" => {0, 0}, "full_price" => {97, 0}}
      assert remainder(account) == Decimal.new("0.875")
    end

    test "usage above the hold is ordinary usage", %{account: account} do
      grant!(account, "a", 10, expires_at: @soon)
      grant!(account, "b", 100)
      {:ok, job} = acquire(account, 5)

      assert {:ok, %{settled_credits: 30}} = settle(job, 30)
      assert grants(account) == %{"a" => {0, 0}, "b" => {80, 0}}
      assert [[_key, 30, 0, "charged"]] = ledger(account)
    end

    test "usage above every credit is grace, never another job's hold", %{account: account} do
      grant!(account, "g", 50)
      {:ok, job} = acquire(account, 20)
      {:ok, other} = acquire(account, 25)

      # 20 held and 5 free credits pay; the other job keeps its 25.
      assert {:ok, %{settled_credits: 40}} = settle(job, 40)
      assert [[_key, 40, 15, "grace"]] = ledger(account)
      assert grants(account) == %{"g" => {25, 25}}

      assert {:ok, %{settled_credits: 25}} = settle(other, 25)
      assert grants(account) == %{"g" => {0, 0}}
    end

    test "an external API job holds only grants that allow it, at their exact price", %{
      account: account
    } do
      grant!(account, "plan", 100, expires_at: @soon, usage: %{})

      grant!(account, "api", 100,
        usage: %{"external_api" => true, "credit_multipliers" => %{"media:*" => "0.5"}}
      )

      assert {:ok, job} = acquire(account, 10, %{channel: "external_api"})
      assert grants(account) == %{"plan" => {100, 0}, "api" => {100, 10}}
      assert {:ok, %{settled_credits: 10}} = settle(job, 10)
      assert grants(account) == %{"plan" => {100, 0}, "api" => {90, 0}}
      assert balance(account) == 190
    end
  end

  describe "other usage while a job runs" do
    test "charges spend only what is not held", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 70)

      assert {:ok, %{charged_credits: 10, grace_credits: 0, balance_after: 20}} =
               llm(account, "within", 10)

      assert {:ok, %{charged_credits: 50, grace_credits: 30, balance_after: 0}} =
               llm(account, "beyond", 50)

      assert grants(account) == %{"g" => {70, 70}}
      assert {:ok, %{settled_credits: 70}} = settle(job, 70)
      assert grants(account) == %{"g" => {0, 0}}
    end

    test "admission sees only what is not held", %{account: account} do
      grant!(account, "g", 100, multiplier: "0.5")
      assert %{allowed?: true} = authorize(account, 200)
      {:ok, job} = acquire(account, 120)

      assert %{allowed?: true, balance_snapshot: 40} = authorize(account, 80)
      assert %{allowed?: false, reason: "insufficient_credits"} = authorize(account, 81)

      {:ok, _} = MediaJobs.fail(job.id, opts())
      assert %{allowed?: true} = authorize(account, 200)
    end

    test "external API admission skips kind-wide discounts and closed grants", %{account: account} do
      grant!(account, "plan", 100, multiplier: "0.5")
      assert %{allowed?: false, balance_snapshot: 0} = authorize(account, 1, "external_api")

      grant!(account, "api", 100,
        usage: %{"external_api" => true, "credit_multipliers" => %{"media:*" => "0.5"}}
      )

      assert %{allowed?: true, balance_snapshot: 100} = authorize(account, 100, "external_api")
      assert %{allowed?: false} = authorize(account, 101, "external_api")
      assert %{allowed?: true} = authorize(account, 400)
    end
  end

  describe "races" do
    @describetag :committed

    test "charges never spend a hold while its job settles", %{account: account} do
      grant!(account, "g", 1_000)
      {:ok, job} = acquire(account, 600)

      settles = for _ <- 1..3, do: fn -> settle(job, 600) end
      charges = for n <- 1..8, do: fn -> llm(account, "race-#{n}", 100) end
      results = race(settles ++ charges)

      {settled, charged} = Enum.split(results, 3)
      assert Enum.all?(settled, &match?({:ok, %{settled_credits: 600}}, &1))
      assert Enum.count(settled, fn {:ok, job} -> not job.idempotent end) == 1

      paid = for {:ok, charge} <- charged, do: charge.charged_credits - charge.grace_credits
      assert length(paid) == 8
      assert Enum.sum(paid) == 400
      assert ["media_job:" <> _, 600, 0, "charged"] = hd(ledger(account))
      assert grants(account) == %{"g" => {0, 0}}
    end

    test "concurrent jobs never hold more than the grant has", %{account: account} do
      grant!(account, "g", 250)
      results = race(for _ <- 1..6, do: fn -> acquire(account, 100) end)

      assert length(for {:ok, _} = job <- results, do: job) == 2
      assert Enum.count(results, &(&1 == {:error, :insufficient_credits})) == 4
      assert grants(account) == %{"g" => {250, 200}}
    end

    test "a job ends once when success, failure, and an upgrade race", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 60)

      [settled, failed, reduced] =
        race([
          fn -> settle(job, 60) end,
          fn -> MediaJobs.fail(job.id, opts()) end,
          fn -> reduce(account, "g", 100) end
        ])

      assert {:ok, %{status: "revoked"}} = reduced
      assert match?({:ok, _}, settled) != match?({:ok, _}, failed)
      assert [{_remaining, 0}] = Map.values(grants(account))
      assert length(ledger(account)) == if(match?({:ok, _}, settled), do: 1, else: 0)
    end
  end

  describe "locks" do
    @describetag :committed

    test "a job id used as an idempotency key does not wait for that job", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 10)

      Repo.transaction(fn ->
        lock_source_key!(account, job)
        acquired = Task.async(fn -> acquire(account, 10, %{idempotency_key: job.id}) end)
        assert {:ok, %{status: "reserved"}} = Task.await(acquired, :infinity)
      end)
    end

    test "a settlement takes the source key before the account", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 10)

      {:ok, settled} =
        Repo.transaction(fn ->
          lock_source_key!(account, job)
          settled = Task.async(fn -> settle(job, 10) end)
          await_blocked_advisory_lock!()

          assert [[^account]] =
                   rows(
                     "SELECT id FROM billing_accounts WHERE id = $1 FOR NO KEY UPDATE NOWAIT",
                     [account]
                   )

          settled
        end)

      assert {:ok, %{settled_credits: 10}} = Task.await(settled, :infinity)
    end
  end

  describe "revocation while a job runs" do
    test "an upgrade takes what is not held and the job still settles from its grant", %{
      account: account
    } do
      grant!(account, "old", 100, expires_at: @soon)
      {:ok, job} = acquire(account, 40)

      assert {:ok, reduced} = reduce(account, "old", 100)
      assert %{applied_credits: 60, unapplied_credits: 40, status: "revoked"} = reduced
      assert grants(account) == %{"old" => {40, 40}}

      grant!(account, "new", 500)

      assert {:ok, %{settled_credits: 30}} = settle(job, 30)
      # The unused 10 stay on the revoked grant and pay for nothing.
      assert grants(account) == %{"old" => {10, 0}, "new" => {500, 0}}
      assert balance(account) == 500
      assert {:ok, %{grace_credits: 5}} = llm(account, "after", 505)
      assert grants(account)["old"] == {10, 0}
    end

    test "a failed job does not bring revoked credits back", %{account: account} do
      grant!(account, "old", 100)
      {:ok, job} = acquire(account, 40)
      {:ok, _} = reduce(account, "old", 100)
      assert {:ok, _} = MediaJobs.fail(job.id, opts())
      assert balance(account) == 0
      assert {:error, :insufficient_credits} = acquire(account, 1)
    end

    test "a partial reduction leaves the grant active", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 90)

      assert {:ok, %{applied_credits: 10, unapplied_credits: 5, status: "active"}} =
               reduce(account, "g", 15)

      {:ok, _} = MediaJobs.fail(job.id, opts())
      assert balance(account) == 90
    end

    test "a suspended or expired grant still pays its job", %{account: account} do
      grant!(account, "g", 100, expires_at: @soon)
      {:ok, job} = acquire(account, 40, %{deadline_at: DateTime.add(@soon, 2, :day)})
      SQL.query!(Repo, "UPDATE credit_grants SET status = 'suspended'", [])

      assert {:ok, %{settled_credits: 40}} =
               settle(job, 40, %{now: DateTime.add(@soon, 1, :day)})

      assert [[_key, 40, 0, "charged"]] = ledger(account)
      assert grants(account) == %{"g" => {60, 0}}
    end
  end

  describe "lease and deadline" do
    test "an expired lease is claimed once and keeps its hold", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 40, %{lease_seconds: 60})
      {:ok, _healthy} = acquire(account, 1, %{lease_seconds: 600})
      at = DateTime.add(@now, 61, :second)

      assert {:ok, []} = MediaJobs.claim_expired_leases(opts())
      assert %{expired: 0, failed: 0} = MediaJobs.expire_overdue(opts(%{now: at}))

      assert {:ok, [claimed]} = MediaJobs.claim_expired_leases(opts(%{now: at}))
      assert {claimed.id, claimed.status} == {job.id, "reserved"}
      assert {:ok, []} = MediaJobs.claim_expired_leases(opts(%{now: at}))
      assert grants(account) == %{"g" => {100, 41}}
      assert {:ok, %{settled_credits: 40}} = settle(job, 40, %{now: at})
    end

    test "the deadline fails the job, whatever its lease is", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 40, %{lease_seconds: 86_400})
      {:ok, later} = acquire(account, 10, %{deadline_at: @soon, lease_seconds: 86_400})
      {:ok, _} = submit(job, "p1")

      assert {:ok, []} = MediaJobs.claim_expired_leases(opts(%{now: @deadline}))
      assert %{expired: 1, failed: 0} = MediaJobs.expire_overdue(opts(%{now: @deadline}))
      assert %{expired: 0, failed: 0} = MediaJobs.expire_overdue(opts(%{now: @deadline}))

      assert {:ok, %{status: "failed", failure_reason: "deadline_exceeded"}} =
               MediaJobs.get(job.id)

      assert {:ok, %{status: "reserved"}} = MediaJobs.get(later.id)
      assert grants(account) == %{"g" => {100, 10}}
      assert ledger(account) == []
    end

    test "no job starts at or after its deadline", %{account: account} do
      grant!(account, "g", 100)
      assert {:error, :deadline_exceeded} = acquire(account, 40, %{deadline_at: @now})
      assert {:error, :deadline_exceeded} = acquire(account, 40, %{deadline_at: @start})
      assert grants(account) == %{"g" => {100, 0}}

      {:ok, job} = acquire(account, 40, %{idempotency_key: "same"})

      assert {:ok, %{idempotent: true} = again} =
               acquire(account, 40, %{idempotency_key: "same", now: @soon})

      assert again.id == job.id
    end

    test "a late submission or settlement ends the job before the sweeper does", %{
      account: account
    } do
      grant!(account, "g", 100)

      late = [
        &MediaJobs.mark_submitted(&1.id, opts(%{provider_job_id: "p1", now: @deadline})),
        &settle(&1, 40, %{now: @deadline})
      ]

      for finish <- late do
        {:ok, job} = acquire(account, 40)
        assert {:error, :media_job_failed} = finish.(job)

        assert {:ok, %{status: "failed", failure_reason: "deadline_exceeded"}} =
                 MediaJobs.get(job.id)

        assert grants(account) == %{"g" => {100, 0}}
        assert balance(account) == 100
        assert {:error, :media_job_failed} = finish.(job)
      end

      assert ledger(account) == []
      assert %{expired: 0, failed: 0} = MediaJobs.expire_overdue(opts(%{now: @deadline}))
    end

    test "a settled job stays settled after its deadline", %{account: account} do
      grant!(account, "g", 100)
      {:ok, job} = acquire(account, 40)
      {:ok, _} = settle(job, 40)

      assert {:ok, %{status: "succeeded", idempotent: true}} = settle(job, 40, %{now: @soon})
      assert grants(account) == %{"g" => {60, 0}}
    end
  end

  test "the sweeper ends overdue jobs", %{account: account} do
    grant!(account, "g", 100)
    {:ok, job} = acquire(account, 40)
    state = %{interval_ms: 60_000, limit: 10}

    assert {:noreply, ^state} = MediaJobs.Sweeper.handle_info(:run, state)
    assert {:ok, %{status: "failed"}} = MediaJobs.get(job.id)
    assert grants(account) == %{"g" => {100, 0}}
  end

  describe "organization pools" do
    test "an organization's own job holds and settles in the shared pool" do
      org = "org_media_#{unique()}"
      account = account!("ba_teams_#{org}", "bridge", "organization", org)
      {:ok, _pool} = TeamWorkspacePools.ensure_pool(org, account, repo: Repo)
      pool = "ba_team_pool_#{org}"
      grant!(pool, "seats", 1_000)

      assert {:ok, %{payer_billing_account_id: ^pool} = job} = acquire(account, 100)
      assert grants(pool) == %{"seats" => {1_000, 100}}
      assert {:ok, %{settled_credits: 100}} = settle(job, 100)
      assert grants(pool) == %{"seats" => {900, 0}}
      assert balance(pool) == 900
    end

    test "a member's job holds the pool and settles after a suspension" do
      org = "org_media_#{unique()}"
      {member, pool} = member!(org)
      grant!(pool, "seats", 1_000)

      assert {:ok, job} = acquire(member, 100)
      assert job.payer_billing_account_id == pool
      assert grants(pool) == %{"seats" => {1_000, 100}}
      assert balance(pool) == 900

      SQL.query!(
        Repo,
        "UPDATE team_workspace_member_caps SET status = 'suspended', suspended_at = $2 WHERE member_billing_account_id = $1",
        [member, @now]
      )

      assert {:error, :account_inactive} = acquire(member, 1)
      assert {:ok, %{settled_credits: 80}} = settle(job, 80)
      assert grants(pool) == %{"seats" => {920, 0}}
      assert balance(pool) == 920
      assert [[_key, 80, 0, "charged"]] = ledger(member)
    end
  end

  test "the database refuses a hold outside 0..remaining", %{account: account} do
    grant!(account, "g", 10)

    for held <- [-1, 11] do
      assert {:error, %Postgrex.Error{postgres: %{constraint: constraint}}} =
               Repo.transaction(fn ->
                 case SQL.query(
                        Repo,
                        "UPDATE credit_grants SET held_credits = $2 WHERE billing_account_id = $1",
                        [account, held]
                      ) do
                   {:ok, _} -> flunk("held_credits = #{held} was accepted")
                   {:error, error} -> Repo.rollback(error)
                 end
               end)

      assert constraint == "credit_grants_held_credits_check"
    end

    assert rows(
             "SELECT convalidated FROM pg_constraint WHERE conname = 'credit_grants_held_credits_check'",
             []
           ) == [[true]]
  end

  defp acquire(account, list_credits, attrs \\ %{}) do
    %{
      billing_account_id: account,
      idempotency_key: "job-#{unique()}",
      resource_kind: "media",
      provider: "media-test",
      sku: @sku,
      list_credits: list_credits,
      deadline_at: @deadline
    }
    |> Map.merge(attrs)
    |> opts()
    |> MediaJobs.acquire()
  end

  defp submit(job, provider_job_id),
    do: MediaJobs.mark_submitted(job.id, opts(%{provider_job_id: provider_job_id}))

  defp settle(job, quantity, attrs \\ %{}) do
    usage = %{
      surface: "comma",
      typed_sink: false,
      meter_components: [%{component: :output, meter_unit: :unit, quantity: quantity}]
    }

    MediaJobs.settle(job.id, usage |> Map.merge(attrs) |> opts())
  end

  defp opts(attrs \\ %{}), do: Map.merge(%{repo: Repo, now: @now}, attrs)

  defp llm(account, key, quantity) do
    RepoCharges.charge_meter_event(%{
      repo: Repo,
      billing_account_id: account,
      source_key: key,
      resource_kind: "llm",
      provider: "media-test",
      sku: @sku,
      metered_at: @now,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: account,
      typed_sink: false,
      meter_components: [%{component: :output, meter_unit: :unit, quantity: quantity}]
    })
  end

  defp authorize(account, estimated, channel \\ nil) do
    {:ok, decision} =
      FeeControl.authorize(%FeeControl.Request{
        billing_account_id: account,
        resource_kind: "media",
        action: :start,
        provider: "media-test",
        sku: @sku,
        channel: channel,
        checked_at: @now,
        estimated_credits: estimated
      })

    decision
  end

  defp reduce(account, name, credits) do
    Credits.reduce_grant(%{
      repo: Repo,
      billing_account_id: account,
      credit_grant_id: gid(account, name),
      credits: credits,
      idempotency_key: "reduce-#{unique()}",
      reason: "subscription_upgrade_superseded"
    })
  end

  defp grant!(account, name, credits, opts \\ []) do
    usage =
      opts[:usage] ||
        if(opts[:multiplier],
          do: %{"credit_multipliers" => %{"media:*" => opts[:multiplier]}},
          else: %{}
        )

    {:ok, grant} =
      Credits.issue_grant(%{
        repo: Repo,
        id: gid(account, name),
        billing_account_id: account,
        credits: credits,
        valid_from: @start,
        expires_at: opts[:expires_at],
        priority: opts[:priority] || 0,
        source_type: "test",
        source_id: name,
        idempotency_key: name,
        policy_snapshot: %{"usage_credits" => usage}
      })

    grant
  end

  defp gid(account, name), do: "grant_#{account}_#{name}"

  defp account!(account, surface \\ "comma", owner_type \\ "workspace", owner_id \\ nil) do
    :ok =
      Accounts.ensure_account(%{
        repo: Repo,
        billing_account_id: account,
        surface: surface,
        product_owner_type: owner_type,
        product_owner_id: owner_id || account
      })

    account
  end

  defp member!(org) do
    {:ok, pool} = TeamWorkspacePools.ensure_pool(org, "ba_teams_#{org}", repo: Repo)
    member = "ba_team_ws_#{org}"

    {:ok, _cap} =
      TeamWorkspacePools.upsert_member_cap(%{
        repo: Repo,
        member_billing_account_id: member,
        pool_billing_account_id: pool.pool_billing_account_id,
        org_id: org,
        bft_user_id: "user_#{org}",
        comma_user_id: "comma_#{org}",
        workspace_id: org,
        binding_id: "binding_#{org}",
        binding_version: 1,
        cap_credits: 10_000
      })

    {member, pool.pool_billing_account_id}
  end

  defp price!(kind) do
    SQL.query!(
      Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, credits_per_usd, effective_at, version
      ) VALUES ($1, $2, 'media-test', $3, 'output', 'unit', 1, 1000000, $4, 'test')
      ON CONFLICT DO NOTHING
      """,
      ["price_media_test_#{kind}", kind, @sku, @start]
    )
  end

  defp grants(account) do
    for [name, remaining, held] <-
          rows(
            "SELECT source_id, remaining_credits, held_credits FROM credit_grants WHERE billing_account_id = $1",
            [account]
          ),
        into: %{},
        do: {name, {remaining, held}}
  end

  defp ledger(account) do
    rows(
      "SELECT source_key, charged_credits, grace_credits, status FROM credit_ledger WHERE billing_account_id = $1 ORDER BY source_key",
      [account]
    )
  end

  defp balance(account) do
    [[balance]] =
      rows("SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1", [account])

    balance
  end

  defp put_remainder!(account, remainder) do
    rows(
      """
      INSERT INTO meter_rounding_remainders (
        billing_account_id, resource_kind, provider, sku, remainder_credits, updated_at
      ) VALUES ($1, 'media', 'media-test', $2, $3, now())
      """,
      [account, @sku, Decimal.new(remainder)]
    )
  end

  defp lock_source_key!(account, job) do
    rows("SELECT pg_advisory_xact_lock(hashtext($1), hashtext($2))", [
      account,
      "media_job:" <> job.id
    ])
  end

  defp await_blocked_advisory_lock! do
    waiting =
      rows(
        """
        SELECT 1 FROM pg_locks
        WHERE locktype = 'advisory' AND NOT granted
          AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
        """,
        []
      )

    if waiting == [], do: await_blocked_advisory_lock!()
  end

  defp remainder(account) do
    [[remainder]] =
      rows(
        "SELECT remainder_credits FROM meter_rounding_remainders WHERE billing_account_id = $1",
        [account]
      )

    remainder
  end

  defp race(funs) do
    funs |> Enum.map(&Task.async/1) |> Enum.map(&Task.await(&1, :infinity))
  end

  defp delete_committed!(account) do
    SQL.Sandbox.mode(Repo, :auto)

    {:ok, _} =
      Repo.transaction(fn ->
        rows("SET LOCAL session_replication_role = 'replica'", [])

        for table <- ~w(billing_media_jobs credit_ledger meter_rounding_remainders
                        credit_grant_events credit_grants credit_balances),
            do: rows("DELETE FROM #{table} WHERE billing_account_id = $1", [account])

        rows("DELETE FROM billing_accounts WHERE id = $1", [account])
        rows("DELETE FROM meter_pricing_catalog WHERE provider = 'media-test'", [])
      end)
  after
    SQL.Sandbox.mode(Repo, :manual)
  end

  defp rows(query, params), do: SQL.query!(Repo, query, params).rows
  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
