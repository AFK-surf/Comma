import VerifiedKernel.Session.Query.Repair
import VerifiedKernel.Grapheme
import VerifiedKernel.AgentLoop.Policy
import VerifiedKernel.Provider.Messages

namespace VerifiedKernel.Session.Presentation
open Data
open ReplyQuery (policyValue nonNegInt)
open RepairQuery (stringValue presentString pendingResult failureResult)

def set (data : Term) (key : String) (item : Term) : Term :=
  data.put (if data.has (b key) then b key else a key) item

def drop (data : Term) (keys : List String) : KernelM Term :=
  keys.foldlM (fun data key => do remove (← remove data (a key)) (b key)) data

def flushText (run : ByteArray) (limit : Nat) : ByteArray × Nat :=
  let text := (String.fromUTF8? run).getD ""
  let kept := Grapheme.takeString text limit
  (kept.toUTF8, Grapheme.countString kept)

def takeMixed (raw : ByteArray) : Nat → Nat → Nat → ByteArray → ByteArray → ByteArray
  | 0, _, limit, run, result => result ++ (flushText run limit).1
  | fuel + 1, offset, limit, run, result =>
    if offset ≥ raw.size then result ++ (flushText run limit).1 else
      let first := (raw.data[offset]?.getD 0).toNat
      let width := if first < 128 then 1 else if first < 224 then 2 else if first < 240 then 3 else 4
      let chunk := raw.extract offset (offset + width)
      if chunk.size == width && (String.fromUTF8? chunk).isSome then
        takeMixed raw fuel (offset + width) limit (run ++ chunk) result
      else
        let (kept, count) := flushText run limit
        let result := result ++ kept
        if count ≥ limit then result else
          takeMixed raw fuel (offset + 1) (limit - count - 1) ByteArray.empty (result.push (raw.data[offset]?.getD 0))

def summary (value : Term) : Term :=
  match RepairQuery.presentString value with
  | .binary raw =>
    match String.fromUTF8? raw with
    | some text => b (Grapheme.takeString text 512)
    | none => .binary (takeMixed raw raw.size 0 512 ByteArray.empty ByteArray.empty)
  | _ => nil

def required (phase : Term) : Bool :=
  match phase with | .tuple [.atom "repair_required", _] => true | _ => false

def modelOnly (result : Term) : KernelM Bool := do
  return result.isMap && (← stringValue result "diagnostic_visibility") == b "model_only"

def repairOrigin (result : Term) : KernelM Bool := do
  return result.isMap && (← stringValue result "visible_reply_origin") == b "repair"

def userReportable (result : Term) : KernelM Bool := do
  return result.isMap && (← stringValue result "diagnostic_visibility") == b "user_reportable" &&
    RepairQuery.presentString (policyValue result "public_summary") != nil

def privateResult (result : Term) : KernelM Bool := do
  return (← modelOnly result) || ((← repairOrigin result) && !(← userReportable result))

def label (result : Term) : KernelM Term := do
  let visibility ← stringValue result "diagnostic_visibility"
  let publicSummary := summary (policyValue result "public_summary")
  if visibility == b "user_reportable" && publicSummary != nil then
    return set (set result "diagnostic_visibility" (b "user_reportable")) "public_summary" publicSummary
  let visibility := if ← failureResult result then b "model_only" else b "none"
  drop (set result "diagnostic_visibility" visibility) ["public_summary"]

def repairBudget : KernelM Term := do
  let configured ← observe (.tuple [a "config", a "salix_agent", a "visible_reply_repair_budget", i 2])
  return if configured.isInteger && integerValue configured > 0 then configured else i 2

def failedTransition (attempts : Term) : KernelM Term := do
  let next ← add attempts (i 1)
  let budget ← repairBudget
  return .tuple [if ← atMost budget next then a "exhausted" else a "required", next]

