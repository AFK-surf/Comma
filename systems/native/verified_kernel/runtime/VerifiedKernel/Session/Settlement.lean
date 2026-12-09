import VerifiedKernel.Session.Presentation
import VerifiedKernel.Session.Command
import VerifiedKernel.Session.Query.Round
import VerifiedKernel.Session.Query.Materialize

namespace VerifiedKernel.Session.Settlement
open Data
open RoundQuery (valueOf)
open Command (project)

def ready (state : Term) : KernelM Bool := do
  return integerValue (← ReplyQuery.blockingObligationCount state) == 0 &&
    !(← StateQuery.pendingVisibleReply state) &&
    (← StateQuery.materialize state 100) == .tuple [list [], a "false", i 0]

private def successful (result : Term) : Bool :=
  valueOf result "error" != a "true" &&
    ![b "async_running", b "running", b "failed", b "error", b "guidance"].contains (valueOf result "status")

/-- A binding of the reply that may end the activation: its assistant message
after the ACK it was made under, its call, and the outcome of its `end_turn`. -/
private def validBinding (binding : Term) : Bool :=
  let id := binding.get (b "assistant_id")
  let ack := binding.get (b "last_ack_message_id")
  let call := binding.get (b "tool_call_id")
  id.isInteger && ack.isInteger && integerValue id > integerValue ack &&
    call.isBinary && call != b "" && [b "done", b "blocked"].contains (binding.get (b "outcome"))

def isWake (id event : Term) : Bool :=
  event.get (b "type") == b "queue_append" && (event.get (b "payload")).get (b "source_tool_call_id") == id

def withoutWake (events : List Term) (id : Term) : List Term :=
  events.filter (fun event => !isWake id event)

/-- The transcript record of a consumed completion wake: the no-wake runtime
message that materializing the queued item would write, without the queue. -/
def notice (sid wake id : Term) : KernelM Term := do
  let item := wake.put (b "wake") (a "false")
  let payload ← stringify ((← access item (b "payload")).default empty)
  StateQuery.runtimeEvent sid item payload id

/-- The records of the consumed wakes, with message ids from `start`. -/
def notices (sid start : Term) (wakes : List Term) : KernelM (List Term) :=
  wakes.zipIdx.mapM (fun (wake, k) => do notice sid wake (← add start (i k)))

def settled (events : List Term) : Bool :=
  events.any (fun event => [b "terminal_reply_delivered", b "channel_onboarding_settled", b "runtime_failure_reply_settled"].contains
    (event.get (b "kind")))

private def completedRepair (sid : Term) : Term :=
  .map [(b "type", b "visible_reply_repair"), (b "session_id", sid), (b "status", b "completed")]

private def terminalEvents (sid hwm kind details : Term) : List Term :=
  [.map [(b "type", b "session_event"), (b "session_id", sid), (b "kind", kind),
     (b "event", details.put (b "settled_ack_hwm") hwm)],
   .map [(b "type", b "wait_clear"), (b "session_id", sid)],
   .map [(b "type", b "ack"), (b "session_id", sid), (b "last_ack_message_id", hwm)],
   .map [(b "type", b "status"), (b "session_id", sid), (b "status", b "idle")]]

private def text (value : Term) : KernelM String := do
  match ← stringChars value with
  | .binary raw => return String.fromUTF8? raw |>.getD ""
  | _ => return ""

def resolvedAs (sid key outcome : Term) : Term :=
  .map [(b "type", b "provider_reply_obligation_resolved"), (b "session_id", sid),
    (b "obligation_key", key), (b "outcome", outcome)]

/-- The ledger entries a stopped activation leaves: every person and owed card
still open, each with its outcome. -/
def leftEvents (sid : Term) (open_ : List Term) (outcome : Term) : List Term :=
  open_.map (fun entry => resolvedAs sid (entry.get (b "key"))
    (if entry.get (b "kind") == b "task_card" then b "abandoned" else outcome))

/-- What a runaway retirement abandons besides the ledger: an uncommitted
visible reply and its repair. -/
def abandonEvents (sid intent repair : Term) : List Term :=
  (if intent.isMap then [Term.map
    [(b "type", b "visible_reply_aborted"), (b "session_id", sid),
     (b "idempotency_key", obligationValue intent "idempotency_key")]] else []) ++
  (if repair.isMap then [Term.map
    [(b "type", b "visible_reply_repair"), (b "session_id", sid), (b "status", b "aborted")]] else [])

