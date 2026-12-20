defmodule SalixVerifiedKernel.Session.FenceStamp do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect}
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  defp valid_revision?(value) when is_binary(value), do: value != ""
  defp valid_revision?(_), do: false

  def activity_revision(state, {next_signature, candidate}) do
    activity = Data.field(state, :activity_revision)

    current =
      if valid_revision?(activity),
        do: activity,
        else: Data.field(state, :storage_revision)

    if valid_revision?(current) and StateQuery.monitored_signature(state) === next_signature do
      current
    else
      candidate
    end
  end

  def activity_revision(_state, _args), do: Effect.fail(:function_clause)

  def table do
    [{"activity_revision", &activity_revision/2}]
  end
end