/-- The guidance answer to a model call of `get_runtime_message`, a read-only
`help` manual probe, or a held same-thread follow-up (`queued_followup`). No
action tool failed, so it is not a tool failure: it neither opens repair nor
uses a repair attempt. The runaway guard still counts its round as
non-settling. -/
def runtimeMessageCall (result : Term) : KernelM Bool := do
  if !result.isMap || (← stringValue result "status") != b "guidance" then return false
  let name ← stringValue result "name"
  if name == b VerifiedKernel.Provider.Messages.runtimeToolName || name == b "help" then
    return true
  return (← stringValue result "guidance_reason") == b "queued_followup"

def acceptable (result : Term) : KernelM Bool := do
  if ← pendingResult result then return false
  if (← stringValue result "repair_outcome") == b "contained_scheduled_task_failure" then return true
  if ← userReportable result then return true
  return !(← modelOnly result) && !(← failureResult result)

/-- A runtime failure notice's own result: the notice is the runtime's send,
settled with its stopped activation (`guardSettlement`), and never repaired by
the model, so it neither opens nor uses a repair. -/
def runtimeNoticeResult (result : Term) : KernelM Bool := do
  if !result.isMap then return false
  let prefix_ := "runtime-failure-reply:".toUTF8.toList
  let starts := fun (value : Term) => match value with
    | .binary raw => prefix_.isPrefixOf raw.toList
    | _ => false
  return starts (← stringValue result "id") || starts (← stringValue result "tool_call_id")

def transition (phase : Term) (all : List Term) : KernelM Term := do
  let results ← all.filterM (fun result => return !(← runtimeMessageCall result) && !(← runtimeNoticeResult result))
  if phase == a "clean" then
    let privateResults ← results.mapM privateResult
    return if privateResults.any id then .tuple [a "required", i 0] else a "none"
  let .tuple [.atom "repair_required", attempts] := phase | fail "function_clause"
  if results.isEmpty && !all.isEmpty then return .tuple [a "required", attempts]
  if (← results.mapM pendingResult).any id then return .tuple [a "required", attempts]
  if !results.isEmpty && (← results.mapM acceptable).all id then return a "completed"
  failedTransition attempts

def transitionEvents (transition sessionId hwm : Term) : KernelM (List Term) := do
  if transition == a "none" then return []
  let now := i (integerValue (← observe (a "time")) / 1000)
  let base := Term.map [(b "type", b "visible_reply_repair"), (b "session_id", sessionId), (b "created_at", now)]
  if transition == a "completed" then
    return [base.put (b "status") (b "completed") |>.put (b "completed_at_hwm") hwm]
  let .tuple [kind, attempts] := transition | fail "function_clause"
  let event := base.put (b "attempts") attempts |>.put (b "diagnostic_hwm") hwm
  if kind == a "required" then return [event.put (b "status") (b "required")]
  if kind != a "exhausted" then fail "function_clause"
  let publicSummary := b "I couldn't complete that reply safely. Please try again."
  let .binary sessionBytes ← stringChars sessionId | fail "badarg"
  let .binary hwmBytes ← stringChars hwm | fail "badarg"
  return [event.put (b "status") (b "exhausted") |>.put (b "public_summary") publicSummary,
    .map [(b "type", b "session_event"), (b "session_id", sessionId),
      (b "event_id", .binary ("visible-reply-repair-exhausted:".toUTF8 ++ sessionBytes ++ ":".toUTF8 ++ hwmBytes)),
      (b "kind", b "visible_reply_repair_exhausted"), (b "source", b "internal_runtime"),
      (b "event", .map [(b "issue", b "visible_reply_repair_exhausted"), (b "message", publicSummary)]),
      (b "created_at", now)],
    .map [(b "type", b "ack"), (b "session_id", sessionId), (b "last_ack_message_id", hwm)],
    .map [(b "type", b "status"), (b "session_id", sessionId), (b "status", b "idle")]]

