defmodule SalixIM.TriageWorkerLoopFixtureTest do
  use ExUnit.Case, async: true

  alias SalixIM.Triage.Investigation

  test "Investigation.valid_decision?/1 accepts canonical decisions and rejects malformed shapes" do
    assert Investigation.valid_decision?(%{
             "kind" => "reply",
             "text" => "PR #5451 is still open.",
             "source_refs" => ["slack://T_AFK/C_ENG/1795200600.000100/1795200600.000100"]
           })

    assert Investigation.valid_decision?(%{
             "kind" => "reaction",
             "emoji" => "eyes",
             "source_refs" => ["slack://T_AFK/C_ENG/1795200600.000100/1795200600.000100"]
           })

    assert Investigation.valid_decision?(%{
             "kind" => "silence",
             "reason_code" => "already_handled",
             "reason" => "Answered by a teammate.",
             "source_refs" => []
           })

    refute Investigation.valid_decision?(%{
             "kind" => "reply",
             "text" => "Answer",
             "reason" => "Extra key",
             "source_refs" => []
           })

    refute Investigation.valid_decision?(%{
             "kind" => "silence",
             "reason_code" => "invalid_code",
             "reason" => "Bad code",
             "source_refs" => []
           })

    refute Investigation.valid_decision?(%{
             "kind" => "reaction",
             "emoji" => "eyes",
             "source_refs" => []
           })
  end
end
