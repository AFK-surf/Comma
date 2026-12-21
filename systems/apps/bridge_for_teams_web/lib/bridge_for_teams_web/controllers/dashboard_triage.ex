defmodule BridgeForTeamsWeb.DashboardTriage do
  @moduledoc """
  Knowledge endpoint for `DashboardAPIController` (`/orgs/:org/triage/knowledge`).
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.{ProjectKnowledge, SlackHistoryOnboarding, Triage}
  alias BridgeForTeams.SourcedContext.Grounding

  @doc "The selected Agent's project knowledge, Triage context and imported Slack knowledge."
  def knowledge(org, user, params) do
    with {:ok, agent, _roster} <- agent(org, params) do
      [knowledge, imported] =
        [
          fn -> ProjectKnowledge.list_for_agent(agent.agent_id) end,
          fn -> Grounding.list_active_context_for_agent(agent.agent_id, user.id) end
        ]
        |> Enum.map(&SystemsRuntime.Task.async(fn -> safely(&1) end))
        |> SystemsRuntime.Task.await_many(:infinity)

      {:ok,
       knowledge
       |> public_knowledge()
       |> Map.put("imported", %{
         "status" =>
           case imported do
             {:ok, _} -> "ok"
             :none -> "off"
             _ -> "unavailable"
           end,
         "grounding" => SlackHistoryOnboarding.readiness().grounding?,
         "items" =>
           case imported do
             {:ok, %{items: items}} -> Enum.map(items, &public_imported/1)
             _ -> []
           end
       })}
    end
  end

  defp public_knowledge({:ok, result}) do
    %{
      "status" => "ok",
      "assertions" =>
        for assertion <- result.assertions do
          %{
            "id" => assertion.id,
            "kind" => Atom.to_string(assertion.kind),
            "content" => assertion.content,
            "observed_at" => assertion.observed_at,
            "source" => assertion.source,
            "subjects" =>
              for(
                subject <- assertion.subjects,
                do: Map.take(subject, [:kind, :id, :name]) |> stringify()
              ),
            "uses" =>
              for use <- assertion.uses do
                %{
                  "id" =>
                    Enum.join(
                      [use["session_id"], use["retrieval_id"], use["assistant_message_id"]],
                      ":"
                    ),
                  "session_id" => use["session_id"],
                  "used_at" => use["used_at"],
                  "excerpt" => use["assistant_excerpt"]
                }
              end
          }
        end,
      "members" =>
        for(
          member <- result.members,
          do: %{
            "id" => member.id,
            "name" => member.name,
            "role" => member.role,
            "source_ref" => member.source.ref
          }
        ),
      "retained" =>
        for(
          item <- result.retained_context,
          do:
            item
            |> Map.take([
              :id,
              :kind,
              :source_kind,
              :name,
              :content,
              :confidence,
              :source_count,
              :next_check_at_ms,
              :updated_at_ms
            ])
            |> stringify()
        ),
      "usage" => if(result.usage_status == :available, do: "available", else: "unavailable"),
      "usage_complete" => result.usage_complete,
      "retained_status" =>
        if(result.retained_context_status == :available, do: "available", else: "unavailable"),
      "incomplete" =>
        not result.assertions_complete or not result.entities_complete or
          not result.members_complete or
          (result.retained_context_status == :available and not result.retained_context_complete)
    }
  end

  defp public_knowledge(_error), do: %{"status" => "unavailable"}

  defp public_imported(item) do
    %{
      "id" => item.id,
      "kind" => atom_text(item.kind),
      "name" => Map.get(item, :name) || Map.get(item, :content),
      "aliases" => Map.get(item, :aliases, []),
      "source_refs" =>
        for(%{type: "sourced_context_object", ref: ref} <- item.source_refs, do: ref)
    }
  end

  defp agent(_org, %{"_resolved_agent" => %{agent_id: _, project_id: _, group_id: _} = agent}) do
    {:ok, agent, {:ok, [agent]}}
  end

  defp agent(org, params) do
    case safely(fn -> Triage.router_agents(org) end) do
      {:ok, agents} ->
        case Enum.find(agents, &(&1.agent_id == params["agent"])) do
          nil ->
            {:error, 404, "agent_not_found", gettext("That Agent is no longer available."), %{}}

          agent ->
            {:ok, agent, {:ok, agents}}
        end

      _error ->
        {:error, 503, "runtime_unavailable",
         gettext("%{label} is unavailable", label: gettext("Agents")), %{}}
    end
  end

  defp safely(read) do
    read.()
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp stringify(map),
    do: Map.new(map, fn {key, value} -> {Atom.to_string(key), atom_text(value)} end)

  defp atom_text(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp atom_text(value), do: value
end