/-- A pure background activation that exhausts visible-reply repair settles
quietly (marking repair `aborted` and logging an internal observability event)
instead of surfacing `visible_reply_repair_exhausted` in the user's Home chat. -/
def backgroundExhaustedEvents (attempts sessionId hwm : Term) : KernelM (List Term) := do
  let now := i (integerValue (← observe (a "time")) / 1000)
  let .binary sessionBytes ← stringChars sessionId | fail "badarg"
  let .binary hwmBytes ← stringChars hwm | fail "badarg"
  return [
    .map [(b "type", b "visible_reply_repair"), (b "session_id", sessionId), (b "created_at", now),
      (b "status", b "aborted"), (b "attempts", attempts), (b "diagnostic_hwm", hwm)],
    .map [(b "type", b "session_event"), (b "session_id", sessionId),
      (b "event_id", .binary ("background-visible-reply-repair-aborted:".toUTF8 ++ sessionBytes ++ ":".toUTF8 ++ hwmBytes)),
      (b "kind", b "background_visible_reply_repair_aborted"), (b "source", b "internal_runtime"),
      (b "event", .map [(b "issue", b "background_visible_reply_repair_aborted"), (b "attempts", attempts)]),
      (b "created_at", now)],
    .map [(b "type", b "ack"), (b "session_id", sessionId), (b "last_ack_message_id", hwm)],
    .map [(b "type", b "status"), (b "session_id", sessionId), (b "status", b "idle")]]

def preserveRequired (facts sessionId attempts diagnostic : Term) : KernelM (List Term) := do
  let hwm ← maximum (← maximum (facts.get (b "next_hwm")) (facts.get (b "repair_diagnostic_hwm"))) (nonNegInt diagnostic)
  let events ← transitionEvents (.tuple [a "required", attempts]) sessionId hwm
  let revision ← add (facts.get (b "repair_revision")) (i 1)
  return events.map (fun event => event.put (b "revision") revision)

def asyncCompletion (state args : Term) : KernelM Term := do
  let .tuple [events, result, diagnostic] := args | fail "function_clause"
  let events ← asList events
  let withoutNotification := events.filter (fun event =>
    !(event.get (b "type") == b "queue_append" && event.get (b "kind") == b "runtime_message"))
  let facts ← RepairQuery.asyncCompletionFacts state result
  if (facts.get (b "exhausted?")).truthy then return list withoutNotification
  let sessionId ← field state "session_id"
  let phase := facts.get (b "phase")
  let hwm := facts.get (b "next_hwm")
  match phase, facts.get (b "scheduled") with
  | .tuple [.atom "repair_required", attempts], .tuple [.atom "scheduled", outcome] =>
    if outcome == a "completed" then
      return list (withoutNotification ++
        [.map [(b "type", b "wait_clear"), (b "session_id", sessionId)]] ++
        (← transitionEvents (a "completed") sessionId hwm) ++
        [.map [(b "type", b "ack"), (b "session_id", sessionId), (b "last_ack_message_id", hwm)],
         .map [(b "type", b "status"), (b "session_id", sessionId), (b "status", b "idle")]])
    return list ((if outcome == a "pending" then withoutNotification else events) ++
      (← preserveRequired facts sessionId attempts diagnostic))
  | .atom "clean", _ =>
    return list (events ++ (← transitionEvents (← transition phase [← label result]) sessionId hwm))
  | .tuple [.atom "repair_required", attempts], .atom "not_scheduled" =>
    let decision ← transition phase [← label result]
    let extra ← if decision == a "completed" then
      transitionEvents decision sessionId (← maximum hwm (nonNegInt diagnostic))
      else preserveRequired facts sessionId attempts diagnostic
    return list (events ++ extra)
  | _, _ => fail "function_clause"

def recoveredCompletion (state args : Term) : KernelM Term := do
  let .tuple [events, results, hwm] := args | fail "function_clause"
  let events ← asList events
  if ← repairExhausted state then
    return list (events.filter (fun event =>
      !(event.get (b "type") == b "queue_append" && event.get (b "kind") == b "runtime_message")))
  let results ← (← asList results).mapM label
  let first :: _ := results | return list events
  let phase ← ReplyQuery.phase state
  if required phase then
    return ← asyncCompletion state (.tuple [list events, first, hwm])
  return list (events ++ (← transitionEvents (← transition phase results) (← field state "session_id") hwm))

