defmodule SalixVerifiedKernel.Session.Recovery do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect}
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  def outcome(action, checkpoint \\ nil, stage \\ nil, reason \\ nil) do
    %{action: action, checkpoint: checkpoint, stage: stage, reason: reason}
  end

  def observe_session(state, checkpoint) do
    cond do
      StateQuery.pending_visible_reply?(state) ->
        outcome(:continue, "append")

      checkpoint === "append" and Data.field(state, :status) === :idle and
          StateQuery.work_reasons(state) == [] ->
        outcome(:settled)

      checkpoint === "append" and Data.field(state, :status) === :active ->
        outcome(:continue, checkpoint)

      checkpoint in ["append", "authorization"] and StateQuery.has_pending_stable_input?(state) ->
        outcome(:continue, "authorization")

      true ->
        outcome(:continue)
    end
  end

  def failure(_checkpoint, _stage, {:visible_reply_authorization_retry, reason}) do
    outcome(:retry, "authorization", :authorization, reason)
  end

  def failure(checkpoint, _stage, {:visible_reply_pre_llm_error, inner_stage, inner_reason}) do
    failure(checkpoint, inner_stage, inner_reason)
  end

  def failure(nil, stage, reason), do: outcome(:error, nil, stage, reason)
  def failure(checkpoint, stage, reason), do: outcome(:retry, checkpoint, stage, reason)

  def round_failure(_checkpoint, {:visible_reply_authorization_retry, reason}) do
    outcome(:retry, "authorization", :authorization, reason)
  end

  def round_failure(_checkpoint, {:visible_reply_append_retry, reason}) do
    outcome(:retry, "append", :append, reason)
  end

  def round_failure(checkpoint, reason), do: failure(checkpoint, :round_pre_llm, reason)

  def policy({:failure, checkpoint, stage, reason}), do: failure(checkpoint, stage, reason)
  def policy({:round_failure, checkpoint, reason}), do: round_failure(checkpoint, reason)

  def policy({:handoff, _pending, {:visible_reply_authorization_retry, reason}}),
    do: outcome(:retry, "authorization", :llm_handoff, reason)

  def policy({:handoff, _pending, {:visible_reply_append_retry, reason}}),
    do: outcome(:retry, "append", :llm_handoff, reason)

  def policy({:handoff, pending, reason}) do
    if is_map(pending) and is_map(Map.get(pending, :visible_reply_scope)) do
      outcome(:retry, "append", :llm_handoff, {:completion_readback, reason})
    else
      outcome(:continue)
    end
  end

  def policy({:disposition, nil}), do: :interrupted
  def policy({:disposition, _checkpoint}), do: :resume_stable_input
  def policy(_), do: Effect.fail(:function_clause)

  def table do
    [
      {"reconcile", &observe_session/2},
      {"recovery_policy", fn _, args -> policy(args) end}
    ]
  end
end
