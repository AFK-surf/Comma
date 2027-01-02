defmodule SalixAgent.Ports.WorkspaceKnowledgeScope do
  @moduledoc "Resolves active non-paused, non-operator standard workspace knowledge scopes for Router write/read and Worker read-only access."

  @type scope :: %{project_id: String.t(), agent_id: String.t()}
  @type read_scope :: %{project_id: String.t()}

  @callback resolve_workspace_knowledge_scope(String.t(), String.t(), String.t()) ::
              {:ok, scope()} | :none | {:error, :unavailable}

  @callback resolve_workspace_knowledge_read_scope(String.t(), String.t()) ::
              {:ok, read_scope()} | :none | {:error, :unavailable}

  @callback resolve_workspace_knowledge_group_writer_scope(String.t(), String.t()) ::
              {:ok, scope()} | :none | {:error, :unavailable}

  @optional_callbacks [
    resolve_workspace_knowledge_read_scope: 2,
    resolve_workspace_knowledge_group_writer_scope: 2
  ]

  @spec resolve(term(), term(), term()) :: {:ok, scope()} | :none | {:error, :unavailable}
  def resolve(tid, gid, aid)
      when is_binary(tid) and tid != "" and is_binary(gid) and gid != "" and is_binary(aid) and
             aid != "" do
    case SalixStore.ReadScope.fetch({:workspace_knowledge_scope, tid, gid, aid}, fn ->
           do_resolve(tid, gid, aid)
         end) do
      {:ok, result} -> result
      :error -> {:error, :unavailable}
    end
  end

  def resolve(_, _, _), do: :none

  @spec resolve_read(term(), term()) :: {:ok, read_scope()} | :none | {:error, :unavailable}
  def resolve_read(tid, gid)
      when is_binary(tid) and tid != "" and is_binary(gid) and gid != "" do
    case SalixStore.ReadScope.fetch({:workspace_knowledge_read_scope, tid, gid}, fn ->
           do_resolve_read(tid, gid)
         end) do
      {:ok, result} -> result
      :error -> {:error, :unavailable}
    end
  end

  def resolve_read(_, _), do: :none

  @spec resolve_group_writer(term(), term()) :: {:ok, scope()} | :none | {:error, :unavailable}
  def resolve_group_writer(tid, gid)
      when is_binary(tid) and tid != "" and is_binary(gid) and gid != "" do
    case SalixStore.ReadScope.fetch({:workspace_knowledge_group_writer_scope, tid, gid}, fn ->
           do_resolve_group_writer(tid, gid)
         end) do
      {:ok, result} -> result
      :error -> {:error, :unavailable}
    end
  end

  def resolve_group_writer(_, _), do: :none

  defp do_resolve(tid, gid, aid) do
    with mod when is_atom(mod) and not is_nil(mod) <-
           SystemsRuntime.get_env(:salix_agent, :workspace_knowledge_scope),
         true <-
           Code.ensure_loaded?(mod) and
             function_exported?(mod, :resolve_workspace_knowledge_scope, 3) do
      case mod.resolve_workspace_knowledge_scope(tid, gid, aid) do
        {:ok, %{project_id: p, agent_id: a} = scope}
        when is_binary(p) and p != "" and is_binary(a) and a != "" ->
          {:ok, {:ok, scope}}

        {:error, _} ->
          :error

        _ ->
          {:ok, :none}
      end
    else
      _ -> {:ok, :none}
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp do_resolve_read(tid, gid) do
    with mod when is_atom(mod) and not is_nil(mod) <-
           SystemsRuntime.get_env(:salix_agent, :workspace_knowledge_scope),
         true <-
           Code.ensure_loaded?(mod) and
             function_exported?(mod, :resolve_workspace_knowledge_read_scope, 2) do
      case mod.resolve_workspace_knowledge_read_scope(tid, gid) do
        {:ok, %{project_id: p}} when is_binary(p) and p != "" ->
          {:ok, {:ok, %{project_id: p}}}

        {:error, _} ->
          :error

        _ ->
          {:ok, :none}
      end
    else
      _ -> {:ok, :none}
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp do_resolve_group_writer(tid, gid) do
    with mod when is_atom(mod) and not is_nil(mod) <-
           SystemsRuntime.get_env(:salix_agent, :workspace_knowledge_scope),
         true <-
           Code.ensure_loaded?(mod) and
             function_exported?(mod, :resolve_workspace_knowledge_group_writer_scope, 2) do
      case mod.resolve_workspace_knowledge_group_writer_scope(tid, gid) do
        {:ok, %{project_id: p, agent_id: a} = scope}
        when is_binary(p) and p != "" and is_binary(a) and a != "" ->
          {:ok, {:ok, scope}}

        {:error, _} ->
          :error

        _ ->
          {:ok, :none}
      end
    else
      _ -> {:ok, :none}
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end