def sensitiveFields : List String := ["source_refs", "reason", "failed_tool_calls",
  "pending_external_callback_tool_calls", "failed_llm_call", "input", "output", "error_class",
  "error_message", "guidance_reason", "repair_outcome", "provider_meta"]

/-- The header that marks a private diagnostic in a request. -/
def privateHeader : ByteArray := "[private diagnostic]\n".toUTF8

/-- The request projection of one tool or runtime message. A user-reportable
failure shows only its public summary. A model-only diagnostic keeps its
content behind a header that tells the model it is private. -/
def sanitizePublic (message : Term) : KernelM Term := do
  if !message.isMap || ![b "tool", b "runtime"].contains (← stringValue message "role") then return message
  if ← modelOnly message then
    let .binary content := policyValue message "content" | return message
    if content.extract 0 privateHeader.size == privateHeader then return message
    return set message "content" (.binary (privateHeader ++ content))
  if !(← userReportable message) then return message
  let publicSummary := summary (policyValue message "public_summary")
  let some content ← Json.encode (.map [(b "status", b "error"), (b "public_summary", publicSummary)])
    | fail "invalid_term"
  drop (set (set message "content" (.binary content)) "summary" publicSummary) sensitiveFields

/-- The request projection of messages. Each message is shown as it was
committed, with the public summary or private header above: the projection of
a message reads only that message, so it never changes when later messages or
the reply phase change. -/
def sanitizeContext (messages : List Term) : KernelM Term :=
  return list (← messages.mapM sanitizePublic)

def stampOrigin (result phase : Term) : KernelM Term := do
  if !result.isMap || !required phase then return result
  let result := set result "visible_reply_origin" (b "repair")
  let events := policyValue result "events"
  if !events.isList then return result
  return set result "events" (list ((← asList events).map (fun event =>
    if event.isMap then event.put (b "visible_reply_origin") (b "repair") else event)))

def policy (args : Term) : KernelM Term := do
  let .tuple [operation, args] := args | fail "function_clause"
  if operation == a "valid_response_identity?" then return Term.bool (validResponseIdentity args)
  if operation == a "valid_terminal_scope?" then
    let ids := args.get (b "source_message_ids")
    let conversation := args.get (b "conversation_id")
    let valid := match ids with
      | .list ids => !ids.isEmpty && ids.all (fun id => id.isBinary && id != b "") && uniq ids == ids
      | _ => false
    return Term.bool (args.isMap && conversation.isBinary && conversation != b "" && valid &&
      validResponseIdentity (args.get (b "response_identity")))
  if operation == a "event_phase" then return if required args then b "repair" else b "clean"
  if operation == a "terminal_guidance" then
    let .tuple [result, reason, phase] := args | fail "function_clause"
    let disclose := !required phase
    return result.put (a "content") reason |>.put (a "error") (a "false")
      |>.put (a "error_class") nil |>.put (a "status") (b "guidance")
      |>.put (a "diagnostic_visibility") (if disclose then b "user_reportable" else b "model_only")
      |>.put (a "public_summary") (if disclose then reason else nil)
  if operation == a "repair_budget" then return ← repairBudget
  if operation == a "target_tool" then return ← ReplyQuery.targetTool args
  if operation == a "label_results" then return list (← (← asList args).mapM label)
  if operation == a "stamp_result_origin" then
    let .tuple [result, phase] := args | fail "function_clause"
    return ← stampOrigin result phase
  if operation == a "inherit_result_origin" then
    let .tuple [result, source] := args | fail "function_clause"
    if ← repairOrigin source then return ← stampOrigin result (.tuple [a "repair_required", i 0])
    return result

  if operation == a "pending_origin_patch" then
    return if required args then .map [(a "visible_reply_origin", b "repair")] else empty
  if operation == a "sanitize_activity_calls" then
    let .tuple [calls, phase] := args | fail "function_clause"
    if !required phase then return calls
    return list ((← asList calls).map (fun call => call.put (a "args") empty |>.put (b "args") empty))
  if operation == a "label_result" then return ← label args
  if operation == a "model_only_result?" then return Term.bool (← modelOnly args)
  if operation == a "user_reportable_result?" then return Term.bool (← userReportable args)
  if operation == a "private_result?" then return Term.bool (← privateResult args)
  if operation == a "repair_origin?" then return Term.bool (← repairOrigin args)
  if operation == a "repair_required?" then return Term.bool (required args)
  if operation == a "transition" then
    let .tuple [phase, results] := args | fail "function_clause"
    return ← transition phase (← asList results)
  if operation == a "no_tool_transition" then
    if args == a "clean" then return a "none"
    let .tuple [.atom "repair_required", attempts] := args | fail "function_clause"
    return ← failedTransition attempts
  if operation == a "transition_events" then
    let .tuple [decision, sessionId, hwm] := args | fail "function_clause"
    return list (← transitionEvents decision sessionId hwm)
  if operation == a "sanitize_context" then return ← sanitizeContext (← asList args)
  fail "function_clause"

