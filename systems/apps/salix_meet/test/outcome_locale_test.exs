defmodule SalixMeet.OutcomeLocaleTest do
  use ExUnit.Case, async: true
  alias SalixMeet.Outcome

  test "Slack receives English notices while the default remains Chinese" do
    for code <-
          ~w(admission_denied meeting_full removed_from_meeting admission_timeout meet-rejected) do
      state = %{"reason_code" => code}
      assert Outcome.notice(state) =~ ~r/\p{Han}/u
      assert Outcome.notice(state, "en") =~ ~r/^[A-Za-z .]+$/
    end

    state = %{
      "status" => "failed",
      "reason_code" => "removed_from_meeting",
      "artifacts" => %{"audio" => %{"path" => "recording"}}
    }

    assert Outcome.notice(state) =~ "不完整"
    assert Outcome.notice(state, "en") =~ "may be incomplete"

    for locale <- ["en-US", "en_GB", " EN_us ", "En-GB"] do
      assert Outcome.notice(state, locale) == Outcome.notice(state, "en")
      assert Outcome.text("meeting_full", locale) == Outcome.text("meeting_full", "en")
    end

    assert is_nil(Outcome.text("unknown", "en"))
  end
end
