defmodule BridgeForTeams.Operators.ProbationChat do
  @moduledoc """
  The direct lead's probation decision, given in a private chat message to
  the AI colleague (`SalixAgent.Tools.OperatorProbation`, which admits only a
  person's own message in a private chat and passes its sealed principal).

  The principal (`provider_user|<connect_id>|<user_id>`) must be the lead:
  the lead's email, looked up on that connect of the Swarm's Group
  (`SalixIM.ConnectPeople`, Slack `users.lookupByEmail`, Feishu and Lark
  `batch_get_id`), must name the same user id. Then the decision is the
  lead's own change (`BridgeForTeams.Operators.update_operator/5`), with its
  audit row, and only on the probation it was decided on: if the probation
  changed meanwhile (confirmed or extended elsewhere), it is
  `{:error, :probation_changed}`. Anyone else, a connect of another Group, or
  a Swarm that is not on probation decides nothing.
  """

  import Ecto.Query

  alias BridgeForTeams.{Operators, Repo}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{Organization, Project, User}

  @max_days 90

  @doc """
  `request`: `"tenant_id"`, `"group_id"`, `"requester_principal"`,
  `"decision"` (`"confirm"` or `"extend"`) and `"days"` (with extend).
  `{:ok, %{"status", "probation_ends_at"}}` or `{:error, reason}`.
  """
  @spec decide(map()) :: {:ok, map()} | {:error, term()}
  def decide(%{} = request) do
    with {:ok, connect_id, user_id} <- principal(request["requester_principal"]),
         {:ok, org, project} <- operator(request["tenant_id"], request["group_id"]),
         true <- not is_nil(project.operator_probation_ends_at) || {:error, :not_on_probation},
         %User{} = lead <- lead(project) || {:error, :not_lead},
         :ok <- same_person(org, project, connect_id, user_id, lead),
         {:ok, change} <- change(request["decision"], request["days"]),
         {:ok, updated} <-
           Operators.update_operator(org, project, lead, change,
             probation_ends_at: project.operator_probation_ends_at
           ) do
      {:ok,
       %{
         "status" => if(updated.operator_probation_ends_at, do: "extended", else: "confirmed"),
         "probation_ends_at" => updated.operator_probation_ends_at
       }}
    end
  end

  def decide(_request), do: {:error, :invalid_request}

  defp principal(value) when is_binary(value) do
    case String.split(value, "|", parts: 3) do
      ["provider_user", connect_id, user_id] when connect_id != "" and user_id != "" ->
        {:ok, connect_id, user_id}

      _other ->
        {:error, :not_lead}
    end
  end

  defp principal(_value), do: {:error, :not_lead}

  defp operator(tenant_id, group_id)
       when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    from(p in Project,
      join: o in Organization,
      on: o.id == p.org_id,
      where:
        p.salix_group_id == ^group_id and o.salix_tenant_id == ^tenant_id and
          is_nil(p.archived_at) and not is_nil(p.operator_role_template),
      select: {o, p},
      limit: 1
    )
    |> Repo.one()
    |> case do
      {org, project} -> {:ok, org, project}
      nil -> {:error, :not_on_probation}
    end
  end

  defp operator(_tenant_id, _group_id), do: {:error, :invalid_request}

  defp lead(%Project{operator_lead_user_id: nil}), do: nil
  defp lead(%Project{operator_lead_user_id: id}), do: Repo.get(User, id)

  # The connect must be one of this Group's: the lookup reads it through the
  # Group, and fails for any other.
  defp same_person(org, project, connect_id, user_id, lead) do
    case Client.call_optional(:data_policy_people, [
           org.salix_tenant_id,
           project.salix_group_id,
           connect_id,
           lead.email
         ]) do
      {:ok, people} when is_list(people) ->
        if Enum.any?(people, &(is_map(&1) and &1["id"] == user_id)),
          do: :ok,
          else: {:error, :not_lead}

      _unresolved ->
        {:error, :not_lead}
    end
  end

  defp change("confirm", _days), do: {:ok, %{"graduate" => true}}

  defp change("extend", days) when is_integer(days) and days >= 1 and days <= @max_days,
    do: {:ok, %{"probation_days" => days}}

  defp change("extend", _days), do: {:error, :invalid_days}
  defp change(_decision, _days), do: {:error, :invalid_request}
end
