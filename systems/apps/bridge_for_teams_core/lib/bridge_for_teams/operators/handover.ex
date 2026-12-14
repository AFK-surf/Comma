defmodule BridgeForTeams.Operators.Handover do
  @moduledoc """
  What an AI colleague (`BridgeForTeams.Operators`) leaves when its Swarm is
  archived, and the copy of it a successor gets.

  Nothing is written when it leaves. Archiving does not archive the Router or
  its Group, and the archived Router gets no more turns, so what it kept stays
  readable: `/OPERATOR.md`, `/PLAN.md`, `/REPORTS.md` (the badge's report
  block) and its memory (`Operators.memory_docs/0`) in the Router's
  workspace, and the Swarm's own editable Group skills. An org owner or the
  Swarm's `admin` reads them on its badge (`block/3`, which also shows them
  for a colleague at work); anyone else gets `"forbidden"`.

  A hire may name an archived AI colleague of the same organization to take
  over from (`handover_from_project_id`, checked by `source/3`); the id rides
  only in the hire's bootstrap rows. The last step of such a row (`write/3`)
  copies the predecessor's profile, plan and memory, quoted up to 16 KiB
  each, into one `/HANDOVER.md` in the successor's workspace while that path
  is absent. It is material to read, not an install: the successor's memory
  and skills are its own, and the predecessor's skills stay with its old
  Swarm. Nothing waits on it, retries for it or fails because of it.
  """

  require Logger

  alias BridgeForTeams.{Agents, Memberships, Operators, Repo}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{Agent, Organization, Project, User}

  @handover_doc "/HANDOVER.md"
  # The most of each predecessor document quoted into `/HANDOVER.md`.
  @quote_limit 16_384
  @max_skills 50

  @doc "The path of the handover document in a successor's workspace."
  @spec doc() :: String.t()
  def doc, do: @handover_doc

  @doc """
  Checks a hire's `handover_from_project_id`: nil, or an archived AI
  colleague of `org` whose Swarm `admin` (an org owner included) is `actor`.
  """
  @spec source(Organization.t(), User.t(), term()) ::
          {:ok, Ecto.UUID.t() | nil} | {:error, term()}
  def source(_org, _actor, nil), do: {:ok, nil}
  def source(_org, _actor, ""), do: {:ok, nil}

  def source(%Organization{} = org, %User{} = actor, id) when is_binary(id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(id),
         %Project{org_id: org_id, archived_at: %DateTime{}, operator_role_template: template} =
           project
         when org_id == org.id and is_binary(template) <- Repo.get(Project, id),
         true <- owner_or_admin?(org, project, actor) do
      {:ok, project.id}
    else
      _ -> {:error, {:invalid, "handover_from_project_id"}}
    end
  end

  def source(_org, _actor, _id), do: {:error, {:invalid, "handover_from_project_id"}}

  defp owner_or_admin?(org, project, actor) do
    match?({:ok, "owner"}, Memberships.org_role(org.id, actor.id)) or
      match?({:ok, "admin"}, Memberships.project_role(project.id, actor.id))
  end

  @doc """
  The archived colleagues of `org` that `actor` may take a handover from, for
  the hire form: id, name and when it left, newest first.
  """
  @spec sources(Organization.t(), User.t()) :: [map()]
  def sources(%Organization{} = org, %User{} = actor) do
    import Ecto.Query

    # Who may take one over is decided in the query (as `owner_or_admin?/3`
    # decides it for a Swarm): an org owner, an org admin without strict
    # Swarm governance, or the Swarm's explicit `admin`. Then the newest 50.
    from(p in Project,
      join: o in Organization,
      on: o.id == p.org_id,
      left_join: om in BridgeForTeams.Schema.OrgMembership,
      on: om.org_id == p.org_id and om.user_id == ^actor.id,
      left_join: pm in BridgeForTeams.Schema.ProjectMembership,
      on: pm.project_id == p.id and pm.user_id == ^actor.id,
      where:
        p.org_id == ^org.id and p.kind == "standard" and not is_nil(p.archived_at) and
          not is_nil(p.operator_role_template),
      where:
        om.role == "owner" or
          (om.role == "admin" and not coalesce(o.strict_swarm_governance, false)) or
          pm.role == "admin",
      order_by: [desc: p.archived_at, desc: p.id],
      limit: 50,
      select: %{"id" => p.id, "name" => p.name, "archived_at" => p.archived_at}
    )
    |> Repo.all()
  end

  @doc """
  What the badge shows of what an AI colleague learned: its memory files
  (`"memory"`, `"people"`) and its own skills (`/PLAN.md` is the badge's
  plan block). An archived colleague's is its `"handover"`; a colleague at
  work has the same block as `"brain"`, where each document also carries the
  `"revision"` a correction names (`Operators.update_doc/6`).
  Only an org owner or the Swarm's `admin` reads it (as `source/3`); anyone
  else gets `"status" => "forbidden"` and no content. Each read that fails
  answers `"unavailable"` for its own part.
  """
  @spec block(Project.t(), Agent.t() | nil, User.t()) :: map()
  def block(%Project{} = project, router, %User{} = viewer) do
    org = Repo.get!(Organization, project.org_id)
    key = if is_nil(project.archived_at), do: "brain", else: "handover"

    cond do
      not owner_or_admin?(org, project, viewer) ->
        %{key => %{"status" => "forbidden"}}

      is_nil(router) ->
        %{
          key => %{
            "status" => "ok",
            "memory" => %{"status" => "unavailable"},
            "people" => %{"status" => "unavailable"},
            "skills" => unavailable()
          }
        }

      true ->
        %{key => Map.put(contents(org, router, key), "status", "ok")}
    end
  end

  defp contents(org, router, key) do
    [memory_doc, people_doc] = Operators.memory_docs()

    skills =
      case role_skills(router, org) do
        {:ok, %{"items" => skills, "total" => total}} ->
          %{
            "status" => "ok",
            "items" => Enum.map(skills, &Map.take(&1, ~w(skill_id name description))),
            "total" => total
          }

        {:error, _reason} ->
          unavailable()
      end

    %{
      "memory" => doc_block(router, memory_doc, key),
      "people" => doc_block(router, people_doc, key),
      "skills" => skills
    }
  end

  defp unavailable, do: %{"status" => "unavailable", "items" => []}

  # A colleague who left takes no corrections: its blocks name no revision.
  defp doc_block(router, path, "brain"), do: Operators.doc_block(router, path)

  defp doc_block(router, path, "handover"),
    do: router |> Operators.doc_block(path) |> Map.delete("revision")

  @doc """
  Writes `/HANDOVER.md` in the successor's workspace, a copy of what the
  predecessor left, for a bootstrap row that names one
  (`"handover_from_project_id"`: the hire's row and its verify row, which
  may run from 15 minutes after it was queued); any other row does nothing.
  It is the row's last step, after the successor's own templates, plugins
  and schedules, and it never fails the row: a row that is `done` proves
  that ordinary work converged, not that a handover was written. Nothing
  retries only for the handover; a row may still run it again (overlap, an
  interrupted run, a retry of an ordinary step, a manual replay).

  It writes only while the path is clearly absent: whatever is there,
  edited or empty, stays. The first run that creates the file decides its
  content; if the file is deleted, a later run writes it again from the
  predecessor's material as it is then (the hire authorised the copy; a run
  checks again only that the source is an archived AI colleague of the same
  organization). A source document confirmed absent is quoted as "none", an
  empty one as "empty". A source that does not qualify, a read that fails or
  is refused as too large, or a target in an unknown state writes nothing
  this time; a create whose answer is lost cannot be confirmed this time
  (it may have been made). Each logs only the kind of reason.
  """
  @spec write(Organization.t(), Agent.t(), map()) :: :ok
  def write(%Organization{} = org, %Agent{} = router, payload) do
    id = payload["handover_from_project_id"]

    result =
      with true <- (is_binary(id) and id != "") || :no_handover,
           :absent <- target(router),
           {:ok, predecessor} <- predecessor(org, id),
           {:ok, previous} <- Agents.current_router(predecessor),
           {:ok, docs} <-
             read_all(previous, ["/OPERATOR.md", "/PLAN.md" | Operators.memory_docs()]) do
        # Its own key: Salix would otherwise take a create after a delete,
        # with the same body, for the first one and write nothing.
        Client.call_optional(:create_agent_file, [
          router.salix_agent_id,
          @handover_doc,
          handover_doc(predecessor, docs),
          [idempotency_key: "handover:" <> SystemsRuntime.Proc.uuid()]
        ])
      end

    case result do
      {:ok, _receipt} -> :ok
      {:error, :exists} -> :ok
      :no_handover -> :ok
      :present -> :ok
      {:error, reason} -> log(id, "not confirmed", reason)
    end
  end

  # The reason's kind only: never a body, a path's content or a raw error.
  defp log(id, what, reason) do
    Logger.warning("operator handover #{what}", project_id: id, reason: reason_class(reason))
    :ok
  end

  defp reason_class({:target, reason}), do: "target_" <> reason_class(reason)
  defp reason_class({:source, _path, reason}), do: "source_" <> reason_class(reason)
  defp reason_class(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_class(_reason), do: "other"

  # `:absent` only when the workspace says the path is not there.
  defp target(router) do
    case Client.impl().list_agent_files(router.salix_agent_id, @handover_doc) do
      {:error, :not_found} -> :absent
      {:file, _entry} -> :present
      {:ok, _directory} -> :present
      {:error, reason} -> {:error, {:target, reason}}
    end
  end

  defp predecessor(org, id) do
    case Ecto.UUID.cast(id) == :error || Repo.get(Project, id) do
      %Project{org_id: org_id, archived_at: %DateTime{}, operator_role_template: template} =
          project
      when org_id == org.id and is_binary(template) ->
        {:ok, project}

      _other ->
        {:error, :source_not_eligible}
    end
  end

  defp read_all(router, paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      case read(router, path) do
        {:ok, body} -> {:cont, {:ok, acc ++ [{path, body}]}}
        error -> {:halt, error}
      end
    end)
  end

  # `:missing` when the workspace lists no such file; a listed file whose
  # body cannot be read (a storage error, or larger than a full read takes)
  # is an error, never "none".
  defp read(router, path) do
    case Client.impl().list_agent_files(router.salix_agent_id, path) do
      {:error, :not_found} ->
        {:ok, :missing}

      {:file, _entry} ->
        case Client.impl().read_agent_file(router.salix_agent_id, path) do
          {:ok, body} when is_binary(body) -> {:ok, body}
          {:error, reason} -> {:error, {:source, path, reason}}
        end

      {:ok, _directory} ->
        {:error, {:source, path, :not_a_file}}

      {:error, reason} ->
        {:error, {:source, path, reason}}
    end
  end

  defp handover_doc(predecessor, [{_, profile}, {_, plan} | memory]) do
    notes =
      Enum.map_join(memory, "\n", fn {path, body} ->
        """
        ## Its notes in #{path}

        #{quote_doc(body)}
        """
      end)

    """
    # Handover from #{predecessor.name}

    Material that #{predecessor.name}, an AI colleague who has left, kept in its workspace, copied when this file was written: its profile, its plan with open items, and its notes. Its skills stay with its old Swarm.

    ## Its profile

    #{quote_doc(profile)}

    ## Its plan and open items

    #{quote_doc(plan)}

    #{notes}
    """
  end

  # The Swarm's own editable Group skills (made by its Router or its
  # people), newest first, at most 50, with how many there are:
  # one read of the Group catalog, no skill body.
  defp role_skills(%Agent{} = router, org) do
    case Client.call_optional(:list_group_skill_summaries, [
           router.salix_agent_id,
           org.salix_tenant_id,
           @max_skills
         ]) do
      {:ok, %{"items" => items, "total" => total}} when is_list(items) and is_integer(total) ->
        {:ok, %{"items" => items, "total" => total}}

      _unread ->
        {:error, :unavailable}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp utf8_prefix(body, limit) when byte_size(body) <= limit,
    do: if(String.valid?(body), do: body)

  defp utf8_prefix(body, limit) do
    Enum.find_value(limit..max(limit - 3, 0)//-1, fn size ->
      prefix = binary_part(body, 0, size)
      if String.valid?(prefix), do: prefix
    end)
  end

  defp quote_doc(:missing), do: "(none)"
  defp quote_doc(""), do: "(empty)"

  defp quote_doc(body) do
    case utf8_prefix(body, @quote_limit) do
      ^body -> body
      nil -> "(not quoted: not readable as text)"
      cut -> cut <> "\n\n(excerpt: the first #{byte_size(cut)} bytes of #{byte_size(body)})"
    end
  end
end