def containedFailure (results : List Term) : KernelM Bool := do
  let outcomes ← (results.filter Term.isMap).mapM (fun result => stringValue result "repair_outcome")
  let scheduled := outcomes.filter (fun outcome => [b "contained_scheduled_task_failure",
    b "scheduled_task_failure_pending", b "scheduled_task_failure_failed"].contains outcome)
  return !scheduled.isEmpty && scheduled.all (· == b "contained_scheduled_task_failure")

/-- True only when an origin names background work that no person or agent is
waiting on: a Router Loop or schedule run, or an internal `system` handoff (a
proactive mail handoff). Everything else fails closed: a person (any external
provider, or `internal` with `user`), an `agent` sender (a Worker's delegation
or report), any `agent_task` conversation (a Worker Task, its Loop wakes and its
scheduled windows report in that Task), `provider_system` app input, and a
missing or malformed origin. -/
def backgroundOrigin (origin : Term) : KernelM Bool := do
  if !origin.isMap then return false
  let provider ← StateQuery.pickText origin "provider"
  let actor ← StateQuery.pickText origin "source_actor_type"
  let kind ← StateQuery.pickText origin "conversation_kind"
  if kind == b "agent_task" then return false
  if provider == b "loop" || provider == b "schedule" then
    return actor == nil || actor == b "" || actor == b "system"
  return provider == b "internal" && actor == b "system"

/-- Every origin a message carries: `trusted_origin` and each `trusted_origins`
entry. A present non-map value stays in the list so that it fails closed. -/
def allOrigins (message : Term) : KernelM (List Term) := do
  let single ← StateQuery.pick message "trusted_origin"
  let many := wrap (← StateQuery.pick message "trusted_origins")
  return (if single == nil then [] else [single]) ++ many

/-- Fail-closed check that the open activation (wakeable messages after
`last_ack_message_id`) is non-empty and every origin of every wakeable message
in it is a background origin. -/
def backgroundOnlyActivation (state : Term) : KernelM Bool := do
  let lastAck := (← field state "last_ack_message_id").default (i 0)
  let wakeable ← (wrap (← field state "messages")).filterM (fun message => do
    let id ← StateQuery.messageId message
    if !(← greater id lastAck) then return false
    let role ← StateQuery.pick message "role"
    if !(role == b "user" || role == b "runtime") then return false
    let noWakeAtom ← access message (a "no_wake")
    let noWakeText ← access message (b "no_wake")
    return noWakeAtom != a "true" && noWakeText != a "true" && noWakeText != b "true")
  if wakeable.isEmpty then return false
  wakeable.allM (fun message => do
    let origins ← allOrigins message
    if origins.isEmpty then return false
    origins.allM backgroundOrigin)

