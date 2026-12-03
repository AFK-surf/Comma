defmodule SalixIM.LarkSuiteProgressCardPlacement do
  @moduledoc false
  @callback ensure_started(String.t(), map()) :: {:ok, pid()} | {:error, term()}
  @callback local_owner?(String.t()) :: boolean()

  def ensure_started(agent_id, target), do: impl().ensure_started(agent_id, target)

  def local_owner?(agent_id), do: impl().local_owner?(agent_id)

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :lark_suite_progress_card_placement, __MODULE__.Local)

  defmodule Local do
    @moduledoc false
    @behaviour SalixIM.LarkSuiteProgressCardPlacement
    def ensure_started(agent_id, target),
      do: SalixIM.LarkSuiteProgressCard.ensure_local(agent_id, target)

    def local_owner?(_agent_id), do: true
  end
end
