defmodule SalixIM.Provider.LarkSuite.CalendarContract do
  @moduledoc """
  Executable prompt contract for Feishu and Lark Google Calendar creation parity.

  These clauses are shared by the provider manual, the live Router guidance,
  and the provider E2E harness. Keeping them as production-owned values makes
  the tests fail when an account-selection or exact-readback guarantee is
  removed from the prompt that the model actually receives.
  """

  @connection_clause "Call composio.list_connections and require an ACTIVE googlecalendar connection. If none exists, guide the user through authorization."
  @account_selection_clause "When more than one googlecalendar connection is ACTIVE and the user has not already selected one, stop before any Calendar mutation and ask which account to use."
  @account_pinning_clause "After an account is selected, pin its connected_account_id on every Calendar execute call."
  @notification_clause "Calendar-notification configuration is not a prerequisite for creation."
  defp attendee_clause(region),
    do:
      "Resolve structured_mentions through im_api.#{region.provider}.get_user and require email, exact time, and timezone before creating anything."

  @creation_clause "Inspect the Google Calendar Composio create tool and create one event with Google Meet conference data and attendee updates."
  @readback_clause "After creation, read back the exact event and confirm success only when event id, calendar, exact time and timezone, attendees, and Meet URL match."
  @reminder_clause "Calendar start notification is separately configured; do not promise it after creation, and create a schedule.create reminder only when the user explicitly requests a separate reminder."

  def instruction(region) do
    [
      "For a Google Calendar meeting, use the same group-scoped Composio path as Slack.",
      @connection_clause,
      @account_selection_clause,
      @account_pinning_clause,
      @notification_clause,
      attendee_clause(region),
      @creation_clause,
      @readback_clause,
      @reminder_clause
    ]
    |> Enum.join(" ")
  end

  def account_selection_clause, do: @account_selection_clause

  def account_pinning_clause, do: @account_pinning_clause

  def readback_clause, do: @readback_clause

  def notification_clause, do: @notification_clause
end
