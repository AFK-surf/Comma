defmodule SalixIM.Ports.OwnerAlerts do
  @moduledoc """
  Problems a Group's owners should know of, handed to the product that emails
  them: the module of `SalixAgent.Ports.OwnerAlerts`
  (`config :salix_agent, :owner_alerts`), which names the kinds and their
  facts. Facts are counts, never message text, chat or person. Without a
  module an alert goes nowhere. A failing one is logged and answered as
  `{:error, :owner_alert_failed}`, for a caller that must not lose it.
  """

  require Logger

  @spec notify(String.t(), String.t(), String.t(), map()) :: :ok | {:error, :owner_alert_failed}
  def notify(group_id, kind, ref, facts)
      when is_binary(group_id) and is_binary(ref) and is_map(facts) do
    case SystemsRuntime.get_env(:salix_agent, :owner_alerts) do
      nil -> :ok
      module -> module.owner_alert(group_id, kind, ref, facts)
    end

    :ok
  rescue
    exception ->
      Logger.warning("owner_alert_failed kind=#{kind} #{inspect(exception.__struct__)}")
      {:error, :owner_alert_failed}
  catch
    kind_of, _reason ->
      Logger.warning("owner_alert_failed kind=#{kind} #{kind_of}")
      {:error, :owner_alert_failed}
  end
end
