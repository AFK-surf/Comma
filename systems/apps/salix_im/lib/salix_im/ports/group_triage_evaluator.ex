defmodule SalixIM.Ports.GroupTriageEvaluator do
  @moduledoc """
  The model call of platform-neutral group triage (`SalixIM.GroupTriage`).

  `request` holds the batch: `provider`, `capabilities`, `chat_name`,
  `in_thread`, `target_message_id`, `messages` (`message_id`, `sender_name`,
  `text`, `sent_at_ms`, optional `reply_to_message_id`, optional
  `directed_elsewhere`), `recent_context`, optional `team_context`, optional
  `team_knowledge` (active shared facts and decisions from the Swarm's
  `triage_context_entries`), `allowed_emoji`, `expression_context` (platform
  standard/custom emojis, observed reactions, and guidance), and `silence_reasons`.
  `identity` is the batch's archive identity (`tenant_id`, `agent_id`,
  `session_id`, `round_id`), which the implementation passes to
  `SalixAgent.LLM.complete/4`.

  The answer is one decision: `%{"kind" => "silence", "reason_code" => _}`,
  `%{"kind" => "reaction", "emoji_type" => _}`, `%{"kind" => "reply",
  "text" => _}` or `%{"kind" => "delegate", "task_title" => _,
  "task_prompt" => _}`, with optional `"context_candidates"` for durable
  `project_fact` / `decision` entries grounded in `source_message_ids`. The
  caller validates it.
  """

  @callback evaluate(request :: map(), identity :: map()) :: {:ok, map()} | {:error, term()}
end
