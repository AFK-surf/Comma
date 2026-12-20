# Conversations and delivery

Owner serialization, log consumption, and recovery are modeled in `tla/salix` and tested in `salix_im`. This page keeps authority rules and external content contracts.

## Dynamic UI content

A `dynamic_ui` block is a Message value (`version`, `ui_ref`, `path`, `file_name`, `mime_type`, `summary`, `text` fallback); the sender binder supplies `blob_ref`, and callers cannot substitute blob authority. One UI block per Message; HTML and JavaScript stay in the immutable attachment. Tool output creates no visible Message; external providers receive the summary.

## Question cards

A `question` block (Agent only): `prompt`, 2–6 `choices` (`id`, `label`, optional `description`, `reply`, one `recommended`), `multi_select`, `allow_other`, plus a `text` fallback (`fallback_for: "question"`). The answer is a user Message replying to it with a `question_answer` block (`question_message_id`, `choice_ids`, `other`, `skipped`) under `client_request_id` `question-answer:<message_id>`; the first answer wins. Messages remain the sole source of truth; `salix_conversation_question_deciders` and `salix_conversation_threads.pending_question_state` are rebuildable projections gated by `question_state_indexed_seq >= message_tail_seq` (until caught up, `scope="main"` falls back to `applied_scope: "all"` and long question-root thread reads return 503 `question_state_indexing`) ([validation](../../systems/apps/salix_im/lib/salix_im/conversation_question.ex), [client state](../../clients/packages/core/src/chat/model/questionStates.ts)).

## Task milestone content

A `milestone` block carries a one-line `title` (≤ 80 chars); at most 20 per Message, append-only. Milestone-only Messages notify no one, wake no Router, change no status, and stay hidden from transcripts and providers; clients show them only as Task Activity (`view=activity` transcript pages). Stations record them with `chat_post` (`milestones`). Sources: [contract](../../systems/apps/salix_im/lib/salix_im/conversation_milestone.ex), [Activity pages](../../systems/apps/comma_core/lib/comma/task_activity_messages.ex), [client](../../clients/packages/core/src/chat/model/taskActivity.ts), [station tool](../../systems/station/src/tools/chat.ts).

## Authority

- Mutate Conversation facts only through `ConversationServer -> ConversationActor` (also [systems/AGENTS.md](../../systems/AGENTS.md)). Participants are delivery targets, not senders; never persist `participant_count`.
- ParticipantActor owns provider delivery and retry; no global dispatcher bypasses these owners. BFT and Comma own no second execution history.
- Comma keeps its fixed Router `user_chat` binding; setup never creates a replacement Conversation.

## Message and visible reply

Model responses and internal Session records are never public Messages; visible egress needs the explicit reply path and destination authority. Never expose planning, tool results, provider context, or private summaries. Tool results, provider ACKs, appends, and delivery are distinct facts; a retry ledger does not prove exactly-once delivery.

## History and projections

Runtime Session history stays separate from visible history. Input display uses checked sender text, never Agent prompts; captions and names grant no access to runtime paths or provider URLs. Never erase history when a stream ends or mint a new identity to hide a read failure. `events?changes=1` resyncs. Status hints (`working_provider`, `loop_wake`, `working_conversation_ids` ≤ 8, `wait_tool`, `waiting`, `wait_started_at`) carry no source IDs and show only on Home. See [Storage](../storage-search.md) and [Tasks](tasks-background-execution.md).

## Task files

A Task file is a `file` or `image` block with a complete blob ref in a visible Agent Message of a Task.
`salix_task_files` keeps one row per Task file, keyed by the Message sequence and the block index. A download reads the Message again.
The Conversation source transaction writes the rows with their Message, applies a title change, and deletes the rows with the Task.
Reads join the live Conversation row: the files of a deleted Task do not show while its cleanup runs.
Messages of earlier releases get rows from a backfill under the marker `task_files_v1`.
The after-rollout stage `task_files` opens it after core rollout success, when no server of an earlier release appends Messages.
Each Pod drains it with `SalixIM.TaskFilesBackfill`, one page at a time. The marker holds the next position, and one Pod records each page. A Message whose archived body is lost gets no rows and counts in the marker's `skipped`.
Until the marker is `complete`, reads fail with `task_files_indexing` (HTTP 503). On a local stack, `mix salix.task_files.backfill` opens and drains it.
A Task that a station hosts has no rows. A file only in a sandbox, on a Station, or in a VFS is not a Task file. Workers attach deliverables to their report.
The Router lists or finds files with `im_api.internal.list_task_files`, then reads one with `internal.read_conversation` and its `message_id`.
Comma serves `GET /v1/comma/groups/:group_id/task-files` (`conversation_id`, `q`, `cursor`, `limit`) to Group members. A session scoped to one Task reads only that Task's files.
The Task panel's Files section, Drive's read-only Task Files space (one folder per Task) and the command palette read it.
Bounds: a page has at most 200 rows and a search at most 50. Each read is one indexed statement within 500 ms; a search walks one Group's files. A backfill page reads at most 25 Tasks and 500 Messages. The Task panel lists a Task's newest 200 files, Drive the Group's newest 1,000.

## Provider ingress and egress

Provider threads supply context, not ownership. Visible reply repair returns actionable errors, never infinite retries.

## Conversation log consumption

Provider callbacks commit checked input through ConversationServer before acknowledgment. Provider Participants consume the same ordered log; there is no second delivery queue or outbox. Each provider claims an exact receipt before platform I/O and stops after three failed sends (`unknown` when uncertain). History writes may be omitted under saturation but never fail or repeat a successful send. Participant delivery status reports `retired` or `unavailable` for those sources.

### Automatic initialization of existing conversations

The log starts at `log_start_seq`, saved before the first new Message: earlier unprocessed inputs and pending provider output are discarded by owner decision, while Messages, Participants, admitted inputs, and receipts stay. Initialization failure rejects the operation. Repair forward only: an old consumer can replay excluded inputs.
