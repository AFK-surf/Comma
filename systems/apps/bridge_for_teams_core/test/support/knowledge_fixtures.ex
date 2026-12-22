defmodule BridgeForTeams.TestSupport.KnowledgeFixtures do
  @moduledoc false
  alias BridgeForTeams.Repo

  alias BridgeForTeams.Schema.{
    ProjectKnowledgeAlias,
    ProjectKnowledgeAssertion,
    ProjectKnowledgeAssertionSubject
  }

  def register_alias(project_id, entity, name, source) do
    attrs = %{
      project_id: project_id,
      entity_kind: to_string(elem(entity, 0)),
      alias: name,
      normalized_alias: String.downcase(name),
      source_type: to_string(source.type),
      source_ref: source.ref
    }

    %ProjectKnowledgeAlias{}
    |> ProjectKnowledgeAlias.changeset(put_entity(attrs, entity))
    |> Repo.insert()
  end

  def append_assertion(project_id, kind, content, subjects, source) do
    assertion =
      %ProjectKnowledgeAssertion{}
      |> ProjectKnowledgeAssertion.changeset(%{
        project_id: project_id,
        kind: to_string(kind),
        content: content,
        source_type: to_string(source.type),
        source_ref: source.ref,
        observed_at: source[:observed_at] || SystemsClock.utc_now()
      })
      |> Repo.insert!()

    for entity <- subjects do
      %ProjectKnowledgeAssertionSubject{}
      |> ProjectKnowledgeAssertionSubject.changeset(
        put_entity(%{assertion_id: assertion.id}, entity)
      )
      |> Repo.insert!()
    end

    {:ok, assertion}
  end

  defp put_entity(attrs, {:person, id}), do: Map.put(attrs, :user_id, id)
  defp put_entity(attrs, {:project, id}), do: Map.put(attrs, :target_project_id, id)
end
