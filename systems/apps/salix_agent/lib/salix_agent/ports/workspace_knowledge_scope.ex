defmodule SalixAgent.Ports.WorkspaceKnowledgeScope do
  @moduledoc "Resolves active non-paused, non-operator standard `{project_id, agent_id}` for Router knowledge tools."

  @type scope :: %{project_id: String.t(), agent_id: String.t()}

  @callback resolve_workspace_knowledge_scope(String.t(), String.t(), String.t()) ::
              {:ok, scope()} | :none

  def resolve(tid, gid, aid)
      when is_binary(tid) and tid != "" and is_binary(gid) and gid != "" and is_binary(aid) and
             aid != "" do
    case SalixStore.ReadScope.fetch({:workspace_knowledge_scope, tid, gid, aid}, fn ->
           do_resolve(tid, gid, aid)
         end) do
      {:ok, result} -> result
      _ -> :none
    end
  end

  def resolve(_, _, _), do: :none

  defp do_resolve(tid, gid, aid) do
    with mod when is_atom(mod) and not is_nil(mod) <-
           SystemsRuntime.get_env(:salix_agent, :workspace_knowledge_scope),
         true <-
           Code.ensure_loaded?(mod) and
             function_exported?(mod, :resolve_workspace_knowledge_scope, 3),
         {:ok, %{project_id: p, agent_id: a} = scope}
         when is_binary(p) and p != "" and is_binary(a) and a != "" <-
           mod.resolve_workspace_knowledge_scope(tid, gid, aid) do
      {:ok, {:ok, scope}}
    else
      _ -> {:ok, :none}
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end
