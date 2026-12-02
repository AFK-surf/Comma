defmodule SalixIM.FeishuCalendarContract do
  @moduledoc """
  Executable prompt contract for Feishu Google Calendar creation parity.

  These clauses are shared by the provider manual, the live Router guidance,
  and the provider E2E harness. Keeping them as production-owned values makes
  the tests fail when an account-selection or exact-readback guarantee is
  removed from the prompt that the model actually receives.
  """

  alias SalixIM.Provider.LarkSuite.CalendarContract

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @doc "Complete production instruction used in Feishu Router prompts and manuals."
  @spec instruction() :: String.t()
  def instruction(), do: CalendarContract.instruction(@region)

  @doc "Clause requiring an explicit choice before mutation when several accounts are active."
  defdelegate account_selection_clause(), to: CalendarContract

  @doc "Clause requiring the chosen account id on every mutation/readback call."
  defdelegate account_pinning_clause(), to: CalendarContract

  @doc "Clause requiring exact post-create readback before success is claimed."
  defdelegate readback_clause(), to: CalendarContract

  @doc "Clause keeping creation independent from optional Calendar notifications."
  defdelegate notification_clause(), to: CalendarContract
end
