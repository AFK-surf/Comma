defmodule SalixAgent.Meetings do
  @moduledoc "Group-scoped runtime seam for Router-owned meeting tools."

  alias SalixAgent.GroupRuntime

  @callback join(String.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  @callback leave(String.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  @callback get(String.t(), map()) :: {:ok, map()} | {:ok, map(), map() | nil} | {:error, term()}

  @callback summary_materials(String.t(), map(), map()) :: term()
  @callback submit_summary(String.t(), map(), map()) :: term()
  @callback personal_bot_enabled?(String.t()) :: boolean()
  @optional_callbacks leave: 3,
                      summary_materials: 3,
                      submit_summary: 3,
                      personal_bot_enabled?: 1

  def summary_materials(agent_id, params, tool_context),
    do: call(agent_id, :summary_materials, [params, tool_context])

  def submit_summary(agent_id, params, tool_context),
    do: call(agent_id, :submit_summary, [params, tool_context])

  def join(agent_id, params, tool_context),
    do: call(agent_id, :join, [params, tool_context])

  def leave(agent_id, params, tool_context),
    do: call(agent_id, :leave, [params, tool_context])

  def get(agent_id, params), do: call(agent_id, :get, [params])

  def personal_bot_enabled?(agent_id) when is_binary(agent_id) and agent_id != "" do
    call(agent_id, :personal_bot_enabled?, []) == true
  rescue
    _ -> false
  end

  def personal_bot_enabled?(_agent_id), do: false

  defp call(agent_id, command, args) do
    GroupRuntime.call(
      agent_id,
      :meeting_mod,
      :meeting_not_configured,
      command,
      args
    )
  end
end