/-- A stopped activation with no person to notify settles locally: nobody of it
has a reply destination, so each is `unreachable`. Owed Task cards are
abandoned. No notification attempt is fabricated. -/
def guardLocalSettlement (state : Term) : KernelM Term := do
  if !(← RoundQuery.guardDispositionPending state) then return nil
  let reason ← RoundQuery.failureReason state
  let people ← RoundQuery.ledgerPeople state
  if people.any (fun entry => !(wrap (entry.get (b "targets"))).isEmpty) then return nil
  let runaway := reason == b "runaway"
  if !runaway && (← StateQuery.pendingVisibleReply state) then return nil
  let hwm ← sub (← field state "next_message_id") (i 1)
  let details := Term.map [(b "failure_reason", reason),
    (b "context_source_message_ids", ← RoundQuery.currentSourceIds state),
    (b "source_message_ids", ← RoundQuery.currentSourceIds state),
    (b "consecutive_unsettled_rounds", ← unsettledCount state),
    (b "unreachable", list (people.map (fun entry => entry.get (b "key")))),
    (b "notification_outcome", b "unavailable"), (b "notification_reason", b "no_destination"),
    (b "outcome", b "blocked")]
  let sid ← field state "session_id"
  let open_ ← ledgerOpen state
  let intent ← field state "visible_reply_intent"
  let repair ← field state "visible_reply_repair"
  let abandon := if runaway then abandonEvents sid intent repair else []
  return list (leftEvents sid open_ (b "unreachable") ++ abandon ++ terminalEvents sid hwm
    (b (if runaway then "runtime_runaway_retired" else "runtime_failure_disposed")) details)

def terminal (state record result : Term) (events : List Term) : KernelM Term := do
  let binding := valueOf record "terminal_reply"
  let onboarding := binding.isMap && binding.get (b "kind") == b "channel_onboarding"
  let terminal := successful result || (onboarding &&
    [b "guidance", b "error", b "failed", b "completed"].contains (valueOf result "status"))
  if !(validBinding binding && terminal && (← RoundQuery.bindingMatches state binding).truthy) then return nil
  let sid ← field state "session_id"
  let call := binding.get (b "tool_call_id")
  let wakes := events.filter (isWake call)
  let kept := withoutWake events call ++ (if onboarding then [completedRepair sid] else [])
  -- The settlement consumes the completion wake, but the completion still
  -- reaches the transcript as a no-wake runtime message. The running
  -- placeholder stays as committed, and the notification it promises arrives.
  let start ← field (← project state kept) "next_message_id"
  let events := kept ++ (← notices sid start wakes)
  let next ← project state events
  if !((← RoundQuery.bindingMatches next binding).truthy && (← ReplyQuery.phase next) == a "clean" &&
    (← ready next) && !(← RoundQuery.replyRunning next).truthy) then return nil
  let hwm ← sub (← field next "next_message_id") (i 1)
  let details := binding.put (b "outcome")
    (if onboarding && !successful result then b "blocked" else binding.get (b "outcome"))
  return list (events ++ terminalEvents sid hwm
    (if onboarding then b "channel_onboarding_settled" else b "terminal_reply_delivered") details)

def onboarding (state : Term) (results events : List Term) (router : Bool) : KernelM Term := do
  let scope ← RoundQuery.onboardingScope state
  if !scope.isMap || !router then return nil
  let source ← RoundQuery.onboardingSourceMessageId state (scope.get (b "source_message_id"))
  if !source.isInteger then return nil
  let next ← project state events
  let nextId ← field next "next_message_id"
  let exhausted := (← StateQuery.modelGuardExhausted next) ||
    integerValue nextId - integerValue source ≥ 24 ||
    (← RoundQuery.onboardingSendCompleted next (← field state "last_ack_message_id")).truthy ||
    results.any (fun result => RoundQuery.onboardingSendTools.contains (valueOf result "name") &&
      ![b "running", b "async_running"].contains (valueOf result "status"))
  if !exhausted || (← RoundQuery.onboardingScope next) != scope || !(← ready next) ||
    (← RoundQuery.replyRunning next).truthy then return nil
  let sid ← field state "session_id"
  let details := Term.map [(b "source_message_id", scope.get (b "source_message_id")),
    (b "context_source_message_ids", scope.get (b "context_source_message_ids")), (b "outcome", b "blocked")]
  return list (events ++ [completedRepair sid] ++
    terminalEvents sid (← sub nextId (i 1)) (b "channel_onboarding_settled") details)

