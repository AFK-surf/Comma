defmodule SalixAgent.Tools.CxoTaskSearch do
  @moduledoc """
  CXO global read tools of a `"cxo"` Group: `cxo.search_tasks`,
  `cxo.read_task` and `cxo.list_tasks` over Task conversations, and
  `cxo.search_im_messages` and `cxo.read_im_context` over the Feishu and Lark
  group chats of the Swarm bots.

  A Group carries them only while it is a `"cxo"` Group with
  `cxo_global_read: true` (`enabled?/2`, checked in
  `SalixAgent.ToolDisclosure`). Every call also requires, as `group.*` does
  (`SalixAgent.Tools.GroupSearch.admit_supervisor!/2`), that every request
  of the turn is a current supervisor's of the caller Group who is also an
  Organization owner now (in the Group's `inbound_whitelist.members`, which
  only the CFT owner sync writes on a `"cxo"` Group; `admit_supervisor!/2`
  checks it for every tool of a `"cxo"` Group), unless the turn
  is in an offline Dreaming distillation Task: then CFT admits
  `cxo.list_tasks` inside the run's window and `cxo.read_task`, within the
  run's read budget, while the run and its owner's authority last
  (`SalixAgent.Ports.CxoDreaming.authorize_read/1`; the Task is named by
  the turn's sealed `conversation_id`,
  `SalixAgent.Tools.CxoDreaming.run_conversation/1`).

  Execution dispatches through `SalixAgent.GroupRuntime` to
  `SalixIM.GroupConversationSearch` (`cxo_search/2`, `cxo_read/2`,
  `cxo_list/2`, which are `SalixIM.CxoTaskSearch`, and `cxo_search_im/2`,
  `cxo_read_im/2`, which are `SalixIM.CxoImMirrorSearch`). Those modules
  check the flag and the CXO global read targets again on each call and cut
  every answer at each target's `visible_from`.
  """

  alias SalixAgent.{GroupContext, GroupRuntime}
  alias SalixAgent.Ports.CxoDreaming
  alias SalixAgent.Tools.{AsyncPolicy, GroupSearch}

  @auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()
  @read_opts [safety: "read"]

  @spec defs() :: [{String.t(), String.t(), (map(), map() -> term()), pos_integer(), keyword()}]
  def defs do
    [
      {"cxo.search_tasks",
       "Search the Task conversations of every Agent Swarm and Team Workspace of this organization that the CXO global read covers. " <>
         "Only content from the time each became visible is searched. Returns hits with hit_id, group_id, group_name, snippet and timestamp; " <>
         "pass hit_id to cxo.read_task. Only this group's supervisors may ask for it.",
       &__MODULE__.search_tasks/2, @auto_wait_seconds, @read_opts},
      {"cxo.read_task",
       "Read a bounded window of visible messages of one Task for a hit_id returned by cxo.search_tasks or cxo.list_tasks, re-verifying the CXO global read.",
       &__MODULE__.read_task/2, @auto_wait_seconds, @read_opts},
      {"cxo.list_tasks",
       "List, one page at a time, the Tasks covered by the CXO global read that have messages in a time window [since, until). " <>
         "Pass next_cursor with the same window for the next page. Each Task has a hit_id for cxo.read_task.",
       &__MODULE__.list_tasks/2, @auto_wait_seconds, @read_opts},
      {"cxo.search_im_messages",
       "Search the Feishu and Lark group chats of the bots of every Agent Swarm of this organization that the CXO global read covers. " <>
         "Private chats are not searched, and only messages from the time each Swarm became visible. " <>
         "Returns hits with hit_id, group_id, group_name, source, chat_id, snippet and timestamp; pass hit_id to cxo.read_im_context. " <>
         "Only this group's supervisors may ask for it.", &__MODULE__.search_im_messages/2,
       @auto_wait_seconds, @read_opts},
      {"cxo.read_im_context",
       "Read a bounded window of visible messages of one group chat around a hit_id returned by cxo.search_im_messages, re-verifying the CXO global read.",
       &__MODULE__.read_im_context/2, @auto_wait_seconds, @read_opts}
    ]
  end

  @doc """
  Whether `group_id` is a `"cxo"` Group with `cxo_global_read: true`. False
  when no `GroupContext` is wired or the record cannot be read.
  """
  @spec enabled?(term(), term()) :: boolean()
  def enabled?(tenant, group) when is_binary(tenant) and is_binary(group) do
    tenant = String.trim(tenant)
    group = String.trim(group)

    with false <- is_nil(SystemsRuntime.get_env(:salix_agent, :group_context_mod)),
         true <- tenant != "" and group != "",
         {:ok, %{"project_kind" => "cxo", "cxo_global_read" => true}} <-
           GroupContext.get(group, tenant) do
      true
    else
      _ -> false
    end
  end

  def enabled?(_tenant, _group), do: false

  @doc false
  def search_tasks(args, ctx) when is_map(args) and is_map(ctx) do
    if arg(args, "query") == "", do: raise("'query' is required")
    run("cxo.search_tasks", :cxo_search, args, ctx)
  end

  @doc false
  def read_task(args, ctx) when is_map(args) and is_map(ctx) do
    if arg(args, "hit_id") == "", do: raise("'hit_id' is required")
    run("cxo.read_task", :cxo_read, args, ctx)
  end

  @doc false
  def list_tasks(args, ctx) when is_map(args) and is_map(ctx) do
    if arg(args, "since") == "" or arg(args, "until") == "",
      do: raise("'since' and 'until' are required")

    run("cxo.list_tasks", :cxo_list, args, ctx)
  end

  @doc false
  def search_im_messages(args, ctx) when is_map(args) and is_map(ctx) do
    if arg(args, "query") == "", do: raise("'query' is required")
    run("cxo.search_im_messages", :cxo_search_im, args, ctx)
  end

  @doc false
  def read_im_context(args, ctx) when is_map(args) and is_map(ctx) do
    if arg(args, "hit_id") == "", do: raise("'hit_id' is required")
    run("cxo.read_im_context", :cxo_read_im, args, ctx)
  end

  defp run(tool, command, args, ctx) do
    admit!(tool, args, ctx)

    case GroupRuntime.call(
           ctx.agent_id,
           :group_conversation_search_mod,
           :group_search_not_configured,
           command,
           [args]
         ) do
      {:ok, payload} -> Jason.encode!(payload)
      {:error, reason} -> raise format_error(tool, reason)
    end
  end

  # A distillation Task's call is admitted by its run; any other turn needs
  # its supervisors. A search, or a call outside a distillation Task, goes
  # the supervisor way.
  defp admit!(tool, args, ctx) do
    case SalixAgent.Tools.CxoDreaming.run_conversation(ctx) do
      nil ->
        GroupSearch.admit_supervisor!(tool, ctx)

      conversation_id ->
        request = %{
          "tenant_id" => ctx_text(ctx, :tenant_id),
          "group_id" => ctx_text(ctx, :group_id),
          "conversation_id" => conversation_id,
          "tool" => tool,
          "since" => arg(args, "since"),
          "until" => arg(args, "until")
        }

        case CxoDreaming.authorize_read(request) do
          {:ok, _window} ->
            :ok

          {:error, reason} when reason in [:not_a_dreaming_run, :tool_not_allowed] ->
            GroupSearch.admit_supervisor!(tool, ctx)

          {:error, reason} ->
            raise format_error(tool, reason)
        end
    end
  end

  defp ctx_text(ctx, key), do: ctx |> Map.get(key) |> to_string() |> String.trim()

  defp format_error(tool, :outside_window),
    do: "#{tool}: since and until must stay inside this distillation run's window"

  defp format_error(tool, :read_budget_exhausted),
    do: "#{tool}: this distillation run has used all its reads; propose from what you have read"

  defp format_error(tool, :run_expired), do: "#{tool}: this distillation run has ended"

  defp format_error(tool, :org_owner_required),
    do: "#{tool}: this distillation run's owner is no longer an owner of the organization"

  defp format_error(tool, :cxo_global_read_off),
    do: "#{tool} is not available: the CXO global read of this group is off"

  defp format_error(tool, :unauthorized_group),
    do: "#{tool}: the group is not covered by the CXO global read"

  defp format_error(tool, :invalid_hit_id), do: "#{tool}: invalid hit_id"
  defp format_error(tool, :invalid_cursor), do: "#{tool}: invalid cursor for this window"

  defp format_error(tool, :invalid_window),
    do: "#{tool}: since and until must be ISO 8601 times at most 31 days apart, since first"

  defp format_error(tool, :conversation_not_accessible),
    do: "#{tool}: target conversation is not accessible"

  defp format_error(tool, :search_unavailable),
    do: "#{tool} is unavailable: the Task index is not ready; try again later"

  defp format_error(tool, :mirror_unavailable),
    do: "#{tool} is unavailable: the IM message mirror cannot be read now; try again later"

  defp format_error(_tool, :query_required), do: "'query' is required"
  defp format_error(tool, reason), do: "#{tool} failed: #{inspect(reason)}"

  defp arg(args, key) do
    args
    |> Map.get(key, Map.get(args, String.to_atom(key), ""))
    |> to_string()
    |> String.trim()
  end
end
