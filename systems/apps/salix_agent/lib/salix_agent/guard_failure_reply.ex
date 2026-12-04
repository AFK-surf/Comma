defmodule SalixAgent.GuardFailureReply do
  @moduledoc false

  # The tool context for one runtime failure notice. The kernel's loop reserves
  # one notice per person of the stopped activation and builds its call; the
  # host dispatches each call with the context of the person it goes to.

  alias SalixAgent.InternalSession

  def context(session, config, runtime_context, entry) do
    sources = List.wrap(entry["source_message_ids"])
    origin = entry["trusted_origin"]

    config
    |> Map.merge(%{
      agent_id: InternalSession.agent_id(session),
      session_id: InternalSession.session_id(session),
      source_message_ids: sources,
      trusted_origins: if(is_map(origin), do: [origin], else: []),
      organization_scopes: SalixAgent.OrganizationScopes.of(session, sources),
      triage_scopes: SalixAgent.OrganizationScopes.of(session, sources, "triage_investigation"),
      runtime_kind: :internal,
      llm_tool_envelope: true,
      defer_tool_observations: true,
      billing_context: InternalSession.get(session, :billing_context) || %{},
      visible_reply_phase: runtime_context[:visible_reply_phase] || :clean,
      visible_reply_scope: runtime_context[:visible_reply_scope],
      trace_ctx: runtime_context[:trace_ctx]
    })
    |> SalixAgent.ToolCallProvenance.act_for(origin, List.last(sources))
  end

  @doc "The open ledger entry a notice call goes to."
  def entry(session, call) do
    key = call[:obligation_key] || call["obligation_key"]

    session
    |> InternalSession.query(:ledger_people)
    |> List.wrap()
    |> Enum.find(%{}, &(&1["key"] == key))
  end
end
