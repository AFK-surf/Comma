defmodule CommaWeb.RecommendationEvidenceIntegrationTest do
  use Comma.DataCase, async: false

  alias Comma.Data.{RecommendationRun, Workspace, WorkspaceMembership}
  alias Comma.{Recommendations, Repo}
  alias CommaWeb.RecommendationSourceCollector
  alias SalixStore.Ids

  defmodule RuntimeStub do
    def member_subjects_valid?(_profile, _subjects), do: true
  end

  setup do
    previous_runtime = SystemsRuntime.get_env(:comma_core, :recommendation_runtime_mod)
    SystemsRuntime.put_env(:comma_core, :recommendation_runtime_mod, RuntimeStub)

    on_exit(fn ->
      if previous_runtime,
        do: SystemsRuntime.put_env(:comma_core, :recommendation_runtime_mod, previous_runtime),
        else: SystemsRuntime.delete_env(:comma_core, :recommendation_runtime_mod)
    end)

    :ok
  end

  test "a renderer-visible URL beyond index 256 remains publishable" do
    urls = for index <- 0..279, do: "https://linear.app/cm/CM-#{pad(index)}"
    target_url = List.last(urls)

    provider_data = %{
      "issues" => %{
        "nodes" => Enum.map(urls, &%{"url" => &1})
      },
      "zzPadding" => String.duplicate("x", 30_000)
    }

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "recommendation-evidence-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_active_workspace!(user)
    assert {:ok, _envelope} = Recommendations.get(user, %{}, workspace["id"], "Etc/UTC")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    discovered = %{
      "appId" => "linear",
      "appName" => "Linear",
      "connectionId" => "ca-linear",
      "kind" => "managed_oauth",
      "label" => "Linear",
      "toolkit" => "linear"
    }

    assert {:ok, profile} =
             Recommendations.reconcile_discovered_sources(profile.id, [discovered])

    [source] = profile.sources
    assert source["enabled"] == true

    assert {:ok, fact, _warnings} =
             RecommendationSourceCollector.member_fact(
               source,
               provider_data,
               %{"provider_user_id" => "viewer"},
               SystemsClock.utc_now()
             )

    assert fact["data"]["_comma"]["truncated"] == true
    assert fact["data"]["_comma"]["originalBytes"] > 20_000
    assert Jason.encode!(fact["data"]) =~ target_url
    assert byte_size(Jason.encode!(fact["data"])) <= 20_000

    assert {:ok, %{run: run}} =
             Recommendations.request_refresh(user, %{}, workspace["id"], "manual")

    assert {:ok, recorded} = Recommendations.record_source_evidence(run["id"], [fact])
    assert target_url in recorded.source_evidence[source["connectionId"]]
    assert recorded.source_evidence_recorded == true

    assert {:ok, {:published, _envelope}} =
             Recommendations.publish(run["id"], snapshot(run, source, target_url))

    settled = Repo.get!(RecommendationRun, run["id"])
    assert settled.status == "published"
    assert settled.source_evidence == %{}
    assert settled.source_evidence_recorded == false
  end

  defp snapshot(run, source, target_url) do
    %{
      "cards" => [
        %{
          "fallbackText" => "Review #{target_url}",
          "id" => "linear",
          "items" => [
            %{
              "action" => %{
                "label" => "Review issue",
                "prompt" => "Review the Linear issue",
                "requiresConfirmation" => false,
                "type" => "open_task_form"
              },
              "id" => "linear-279",
              "parts" => [
                %{
                  "kind" => "inline-link",
                  "link" => %{
                    "href" => target_url,
                    "label" => "COMMA-279",
                    "sourceId" => source["connectionId"]
                  }
                }
              ]
            }
          ],
          "sourceIds" => [source["connectionId"]],
          "template" => "text-list@1",
          "title" => "Linear"
        }
      ],
      "generatedAt" => SystemsClock.system_time(:millisecond),
      "generation" => run["generation"],
      "protocolVersion" => 1,
      "sourceRevision" => run["sourceRevision"],
      "summary" => [
        %{"kind" => "markdown", "text" => "Review "},
        %{
          "kind" => "inline-link",
          "link" => %{
            "href" => target_url,
            "label" => "COMMA-279",
            "sourceId" => source["connectionId"]
          }
        }
      ],
      "templateCatalogVersion" => 1,
      "warnings" => []
    }
  end

  defp create_active_workspace!(user) do
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    workspace =
      %Workspace{}
      |> Workspace.changeset(%{
        id: "wsp-recommendation-evidence-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        group_generation: "generation-1",
        salix_router_agent_id: Ids.new_agent_id(group_id),
        salix_worker_agent_id: Ids.new_agent_id(group_id),
        billing_owner_id: "billing-#{user["id"]}",
        name: "Recommendation evidence",
        status: "active"
      })
      |> Repo.insert!()

    %WorkspaceMembership{}
    |> WorkspaceMembership.changeset(%{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })
    |> Repo.insert!()

    assert {:ok, public_workspace} = Comma.Workspaces.get(workspace.id)
    public_workspace
  end

  defp pad(index), do: index |> Integer.to_string() |> String.pad_leading(3, "0")
end
