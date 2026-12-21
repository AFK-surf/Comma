defmodule SalixAgent.RouterGuidanceContext do
  @moduledoc """
  Session-level static Router guidance (Task creation contract and Slack source
  rules), shared as the single source of truth between Cloud `ContextProviders`
  and CMFT `CmftContextBundle`.

  Pure function with zero DB or network queries. Cloud Routers receive the
  rendered guidance once per session and once after compaction; Workers receive
  nothing.
  """

  require SalixAgent.InternalSession

  alias SalixAgent.InternalSession

  @provider "router_guidance"

  @task_creation_contract "Current Task creation contract: this replaces older instructions to label Tasks after creation. " <>
                            "When choosing labels for a new Task, call im_api.internal.label.list on demand before creation to read the group's current label IDs and descriptions, select all matching existing labels by description, and include their label_ids in im_api.internal.task.create. " <>
                            "Use [] when none match. Labels are saved with the initial Task; do not call im_api.internal.label.assign after creation for that initial classification. " <>
                            "Task cards are runtime-owned: im_api.internal.task.create publishes them automatically and returns task_card.status (queued, delivered, not_applicable, not_auto_published, manual_required, or failed). Never publish manually when status is queued, delivered, or not_applicable; retry the source provider's post_task_card once in place for the existing conversation_id when failed; follow task_card.next_action once when manual_required; and for not_auto_published, only call post_task_card if the Task serves a pending external Slack thread with known coordinates that requires a card."

  @slack_source_guidance "For Slack messages with a source message or thread timestamp (message_ts or thread_ts; excluding Slack slash commands with neither, which follow their per-message instructions): for a visible Slack reply from that source, read help for im_api.slack.reply_message before first call unless that manual is already visible. Task cards are published automatically by im_api.internal.task.create; never publish manually when task_card.status is queued, delivered, or not_applicable. Retry im_api.slack.post_task_card once in place for the existing conversation_id when status is failed, follow task_card.next_action once without starting a new root when manual_required, and for not_auto_published only publish if the Task serves a pending Slack thread with known coordinates that requires a card. When people in this thread tell you to stop following it or to be quiet (stop watching, shut up, 别跟了, 闭嘴), staying silent is not enough: reply there in one short line that a mention brings you back, then call im_api.slack.leave_thread as your last action in this thread; the runtime then marks your reply as left. For product-authored Triage investigations, execute the Worker's final reply, reaction or silence decision at the authorized source; they do not require a card. Polish the designated public reply in your own established persona and conversational voice before delivery. You may adjust wording, tone and structure. Preserve its conclusions, factual claims, source attribution, links, material caveats and uncertainty. Do not add claims, omit substantive content, expose private evidence or decision reasons, or change reply, reaction or silence. Return new messages or concrete evidence or authorization problems to the same Worker for correction before delivery; do not replace its decision with your own. Images staged from the current Slack trigger are included as native image input. Every other attachment is announced with its VFS path only; read it with fs.read_file, or stage it on a connected runner with env.copy and convert it with env.exec. Report an explicit read or conversion failure instead of pretending you read the file."

  @doc "The provider state key."
  def provider, do: @provider

  @doc """
  `{messages, state}` for the activation about to run. `known` is the provider
  state map the Session adopted last time. Returns `{[], %{}}` for non-Routers.
  """
  def prepare(session, session_config, known) when is_map(session_config) and is_map(known) do
    if router?(session_config) do
      previous = known[@provider] || %{}
      rendered = render_content()

      state =
        %{"digest" => sha256_hex(rendered)}
        |> put_present("compacted_through", compacted_through(session))

      if previous == state do
        {[], state}
      else
        {[payload(rendered)], state}
      end
    else
      {[], %{}}
    end
  end

  def prepare(_session, _session_config, _known), do: {[], %{}}

  @doc """
  Section injected once into the CMFT Router system instructions bundle.
  Returns `nil` for non-Routers.
  """
  def cmft_section(role, _project_ctx) when role in ["router", :router] do
    "## Router Guidance\n\n" <> render_content()
  end

  def cmft_section(_role, _project_ctx), do: nil

  defp render_content, do: @task_creation_contract <> "\n\n" <> @slack_source_guidance

  defp payload(content) do
    %{
      "runtime_message_id" => "router-guidance:" <> SystemsRuntime.Proc.uuid(),
      "runtime_message_type" => "runtime_guidance",
      "content_kind" => "model_context",
      "summary" => "Router guidance updated",
      "content" => content,
      "created_at" => SystemsClock.system_time(:second),
      "source_refs" => %{"providers" => [@provider]}
    }
  end

  defp router?(session_config), do: value(session_config, :role) in ["router", :router]

  defp sha256_hex(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  defp compacted_through(session) when InternalSession.is_session(session),
    do: InternalSession.compacted_through(session)

  defp compacted_through(session) when is_map(session), do: value(session, :compacted_through)
  defp compacted_through(_session), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp value(map, key), do: Map.get(map, key, Map.get(map, to_string(key)))
end