/-- The reservation's commit: each person without a destination resolved
`unreachable`, then the attempt fact. -/
def prepareEvents (sid : Term) (unreachable : List Term) (attempt : Term) : List Term :=
  unreachable.map (fun key => resolvedAs sid key (b "unreachable")) ++
    [.map [(b "type", b "session_event"), (b "session_id", sid), (b "kind", b "runtime_failure_reply_attempted"),
      (b "source", b "internal_runtime"), (b "event", attempt)]]

/-- Reserve the runtime failure notices of a stopped activation: one for each
person with a reply destination, sent to that person's own destination. A
person without one is `unreachable`. The projection survives transcript
compaction; it is not authority for any other destination or a second dispatch. -/
def guardPrepare (state aid : Term) : KernelM Term := do
  if !(← RoundQuery.guardDispositionPending state) then return nil
  let people ← RoundQuery.ledgerPeople state
  let reachable := people.filter (fun entry => !(wrap (entry.get (b "targets"))).isEmpty)
  if reachable.isEmpty then return nil
  let sid ← field state "session_id"
  let reason ← RoundQuery.failureReason state
  let notices ← reachable.zipIdx.mapM (fun (entry, k) => do
    let target := (wrap (entry.get (b "targets"))).headD nil
    return Term.map [(b "key", entry.get (b "key")), (b "reply_target", target),
      (b "tool_call_id", b s!"runtime-failure-reply:{← text sid}:{← text aid}:{k}")])
  let unreachable := (people.filter (fun entry => (wrap (entry.get (b "targets"))).isEmpty)).map
    (fun entry => entry.get (b "key"))
  let billing ← billingFailureReason state
  let attempt := Term.map [(b "kind", b "ledger"), (b "agent_id", ← field state "agent_id"),
    (b "session_id", sid), (b "assistant_id", aid),
    (b "last_ack_message_id", ← field state "last_ack_message_id"),
    (b "context_source_message_ids", ← RoundQuery.currentSourceIds state),
    (b "tool_call_id", b s!"runtime-failure-reply:{← text sid}:{← text aid}"),
    (b "failure_reason", reason), (b "billing_reason", billing), (b "outcome", b "blocked"),
    (b "notices", list notices)]
  return .map [(b "attempt", attempt), (b "events", list (prepareEvents sid unreachable attempt))]

/-- The call ids of the reserved notices. -/
def noticeIds (attempt : Term) : List Term :=
  (wrap (attempt.get (b "notices"))).map (fun notice => notice.get (b "tool_call_id"))

/-- The result among `results` of call `id`, when it completed successfully. -/
def completedResult (results : List Term) (id : Term) : Term :=
  match results.find? (fun result => valueOf result "id" == id) with
  | some result => if valueOf result "status" == b "completed" && successful result then result else nil
  | none => nil

/-- The terminal events of notices that a restart found still running. -/
def cleanupNotices (sid : Term) (stale results : List Term) (now : Term) : List Term :=
  stale.map (fun id =>
    let result := completedResult results id
    Term.map [(b "type", b (if result != nil then "async_tool_call_completed" else "async_tool_call_failed")),
      (b "session_id", sid), (b "tool_call_id", id), (b "result", result),
      (b "error_class", b "runtime_failure_notification_unknown"), (b "completed_at", now)])

/-- A guard ends the open activation's running local calls. -/
def cleanupCancels (sid : Term) (targets results : List Term) (now : Term) : List Term :=
  targets.map (fun id =>
    let result := completedResult results id
    if result != nil then
      Term.map [(b "type", b "async_tool_call_completed"), (b "session_id", sid),
        (b "tool_call_id", id), (b "result", result), (b "completed_at", now)]
    else Term.map [(b "type", b "async_tool_call_cancelled"), (b "session_id", sid),
      (b "tool_call_id", id), (b "cancelled_at", now),
      (b "cancel_reason", b "Runtime guard ended this local execution; external completion and cleanup remain unconfirmed.")])

