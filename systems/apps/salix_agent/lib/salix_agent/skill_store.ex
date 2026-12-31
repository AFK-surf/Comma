defmodule SalixAgent.SkillStore do
  @moduledoc """
  Durable user skill catalogs and projected skill file access.

  User skill bodies are immutable SalixStore blobs. Built-in file entries come
  from the node-local BuiltinSkills snapshot and are persisted only on copy.
  Runtime-visible `/.runtime/skills/...` paths are not physical S3 keys.
  """

  alias SalixAgent.{Control, GroupContext, PolicyDecoder, SkillProjection}
  alias SalixStore.{Blob, Codec, Ids, Keys, ReadScope, S3}

  defmodule State do
    @moduledoc false
    defstruct schema_version: 1,
              scope: %{},
              revision: 0,
              skills: %{},
              name_index: %{},
              operations: %{}

    @type t :: %__MODULE__{
            schema_version: pos_integer(),
            scope: map(),
            revision: non_neg_integer(),
            skills: map(),
            name_index: map(),
            operations: map()
          }
  end

  @skill_event_types MapSet.new([
                       "skill_create",
                       "skill_delete",
                       "skill_control_plane_delete",
                       "skill_control_plane_publish",
                       "skill_control_plane_retract",
                       "skill_control_plane_file_write",
                       "skill_file_write",
                       "skill_file_delete"
                     ])
  @file_write_types ["skill_file_write", "skill_control_plane_file_write"]
  @max_commit_retries 8
  @max_operations 1_000
  @operation_ttl_seconds 24 * 60 * 60
  @skill_id_re ~r/^[a-z0-9][a-z0-9_-]{0,79}$/

  @type scope :: map()
  @type ctx :: map()

  @doc "Return true when an event mutates skill catalog state."
  @spec skill_event?(map()) :: boolean()
  def skill_event?(event) when is_map(event) do
    type = event["type"] || event[:type]
    MapSet.member?(@skill_event_types, type)
  end

  def skill_event?(_event), do: false

  @doc "True when the skill is editable and owned by the non-empty binary agent id in `ctx`."
  @spec editable_by_agent?(map(), ctx()) :: boolean()
  def editable_by_agent?(%{"editable" => true, "created_by_agent_id" => raw_creator_id}, ctx)
      when is_binary(raw_creator_id) and is_map(ctx) do
    case value(ctx, :agent_id) do
      raw_caller_id when is_binary(raw_caller_id) ->
        creator_id = string(raw_creator_id)
        caller_id = string(raw_caller_id)
        creator_id != "" and creator_id == caller_id

      _ ->
        false
    end
  end

  def editable_by_agent?(_skill, _ctx), do: false

  # Resolve once per projection. Never take write access from a projection hint.
  @doc false
  def file_access(ctx) do
    agent_id = value(ctx, :agent_id)
    group_id = value(ctx, :group_id)
    tenant_id = value(ctx, :tenant_id)

    cond do
      not unrestricted_session?(ctx) ->
        :read_only

      not Enum.all?(PolicyDecoder.ordinary_defaults(), fn {key, _} ->
        PolicyDecoder.decode(ctx, key, [:ordinary]) == :ordinary
      end) ->
        :creator

      not Ids.valid_agent_id_for_group?(agent_id, group_id) ->
        :creator

      not Ids.valid_group_id_for_tenant?(group_id, tenant_id) ->
        :creator

      shared_writer?(agent_id, group_id, tenant_id) ->
        group_id

      true ->
        :creator
    end
  end

  defp unrestricted_session?(ctx) do
    policies = PolicyDecoder.ordinary_defaults()
    disclosure = value(ctx, :tool_disclosure) || %{}

    Enum.all?([ctx, disclosure], fn source ->
      is_map(source) and is_nil(value(source, :inspector_policy)) and
        Enum.all?([:recommendation_policy | Map.keys(policies)], fn key ->
          Map.get(source, key, :ordinary) in [:ordinary, "ordinary"] and
            Map.get(source, Atom.to_string(key), "ordinary") in [:ordinary, "ordinary"]
        end)
    end)
  end

  defp shared_writer?(agent_id, group_id, tenant_id) do
    with {:ok, %{"group_id" => ^group_id, "tenant_id" => ^tenant_id} = group} <-
           GroupContext.get(group_id, tenant_id),
         true <- SkillProjection.standard_cft_swarm_group?(group),
         false <- Map.has_key?(group, "archived_at"),
         {:ok, %{"group_id" => ^group_id, "tenant_id" => ^tenant_id} = agent} <-
           Control.get_record(agent_id),
         false <- Control.archived?(agent),
         true <- agent["role"] in ["router", "worker"],
         nil <- agent["inspector_policy"],
         false <- agent["purpose"] == "comma_recommendation" do
      {policies, _} = PolicyDecoder.resolve_agent_policies(agent, group: {:ok, group})
      policies == PolicyDecoder.ordinary_defaults()
    else
      _ -> false
    end
  end

  @doc false
  def writable_file?(_skill, _ctx, :read_only), do: false

  def writable_file?(skill, ctx, access) do
    not control_plane?(skill) and
      (editable_by_agent?(skill, ctx) or shared_file?(skill, skill["scope"], access))
  end

  defp shared_file?(
         %{"editable" => true, "created_by_agent_id" => creator} = skill,
         %{"layer" => "group", "id" => id},
         id
       )
       when is_binary(id) and is_binary(creator) do
    String.trim(creator) != "" and not control_plane?(skill)
  end

  defp shared_file?(_, _, _), do: false

  @doc "Read a skill scope catalog. Missing scopes are empty catalogs."
  @spec read_scope(String.t() | atom(), String.t() | nil) :: {:ok, State.t()} | {:error, term()}
  def read_scope(layer, id \\ nil) do
    scope = normalize_scope(layer, id)

    case S3.get(scope_key(scope)) do
      {:ok, %{body: body}} -> {:ok, normalize_state(scope, Codec.decode_snapshot(body))}
      {:error, :not_found} -> {:ok, %State{scope: scope}}
      {:error, _} = err -> err
    end
  end

  @doc "Build the ordered scopes that participate in a session projection."
  @spec projection_scopes(ctx()) :: [scope()]
  def projection_scopes(ctx) when is_map(ctx) do
    # A Collaborative Task's Worker sees none of the host's Tenant or Group
    # skills, nor does a privacy Agent of an external or unbound chat
    # (`SalixAgent.PrivacyCftPolicy`).
    shared? =
      not SalixAgent.CollaborationPolicy.restricted?(ctx) and
        SalixAgent.PrivacyCftPolicy.organization_context?(ctx)

    [
      normalize_scope(:global, nil),
      shared? && maybe_scope(:tenant, value(ctx, :tenant_id)),
      shared? && maybe_scope(:group, value(ctx, :group_id)),
      maybe_scope(:agent, value(ctx, :agent_id))
    ]
    |> Enum.reject(&(&1 in [nil, false]))
  end

  @doc "Create a group-level skill event after validating local identifiers."
  @spec prepare_group_create(ctx(), map()) :: {:ok, map()} | {:error, term()}
  def prepare_group_create(ctx, attrs) when is_map(attrs) do
    with {:ok, group_id} <- required(ctx, :group_id),
         {:ok, agent_id} <- required(ctx, :agent_id),
         {:ok, skill_id} <- normalize_skill_id(attrs["skill_id"] || attrs[:skill_id]),
         {:ok, name} <- required_attr(attrs, "name"),
         {:ok, _} <- validate_relative_path("SKILL.md"),
         description <- string(attrs["description"] || attrs[:description]),
         content <- skill_content(name, description, attrs["content"] || attrs[:content]),
         {:ok, metadata} <-
           SalixAgent.SkillFrontmatter.metadata(content, %{
             "name" => name,
             "description" => description
           }),
         {:ok, entry} <- blob_entry(agent_id, "SKILL.md", content, media_type_for("SKILL.md")) do
      now = SystemsClock.system_time(:second)
      name = if metadata["activation"] == "per-message", do: string(metadata["name"]), else: name

      description =
        if metadata["activation"] == "per-message",
          do: string(metadata["description"]),
          else: description

      {:ok,
       %{
         "type" => "skill_create",
         "scope" => %{"layer" => "group", "id" => group_id},
         "skill" => %{
           "skill_id" => skill_id,
           "name" => name,
           "normalized_name" => normalize_name(name),
           "description" => description,
           "activation" => metadata["activation"],
           "origin" => "agent_created",
           "created_by_agent_id" => agent_id,
           "editable" => true,
           "version" => 1,
           "created_at" => now,
           "updated_at" => now,
           "files" => %{"SKILL.md" => entry}
         }
       }}
    end
  end

  @doc """
  Create a group-level editable skill from a skill folder imported from
  another agent platform. `files` maps relative paths to bodies and must hold
  `SKILL.md`; name and description come from its frontmatter, falling back to
  `skill_id`.
  """
  @spec prepare_group_import(ctx(), String.t(), %{String.t() => binary()}) ::
          {:ok, map()} | {:error, term()}
  def prepare_group_import(ctx, skill_id, files) when is_map(files) do
    with {:ok, group_id} <- required(ctx, :group_id),
         {:ok, agent_id} <- required(ctx, :agent_id),
         {:ok, skill_id} <- normalize_skill_id(skill_id),
         {:ok, content} <- skill_md(files),
         {:ok, metadata} <-
           SalixAgent.SkillFrontmatter.metadata(content, %{
             "name" => skill_id,
             "description" => ""
           }),
         {:ok, entries} <- import_entries(agent_id, files) do
      now = SystemsClock.system_time(:second)
      name = metadata["name"] |> string() |> String.trim() |> nonblank(skill_id)

      {:ok,
       %{
         "type" => "skill_create",
         "scope" => %{"layer" => "group", "id" => group_id},
         "skill" => %{
           "skill_id" => skill_id,
           "name" => name,
           "normalized_name" => normalize_name(name),
           "description" => string(metadata["description"]),
           "activation" => metadata["activation"],
           "origin" => "imported",
           "created_by_agent_id" => agent_id,
           "editable" => true,
           "version" => 1,
           "created_at" => now,
           "updated_at" => now,
           "files" => entries
         }
       }}
    end
  end

  defp skill_md(%{"SKILL.md" => content}) when is_binary(content), do: {:ok, content}
  defp skill_md(_files), do: {:error, "SKILL.md is required"}

  defp import_entries(agent_id, files) do
    Enum.reduce_while(files, {:ok, %{}}, fn {path, body}, {:ok, acc} ->
      with {:ok, path} <- validate_relative_path(path),
           {:ok, entry} <- blob_entry(agent_id, path, body, media_type_for(path)) do
        {:cont, {:ok, Map.put(acc, path, entry)}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp nonblank("", fallback), do: fallback
  defp nonblank(value, _fallback), do: value

  @doc "Delete a skill from the group layer."
  @spec prepare_group_delete(ctx(), String.t()) :: {:ok, map()} | {:error, term()}
  def prepare_group_delete(ctx, skill_id) do
    with {:ok, group_id} <- required(ctx, :group_id),
         {:ok, agent_id} <- required(ctx, :agent_id),
         {:ok, skill_id} <- normalize_skill_id(skill_id) do
      {:ok,
       %{
         "type" => "skill_delete",
         "scope" => %{"layer" => "group", "id" => group_id},
         "created_by_agent_id" => agent_id,
         "skill_id" => skill_id
       }}
    end
  end

  @doc "Delete a group skill as an authenticated human control-plane actor."
  @spec prepare_group_control_plane_delete(ctx(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def prepare_group_control_plane_delete(ctx, skill_id, actor) when is_map(actor) do
    with {:ok, group_id} <- required(ctx, :group_id),
         {:ok, agent_id} <- required(ctx, :agent_id),
         {:ok, skill_id} <- normalize_skill_id(skill_id),
         {:ok, actor} <- normalize_control_plane_actor(actor) do
      {:ok,
       %{
         "type" => "skill_control_plane_delete",
         "scope" => %{"layer" => "group", "id" => group_id},
         "requested_via_agent_id" => agent_id,
         "actor" => actor,
         "skill_id" => skill_id
       }}
    end
  end

  def prepare_group_control_plane_delete(_ctx, _skill_id, _actor),
    do: {:error, "control-plane actor is required"}

  @doc """
  Replace an editable group skill's `SKILL.md` as an authenticated human
  control-plane actor (a Swarm admin correcting it in the dashboard), like
  `prepare_group_control_plane_delete/3`: it does not impersonate the
  creating agent. Only `SKILL.md`; a renamed skill keeps its id and must
  keep a name no other skill of the Group has. The commit checks again that
  the skill is an editable group skill.
  """
  @spec prepare_group_control_plane_skill_md_write(ctx(), map(), binary(), map(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def prepare_group_control_plane_skill_md_write(ctx, skill, content, actor, base_hash)
      when is_map(skill) and is_binary(content) and is_map(actor) and is_binary(base_hash) and
             base_hash != "" do
    with {:ok, group_id} <- required(ctx, :group_id),
         {:ok, agent_id} <- required(ctx, :agent_id),
         true <- skill["editable"] == true || {:error, "skill is read-only"},
         {:ok, actor} <- normalize_control_plane_actor(actor),
         # The new file says the description itself: an empty one is not
         # filled in from the current skill.
         {:ok, _metadata} <-
           SalixAgent.SkillFrontmatter.metadata(content, Map.take(skill, ["name"])),
         {:ok, entry} <- blob_entry(agent_id, "SKILL.md", content, media_type_for("SKILL.md")) do
      scope = %{"layer" => "group", "id" => group_id}
      event = file_write_event(scope, skill, "SKILL.md", agent_id, entry, content)
      frontmatter = SalixAgent.SkillFrontmatter.parse(content)

      {:ok,
       event
       |> Map.delete("created_by_agent_id")
       |> Map.merge(%{
         "type" => "skill_control_plane_file_write",
         "requested_via_agent_id" => agent_id,
         "actor" => actor,
         "base_hash" => base_hash
       })
       |> put_in(
         ["skill_md_metadata", "description"],
         string(frontmatter["description"] || frontmatter["summary"])
       )}
    end
  end

  def prepare_group_control_plane_skill_md_write(_ctx, _skill, _content, _actor, _base_hash),
    do: {:error, "control-plane actor and base hash are required"}

  @doc """
  Publish a read-only group skill on behalf of a control-plane source
  (`source`, such as `"cxo_dreaming"`, and the `proposal_id` that decided
  it). The skill is not editable: Agent tools and the dashboard's human
  delete refuse to change or remove it (`"skill is read-only"`). Only
  `prepare_control_plane_retract/4` with the same source and proposal id
  removes it.

  The store never replaces another skill: committing the event fails with
  `:skill_conflict` when the Group already has a skill with this id or name
  that the same source and proposal did not publish. Publishing again for the
  same proposal changes nothing.

  `attrs` carries `"skill_id"`, `"name"`, `"description"` and `"content"`
  (the full `SKILL.md`).
  """
  @spec prepare_control_plane_publish(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def prepare_control_plane_publish(group_id, attrs) when is_binary(group_id) and is_map(attrs) do
    with {:ok, group_id} <- require_non_empty("group_id", group_id),
         {:ok, source} <- require_non_empty("source", attrs["source"]),
         {:ok, proposal_id} <- require_non_empty("proposal_id", attrs["proposal_id"]),
         {:ok, skill_id} <- normalize_skill_id(attrs["skill_id"]),
         {:ok, name} <- require_non_empty("name", attrs["name"]),
         content when is_binary(content) and content != "" <- attrs["content"],
         {:ok, metadata} <-
           SalixAgent.SkillFrontmatter.metadata(content, %{
             "name" => name,
             "description" => string(attrs["description"])
           }),
         {:ok, ref} <- Blob.put(group_id, content) do
      now = SystemsClock.system_time(:second)

      {:ok,
       %{
         "type" => "skill_control_plane_publish",
         "scope" => %{"layer" => "group", "id" => group_id},
         "skill" => %{
           "skill_id" => skill_id,
           "name" => name,
           "normalized_name" => normalize_name(name),
           "description" => string(attrs["description"]),
           "activation" => metadata["activation"],
           "origin" => "control_plane",
           "source" => source,
           "proposal_id" => proposal_id,
           "created_by_agent_id" => "",
           "editable" => false,
           "version" => 1,
           "created_at" => now,
           "updated_at" => now,
           "files" => %{"SKILL.md" => entry_from_ref(ref, media_type_for("SKILL.md"))}
         }
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, "content is required"}
    end
  end

  @doc """
  Remove the group skill `skill_id` only when `source` and `proposal_id`
  published it (`prepare_control_plane_publish/2`). A skill with this id
  that someone else made, or one that is gone, is left as it is.
  """
  @spec prepare_control_plane_retract(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def prepare_control_plane_retract(group_id, skill_id, source, proposal_id) do
    with {:ok, group_id} <- require_non_empty("group_id", group_id),
         {:ok, skill_id} <- normalize_skill_id(skill_id),
         {:ok, source} <- require_non_empty("source", source),
         {:ok, proposal_id} <- require_non_empty("proposal_id", proposal_id) do
      {:ok,
       %{
         "type" => "skill_control_plane_retract",
         "scope" => %{"layer" => "group", "id" => group_id},
         "skill_id" => skill_id,
         "source" => source,
         "proposal_id" => proposal_id
       }}
    end
  end

  @doc "Copy a projected skill into a new group-level editable skill."
  @spec prepare_group_copy(ctx(), map(), map()) :: {:ok, map()} | {:error, term()}
  def prepare_group_copy(ctx, source_skill, attrs) when is_map(source_skill) and is_map(attrs) do
    with {:ok, group_id} <- required(ctx, :group_id),
         {:ok, agent_id} <- required(ctx, :agent_id),
         {:ok, skill_id} <- normalize_skill_id(attrs["skill_id"] || attrs[:skill_id]),
         name <- copy_name(source_skill, attrs),
         {:ok, name} <- require_non_empty("name", name),
         {:ok, files} <- copy_files(agent_id, source_skill["files"] || %{}) do
      now = SystemsClock.system_time(:second)

      # Stored files share immutable blobs. Local built-ins become durable
      # blobs only when the agent copies the skill.
      {:ok,
       %{
         "type" => "skill_create",
         "scope" => %{"layer" => "group", "id" => group_id},
         "skill" => %{
           "skill_id" => skill_id,
           "name" => name,
           "activation" => source_skill["activation"] || "regular",
           "normalized_name" => normalize_name(name),
           "description" =>
             string(attrs["description"] || attrs[:description] || source_skill["description"]),
           "origin" => "agent_created",
           "created_by_agent_id" => agent_id,
           "editable" => true,
           "version" => 1,
           "created_at" => now,
           "updated_at" => now,
           "files" => files
         }
       }}
    end
  end

  @doc "Prepare writing a runtime skill file."
  @spec prepare_file_write(ctx(), map(), String.t(), binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def prepare_file_write(ctx, skill, rel_path, content, opts \\ [])
      when is_map(skill) and is_binary(content) do
    with :ok <- ensure_mutable(ctx, skill, file_access(ctx)),
         {:ok, rel_path} <- validate_relative_path(rel_path),
         :ok <- check_write_precondition(skill, rel_path, opts),
         scope <- skill_scope(skill),
         {:ok, agent_id} <- required(ctx, :agent_id),
         :ok <- validate_miniskill_file(skill, rel_path, content),
         {:ok, entry} <- blob_entry(agent_id, rel_path, content, media_type_for(rel_path)) do
      {:ok, file_write_event(scope, skill, rel_path, agent_id, entry, content)}
    end
  end

  # The same immutable skill supplies the event's base_hash after this check.
  defp check_write_precondition(_skill, _path, []), do: :ok

  defp check_write_precondition(skill, path, if_match: hash)
       when is_binary(hash) or is_nil(hash) do
    check_base_hash(skill, %{"path" => path, "base_hash" => hash})
  end

  defp check_write_precondition(_, _, _), do: {:error, :unsupported_write_precondition}

  @doc "Prepare writing a streamed runtime skill file."
  @spec prepare_file_write_stream(ctx(), map(), String.t(), Enumerable.t()) ::
          {:ok, map()} | {:error, term()}
  def prepare_file_write_stream(ctx, skill, rel_path, stream) when is_map(skill) do
    with :ok <- ensure_mutable(ctx, skill, file_access(ctx)),
         {:ok, rel_path} <- validate_relative_path(rel_path),
         scope <- skill_scope(skill),
         {:ok, agent_id} <- required(ctx, :agent_id) do
      prepare_streamed_file_write(scope, skill, rel_path, agent_id, stream)
    end
  end

  @doc "Prepare deleting a runtime skill file."
  @spec prepare_file_delete(ctx(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def prepare_file_delete(ctx, skill, rel_path) when is_map(skill) do
    with :ok <- ensure_mutable(ctx, skill, :creator),
         {:ok, rel_path} <- validate_relative_path(rel_path),
         {:ok, agent_id} <- required(ctx, :agent_id),
         true <- rel_path != "SKILL.md" or {:error, "cannot delete SKILL.md; delete the skill"} do
      {:ok,
       %{
         "type" => "skill_file_delete",
         "scope" => skill_scope(skill),
         "skill_id" => skill["skill_id"],
         "created_by_agent_id" => agent_id,
         "path" => rel_path
       }}
    end
  end

  @doc "Commit skill catalog events behind an idempotent operation id."
  @spec commit_operation(String.t(), term(), [map()], keyword()) ::
          {:ok, term()} | {:error, term()}
  def commit_operation(operation_id, result, events, opts \\ [])

  def commit_operation(operation_id, result, events, opts)
      when is_binary(operation_id) and operation_id != "" and is_list(events) do
    result =
      try do
        events
        |> Enum.group_by(&normalize_scope_from_event!/1)
        |> Enum.reduce_while({:ok, result}, fn {scope, scope_events}, {:ok, _} ->
          scoped_operation_id =
            operation_id <> ":" <> scope["layer"] <> ":" <> to_string(scope["id"] || "")

          case do_commit_operation(
                 scope,
                 scoped_operation_id,
                 result,
                 scope_events,
                 opts,
                 @max_commit_retries
               ) do
            {:ok, result} -> {:cont, {:ok, result}}
            {:error, _} = err -> {:halt, err}
          end
        end)
      rescue
        exception -> {:error, {exception.__struct__, Exception.message(exception)}}
      end

    invalidate_projection_cache()
    result
  end

  def commit_operation(_operation_id, _result, _events, _opts),
    do: {:error, :invalid_operation_id}

  defp invalidate_projection_cache do
    SalixAgent.SkillProjection.invalidate_cache()
  rescue
    _exception -> :ok
  end

  @doc "Read a local built-in file or a stored skill blob."
  @spec read_entry(String.t(), map()) :: {:ok, binary()} | {:error, term()}
  def read_entry(_agent_id, %{"local_path" => path}), do: File.read(IO.chardata_to_string(path))
  def read_entry(agent_id, %{"ref" => ref}), do: Blob.get(agent_id, ref)
  def read_entry(agent_id, %{ref: ref}), do: Blob.get(agent_id, ref)
  def read_entry(_agent_id, _entry), do: {:error, :not_found}

  @doc "Stream a local built-in file or a stored skill blob."
  @spec stream_entry(String.t(), map()) ::
          {:ok, Enumerable.t(), non_neg_integer()} | {:error, term()}
  def stream_entry(_agent_id, %{"local_path" => path}) do
    with {:ok, stat} <- File.stat(path) do
      {:ok, File.stream!(path, 64 * 1024), stat.size}
    end
  end

  def stream_entry(agent_id, %{"ref" => ref}), do: Blob.stream(agent_id, ref)
  def stream_entry(agent_id, %{ref: ref}), do: Blob.stream(agent_id, ref)
  def stream_entry(_agent_id, _entry), do: {:error, :not_found}

  @doc false
  def normalize_skill_id(raw) do
    skill_id =
      raw
      |> string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_-]+/, "-")
      |> String.trim("-_")

    cond do
      skill_id == "" -> {:error, "skill_id is required"}
      skill_id in ["index", "index.md"] -> {:error, "reserved skill_id"}
      Regex.match?(@skill_id_re, skill_id) -> {:ok, skill_id}
      true -> {:error, "invalid skill_id"}
    end
  end

  @doc false
  def normalize_name(value), do: value |> string() |> String.downcase() |> String.trim()

  # ---- internal ----

  defp do_commit_operation(_scope, _operation_id, _result, _events, _opts, 0),
    do: {:error, :stale_skill_scope}

  defp do_commit_operation(scope, operation_id, result, events, opts, retries) do
    with {:ok, state, etag} <- read_state_for_update(scope) do
      case Map.fetch(state.operations, operation_id) do
        {:ok, committed} ->
          {:ok, committed["result"]}

        :error ->
          now = opts[:committed_at] || SystemsClock.system_time(:second)

          record = %{
            "operation_id" => operation_id,
            "result" => result,
            "event_count" => length(events),
            "committed_at" => now
          }

          with {:ok, validated_state} <- validate_events(state, events, opts[:skill_actor]) do
            next_state =
              validated_state
              |> put_operation(operation_id, record, now)

            case write_state(scope, next_state, etag) do
              :ok ->
                {:ok, result}

              {:error, :precondition_failed} ->
                do_commit_operation(scope, operation_id, result, events, opts, retries - 1)

              {:error, _} = err ->
                err
            end
          end
      end
    end
  end

  defp read_state_for_update(scope) do
    case S3.get(scope_key(scope)) do
      {:ok, %{body: body, etag: etag}} ->
        {:ok, normalize_state(scope, Codec.decode_snapshot(body)), etag}

      {:error, :not_found} ->
        {:ok, %State{scope: scope}, nil}

      {:error, _} = err ->
        err
    end
  end

  defp write_state(scope, %State{} = state, nil) do
    body = Codec.encode_snapshot(state)

    case S3.put(scope_key(scope), body, if_none_match: "*") do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp write_state(scope, %State{} = state, etag) do
    body = Codec.encode_snapshot(state)

    case S3.put(scope_key(scope), body, if_match: etag) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp apply_skill_event(%{"type" => type, "skill" => skill}, %State{} = state)
       when type in ["skill_create", "skill_control_plane_publish"] do
    skill = normalize_skill_record(skill)
    skill_id = skill["skill_id"]
    normalized_name = skill["normalized_name"]
    old_skill = Map.get(state.skills, skill_id)

    name_index =
      if old_skill do
        Map.delete(state.name_index, old_skill["normalized_name"])
      else
        state.name_index
      end

    %State{
      state
      | revision: state.revision + 1,
        skills: Map.put(state.skills, skill_id, skill),
        name_index: Map.put(name_index, normalized_name, skill_id)
    }
  end

  defp apply_skill_event(%{"type" => type, "skill_id" => skill_id}, %State{} = state)
       when type in ["skill_delete", "skill_control_plane_delete", "skill_control_plane_retract"] do
    skill = Map.get(state.skills, skill_id)
    normalized_name = skill && skill["normalized_name"]

    %State{
      state
      | revision: state.revision + 1,
        skills: Map.delete(state.skills, skill_id),
        name_index:
          if(normalized_name,
            do: Map.delete(state.name_index, normalized_name),
            else: state.name_index
          )
    }
  end

  defp apply_skill_event(
         %{
           "type" => type,
           "skill_id" => skill_id,
           "path" => path,
           "entry" => entry
         } = event,
         %State{} = state
       )
       when type in @file_write_types do
    update_skill(state, skill_id, fn skill ->
      now = SystemsClock.system_time(:second)
      files = Map.put(skill["files"] || %{}, path, normalize_file_entry(entry))

      skill
      |> Map.put("files", files)
      |> Map.put("updated_at", now)
      |> Map.update("version", 1, &((&1 || 0) + 1))
      |> refresh_skill_md_metadata(path, event["skill_md_metadata"])
    end)
  end

  defp apply_skill_event(
         %{"type" => "skill_file_delete", "skill_id" => skill_id, "path" => path},
         %State{} = state
       ) do
    update_skill(state, skill_id, fn skill ->
      now = SystemsClock.system_time(:second)

      skill
      |> Map.put("files", Map.delete(skill["files"] || %{}, path))
      |> Map.put("updated_at", now)
      |> Map.update("version", 1, &((&1 || 0) + 1))
    end)
  end

  defp apply_skill_event(_event, %State{} = state), do: state

  defp update_skill(%State{} = state, skill_id, fun) do
    case Map.get(state.skills, skill_id) do
      nil ->
        state

      skill ->
        next = fun.(skill)

        %State{
          state
          | revision: state.revision + 1,
            skills: Map.put(state.skills, skill_id, next),
            name_index:
              state.name_index
              |> Map.delete(skill["normalized_name"])
              |> Map.put(next["normalized_name"], skill_id)
        }
    end
  end

  defp refresh_skill_md_metadata(skill, "SKILL.md", metadata) when is_map(metadata) do
    skill
    |> maybe_put_metadata("name", metadata["name"])
    |> put_description(metadata)
    |> Map.put("activation", metadata["activation"] || "regular")
    |> then(fn skill -> Map.put(skill, "normalized_name", normalize_name(skill["name"])) end)
  end

  defp refresh_skill_md_metadata(skill, _path, _entry), do: skill

  # An agent's write leaves out an empty description and keeps the current
  # one; a control-plane write names it, empty included.
  defp put_description(skill, %{"description" => ""}), do: Map.put(skill, "description", "")

  defp put_description(skill, metadata),
    do: maybe_put_metadata(skill, "description", metadata["description"])

  defp maybe_put_metadata(skill, _key, value) when value in [nil, ""], do: skill
  defp maybe_put_metadata(skill, key, value), do: Map.put(skill, key, string(value))

  defp put_operation(%State{} = state, operation_id, record, now) do
    cutoff = now - @operation_ttl_seconds

    operations =
      state.operations
      |> Map.put(operation_id, record)
      |> Enum.filter(fn {_id, rec} -> (rec["committed_at"] || 0) >= cutoff end)
      |> Enum.sort_by(fn {_id, rec} -> rec["committed_at"] || 0 end, :desc)
      |> Enum.take(@max_operations)
      |> Map.new()

    %State{state | operations: operations}
  end

  defp validate_events(%State{} = state, events, actor) do
    Enum.reduce_while(events, {:ok, state}, fn event, {:ok, current} ->
      case validate_event(current, event, actor) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_event(state, %{"type" => "skill_file_write"} = event, actor) do
    with :ok <- validate_mutating_file_event(state, event, actor),
         :ok <- check_base_hash(state.skills[event["skill_id"]], event) do
      {:ok, apply_skill_event(event, state)}
    end
  end

  defp validate_event(state, event, _actor), do: validate_event(state, event)

  defp check_base_hash(skill, %{"base_hash" => hash, "path" => path}) do
    if get_in(skill, ["files", path, "hash"]) == hash, do: :ok, else: {:error, :skill_changed}
  end

  defp check_base_hash(_, _), do: {:error, :skill_changed}

  defp validate_event(%State{} = state, %{"type" => "skill_create", "skill" => skill} = event) do
    skill = normalize_skill_record(skill)
    skill_id = skill["skill_id"]
    normalized_name = skill["normalized_name"]
    upsert? = event["mode"] == "upsert"

    existing_by_id = Map.get(state.skills, skill_id)
    existing_by_name = Map.get(state.name_index, normalized_name)

    cond do
      existing_by_id == nil and existing_by_name == nil ->
        {:ok, apply_skill_event(event, state)}

      # A control-plane skill is never replaced through an upsert.
      upsert? and existing_by_id != nil and existing_by_name in [nil, skill_id] and
          not control_plane?(existing_by_id) ->
        {:ok, apply_skill_event(event, state)}

      existing_by_id != nil ->
        {:error, "skill_id already exists in this scope"}

      true ->
        {:error, "skill name already exists in this scope"}
    end
  end

  defp validate_event(
         %State{scope: %{"layer" => "group"}} = state,
         %{"type" => "skill_control_plane_file_write"} = event
       ) do
    case Map.get(state.skills, string(event["skill_id"])) do
      nil ->
        {:error, "skill not found"}

      %{"editable" => true} = skill ->
        with {:ok, _actor} <- normalize_control_plane_actor(event["actor"]),
             true <- event["path"] == "SKILL.md" || {:error, "invalid skill file path"},
             true <-
               get_in(skill, ["files", "SKILL.md", "hash"]) == event["base_hash"] ||
                 {:error, :skill_changed},
             :ok <- validate_skill_md_metadata_change(state, event, skill) do
          {:ok, apply_skill_event(event, state)}
        end

      _ ->
        {:error, "skill is read-only"}
    end
  end

  defp validate_event(%State{}, %{"type" => "skill_control_plane_file_write"}),
    do: {:error, "skill is read-only"}

  defp validate_event(%State{} = state, %{"type" => "skill_file_delete"} = event) do
    validate_mutating_file_event(state, event, nil)
    |> case do
      :ok -> {:ok, apply_skill_event(event, state)}
      {:error, _} = err -> err
    end
  end

  defp validate_event(%State{} = state, %{"type" => "skill_delete"} = event) do
    skill_id = string(event["skill_id"] || event[:skill_id])
    actor_agent_id = string(event["created_by_agent_id"] || event[:created_by_agent_id])

    case Map.get(state.skills, skill_id) do
      nil ->
        {:error, "skill not found"}

      %{"editable" => true, "created_by_agent_id" => ^actor_agent_id} ->
        {:ok, apply_skill_event(event, state)}

      %{"editable" => true} ->
        {:error, "only the creating agent can delete this skill"}

      _ ->
        {:error, "skill is read-only"}
    end
  end

  defp validate_event(
         %State{} = state,
         %{"type" => "skill_control_plane_delete"} = event
       ) do
    skill_id = string(event["skill_id"] || event[:skill_id])

    case Map.get(state.skills, skill_id) do
      nil ->
        {:error, "skill not found"}

      %{"editable" => true} ->
        with {:ok, _actor} <- normalize_control_plane_actor(event["actor"] || event[:actor]) do
          {:ok, apply_skill_event(event, state)}
        end

      _ ->
        {:error, "skill is read-only"}
    end
  end

  defp validate_event(
         %State{} = state,
         %{"type" => "skill_control_plane_publish", "skill" => skill} = event
       ) do
    skill = normalize_skill_record(skill)
    skill_id = skill["skill_id"]
    existing_by_id = Map.get(state.skills, skill_id)
    existing_by_name = Map.get(state.name_index, skill["normalized_name"])

    cond do
      existing_by_id == nil and existing_by_name == nil ->
        {:ok, apply_skill_event(event, state)}

      # Published before for the same proposal: nothing to change.
      existing_by_name in [nil, skill_id] and
          published_by?(existing_by_id, skill["source"], skill["proposal_id"]) ->
        {:ok, state}

      true ->
        {:error, :skill_conflict}
    end
  end

  defp validate_event(%State{} = state, %{"type" => "skill_control_plane_retract"} = event) do
    skill = Map.get(state.skills, string(event["skill_id"]))

    if published_by?(skill, string(event["source"]), string(event["proposal_id"])),
      do: {:ok, apply_skill_event(event, state)},
      else: {:ok, state}
  end

  defp validate_event(%State{} = state, event), do: {:ok, apply_skill_event(event, state)}

  defp control_plane?(%{"source" => source}) when is_binary(source) and source != "", do: true
  defp control_plane?(_skill), do: false

  defp published_by?(%{"source" => source, "proposal_id" => proposal_id}, source, proposal_id)
       when is_binary(source) and source != "" and is_binary(proposal_id) and proposal_id != "",
       do: true

  defp published_by?(_skill, _source, _proposal_id), do: false

  defp validate_mutating_file_event(%State{} = state, event, actor) do
    skill_id = string(event["skill_id"] || event[:skill_id])
    actor_agent_id = string(event["created_by_agent_id"] || event[:created_by_agent_id])

    case Map.get(state.skills, skill_id) do
      nil ->
        {:error, "skill not found"}

      %{"editable" => true} = skill ->
        if (is_nil(actor) or actor == actor_agent_id) and not control_plane?(skill) and
             (editable_by_agent?(skill, %{agent_id: actor_agent_id}) or
                shared_commit?(state.scope, skill, actor)) do
          validate_skill_md_metadata_change(state, event, skill)
        else
          {:error, "only the creating agent can modify this skill"}
        end

      _ ->
        {:error, "skill is read-only"}
    end
  end

  # Recheck both records on every CAS attempt, even within a memoized round.
  defp shared_commit?(%{"layer" => "group", "id" => group_id} = scope, skill, actor)
       when is_binary(actor) do
    if Ids.valid_agent_id_for_group?(actor, group_id) and shared_file?(skill, scope, group_id) do
      ReadScope.invalidate({:record, Keys.ctl_agent(actor)})
      ReadScope.invalidate({:record, Keys.ctl_group(group_id)})
      shared_writer?(actor, group_id, Ids.tenant_id_from_group!(group_id))
    else
      false
    end
  end

  defp shared_commit?(_, _, _), do: false

  defp validate_skill_md_metadata_change(
         %State{} = state,
         %{
           "type" => type,
           "path" => "SKILL.md",
           "skill_md_metadata" => metadata
         },
         skill
       )
       when type in @file_write_types and is_map(metadata) do
    case string(metadata["name"]) do
      "" ->
        :ok

      name ->
        normalized_name = normalize_name(name)
        skill_id = skill["skill_id"]

        case Map.get(state.name_index, normalized_name) do
          nil -> :ok
          ^skill_id -> :ok
          _ -> {:error, "skill name already exists in this scope"}
        end
    end
  end

  defp validate_skill_md_metadata_change(
         _state,
         %{"type" => type, "path" => "SKILL.md"},
         _skill
       )
       when type in @file_write_types do
    {:error, "SKILL.md write metadata is missing"}
  end

  defp validate_skill_md_metadata_change(_state, _event, _skill), do: :ok

  defp prepare_streamed_file_write(scope, skill, "SKILL.md" = rel_path, agent_id, stream) do
    with {:ok, content} <- collect_bounded_stream(stream, Blob.max_bytes()),
         :ok <- validate_miniskill_file(skill, rel_path, content),
         {:ok, entry} <- blob_entry(agent_id, rel_path, content, media_type_for(rel_path)) do
      {:ok, file_write_event(scope, skill, rel_path, agent_id, entry, content)}
    end
  end

  defp prepare_streamed_file_write(scope, skill, rel_path, agent_id, stream) do
    with {:ok, ref} <- Blob.put_stream(agent_id, stream) do
      entry = entry_from_ref(ref, media_type_for(rel_path))
      {:ok, file_write_event(scope, skill, rel_path, agent_id, entry, nil)}
    end
  end

  defp validate_miniskill_file(skill, "SKILL.md", content) do
    defaults = Map.take(skill, ["name", "description"])

    case SalixAgent.SkillFrontmatter.metadata(content, defaults) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp validate_miniskill_file(_, _, _), do: :ok

  defp file_write_event(scope, skill, rel_path, agent_id, entry, content) do
    %{
      "type" => "skill_file_write",
      "base_hash" => get_in(skill, ["files", rel_path, "hash"]),
      "scope" => scope,
      "skill_id" => skill["skill_id"],
      "path" => rel_path,
      "created_by_agent_id" => agent_id,
      "entry" => entry
    }
    |> maybe_put_skill_md_metadata(rel_path, content)
  end

  defp maybe_put_skill_md_metadata(event, "SKILL.md", content) when is_binary(content) do
    frontmatter = SalixAgent.SkillFrontmatter.parse(content)

    metadata =
      %{"activation" => frontmatter["activation"] || "regular"}
      |> maybe_put_metadata("name", frontmatter["name"])
      |> maybe_put_metadata("description", frontmatter["description"] || frontmatter["summary"])

    Map.put(event, "skill_md_metadata", metadata)
  end

  defp maybe_put_skill_md_metadata(event, _rel_path, _content), do: event

  defp collect_bounded_stream(stream, max_bytes) do
    stream
    |> Enum.reduce_while({:ok, [], 0}, fn chunk, {:ok, chunks, size} ->
      chunk_size = :erlang.iolist_size(chunk)
      next_size = size + chunk_size

      if next_size > max_bytes do
        {:halt, {:error, :too_large}}
      else
        chunk = IO.iodata_to_binary(chunk)
        {:cont, {:ok, [chunk | chunks], next_size}}
      end
    end)
    |> case do
      {:ok, chunks, _size} -> {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
      {:error, _} = error -> error
    end
  rescue
    exception -> {:error, exception}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp normalize_state(scope, %State{} = state) do
    # The requested scope determines the physical catalog key and is the
    # authority. A snapshot's redundant scope may predate an owner-ID
    # migration and must never redirect projection or mutation events.
    %State{
      state
      | scope: normalize_scope_map(scope),
        revision: int(state.revision, 0),
        skills: normalize_skills(state.skills || %{}),
        name_index: state.name_index || %{},
        operations: state.operations || %{}
    }
  end

  defp normalize_state(scope, state) when is_map(state) do
    %State{
      schema_version: int(value(state, :schema_version), 1),
      scope: normalize_scope_map(scope),
      revision: int(value(state, :revision), 0),
      skills: normalize_skills(value(state, :skills) || %{}),
      name_index: value(state, :name_index) || %{},
      operations: value(state, :operations) || %{}
    }
  end

  defp normalize_state(scope, _state), do: %State{scope: scope}

  defp normalize_skills(skills) when is_map(skills) do
    skills
    |> Enum.map(fn {skill_id, skill} -> {to_string(skill_id), normalize_skill_record(skill)} end)
    |> Map.new()
  end

  defp normalize_skill_record(skill) when is_map(skill) do
    skill_id = string(skill["skill_id"] || skill[:skill_id])
    name = string(skill["name"] || skill[:name])

    %{
      "skill_id" => skill_id,
      "name" => name,
      "normalized_name" =>
        string(skill["normalized_name"] || skill[:normalized_name] || normalize_name(name)),
      "description" => string(skill["description"] || skill[:description]),
      "activation" => skill["activation"] || skill[:activation] || "regular",
      "origin" => string(skill["origin"] || skill[:origin] || "imported"),
      "created_by_agent_id" =>
        case skill["created_by_agent_id"] || skill[:created_by_agent_id] do
          id when is_binary(id) -> string(id)
          _ -> ""
        end,
      "legacy_source_path" => string(skill["legacy_source_path"] || skill[:legacy_source_path]),
      "editable" => truthy?(skill["editable"] || skill[:editable]),
      "version" => int(skill["version"] || skill[:version], 1),
      "created_at" => int(skill["created_at"] || skill[:created_at], 0),
      "updated_at" => int(skill["updated_at"] || skill[:updated_at], 0),
      "files" => normalize_files(skill["files"] || skill[:files] || %{})
    }
    |> put_control_plane_owner(skill)
  end

  # A control-plane skill keeps who published it; other skills carry neither key.
  defp put_control_plane_owner(record, skill) do
    case {string(skill["source"] || skill[:source]),
          string(skill["proposal_id"] || skill[:proposal_id])} do
      {"", _proposal_id} ->
        record

      {source, proposal_id} ->
        Map.merge(record, %{"source" => source, "proposal_id" => proposal_id})
    end
  end

  defp normalize_files(files) when is_map(files) do
    files
    |> Enum.map(fn {path, entry} -> {to_string(path), normalize_file_entry(entry)} end)
    |> Map.new()
  end

  defp normalize_files(_files), do: %{}

  defp normalize_file_entry(entry) when is_map(entry) do
    %{
      "ref" => stringify_ref(entry["ref"] || entry[:ref]),
      "size" => int(entry["size"] || entry[:size], 0),
      "hash" => string(entry["hash"] || entry[:hash]),
      "media_type" =>
        string(entry["media_type"] || entry[:media_type] || "application/octet-stream"),
      "modified_at" =>
        int(entry["modified_at"] || entry[:modified_at], SystemsClock.system_time(:second))
    }
  end

  defp normalize_file_entry(_entry), do: %{}

  defp blob_entry(agent_id, _path, content, media_type) do
    case Blob.put(agent_id, content) do
      {:ok, ref} -> {:ok, entry_from_ref(ref, media_type)}
      {:error, _} = err -> err
    end
  end

  defp copy_files(agent_id, files) do
    Enum.reduce_while(files, {:ok, %{}}, fn
      {path, %{"local_path" => _} = entry}, {:ok, acc} ->
        with {:ok, body} <- read_entry(agent_id, entry),
             {:ok, stored} <- blob_entry(agent_id, path, body, entry["media_type"]) do
          {:cont, {:ok, Map.put(acc, path, stored)}}
        else
          {:error, _} = error -> {:halt, error}
        end

      {path, entry}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, path, entry)}}
    end)
  end

  defp entry_from_ref(ref, media_type) do
    %{
      "ref" => stringify_ref(ref),
      "size" => ref.size,
      "hash" => ref.hash,
      "media_type" => media_type,
      "modified_at" => SystemsClock.system_time(:second)
    }
  end

  defp stringify_ref(%{kind: kind, uuid: uuid, size: size, hash: hash}),
    do: %{"kind" => kind, "uuid" => uuid, "size" => size, "hash" => hash}

  defp stringify_ref(%{"kind" => _kind, "uuid" => _uuid} = ref), do: ref
  defp stringify_ref(ref), do: ref

  defp skill_content(name, description, nil), do: default_skill_content(name, description)
  defp skill_content(name, description, ""), do: default_skill_content(name, description)
  defp skill_content(_name, _description, content), do: to_string(content)

  defp default_skill_content(name, description) do
    [
      "---",
      "name: #{name}",
      if(description != "", do: "description: #{description}", else: nil),
      "---",
      "",
      "# #{name}",
      "",
      description
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
    |> String.trim()
  end

  defp ensure_mutable(ctx, skill, access) do
    cond do
      skill["editable"] != true ->
        {:error, "skill is read-only"}

      not writable_file?(skill, ctx, access) ->
        {:error, "only the creating agent can modify this skill"}

      true ->
        :ok
    end
  end

  defp validate_relative_path(path) do
    path =
      path
      |> string()
      |> String.trim()

    cond do
      path == "" ->
        {:error, "skill file path is required"}

      path == "." ->
        {:error, "invalid skill file path"}

      String.starts_with?(path, "/") ->
        {:error, "skill file path must be relative"}

      path == "index.md" ->
        {:error, "index.md is reserved in /.runtime/skills"}

      String.length(path) > 512 ->
        {:error, "skill file path is too long"}

      String.contains?(path, "\\") ->
        {:error, "invalid skill file path"}

      String.split(path, "/") |> Enum.any?(&(&1 in ["", ".", ".."])) ->
        {:error, "invalid skill file path"}

      skill_md_directory?(path) ->
        {:error, "SKILL.md cannot be used as a directory"}

      true ->
        {:ok, path}
    end
  end

  defp skill_md_directory?(path) do
    case String.split(path, "/") do
      ["SKILL.md", _ | _] -> true
      _ -> false
    end
  end

  defp skill_scope(skill), do: normalize_scope_map(skill["scope"] || skill[:scope] || %{})

  defp normalize_scope_from_event!(event) do
    event
    |> Map.fetch!("scope")
    |> normalize_scope_map()
  end

  defp normalize_scope(layer, id) do
    case to_string(layer) do
      "global" -> %{"layer" => "global"}
      "tenant" -> %{"layer" => "tenant", "id" => string(id)}
      "group" -> %{"layer" => "group", "id" => string(id)}
      "agent" -> %{"layer" => "agent", "id" => string(id)}
    end
  end

  defp normalize_scope_map(%{layer: layer, id: id}), do: normalize_scope(layer, id)
  defp normalize_scope_map(%{"layer" => layer, "id" => id}), do: normalize_scope(layer, id)
  defp normalize_scope_map(%{"layer" => "global"}), do: normalize_scope(:global, nil)
  defp normalize_scope_map(%{layer: :global}), do: normalize_scope(:global, nil)
  defp normalize_scope_map(%{}), do: normalize_scope(:global, nil)

  defp maybe_scope(_layer, value) when value in [nil, ""], do: nil
  defp maybe_scope(layer, value), do: normalize_scope(layer, value)

  defp scope_key(%{"layer" => "global"}), do: Keys.ctl_skill_scope_global()
  defp scope_key(%{"layer" => "tenant", "id" => id}), do: Keys.ctl_skill_scope_tenant(id)
  defp scope_key(%{"layer" => "group", "id" => id}), do: Keys.ctl_skill_scope_group(id)
  defp scope_key(%{"layer" => "agent", "id" => id}), do: Keys.ctl_skill_scope_agent(id)

  defp required(ctx, key) do
    case value(ctx, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, "#{key} is required"}
    end
  end

  defp required_attr(attrs, key) do
    case string(attrs[key] || attrs[String.to_atom(key)]) |> String.trim() do
      "" -> {:error, "#{key} is required"}
      value -> {:ok, value}
    end
  end

  defp normalize_control_plane_actor(actor) when is_map(actor) do
    type = string(value(actor, :type))
    user_id = string(value(actor, :user_id))
    request_id = string(value(actor, :request_id))

    cond do
      type != "user" ->
        {:error, "control-plane actor must be a user"}

      user_id == "" ->
        {:error, "control-plane actor user_id is required"}

      request_id == "" ->
        {:error, "control-plane actor request_id is required"}

      true ->
        {:ok,
         %{
           "type" => "user",
           "user_id" => user_id,
           "label" => string(value(actor, :label)),
           "request_id" => request_id
         }}
    end
  end

  defp normalize_control_plane_actor(_actor),
    do: {:error, "control-plane actor is required"}

  defp require_non_empty(key, value) do
    case string(value) do
      "" -> {:error, "#{key} is required"}
      value -> {:ok, value}
    end
  end

  defp copy_name(source_skill, attrs) do
    string(attrs["name"] || attrs[:name] || source_skill["name"])
  end

  defp value(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp value(_map, _key), do: nil

  # Catalog metadata (name, description, frontmatter refreshes) is rendered
  # into every session's prompt and must stay JSON-encodable; scope state is
  # an ETF snapshot, so invalid bytes accepted here would persist silently
  # and corrupt each prompt built from the catalog.
  defp string(nil), do: ""
  defp string(value) when is_binary(value), do: value |> SalixAgent.Utf8.scrub() |> String.trim()
  defp string(value), do: value |> to_string() |> string()

  defp int(value, _default) when is_integer(value), do: value

  defp int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp int(_value, default), do: default

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?(1), do: true
  defp truthy?(_), do: false

  defp media_type_for(path) do
    case String.downcase(Path.extname(path)) do
      ".md" -> "text/markdown"
      ".txt" -> "text/plain"
      ".json" -> "application/json"
      ".yaml" -> "application/yaml"
      ".yml" -> "application/yaml"
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".gif" -> "image/gif"
      ".webp" -> "image/webp"
      ".pdf" -> "application/pdf"
      _ -> "application/octet-stream"
    end
  end
end
