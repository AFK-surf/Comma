defmodule SalixStore.AgentVMMCommandWakeups do
  @moduledoc false

  import Ecto.Query
  alias SalixStore.{AgentVMM, Repo}

  @pending {__MODULE__, :pending}

  # Nested command producers contribute to the transaction that owns the commit.
  def transaction(fun, opts \\ []) do
    if Repo.in_transaction?() do
      Repo.transaction(fun, opts)
    else
      Process.put(@pending, MapSet.new())

      try do
        result = Repo.transaction(fun, opts)
        if match?({:ok, _}, result), do: Enum.each(Process.get(@pending), &wake/1)
        result
      after
        Process.delete(@pending)
      end
    end
  end

  def pending(registration_id) when is_binary(registration_id) do
    if pending = Process.get(@pending) do
      Process.put(@pending, MapSet.put(pending, registration_id))
    end

    :ok
  end

  defp wake(registration_id) do
    gateway =
      Repo.one(
        from(r in AgentVMM.Registration,
          where: r.id == ^registration_id and r.connected,
          select: r.current_gateway_instance_id
        )
      )

    if is_binary(gateway), do: AgentVMM.Worker.wake_commands(gateway, registration_id)
  rescue
    # A lost hint is repaired by the worker's next catch-up claim.
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> :ok
  catch
    :exit, _ -> :ok
  end
end
