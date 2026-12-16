defmodule SalixAgent.PersonalIMSendPort do
  @moduledoc """
  Port from `salix_agent` to `comma_web` / `comma_core` / `salix_im` for
  owner-confirmed personal IM message sending (`personal_im.send_message`).

  `salix_agent` has zero compile-time dependency on `comma_core`, `comma_web`,
  or `salix_im`. The concrete adapter is injected via
  `:salix_agent, :personal_im_send_mod`.
  """

  @callback prepare_send(
              tenant_id :: String.t(),
              group_id :: String.t(),
              actor_principal :: String.t(),
              params :: map()
            ) :: {:ok, map()} | {:error, term()}

  @callback execute_send(
              tenant_id :: String.t(),
              group_id :: String.t(),
              actor_principal :: String.t(),
              send_spec :: map()
            ) :: {:ok, map()} | {:error, term()}

  @callback record_declined(
              tenant_id :: String.t(),
              group_id :: String.t(),
              actor_principal :: String.t(),
              send_spec :: map()
            ) :: :ok | {:error, term()}

  @callback disclosed?(tenant_id :: String.t(), group_id :: String.t()) :: boolean()
  @callback sole_owner_workspace?(tenant_id :: String.t(), group_id :: String.t()) :: boolean()

  @optional_callbacks [disclosed?: 2, sole_owner_workspace?: 2]

  @doc "Returns the configured adapter module, or nil when unconfigured."
  @spec impl() :: module() | nil
  def impl do
    case SystemsRuntime.get_env(:salix_agent, :personal_im_send_mod) do
      mod when is_atom(mod) and not is_nil(mod) -> mod
      _ -> nil
    end
  end

  def prepare_send(tenant_id, group_id, actor_principal, params),
    do: dispatch(:prepare_send, [tenant_id, group_id, actor_principal, params])

  def execute_send(tenant_id, group_id, actor_principal, send_spec),
    do: dispatch(:execute_send, [tenant_id, group_id, actor_principal, send_spec])

  def record_declined(tenant_id, group_id, actor_principal, send_spec),
    do: dispatch(:record_declined, [tenant_id, group_id, actor_principal, send_spec])

  @doc "Whether `personal_im.send_message` should be disclosed for `(tenant_id, group_id)`."
  @spec disclosed?(String.t(), String.t()) :: boolean()
  def disclosed?(tenant_id, group_id) do
    case impl() do
      nil ->
        false

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :disclosed?, 2) do
          mod.disclosed?(tenant_id, group_id) == true
        else
          false
        end
    end
  end

  @doc """
  Whether `(tenant_id, group_id)` is a sole-owner Workspace.

  Returns `true`, `false`, or `:unknown` when no adapter is configured or the
  adapter does not export `sole_owner_workspace?/2`.
  """
  @spec sole_owner_workspace?(String.t(), String.t()) :: true | false | :unknown
  def sole_owner_workspace?(tenant_id, group_id) do
    case impl() do
      nil ->
        :unknown

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :sole_owner_workspace?, 2) do
          mod.sole_owner_workspace?(tenant_id, group_id) == true
        else
          :unknown
        end
    end
  end

  defp dispatch(fun, args) do
    case impl() do
      nil ->
        {:error, :personal_im_send_unavailable}

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)) do
          apply(mod, fun, args)
        else
          {:error, :personal_im_send_unavailable}
        end
    end
  end
end
