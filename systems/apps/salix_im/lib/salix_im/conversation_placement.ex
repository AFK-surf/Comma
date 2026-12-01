defmodule SalixIM.ConversationPlacement do
  @moduledoc """
  Placement seam for group-level and conversation-local owner actors.

  `salix_im` owns conversation semantics but does not depend on the cluster
  app. Single-node/dev/test runs use the local fleet. Cluster deployments
  install an implementation that routes to the owner node.
  """

  @callback ensure_started(
              group_id :: String.t(),
              conversation_id :: String.t(),
              opts :: keyword()
            ) ::
              {:ok, pid()} | {:error, term()}

  @callback ensure_group_started(group_id :: String.t(), opts :: keyword()) ::
              {:ok, pid()} | {:error, term()}

  @callback notify_group_conversation_mutation_if_running(
              group_id :: String.t(),
              mutation :: map()
            ) :: :ok

  @doc "Whether placement puts the conversation's owner on this node."
  @callback owner?(group_id :: String.t(), conversation_id :: String.t()) :: boolean()

  @spec ensure_started(String.t(), String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(group_id, conversation_id, opts \\ []),
    do: impl().ensure_started(group_id, conversation_id, opts)

  @spec ensure_group_started(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure_group_started(group_id, opts \\ []),
    do: impl().ensure_group_started(group_id, opts)

  @spec notify_group_conversation_mutation_if_running(String.t(), map()) :: :ok
  def notify_group_conversation_mutation_if_running(group_id, mutation) do
    impl().notify_group_conversation_mutation_if_running(group_id, mutation)
    maybe_notify_collaboration_home_group(group_id, mutation)
    :ok
  end

  # An isolated Collaborative Task lives in its own hidden Group whose
  # `billing_owner["home_group_id"]` names the host's Workspace Group.
  # Propagating its agent_task mutations there wakes the host's Task list SSE
  # stream in real time without adding per-task subscriptions.
  defp maybe_notify_collaboration_home_group(group_id, mutation) when is_map(mutation) do
    if is_nil(mutation[:source_group_id]) and
         (mutation[:kind] == "agent_task" or mutation[:previous_kind] == "agent_task") do
      case SalixIM.GroupDirectory.get_group(group_id) do
        {:ok, %{"purpose" => "collaboration", "billing_owner" => %{"home_group_id" => home}}}
        when is_binary(home) and home != "" and home != group_id ->
          impl().notify_group_conversation_mutation_if_running(
            home,
            Map.put(mutation, :source_group_id, group_id)
          )

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  defp maybe_notify_collaboration_home_group(_group_id, _mutation), do: :ok

  @spec owner?(String.t(), String.t()) :: boolean()
  def owner?(group_id, conversation_id), do: impl().owner?(group_id, conversation_id)

  defp impl, do: SystemsRuntime.get_env(:salix_im, :conversation_placement, __MODULE__.LocalFleet)

  defmodule LocalFleet do
    @moduledoc false
    @behaviour SalixIM.ConversationPlacement

    @impl true
    def ensure_started(group_id, conversation_id, opts),
      do: SalixIM.ConversationFleet.ensure_started(group_id, conversation_id, opts)

    @impl true
    def ensure_group_started(group_id, opts),
      do: SalixIM.ConversationFleet.ensure_group_started(group_id, opts)

    @impl true
    def notify_group_conversation_mutation_if_running(group_id, mutation),
      do:
        SalixIM.ConversationGroupActor.notify_conversation_mutation_if_running(
          group_id,
          mutation
        )

    # One node owns everything.
    @impl true
    def owner?(_group_id, _conversation_id), do: true
  end
end
