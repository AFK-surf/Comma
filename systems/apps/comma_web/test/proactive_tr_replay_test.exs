defmodule CommaWeb.ProactiveTrReplayTest do
  use ExUnit.Case, async: true

  alias CommaWeb.ProactiveReplay

  @case_path Path.expand("fixtures/proactive_replay/cross_space_tr_2026_12_10.json", __DIR__)

  test "the cross-space golden story and its four counterexamples replay deterministically" do
    reports = @case_path |> ProactiveReplay.load!() |> ProactiveReplay.run_cross_space()
    by_name = Map.new(reports, &{&1["scenario"], &1})

    for report <- reports do
      assert report["checks"] != [], report["scenario"]

      assert Enum.all?(report["checks"], & &1["ok"]),
             inspect({report["scenario"], report["checks"], report["lane"]})
    end

    assert length(reports) == 5

    golden = by_name["golden_slack_goal_github_narrows_a_plus_b_to_a"]
    # The linked issue names the thread back: a mutual ticket edge.
    assert [%{"kind" => "ticket", "mutual" => true, "read_status" => "verified"}] =
             golden["edges"]

    assert golden["draft"] =~ "## Deferred"

    # The owner's later "hold off" changes the evidence revision of the same root.
    deferral = by_name["counter_owner_defers_withdraws_draft"]
    assert deferral["root_key"] == golden["root_key"]
    refute deferral["evidence_rev"] == golden["evidence_rev"]

    # The same replay twice gives the same result.
    assert @case_path |> ProactiveReplay.load!() |> ProactiveReplay.run_cross_space() == reports
  end

  test "a forged citation rejects the whole draft" do
    kase = ProactiveReplay.load!(@case_path)
    [golden | _] = kase["scenarios"]

    forged =
      put_in(golden, ["prd", "agreed_scope"], [
        %{"text" => "Ship A and B.", "cites" => ["root#9999.000000"]}
      ])

    [report] = ProactiveReplay.run_cross_space(%{kase | "scenarios" => [forged]})
    assert report["lane"] == "R_failed:invalid_citation"
    assert report["draft"] == nil
  end

  test "a silent PRD call is toolless, records without charging and caps max_tokens" do
    opts =
      CommaWeb.RecommendationRenderer.proactive_prd_options(
        [max_tokens: 16_000, response_format: %{"type" => "json_object"}, model: "m"],
        %{"billing_account_id" => "acct"},
        CommaWeb.ProactivePrd.max_tokens()
      )

    assert opts["max_tokens"] == 4_096
    assert opts["settlement"] == "record"
    assert opts["entrypoint"] == "comma_proactive_prd"
    assert opts["actor_type"] == "system"
    refute Map.has_key?(opts, "response_format")
  end

  test "the evidence revision changes when a contributing edge is read with another account" do
    {:ok, anchor} =
      SalixStore.ProactiveKernel.anchor(
        "https://acme.slack.com/archives/C0FEATURE1/p1796900000000100"
      )

    thread = %{
      "complete" => true,
      "messages" => [
        %{
          "id" => "1.000100",
          "author_id" => "U1",
          "text" => "See https://github.com/acme/billing/issues/42"
        }
      ]
    }

    issue = %{"messages" => [%{"id" => "9001", "author_id" => "2", "text" => "Ship A."}]}

    read = fn github_user ->
      grants = %{
        "slack" => %{
          source: %{"connectionId" => "ca_slack"},
          identity: %{},
          subject: "slack:T:U1"
        },
        "github" => %{
          source: %{"connectionId" => "ca_github"},
          identity: %{},
          subject: "github::" <> github_user
        }
      }

      scope = %{owner_id: "u", workspace_id: "w", grants: grants}
      root = Comma.ProactiveRootIdentity.root("u", "w", "slack:T:U1", anchor)

      port = fn
        _op, %{"type" => "slack"}, _scope ->
          {:ok, Map.put(thread, "subject", "slack:T:U1")}

        _op, %{"type" => "github"}, _scope ->
          {:ok,
           issue |> Map.put("subject", "github::" <> github_user) |> Map.put("content", "Ship A.")}
      end

      {:ok, result} =
        CommaWeb.ProactiveAnchorRead.read(scope, root, :none, %{sources: %{read: port}})

      result["evidence_rev"]
    end

    refute read.("1001") == read.("2002")
    assert read.("1001") == read.("1001")
  end

  test "the rerun quiet period reads real message times, never ids" do
    now = DateTime.to_unix(~U[2026-12-10 10:00:00Z], :millisecond)
    edited = fn ago -> DateTime.from_unix!(now - ago, :millisecond) |> DateTime.to_iso8601() end

    # GitHub: numeric comment ids, ISO times.
    github = fn ago ->
      %{
        "messages" => [
          %{"id" => "issue-7", "edited_ts" => edited.(3_600_000)},
          %{"id" => "501", "ts" => edited.(ago), "edited_ts" => edited.(ago)}
        ]
      }
    end

    refute CommaWeb.ProactiveTr.quiet_at?(github.(60_000), now)
    assert CommaWeb.ProactiveTr.quiet_at?(github.(181_000), now)

    # Slack: Unix seconds.
    slack = %{"messages" => [%{"id" => "1.0", "ts" => "#{div(now - 120_000, 1000)}.000100"}]}
    refute CommaWeb.ProactiveTr.quiet_at?(slack, now)

    # No readable time is not quiet, whatever the ids look like.
    refute CommaWeb.ProactiveTr.quiet_at?(%{"messages" => [%{"id" => "1700000000.000100"}]}, now)
  end
end
