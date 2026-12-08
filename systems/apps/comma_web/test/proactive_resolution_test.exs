defmodule CommaWeb.ProactiveResolutionTest do
  use ExUnit.Case, async: true

  alias CommaWeb.ProactiveResolution

  test "extracts semver and build targets and compares them monotonically within the same release track" do
    older =
      ProactiveResolution.extract_target(%{
        "title" => "App Store Connect: Comma 1.0.5 (27) has one or more issues",
        "url" => "https://outlook.office.com/mail/id/105"
      })

    newer =
      ProactiveResolution.extract_target(%{
        "title" => "App Store Connect: Comma 1.0.6 (27) is ready to test on TestFlight",
        "url" => "https://outlook.office.com/mail/id/106"
      })

    next_release =
      ProactiveResolution.extract_target(%{
        "title" => "App Store Connect: Comma 1.0.7 (28) failed processing",
        "url" => "https://outlook.office.com/mail/id/107"
      })

    other_app =
      ProactiveResolution.extract_target(%{
        "title" => "App Store Connect: Medalsmith 1.0.4 (12) failed processing",
        "url" => "https://outlook.office.com/mail/id/ms104"
      })

    assert older["version"] == [1, 0, 5]
    assert older["build"] == 27
    assert newer["version"] == [1, 0, 6]
    assert newer["build"] == 27

    assert ProactiveResolution.compare_targets(older, newer) == :older
    assert ProactiveResolution.compare_targets(newer, newer) == :equal
    assert ProactiveResolution.compare_targets(next_release, newer) == :newer
    assert ProactiveResolution.compare_targets(other_app, newer) == :unrelated
  end

  test "different GitHub repositories never compare as the same track" do
    a =
      ProactiveResolution.extract_target(%{
        "title" => "iOS TestFlight 1.0.5 (27) failed",
        "url" => "https://github.com/AFK-surf/Cue/actions/runs/100"
      })

    b =
      ProactiveResolution.extract_target(%{
        "title" => "iOS TestFlight 1.0.6 (27) succeeded",
        "url" => "https://github.com/motion-space/medalsmith/actions/runs/200"
      })

    assert ProactiveResolution.compare_targets(a, b) == :unrelated
  end

  test "superseded_by_closed_matter? blocks late older failure without affecting newer versions or non-versioned items" do
    closed_matter = %{
      "id" => "m1",
      "key" => "[\"ca_outlook\",\"tf-105\"]",
      "subject" => "Comma 1.0.5 (27) rejected",
      "state" => "handled",
      "resolution" => %{
        "kind" => "resolved",
        "title" => "Comma 1.0.6 (27) is ready to test on TestFlight",
        "target" =>
          ProactiveResolution.extract_target(
            "App Store Connect: Comma 1.0.6 (27) is ready to test on TestFlight"
          )
      }
    }

    late_105_failure = %{
      "title" => "iOS TestFlight failed for Comma 1.0.5 (27) (attempt 3)",
      "excerpt" => "Bundle version 27 rejected for Comma 1.0.5."
    }

    assert {:superseded, ^closed_matter} =
             ProactiveResolution.superseded_by_closed_matter?(late_105_failure, [closed_matter])

    newer_107_failure = %{
      "title" => "iOS TestFlight failed for Comma 1.0.7 (28)",
      "excerpt" => "Signing error on Comma 1.0.7 (28)."
    }

    refute ProactiveResolution.superseded_by_closed_matter?(newer_107_failure, [closed_matter])

    plain_email = %{
      "title" => "Comma customer asking about billing invoice",
      "excerpt" => "Could you resend our Q4 invoice?"
    }

    refute ProactiveResolution.superseded_by_closed_matter?(plain_email, [closed_matter])

    different_app_same_platform = %{
      "title" => "App Store Connect: PinShot 1.0.2 (10) TestFlight build failed",
      "excerpt" => "Upload rejected on TestFlight."
    }

    refute ProactiveResolution.superseded_by_closed_matter?(
             different_app_same_platform,
             [closed_matter]
           )
  end
end
