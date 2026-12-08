defmodule Comma.GdprReplyTest do
  use ExUnit.Case, async: true

  alias Comma.GdprReply

  @forbidden_id_pattern ~r/\b(?:usr|wsp|ten|grp|agt|cnv1|ses|op|stn|req|org|cus|sub|inv|salix_gk|salix_vk|salix|bft|cft)_[A-Za-z0-9_-]{3,}\b/i
  @uuid_pattern ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i
  @forbidden_internal_terms [
    "deleted.comma.invalid",
    "Salix",
    "ClickHouse",
    "Boruta",
    "Oban",
    "ExternalOperation",
    "TenantErasure",
    "TenantPurge",
    "Photon",
    "Composio"
  ]

  defp assert_sanitized_summary!(draft) do
    assert is_binary(draft["subject"]) and draft["subject"] != ""
    assert is_binary(draft["body"]) and draft["body"] != ""

    full_text = draft["subject"] <> "\n" <> draft["body"]

    refute Regex.match?(@forbidden_id_pattern, full_text),
           "draft leaked prefixed internal identifier: #{inspect(full_text)}"

    refute Regex.match?(@uuid_pattern, full_text),
           "draft leaked UUID: #{inspect(full_text)}"

    for term <- @forbidden_internal_terms do
      refute String.contains?(String.downcase(full_text), String.downcase(term)),
             "draft leaked internal term #{inspect(term)}"
    end

    # Summary-only: no itemized bullet or numbered checklists.
    refute Regex.match?(~r/^\s*(?:[-*•]|\d+\.)\s+/m, draft["body"]),
           "draft should be a concise summary, not an itemized checklist"
  end

  test "acknowledgement draft is a clean, summary-only reply without internal identifiers" do
    draft = GdprReply.acknowledgement()
    assert_sanitized_summary!(draft)
    assert draft["body"] =~ "within one month of receipt of your request"
  end

  test "completion draft covers all boolean combinations truthfully with zero internal identifiers" do
    for paid <- [false, true], team <- [false, true] do
      draft = GdprReply.completion(has_paid_billing: paid, has_team_memberships: team)
      assert_sanitized_summary!(draft)

      assert draft["body"] =~ "active personal workspace content"
      assert draft["body"] =~ "non-profile usage and metering ledger records"
      assert draft["body"] =~ "https://ico.org.uk"

      if paid do
        assert draft["body"] =~ "statutory billing and tax records for up to 7 years"
      else
        refute draft["body"] =~ "7 years"
        refute draft["body"] =~ "No paid billing records exist"
      end

      if team do
        assert draft["body"] =~ "shared team or organisation workspaces"
      else
        refute draft["body"] =~ "shared team or organisation workspaces"
      end
    end
  end
end
