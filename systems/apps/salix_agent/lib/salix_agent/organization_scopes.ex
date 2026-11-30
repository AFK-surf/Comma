defmodule SalixAgent.OrganizationScopes do
  @moduledoc """
  Organization grants on the commands an activation consumed: the sealed
  `meeting_preparation` or `triage_investigation` scope of each consumed input
  whose `authority` says a person or an assigned agent commanded it.
  """

  require SalixAgent.InternalSession
  alias SalixAgent.InternalSession

  @doc "The scopes of `kind` on the consumed commands of `source_message_ids`."
  def of(session, source_message_ids, kind \\ "meeting_preparation") do
    InternalSession.organization_scopes(handle(session), List.wrap(source_message_ids), kind)
  end

  defp handle(session) when InternalSession.is_session(session), do: session
  defp handle(session) when is_map(session), do: InternalSession.open_envelope(session)
  defp handle(_session), do: InternalSession.open(%{})
end