/-- Restart owns cancellation of the committed attempt's orphaned local work.
The caller excludes live dispatch owners first. Callback records remain present
until their capability request has synchronized its terminal state. -/
def guardCleanupEvents (state args : Term) : KernelM Term := do
  let .tuple [given, now] := args | fail "function_clause"
  let attempt ← field state "runtime_failure_reply"
  if !attempt.isMap || !now.isInteger then return nil
  let sid ← field state "session_id"
  let results := if given.isList then wrap given else if given == nil then [] else [given]
  -- A notice still recorded as running after restart: its delivery is unknown.
  let stale ← (noticeIds attempt).filterM (fun id => do
    let .tuple [.atom "ok", record] ← resolveResult state id | return false
    return valueOf record "status" == b "running")
  let notices := cleanupNotices sid stale results now
  if attempt.get (b "failure_reason") != b "guard" then return list notices
  let targets ← RoundQuery.guardCleanupTargets state
  return list (notices ++ cleanupCancels sid (wrap targets) results now)

private def running (result : Term) : Bool :=
  [b "running", b "async_running"].contains (valueOf result "status")

/-- Complete a committed runtime failure attempt without retrying its sends.
Each delivered notice already answered its person's entry; every other noticed
person is resolved `notified` with an unknown delivery, so each person of the
activation has an outcome before the ACK. The host supplies the actual terminal
results, or none only after excluding their live dependency. New input is never
acknowledged by this failure receipt. -/
def guardSettlement (state : Term) (results events : List Term) : KernelM Term := do
  let binding ← field state "runtime_failure_reply"
  if !validBinding binding || binding.get (b "agent_id") != (← field state "agent_id") ||
      binding.get (b "session_id") != (← field state "session_id") then return nil
  if (binding.get (b "notification_outcome")).isBinary then return nil
  let ids := noticeIds binding
  if results.any (fun result => !ids.contains (valueOf result "id") || running result) then return nil
  let model := binding.get (b "failure_reason") == b "model"
  let runaway := binding.get (b "failure_reason") == b "runaway"
  let sid ← field state "session_id"
  let next ← project state events
  let calls := (← field next "async_tool_calls").default empty
  if ids.any (fun id => (calls.get id).get (b "status") == b "running") then return nil
  let open_ := (← ledgerOpen next).map (fun entry => entry.get (b "key"))
  let noticed := (wrap (binding.get (b "notices"))).map (fun notice => notice.get (b "key"))
  let undelivered := noticed.filter (fun key => open_.contains key)
  let refused := !results.isEmpty && results.all (fun result => valueOf result "status" == b "guidance")
  let resolutions := undelivered.map (fun key => resolvedAs sid key (b "notified"))
  let events := events ++ resolutions
  let next ← project state events
  let intent ← field next "visible_reply_intent"
  let repair ← field next "visible_reply_repair"
  let abandon := if runaway then abandonEvents sid intent repair else []
  let aid := binding.get (b "assistant_id")
  -- Only the stopped activation's own entries: later input keeps its entries.
  let remaining := (← ledgerOpen next).filter (fun entry =>
    match entry.get (b "message_id") with
    | .integer opened => opened ≤ integerValue aid
    | _ => true)
  -- A person with no destination cannot be notified, after a model failure
  -- too: they are `unreachable`, never a silent fence. A model failure keeps
  -- only owed Task cards for its resumption.
  let left := leftEvents sid (if model then Presentation.peopleOf remaining else remaining) (b "unreachable")
  let events := events ++ abandon ++ left
  let next ← project state events
  let owed := (← ledgerOpen next).any (fences (integerValue aid))
  let workRemains := (← RoundQuery.replyRunning next).truthy || owed || (← StateQuery.pendingVisibleReply next)
  if !model && workRemains then return nil
  if integerValue (← field next "last_ack_message_id") ≥ integerValue aid then return list events
  let messages ← StateQuery.properList ((← field next "messages").default (list []))
  -- The notices' own completions are this attempt's tail, not later input.
  let laterInputs := messages.filter (fun message =>
    integerValue (valueOf message "id") > integerValue aid &&
      [b "user", b "runtime", b "assistant"].contains (valueOf message "role") &&
      !ids.contains (valueOf message "source_tool_call_id"))
  let tail := integerValue (← field next "next_message_id") - 1
  -- A compacted later input is no longer provably this attempt's tool tail.
  let tail := if integerValue (← field next "compacted_through") > integerValue aid then integerValue aid else tail
  let hwm := i (laterInputs.foldl (fun high message => min high (integerValue (valueOf message "id") - 1)) tail)
  if integerValue hwm < integerValue aid then return nil
  let notification := if undelivered.isEmpty then b "delivered" else if refused then b "refused" else b "unknown"
  let details := binding.put (b "notification_outcome") notification
    |>.put (b "notification_hwm") hwm
    |>.put (b "undelivered") (list undelivered)
    |>.put (b "outcome") (if notification == b "unknown" then b "failure_unknown" else b "blocked")
    |>.put (b "public_summary") (b "This request could not be completed. Any unconfirmed external effects still require cleanup.")
  let repair := .map [(b "type", b "visible_reply_repair"), (b "session_id", sid),
    (b "status", b "exhausted"), (b "diagnostic_hwm", hwm)]
  let quiet := ids.foldl (fun acc id => withoutWake acc id) events
  if model then
    let receipt := Term.map [(b "type", b "session_event"), (b "session_id", sid),
      (b "kind", b "runtime_failure_reply_settled"), (b "event", details)]
    -- Only the notices' own completed auto-waits can clear here.
    let ownWaits ← ids.filterM (fun id => waitExact next id)
    let ownWait := ownWaits.map (fun id =>
      Term.map [(b "type", b "wait_clear"), (b "session_id", sid), (b "tool_call_id", id)])
    if workRemains then return list (quiet ++ ownWait ++ [receipt,
      .map [(b "type", b "status"), (b "session_id", sid), (b "status", b "idle")]])
    return list (quiet ++ terminalEvents sid hwm (b "runtime_failure_reply_settled") details)
  return list (quiet ++ [repair] ++ terminalEvents sid hwm
    (b (if runaway then "runtime_runaway_retired" else "runtime_failure_reply_settled")) details)

