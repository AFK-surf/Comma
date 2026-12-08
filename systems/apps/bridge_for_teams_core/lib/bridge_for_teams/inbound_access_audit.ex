defmodule BridgeForTeams.InboundAccessAudit do
  @moduledoc """
  The audit trail of who may reach an Agent Swarm through its Feishu and
  Lark connects (`inbound_whitelist` on the Salix Group,
  `SalixIM.LarkSuiteInboundGate`).

  Each change a Data policy write makes (`BridgeForTeams.MemoryWriters`), and
  each decision a lead makes on a whitelist request card
  (`SalixIM.LarkSuiteWhitelistRequests`), is one audit row with an action
  under `inbound_whitelist.` and the Swarm as its resource
  (`resource_type: "project"`), so the Operations audit list shows it only to
  readers who may see that Swarm and filters it by action. Rows hold counts,
  department ids and connect ids, never an open_id or a name.

  A change that lets more people in (the whitelist turned off, a person or a
  department added, `deny_external` turned off, a request approved) also
  emails the Organization owners (`BridgeForTeams.OwnerNotifications`, kind
  `"inbound_access_widened"`), at most once a UTC day per Swarm, and only
  points them to the audit list: the email names no person.

  Best effort: a write that already happened is never undone because its
  audit row or email could not be recorded.
  """

  require Logger

  import Ecto.Query

  alias BridgeForTeams.{Observability, OwnerNotifications, Repo}
  alias BridgeForTeams.Schema.Project

  @prefix "inbound_whitelist."
  @widening ~w(inbound_whitelist.disabled inbound_whitelist.member_added
               inbound_whitelist.department_added inbound_whitelist.deny_external_disabled
               inbound_whitelist.request_approved)

  @doc "The audit action prefix of every row this module writes."
  @spec action_prefix() :: String.t()
  def action_prefix, do: "inbound_whitelist"

  @doc """
  Records what one Data policy write changed in the Swarm's inbound
  whitelist. `before` is the whitelist the write read (`restricted`,
  `members`, `deny_external`, `departments`), `next` the one it wrote.
  `actor` is `%{user_id: _, label: _}`.
  """
  @spec policy_changed(Project.t(), map(), map(), map()) :: :ok
  def policy_changed(%Project{} = project, actor, before, next)
      when is_map(before) and is_map(next) do
    changes(before, next)
    |> Enum.map(fn {action, metadata, diff} ->
      %{
        org_id: project.org_id,
        actor_type: "user",
        actor_user_id: actor[:user_id],
        actor_label: actor[:label],
        action: action,
        resource_type: "project",
        resource_id: project.id,
        resource_label: project.name,
        result: "ok",
        request_id: SystemsRuntime.Proc.uuid(),
        metadata: Map.put(metadata, "project_id", project.id),
        redacted_diff: diff
      }
    end)
    |> record(project)
  end

  @doc """
  The `SalixIM.Ports.InboundWhitelist` decision callback: a lead approved or
  rejected a whitelist request card of the Group. `facts` holds `decision`
  (`"approved"` or `"rejected"`), `provider`, `connect_id` and `via`.
  A Group that is no live Swarm is ignored.
  """
  @spec card_decision(String.t(), map()) :: :ok
  def card_decision(group_id, facts) when is_binary(group_id) and is_map(facts) do
    case {live_project(group_id), facts["decision"]} do
      {%Project{} = project, decision} when decision in ["approved", "rejected"] ->
        provider = text(facts["provider"])

        record(
          [
            %{
              org_id: project.org_id,
              actor_type: "system",
              actor_label: lead_label(provider),
              action:
                if(decision == "approved",
                  do: @prefix <> "request_approved",
                  else: @prefix <> "request_rejected"
                ),
              resource_type: "project",
              resource_id: project.id,
              resource_label: project.name,
              result: "ok",
              request_id: SystemsRuntime.Proc.uuid(),
              metadata: %{
                "project_id" => project.id,
                "provider" => provider,
                "connect_id" => text(facts["connect_id"]),
                "via" => text(facts["via"])
              },
              redacted_diff: %{
                "members" => %{"added" => if(decision == "approved", do: 1, else: 0)}
              }
            }
          ],
          project
        )

      _other ->
        :ok
    end
  end

  def card_decision(_group_id, _facts), do: :ok

  defp record([], _project), do: :ok

  defp record(rows, project) do
    case Observability.record_audits(rows) do
      {:ok, _audits} -> :ok
      {:error, reason} -> Logger.warning("inbound_access_audit_failed", reason: inspect(reason))
    end

    case Enum.find(rows, &(&1.action in @widening)) do
      nil ->
        :ok

      row ->
        OwnerNotifications.record(project, "inbound_access_widened", project.id, %{
          "action" => String.replace_prefix(row.action, @prefix, "")
        })
    end
  rescue
    exception ->
      Logger.warning("inbound_access_audit_failed", reason: Exception.message(exception))
      :ok
  end

  # One row per kind of change, in a stable order.
  defp changes(before, next) do
    {added, removed} = diff(keys(before["members"]), keys(next["members"]))
    {dept_added, dept_removed} = diff(departments(before), departments(next))

    [
      switch(before["restricted"], next["restricted"], "enabled", "disabled"),
      switch(
        before["deny_external"],
        next["deny_external"],
        "deny_external_enabled",
        "deny_external_disabled"
      ),
      count_change("member_added", added, "members"),
      count_change("member_removed", removed, "members"),
      department_change("department_added", dept_added),
      department_change("department_removed", dept_removed)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp switch(from, to, on, off) do
    from = from == true
    to = to == true

    cond do
      from == to -> nil
      to -> {@prefix <> on, %{}, %{"value" => %{"from" => from, "to" => to}}}
      true -> {@prefix <> off, %{}, %{"value" => %{"from" => from, "to" => to}}}
    end
  end

  defp count_change(_action, [], _field), do: nil

  defp count_change(action, items, field),
    do:
      {@prefix <> action, %{"count" => length(items)}, %{field => %{"changed" => length(items)}}}

  defp department_change(_action, []), do: nil

  defp department_change(action, rules) do
    listed =
      rules
      |> Enum.take(50)
      |> Enum.map(fn {connect_id, department_id} ->
        %{"connect_id" => connect_id, "department_id" => department_id}
      end)

    {@prefix <> action, %{"count" => length(rules), "departments" => listed},
     %{"departments" => %{"changed" => length(rules)}}}
  end

  defp diff(before, next) do
    before = MapSet.new(before)
    next = MapSet.new(next)

    {MapSet.difference(next, before) |> Enum.sort(),
     MapSet.difference(before, next) |> Enum.sort()}
  end

  defp keys(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp keys(_other), do: []

  defp departments(whitelist) do
    for %{"connect_id" => connect_id, "department_id" => department_id} <-
          List.wrap(whitelist["departments"]),
        is_binary(connect_id) and is_binary(department_id),
        do: {connect_id, department_id}
  end

  defp lead_label("lark"), do: "Lark lead (card)"
  defp lead_label(_provider), do: "Feishu lead (card)"

  defp live_project(group_id) do
    Repo.one(
      from(p in Project,
        where: p.salix_group_id == ^group_id and is_nil(p.archived_at),
        limit: 1
      )
    )
  end

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
