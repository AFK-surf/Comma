defmodule SalixIM.LarkCalendarContract do
  @moduledoc """
  What the Agent is told about making a Google Calendar meeting for a person
  who asked in Lark.

  The Lark manual and the Lark Router guidance both read these clauses, so
  the two cannot drift apart. The clauses are the Feishu ones
  (`SalixIM.FeishuCalendarContract`), with the Lark operation names.
  """

  alias SalixIM.Provider.LarkSuite.CalendarContract

  @region SalixIM.Provider.LarkSuite.Region.lark()

  @doc "The whole instruction, as the Lark Router guidance and the Lark manual give it."
  @spec instruction() :: String.t()
  def instruction(), do: CalendarContract.instruction(@region)
end
