defmodule BridgeForTeams.TeamWorkspaceAdminSwarms do
  @moduledoc """
  Cross-Agent-Swarm usage and model control for the Organization `owner`
  (the CXO) from a Team Comma Workspace (Agent tool calls).

  Each entry point authorizes the principal live with
  `TeamWorkspaceAdminAuth.authorize_org_action/4` first: `:read_swarm_usage`
  for the reads and `:manage_swarm_models` for the writes. Both need the org
  `owner` role. An `admin` or `member` gets `:org_owner_required` (a write
  with a `denied` audit row; a read, like `:read_org`, without one) and nothing is read or changed. Nothing caches the role: an owner
  demoted to `admin` is refused on the next call.

  The authorization is not held across the Salix model write: a Salix write
  is not part of a CFT transaction, and its own audit rows must survive a
  failed write. A demotion that commits while one call runs takes effect on
  the next call.

    * `swarm_usage/4` lists every non-archived Agent Swarm of the org
      (`standard`, `cxo` and `privacy`) with its usage from the precomputed
      dashboard snapshots (`Analytics.org_swarm_usage/3`). A `privacy` row
      carries its token usage only; no row carries a conversation, Task,
      message, meeting or group chat.
    * `swarm_models/4` reads one swarm's default Task model, its Router's
      model, and the model choices the org offers now (`Models.offered/4`).
    * `set_swarm_task_model/4` and `set_swarm_agent_model/4` change the
      swarm's default Task model (`Projects.set_default_task_model/3`) or its
      Router's model (`Agents.update_agent/3`). A catalog choice must be one
      the org allows (`Models.allowed?/3`) and one an enabled account of the
      org serves (`Models.served?/2`); when what serves each model cannot be
      read in full, the write is refused (`:models_unavailable`). `clear:
      true` clears it. Each change writes the
      Project or Agent audit row and a `team_workspace.manage_swarm_models`
      row, both with the `project_id`, so the audit trail hides them from
      everyone who cannot see the swarm.

  Results are plain data, safe over `:erpc`.
  """

  import Ecto.Query

  alias BridgeForTeams.{
    Agents,
    Analytics,
    Memberships,
    Models,
    Projects,
    Repo,
    TeamWorkspaceAdminAuth
  }

  alias BridgeForTeams.Schema.Project

  @default_page_size 50
  @max_page_size 100
  @max_offset 100_000

  @doc """
  One page of the org's Agent Swarms with their usage. `params`: `limit`
  (1..100, default 50) and `offset`. Options: `:request_id`.
  """
  @spec swarm_usage(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def swarm_usage(principal, org_ref, params, opts \\ []) do
    with {:ok, ctx} <- authorize(principal, org_ref, :read_swarm_usage, "swarm_usage", opts),
         {:ok, page} <- page(params) do
      # Only an owner reaches here, and `visible_kinds/1` gives an owner every kind.
      usage = Analytics.org_swarm_usage(ctx.org.id, Memberships.visible_kinds(ctx.role), page)

      {:ok,
       %{
         "org_id" => ctx.org.id,
         "total_count" => usage.total_count,
         "limit" => page[:limit],
         "offset" => page[:offset],
         "totals" => %{
           "conversation_count" => usage.totals.conversation_count,
           "token_usage" => token_usage(usage.totals.token_usage)
         },
         "swarms" => Enum.map(usage.rows, &usage_row/1)
       }}
    end
  end

  @doc "One swarm's default Task model, Router model and the offered choices."
  @spec swarm_models(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def swarm_models(principal, org_ref, swarm_id, opts \\ []) do
    with {:ok, ctx} <- authorize(principal, org_ref, :read_swarm_usage, "swarm_models", opts),
         {:ok, project} <- fetch_swarm(ctx.org.id, swarm_id),
         {:ok, task_model} <- read(Projects.default_task_model(project)) do
      router =
        case Agents.current_router(project) do
          {:ok, agent} -> router_dto(agent)
          {:error, _reason} -> nil
        end

      offered =
        Models.offered(ctx.org, Models.catalog(), Models.servable(ctx.org), &paid_label/1)

      {:ok,
       %{
         "swarm" => swarm_dto(project),
         "default_task_model" => task_model,
         "router" => router,
         "offered_models" =>
           Enum.map(offered, &%{"choice" => &1["choice"], "label" => &1["label"]})
       }}
    end
  end

  @doc """
  Set or clear a swarm's default Task model. `params`: `swarm_id` and either
  `model` (a catalog choice) or `clear: true`. Options: `:request_id`.
  """
  @spec set_swarm_task_model(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def set_swarm_task_model(principal, org_ref, params, opts \\ []) do
    with {:ok, ctx} <- authorize(principal, org_ref, :manage_swarm_models, "task_model", opts),
         {:ok, project} <- fetch_swarm(ctx.org.id, params["swarm_id"]),
         {:ok, choice} <- check_choice(ctx.org, params) do
      audit_opts = TeamWorkspaceAdminAuth.audit_opts(ctx)

      result =
        case choice do
          nil -> Projects.clear_default_task_model(project, audit_opts)
          choice -> Projects.set_default_task_model(project, choice, audit_opts)
        end

      with {:ok, stored} <- write_result(result) do
        record(ctx, project, "task_model", stored)
        {:ok, %{"swarm" => swarm_dto(project), "default_task_model" => stored}}
      end
    end
  end

  @doc """
  Set or clear (the platform Router model) the model of a swarm's Router.
  `params` as `set_swarm_task_model/4`. Options: `:request_id`.
  """
  @spec set_swarm_agent_model(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def set_swarm_agent_model(principal, org_ref, params, opts \\ []) do
    with {:ok, ctx} <- authorize(principal, org_ref, :manage_swarm_models, "agent_model", opts),
         {:ok, project} <- fetch_swarm(ctx.org.id, params["swarm_id"]),
         {:ok, choice} <- check_choice(ctx.org, params),
         {:ok, router} <- router(project) do
      audit_opts = TeamWorkspaceAdminAuth.audit_opts(ctx)

      with {:ok, updated} <-
             write_result(Agents.update_agent(router, %{"model" => choice}, audit_opts)) do
        record(ctx, project, "agent_model", updated.salix["model"])
        {:ok, %{"swarm" => swarm_dto(project), "router" => router_dto(updated)}}
      end
    end
  end

  # ---- authorization and lookup ----

  defp authorize(principal, org_ref, capability, operation, opts) do
    case TeamWorkspaceAdminAuth.authorize_org_action(
           principal,
           org_ref,
           capability,
           Keyword.put(opts, :operation, operation)
         ) do
      {:error, :insufficient_role} -> {:error, :org_owner_required}
      other -> other
    end
  end

  # Any non-archived swarm of the caller's org, of any kind: the owner sees
  # them all (`Memberships.visible_kinds/1`).
  defp fetch_swarm(org_id, swarm_id) when is_binary(swarm_id) do
    with {:ok, id} <- Ecto.UUID.cast(swarm_id),
         %Project{} = project <-
           Repo.one(
             from(p in Project,
               where: p.id == ^id and p.org_id == ^org_id and is_nil(p.archived_at)
             )
           ) do
      {:ok, project}
    else
      _ -> {:error, :swarm_not_found}
    end
  end

  defp fetch_swarm(_org_id, _swarm_id), do: {:error, :swarm_not_found}

  defp router(project) do
    case Agents.current_router(project) do
      {:ok, agent} -> {:ok, agent}
      {:error, reason} when reason in [:unavailable, :timeout] -> {:error, :swarm_unavailable}
      {:error, _reason} -> {:error, :router_not_found}
    end
  end

  # ---- model choice ----

  # Exactly one of `model` (a catalog choice) and `clear: true`.
  defp check_choice(org, params) do
    case {Map.get(params, "model"), Map.get(params, "clear")} do
      {nil, true} ->
        {:ok, nil}

      {%{"kind" => "catalog"} = choice, clear} when clear in [nil, false] ->
        check_catalog_choice(org, Models.normalize(choice))

      _other ->
        {:error, :invalid_model}
    end
  end

  # Fails closed when the catalog or what serves each model cannot be read in
  # full (`Models.servable/1` errors, a truncated list included): an unwatched
  # tool call must not move a swarm to a model no account serves.
  defp check_catalog_choice(org, choice) do
    with {:ok, _} = catalog <- Models.catalog(),
         {:ok, _} = served <- Models.servable(org) do
      cond do
        not Models.allowed?(org, choice, catalog) -> {:error, :model_not_allowed}
        not Models.served?(choice, served) -> {:error, :model_not_served}
        true -> {:ok, choice}
      end
    else
      {:error, _reason} -> {:error, :models_unavailable}
    end
  end

  # ---- results ----

  defp read({:ok, value}), do: {:ok, value}
  defp read({:error, :not_provisioned}), do: {:error, :swarm_not_provisioned}
  defp read({:error, _reason}), do: {:error, :swarm_unavailable}

  defp write_result({:ok, value}), do: {:ok, value}
  defp write_result({:error, :model_not_allowed}), do: {:error, :model_not_allowed}
  defp write_result({:error, :invalid_model_configuration}), do: {:error, :invalid_model}
  defp write_result({:error, :not_provisioned}), do: {:error, :swarm_not_provisioned}
  defp write_result({:error, :mutation_outcome_unknown}), do: {:error, :model_outcome_unknown}

  defp write_result({:error, reason}) when reason in [:unavailable, :timeout, :unsupported],
    do: {:error, :swarm_unavailable}

  defp write_result({:error, _reason}), do: {:error, :update_failed}

  defp record(ctx, project, operation, stored) do
    _ =
      TeamWorkspaceAdminAuth.record_audit(ctx, %{
        action: "team_workspace.manage_swarm_models",
        resource_type: "project",
        resource_id: project.id,
        resource_label: project.name,
        metadata: %{
          "project_id" => project.id,
          "operation" => operation,
          "model" => stored && Models.key(stored)
        }
      })

    :ok
  end

  # ---- DTOs ----

  defp swarm_dto(%Project{} = project),
    do: %{"swarm_id" => project.id, "name" => project.name, "kind" => project.kind}

  defp router_dto(agent),
    do: %{
      "agent_id" => agent.id,
      "name" => agent.salix["name"],
      "model" => agent.salix["model"]
    }

  defp usage_row(row) do
    %{
      "swarm_id" => row.project_id,
      "name" => row.name,
      "kind" => row.kind,
      "token_usage" => token_usage(row.token_usage),
      "snapshot_status" => Atom.to_string(row.snapshot_status),
      "refreshed_at" => row.refreshed_at && DateTime.to_iso8601(row.refreshed_at)
    }
    |> then(fn dto ->
      if Map.has_key?(row, :conversation_count),
        do: Map.put(dto, "conversation_count", row.conversation_count),
        else: dto
    end)
  end

  defp token_usage(usage),
    do: %{
      "input" => usage.input,
      "output" => usage.output,
      "cache_read" => usage.cache_read,
      "cache_write" => usage.cache_write,
      "total" => usage.total
    }

  defp paid_label(option), do: "#{option["label"]} (pay-per-use)"

  defp page(params) when is_map(params) do
    limit = Map.get(params, "limit", @default_page_size)
    offset = Map.get(params, "offset", 0)

    if is_integer(limit) and limit in 1..@max_page_size and is_integer(offset) and
         offset in 0..@max_offset,
       do: {:ok, [limit: limit, offset: offset]},
       else: {:error, :invalid_page}
  end

  defp page(_params), do: {:error, :invalid_page}
end