/-- A batch of only refused calls (`guidance`: a malformed call the model can
correct in its next round) neither counts toward the runaway guard nor resets
it. Repeated identical refusals and the per-input round budget still bound it. -/
def batch (state args : Term) : KernelM Term := do
  let .tuple [events, results, track, _unsettled, reset, router] := args | fail "function_clause"
  let events ← asList events
  let results ← asList results
  let guard := if (track.truthy && !(results.all (fun result => result.get (a "status") == b "guidance"))) then
    [reset] else []
  let events := events ++ guard
  let next ← project state events
  let parked := (!guard.isEmpty && (← StateQuery.runawayExhausted next)) || (← StateQuery.repeatedExhausted next) ||
    (← StateQuery.roundBudgetExhausted next)
  let sid ← field state "session_id"
  let events := events ++ (if parked then [.map [(b "type", b "status"),
    (b "session_id", sid), (b "status", b "idle")]] else [])
  let events ← match results with
    | [result] => do
      let terminalEvents ← terminal state result result events
      if terminalEvents != nil then pure terminalEvents
      else pure ((← guardSettlement state [result] events).default (list events))
    | [] => pure (list events)
    | _ => pure ((← guardSettlement state results events).default (list events))
  let events ← asList events
  if settled events then return list events
  return (← onboarding state results events router.truthy).default (list events)

/-- Nothing but the ledger keeps the activation open: no pending visible reply,
no input left to materialize, no reply work running. -/
def quiet (state : Term) : KernelM Bool := do
  return !(← StateQuery.pendingVisibleReply state) &&
    (← StateQuery.materialize state 100) == .tuple [list [], a "false", i 0] &&
    !(← RoundQuery.replyRunning state).truthy

/-- What an interactive Telegram prompt binds to: one person's Telegram entry. -/
private def telegramEntry (entry : Term) : KernelM Term := do
  let origin := entry.get (b "trusted_origin")
  if RoundQuery.textKey origin "provider" != b "telegram" then return nil
  let destination := RoundQuery.textKey origin "provider_context"
  if !(destination.isMap && destination.has (b "connect_id")) then return nil
  let chat := (destination.get (b "chat_id")).default (destination.get (b "channel_id"))
  if chat == nil then return nil
  let text := fun (v : Term) => if v == nil then pure (b "") else stringChars v
  return .map [(b "obligation_key", entry.get (b "key")),
    (b "source_message_ids", (entry.get (b "source_message_ids")).default (list [])),
    (b "source_message_id", RoundQuery.textKey origin "source_message_id"), (b "trusted_origin", origin),
    (b "connect_id", destination.get (b "connect_id")), (b "chat_id", ← stringChars chat),
    (b "message_thread_id", ← text (destination.get (b "message_thread_id"))),
    (b "reply_to_message_id", ← text (destination.get (b "message_id")))]

