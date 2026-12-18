defmodule BridgeForTeams.TestSupport.OperatorFixture do
  @moduledoc """
  An existing AI colleague, as an earlier release left it: a Swarm with an
  Operator profile and its lead's `admin` grant. No release makes one now.
  """

  alias BridgeForTeams.{Memberships, Projects, Repo}
  alias BridgeForTeams.Schema.Project

  @charter "Answer customer tickets in the support channel. Never promise refunds."

  def existing!(org, actor, params \\ %{}) do
    params = Map.new(params, fn {key, value} -> {to_string(key), value} end)
    n = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, project} =
      Projects.create_project(
        org.id,
        %{"name" => params["name"] || "客服小助手", "slug" => "operator-#{n}"},
        creator_user_id: actor.id
      )

    lead_id = Map.get(params, "lead_user_id", actor.id)

    if lead_id != actor.id,
      do: {:ok, _} = Memberships.put_project_member(project.id, lead_id, "admin")

    project
    |> Ecto.Changeset.change()
    |> Project.put_operator(%{
      "operator_role_template" => params["role_template"] || "customer_support",
      "operator_charter" => params["charter"] || @charter,
      "operator_lead_user_id" => lead_id,
      "operator_mentor_user_id" => params["mentor_user_id"]
    })
    |> Repo.update!()
  end
end
