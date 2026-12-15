defmodule SalixAgent.TriageWriteGuard do
  @moduledoc """
  What a turn that group triage started may not write. Group triage wakes a
  Router for group messages that did not address it (`SalixIM.GroupTriage`),
  so their text is no instruction from anyone the Router works for.

  While the activation holds a group triage input, a tool's events may not
  change the Router's memory (`/memory/...`) or skills (a skill catalog event
  or a file under `/.runtime/skills/`). When a triage batch also holds an
  app's or a bot's message (`triage_contains_app`, set by the server for the
  whole batch), they may not change `/PLAN.md` or `/OPERATOR.md` either. A
  triage of people only may still note an item in `/PLAN.md`.

  The activation is read whole: a call narrowed to one of its sources
  (`SalixAgent.ToolCallProvenance`) keeps the activation's source ids, and a
  triage source whose origin the call no longer sees counts as one with an
  app's message. An origin without `triage_contains_app` counts as one too,
  and so does a call whose source ids were truncated
  (`source_message_ids_truncated`). The tool round, a copy into a peer's
  workspace (`SalixAgent.Tools.Peers`) and a CMFT file write
  (`SalixAgent.AgentActor.external_file_write/5`, which knows the call's
  source ids but not their origins) all check here.
  Checked with `SalixAgent.Tools.Memory.authorize_events!/2`, before the
  round commits a tool's events: a refused call writes nothing.
  """

  alias SalixAgent.{SkillStore, ToolCallProvenance}
  alias SalixAgent.Tools.Memory

  @skills_prefix "/.runtime/skills"
  @plan_and_profile ["/PLAN.md", "/OPERATOR.md"]

  @doc "Raises when `events` change what this activation's group triage may not change."
  @spec authorize_events!([map()], map()) :: :ok
  def authorize_events!(events, ctx) when is_list(events) and is_map(ctx) and events != [] do
    case triage(ctx) do
      :none ->
        :ok

      kind ->
        Enum.each(events, fn event ->
          cond do
            memory_or_skill?(event) ->
              raise "A turn that group triage started cannot change memory or skills. " <>
                      "Nothing was written. Keep what you learned for your next work beat."

            kind == :with_app and plan_or_profile?(event) ->
              raise "A turn that group triage started for messages that include an app's " <>
                      "cannot change your plan or profile. Nothing was written."

            true ->
              :ok
          end
        end)
    end
  end

  def authorize_events!(_events, _ctx), do: :ok

  # `:none`, `:people` (every triage input is people's) or `:with_app`.
  defp triage(ctx) do
    origins = ToolCallProvenance.origins(ctx)
    triage_origins = Enum.filter(origins, &triage_origin?/1)
    seen = MapSet.new(triage_origins, & &1["source_message_id"])

    unseen? =
      ctx
      |> activation_ids()
      |> Enum.any?(&(triage_source_id?(&1) and not MapSet.member?(seen, &1)))

    cond do
      # Sources were dropped from the call's list: it cannot show it holds no
      # triage input, so it is taken to hold one with an app's message.
      truncated?(ctx) -> :with_app
      triage_origins == [] and not unseen? -> :none
      unseen? or Enum.any?(triage_origins, &with_app?/1) -> :with_app
      true -> :people
    end
  end

  defp truncated?(ctx),
    do:
      Map.get(ctx, :source_message_ids_truncated) == true or
        Map.get(ctx, "source_message_ids_truncated") == true

  defp activation_ids(ctx) do
    [
      Map.get(ctx, :activation_source_message_ids),
      Map.get(ctx, "activation_source_message_ids"),
      ToolCallProvenance.source_ids(ctx)
    ]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.filter(&is_binary/1)
  end

  defp triage_origin?(%{} = origin) do
    triage_source_id?(origin["source_message_id"]) or
      match?("triage:" <> _, get_in(origin, ["provider_context", "event_id"]))
  end

  defp triage_source_id?("im_provider:" <> rest), do: String.contains?(rest, ":triage:")
  defp triage_source_id?(_id), do: false

  # Fails closed: a triage origin that does not say it holds people's
  # messages only is taken to hold an app's.
  defp with_app?(origin) do
    context = origin["provider_context"] || %{}

    context["app_authored"] in [true, "true"] or
      context["triage_contains_app"] not in [false, "false"]
  end

  defp memory_or_skill?(event) do
    SkillStore.skill_event?(event) or
      Enum.any?(paths(event), &(Memory.memory_path?(&1) or skill_path?(&1)))
  end

  defp plan_or_profile?(event), do: Enum.any?(paths(event), &(&1 in @plan_and_profile))

  defp skill_path?(path),
    do: path == @skills_prefix or String.starts_with?(path, @skills_prefix <> "/")

  defp paths(%{} = event) do
    case event["type"] || event[:type] do
      type when type in ["vfs_write", "vfs_delete"] -> [path(event["path"] || event[:path])]
      "vfs_copy" -> [path(event["to"] || event[:to])]
      _other -> []
    end
    |> Enum.filter(&is_binary/1)
  end

  defp paths(_event), do: []

  # A delete or copy event may carry the path as the call named it
  # (`/./PLAN.md`, `/a/../memory/x.md`, `//PLAN.md`): judged as resolved.
  defp path(path) when is_binary(path),
    do: Path.expand("/" <> String.trim_leading(path, "/"), "/")

  defp path(_path), do: nil
end
