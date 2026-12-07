defmodule SalixWeb.LLMUsageRollupTest do
  @moduledoc """
  What the rollup makes of a day of ClickHouse rows: calls of one hour,
  Session, model, person and account become one priced row; a call whose
  counters were not reported is not priced but counted.
  """
  use ExUnit.Case, async: true

  alias SalixWeb.LLMUsageRollup

  defp call(attrs) do
    Map.merge(
      %{
        "tenant_id" => "tnt_a",
        "group_id" => "grp_a",
        "hour" => "1796608800",
        "session" => "ses_1",
        "model_id" => "codex-mini",
        "person" => "",
        "account" => "",
        "tier" => 0,
        "reported" => 1,
        "recorded" => 1,
        "calls" => "3",
        "input" => "30000",
        "output" => "3000",
        "cache_read" => "20000",
        "cache_write" => "0"
      },
      attrs
    )
  end

  test "calls of one hour, Session and model are one priced row" do
    [row] = LLMUsageRollup.hours([call(%{}), call(%{"reported" => 0, "calls" => "1"})])

    assert %{calls: 4, unpriced_calls: 1, input: 60_000, output: 6_000, recorded: true} = row
    assert row.cost > 0
    assert row.hour == ~U[2026-12-07 02:00:00Z]
  end

  test "a model without a list price is counted but not priced" do
    [row] = LLMUsageRollup.hours([call(%{"model_id" => "no-such-model"})])
    assert %{calls: 3, unpriced_calls: 3, cost: +0.0} = row
  end
end
