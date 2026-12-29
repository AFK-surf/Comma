defmodule SalixIM.Ports.ReflectionLoopWake do
  @moduledoc "The product decides whether a preset Task has work for this tick."
  @callback enabled?() :: boolean()
  @callback wake(String.t(), String.t()) :: {:deliver, String.t()} | {:skip, atom()}
  @callback wake(String.t(), String.t(), map()) :: {:deliver, String.t()} | {:skip, atom()}
  @optional_callbacks [wake: 3, enabled?: 0]

  def check_enabled do
    case SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate) do
      nil ->
        {:skip, :gate_missing}

      module ->
        if Code.ensure_loaded?(module) and function_exported?(module, :enabled?, 0) do
          if module.enabled?(), do: :ok, else: {:skip, :disabled}
        else
          :ok
        end
    end
  end

  def wake(group, cadence, wake_ctx \\ %{}) do
    case SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate) do
      nil ->
        {:skip, :gate_missing}

      module ->
        if Code.ensure_loaded?(module) and function_exported?(module, :wake, 3) do
          module.wake(group, cadence, wake_ctx)
        else
          module.wake(group, cadence)
        end
    end
  end
end
