defmodule BridgeForTeams.OrgBillingAlerts.Transport do
  @moduledoc false

  import Ecto.Query

  alias BridgeForTeams.{Memberships, Orgs, Projects, ProjectIMConnects, Repo, TeamsMail}
  alias BridgeForTeams.DailyBrief.Sinks.{Feishu, Lark, Slack}
  alias BridgeForTeams.DailyBrief.Sources
  alias BridgeForTeams.Schema.Project
  alias BridgeForTeams.Salix.Client, as: Salix

  def send_alert("email", org_id, targets, title, body) do
    recipients =
      (Memberships.org_admin_emails(org_id) ++ Map.get(targets, "extra_emails", []))
      |> Enum.uniq_by(&String.downcase/1)

    case recipients do
      [] ->
        {:error, "no_recipients"}

      _ ->
        case TeamsMail.send_email(recipients, title, body) do
          :ok -> :ok
          {:error, _} -> {:error, "provider_rejected"}
        end
    end
  end

  def send_alert(provider, org_id, targets, title, body)
      when provider in ["slack", "feishu", "lark"] do
    with target when is_binary(target) <- targets[target_key(provider)],
         {:ok, org} <- Orgs.get_org(org_id),
         {:ok, project} <- project(org_id, targets["#{provider}_project_id"]),
         {:ok, connect_id} <- connect(provider, project, targets["#{provider}_connect_id"]) do
      source = %{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        provider: provider,
        connect_id: connect_id
      }

      request = Sources.team_post(source, target, render(provider, title, body))

      case Salix.impl().daily_brief_post(request) do
        {:ok, _posted} -> :ok
        _ -> {:error, "provider_rejected"}
      end
    else
      nil -> {:error, "missing_target"}
      {:error, _} -> {:error, "source_unavailable"}
    end
  end

  defp project(org_id, nil) do
    Repo.all(
      from(p in Project,
        where:
          p.org_id == ^org_id and is_nil(p.archived_at) and not is_nil(p.salix_group_id) and
            p.kind == "standard",
        limit: 2
      )
    )
    |> case do
      [project] -> {:ok, project}
      _ -> {:error, :source_unavailable}
    end
  end

  defp project(org_id, project_id) do
    case Projects.get_project(project_id) do
      # Billing alerts go out only through a `"standard"` Swarm's bot.
      {:ok,
       %{org_id: ^org_id, archived_at: nil, salix_group_id: group_id, kind: "standard"} =
           project}
      when is_binary(group_id) ->
        {:ok, project}

      _ ->
        {:error, :source_unavailable}
    end
  end

  # The delivery surface checks the configured connect against the Swarm and tenant again.
  defp connect(_provider, _project, connect_id) when is_binary(connect_id), do: {:ok, connect_id}

  defp connect(provider, project, nil) do
    with {:ok, connects} <-
           ProjectIMConnects.list_project_connects_read_only(project.org_id, project.id, provider),
         [%{"connect_id" => id}] <- Enum.filter(connects, &is_nil(&1["disabled_at"])) do
      {:ok, id}
    else
      _ -> {:error, :source_unavailable}
    end
  end

  defp target_key("slack"), do: "slack_channel_id"
  defp target_key(provider), do: "#{provider}_chat_id"

  defp render("slack", title, body), do: Slack.render(title, body)
  defp render("feishu", title, body), do: Feishu.render_team(title, body)
  defp render("lark", title, body), do: Lark.render_team(title, body)
end
