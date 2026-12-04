defmodule SalixCluster.LarkSuiteProgressCardPlacement do
  @moduledoc false
  @behaviour SalixIM.LarkSuiteProgressCardPlacement

  def ensure_started(agent_id, target) do
    owner = SalixCluster.Ring.owner(agent_id)

    if owner == Node.self() do
      SalixIM.LarkSuiteProgressCard.ensure_local(agent_id, target)
    else
      :erpc.call(owner, SalixIM.LarkSuiteProgressCard, :ensure_local, [agent_id, target], 5_000)
    end
  rescue
    _ -> {:error, :owner_unavailable}
  catch
    _, _ -> {:error, :owner_unavailable}
  end

  def cast(agent_id, target, message) do
    owner = SalixCluster.Ring.owner(agent_id)

    if owner == Node.self() do
      SalixIM.LarkSuiteProgressCard.cast_local(target, message)
    else
      :erpc.cast(owner, SalixIM.LarkSuiteProgressCard, :cast_local, [target, message])
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def local_owner?(agent_id) do
    SalixCluster.Ring.owner(agent_id) == Node.self()
  rescue
    _ -> false
  catch
    _, _ -> false
  end
end
