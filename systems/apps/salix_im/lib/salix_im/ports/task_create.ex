defmodule SalixIM.Ports.TaskCreate do
  @moduledoc """
  Outbound port for the durable Task-conversation create primitive.

  SalixIM owns command preparation and authorization. The configured
  application binding crosses the application boundary only to reach the
  Schedule-aware canonical Conversation owner.
  """

  @doc """
  Reserve and create a durable Task conversation (and optional Schedule).

  For collaborative Tasks started from Home with uploaded workspace files,
  `attrs` may include string key `"carry_uploads_from_agent_id"` naming the
  Router agent whose `/uploads/...` paths referenced in `"content"` are
  resolved via `SalixIM.Ports.AgentWorkspace.file_ref/2` and copied by ref
  into `/task/<conversation_id>/uploads/` before the initial message is
  committed. Caller-supplied blob refs are never accepted across this port.
  """
  @callback create_task_conversation(
              group_id :: String.t(),
              delegator_agent_id :: String.t(),
              target_agent_id :: String.t(),
              attrs :: map()
            ) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Check the Router's model choice for the Task's Worker Session and answer the
  value that Session stores. `scope` carries `tenant_id`, `group_id` and
  `runs_on`, the resolved place the Task runs (nil inside Salix).
  """
  @callback session_model(scope :: map(), choice :: map()) :: {:ok, map()} | {:error, term()}

  @doc """
  Check where the Router asked the Task to run and answer the value its Worker
  Participant stores: `%{"kind" => "station" | "cloud_vm", "device_id" => id}`.
  `scope` carries `tenant_id`, `group_id` and the Worker's `agent_id`. A Loop
  Task never asks: it runs inside Salix (`SalixIM.TaskPlacement`).
  """
  @callback runs_on(scope :: map(), request :: map()) :: {:ok, map()} | {:error, term()}
  @doc """
  The requesting person's own connected computers in the Group, as
  `%{"device_id", "station_id", "name", "os"}` (`SalixIM.ComputerChoice`).
  `scope` carries `tenant_id`, `group_id` and `trusted_origin`.
  """
  @callback personal_computers(scope :: map()) :: {:ok, [map()]} | {:error, term()}

  @doc """
  Recent human and Router reply messages from the Router's session for the same
  external IM conversation as `origin`, newest first, bounded by `limit`
  (`SalixIM.ComputerChoice`).
  """
  @callback external_choice_messages(
              scope :: map(),
              origin :: map(),
              limit :: pos_integer()
            ) :: {:ok, [map()]} | {:error, term()}

  @doc """
  The Worker a Task takes when the Router names none. `scope` carries
  `tenant_id` and `group_id`.
  """
  @callback task_worker(scope :: map()) :: {:ok, String.t()} | {:error, term()}

  @doc """
  The product's default Task model, for a Group that has set none of its own
  (`SalixAgent.TaskModel`): a stored Model Choice, or nil when the product has
  none (a BridgeForTeams org's default Task model). `scope` carries
  `tenant_id` and `group_id`.
  """
  @callback default_task_model(scope :: map()) :: {:ok, map() | nil} | {:error, term()}
  @callback voice_cua_task_model(scope :: map()) :: {:ok, map() | nil} | {:error, term()}
  @doc """
  The platform route table (`SalixAgent.PlatformModels.routing/0`), or nil:
  it chooses the model of a Task that runs Comma's built-in model.
  """
  @callback platform_routing() :: map() | nil

  @doc """
  The platform route table `policy` cut to the models the hosted model
  allowance of `group`'s billing account allows, or nil when no model is
  left to choose between (the Task then runs the built-in model, which the
  allowance governs). A product without an allowance answers `policy`.
  """
  @callback govern_platform_routing(group :: map(), policy :: map()) :: map() | nil

  @callback release_quick_cua(String.t(), String.t()) :: :ok
  @optional_callbacks release_quick_cua: 2,
                      session_model: 2,
                      runs_on: 2,
                      personal_computers: 1,
                      external_choice_messages: 3,
                      task_worker: 1,
                      default_task_model: 1,
                      voice_cua_task_model: 1,
                      platform_routing: 0,
                      govern_platform_routing: 2,
                      select_model: 3,
                      task_status_changed: 1
  @callback select_model(map(), map(), String.t()) :: {:ok, map(), map()} | {:error, term()}

  @doc """
  A Task's status was published, with its whole record. The product may learn
  from how a routed Task ended (`Salix.TaskRoutingLearning`). It queues its own
  work and returns at once.
  """
  @callback task_status_changed(map()) :: :ok

  def task_status_changed(conversation) when is_map(conversation) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and
         function_exported?(impl, :task_status_changed, 1),
       do: impl.task_status_changed(conversation),
       else: :ok
  end

  def release_quick_cua(agent_id, session_id) do
    mod = impl()

    if SystemsRuntime.Proc.ensure_loaded?(mod) and function_exported?(mod, :release_quick_cua, 2),
      do: mod.release_quick_cua(agent_id, session_id),
      else: :ok
  end

  def select_model(context, policy, content) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and function_exported?(impl, :select_model, 3),
      do: impl.select_model(context, policy, content),
      else: {:error, :model_selection_unsupported}
  end

  @spec personal_computers(map()) :: {:ok, [map()]} | {:error, term()}
  def personal_computers(scope) when is_map(scope) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and
         function_exported?(impl, :personal_computers, 1),
       do: impl.personal_computers(scope),
       else: {:ok, []}
  end

  @spec external_choice_messages(map(), map(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def external_choice_messages(scope, origin, limit)
      when is_map(scope) and is_map(origin) and is_integer(limit) and limit > 0 do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and
         function_exported?(impl, :external_choice_messages, 3),
       do: impl.external_choice_messages(scope, origin, limit),
       else: {:ok, []}
  end

  @spec task_worker(map()) :: {:ok, String.t()} | {:error, term()}
  def task_worker(scope) when is_map(scope) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and function_exported?(impl, :task_worker, 1),
      do: impl.task_worker(scope),
      else: {:error, :task_worker_required}
  end

  @spec default_task_model(map()) :: {:ok, map() | nil} | {:error, term()}
  def default_task_model(scope) when is_map(scope) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and
         function_exported?(impl, :default_task_model, 1),
       do: impl.default_task_model(scope),
       else: {:ok, nil}
  end

  @spec voice_cua_task_model(map()) :: {:ok, map() | nil} | {:error, term()}
  def voice_cua_task_model(scope) when is_map(scope) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and
         function_exported?(impl, :voice_cua_task_model, 1),
       do: impl.voice_cua_task_model(scope),
       else: {:ok, nil}
  end

  @spec platform_routing() :: map() | nil
  def platform_routing do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and function_exported?(impl, :platform_routing, 0),
      do: impl.platform_routing(),
      else: nil
  end

  @spec govern_platform_routing(map(), map()) :: map() | nil
  def govern_platform_routing(group, policy) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and
         function_exported?(impl, :govern_platform_routing, 2),
       do: impl.govern_platform_routing(group, policy),
       else: policy
  end

  @spec session_model(map(), map()) :: {:ok, map()} | {:error, term()}
  def session_model(scope, choice) when is_map(scope) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and function_exported?(impl, :session_model, 2),
      do: impl.session_model(scope, choice),
      else: {:error, :model_selection_unsupported}
  end

  @spec runs_on(map(), map()) :: {:ok, map()} | {:error, term()}
  def runs_on(scope, request) when is_map(scope) do
    impl = impl()

    if SystemsRuntime.Proc.ensure_loaded?(impl) and function_exported?(impl, :runs_on, 2),
      do: impl.runs_on(scope, request),
      else: {:error, :runs_on_unsupported}
  end

  @spec create_task_conversation(String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def create_task_conversation(group_id, delegator_agent_id, target_agent_id, attrs)
      when is_map(attrs),
      do:
        impl().create_task_conversation(
          group_id,
          delegator_agent_id,
          target_agent_id,
          attrs
        )

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :task_create_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate

    @impl true
    def create_task_conversation(_group_id, _delegator_agent_id, _target_agent_id, _attrs),
      do: {:error, :task_create_not_configured}
  end
end