/-- True when the open activation is proven background-only work with no
blocking reply obligations (no person waiting and no Task card owed). -/
def backgroundSilentAllowed (state : Term) : KernelM Bool := do
  let count ← ReplyQuery.blockingObligationCount state
  if integerValue count > 0 then return false
  backgroundOnlyActivation state

/-- A deliberate silent `end_turn` (`outcome: done`, `no_reply: true`, no
carried reply) in a proven background-only activation with no blocking provider
reply obligation delivers nothing to people and cannot leak private
diagnostics, so it settles cleanly instead of exhausting visible-reply repair. -/
def silentBackgroundSettle (state : Term) (silent : Bool) : KernelM Bool := do
  if !silent then return false
  backgroundSilentAllowed state

/-- Emit repair transition events, settling pure-background exhaustion quietly
instead of surfacing `visible_reply_repair_exhausted` in the user's chat. -/
def repairTransition (state decision sessionId hwm : Term) : KernelM (List Term × Bool) := do
  match decision with
  | .tuple [.atom "exhausted", attempts] =>
    if ← backgroundSilentAllowed state then
      return (← backgroundExhaustedEvents attempts sessionId hwm, true)
    else
      return (← transitionEvents decision sessionId hwm, false)
  | _ =>
    return (← transitionEvents decision sessionId hwm, false)

/-- The person entries of an open ledger (not owed Task cards). -/
def peopleOf (open_ : List Term) : List Term :=
  open_.filter (fun entry => obligationValue entry "kind" != b "task_card")

/-- The people a deliberate silence declines: those it names by a source, or
the only one when it names none. With several people and no names it declines
nobody, so each of them is still decided on. -/
def silencedEntries (people named : List Term) : List Term :=
  if named.isEmpty then (if people.length == 1 then people else [])
  else people.filter (fun entry => (wrap (obligationValue entry "source_message_ids")).any (named.contains ·))

/-- A deliberate silence that names some of an entry's requests declines only
those: the entry stays open for the rest (`remainingEntry`). -/
def declinedAs (sid key ids : Term) : Term :=
  .map [(b "type", b "provider_reply_obligation_resolved"), (b "session_id", sid),
    (b "obligation_key", key), (b "outcome", b "declined"), (b "source_message_ids", ids)]

/-- The entries a silence closes whole: every request it names is theirs. -/
def fullyDeclined (named : List Term) (silenced : List Term) : List Term :=
  if named.isEmpty then silenced
  else silenced.filter (fun entry => (wrap (obligationValue entry "source_message_ids")).all (named.contains ·))

/-- The requests of `entry` a silence declines: those it names; all of them
when it names none. -/
def declinedIds (named : List Term) (entry : Term) : Term :=
  let sources := wrap (obligationValue entry "source_message_ids")
  list (if named.isEmpty then sources else sources.filter (named.contains ·))

/-- The outcome `declined` of each request a silence names (the rest of its
entry stays open), then the fact that records the decision: which people the
model deliberately left without a reply. -/
def declinedEvents (sessionId : Term) (named open_ : List Term) : List Term :=
  open_.map (fun entry => declinedAs sessionId (entry.get (b "key")) (declinedIds named entry)) ++
  (if open_.isEmpty then [] else [Term.map [(b "type", b "session_event"), (b "session_id", sessionId),
    (b "kind", b "activation_sources_declined"), (b "source", b "internal_runtime"),
    (b "event", .map [(b "obligation_keys", list (open_.map (fun entry => entry.get (b "key")))),
      (b "source_message_ids", list (open_.flatMap (fun entry => wrap (obligationValue entry "source_message_ids"))))])]])

/-- The model ended the turn `blocked` at `hwm` while people waited. -/
def blockedFact (sessionId hwm : Term) : Term :=
  .map [(b "type", b "session_event"), (b "session_id", sessionId),
    (b "kind", b "turn_blocked"), (b "event", .map [(b "assistant_id", hwm)])]

