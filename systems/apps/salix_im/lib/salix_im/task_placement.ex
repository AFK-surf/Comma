defmodule SalixIM.TaskPlacement do
  @moduledoc """
  Where a new Task runs and which model its Worker Session uses. A Router's
  `task.create` and a product that creates a Task for its Group (the
  BridgeForTeams dashboard, `create_task_conversation/3`) make the same checks.

  A Task names a place (`runs_on`) and a model (`model`), or leaves them out:

    * A Worker bound to a station (`station_binding`) runs each Task there.
    * An explicit place, Worker binding or configured Group default takes
      precedence. Without them, a runtime-model Task chooses an authorized
      VMM Station, the requesting user's physical Station, then a sandbox of
      its own where the Group's Cloud VM is retired, else Cloudflare. A Task with an
      internal model stays inside Salix.
    * A place is checked by the product (`SalixIM.Ports.TaskCreate.runs_on/2`):
      the Group's Cloud VM (the VM itself need not be running: a Task made
      while it sleeps is kept for it and the VM woken), a station connected
      and ready. Where the Group's Cloud VM is retired
      (`SalixAgent.Sandboxes.cloud_vm_retired?/1`: sandboxes set up, and the
      Group was created so or the deployment says so): a Task, a binding or a
      default that names it is refused (`cloud_vm_retired`), and a sandbox
      stands in its stead.
    * A sandbox Task (`runs_on {"kind": "sandbox"}`) runs on an L4ES sandbox
      made for it. With the GitHub repository `repo` (`{owner, name,
      base_ref?, branch?}`, or `{owner, name, pull_request}` to continue an
      open pull request on its own head branch) it is a coding Task, with
      that repository checked out; the product checks the repository.
      Without `repo` it is a plain sandbox Task. The product applies the
      Group's sandbox limit either way, and refuses a runtime model whose
      runtime no account the workspace lends a sandbox runs. A Worker may
      be bound to it (`SalixAgent.StationBinding`), and it may be a Group's
      default place (`SalixAgent.TaskPlace`): each Task then gets a sandbox
      of its own.
    * A Mini App build (`mini_app {"app_id": ...}`) is a coding Task on the
      app's own repository: only with `runs_on {"kind": "sandbox"}` and a
      `repo` that is the app's (`SalixIM.MiniApps.repo/2`).
    * A Loop Task runs inside Salix or on a sandbox (`runs_on {"kind": "sandbox"}`,
      explicit or via Worker binding, with a matching runtime model). Non-sandbox
      stations and the Cloud VM, named or bound, still refuse it; the Group's
      default place (including `sandbox`) gives way to Salix so routine Loop Tasks
      do not consume sandbox slots unless explicitly requested or bound.
    * With no model, a Task inside Salix runs the Group's default Task model
      (`SalixIM.TaskConversationInput`) and a station its own default model.

  A refusal is a structured reason (`t:refusal/0`); `message/1` answers the text
  a Router reads.
  """

  require Logger

  import SalixStore.StationRuntime, only: [is_supported: 1]

  alias SalixIM.GroupDirectory
  alias SalixIM.Ports.TaskCreate

  @station_only_providers ~w(agy grok devin hermes kiro dsh pi cursor copilot)

  @typedoc """
  Why a place or model was refused. `source` says where the place came from:
  `:requested` (named), `:binding` (the Worker's station binding), `:default`
  (the Group's default place), `:automatic` (runtime machine selection), or `:salix`.
  """
  @type refusal ::
          {:runs_on, term(), atom()}
          | {:model, term()}
          | {:bound_runs_on, map()}
          | {:bound_model, String.t()}
          | {:group, term()}
          | {:agent, term()}

  @type placement :: %{
          params: map(),
          runs_on: map() | nil,
          repo: map() | nil,
          mini_app: map() | nil,
          session_model: map() | nil,
          source: :requested | :binding | :default | :automatic | :salix
        }

  @doc """
  Check the place and model `params` name (`"runs_on"`, `"model"`) for a Task of
  Worker `target_agent_id`. `scope` carries `tenant_id` and `group_id`; `loop?`
  is true for a Loop Task. Answers the place the Task runs (nil inside Salix),
  the model its Session stores (nil for the default), where the place came
  from, and `params` with the place and model a station binding gave.
  """
  @spec resolve(map(), String.t(), map(), boolean()) :: {:ok, placement()} | {:error, refusal()}
  def resolve(scope, target_agent_id, params, loop?) when is_map(params) do
    with :ok <- repo_place(params),
         {:ok, mini_app} <- mini_app_place(scope, params) do
      case pinned_placement(scope, params, loop?) do
        {:ok, placement} -> {:ok, Map.put(placement, :mini_app, mini_app)}
        :none -> resolve_new(scope, target_agent_id, params, loop?, mini_app)
        {:error, _} = error -> error
      end
    end
  end

  defp repo_place(params) do
    if is_nil(params["repo"]) or match?(%{"kind" => "sandbox"}, params["runs_on"]),
      do: :ok,
      else: {:error, {:runs_on, :repo_requires_sandbox, :requested}}
  end

  # A Mini App build runs on a sandbox with the app's repository checked out
  # (owner and name compare case-insensitively, as GitHub's do). Checked
  # before the sandbox place, so a refused build reserves nothing.
  defp mini_app_place(_scope, params) when not is_map_key(params, "mini_app"), do: {:ok, nil}
  defp mini_app_place(_scope, %{"mini_app" => nil}), do: {:ok, nil}

  defp mini_app_place(scope, %{"mini_app" => mini_app} = params) do
    cond do
      not match?(%{"kind" => "sandbox"}, params["runs_on"]) ->
        {:error, {:runs_on, :mini_app_requires_sandbox, :requested}}

      not (match?(%{"app_id" => id} when is_binary(id) and id != "", mini_app) and
               map_size(mini_app) == 1) ->
        {:error, {:runs_on, :mini_app_not_found, :requested}}

      true ->
        case SalixIM.MiniApps.repo(scope.group_id, mini_app["app_id"]) do
          {:ok, %{"owner" => owner, "name" => name}} ->
            if same_repo?(params["repo"], owner, name),
              do: {:ok, %{"app_id" => mini_app["app_id"]}},
              else: {:error, {:runs_on, :mini_app_repo_mismatch, :requested}}

          {:error, :mini_apps_unavailable} ->
            {:error, {:runs_on, :mini_apps_unavailable, :requested}}

          {:error, _not_found} ->
            {:error, {:runs_on, :mini_app_not_found, :requested}}
        end
    end
  end

  defp same_repo?(%{"owner" => owner, "name" => name}, app_owner, app_name)
       when is_binary(owner) and is_binary(name) and is_binary(app_owner) and
              is_binary(app_name),
       do:
         String.downcase(owner) == String.downcase(app_owner) and
           String.downcase(name) == String.downcase(app_name)

  defp same_repo?(_repo, _owner, _name), do: false

  defp pinned_placement(scope, %{"model" => %{"kind" => "runtime"} = model} = params, false) do
    if is_nil(params["runs_on"]) do
      case SalixIM.ConversationServer.task_request_placement(
             scope.group_id,
             scope[:task_request_identity]
           ) do
        {:ok, %{"runs_on" => place, "session_model" => ^model}} ->
          {:ok,
           %{params: params, runs_on: place, repo: nil, session_model: model, source: :automatic}}

        {:ok, nil} ->
          :none

        {:ok, _other_model} ->
          {:error, {:model, :task_request_changed}}

        {:error, reason} ->
          {:error, {:runs_on, reason, :automatic}}
      end
    else
      :none
    end
  end

  defp pinned_placement(_, _, _), do: :none

  defp resolve_new(scope, target_agent_id, params, loop?, mini_app) do
    with {:ok, placed, bound_model} <- station_binding(target_agent_id, params, loop?),
         {:ok, placed, source} <- default_place(scope, params, placed),
         {:ok, placed, source} <- loop_place(placed, source, loop?),
         {:ok, runs_on} <- runs_on(scope, target_agent_id, placed, source),
         {runs_on, repo} = split_repo(runs_on),
         :ok <- computer_choice(scope, placed, runs_on, source),
         {:ok, session_model} <-
           session_model(scope, target_agent_id, placed, runs_on, bound_model) do
      {:ok,
       %{
         params: placed,
         runs_on: runs_on,
         repo: repo,
         mini_app: mini_app,
         session_model: session_model,
         source: source
       }}
    end
  end

  # A place the Router chose, or automatic selection landing on one of the
  # person's computers: a Worker binding and an explicit Group default stay as
  # configured.
  defp computer_choice(scope, placed, runs_on, source)
       when source in [:requested, :salix, :automatic] do
    case SalixIM.ComputerChoice.check(scope, placed, runs_on) do
      :ok -> :ok
      {:error, reason} -> {:error, {:runs_on, reason, source}}
    end
  end

  defp computer_choice(_scope, _placed, _runs_on, _source), do: :ok

  # The product answers a coding Task's place with its checked repository; the
  # Task keeps them apart (`runs_on`, `repo`).
  defp split_repo(%{"kind" => "sandbox"} = runs_on),
    do: {Map.delete(runs_on, "repo"), runs_on["repo"]}

  defp split_repo(runs_on), do: {runs_on, nil}

  @doc """
  Validates and resolves a single session's `model` choice against an already-resolved
  `runs_on` place (nil for Salix, or a normalized station / cloud_vm / sandbox map)
  without re-running place resolution or billing/sandbox-limit side effects.
  """
  @spec resolve_session_model(map(), String.t(), map() | nil, map() | nil) ::
          {:ok, map() | nil} | {:error, refusal()}
  def resolve_session_model(_scope, _target_agent_id, nil, _runs_on), do: {:ok, nil}

  def resolve_session_model(scope, target_agent_id, model, runs_on) when is_map(model) do
    session_model(scope, target_agent_id, %{"model" => model}, runs_on)
  end

  def resolve_session_model(_scope, _target_agent_id, _model, _runs_on),
    do: {:error, {:model, :not_an_object}}

  @doc false
  def placement_attrs(attrs, placement) do
    attrs
    |> Map.drop(["runs_on", "model", "session_model", "repo", "mini_app"])
    |> put_present("runs_on", placement.runs_on)
    |> put_present("repo", placement.repo)
    |> put_present("mini_app", placement[:mini_app])
    |> put_present("session_model", placement.session_model)
    |> put_present("automatic_task_place", if(placement.source == :automatic, do: true))
  end

  @doc """
  Create a Task a product asks for in Group `group_id`, delegated by the
  Group's Router `router_agent_id`. The Group's Task agent runs it
  (`SalixIM.Ports.TaskCreate.task_worker/1`); `attrs` may name a place
  (`"runs_on"`) and a model (`"model"`), checked by `resolve/4`. The other
  attrs (`title`, `content`, `client_request_id`, `source_refs`, ...) go to the
  create unchanged.
  """
  @spec create_task_conversation(String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def create_task_conversation(group_id, router_agent_id, attrs, trusted_context \\ %{})
      when is_map(attrs) do
    do_create_task_conversation(
      group_id,
      router_agent_id,
      attrs,
      Map.take(trusted_context, [:requester_user_id]),
      %{}
    )
  end

  @doc "Create a Swarm request Task with its immutable source and member attribution."
  def create_swarm_request_task_conversation(group_id, router_agent_id, attrs, %{
        request_id: "srq_" <> _ = id,
        bft_user_id: user
      })
      when is_map(attrs) and byte_size(id) in 5..64 and is_binary(user) and user != "" do
    attrs =
      attrs
      |> Map.delete(:client_request_id)
      |> Map.put("client_request_id", "swarm-request:" <> id)

    do_create_task_conversation(group_id, router_agent_id, attrs, %{}, %{
      swarm_task_request_id: id,
      bft_user_id: user
    })
  end

  def create_swarm_request_task_conversation(_group, _router, _attrs, _requester),
    do: {:error, :invalid_swarm_request}

  def create_preset_reflection_task(group, router, attrs, create) when is_function(create, 4) do
    do_create_task_conversation(group, router, attrs, %{}, %{}, create)
  end

  defp do_create_task_conversation(
         group_id,
         router_agent_id,
         attrs,
         scope_context,
         swarm_context,
         create \\ &TaskCreate.create_task_conversation/4
       ) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    started = SystemsClock.monotonic_time(:millisecond)

    with false <- Enum.any?(~w(requester_user_id automatic_task_place), &Map.has_key?(attrs, &1)),
         {:ok, attrs} <- SalixIM.TaskRequesterRefs.bind_swarm_request(attrs, swarm_context),
         {:ok, group} <- group(group_id),
         :ok <- router(group, router_agent_id),
         scope =
           Map.merge(scope_context, %{
             tenant_id: group["tenant_id"],
             group_id: group_id,
             task_request_identity: attrs["client_request_id"]
           })
           |> put_present(:account_id, account_id(attrs["account_id"]))
           |> reserved_scope(group_id),
         {:ok, worker} <- task_worker(scope),
         placement_params =
           attrs
           |> Map.take(["runs_on", "model", "repo", "mini_app"])
           |> pin_triage_runs_on(attrs),
         {:ok, placement} <-
           resolve(
             scope,
             worker,
             placement_params,
             false
           ) do
      placed = SystemsClock.monotonic_time(:millisecond)

      result =
        create.(
          group_id,
          router_agent_id,
          worker,
          placement_attrs(
            product_requester(attrs, scope_context[:requester_user_id]),
            placement
          )
        )

      # Where a product's Task create spends its time: placing it, then making it.
      Logger.info(
        "task placement create group=#{group_id} source=#{placement.source} " <>
          "resolve_ms=#{placed - started} " <>
          "create_ms=#{SystemsClock.monotonic_time(:millisecond) - placed} " <>
          "ok=#{match?({:ok, _}, result)}"
      )

      result
    else
      true -> {:error, :invalid_requester_parameter}
      {:error, _} = error -> error
    end
  end

  # A create asked again with its `client_request_id` finds its reservation: the sandbox that Task made
  # is its own, not another under the Group's limit or another to pay for (`sandbox/4`). Placement
  # still resolves as before, so the replay is the same command.
  defp reserved_scope(%{task_request_identity: identity} = scope, group_id)
       when is_binary(identity) and identity != "" do
    case SalixIM.ConversationCreateRequests.read(group_id, identity) do
      {:ok, %{"group_id" => ^group_id, "conversation_id" => id}} when is_binary(id) ->
        Map.put(scope, :reserved_conversation_id, id)

      _none ->
        scope
    end
  end

  defp reserved_scope(scope, _group_id), do: scope

  # Triage investigation Tasks always run inside Salix: never inherit a Group's
  # default sandbox, Cloud VM, or station place.
  defp pin_triage_runs_on(placement_params, %{"source_refs" => %{"triage_investigation" => %{}}}),
    do: Map.put(placement_params, "runs_on", %{"kind" => "salix"})

  defp pin_triage_runs_on(placement_params, _attrs), do: placement_params

  defp product_requester(attrs, user) when is_binary(user) and user != "" do
    principal = SalixAgent.Principal.encode!({:comma_user, user})
    requester = %{"ifc_requester" => principal, "requester_origin" => "member_ui"}

    Map.update(attrs, "source_refs", requester, &Map.merge(&1, requester))
  end

  defp product_requester(attrs, _user), do: attrs

  @doc """
  Create a Collaborative Task in Group `group_id`: a Task its owner hosts and
  shares with people outside the Group. Its own Worker `worker_agent_id` runs
  it (never the Group's Task agent), inside Salix whatever the Group's default
  place, on Comma's built-in model unless `attrs["session_model"]` names the
  org's default Task model of a Team Workspace's Task. The Group's Router
  `router_agent_id` stays its delegator only as the Task's origin and
  receives nothing of it
  (`SalixIM.TaskConversationInput`). `attrs["collaboration"]` names the host
  and the members it was started with; it is kept in the Task's metadata.
  """
  @spec create_collaborative_task_conversation(
          String.t(),
          String.t() | nil,
          String.t(),
          map()
        ) ::
          {:ok, map()} | {:error, term()}
  def create_collaborative_task_conversation(group_id, router_agent_id, worker_agent_id, attrs)
      when is_map(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    with %{} = collaboration when map_size(collaboration) > 0 <- attrs["collaboration"],
         {:ok, group} <- group(group_id),
         :ok <- collaboration_router(group, router_agent_id),
         false <- worker_agent_id == group["task_agent_id"],
         scope = %{
           tenant_id: group["tenant_id"],
           group_id: group_id,
           task_request_identity: attrs["client_request_id"]
         },
         {:ok, placement} <-
           resolve(scope, worker_agent_id, %{"runs_on" => %{"kind" => "salix"}}, false) do
      session_model = collaboration_session_model(scope, worker_agent_id, attrs["session_model"])

      task =
        attrs
        # A Loop Task together runs as any Loop Task does, on its host's credits.
        |> Map.drop(["collaboration", "runs_on", "model", "repo", "mini_app", "session_model"])
        |> Map.update(
          "conversation_metadata",
          %{"collaboration" => collaboration},
          &Map.put(&1, "collaboration", collaboration)
        )

      # Comma's built-in model, whatever the Group's default Task model: the
      # Task serves people other than its host, never on the host's own
      # subscription account. A Team Workspace's Task starts on its org's
      # default Task model instead (`attrs["session_model"]`, set by Comma
      # from `Comma.TeamModelPolicy`), which runs on platform keys and which
      # the org's policy governs again on each round.
      TaskCreate.create_task_conversation(
        group_id,
        router_agent_id,
        worker_agent_id,
        task
        |> placement_attrs(placement)
        |> Map.put("session_model", session_model)
      )
    else
      true -> {:error, :task_agent_not_isolated}
      {:error, _} = error -> error
      _ -> {:error, :invalid_collaboration}
    end
  end

  # The org's default Task model of a Team Workspace's Task when the product
  # serves it (`SalixIM.Ports.TaskCreate.session_model/2`, the check a Task's
  # own model choice takes), else Comma's built-in model, which every org
  # policy allows.
  defp collaboration_session_model(scope, worker_agent_id, model) when is_map(model) do
    case session_model(scope, worker_agent_id, %{"model" => model}, nil) do
      {:ok, %{} = served} -> served
      _refused -> SalixIM.TaskModelSelection.builtin()
    end
  end

  defp collaboration_session_model(_scope, _worker_agent_id, _model),
    do: SalixIM.TaskModelSelection.builtin()

  @doc """
  Create the Task of one chat of a `privacy` Group, or of one external chat of
  a `"standard"` Group (no `project_kind`) (`SalixIM.PrivacyCftRouter`).
  Its own Worker `worker_agent_id` runs it inside Salix on the Group's default
  Task model. The Group's Router `router_agent_id` is its delegator in name
  only: it receives no message and no status of it (`SalixIM.TaskConversationInput`)
  and writes nothing into it (`SalixIM.ConversationActor`).
  `attrs["conversation_metadata"]["privacy_cft"]` names the chat.
  """
  @spec create_privacy_task_conversation(String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def create_privacy_task_conversation(group_id, router_agent_id, worker_agent_id, attrs)
      when is_map(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    with %{} = chat when map_size(chat) > 0 <-
           get_in(attrs, ["conversation_metadata", "privacy_cft"]),
         {:ok, group} <- group(group_id),
         :ok <- own_task_group(group["project_kind"], chat),
         :ok <- router(group, router_agent_id),
         false <- worker_agent_id == group["task_agent_id"],
         scope = %{
           tenant_id: group["tenant_id"],
           group_id: group_id,
           task_request_identity: attrs["client_request_id"]
         },
         {:ok, placement} <-
           resolve(scope, worker_agent_id, %{"runs_on" => %{"kind" => "salix"}}, false) do
      TaskCreate.create_task_conversation(
        group_id,
        router_agent_id,
        worker_agent_id,
        attrs
        |> Map.drop(["runs_on", "model", "repo", "mini_app", "loop", "schedule"])
        |> placement_attrs(placement)
      )
    else
      true -> {:error, :task_agent_not_isolated}
      {:error, _} = error -> error
      _ -> {:error, :invalid_privacy_task}
    end
  end

  defp own_task_group("privacy", _chat), do: :ok

  defp own_task_group(kind, %{"external" => true}) when kind in [nil, "standard"], do: :ok
  defp own_task_group(_kind, _chat), do: {:error, :not_a_privacy_group}

  @doc """
  Create the Task of one cross-Swarm ask (`BridgeForTeams.CrossSwarmAsks`) in
  the target Group `group_id`, a `"standard"` Group (no `project_kind`). The
  Group's read-only ask Worker (`purpose` `cross_swarm_ask_worker`,
  `SalixAgent.CrossSwarmAskPolicy`, made on first use, never the Group's Task
  agent) runs it inside Salix. The Group's Router `router_agent_id` is its delegator
  in name only: it receives no message and no status of it
  (`SalixIM.TaskConversationInput`), writes nothing into it
  (`SalixIM.ConversationActor`), and is told nothing when its Worker stops
  (`SalixIM.TaskWorkerWatch`). The Task goes into review by itself once its
  Worker published a result, and that result settles the ask
  (`SalixIM.CrossSwarmAskTask`).

  Only `title`, `content` and `conversation_metadata.cross_swarm_ask` (which
  must name `context.ask_id`) are taken from `attrs`. The request identity is
  `cross-swarm-ask:<ask_id>`, so a create asked again is the same Task.
  """
  @spec create_cross_swarm_ask_task_conversation(String.t(), String.t(), map(), map()) ::
          {:ok, map()} | {:error, term()}
  def create_cross_swarm_ask_task_conversation(group_id, router_agent_id, attrs, %{
        ask_id: ask_id
      })
      when is_map(attrs) and is_binary(ask_id) and byte_size(ask_id) in 1..64 do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    with %{"ask_id" => ^ask_id} = ask <-
           get_in(attrs, ["conversation_metadata", "cross_swarm_ask"]),
         {:ok, group} <- group(group_id),
         true <- group["project_kind"] in [nil, "standard"],
         :ok <- router(group, router_agent_id),
         scope = %{
           tenant_id: group["tenant_id"],
           group_id: group_id,
           task_request_identity: "cross-swarm-ask:" <> ask_id
         },
         worker = cross_swarm_ask_worker_id(group_id),
         false <- worker == group["task_agent_id"],
         {:ok, _agent} <-
           SalixIM.Ports.CrossSwarmAsks.ensure_worker(group["tenant_id"], group_id, worker),
         {:ok, placement} <-
           resolve(scope, worker, %{"runs_on" => %{"kind" => "salix"}}, false) do
      task =
        attrs
        |> Map.take(["title", "content"])
        |> Map.put("client_request_id", "cross-swarm-ask:" <> ask_id)
        |> Map.put("conversation_metadata", %{
          "cross_swarm_ask" => Map.take(ask, ["ask_id", "source_project_id", "source_group_id"])
        })
        |> placement_attrs(placement)

      TaskCreate.create_task_conversation(group_id, router_agent_id, worker, task)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_cross_swarm_ask}
    end
  end

  def create_cross_swarm_ask_task_conversation(_group, _router, _attrs, _context),
    do: {:error, :invalid_cross_swarm_ask}

  @doc """
  Create the Task of one offline Dreaming run (`BridgeForTeams.DreamingDistillation`)
  in the `"cxo"` Group `group_id`. The Group's Dreaming Worker (`purpose`
  `cxo_dreaming_worker`, `SalixAgent.CxoDreamingPolicy`, made on first use
  and hidden, never the Group's Task agent) runs it inside Salix, with only
  the CXO global read and Dreaming proposal tools. The Group's Router
  `router_agent_id` is its delegator in name only
  (`conversation_metadata.cxo_dreaming`, `SalixIM.Conversations.cxo_dreaming_task?/1`):
  it receives no message and no status of it (`SalixIM.TaskConversationInput`),
  writes nothing into it but its opening (`SalixIM.ConversationActor`), and
  is told nothing when its Worker stops (`SalixIM.TaskWorkerWatch`). The Task
  goes into review by itself once its Worker published a result.

  Only `title` and `content` are taken from `attrs`. The request identity is
  `cxo-dreaming:<run_id>`, so a create asked again is the same Task.
  """
  @spec create_cxo_dreaming_task_conversation(String.t(), String.t(), map(), map()) ::
          {:ok, map()} | {:error, term()}
  def create_cxo_dreaming_task_conversation(group_id, router_agent_id, attrs, %{
        run_id: run_id
      })
      when is_map(attrs) and is_binary(run_id) and byte_size(run_id) in 1..64 do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    with {:ok, group} <- group(group_id),
         true <- group["project_kind"] == "cxo",
         :ok <- router(group, router_agent_id),
         scope = %{
           tenant_id: group["tenant_id"],
           group_id: group_id,
           task_request_identity: "cxo-dreaming:" <> run_id
         },
         worker = cxo_dreaming_worker_id(group_id),
         false <- worker == group["task_agent_id"],
         {:ok, _agent} <-
           SalixIM.Ports.CxoDreaming.ensure_worker(group["tenant_id"], group_id, worker),
         {:ok, placement} <-
           resolve(scope, worker, %{"runs_on" => %{"kind" => "salix"}}, false) do
      task =
        attrs
        |> Map.take(["title", "content"])
        |> Map.put("client_request_id", "cxo-dreaming:" <> run_id)
        |> Map.put("conversation_metadata", %{"cxo_dreaming" => %{"run_id" => run_id}})
        |> placement_attrs(placement)

      TaskCreate.create_task_conversation(group_id, router_agent_id, worker, task)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_cxo_dreaming_task}
    end
  end

  def create_cxo_dreaming_task_conversation(_group, _router, _attrs, _context),
    do: {:error, :invalid_cxo_dreaming_task}

  @doc """
  Create the silent investigation Task of one group triage batch
  (`SalixIM.GroupTriage`) in Group `group_id`. The Group's read-only triage
  Worker (`purpose` `group_triage_worker`, `SalixAgent.GroupTriagePolicy`,
  made on first use and hidden, never the Group's Task agent) runs it inside
  Salix. The Group's Router `router_agent_id` is its delegator in name only
  (`conversation_metadata.group_triage`, `SalixIM.Conversations.group_triage_task?/1`):
  it receives no message and no status of it (`SalixIM.TaskConversationInput`),
  writes nothing into it but its opening (`SalixIM.ConversationActor`), and
  is told nothing when its Worker stops (`SalixIM.TaskWorkerWatch`). The Task
  goes into review by itself once its Worker published a result, and that
  result settles the batch (`SalixIM.GroupTriageTask`). Nothing is written to
  the group chat here.

  Only `title` and `content` are taken from `attrs`. `context` names the
  batch (`batch_id`) and its chat scope (`provider`, `connect_id`,
  `chat_id`, `thread_key`, and `external`, `false` only for a chat known to
  have no outside members), which the Worker's tools are held to
  (`SalixAgent.GroupTriagePolicy`). The request identity is
  `group-triage:<batch_id>`, so a create asked again is the same Task.
  """
  @spec create_group_triage_task_conversation(String.t(), String.t(), map(), map()) ::
          {:ok, map()} | {:error, term()}
  def create_group_triage_task_conversation(
        group_id,
        router_agent_id,
        attrs,
        %{
          provider: provider,
          batch_id: batch_id,
          connect_id: connect_id,
          chat_id: chat_id,
          thread_key: thread_key,
          external: external
        }
      )
      when is_map(attrs) and provider in ["feishu", "lark", "slack", "telegram"] and
             is_binary(batch_id) and
             byte_size(batch_id) in 1..64 and is_binary(connect_id) and connect_id != "" and
             is_binary(chat_id) and chat_id != "" and is_binary(thread_key) and
             is_boolean(external) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    with {:ok, group} <- group(group_id),
         :ok <- router(group, router_agent_id),
         scope = %{
           tenant_id: group["tenant_id"],
           group_id: group_id,
           task_request_identity: "group-triage:" <> batch_id
         },
         worker = group_triage_worker_id(group_id),
         false <- worker == group["task_agent_id"],
         {:ok, _agent} <-
           SalixIM.Ports.GroupTriageWorkers.ensure_worker(group["tenant_id"], group_id, worker),
         {:ok, placement} <-
           resolve(scope, worker, %{"runs_on" => %{"kind" => "salix"}}, false) do
      task =
        attrs
        |> Map.take(["title", "content"])
        |> Map.put("client_request_id", "group-triage:" <> batch_id)
        |> Map.put("conversation_metadata", %{
          "group_triage" => %{
            "provider" => provider,
            "batch_id" => batch_id,
            "connect_id" => connect_id,
            "chat_id" => chat_id,
            "thread_key" => thread_key,
            "external" => external
          }
        })
        |> placement_attrs(placement)

      TaskCreate.create_task_conversation(group_id, router_agent_id, worker, task)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_group_triage_task}
    end
  end

  def create_group_triage_task_conversation(_group, _router, _attrs, _context),
    do: {:error, :invalid_group_triage_task}

  # The Group's one group triage investigation Worker, its ID derived from the Group.
  defp group_triage_worker_id(group_id) do
    <<number::unsigned-64, _::binary>> = :crypto.hash(:sha256, "group-triage:" <> group_id)

    body =
      "6" <>
        String.pad_leading(Integer.to_string(rem(number, 1_000_000_000_000_000_000)), 18, "0")

    SalixStore.Ids.agent_id_prefix_for_group!(group_id) <> body
  end

  # The `"cxo"` Group's one Dreaming Worker, its ID derived from the Group.
  defp cxo_dreaming_worker_id(group_id) do
    <<number::unsigned-64, _::binary>> = :crypto.hash(:sha256, "cxo-dreaming:" <> group_id)

    body =
      "7" <>
        String.pad_leading(Integer.to_string(rem(number, 1_000_000_000_000_000_000)), 18, "0")

    SalixStore.Ids.agent_id_prefix_for_group!(group_id) <> body
  end

  # The Group's one read-only ask Worker, its ID derived from the Group.
  defp cross_swarm_ask_worker_id(group_id) do
    <<number::unsigned-64, _::binary>> = :crypto.hash(:sha256, "cross-swarm-ask:" <> group_id)

    body =
      "8" <>
        String.pad_leading(Integer.to_string(rem(number, 1_000_000_000_000_000_000)), 18, "0")

    SalixStore.Ids.agent_id_prefix_for_group!(group_id) <> body
  end

  # The one account a product's Task selected (a coding Task's, from Comma);
  # its sandbox is lent only that one.
  defp account_id(id) when is_binary(id) and id != "", do: id
  defp account_id(_none), do: nil

  defp group(group_id) do
    case GroupDirectory.get_group(group_id) do
      {:ok, group} -> {:ok, group}
      {:error, reason} -> {:error, {:group, reason}}
    end
  end

  defp router(%{"router_agent_id" => router_agent_id}, router_agent_id)
       when is_binary(router_agent_id),
       do: :ok

  defp router(_group, _router_agent_id), do: {:error, :router_changed}

  # An isolated collaboration Group has no Router (`purpose: "collaboration"`,
  # `router_agent_id: nil`). A legacy Group keeps its exact Router check.
  defp collaboration_router(%{"purpose" => "collaboration"} = group, nil) do
    if group["router_agent_id"] in [nil, ""], do: :ok, else: {:error, :router_changed}
  end

  defp collaboration_router(group, router_agent_id), do: router(group, router_agent_id)

  defp task_worker(scope) do
    case TaskCreate.task_worker(scope) do
      {:ok, agent_id} when is_binary(agent_id) -> {:ok, agent_id}
      {:error, reason} -> {:error, {:task_worker, reason}}
    end
  end

  @doc "The text a Router reads for a refusal."
  @spec message(refusal()) :: String.t()
  def message({:runs_on, reason, source}), do: runs_on_refusal(reason, source)
  def message({:model, reason}), do: model_refusal(reason)

  def message({:bound_runs_on, bound}),
    do:
      "this Worker runs its Tasks on #{Jason.encode!(bound)}; give runs_on {kind: default} or that one"

  def message({:bound_model, provider}),
    do:
      "this Worker runs #{provider} on its station: give model {kind: runtime, provider: #{provider}, model?, reasoning_effort?}, or omit it"

  def message({:group, reason}), do: "the Group is not usable here: #{inspect(reason)}"
  def message({:agent, reason}), do: "the Worker is not usable here: #{inspect(reason)}"

  @doc """
  Human-facing explanation of a placement refusal for Comma UI dialogs and Home
  fast-path receipts. Uses localized Chinese copy when `opts[:locale]` is
  Chinese (without exposing LLM tool syntax or raw Elixir terms), and falls
  back to `message/1` for English callers.
  """
  @spec user_message(refusal(), keyword()) :: String.t()
  def user_message(refusal, opts \\ []) do
    if SalixIM.Locale.zh?(opts[:locale]) do
      user_message_zh(refusal)
    else
      message(refusal)
    end
  end

  defp user_message_zh({:model, :model_not_allowed}),
    do: "组织策略不允许使用该模型，请选择其他模型或联系管理员开启。"

  defp user_message_zh({:model, :model_not_served}),
    do: "当前工作区没有可用账号支持该模型，请连接相应账号或更换其他模型。"

  defp user_message_zh({:model, :pay_per_use_required}),
    do: "该模型仅支持按量付费 API Key，请选择订阅可用的模型或启用按量付费。"

  defp user_message_zh({:model, :model_selection_unsupported}),
    do: "当前工作区不支持手动指定模型。"

  defp user_message_zh({:model, {:not_on_station, _models}}),
    do: "当前所选设备不支持该模型，请更换模型或执行环境。"

  defp user_message_zh({:model, {:not_in_sandbox, _runtimes}}),
    do: "当前沙箱环境没有支持该模型的可用账号，请更换模型或执行环境。"

  defp user_message_zh({:model, {:not_on_stillfail, _models}}),
    do: "当前 Monoid 工作区不支持该模型，请更换模型或使用默认设置。"

  defp user_message_zh({:model, _reason}),
    do: "当前无法使用该模型，请更换其他模型后重试。"

  defp user_message_zh({:runs_on, {:billing_unavailable, decision}, _source}) do
    reason =
      (is_map(decision) && (Map.get(decision, :reason) || Map.get(decision, "reason"))) ||
        "fee_control_error"

    case reason do
      "insufficient_credits" -> "工作区额度不足，请充值后重试。"
      "account_inactive" -> "工作区计费账号当前不可用。"
      "sandbox_restricted" -> "当前工作区不支持使用托管沙箱。"
      _ -> "计费服务暂时不可用，请稍后再试。"
    end
  end

  defp user_message_zh({:runs_on, {:billing_error, _reason}, _source}),
    do: "计费服务暂时不可用，请稍后再试。"

  defp user_message_zh({:runs_on, {:sandbox_limit, max}, _source}),
    do: "当前工作区已达到同时运行 #{max} 个沙箱的上限，请先结束其他任务或稍后再试。"

  defp user_message_zh({:runs_on, :device_offline, _source}),
    do: "目标设备当前离线，请待设备上线后重试。"

  defp user_message_zh({:runs_on, :device_not_found, _source}),
    do: "未找到目标设备，请检查设备连接状态。"

  defp user_message_zh({:runs_on, {:device_needs_access, _info}, _source}),
    do: "目标设备尚未开启任务访问权限，请在设备设置中授权后重试。"

  defp user_message_zh({:runs_on, {:device_needs_station, _info}, _source}),
    do: "目标设备尚未就绪，请检查客户端连接状态后重试。"

  defp user_message_zh({:runs_on, {:station_outdated, _info}, _source}),
    do: "目标设备版本过旧，请更新后再试。"

  defp user_message_zh({:runs_on, :sandbox_unavailable, _source}),
    do: "当前工作区未开启沙箱环境。"

  defp user_message_zh({:runs_on, :cloud_vm_disabled, _source}),
    do: "当前工作区没有可用的云端虚拟机。"

  defp user_message_zh({:runs_on, :cloud_vm_retired, _source}),
    do: "该工作区的云端虚拟机已停用，请在设置中更新默认执行环境。"

  defp user_message_zh({:runs_on, :cloud_vm_not_running, _source}),
    do: "云端虚拟机未能及时启动，请稍后再试。"

  defp user_message_zh({:runs_on, :github_not_connected, _source}),
    do: "工作区尚未连接 GitHub 账号，请在「设置 › 插件」中连接后重试。"

  defp user_message_zh({:runs_on, :github_reauthorization_required, _source}),
    do: "工作区的 GitHub 授权已失效，请在「设置 › 插件」中重新登录。"

  defp user_message_zh({:runs_on, :github_unavailable, _source}),
    do: "暂时无法读取 GitHub 凭据，请稍后再试。"

  defp user_message_zh({:runs_on, {:repo_not_found, repo}, _source}),
    do: "当前连接的 GitHub 账号无法访问仓库 #{repo}，请检查仓库名称与权限。"

  defp user_message_zh({:runs_on, :invalid_repo, _source}),
    do: "仓库配置格式无效，请检查后重试。"

  defp user_message_zh({:runs_on, {:pull_request_not_found, ref}, _source}),
    do: "当前连接的 GitHub 账号无法访问 Pull Request #{ref}，请检查编号与权限。"

  defp user_message_zh({:runs_on, {:pull_request_unreadable, ref}, _source}),
    do: "暂时无法读取 Pull Request #{ref} 的信息，请稍后再试。"

  defp user_message_zh({:runs_on, {:pull_request_branch_unusable, number}, _source}),
    do: "Pull Request ##{number} 的源分支不存在或无法检出。"

  defp user_message_zh({:runs_on, {:pull_request_not_open, number, _state}, _source}),
    do: "Pull Request ##{number} 当前不是打开状态，无法继续在该分支上运行任务。"

  defp user_message_zh({:runs_on, {:pull_request_from_fork, number}, _source}),
    do: "Pull Request ##{number} 来自外部 Fork 仓库，沙箱无法直接推送。"

  defp user_message_zh({:runs_on, :repo_requires_sandbox, _source}),
    do: "关联代码仓库的任务需要在沙箱环境中运行。"

  defp user_message_zh({:runs_on, :mini_app_requires_sandbox, _source}),
    do: "构建应用需要在沙箱环境中运行。"

  defp user_message_zh({:runs_on, :mini_app_repo_mismatch, _source}),
    do: "所选仓库与应用对应的代码仓库不一致。"

  defp user_message_zh({:runs_on, :mini_app_not_found, _source}),
    do: "未找到对应的应用。"

  defp user_message_zh({:runs_on, :mini_apps_unavailable, _source}),
    do: "当前工作区未开启应用构建功能。"

  defp user_message_zh({:runs_on, :station_for_loop, _source}),
    do: "循环任务仅支持在云端或沙箱环境中运行。"

  defp user_message_zh({:runs_on, _reason, _source}),
    do: "当前执行环境不可用，请检查工作区设置或稍后再试。"

  defp user_message_zh({:bound_runs_on, _bound}),
    do: "当前执行器已绑定固定运行环境，无法按该配置启动任务。"

  defp user_message_zh({:bound_model, _provider}),
    do: "当前执行器已绑定固定模型运行时，无法使用该模型。"

  defp user_message_zh({:group, _reason}),
    do: "当前工作区状态异常，请稍后再试。"

  defp user_message_zh({:agent, _reason}),
    do: "当前执行器暂不可用，请稍后再试。"

  defp user_message_zh(_other),
    do: "请稍后再试。"

  # A Worker bound to a station (`station_binding`, `SalixAgent.StationBinding`)
  # runs each Task there: a Task that names no place or model takes the
  # binding's. A Task may name them itself only when they agree with the
  # binding: the same place, and a model of the same runtime. A binding
  # without a model id leaves the station's default model of its runtime
  # (`bound_model`): a station bound to is not asked, a new sandbox is
  # (`bound_runtime_runs/3`). A Loop Task runs inside Salix or on a sandbox
  # (`loop_place/3`), so a Worker bound to a non-sandbox station refuses it first.
  defp station_binding(target_agent_id, params, loop?) do
    case GroupDirectory.get_agent(target_agent_id) do
      {:ok, %{"station_binding" => %{"runs_on" => %{"kind" => kind}, "model" => model}}}
      when loop? and kind != "sandbox" and is_map(model) and is_map_key(model, "provider") ->
        {:error, {:runs_on, :station_for_loop, :binding}}

      {:ok, %{"station_binding" => %{"runs_on" => %{} = bound, "model" => model}}}
      when is_map(model) and is_map_key(model, "provider") ->
        with {:ok, runs_on} <- bound_runs_on(bound, params["runs_on"]),
             {:ok, choice, bound_model} <- bound_choice(model, model["provider"], params["model"]) do
          {:ok, params |> Map.put("runs_on", runs_on) |> put_present("model", choice),
           bound_model}
        end

      {:ok, _unbound} ->
        {:ok, params, nil}

      {:error, reason} ->
        {:error, {:agent, reason}}
    end
  end

  defp bound_runs_on(bound, nil), do: {:ok, bound}
  defp bound_runs_on(bound, bound), do: {:ok, bound}
  defp bound_runs_on(bound, _requested), do: {:error, {:bound_runs_on, bound}}

  defp bound_choice(%{"model" => _} = model, _provider, nil), do: {:ok, model, nil}
  defp bound_choice(model, _provider, nil), do: {:ok, nil, model}

  defp bound_choice(_model, provider, %{"kind" => "runtime", "provider" => provider} = choice),
    do: {:ok, choice, nil}

  defp bound_choice(_model, provider, _choice), do: {:error, {:bound_model, provider}}

  # Answers the params with the place to check, and where it came from.
  defp default_place(scope, params, placed) do
    cond do
      params["runs_on"] == %{"kind" => "salix"} ->
        {:ok, Map.delete(placed, "runs_on"), :salix}

      not is_nil(params["runs_on"]) ->
        {:ok, placed, :requested}

      not is_nil(placed["runs_on"]) ->
        {:ok, placed, :binding}

      not (is_nil(placed["model"]) or match?(%{"kind" => "runtime"}, placed["model"])) ->
        {:ok, placed, :salix}

      true ->
        case GroupDirectory.get_group(scope.group_id) do
          {:ok, group} ->
            case {group["default_task_place"], group_default_place(group)} do
              {%{"kind" => "salix"}, _} -> {:ok, placed, :salix}
              {_, nil} -> automatic_machine(scope, placed)
              {_, place} -> {:ok, Map.put(placed, "runs_on", place), :default}
            end

          {:error, reason} ->
            {:error, {:group, reason}}
        end
    end
  end

  defp group_default_place(%{"default_task_place" => %{"kind" => kind} = place})
       when kind in ["cloud_vm", "sandbox"] and map_size(place) == 1,
       do: place

  defp group_default_place(%{
         "default_task_place" => %{"kind" => "station", "device_id" => device_id} = place
       })
       when map_size(place) == 2 and is_binary(device_id) and device_id != "",
       do: place

  defp group_default_place(_group), do: nil

  # Selecting an external runtime already requires a machine. Internal model
  # Tasks retain their existing Salix placement.
  defp automatic_machine(scope, %{"model" => %{"kind" => "runtime"} = model} = placed) do
    case SalixIM.ConversationServer.task_request_placement(
           scope.group_id,
           scope[:task_request_identity]
         ) do
      {:ok, %{"runs_on" => pinned}} ->
        # The Cloud VM's and a sandbox's device is the place's own, given back
        # by the product; the request names the kind alone.
        request =
          if pinned["kind"] in ["cloud_vm", "sandbox"],
            do: Map.delete(pinned, "device_id"),
            else: pinned

        {:ok, Map.put(placed, "runs_on", request), :automatic}

      {:ok, nil} ->
        {:ok, Map.put(placed, "runs_on", %{"kind" => "automatic", "model" => model}), :automatic}

      {:error, reason} ->
        {:error, {:runs_on, reason, :automatic}}
    end
  end

  defp automatic_machine(_scope, placed), do: {:ok, placed, :salix}

  # A Loop Task runs inside Salix or on a sandbox (`runs_on {"kind": "sandbox"}`,
  # explicit or via Worker binding). Its Worker gives the Task's Loop its program
  # with loop.build and loop.create: inside Salix directly, or from a sandbox
  # through `SalixAgent.StationToolCalls`. A non-sandbox station's Session (and
  # the Group Cloud VM's) has no Salix tools, so a named non-sandbox station or
  # Cloud VM refuses the Task. The Group's default place (including `sandbox`)
  # gives way to Salix so routine Loop Tasks do not consume sandbox slots unless
  # explicitly requested or bound. A runtime model without a sandbox place refuses
  # the Task too.
  defp loop_place(placed, source, true) do
    cond do
      match?(%{"runs_on" => %{"kind" => "sandbox"}}, placed) and source in [:requested, :binding] ->
        {:ok, placed, source}

      match?(%{"runs_on" => %{}}, placed) and source not in [:default, :automatic] ->
        {:error, {:runs_on, :station_for_loop, source}}

      match?(%{"kind" => "runtime"}, placed["model"]) ->
        {:error, {:runs_on, :station_for_loop, :model}}

      Map.has_key?(placed, "runs_on") ->
        {:ok, Map.delete(placed, "runs_on"), :salix}

      true ->
        {:ok, placed, source}
    end
  end

  defp loop_place(placed, source, _loop?), do: {:ok, placed, source}

  # A Task of an internal Worker can run on a station instead: a desktop
  # station (`{"kind": "station", "device_id": ...}`) or the Group's Cloud VM
  # (`{"kind": "cloud_vm"}`). The product resolves the device; the station runs
  # the Task's runtime model choice (`SalixIM.Ports.TaskStations`).
  defp runs_on(scope, target_agent_id, params, source) do
    case params["runs_on"] do
      nil ->
        {:ok, nil}

      %{"kind" => "sandbox"} = request ->
        request =
          case params["repo"] do
            repo when is_map(repo) -> Map.put(request, "repo", repo)
            _none -> request
          end

        sandbox(scope, target_agent_id, request, source)

      request when is_map(request) ->
        with {:ok, _agent} <- GroupDirectory.get_agent(target_agent_id),
             {:ok, runs_on} <-
               TaskCreate.runs_on(
                 Map.put(scope, :agent_id, target_agent_id),
                 request
               ) do
          {:ok, runs_on}
        else
          {:error, reason} -> {:error, {:runs_on, reason, source}}
        end

      _other ->
        {:error, {:runs_on, :not_an_object, source}}
    end
  end

  # A create made again under a reservation whose Task was not made
  # (`reserved_conversation_id`): the sandbox that Task may hold already is
  # its own, not another under the Group's limit.
  defp sandbox(scope, target_agent_id, request, source) do
    product_scope =
      %{tenant_id: scope.tenant_id, group_id: scope.group_id, agent_id: target_agent_id}
      |> Map.merge(Map.take(scope, [:requester_user_id, :account_id]))
      |> then(fn product_scope ->
        case scope[:reserved_conversation_id] do
          id when is_binary(id) -> Map.put(product_scope, :reserved_conversation_id, id)
          _none -> product_scope
        end
      end)

    with {:ok, _agent} <- GroupDirectory.get_agent(target_agent_id),
         {:ok, %{"kind" => "sandbox"} = runs_on} <-
           TaskCreate.runs_on(product_scope, request) do
      {:ok, runs_on}
    else
      {:ok, _other} -> {:error, {:runs_on, :runs_on_unsupported, source}}
      {:error, reason} -> {:error, {:runs_on, reason, source}}
    end
  end

  # A bound Worker whose binding names only its runtime: the station runs its
  # default model of that runtime. A station bound to was set up for it; a new
  # sandbox runs only the runtimes the workspace lends it, so it is asked as
  # for a runtime the Task names (`station_runs_runtime/3`).
  defp session_model(scope, target_agent_id, params, runs_on, bound_model) do
    if is_map(bound_model) and is_nil(params["model"]) do
      with :ok <- bound_runtime_runs(scope, runs_on, bound_model), do: {:ok, bound_model}
    else
      session_model(scope, target_agent_id, params, runs_on)
    end
  end

  defp bound_runtime_runs(scope, %{"kind" => "sandbox"} = place, bound_model),
    do: station_runs_runtime(scope, place, bound_model)

  defp bound_runtime_runs(_scope, _runs_on, _bound_model), do: :ok

  # A Worker's Session for this Task can use its own model instead of the
  # Worker's (`SalixAgent.ModelChoice`). The product checks the choice: a
  # catalog choice inside Salix, or a runtime choice on a station. A runtime
  # choice without a model id runs the station's default model of that
  # runtime (on the Group's Cloud VM, the platform model with Codex); on a
  # person's computer the product is asked only whether it runs that runtime
  # at all (`station_runs_runtime/3`).
  defp session_model(scope, target_agent_id, params, runs_on) do
    case params["model"] do
      nil ->
        {:ok, nil}

      %{"kind" => "runtime", "provider" => provider} = choice
      when map_size(choice) == 2 and
             (is_supported(provider) or provider in @station_only_providers) ->
        with :ok <- model_fits_runs_on(choice, runs_on),
             :ok <- station_runs_runtime(scope, runs_on, choice),
             do: {:ok, choice}

      choice when is_map(choice) ->
        with {:ok, _agent} <- GroupDirectory.get_agent(target_agent_id),
             :ok <- model_fits_runs_on(choice, runs_on),
             {:ok, model} <-
               TaskCreate.session_model(product_scope(scope, runs_on), choice) do
          {:ok, model}
        else
          {:error, {:model, _reason}} = error -> error
          {:error, reason} -> {:error, {:model, reason}}
        end

      _other ->
        {:error, {:model, :not_an_object}}
    end
  end

  # A computer runs a runtime for this workspace only when it says so
  # (`task_models`): a person chose an account source there for it. One that
  # runs none is refused here, before the station is invited and refuses the
  # Task itself. The Group's own VM on a VMM Host keeps its platform default.
  # A new sandbox runs the runtimes of the accounts the workspace lends it: one
  # it cannot run is refused here, before a sandbox is made for a Task its
  # station would refuse.
  defp station_runs_runtime(
         scope,
         %{"kind" => "station", "device_id" => device_id} = place,
         choice
       ) do
    if device_id == SalixStore.RuntimeIds.cloud_vm_device_id(scope.group_id),
      do: :ok,
      else: product_runs_runtime(scope, place, choice)
  end

  defp station_runs_runtime(scope, %{"kind" => "sandbox"} = place, choice),
    do: product_runs_runtime(scope, place, choice)

  defp station_runs_runtime(_scope, _runs_on, _choice), do: :ok

  defp product_runs_runtime(scope, place, choice) do
    case TaskCreate.session_model(product_scope(scope, place), choice) do
      {:ok, _choice} -> :ok
      {:error, :model_selection_unsupported} -> :ok
      {:error, reason} -> {:error, {:model, reason}}
    end
  end

  # What the product checks a model against: the place, and the one account a
  # Task selected (`account_id`), which a sandbox is lent alone.
  defp product_scope(scope, place) do
    %{tenant_id: scope.tenant_id, group_id: scope.group_id, runs_on: place}
    |> put_present(:account_id, scope[:account_id])
  end

  defp model_fits_runs_on(%{"kind" => "runtime"}, nil),
    do: {:error, {:model, :runtime_requires_runs_on}}

  defp model_fits_runs_on(%{"kind" => "runtime"}, _runs_on), do: :ok
  defp model_fits_runs_on(_choice, nil), do: :ok
  defp model_fits_runs_on(_choice, _runs_on), do: {:error, {:model, :runs_on_requires_runtime}}

  defp runs_on_refusal(:not_an_object, _source), do: "runs_on must be an object"

  defp runs_on_refusal({:computer_choice_required, computers}, source),
    do:
      "this person has more than one computer connected (#{computer_list(computers)}) and has " <>
        "not said which to use. Do not choose for them. Ask in this conversation which computer " <>
        "to use, naming each computer as written here#{automatic_choice_hint(source)}, " <>
        "and create the Task on the place they pick. " <>
        "If using choices, put each computer's exact name in its own choice label. " <>
        "The Task was not made."

  defp runs_on_refusal({:computer_choice_required, computers, provider}, source),
    do:
      "this person has more than one computer connected (#{computer_list(computers)}) and has " <>
        "not said which to use. Do not choose for them. Ask in this #{provider} conversation " <>
        "which computer to use, naming each computer as written here#{automatic_choice_hint(source)}, " <>
        "and create the Task on the place they pick. " <>
        "If using choices, put each computer's exact name in its own choice label. " <>
        "The Task was not made."

  defp runs_on_refusal({:computer_choice_other, named}, _source),
    do:
      "this person chose #{computer_list(named)} in this conversation, not the computer this " <>
        "Task is aimed at. Create the Task on the computer they chose, or ask again in this " <>
        "conversation if they changed their mind. The Task was not made."

  defp runs_on_refusal({:computer_choice_other, named, provider}, _source),
    do:
      "this person chose #{computer_list(named)} in this #{provider} conversation, not the " <>
        "computer this Task is aimed at. Create the Task on the computer they chose, or ask " <>
        "again in this #{provider} conversation if they changed their mind. The Task was not made."

  defp runs_on_refusal(:station_candidate_page_exhausted, _source),
    do:
      "the first eight personal Station candidates are unavailable; choose a device explicitly to check another Station"

  defp runs_on_refusal(:runs_on_unsupported, _source),
    do: "this product does not accept runs_on; omit it"

  defp runs_on_refusal(:station_for_loop, :binding),
    do:
      "this Worker runs its Tasks on a station (its station binding), and a Loop Task " <>
        "runs inside Salix or on a sandbox, where its Worker creates the Loop. Give agent_id of a Worker " <>
        "that runs inside Salix or on a sandbox. The Task was not made."

  defp runs_on_refusal(:station_for_loop, :model),
    do:
      "a Loop Task runs inside Salix or on a sandbox, where its Worker creates the Loop, and a model of " <>
        "kind runtime runs only on a machine. Give runs_on {kind: sandbox}. Omit model or give one not of kind runtime. " <>
        "The Task was not made."

  # A Loop Task made on a non-sandbox station: its station Worker has no Salix tools
  # to create a new Loop.
  defp runs_on_refusal(:station_for_loop, :task),
    do:
      "this Task runs on a station, and a Loop runs only inside Salix or on a sandbox, where its Worker " <>
        "creates it, so this Task cannot get a new Loop. Create a new Loop Task with " <>
        "task.create with runs_on {kind: salix} or {kind: sandbox}."

  defp runs_on_refusal(:station_for_loop, _source),
    do:
      "a Loop Task runs inside Salix or on a sandbox, where its Worker creates the Loop; a Task on a " <>
        "station or Cloud VM cannot. Give runs_on {kind: default}, {kind: salix}, or {kind: sandbox}, and omit a model of " <>
        "kind runtime unless using a sandbox. The Task was not made."

  # The Group's default place is the retired Cloud VM: {kind: default} would
  # come back here. The Router names a place; the user changes the default.
  defp runs_on_refusal(:cloud_vm_retired, :default),
    do:
      "the Group's default place to run Tasks is its Cloud VM, which is retired here: " <>
        "sandboxes have taken its place. Give runs_on {kind: sandbox} for a " <>
        "managed sandbox (with repo {owner, name} to work in a repository), or {kind: station, " <>
        "device_id} for a connected computer, not {kind: default}; ask the user to change the " <>
        "default place in the product's settings. The Task was not made."

  # The Group's default place refused the Task: the refusal a place the Router
  # named gets, and that the place is the Group's default, which people change
  # in the product's settings.
  defp runs_on_refusal(reason, :default),
    do:
      runs_on_refusal(reason, :requested) <>
        " (It is the Group's default place to run Tasks, set in the product's settings. " <>
        "Tell the user, or give runs_on {kind: salix} to run the Task inside Salix.)"

  # Automatic placement started the Group's Cloud VM and it did not come up
  # within its budget (`SalixWeb.TaskStations`); a Task that names the Cloud
  # VM waits for it instead (`SalixWeb.StationTasks`).
  defp runs_on_refusal(:cloud_vm_not_running, _source),
    do:
      "the Group's Cloud VM did not come up in time: give runs_on {kind: cloud_vm} to have the Task wait for it"

  defp runs_on_refusal(:device_offline, _source),
    do: "that station is not connected now; the Task was not made"

  defp runs_on_refusal({reason, info}, _source)
       when reason in [:device_needs_access, :device_needs_station, :station_outdated],
       do: station_refusal(reason, info)

  defp runs_on_refusal(:repo_requires_sandbox, _source),
    do:
      "repo requires runs_on {kind: sandbox}. Describe existing files in content when using another machine."

  defp runs_on_refusal(:mini_app_requires_sandbox, _source),
    do:
      "mini_app requires runs_on {kind: sandbox} and repo {owner, name}: an app is built " <>
        "in a coding sandbox. The Task was not made."

  defp runs_on_refusal(:mini_app_repo_mismatch, _source),
    do:
      "repo must be the app's repository, the repo internal.apps.create returned. " <>
        "The Task was not made."

  defp runs_on_refusal(:mini_app_not_found, _source),
    do:
      "mini_app must be {app_id} of an app of this Workspace, the app_id " <>
        "internal.apps.create returned. The Task was not made."

  defp runs_on_refusal(:mini_apps_unavailable, _source),
    do: "apps are not set up here; omit mini_app. The Task was not made."

  defp runs_on_refusal(:sandbox_unavailable, _source),
    do: "sandboxes are not set up here; give another place. The Task was not made."

  defp runs_on_refusal(:github_not_connected, _source),
    do:
      "the Workspace has no GitHub account connected, so a sandbox cannot check out the " <>
        "repository. Ask the user to connect GitHub in Settings > Plugins. The Task was not made."

  defp runs_on_refusal(:github_reauthorization_required, _source),
    do:
      "the Workspace's GitHub connection needs the user to sign in again (Settings > Plugins). " <>
        "The Task was not made."

  defp runs_on_refusal(:github_unavailable, _source),
    do:
      "GitHub credentials could not be read just now; try again shortly. " <>
        "The Task was not made."

  defp runs_on_refusal({:repo_not_found, repo}, _source),
    do:
      "the connected GitHub account cannot read #{repo}; check the owner and name. " <>
        "The Task was not made."

  defp runs_on_refusal(:invalid_repo, _source),
    do:
      "repo must be {owner, name, base_ref?, branch?} or {owner, name, pull_request} with GitHub " <>
        "names; the Task was not made"

  defp runs_on_refusal({:pull_request_not_found, ref}, _source),
    do:
      "the connected GitHub account cannot read pull request #{ref}; check the number. " <>
        "The Task was not made."

  defp runs_on_refusal({:pull_request_unreadable, ref}, _source),
    do:
      "GitHub did not answer about pull request #{ref} just now; try again. " <>
        "The Task was not made."

  defp runs_on_refusal({:pull_request_branch_unusable, number}, _source),
    do:
      "pull request ##{number}'s head branch is gone or has a name a sandbox cannot check out. " <>
        "Omit pull_request to work on a new Task branch. The Task was not made."

  defp runs_on_refusal({:pull_request_not_open, number, state}, _source),
    do:
      "pull request ##{number} is #{state}, so a Task cannot continue it. Omit pull_request to " <>
        "work on a new Task branch. The Task was not made."

  defp runs_on_refusal({:pull_request_from_fork, number}, _source),
    do:
      "pull request ##{number} comes from a branch of another repository, which the sandbox " <>
        "cannot push to. Omit pull_request to work on a new Task branch. The Task was not made."

  defp runs_on_refusal({:sandbox_limit, max}, _source),
    do:
      "the Workspace already runs #{max} sandboxes, the most it may; end one " <>
        "(set its Task completed) or wait. The Task was not made."

  # The fee control refused the sandbox's start (`SalixWeb.CodingSandboxes.authorize/4`).
  # The fee control did not answer at all (`{:error, reason}` from the authorizer).
  defp runs_on_refusal({:billing_error, _reason}, _source),
    do: "billing is temporarily unavailable; try again later. The Task was not made."

  # `decision` is the fee control's `Decision` struct in production (no
  # Access), a map in tests: read it with `Map.get`.
  defp runs_on_refusal({:billing_unavailable, decision}, _source) do
    reason =
      (is_map(decision) && (Map.get(decision, :reason) || Map.get(decision, "reason"))) ||
        "fee_control_error"

    what =
      case reason do
        "insufficient_credits" ->
          "the Workspace has no credits for a sandbox; ask the user to add credits"

        "account_inactive" ->
          "the Workspace's billing account is unavailable"

        "sandbox_restricted" ->
          "managed sandboxes are not available to this Workspace; give runs_on " <>
            "{kind: station, device_id} for one of its own stations"

        _other ->
          "billing is temporarily unavailable (#{reason}); try again later"
      end

    what <> ". The Task was not made."
  end

  defp runs_on_refusal(:device_not_found, _source),
    do: "that station is not known in this Group; check device.list"

  defp runs_on_refusal(:cloud_vm_disabled, _source),
    do: "the Workspace has no Cloud VM available now; give another station"

  # Where the Group's Cloud VM is retired (`SalixAgent.Sandboxes.cloud_vm_retired?/1`).
  defp runs_on_refusal(:cloud_vm_retired, :binding),
    do:
      "the Group's Cloud VM is retired here: sandboxes have taken its place. The Worker is " <>
        "bound to it; bind the Worker with station_binding.runs_on {kind: sandbox}, or give " <>
        "the Task runs_on {kind: sandbox}. The Task was not made."

  defp runs_on_refusal(:cloud_vm_retired, _source),
    do:
      "the Group's Cloud VM is retired here: sandboxes have taken its place. Give runs_on " <>
        "{kind: sandbox} for a managed sandbox (with repo {owner, name} to work in a " <>
        "repository), or {kind: default}. The Task was not made."

  defp runs_on_refusal(reason, _source), do: "runs_on is not usable here: #{inspect(reason)}"

  defp computer_list(computers) do
    Enum.map_join(computers, ", ", fn computer ->
      ~s|"#{computer["name"]}" (device_id #{computer["device_id"]}, station device_id station:#{computer["station_id"]})|
    end)
  end

  defp automatic_choice_hint(:automatic),
    do: " (or offer a cloud sandbox / Salix if the work does not need one of these computers)"

  defp automatic_choice_hint(_source), do: ""

  # A device that cannot take Tasks: what its user does, for the agent to pass
  # on, with the structured reason (`SalixStore.StationReadiness`).
  defp station_refusal(:device_needs_access = reason, info),
    do:
      "#{SalixStore.StationReadiness.instructions(reason)} The Task was not made " <>
        "(reason: #{reason}; access #{info["access"]}). Tell the user."

  defp station_refusal(reason, info) do
    tasks = if info["tasks"], do: "tasks #{info["tasks"]}, ", else: ""

    "#{SalixStore.StationReadiness.instructions(reason)} The Task was not made " <>
      "(reason: #{reason}; #{tasks}needs tasks #{info["required_tasks"]}). Tell the user."
  end

  defp model_refusal(:not_an_object), do: "model must be an object"
  defp model_refusal(:runtime_requires_runs_on), do: "model of kind runtime requires runs_on"
  defp model_refusal(:runs_on_requires_runtime), do: "runs_on requires model of kind runtime"

  defp model_refusal(:model_selection_unsupported),
    do: "this product does not accept model; omit it to use the default Task model"

  defp model_refusal(:model_not_allowed),
    do:
      "the organization does not allow this model choice; ask the user to pick another or an admin to allow it"

  defp model_refusal({:not_on_station, models}),
    do:
      "that station does not run this model for this workspace; it runs #{Jason.encode!(models)}. " <>
        "A runtime it lists no model for has no account chosen there for this workspace: do not choose one for the person. " <>
        "To do the work on that computer now, create a Task with runs_on {kind: salix} and no runtime model; " <>
        "its Worker drives the computer with env.exec (environment \"station\"), station.fs and station.process. " <>
        "The Task was not made."

  defp model_refusal({:not_in_sandbox, []}),
    do:
      "a sandbox here runs no runtime: the workspace lends a sandbox no Codex or Claude account. " <>
        "Create the Task elsewhere, or tell the person a sandbox needs an account. The Task was not made."

  defp model_refusal({:not_in_sandbox, runtimes}),
    do:
      "a sandbox here does not run this runtime: the workspace lends a sandbox accounts for " <>
        "#{Enum.join(runtimes, ", ")} only. Give model {kind: runtime, provider} with one of those, " <>
        "or omit model. The Task was not made."

  defp model_refusal({:not_on_stillfail, models}),
    do:
      "that Monoid (still.fail) workspace does not run this model; its task_models are #{Jason.encode!(models)}. " <>
        "Omit model to run the workspace's own default model, or give model {kind: runtime, provider} with " <>
        "a runtime it lists and a model id only from its list (a runtime listed with no model ids runs its " <>
        "default). Do not do this work with env.exec: a Monoid (still.fail) station runs no command. The Task was not made."

  defp model_refusal(:model_not_served),
    do:
      "no enabled account of this workspace serves this model, so the Task would stop at its first round. " <>
        "Choose a model agent.models lists, or its platform model when it lists one. The Task was not made."

  defp model_refusal(:pay_per_use_required),
    do:
      "only pay-per-use API keys serve this model here. Set allow_paid true only after telling the user that " <>
        "pay-per-use credentials will serve the Task, or choose a model a subscription serves (agent.models). " <>
        "The Task was not made."

  defp model_refusal(reason),
    do: "model is not usable here: #{inspect(reason)}; check agent.models"

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
