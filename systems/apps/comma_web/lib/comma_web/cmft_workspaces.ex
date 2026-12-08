defmodule CommaWeb.CmftWorkspaces do
  @moduledoc """
  Admin operations binding an existing Monoid (still.fail) workspace to a CFT
  Swarm as its CMFT runtime. A workspace joins the Swarm's Salix group the
  usual way (`comma <server> <token>`, `SalixEnv.StillfailDevices`), never
  re-enrolling as a managed station; binding then names its device and mode
  (`"workers_only"` or `"full"`) on the Project (`BridgeForTeams.Cmft`).
  """

  alias Comma.Ports.CmftControl
  alias SalixEnv.StillfailDevices

  @modes ["workers_only", "full"]

  @doc "The Swarm's still.fail workspaces, which of them can run CMFT v2, and the bound one."
  def list(project_id) do
    with {:ok, status} <- CmftControl.get_project_status(project_id),
         {:ok, devices} <- StillfailDevices.list(status["salix_group_id"]) do
      capable = StillfailDevices.cmft_v2_by_device(status["salix_group_id"])
      bound = status["cmft_workspace"]

      {:ok,
       %{
         "project_id" => status["project_id"],
         "execution_mode" => status["execution_mode"],
         "ready_for_cmft" => status["ready_for_cmft"],
         "bound" => bound,
         "workspaces" =>
           Enum.map(devices, fn device ->
             device
             |> Map.put("cmft_v2", Map.get(capable, device["id"], false))
             |> Map.put("bound", is_map(bound) and bound["device_id"] == device["id"])
           end)
       }}
    end
  end

  @doc """
  A new connect line (`comma <server> <token>`) for the Swarm's one Monoid
  workspace; refused while the Swarm has one (`connect_swarm_line/3`).
  """
  def connect_line(project_id) do
    with {:ok, status} <- CmftControl.get_project_status(project_id),
         {:ok, line} <-
           StillfailDevices.connect_swarm_line(
             status["salix_group_id"],
             status["salix_tenant_id"],
             %{
               "cmft_project_id" => status["project_id"]
             }
           ) do
      {:ok, %{"command" => line}}
    end
  end

  @doc "Binds one of the Swarm's still.fail workspaces in `mode` (default `full`)."
  def bind(project_id, attrs) do
    device_id = attrs["device_id"]
    mode = attrs["mode"] || "full"

    with true <- (is_binary(device_id) and device_id != "") || {:error, :device_required},
         true <- mode in @modes || {:error, :invalid_mode},
         {:ok, status} <- CmftControl.get_project_status(project_id),
         {:ok, devices} <- StillfailDevices.list(status["salix_group_id"]),
         true <- Enum.any?(devices, &(&1["id"] == device_id)) || {:error, :workspace_not_found} do
      CmftControl.bind_workspace(project_id, device_id, mode)
    end
    |> validation_errors()
  end

  def set_mode(project_id, attrs) do
    mode = attrs["mode"]

    if mode in @modes,
      do: CmftControl.set_workspace_mode(project_id, mode),
      else: validation_errors({:error, :invalid_mode})
  end

  def unbind(project_id), do: CmftControl.unbind_workspace(project_id)

  defp validation_errors({:error, :device_required}),
    do: {:error, {:validation, %{"device_id" => ["is required"]}}}

  defp validation_errors({:error, :invalid_mode}),
    do: {:error, {:validation, %{"mode" => ["must be 'workers_only' or 'full'"]}}}

  defp validation_errors({:error, :workspace_not_found}), do: {:error, :not_found}
  defp validation_errors(other), do: other
end