/-- `TerminalReply.context/4`: the reply scope of one dispatch. A Router may
answer any person of the activation: the scope holds every open entry's reply
operations, and each Telegram entry an interactive prompt can bind to. A Worker
reports to its own Task. A channel welcome keeps its destination binding.
`eligible`: a standalone call that may end the activation once the ledger closes. -/
def replyContext (state args : Term) : KernelM Term := do
  let key := fun (k : String) => RoundQuery.textKey args k
  let origin := key "trusted_origin"
  let router := key "role" == b "router" && key "router_authority" == a "true"
  let settle := key "call_count" == i 1 && (← quiet state)
  let common := [(b "agent_id", key "agent_id"), (b "session_id", ← field state "session_id"),
    (b "context_source_message_ids", key "source_message_ids"),
    (b "assistant_id", key "assistant_id"),
    (b "last_ack_message_id", ← field state "last_ack_message_id")]
  if router then
    let welcome ← RoundQuery.onboardingScope state
    if welcome.isMap then
      let origin := welcome.get (b "trusted_origin")
      let destination := RoundQuery.textKey origin "provider_context"
      let chat := (destination.get (b "chat_id")).default (destination.get (b "channel_id"))
      if destination.isMap && chat != nil then
        return .map ([(b "kind", b "channel_onboarding"),
          (b "connect_id", destination.get (b "connect_id")), (b "chat_id", ← stringChars chat),
          (b "source_message_id", welcome.get (b "source_message_id")), (b "trusted_origin", origin),
          (b "eligible", Term.bool settle)] ++ common)
    let people ← RoundQuery.ledgerPeople state
    let targets := people.flatMap (fun entry => wrap (entry.get (b "targets")))
    let telegram ← people.filterMapM (fun entry => do
      let scope ← telegramEntry entry
      return if scope.isMap then some scope else none)
    if !(targets.isEmpty && telegram.isEmpty) then
      return .map ([(b "kind", b "ledger"), (b "targets", list targets), (b "telegram", list telegram),
        (b "eligible", Term.bool settle)] ++ common)
    let systemHome := RoundQuery.internalSystemReplyTargets origin
    if systemHome != list [] then
      return .map ([(b "kind", b "internal_system"), (b "targets", systemHome),
        (b "eligible", Term.bool settle)] ++ common)
    return nil
  -- A Worker reports to the Task it was given; that report can end its turn.
  let task := RoundQuery.taskReplyTargets origin
  if key "role" == b "worker" && task != list [] then
    return .map ([(b "kind", b "agent_task"), (b "targets", task), (b "eligible", Term.bool settle)] ++ common)
  return nil

def table : OpTable :=
  [("guard_failure_local_settlement", fun state _ => guardLocalSettlement state),
   ("guard_failure_prepare", guardPrepare),
   ("guard_failure_cleanup_targets", fun state _ => RoundQuery.guardCleanupTargets state),
   ("guard_failure_cleanup_events", guardCleanupEvents),
   ("guard_failure_settlement", fun state args => do
     let .tuple [result, events] := args | fail "function_clause"
     guardSettlement state (if result == nil then [] else [result]) (← asList events)),
   ("onboarding_authority_required?", fun state _ => do
     return Term.bool (← RoundQuery.onboardingScope state).isMap),
   ("settle_tool_batch", batch),
   ("terminal_settlement", fun state args => do
     let .tuple [record, result, events] := args | fail "function_clause"
     let events ← asList events
     let terminalEvents ← terminal state record result events
     if terminalEvents != nil then pure terminalEvents
     else
       let settled ← guardSettlement state (if result == nil then [] else [result]) events
       if settled != nil then pure settled
       else
         -- A notice that completes before its siblings wakes nobody: the
         -- runtime's own notice is not input for the model.
         let id := valueOf result "id"
         if result != nil && (noticeIds (← field state "runtime_failure_reply")).contains id then
           pure (list (withoutWake events id))
         else pure nil),
   ("onboarding_settlement", fun state args => do
     let .tuple [results, events, router] := args | fail "function_clause"
     onboarding state (← asList results) (← asList events) router.truthy),
   ("onboarding_async_settlement", fun state args => do
     let .tuple [pending, result, events, router] := args | fail "function_clause"
     let scope ← RoundQuery.onboardingScope state
     if !scope.isMap || valueOf pending "trusted_origin_source_message_ids" != scope.get (b "context_source_message_ids") then return nil
     onboarding state [result] (withoutWake (← asList events) (valueOf pending "tool_call_id")) router.truthy),
   ("settlement_ready?", fun state _ => return Term.bool (← ready state)),
   ("settlement_completed?", fun _ events => return Term.bool (settled (← asList events))),
   ("terminal_reply_context", replyContext)]

end VerifiedKernel.Session.Settlement
