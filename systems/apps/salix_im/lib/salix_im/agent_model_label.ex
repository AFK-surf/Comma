defmodule SalixIM.AgentModelLabel do
  @moduledoc """
  Best-effort display label for one Task worker.

  Reads the same canonical control records `SalixIM.GroupDirectory` exposes.
  A Task Session with its own catalog or platform choice displays it;
  otherwise Workers display the model they chose (`model`), or the platform
  model's name when they follow it. A Worker bound to a station
  (`SalixAgent.StationBinding`) displays `runtime · model`: the Task
  Session's runtime choice, then the binding's model. Without one, the
  station runs its runtime's default, which Salix does not know in advance.

  Resolution is read-only and never fails a caller — a missing agent or label
  field yields `""`.
  """

  alias SalixIM.GroupDirectory
  alias SalixStore.{Keys, S3}

  @max_label_length 80
  @own_login_runtimes ~w(codex claude agy grok devin hermes kiro dsh pi cursor copilot)

  @doc """
  Formats a runtime/model pair into a bounded Task-card display label.
  """
  @spec format_runtime_label(term(), term()) :: String.t()
  def format_runtime_label(runtime, model) do
    runtime = trim(runtime)
    model = trim(model)

    cond do
      runtime != "" and model != "" -> runtime <> " · " <> model
      runtime != "" and runtime in @own_login_runtimes -> runtime <> " · runtime default"
      runtime != "" -> runtime
      model != "" -> model
      true -> ""
    end
    |> trim()
    |> String.slice(0, @max_label_length)
  end

  @doc """
  `session_model` is the Task Session's own model choice
  (`SalixAgent.ModelChoice`), kept on the Worker participant's payload.
  """
  @spec resolve(term(), term(), keyword()) :: String.t()
  def resolve(agent_id, session_model \\ nil, opts \\ []) do
    with agent_id when agent_id != "" <- trim(agent_id),
         {:ok, agent} <- GroupDirectory.get_agent(agent_id) do
      agent
      |> label(agent["station_binding"], session_model, opts)
      |> trim()
      |> String.slice(0, @max_label_length)
    else
      _ -> ""
    end
  end

  defp label(
         _agent,
         %{"runs_on" => %{}, "model" => %{"provider" => provider} = model},
         session_model,
         _opts
       ) do
    provider = trim(provider)

    runtime_label(provider, [
      fn -> runtime_choice_model(session_model, provider) end,
      fn -> trim(model["model"]) end
    ])
  end

  defp label(agent, binding, session_model, opts) do
    case maybe_cmft_label(agent, opts) do
      {:ok, label} -> label
      :passthrough -> non_station_label(agent, binding, session_model, opts)
    end
  end

  # A Task Session inside Salix runs its explicit choice when it has one;
  # otherwise it dynamically resolves the Group's/product's `default_task_model`
  # (`SalixAgent.TaskModel`), custom Worker `model`, or platform default.
  defp non_station_label(_agent, _binding, %{"kind" => "catalog", "model" => model}, _opts)
       when is_binary(model),
       do: trim(model)

  defp non_station_label(_agent, _binding, %{"kind" => "platform"}, _opts), do: platform_name()

  defp non_station_label(agent, _binding, _session_model, opts) do
    case effective_worker_default_model(agent, opts) do
      %{"kind" => kind, "model" => model}
      when kind in ["catalog", "runtime"] and is_binary(model) ->
        trim(model)

      %{"kind" => "platform"} ->
        platform_name()

      _ ->
        platform_name()
    end
  end

  defp effective_worker_default_model(agent, opts) do
    result =
      case group_for_label(agent, opts) do
        %{} = group when map_size(group) > 0 ->
          SalixAgent.AgentModel.worker_session_choice_for_group(agent, group, :selection)

        _ ->
          SalixAgent.AgentModel.worker_session_choice(agent, :selection)
      end

    case result do
      {:ok, choice, _source} -> choice
      _ -> nil
    end
  end

  defp group_for_label(agent, opts) do
    group_id =
      trim(agent["group_id"])
      |> case do
        "" ->
          opts
          |> Keyword.get(:conversation)
          |> then(fn conv -> if is_map(conv), do: trim(conv["agent_group_id"]), else: "" end)

        id ->
          id
      end

    if group_id != "" do
      case GroupDirectory.get_group(group_id) do
        {:ok, group} when is_map(group) -> group
        _ -> %{}
      end
    else
      %{}
    end
  end

  defp maybe_cmft_label(agent, opts) when is_list(opts) do
    conversation = Keyword.get(opts, :conversation)

    if is_map(conversation) and is_nil(conversation["runs_on"]) and
         not triage_investigation?(conversation) do
      cmft_model_label(conversation, agent)
    else
      :passthrough
    end
  end

  defp maybe_cmft_label(_agent, _opts), do: :passthrough

  defp triage_investigation?(conversation) do
    get_in(conversation, ["metadata", "triage_investigation"]) == true or
      is_map(get_in(conversation, ["source_refs", "triage_investigation"]))
  end

  defp cmft_model_label(conversation, agent) do
    mod = SystemsRuntime.get_env(:salix_im, :cmft_model_label_mod)

    if is_atom(mod) and not is_nil(mod) and Code.ensure_loaded?(mod) and
         function_exported?(mod, :resolve_worker_model_label, 2) do
      try do
        case mod.resolve_worker_model_label(conversation, agent) do
          {:ok, label} when is_binary(label) -> {:ok, label}
          _ -> :passthrough
        end
      rescue
        _ -> :passthrough
      catch
        :exit, _ -> :passthrough
      end
    else
      :passthrough
    end
  end

  defp runtime_label("", _models), do: ""

  defp runtime_label(provider, models) do
    format_runtime_label(provider, Enum.find_value(models, &nonblank(&1.())))
  end

  defp runtime_choice_model(%{"kind" => "runtime", "provider" => provider} = choice, provider),
    do: trim(choice["model"])

  defp runtime_choice_model(_choice, _provider), do: ""

  # The members' name of the platform model (`SalixAgent.PlatformModels.name/0`),
  # read without a production dependency from salix_im to salix_agent.
  defp platform_name do
    with {:ok, %{body: body}} <- S3.get(Keys.ctl_system_platform_models()),
         {:ok, %{"name" => name}} when is_binary(name) <- Jason.decode(body) do
      name
    else
      _ -> "Comma"
    end
  end

  defp nonblank(""), do: nil
  defp nonblank(value), do: value

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_value), do: ""
end
