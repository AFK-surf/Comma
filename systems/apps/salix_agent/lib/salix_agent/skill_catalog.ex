defmodule SalixAgent.SkillCatalog do
  @moduledoc """
  Control-plane skill catalog API — the dashboard's view of the skills an
  agent's sessions see (`SalixAgent.SkillProjection.materialize/1`) plus every
  group-owned skill, and group-level create, update and delete performed on
  behalf of that agent.

  Creates use the managed agent as creator. Human updates and deletes use an
  explicit control-plane event after the caller has authenticated and authorized the
  user: any editable group-owned skill can be removed without impersonating
  its creating agent. Agent-facing `skill.delete` remains creator-owned.
  """

  alias SalixAgent.{AgentRuntimeConfig, Control, PluginStore, SkillProjection, SkillStore}

  @cxo_dreaming "cxo_dreaming"

  @doc """
  Every projected skill plus the group's persisted editable skills,
  dashboard-shaped:
  `{:ok, %{"skills" => [..], "revision" => ..}}`. Each entry carries the
  projection record's identity plus `"location"` (the runtime `SKILL.md`
  path the agent's prompt lists), a `"source"` family, the sorted `"files"`
  paths inside the skill, the `SKILL.md` `"content"`, a control-plane `"deletable"` verdict, and a stable
  `"delete_reason"` for protected entries.
  """
  def list(agent_id, tenant_id) do
    with {:ok, _agent} <- Control.get(agent_id, tenant_id),
         {:ok, ctx} <- catalog_context(agent_id),
         {:ok, projection} <- SkillProjection.materialize(ctx),
         {:ok, group_skills} <- group_skills(ctx) do
      {:ok,
       %{
         "revision" => projection.revision,
         "miniskill_status" => miniskill_status(projection.skills),
         "skills" =>
           group_skills
           |> merge_projected_skills(projection.skills)
           |> Enum.map(&skill_json(&1, agent_id))
       }}
    end
  end

  @doc """
  The Group's own editable skills, newest change first, without their files:
  `{:ok, %{"total" => n, "items" => [..]}}` with at most `limit` items, each
  its `"skill_id"`, `"name"`, `"description"` and `"updated_at"`. One read of
  the Group catalog: no skill body is read.
  """
  def group_summaries(agent_id, tenant_id, limit) when is_integer(limit) and limit > 0 do
    with {:ok, _agent} <- Control.get(agent_id, tenant_id),
         {:ok, ctx} <- AgentRuntimeConfig.complete_context(%{agent_id: agent_id}),
         {:ok, skills} <- group_skills(ctx) do
      editable =
        skills
        |> Enum.filter(&(&1["editable"] == true))
        |> Enum.sort_by(&{-(&1["updated_at"] || 0), &1["skill_id"]})

      {:ok,
       %{
         "total" => length(editable),
         "items" =>
           editable
           |> Enum.take(limit)
           |> Enum.map(fn skill ->
             %{
               "skill_id" => skill["skill_id"],
               "name" => skill["name"],
               "description" => skill["description"] || "",
               "updated_at" => skill["updated_at"]
             }
           end)
       }}
    end
  end

  @doc """
  One file of a catalog skill by its path inside the skill (`"SKILL.md"`,
  `"references/x.md"`). Only paths the skill lists under `"files"` resolve;
  bodies over `max_bytes` return `{:error, :too_large}`.
  """
  def read_file(agent_id, tenant_id, skill_id, rel_path, max_bytes)
      when is_binary(skill_id) and is_binary(rel_path) and is_integer(max_bytes) do
    with {:ok, _agent} <- Control.get(agent_id, tenant_id),
         {:ok, ctx} <- catalog_context(agent_id),
         {:ok, projection} <- SkillProjection.materialize(ctx),
         {:ok, group_skills} <- group_skills(ctx),
         %{} = skill <-
           group_skills
           |> merge_projected_skills(projection.skills)
           |> Enum.find(&(&1["skill_id"] == skill_id)),
         %{} = entry <- get_in(skill, ["files", rel_path]),
         {:ok, body} <- SkillStore.read_entry(agent_id, entry) do
      if byte_size(body) > max_bytes, do: {:error, :too_large}, else: {:ok, body}
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Create a group-level editable skill owned by the agent. `attrs` needs
  `"skill_id"` and `"name"`; `"description"` and `"content"` (a full
  `SKILL.md` body) are optional. Returns `{:error, :duplicate}` when the id or
  name already exists in the group catalog or resolves in the agent's projection.
  """
  def create(agent_id, tenant_id, attrs) when is_map(attrs) do
    with {:ok, _agent} <- Control.get(agent_id, tenant_id),
         {:ok, ctx} <- catalog_context(agent_id),
         :ok <- ensure_new(ctx, attrs),
         :ok <- authorize(agent_id, "skill_create"),
         {:ok, event} <- SkillStore.prepare_group_create(ctx, attrs),
         {:ok, _result} <- commit("create", event["skill"]["skill_id"], [event]) do
      {:ok, skill_json(Map.put(event["skill"], "layer", "group"), agent_id)}
    end
  end

  @doc """
  Delete an editable group-level skill for an authenticated human control-plane
  actor. Human RBAC is enforced by the calling control plane; the store
  re-validates the explicit actor and group-owned editable boundary at commit.
  """
  def delete(agent_id, tenant_id, skill_id, actor) when is_map(actor) do
    with {:ok, _agent} <- Control.get(agent_id, tenant_id),
         {:ok, ctx} <- AgentRuntimeConfig.complete_context(%{agent_id: agent_id}),
         {:ok, skill} <- get_group_skill(ctx, skill_id),
         :ok <- deletable(skill),
         :ok <- authorize(agent_id, "skill_delete"),
         {:ok, event} <- SkillStore.prepare_group_control_plane_delete(ctx, skill_id, actor),
         {:ok, _result} <- commit("delete", skill_id, [event]) do
      {:ok,
       %{
         "skill_id" => skill["skill_id"],
         "deleted" => true,
         "created_by_agent_id" => skill["created_by_agent_id"]
       }}
    end
  end

  @doc """
  Replace an editable group-level skill's `SKILL.md` for an authenticated
  human control-plane actor, as `delete/4` removes one: the calling control
  plane enforces human RBAC, and the store checks the explicit actor and the
  group-owned editable boundary again at commit. A new name that any skill
  the agent's sessions see already has (built-in, global, tenant or plugin
  included) is `{:error, :duplicate}`: a Group skill of that name would hide
  it. `base_hash` is the SHA-256 of the `SKILL.md` the person edited
  (`"revision"` of `get/3`); one that changed since is
  `{:error, :skill_changed}`. Returns the updated entry.
  """
  def update(agent_id, tenant_id, skill_id, content, actor, base_hash)
      when is_binary(content) and is_map(actor) do
    with {:ok, _agent} <- Control.get(agent_id, tenant_id),
         {:ok, ctx} <- catalog_context(agent_id),
         {:ok, skill} <- get_group_skill(ctx, skill_id),
         :ok <- deletable(skill),
         :ok <- free_name(ctx, skill, content),
         :ok <- authorize(agent_id, "skill_control_plane_file_write"),
         {:ok, event} <-
           SkillStore.prepare_group_control_plane_skill_md_write(
             ctx,
             skill,
             content,
             actor,
             base_hash
           ),
         {:ok, _result} <- commit("update", skill_id, [event]),
         {:ok, updated} <- get_group_skill(ctx, skill_id) do
      {:ok, skill_json(updated, agent_id)}
    end
  end

  @doc """
  Publish a CXO-approved Skill into one Agent Swarm's Group
  (`SalixAgent.SkillStore.prepare_control_plane_publish/2`, source
  `"cxo_dreaming"`). The caller (CFT) has authorized the decision and the
  target. `attrs` carries `"proposal_id"`, `"skill_id"`, `"name"`,
  `"description"` and `"body"` (Markdown without frontmatter: the
  frontmatter is built here from the name and description only). The
  Tenant is the one `group_id` names (`SalixStore.Ids`); a `"tenant_id"` in
  `attrs` must be that Tenant, or nothing is written.

  `{:ok, "distributed"}` when the Group holds the skill now (also when it
  already did for this proposal), `{:ok, "skipped_conflict"}` when the Group
  has a skill with this id or name that this proposal did not publish, or
  when a shared layer the Group's sessions see (built-in, global, or the
  Tenant's `"tenant_id"`, plugin skills included) has one: a Group skill
  would hide it, and the Group could not remove it. That skill is left as it
  is. The session projection cache is dropped on commit.
  """
  @spec publish_cxo_dreaming(String.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def publish_cxo_dreaming(group_id, attrs) when is_binary(group_id) and is_map(attrs) do
    proposal_id = to_string(attrs["proposal_id"] || "")

    content =
      dreaming_skill_md(
        to_string(attrs["name"] || ""),
        to_string(attrs["description"] || ""),
        to_string(attrs["body"] || "")
      )

    with {:ok, tenant_id} <- group_tenant(group_id, attrs["tenant_id"]),
         {:ok, false} <- shared_skill?(tenant_id, attrs["skill_id"], attrs["name"]),
         {:ok, event} <-
           SkillStore.prepare_control_plane_publish(group_id, %{
             "source" => @cxo_dreaming,
             "proposal_id" => proposal_id,
             "skill_id" => attrs["skill_id"],
             "name" => attrs["name"],
             "description" => attrs["description"],
             "content" => content
           }) do
      case SkillStore.commit_operation(
             "cxo-dreaming-publish:" <> proposal_id <> ":" <> event["skill"]["skill_id"],
             "distributed",
             [event]
           ) do
        {:ok, result} -> {:ok, result}
        {:error, :skill_conflict} -> {:ok, "skipped_conflict"}
        {:error, _reason} = error -> error
      end
    else
      {:ok, true} -> {:ok, "skipped_conflict"}
      {:error, _reason} = error -> error
    end
  end

  # The Tenant comes from the Group id, not from the caller: a caller's
  # `tenant_id` is only checked against it.
  defp group_tenant(group_id, given) do
    if SalixStore.Ids.valid_group_id?(group_id) do
      tenant_id = SalixStore.Ids.tenant_id_from_group!(group_id)

      cond do
        given in [nil, ""] -> {:ok, tenant_id}
        given == tenant_id -> {:ok, tenant_id}
        true -> {:error, "tenant_id does not match the group"}
      end
    else
      {:error, "group_id is invalid"}
    end
  end

  # A skill of the same id or name in a layer below the Group (built-ins,
  # global, the Tenant), whether or not a plugin shows it now.
  defp shared_skill?(tenant_id, skill_id, name) do
    skill_id = to_string(skill_id || "")
    name = SkillStore.normalize_name(name)

    with {:ok, builtin} <- SalixAgent.BuiltinSkills.snapshot(),
         {:ok, global} <- SkillStore.read_scope(:global),
         {:ok, tenant} <- SkillStore.read_scope(:tenant, tenant_id) do
      {:ok,
       Enum.any?([builtin, global, tenant], fn state ->
         Enum.any?(state.skills, fn {id, skill} ->
           id == skill_id or SkillStore.normalize_name(skill["name"]) == name
         end)
       end)}
    end
  end

  @doc """
  Remove the skill that `publish_cxo_dreaming/2` published for
  `proposal_id` from one Group. A skill with the same id that this proposal
  did not publish is left as it is. `{:ok, "revoked"}` also when nothing
  was there. The session projection cache is dropped on commit.
  """
  @spec retract_cxo_dreaming(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def retract_cxo_dreaming(group_id, skill_id, proposal_id)
      when is_binary(group_id) and is_binary(skill_id) and is_binary(proposal_id) do
    with {:ok, event} <-
           SkillStore.prepare_control_plane_retract(
             group_id,
             skill_id,
             @cxo_dreaming,
             proposal_id
           ),
         {:ok, _result} <-
           SkillStore.commit_operation(
             "cxo-dreaming-retract:" <> proposal_id <> ":" <> event["skill_id"],
             "revoked",
             [event]
           ) do
      {:ok, "revoked"}
    end
  end

  # Only `name` and `description` reach the frontmatter, each on one line:
  # a proposal cannot set activation, roles or any other field.
  defp dreaming_skill_md(name, description, body) do
    [
      "---",
      "name: " <> one_line(name),
      "description: " <> one_line(description),
      "---",
      "",
      String.trim(body),
      ""
    ]
    |> Enum.join("\n")
  end

  defp one_line(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  @doc false
  def miniskill_status(skills) do
    candidates = Enum.filter(skills, &(&1["activation"] == "per-message"))

    case candidates do
      [] ->
        "empty"

      _ ->
        recent =
          List.duplicate(%{"role" => "user", "content" => String.duplicate("y", 8192)}, 6)

        worst_case = %{
          "content" => String.duplicate("x", 8192),
          "recent_messages" => recent
        }

        case SalixAgent.MiniskillSelector.request(worst_case, candidates) do
          {:ok, _, _} -> "ready"
          {:error, _} -> "catalog_over_budget"
        end
    end
  end

  # ---- helpers ----

  defp ensure_new(ctx, attrs) do
    with {:ok, persisted_group_skills} <- group_skills(ctx) do
      if duplicate?(persisted_group_skills, attrs) or
           SkillProjection.duplicate?(ctx, attrs["skill_id"] || "", attrs["name"] || "") do
        {:error, :duplicate}
      else
        :ok
      end
    end
  end

  # A renamed skill takes a name no projected skill has.
  defp free_name(ctx, skill, content) do
    name = SalixAgent.SkillFrontmatter.parse(content)["name"] || skill["name"]

    if SkillStore.normalize_name(name) == SkillStore.normalize_name(skill["name"]) or
         not SkillProjection.duplicate?(ctx, "", name),
       do: :ok,
       else: {:error, :duplicate}
  end

  defp catalog_context(agent_id) do
    with {:ok, runtime_config} <- AgentRuntimeConfig.resolve(agent_id),
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- runtime_config[:tenant_id],
         group_id when is_binary(group_id) and group_id != "" <- runtime_config[:group_id],
         {:ok, projection} <-
           PluginStore.runtime_projection(%{
             "tenant_id" => tenant_id,
             "group_id" => group_id
           }) do
      {policies, _scope} =
        SalixAgent.PolicyDecoder.resolve_agent_policies(%{
          agent_id: agent_id,
          tenant_id: tenant_id,
          group_id: group_id,
          purpose: runtime_config[:purpose]
        })

      {:ok,
       Map.merge(policies, %{
         agent_id: agent_id,
         tenant_id: tenant_id,
         group_id: group_id,
         plugin_projection: projection
       })}
    else
      {:error, _} = err -> err
      _ -> {:error, :missing_agent_runtime_context}
    end
  end

  # Plugin enablement controls runtime visibility, not ownership. Persisted
  # group skills remain manageable even while no enabled plugin references them.
  defp group_skills(ctx) do
    with {:ok, state} <- SkillStore.read_scope(:group, ctx.group_id) do
      {:ok,
       state.skills
       |> Map.values()
       |> Enum.map(
         &(&1
           |> Map.put("scope", state.scope)
           |> Map.put("layer", "group"))
       )}
    end
  end

  defp get_group_skill(ctx, skill_id) do
    with {:ok, skills} <- group_skills(ctx) do
      case Enum.find(skills, &(&1["skill_id"] == skill_id)) do
        nil -> {:error, :not_found}
        skill -> {:ok, skill}
      end
    end
  end

  defp merge_projected_skills(group_skills, projected_skills) do
    (group_skills ++ projected_skills)
    |> Enum.reduce({[], MapSet.new(), MapSet.new()}, fn skill, {skills, ids, names} ->
      id = skill["skill_id"]
      name = SkillStore.normalize_name(skill["name"])

      if MapSet.member?(ids, id) or MapSet.member?(names, name) do
        {skills, ids, names}
      else
        {[skill | skills], MapSet.put(ids, id), MapSet.put(names, name)}
      end
    end)
    |> elem(0)
    |> Enum.sort_by(&{layer_order(&1["layer"]), &1["skill_id"] || ""})
  end

  defp duplicate?(skills, attrs) do
    skill_id = attrs["skill_id"] || ""
    name = SkillStore.normalize_name(attrs["name"] || "")

    Enum.any?(skills, fn skill ->
      skill["skill_id"] == skill_id or SkillStore.normalize_name(skill["name"]) == name
    end)
  end

  defp layer_order("global"), do: 0
  defp layer_order("tenant"), do: 1
  defp layer_order("group"), do: 2
  defp layer_order("agent"), do: 3
  defp layer_order(_layer), do: 4

  defp deletable(skill) do
    if is_nil(delete_reason(skill)), do: :ok, else: {:error, :read_only}
  end

  defp delete_reason(skill) do
    cond do
      skill["editable"] != true -> "read_only"
      skill["layer"] != "group" -> "managed_at_source"
      true -> nil
    end
  end

  defp authorize(agent_id, event_type) do
    SalixAgent.StorageAuthorization.authorize_write(%{
      agent_id: agent_id,
      events: [%{"type" => event_type}],
      billing_context: %{},
      entrypoint: "storage_write",
      actor_type: "control_plane"
    })
  end

  defp commit(verb, skill_id, events) do
    SkillStore.commit_operation(
      "skill-catalog-" <> verb <> ":" <> to_string(skill_id) <> ":" <> random_id(),
      %{"skill_id" => skill_id},
      events
    )
  end

  defp skill_json(skill, agent_id) do
    %{
      "skill_id" => skill["skill_id"],
      "name" => skill["name"],
      "description" => skill["description"] || "",
      "activation" => skill["activation"] || "regular",
      "location" => SkillProjection.skill_path(skill["skill_id"], "SKILL.md"),
      "source" => source(skill),
      "layer" => skill["layer"],
      "editable" => skill["editable"] == true,
      "deletable" => deletable(skill) == :ok,
      "delete_reason" => delete_reason(skill),
      "updated_at" => skill["updated_at"],
      "files" => skill |> Map.get("files", %{}) |> Map.keys() |> Enum.sort(),
      "content" => content(skill, agent_id)
    }
  end

  # The dashboard's family taxonomy: read-only skills render as "system";
  # editable ones keep their catalog origin ("custom" for agent/dashboard
  # creations, "imported" for imports and migrated workspace skills).
  defp source(skill) do
    cond do
      skill["editable"] != true -> "system"
      skill["origin"] in ["imported", "legacy_workspace"] -> "imported"
      true -> "custom"
    end
  end

  # `""` for a skill without a `SKILL.md`; nil when its body cannot be read
  # now, never an empty body in its place.
  defp content(skill, agent_id) do
    case get_in(skill, ["files", "SKILL.md"]) do
      %{} = entry ->
        case SkillStore.read_entry(agent_id, entry) do
          {:ok, body} -> body
          _error -> nil
        end

      _none ->
        ""
    end
  end

  defp random_id, do: SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower)
end