/-- The guidance an `end_turn` gets while visible-reply repair is still open. -/
def repairGuidance : String :=
  "A private tool failure occurred in this activation, so end_turn cannot settle yet. " ++
  "Do not call end_turn again immediately: first run a clean tool call (retry, inspect, " ++
  "or send a clean user-facing reply without exposing internal diagnostics), then call end_turn once it succeeds."

/-- The guidance an `end_turn` gets while people of the activation still wait. -/
def waitingGuidance : String :=
  "These people in this activation have no reply yet, and no Task carries their request (`waiting`). " ++
  "Ending the turn does not continue their requests later. Reply to each of them (end_turn's reply answers one), " ++
  "or create a Task for a request with im_api.internal.task.create naming its source_message_id. " ++
  "To leave someone deliberately without a reply, end with no_reply: true and name each such person's " ++
  "source_message_id in declined_source_message_ids; a bare no_reply declines only the single person waiting. " ++
  "Use outcome=blocked with a reason when nothing can progress: each of them then gets a runtime notice. " ++
  "A Task card that is owed must be posted."

def outputPreparation (state args : Term) : KernelM Term := do
  let (phase, terminal, silent, named) ← match args with
    | .tuple [phase, terminal] => pure (phase, terminal, false, [])
    | .tuple [phase, terminal, silent] => pure (phase, terminal, silent.truthy, [])
    | .tuple [phase, terminal, silent, named] => pure (phase, terminal, silent.truthy, wrap named)
    | _ => fail "function_clause"
  let repair := required phase
  let silentSettle ← if repair && terminal == b "done" then silentBackgroundSettle state silent
    else pure false
  let blockedByRepair := repair && !silentSettle
  let cards := Int.ofNat (← cardCount state)
  let people := peopleOf (← ledgerOpen state)
  let silenced := if silent then silencedEntries people named else []
  let count := if terminal == b "blocked" then cards
    else cards + Int.ofNat people.length - Int.ofNat (fullyDeclined named silenced).length
  let waiting ← ledgerWaiting state
  let body := if terminal == nil then nil
    else if blockedByRepair then .map [(b "status", b "not_settled"),
      (b "reason", b "repair_required"), (b "guidance", b repairGuidance)]
    else if count > 0 then .map [(b "status", b "not_settled"),
      (b "reason", b "provider_reply_required"), (b "pending_count", i count),
      (b "waiting", waiting), (b "guidance", b waitingGuidance)]
    else if terminal == b "blocked" && !people.isEmpty then .map [(b "status", b "accepted"), (b "outcome", terminal),
      (b "notice", b "Each person still waiting gets a runtime notice that this request could not be completed.")]
    else .map [(b "status", b "accepted"), (b "outcome", terminal)]
  return .tuple [body, list (if blockedByRepair then [] else [a "draft_clear"])]

