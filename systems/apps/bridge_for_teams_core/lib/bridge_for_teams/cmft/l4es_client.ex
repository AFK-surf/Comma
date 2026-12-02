defmodule BridgeForTeams.Cmft.L4ESClient do
  @moduledoc """
  Runtime adapter for L4ES sandbox lifecycle operations targeting the real
  `SalixWeb.L4ES` API (`ensure_image/1`, `create/3`, `get/2`, `stop/2`,
  `delete/2`).

  The first argument to `SalixWeb.L4ES` is the Salix `group_id`
  (`project.salix_group_id`). When `SalixWeb.L4ES` is loaded on the current
  node (unified deployment), calls it directly; otherwise discovers a visible
  peer node running `:salix_web` and invokes it via bounded 15s `:erpc.call/5`
  with zero compile-time dependency on `salix_web`.

  Tests may inject a stub via
  `SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, MyStub)`.
  """

  @callback create_sandbox(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback get_sandbox(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  @callback stop_sandbox(String.t(), String.t()) :: :ok | {:error, term()}
  @callback delete_sandbox(String.t(), String.t()) :: :ok | {:error, term()}

  @salix_l4es :"Elixir.SalixWeb.L4ES"
  @call_timeout 15_000
  @probe_timeout 1_500

  def impl do
    SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client, __MODULE__)
  end

  def create_sandbox(group_id, name, opts)
      when is_binary(group_id) and is_binary(name) and is_list(opts) do
    case Keyword.get(opts, :image) do
      img when is_binary(img) and img != "" ->
        call_l4es(:create, [group_id, name, opts])

      _ ->
        with {:ok, image} <- call_l4es(:ensure_image, [group_id]) do
          call_l4es(:create, [group_id, name, Keyword.put(opts, :image, image)])
        end
    end
  end

  def get_sandbox(group_id, name) when is_binary(group_id) and is_binary(name) do
    call_l4es(:get, [group_id, name])
  end

  def stop_sandbox(group_id, name) when is_binary(group_id) and is_binary(name) do
    call_l4es(:stop, [group_id, name])
  end

  def delete_sandbox(group_id, name) when is_binary(group_id) and is_binary(name) do
    call_l4es(:delete, [group_id, name])
  end

  defp call_l4es(fun, args) do
    if Code.ensure_loaded?(@salix_l4es) and function_exported?(@salix_l4es, fun, length(args)) do
      apply(@salix_l4es, fun, args)
    else
      remote_call_l4es(fun, args)
    end
  end

  defp remote_call_l4es(fun, args) do
    case find_salix_web_node() do
      nil ->
        {:error, :l4es_unavailable}

      node ->
        try do
          :erpc.call(node, @salix_l4es, fun, args, @call_timeout)
        catch
          _, _ -> {:error, :l4es_unavailable}
        end
    end
  end

  defp find_salix_web_node do
    Enum.find(Node.list(:visible), fn node ->
      try do
        :erpc.call(node, Code, :ensure_loaded?, [@salix_l4es], @probe_timeout) == true
      catch
        _, _ -> false
      end
    end)
  end
end
