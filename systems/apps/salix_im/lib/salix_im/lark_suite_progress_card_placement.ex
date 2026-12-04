defmodule SalixIM.LarkSuiteProgressCardPlacement do
  @moduledoc false
  @callback ensure_started(String.t(), map()) :: {:ok, pid()} | {:error, term()}
  @callback local_owner?(String.t()) :: boolean()
  @callback cast(String.t(), map(), term()) :: :ok

  def ensure_started(agent_id, target), do: impl().ensure_started(agent_id, target)

  @doc "Sends `message` to the chat's card actor, if one runs; never starts one."
  def cast(agent_id, target, message), do: impl().cast(agent_id, target, message)

  def local_owner?(agent_id), do: impl().local_owner?(agent_id)

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :lark_suite_progress_card_placement, __MODULE__.Local)

  defmodule Local do
    @moduledoc false
    @behaviour SalixIM.LarkSuiteProgressCardPlacement
    def ensure_started(agent_id, target),
      do: SalixIM.LarkSuiteProgressCard.ensure_local(agent_id, target)

    def local_owner?(_agent_id), do: true

    def cast(_agent_id, target, message),
      do: SalixIM.LarkSuiteProgressCard.cast_local(target, message)
  end
end
