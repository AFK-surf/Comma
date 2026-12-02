defmodule SalixIM.Ports.CollaborationWakeGate do
  @moduledoc """
  Runtime-independent lightweight pre-wake classification port for
  Collaborative Tasks (`SalixIM.CollaborationWakeGate`).

  Given a bounded structured snapshot of recent messages in an active
  Collaborative Task where the newest messages did not explicitly name the
  Worker, returns `{:ok, :wake}` when the messages are clearly addressed to the
  Worker, `{:ok, :silence}` otherwise, or `{:error, reason}` (which callers
  treat as fail-closed silent).
  """

  @callback evaluate(request :: map(), identity :: map()) ::
              {:ok, :wake | :silence} | {:error, term()}

  @spec evaluate(map(), map()) :: {:ok, :wake | :silence} | {:error, term()}
  def evaluate(request, identity) when is_map(request) and is_map(identity) do
    case SystemsRuntime.get_env(:salix_im, :collaboration_wake_gate_mod) do
      nil -> {:error, :not_configured}
      mod when is_atom(mod) -> mod.evaluate(request, identity)
      _other -> {:error, :not_configured}
    end
  end
end
