defmodule SalixStore.LLMUsageTest do
  @moduledoc """
  The hourly usage projection (`SalixStore.LLMUsage`): a pass claims the
  latest due day, replaces it, and only that claim may; a read adds a span up
  by the reader's day and is scoped to the tenant's Groups.
  """
  use SystemsClock.Case, async: false

  alias SalixStore.LLMUsage

  @now ~U[2026-12-07 10:00:00Z]

  setup do
    SalixStore.Repo.query!(
      "WITH _a AS (DELETE FROM salix_llm_usage_days) DELETE FROM salix_llm_usage_hours"
    )

    :ok
  end

  defp row(attrs) do
    Map.merge(
      %{
        tenant_id: "tnt_a",
        group_id: "grp_a",
        hour: ~U[2026-12-07 02:00:00Z],
        session_id: "ses_1",
        conversation_id: "cnv_1",
        model: "codex-mini",
        requester: "bft_user|u1",
        recorded_requester: "bft_user|u1",
        account_id: "acc_1",
        recorded: true,
        calls: 2,
        unpriced_calls: 0,
        input: 1_000,
        output: 100,
        cache_read: 600,
        cache_write: 0,
        cost: 0.5
      },
      attrs
    )
  end

  test "a pass claims today first, then the days before, and settles a day a day after it ends" do
    assert {:ok, %{day: ~D[2026-12-07]} = today} = LLMUsage.claim(@now)
    assert :ok = LLMUsage.replace(today, [row(%{})], @now)

    # Today is not due again for five minutes; yesterday is next.
    assert {:ok, %{day: ~D[2026-12-06]} = yesterday} = LLMUsage.claim(@now)
    assert :ok = LLMUsage.replace(yesterday, [], @now)

    later = DateTime.add(@now, 2 * 86_400, :second)
    assert {:ok, %{day: ~D[2026-12-09]}} = LLMUsage.claim(later)
    assert {:ok, %{day: ~D[2026-12-08]}} = LLMUsage.claim(later)
    # Today's earlier day is past its settling time: read once more, then settled.
    assert {:ok, %{day: ~D[2026-12-07]} = again} = LLMUsage.claim(later)
    assert :ok = LLMUsage.replace(again, [row(%{})], later)

    [[settled]] =
      SalixStore.Repo.query!("SELECT settled FROM salix_llm_usage_days WHERE day = '2026-12-07'").rows

    assert settled
  end

  test "a replace writes the day's rows, drops those no longer read, and loses to a newer claim" do
    {:ok, claim} = LLMUsage.claim(@now)
    :ok = LLMUsage.replace(claim, [row(%{}), row(%{session_id: "ses_2", calls: 1})], @now)

    soon = DateTime.add(@now, 400, :second)
    {:ok, claim} = LLMUsage.claim(soon)
    :ok = LLMUsage.replace(claim, [row(%{calls: 5})], soon)

    assert [%{calls: 5, session_id: "ses_1"}] = SalixStore.Repo.all(LLMUsage.Hour)

    # A pass that took longer than its claim cannot overwrite the next one.
    late = DateTime.add(soon, 400, :second)
    {:ok, stale} = LLMUsage.claim(late)
    {:ok, _fresh} = LLMUsage.claim(DateTime.add(late, 200, :second))
    assert {:error, :claim_lost} = LLMUsage.replace(stale, [], late)
    assert [%{calls: 5}] = SalixStore.Repo.all(LLMUsage.Hour)
  end

  test "a report adds up the tenant's Groups by the reader's day" do
    {:ok, claim} = LLMUsage.claim(@now)

    :ok =
      LLMUsage.replace(
        claim,
        [
          row(%{hour: ~U[2026-12-07 02:00:00Z]}),
          # Both hours are the 7th in UTC+8.
          row(%{hour: ~U[2026-12-07 00:00:00Z], session_id: "ses_3"}),
          row(%{group_id: "grp_other", session_id: "ses_4"}),
          row(%{tenant_id: "tnt_b", session_id: "ses_5"})
        ],
        @now
      )

    span = %{
      from: ~U[2026-12-06 16:00:00Z],
      to: ~U[2026-12-07 16:00:00Z],
      year_from: ~U[2025-12-07 16:00:00Z],
      offset: 480
    }

    assert {:ok, %{rows: [row], conversations: true, year: [year]}} =
             LLMUsage.report("tnt_a", ["grp_a"], span)

    assert %{day: ~D[2026-12-07], calls: 4, input: 2_000, cost: 1.0, requester: "bft_user|u1"} =
             row

    assert %{day: ~D[2026-12-07], tokens: 2_200} = year

    # The year of one entry the page shows is of that entry alone.
    assert {:ok, %{year: []}} =
             LLMUsage.report("tnt_a", ["grp_a"], Map.put(span, :only, {:model, "other"}))

    assert {:ok, %{year: [%{tokens: 2_200}]}} =
             LLMUsage.report(
               "tnt_a",
               ["grp_a"],
               Map.put(span, :only, {:requester, "bft_user|u1"})
             )

    assert {:ok, %{"input" => 2_000, "output" => 200, "cache_read" => 1_200}} =
             LLMUsage.totals("tnt_a", "grp_a", ~U[2026-12-01 00:00:00Z])
  end
end
