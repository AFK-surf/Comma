defmodule Comma.TeamModelPolicy do
  @moduledoc """
  The CFT organization model policy in a Team Comma Workspace (`kind:
  "team"`).

  The policy is the Workspace's `org_model_policy`, a read-only projection of
  the CFT `Organization` (`Comma.TeamWorkspaces.apply_org_projection/1`):

      %{"allowed_models" => [choice], "default_router_model" => choice | nil,
        "default_task_model" => choice | nil}

  It uses the semantics of `BridgeForTeams.Models`:

    * An empty or missing `allowed_models` allows every model.
    * An allowed choice without `reasoning_effort` allows its model at any
      effort. An allowed choice with an effort allows only that effort.
      `allow_paid` must match (for Team catalog choices it is retained as a
      policy-matching field even though execution runs on org-credit-funded
      platform keys). A missing `allow_paid` is `false`.
    * The platform model (`kind: "platform"`, Comma's built-in model) and a
      station's runtime model (`kind: "runtime"`) need no allowance.
    * A choice with the platform Router mark is never allowed.

  A Team Workspace never runs a choice that pins a Profile (`profile_id`).
  This is a product rule, not a missing feature: a Team Workspace's catalog
  choice runs on platform keys (`CommaWeb.AgentManagement`), so a pinned
  Profile has nothing to pin. The same rule removes allowed choices and org
  defaults that pin a Profile. A choice with the platform Router mark is no
  allowed choice either; the platform serves it as it serves the platform
  model.

  The organization policy only narrows. The hosted model allowance of the
  Workspace's billing account (docs/billing-models.md#hosted-model-allowance)
  then limits the models platform keys serve, whatever the organization
  allows.

  `govern/3` decides the model that an Agent or a Session of the Workspace
  runs. Every round asks it, so a policy change applies to the next round
  without a write to Salix. A standard Workspace has no policy.
  """

  import Ecto.Query

  alias Comma.Data.Workspace
  alias Comma.Repo

  @type policy :: map() | nil
  @type choice :: map()

  @choice_keys ~w(kind model reasoning_effort allow_paid)

  @doc "Whether `workspace` (a Workspace map or row) is a Team Workspace."
  @spec team?(map()) :: boolean()
  def team?(%{"kind" => "team"}), do: true
  def team?(%{kind: "team"}), do: true
  def team?(_workspace), do: false

  @doc """
  The policy of a Team Workspace that owns the Salix tenant `tenant_id`, or
  `{:error, :not_found}`. It reads one row by primary key.
  """
  @spec for_workspace(String.t(), String.t()) :: {:ok, policy()} | {:error, :not_found}
  def for_workspace(workspace_id, tenant_id)
      when is_binary(workspace_id) and is_binary(tenant_id) do
    from(w in Workspace,
      where: w.id == ^workspace_id and w.kind == "team" and w.salix_tenant_id == ^tenant_id,
      select: {w.id, w.org_model_policy}
    )
    |> Repo.one()
    |> case do
      {_id, policy} -> {:ok, policy}
      nil -> {:error, :not_found}
    end
  end

  def for_workspace(_workspace_id, _tenant_id), do: {:error, :not_found}

  @doc "Whether the policy limits the catalog models to its allowed list."
  @spec restricted?(policy()) :: boolean()
  def restricted?(%{"allowed_models" => [_ | _]}), do: true
  def restricted?(_policy), do: false

  @doc """
  The allowed choices that a Team Workspace can run: catalog choices without
  a pinned Profile or the platform Router mark, in stored form.
  """
  @spec allowed_choices(policy()) :: [choice()]
  def allowed_choices(%{"allowed_models" => allowed}) when is_list(allowed),
    do: for(choice <- allowed, usable?(choice), uniq: true, do: normalize(choice))

  def allowed_choices(_policy), do: []

  @doc "Whether the policy lets a Team Workspace run `choice`."
  @spec allows?(policy(), term()) :: boolean()
  def allows?(_policy, %{"kind" => "platform"}), do: true
  def allows?(_policy, %{"kind" => "runtime"}), do: true

  def allows?(policy, %{"kind" => "catalog"} = choice) do
    usable?(choice) and
      (not restricted?(policy) or Enum.any?(allowed_choices(policy), &allows_choice?(&1, choice)))
  end

  def allows?(_policy, _choice), do: false

  @doc "Resolve a cloud Task's catalog id and optional effort to a choice the org allows."
  def task_choice(policy, %{"model" => model_id} = choice) do
    requested_effort = choice["reasoning_effort"]
    has_allow_paid? = Map.has_key?(choice, "allow_paid")
    requested_allow_paid = choice["allow_paid"]

    if has_allow_paid? and not is_boolean(requested_allow_paid) do
      {:error, :invalid_model_configuration}
    else
      with {:ok, model} <- SalixAgent.Models.get(model_id) do
        choices = List.wrap(default_for(policy, "worker")) ++ allowed_choices(policy)

        allowed =
          Enum.find_value(choices, fn allowed ->
            effort = requested_effort || allowed["reasoning_effort"]

            if allowed["kind"] == "catalog" and
                 allowed["model"] == model_id and
                 (is_nil(effort) or effort in model["efforts"]) and
                 (not has_allow_paid? or
                    Map.get(allowed, "allow_paid", false) == requested_allow_paid) do
              candidate =
                if effort, do: Map.put(allowed, "reasoning_effort", effort), else: allowed

              if allows_choice?(allowed, candidate), do: candidate
            end
          end)

        cond do
          allowed -> {:ok, allowed}
          restricted?(policy) -> {:error, :model_not_allowed_by_org}
          true -> {:ok, choice}
        end
      else
        :error -> {:error, :invalid_model_configuration}
      end
    end
  end

  @doc """
  Check a requested choice for a write in `workspace` (a Workspace map). A
  standard Workspace allows every choice. A Team Workspace refuses a choice
  that its policy does not allow with `:model_not_allowed_by_org`.
  """
  @spec check(map(), term()) :: :ok | {:error, :model_not_allowed_by_org}
  def check(workspace, choice) do
    cond do
      not team?(workspace) -> :ok
      is_nil(choice) -> :ok
      allows?(workspace["org_model_policy"], choice) -> :ok
      true -> {:error, :model_not_allowed_by_org}
    end
  end

  @doc """
  The org default of `role` (`"router"` or `"worker"`, the Task role) in
  stored form, or nil when the org has none or the policy does not allow it.
  """
  @spec default_for(policy(), String.t()) :: choice() | nil
  def default_for(policy, role) when is_map(policy) do
    case policy[default_key(role)] do
      %{"kind" => "catalog"} = choice ->
        if allows?(policy, choice), do: normalize(choice)

      %{"kind" => "platform", "tier" => tier, "model" => model} = choice
      when is_binary(tier) and is_binary(model) ->
        if SalixAgent.PlatformModels.platform_model_choice?(choice), do: choice

      _none ->
        nil
    end
  end

  def default_for(_policy, _role), do: nil

  defp default_key("router"), do: "default_router_model"
  defp default_key("worker"), do: "default_task_model"
  defp default_key(_role), do: nil

  @doc """
  The model that an Agent or Session of a Team Workspace runs. `choice` is
  the model it would run without the policy. `context` names the Agent's
  `role` and the `source` of `choice`: `:platform_default` when the Agent
  follows the platform model of its role, `:pinned` for the Agent's own
  choice, `:session` for a Session's own choice.

    * A choice that is followed, not chosen, gives way to the org default of
      the role.
    * An allowed choice stays, and so does a Router choice with the platform
      Router mark, which only the platform admin stores and the platform
      serves, as it serves the platform model.
    * A choice that the policy does not allow is never run. It gives way to
      the org default of the role, else to the first allowed choice, else to
      the platform model of the role (answered as nil).
  """
  @spec govern(policy(), choice(), map()) :: {:ok, choice() | nil}
  def govern(policy, choice, %{role: role, source: :platform_default}),
    do: {:ok, default_for(policy, role) || choice}

  def govern(policy, choice, %{role: role}) do
    if allows?(policy, choice) or platform_router?(choice),
      do: {:ok, choice},
      else: {:ok, default_for(policy, role) || List.first(allowed_choices(policy))}
  end

  @doc """
  Narrow the models a Router may choose (`agent.models`,
  `SalixAgent.AccountPool.servable_models/2`) to the policy, as
  `BridgeForTeams.Models.router_model_filter/2` does for a CFT swarm, without
  pinned Profiles. A model stays when an allowed choice names it, with an
  effort the model offers or none, and the Workspace's accounts can serve
  that choice: without `allow_paid` only a subscription can.
  """
  @spec model_filter(policy()) :: ([map()] -> [map()])
  def model_filter(policy) do
    if restricted?(policy) do
      allowed = allowed_choices(policy)
      fn models -> Enum.flat_map(models, &servable_model(&1, allowed)) end
    else
      &Function.identity/1
    end
  end

  defp servable_model(%{"id" => id} = model, allowed) do
    subscription? = model["served_by"] == "subscription"

    choices =
      Enum.filter(allowed, fn choice ->
        choice["model"] == id and (choice["allow_paid"] == true or subscription?)
      end)

    case narrow(model, choices) do
      nil ->
        []

      narrowed ->
        [
          Map.merge(narrowed, %{
            "requires_allow_paid" => Enum.all?(choices, &(&1["allow_paid"] == true)),
            "choices" => choices
          })
        ]
    end
  end

  defp servable_model(_model, _allowed), do: []

  @doc """
  Narrow catalog models (`SalixAgent.Models.list/0`) to those the policy
  allows, each with only the efforts that its allowed choices allow. An
  unrestricted policy keeps every model.
  """
  @spec catalog_models(policy(), [map()]) :: [map()]
  def catalog_models(policy, models) do
    if restricted?(policy) do
      allowed = allowed_choices(policy)

      for %{"id" => id} = model <- models,
          narrowed = narrow(model, Enum.filter(allowed, &(&1["model"] == id))),
          narrowed != nil,
          do: narrowed
    else
      models
    end
  end

  @doc "The allowed catalog entries that the platform can serve."
  def platform_catalog_models(policy) do
    models =
      if restricted?(policy) do
        catalog_models(policy, SalixAgent.Models.list())
      else
        SalixAgent.Models.listed()
        |> include_configured_defaults(policy)
      end

    SalixAgent.AccountPool.platform_catalog_models(models)
  end

  defp include_configured_defaults(models, policy) do
    present = MapSet.new(models, & &1["id"])

    extras =
      for role <- ~w(router worker),
          %{"kind" => "catalog", "model" => id} <- [default_for(policy, role)],
          not MapSet.member?(present, id),
          {:ok, model} <- [SalixAgent.Models.get(id)],
          uniq: true,
          do: model

    models ++ extras
  end

  # The model with the efforts that `choices` allow, or nil when no choice
  # names an effort the model offers or none.
  defp narrow(model, choices) do
    efforts = List.wrap(model["efforts"])

    choices =
      Enum.filter(choices, &(blank?(&1["reasoning_effort"]) or &1["reasoning_effort"] in efforts))

    cond do
      choices == [] ->
        nil

      Enum.any?(choices, &blank?(&1["reasoning_effort"])) ->
        model

      true ->
        allowed = Enum.map(choices, & &1["reasoning_effort"])
        Map.put(model, "efforts", Enum.filter(efforts, &(&1 in allowed)))
    end
  end

  @doc """
  The policy as the Settings page reads it: whether it limits models, the
  allowed choices and the org defaults that the Workspace can run.
  """
  @spec public(policy()) :: map()
  def public(policy) do
    %{
      "restricted" => restricted?(policy),
      "allowed_models" => allowed_choices(policy),
      "default_router_model" => default_for(policy, "router"),
      "default_task_model" => default_for(policy, "worker")
    }
  end

  defp platform_router?(choice), do: match?(%{"kind" => "catalog", "platform" => true}, choice)

  defp usable?(%{"kind" => "catalog", "model" => model} = choice) when is_binary(model),
    do: choice["platform"] != true and blank?(choice["profile_id"])

  defp usable?(_choice), do: false

  # An allowed choice without an effort allows every effort of its model.
  defp allows_choice?(allowed, choice) do
    choice = normalize(choice)

    if Map.has_key?(allowed, "reasoning_effort"),
      do: allowed == choice,
      else: allowed == Map.delete(choice, "reasoning_effort")
  end

  # The compared and stored form: the choice keys, without empty values, and
  # `allow_paid` false when it is missing.
  defp normalize(choice) do
    choice
    |> Map.take(@choice_keys)
    |> Map.reject(fn {_key, value} -> blank?(value) end)
    |> Map.put_new("allow_paid", false)
  end

  defp blank?(value), do: value in [nil, ""]
end
