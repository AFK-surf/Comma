defmodule Salix.Bindings.PrivacyCftWorkers do
  @moduledoc "Creates and archives the Worker of one chat of a `privacy` Group."

  @behaviour SalixIM.Ports.PrivacyCftWorkers

  @impl true
  def ensure_worker(tenant_id, group_id, agent_id, attrs) do
    SalixAgent.Control.create_owned_preallocated(
      %{
        "group_id" => group_id,
        "role" => "worker",
        "name" => attrs["name"] || "Privacy chat",
        "system_prompt" => attrs["system_prompt"] || "",
        "purpose" => SalixAgent.PrivacyCftPolicy.purpose(),
        # Product lists, activity streams and the Group's other Agents do
        # not see a chat's Worker.
        "hidden" => true,
        "management_purpose" => "Answer one Feishu or Lark chat of the privacy bot",
        "management_creation_audit" => %{"kind" => "privacy_cft_worker"},
        "runtime_config" => %{"kind" => "internal"}
      },
      tenant_id,
      agent_id
    )
  end

  @impl true
  def archive_worker(agent_id) do
    case SalixAgent.Control.get_record(agent_id) do
      {:ok, record} ->
        if SalixAgent.Control.archived?(record) do
          :ok
        else
          case SalixAgent.Control.delete(agent_id) do
            {:ok, _agent} -> :ok
            {:error, :not_found} -> :ok
            {:error, _reason} = error -> error
          end
        end

      {:error, :not_found} ->
        :ok

      {:error, _reason} = error ->
        error
    end
  end
end
