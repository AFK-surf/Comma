defmodule SalixIM.Ports.TaskTitleRefiner do
  @moduledoc """
  Port between `SalixIM` and the LLM-backed dynamic Task title refiner.

  `salix_im` does not depend on `salix_agent` at runtime; `salix_web` implements
  this port with `SalixAgent.DependencyRunner`, `SalixAgent.Titles`, and
  `SalixAgent.LLM`.
  """

  @callback schedule(
              tenant_id :: String.t(),
              conversation_id :: String.t(),
              fun :: (-> :ok)
            ) :: :ok | {:error, term()}

  @callback refine(request :: map(), identity :: map()) ::
              {:ok, :keep | {:update, String.t()}} | {:error, term()}
end
