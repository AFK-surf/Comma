defmodule Comma.GdprReply do
  @moduledoc """
  Deterministic, sanitized summary-only GDPR Article 17 reply templates.

  By construction, templates never interpolate database identifiers (user,
  workspace, tenant, group, agent, operation, or provider IDs) or recipient PII
  (email address, display name), and always return concise summaries rather than
  itemized internal inventories.
  """

  @acknowledgement_subject "Re: Data erasure request and account closure"
  @completion_subject "Re: Data erasure request and account closure"

  @doc """
  Returns the summary-only acknowledgement draft for an incoming GDPR erasure
  and account-closure request.
  """
  @spec acknowledgement() :: map()
  def acknowledgement do
    %{
      "subject" => @acknowledgement_subject,
      "body" =>
        Enum.join(
          [
            "Hello,",
            "Sorry to hear you're leaving. We have received your request to close your Comma account and delete the data you listed in your email, and we are processing it.",
            "We will confirm in writing once the deletion is complete—within one month of receipt of your request—along with a summary of any limited records we are legally required or permitted to retain.",
            "If you did not submit this request, please reply to this email immediately.",
            "Best regards,\nComma Support"
          ],
          "\n\n"
        )
    }
  end

  @doc """
  Returns the summary-only written completion confirmation draft.

  Only accepts two boolean facts:
    * `:has_paid_billing` — whether paid subscription/purchase records exist for
      the account (adds the 7-year statutory tax and billing retention clause).
    * `:has_team_memberships` — whether the account belonged to shared team or
      organization workspaces (notes that shared team workspace content remains
      with those workspaces).
  """
  @spec completion(keyword() | map()) :: map()
  def completion(opts \\ [])

  def completion(opts) when is_map(opts) do
    completion(
      has_paid_billing:
        Map.get(opts, :has_paid_billing, Map.get(opts, "has_paid_billing", false)),
      has_team_memberships:
        Map.get(opts, :has_team_memberships, Map.get(opts, "has_team_memberships", false))
    )
  end

  def completion(opts) when is_list(opts) do
    paid_billing? = Keyword.get(opts, :has_paid_billing, false) == true
    team_memberships? = Keyword.get(opts, :has_team_memberships, false) == true

    erasure_summary =
      [
        "Your Comma account has been closed, and we have deleted or revoked your personal profile, active personal workspace content (messages, tasks, files, digests, and memory), connected service content and authorisations, enrolled device records and all issued credentials, tokens, and API keys, as well as associated product analytics and non-billing usage records.",
        "Relevant sub-processors have been handled accordingly, and content processed through third-party AI model APIs is subject to those providers' limited-duration or zero-retention API terms and is not used for model training."
      ] ++
        if team_memberships? do
          [
            "Content you contributed to shared team or organisation workspaces remains with those workspaces."
          ]
        else
          []
        end

    retention_clauses =
      [
        "an anonymised anti-abuse record containing only a one-way cryptographic hash of your email address (no name, readable email, or profile data; Article 6(1)(f))",
        "a de-identified security revocation record for up to 31 days and service/security logs for 12–24 months (Article 6(1)(f) and Article 17(3)(e))",
        "account-linked non-profile usage and metering ledger records",
        "this compliance correspondence for up to 3 years (Article 5(2) and Article 17(3)(e))",
        "and encrypted rolling backups that cannot be edited individually and expire automatically within 35 days without being used to restore your data"
      ] ++
        if paid_billing? do
          [
            "together with statutory billing and tax records for up to 7 years to meet legal accounting obligations (Article 6(1)(c) and Article 17(3)(b))"
          ]
        else
          []
        end

    retention_summary =
      "In accordance with Article 17(3) and Article 6 of the GDPR / UK GDPR, we retain only strictly limited non-profile records: " <>
        Enum.join(retention_clauses, ", ") <> "."

    %{
      "subject" => @completion_subject,
      "body" =>
        Enum.join(
          [
            "Hello,",
            "We have completed your data erasure and account closure request.",
            Enum.join(erasure_summary, " "),
            retention_summary,
            "If you have any questions, please reply to this email. You also have the right to lodge a complaint with the UK Information Commissioner's Office (https://ico.org.uk) or your local data protection supervisory authority.",
            "Best regards,\nComma Support"
          ],
          "\n\n"
        )
    }
  end
end
