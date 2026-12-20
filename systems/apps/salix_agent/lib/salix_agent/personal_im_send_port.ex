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
  @callback sole_owner_principal(tenant_id :: String.t(), group_id :: String.t()) ::
              {:ok, String.t()} | :none
  @callback owner_agent_task?(
              tenant_id :: String.t(),
              group_id :: String.t(),
              conversation_id :: String.t(),
              owner_principal :: String.t()
            ) :: boolean()
  @callback workspace_policy_mode(tenant_id :: String.t(), group_id :: String.t()) ::
              :personal | :team | :not_sole_owner
  @callback personal_task_allowed?(
              tenant_id :: String.t(),
              group_id :: String.t(),
              conversation_id :: String.t(),
              owner_principal :: String.t()
            ) :: boolean()
  @callback personal_provider_user_owner?(
              group_id :: String.t(),
              connect_id :: String.t(),
              subject_id :: String.t(),
              owner_user_id :: String.t()
            ) :: boolean()

  @optional_callbacks [
    disclosed?: 2,
    sole_owner_workspace?: 2,
    sole_owner_principal: 2,
    owner_agent_task?: 4,
    workspace_policy_mode: 2,
    personal_task_allowed?: 4,
    personal_provider_user_owner?: 4
  ]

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

  @doc """
  Returns the sole owner principal (`{:ok, "comma_user|<uid>"}`) for
  `(tenant_id, group_id)`, `:none` when the Workspace is not a sole-owner
  Workspace, or `:unknown` when no adapter is configured or the adapter does
  not export `sole_owner_principal/2`.
  """
  @spec sole_owner_principal(String.t(), String.t()) :: {:ok, String.t()} | :none | :unknown
  def sole_owner_principal(tenant_id, group_id) do
    case impl() do
      nil ->
        :unknown

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :sole_owner_principal, 2) do
          case mod.sole_owner_principal(tenant_id, group_id) do
            {:ok, principal} when is_binary(principal) and principal != "" -> {:ok, principal}
            _ -> :none
          end
        else
          :unknown
        end
    end
  end

  @doc """
  Whether `conversation_id` is a normal owner-requested `agent_task` in the
  sole-owner Workspace `(tenant_id, group_id)` for `owner_principal`.

  Fails closed (`false`) when no adapter is configured or the adapter does not
  export `owner_agent_task?/4`.
  """
  @spec owner_agent_task?(String.t(), String.t(), String.t(), String.t()) :: boolean()
  def owner_agent_task?(tenant_id, group_id, conversation_id, owner_principal) do
    case impl() do
      nil ->
        false

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :owner_agent_task?, 4) do
          mod.owner_agent_task?(tenant_id, group_id, conversation_id, owner_principal) == true
        else
          false
        end
    end
  end

  @doc """
  Returns the personal IM send policy mode for `(tenant_id, group_id)`:
  `:personal` for active sole-owner personal Workspaces (`standard` / `guest`),
  `:team` for Team Workspaces (and inactive sole-owner Workspaces),
  `:not_sole_owner` otherwise, or `:unknown` when no adapter is configured or
  the adapter does not export `workspace_policy_mode/2` (callers fail closed to
  Team/strict behavior).
  """
  @spec workspace_policy_mode(String.t(), String.t()) ::
          :personal | :team | :not_sole_owner | :unknown
  def workspace_policy_mode(tenant_id, group_id) do
    case impl() do
      nil ->
        :unknown

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :workspace_policy_mode, 2) do
          case mod.workspace_policy_mode(tenant_id, group_id) do
            mode when mode in [:personal, :team, :not_sole_owner] -> mode
            _ -> :unknown
          end
        else
          :unknown
        end
    end
  end

  @doc """
  Whether `conversation_id` is an allowed `agent_task` inside an active
  sole-owner personal Workspace `(tenant_id, group_id)` for `owner_principal`.

  Fails closed (`false`) when no adapter is configured or the adapter does not
  export `personal_task_allowed?/4`.
  """
  @spec personal_task_allowed?(String.t(), String.t(), String.t(), String.t()) :: boolean()
  def personal_task_allowed?(tenant_id, group_id, conversation_id, owner_principal) do
    case impl() do
      nil ->
        false

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :personal_task_allowed?, 4) do
          mod.personal_task_allowed?(tenant_id, group_id, conversation_id, owner_principal) ==
            true
        else
          false
        end
    end
  end

  @doc """
  Whether `(connect_id, subject_id)` in active sole-owner personal Workspace
  `group_id` is verified to belong to `owner_user_id`.

  Fails closed (`false`) when no adapter is configured, the adapter does not
  export `personal_provider_user_owner?/4`, or any argument is blank.
  """
  @spec personal_provider_user_owner?(String.t(), String.t(), String.t(), String.t()) ::
          boolean()
  def personal_provider_user_owner?(group_id, connect_id, subject_id, owner_user_id)
      when is_binary(group_id) and group_id != "" and is_binary(connect_id) and
             connect_id != "" and is_binary(subject_id) and subject_id != "" and
             is_binary(owner_user_id) and owner_user_id != "" do
    case impl() do
      nil ->
        false

      mod ->
        if Code.ensure_loaded?(mod) and
             function_exported?(mod, :personal_provider_user_owner?, 4) do
          mod.personal_provider_user_owner?(group_id, connect_id, subject_id, owner_user_id) ==
            true
        else
          false
        end
    end
  end

  def personal_provider_user_owner?(_group_id, _connect_id, _subject_id, _owner_user_id),
    do: false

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
