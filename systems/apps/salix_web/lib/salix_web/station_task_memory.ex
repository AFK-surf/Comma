defmodule SalixWeb.StationTaskMemory do
  @moduledoc """
  Assembles a bounded UTF-8 snapshot of a team (CFT) Group Router's durable
  memory (`/memory/`) to hand to a `still.fail` (Monoid) station when Comma
  starts a Task there (`task.invite` `start.memory = %{"mode" => "comma", "content" => ...}`).

  Audience and overlay semantics:
    * Only attached for team (CFT) Group connections (no `meta.owner_user_id`).
      Personal Comma `still.fail` devices omit `start.memory` so personal
      `/memory/` is never sent wholesale to a shared team station; the Router
      places only minimal task-specific background in the Task brief.
    * Monoid overlays this `<comma-memory>` snapshot in addition to its own
      local `MEMORY.md` and team skills, rather than replacing them.

  Boundaries:
    * Includes `index.md`, `semantic/{user,agent,people,glossary}.md`, and
      `semantic/environments/*.md`.
    * `/memory/scoped/*` is per-audience memory and is NEVER included.
    * `/memory/episodes/*` is excluded: time-sensitive context belongs in the
      Router's Task brief and daily episodes would churn the station's Prompt
      Cache.
    * Fails open to `""` on any lookup/storage error so a Task launch is never
      blocked; empty snapshots are omitted on the wire.
  """

  alias SalixAgent.AgentWorkspace
  alias SalixStore.Blob

  @max_bytes 16 * 1024
  @scoped_prefix "/memory/scoped/"
  @environments_prefix "/memory/semantic/environments/"
  @priority_paths [
    "/memory/index.md",
    "/memory/semantic/user.md",
    "/memory/semantic/agent.md",
    "/memory/semantic/people.md",
    "/memory/semantic/glossary.md"
  ]

  @doc "Maximum UTF-8 byte budget for the handed-over memory snapshot."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Returns the bounded UTF-8 memory snapshot for `group_id`'s Router agent, or
  `""` when the Group has no Router memory or storage cannot be read.
  """
  @spec snapshot(String.t(), String.t()) :: String.t()
  def snapshot(tenant_id, group_id) when is_binary(group_id) and group_id != "" do
    with {:ok, group} <- SalixIM.GroupDirectory.get_group(group_id),
         router_agent_id when is_binary(router_agent_id) and router_agent_id != "" <-
           group["router_agent_id"] do
      snapshot_for_agent(tenant_id, group_id, router_agent_id)
    else
      _ -> ""
    end
  rescue
    _ -> ""
  end

  def snapshot(_tenant_id, _group_id), do: ""

  @doc false
  @spec snapshot_for_agent(String.t() | nil, String.t(), String.t()) :: String.t()
  def snapshot_for_agent(_tenant_id, group_id, router_agent_id)
      when is_binary(group_id) and is_binary(router_agent_id) and router_agent_id != "" do
    case AgentWorkspace.manifest(router_agent_id) do
      {:ok, vfs} when is_map(vfs) ->
        vfs
        |> candidate_paths()
        |> Enum.reduce_while([], fn path, acc ->
          entry = Map.get(vfs, path)

          if allowed_entry?(entry) do
            case read_entry(router_agent_id, entry) do
              {:ok, body} ->
                trimmed = String.trim(body)

                if trimmed == "" do
                  {:cont, acc}
                else
                  section = "### #{path}\n#{trimmed}"
                  next = acc ++ [section]
                  joined = Enum.join(next, "\n\n")

                  if byte_size(joined) >= @max_bytes do
                    {:halt, [truncate_utf8(joined, @max_bytes)]}
                  else
                    {:cont, next}
                  end
                end

              :error ->
                {:cont, acc}
            end
          else
            {:cont, acc}
          end
        end)
        |> Enum.join("\n\n")
        |> truncate_utf8(@max_bytes)

      _ ->
        ""
    end
  rescue
    _ -> ""
  end

  def snapshot_for_agent(_tenant_id, _group_id, _router_agent_id), do: ""

  defp candidate_paths(vfs) do
    keys = Map.keys(vfs)

    priority =
      Enum.filter(@priority_paths, &Map.has_key?(vfs, &1))

    environments =
      keys
      |> Enum.filter(fn path ->
        String.starts_with?(path, @environments_prefix) and String.ends_with?(path, ".md") and
          not String.starts_with?(path, @scoped_prefix)
      end)
      |> Enum.sort()

    (priority ++ environments)
    |> Enum.uniq()
    |> Enum.reject(&String.starts_with?(&1, @scoped_prefix))
  end

  defp allowed_entry?(%{"ref" => ref}) when is_map(ref), do: true
  defp allowed_entry?(_entry), do: false

  defp read_entry(agent_id, %{"ref" => ref}) do
    case Blob.get(agent_id, ref) do
      {:ok, body} when is_binary(body) ->
        if String.valid?(body), do: {:ok, body}, else: :error

      _ ->
        :error
    end
  end

  defp truncate_utf8(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate_utf8(text, max_bytes) do
    text
    |> binary_part(0, max_bytes)
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
  end
end
