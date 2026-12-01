defmodule SalixAgent.TenantConfigWrites do
  @moduledoc """
  The check before an Agent tool writes Tenant-level configuration: state that
  every Group of the Tenant shares (an MCP definition, a Tenant-scoped plugin
  definition, a custom OAuth provider).

  The injected `:salix_agent, :tenant_config_writes_adapter_mod` (Comma's
  `CommaWeb.TenantConfigWrites`) decides from the calling `(tenant_id,
  group_id)` and the server-sealed sender, never from tool arguments. In a
  Group of a Team Workspace only a live org owner or admin passes. Without an
  adapter there are no Comma Workspaces, so nothing is refused here.

  A refusal is a `user_reportable` tool failure whose content is
  `{"code", "message"}`, and nothing is written.
  """

  @messages %{
    "insufficient_role" =>
      "Only an organization owner or admin can change this organization-wide setting. Ask one of them to set it up, then use it in this Workspace.",
    "forbidden" =>
      "This Workspace cannot change organization-wide settings. Ask an organization owner or admin.",
    "bft_subsystem_unavailable" =>
      "Organization permissions cannot be checked now. Nothing changed. Try again later.",
    "workspace_unavailable" =>
      "This Workspace cannot be checked now. Nothing changed. Try again later."
  }

  @doc """
  Runs `write` when the caller may write Tenant-level configuration for
  `operation`; otherwise returns the refusal as a tool failure.
  """
  @spec guard(map(), String.t(), (-> term())) :: term()
  def guard(ctx, operation, write) when is_function(write, 0) do
    case authorize(ctx, operation) do
      :ok -> write.()
      {:error, reason} -> refusal(reason)
    end
  end

  @doc "`:ok` or `{:error, reason}` for a Tenant-level write by the calling Group."
  @spec authorize(map(), String.t()) :: :ok | {:error, atom()}
  def authorize(ctx, operation) do
    case SystemsRuntime.get_env(:salix_agent, :tenant_config_writes_adapter_mod) do
      nil ->
        :ok

      mod ->
        with {:ok, ctx} <- SalixAgent.AgentRuntimeConfig.complete_context(ctx || %{}) do
          case mod.authorize_agent(ctx, operation) do
            :ok -> :ok
            {:error, reason} when is_atom(reason) -> {:error, reason}
            _other -> {:error, :forbidden}
          end
        else
          _no_group -> {:error, :forbidden}
        end
    end
  end

  @doc "The tool failure for a refused Tenant-level write."
  def refusal(reason) do
    code = if is_atom(reason), do: Atom.to_string(reason), else: "forbidden"

    message =
      Map.get(@messages, code) ||
        "Only an organization owner or admin can change this organization-wide setting (#{code}). Nothing changed."

    {:tool_failure, Jason.encode!(%{"code" => code, "message" => message}), code,
     "user_reportable", message, []}
  end
end
