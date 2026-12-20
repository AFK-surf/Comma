defmodule SalixVerifiedKernel.Session.StorageAddress do
  @moduledoc false

  alias SalixVerifiedKernel.Session.Data

  def key(agent, session) when is_binary(agent) and is_binary(session) do
    "agents/" <>
      agent <>
      "/internal_runtime/sessions/" <>
      Data.hex(Data.sha256(session)) <> "/state.etf.zst"
  end

  def agrees?(state, object_key) do
    case {Data.get_in_map(state, :agent_id), Data.get_in_map(state, :session_id)} do
      {agent, session} when is_binary(agent) and is_binary(session) ->
        object_key === key(agent, session)

      _ ->
        false
    end
  end
end