def finishOutput (state args : Term) : KernelM Term := do
  let .tuple [leading, assistant, hwm, phase, terminal, unsettled] := args | fail "function_clause"
  let sessionId ← field state "session_id"
  let idle := Term.map [(b "type", b "status"), (b "session_id", sessionId), (b "status", b "idle")]
  let base := (← asList leading) ++ [assistant]
  let result := fun events outcome effects onboarding => Term.tuple [a "ok", list events,
    list [.tuple [a "hwm", hwm]], .map [(a "outcome", outcome), (a "effects", list effects),
      (a "onboarding?", Term.bool onboarding)]]
  if !required phase then
    let silent := terminal == a "silent" || (match terminal with | .tuple [.atom "silent", _] => true | _ => false)
    let named := match terminal with | .tuple [_, ids] => wrap ids | _ => []
    let cards := Int.ofNat (← cardCount state)
    let open_ ← ledgerOpen state
    let people := peopleOf open_
    let silenced := if silent then silencedEntries people named else []
    let declined := declinedEvents sessionId named silenced
    -- A blocked turn leaves its people to the runtime notice, one per person.
    if terminal == a "blocked" && !people.isEmpty && cards == 0 then
      return result (base ++ [blockedFact sessionId hwm, idle]) (a "dispose") [] false
    let pending := if terminal == a "blocked" then cards
      else cards + Int.ofNat people.length - Int.ofNat (fullyDeclined named silenced).length
    let rejected := terminal.truthy && pending > 0
    let settled := terminal.truthy && !rejected
    let settlement := if settled then .map [(b "type", b "ack"), (b "session_id", sessionId),
      (b "last_ack_message_id", hwm)] else unsettled
    return result (base ++ declined ++ [settlement, idle]) (if settled then a "completed" else a "check_progress")
      (if rejected then [.tuple [a "report", a "provider_reply_obligation_rejection"]] else []) (!settled)
  if ← silentBackgroundSettle state (terminal == a "silent" ||
      (match terminal with | .tuple [.atom "silent", _] => true | _ => false)) then
    let ack := Term.map [(b "type", b "ack"), (b "session_id", sessionId), (b "last_ack_message_id", hwm)]
    let events := base ++ (← transitionEvents (a "completed") sessionId hwm) ++ [ack, idle]
    return result events (a "completed") [] false
  let decision ← policy (.tuple [a "no_tool_transition", phase])
  let exhausted := match decision with | .tuple [.atom "exhausted", _] => true | _ => false
  let extraPair ← repairTransition state decision sessionId hwm
  let events := base ++ extraPair.1 ++ (if exhausted then [] else [idle])
  let effects := if exhausted && !extraPair.2 then [
      Term.tuple [a "report", b "repair_failed"], .tuple [a "activity", a "llm_failed"], .tuple [a "activity", a "idle"]]
    else if exhausted then [.tuple [a "activity", a "idle"]] else []
  return result events (if exhausted then a "final" else a "round_boundary") effects false

def outputCommitted (state args : Term) : KernelM Term := do
  let .tuple [plan, onboarding] := args | fail "function_clause"
  let outcome := plan.get (a "outcome")
  let outcome ← if onboarding.truthy then pure (a "completed")
    else if outcome == a "check_progress" then
      pure (if ← StateQuery.modelGuardExhausted state then a "park" else a "round_boundary")
    else pure outcome
  return .tuple [outcome, plan.get (a "effects")]

def finishToolBatch (state args : Term) : KernelM Term := do
  let .tuple [events, hwm, wait, checkpoint, results] := args | fail "function_clause"
  let results ← asList results
  let decision ← if checkpoint.truthy then pure checkpoint else transition (← ReplyQuery.phase state) results
  let sessionId ← field state "session_id"
  let events := (← asList events) ++ (← repairTransition state decision sessionId hwm).1
  let idle := Term.map [(b "type", b "status"), (b "session_id", sessionId), (b "status", b "idle")]
  let extra ← if ← containedFailure results then pure [
      .map [(b "type", b "ack"), (b "session_id", sessionId), (b "last_ack_message_id", hwm)], idle]
    else pure (if wait.truthy then [idle] else [])
  return .tuple [a "ok", list (events ++ extra), hwm]

def toolContinuation (_state args : Term) : KernelM Term := do
  let .tuple [park, terminal, async, wait, results, checkpoint] := args | fail "function_clause"
  let exhausted := match checkpoint with | .tuple [.atom "exhausted", _] => true | _ => false
  return a (VerifiedKernel.AgentLoop.Policy.continuation park.truthy terminal.truthy
    (← containedFailure (← asList results)) exhausted async.truthy wait.truthy)

def table : OpTable :=
  [("presentation_policy", fun _ args => policy args), ("async_completion_events", asyncCompletion),
   ("recovered_completion_events", recoveredCompletion),
   ("output_preparation", outputPreparation), ("output_committed", outputCommitted),
   ("finish_output", finishOutput), ("finish_tool_batch", finishToolBatch),
   ("tool_batch_checkpoint", fun state results => do transition (← ReplyQuery.phase state) (← asList results)),
   ("tool_continuation", toolContinuation)]

end VerifiedKernel.Session.Presentation
