import VerifiedKernel.Session.Request
import VerifiedKernel.Session.Presentation
import VerifiedKernel.Session.Query.Compaction
import VerifiedKernel.Session.Query.State
import VerifiedKernel.Session.Query.Reply
import VerifiedKernel.Session.HandoverPolicy
import VerifiedKernel.Session.TranscriptCore
import VerifiedKernel.Provider.Error
import VerifiedKernel.Inspect
import Std.Data.HashSet.Basic

/-! # Handover host data

A handover starts a new context generation of the same Session without a model call. The
kernel decides all of it in one step: whether a generation starts now (`HandoverPolicy`), where
the new generation starts (a tool-closed boundary before any unfinished input), and the events
that commit it. The host only passes its volatile facts (`CacheFacts`) and commits the events.

`compaction_prepare {mode, facts}` returns `{:done, result, events}`. `mode` is `:handover`
(or the legacy name `:compact`) or `:clear` when a person asked, and `:maybe_compact` for an
automatic check. `events` is empty, a `session_compact_result` for an explicit request with a
source message id, or a `handover` event first.

Facts (string keys, every one optional): `now_ms`, `cache_ttl_ms`, `cache_touch_ms` with
`cache_touch_generation`, `reread_cost_micros`, `cold_threshold_micros`, `cold_override`,
`cold_enabled`, `evictable_tokens`, `marginal_min_tokens`, `keep_cost_micros`,
`handover_cost_micros`, `context_tokens`, `context_cap`, `profile_id`, `model`, `protocol`, and
`source_message_id`. -/

namespace VerifiedKernel.Session.HandoverHost
open Data
open HandoverPolicy (Reason Call PolicyState CacheFacts Manual)

/-! ## Constants -/

def defaultWindow : Int := 128000
def reasonMaxBytes : Nat := 2048
def truncationSuffix : String := "...[truncated]"

private def seconds : KernelM Term := do
  return i (integerValue (← observe (a "time")) / 1000)

/-! ## Result reasons -/

/-- The longest valid UTF-8 prefix of the first `max` bytes. -/
private def utf8Prefix (raw : ByteArray) (max : Nat) : ByteArray :=
  let rec go : Nat → ByteArray
    | 0 => ByteArray.empty
    | n + 1 => let part := raw.extract 0 (n + 1)
      if part.validateUTF8 then part else go n
  go (Nat.min raw.size max)

def truncateReason (raw : ByteArray) : ByteArray :=
  if raw.size ≤ reasonMaxBytes then raw
  else utf8Prefix raw (reasonMaxBytes - truncationSuffix.utf8ByteSize) ++ truncationSuffix.toUTF8

/-- A reason as result text: text as is, an atom by its name, and any other
term as `inspect(limit: 20)`. -/
def reasonText (reason : Term) : ByteArray :=
  match reason with
  | .binary raw => truncateReason (if raw.validateUTF8 then raw else (Inspect.render reason 50 reasonMaxBytes).toUTF8)
  | .atom name => truncateReason name.toUTF8
  | other => truncateReason (Inspect.render other 20 reasonMaxBytes).toUTF8

/-- `%{"status" => status}` with the reason when there is one. -/
def result (status : String) (reason : Term := nil) : Term :=
  if reason == nil then .map [(b "status", b status)]
  else .map [(b "reason", .binary (reasonText reason)), (b "status", b status)]

/-- The `session_compact_result` event that answers a request with a source message id. -/
def resultEvents (sessionId result source : Term) : KernelM (List Term) := do
  match source with
  | .binary raw =>
    if raw.isEmpty then return []
    let reason := result.get (b "reason")
    let base := [(b "type", b "session_compact_result"), (b "session_id", sessionId),
      (b "source_message_id", source), (b "status", result.get (b "status")), (b "created_at", ← seconds)]
    return [.map (if reason == nil then base else base ++ [(b "reason", reason)])]
  | _ => return []

/-- The context window of a model configuration: a positive `context_tokens`, else 128000. -/
def window (config : Term) : Term :=
  match config.get (b "context_tokens") with
  | .integer n => if n > 0 then i n else i defaultWindow
  | _ => i defaultWindow

/-! ## Decoding the policy inputs -/

/-- The text key, else the atom key. A present `false` is a value, not a miss. -/
@[inline] private def pick (value : Term) (key : String) : Term :=
  if !value.isMap then nil
  else if value.has (b key) then value.get (b key) else value.get (a key)

private def natOf (value : Term) : Option Nat :=
  match value with
  | .integer n => if n ≥ 0 then some n.toNat else none
  | _ => none

private def textOf (value : Term) : Option String :=
  match value with
  | .binary raw => match String.fromUTF8? raw with
    | some s => if s.isEmpty then none else some s
    | none => none
  | .atom name => if name == "nil" || name.isEmpty then none else some name
  | _ => none

private def boolOf (value : Term) : Option Bool :=
  if value == a "true" then some true else if value == a "false" then some false else none

/-- The newest model call of the Session: its newest assistant record that reports prompt
tokens. -/
def lastCall (state : Term) : KernelM (Option Call) := do
  let found ← StateQuery.findFirst (fun message => do
    if (← StateQuery.pick message "role") != b "assistant" then return false
    let tokens ← StateQuery.pick message "input_tokens"
    return tokens.isInteger && integerValue tokens > 0)
    (wrap (← field state "messages")).reverse
  if found == nil then return none
  let generation := (natOf (← StateQuery.pick found "request_summary_sequence")).getD 0
  let createdAt := (natOf (← StateQuery.pick found "created_at")).getD 0
  let tokens := (natOf (← StateQuery.pick found "input_tokens")).getD 0
  let profile := textOf (← StateQuery.pick found "profile_id")
  let model := textOf (← StateQuery.pick found "model")
  let protocol := textOf (← StateQuery.pick found "protocol")
  return some (Call.mk generation (createdAt * 1000) tokens profile model protocol)

/-- `ContextOverflow.pending?/1`: one recovery per rejected transcript watermark, while the
watermark and the generation are unchanged. -/
def overflowPending (state : Term) : KernelM Bool := do
  let marker ← field state "context_overflow_recovery"
  if !marker.isMap || !(marker.has (b "transcript_hwm") && marker.has (b "summary_sequence") &&
      marker.has (b "compacted_through")) then return false
  if ← terminalFailure state then return false
  if ← StateQuery.failuresExhausted state then return false
  let hwm ← sub ((← field state "next_message_id").default (i 0)) (i 1)
  return Term.numericEq (marker.get (b "transcript_hwm")) hwm &&
    Term.numericEq (marker.get (b "summary_sequence")) (← field state "summary_sequence") &&
    Term.numericEq (marker.get (b "compacted_through")) (← field state "compacted_through")

/-- The Session's own facts. -/
def policyState (state : Term) : KernelM PolicyState := do
  let generation := (natOf (← field state "summary_sequence")).getD 0
  -- A visible reply that needs repair keeps its generation: no automatic handover.
  if ← StateQuery.repairRequired state then
    return PolicyState.mk generation none false
  let last ← lastCall state
  let overflow ← overflowPending state
  return PolicyState.mk generation last overflow

/-- The host's facts. A keepalive touch counts only for the generation it touched. -/
def cacheFacts (generation : Nat) (facts : Term) (manual : Option Manual) : CacheFacts :=
  let touch := match natOf (pick facts "cache_touch_generation") with
    | some g => if g = generation then natOf (pick facts "cache_touch_ms") else none
    | none => none
  { nowMs := (natOf (pick facts "now_ms")).getD 0,
    ttlMs := natOf (pick facts "cache_ttl_ms"),
    touchMs := touch,
    cost := natOf (pick facts "reread_cost_micros"),
    threshold := natOf (pick facts "cold_threshold_micros"),
    override := boolOf (pick facts "cold_override"),
    enabled := (boolOf (pick facts "cold_enabled")).getD true,
    window := (natOf (window (.map [(b "context_tokens", pick facts "context_tokens")]))).getD 128000,
    cap := natOf (pick facts "context_cap"),
    profile := textOf (pick facts "profile_id"),
    model := textOf (pick facts "model"),
    protocol := textOf (pick facts "protocol"),
    manual := manual,
    evictableTokens := natOf (pick facts "evictable_tokens"),
    marginalMinTokens := natOf (pick facts "marginal_min_tokens"),
    keepCostMicros := natOf (pick facts "keep_cost_micros"),
    handoverCostMicros := natOf (pick facts "handover_cost_micros") }

/-- The reason a generation starts now, if any. -/
def reasonFor (state facts : Term) (manual : Option Manual) : KernelM (Option Reason) := do
  let s ← policyState state
  return HandoverPolicy.trigger s (cacheFacts s.generation facts manual)

/-- Whether a handover must run before the next round. -/
def required (state facts : Term) : KernelM Bool := do
  return (← reasonFor state facts none).isSome

/-! ## The boundary -/

/-- The earliest message a new generation must keep: input no model call has seen yet
(`freshUserInputStartId`), an assistant whose reply is still pending, or the tool calls a
continuation round still answers. A human request that a model call already saw is not kept
verbatim: inside a long activation it may lie before the cut, and the preamble names it
(`pendingSources`) for the agent to read back. -/
def handoverStartId (state : Term) (messages : List Term) (includeNoWake : Bool := true) : KernelM Term := do
  let freshStart ←
    if includeNoWake then CompactionQuery.freshUserInputStartId state messages
    else CompactionQuery.freshWakeableInputStartId state messages
  let candidates := [freshStart, ← StateQuery.pendingAssistantId state,
    ← CompactionQuery.toolContinuationStartId state messages]
  match candidates.filter (· != nil) with
  | [] => return nil
  | first :: rest => rest.foldlM minimum first

/-- The messages before the earliest boundary that must reach a model round verbatim. -/
def dropUnfinished (state : Term) (messages : List Term) (includeNoWake : Bool := true) : KernelM (List Term) := do
  let start ← handoverStartId state messages includeNoWake
  if start == nil then return messages
  let mut kept : Array Term := #[]
  for message in messages do
    if ← greater start (CompactionQuery.compactionMessageId message) then kept := kept.push message
    else break
  return kept.toList

private def sanitize (messages : List Term) : KernelM (List Term) := do
  asList (← Presentation.sanitizeContext messages)

/-- The whole live window, sanitized. -/
def fencedLive (state : Term) : KernelM (List Term) := do
  sanitize (← asList (← CompactionQuery.liveMessages state))

/-- The live window without the unfinished activation suffix, sanitized. -/
def compactableLive (state : Term) (includeNoWake : Bool := true) : KernelM (List Term) := do
  sanitize (← dropUnfinished state (← asList (← CompactionQuery.liveMessages state)) includeNoWake)

/-- Whether `found` belongs to the Session's current generation and compaction watermark,
matching `StateQuery.observedPromptTokens` (including legacy gen-0 records without `request_*`). -/
private def matchesObservedGeneration (state found : Term) : KernelM Bool := do
  let sequence ← StateQuery.pick found "request_summary_sequence"
  let watermark ← StateQuery.pick found "request_compacted_through"
  let currentSequence := (← field state "summary_sequence").default (i 0)
  let currentWatermark := (← field state "compacted_through").default (i 0)
  return (sequence.isInteger && watermark.isInteger &&
      sequence.numericEq currentSequence && watermark.numericEq currentWatermark) ||
    (sequence == nil && watermark == nil &&
      currentSequence.numericEq (i 0) && currentWatermark.numericEq (i 0))

/-- Where the new generation starts, given an already-projected `full := fencedLive state`:
the greatest message id of the compactable window that ends a tool-closed group of `full`.
No tool call before it has its result after it. `none` when the window has no such boundary. -/
def boundaryFromFull (state : Term) (full : List Term) (includeNoWake : Bool := true) : KernelM (Option Term) := do
  let live ← compactableLive state includeNoWake
  let groups ← CompactionQuery.toolClosedGroups full
  let ends : Std.HashSet Int := groups.foldl (fun acc grp =>
    match grp.getLast? with
    | some last => acc.insert (integerValue (CompactionQuery.compactionMessageId last))
    | none => acc) {}
  let mut found : Option Term := none
  for message in live do
    let id := CompactionQuery.compactionMessageId message
    if id.isInteger && ends.contains (integerValue id) then found := some id
  return found

/-- Where the new generation starts: the greatest message id of the compactable window that
ends a tool-closed group of the whole live window. No tool call before it has its result after
it. `none` when the window has no such boundary. -/
def boundary (state : Term) (includeNoWake : Bool := true) : KernelM (Option Term) := do
  boundaryFromFull state (← fencedLive state) includeNoWake

/-! ## The handover event -/

private def isUser (message : Term) : Bool := CompactionQuery.both message "role" == b "user"

/-- The newest conversations that sent this Session a message, newest first. -/
def recentConversations (messages : List Term) : List Term := Id.run do
  let mut seen : List Term := []
  let mut out : Array Term := #[]
  for message in messages.reverse do
    if out.size ≥ HandoverQuery.recentLimit then break
    if !isUser message then continue
    let id := pick (CompactionQuery.both message "trusted_origin") "conversation_id"
    if !id.isBinary || id == b "" || seen.contains id then continue
    seen := id :: seen
    out := out.push (.map [(b "id", id)])
  return out.toList

/-- The seqs of the user messages of the request still in progress at the boundary. A request is
in progress when the first message after the boundary continues an activation (it is not new user
input or its paired pre-delivery context). Its messages are the newest run of user messages at or
before the boundary. -/
def pendingSources (messages : List Term) (start ackFloor through : Int) : List Term := Id.run do
  let next := messages.find? fun message =>
    let id := integerValue (CompactionQuery.compactionMessageId message)
    let role := CompactionQuery.both message "role"
    id > through && role != b "summary" &&
      !(role == b "user" && CompactionQuery.both message "no_wake" == a "true")
  let floor :=
    match next with
    | none => start
    | some message =>
      if CompactionQuery.both message "role" == b "runtime" then ackFloor else start
  match next with
  | none => return []
  | some message => if isUser message then return []
  let mut out : List Term := []
  for message in messages.reverse do
    let id := integerValue (CompactionQuery.compactionMessageId message)
    if id > through then continue
    if id ≤ floor then break
    if isUser message then
      let seq := CompactionQuery.both message "seq"
      out := (if seq.isInteger then seq else CompactionQuery.compactionMessageId message) :: out
    else if !out.isEmpty then break
  return out

/-- Running background tool calls. -/
def activeAsyncTools (state : Term) : KernelM (List Term) := do
  let calls ← field state "async_tool_calls"
  if !calls.isMap then return []
  return (← entries calls).filterMap fun (key, record) =>
    let status := pick record "status"
    if status == b "running" || status == a "running" then
      some (.map [(b "id", key), (b "name", pick record "tool_name")])
    else none

/-- The frozen preamble metadata and the `handover` event. -/
def handoverEvent (state : Term) (reason : Reason) (clear : Bool) (through : Term) : KernelM Term := do
  let sid ← field state "session_id"
  let generation ← add ((← field state "summary_sequence").default (i 0)) (i 1)
  let covered ← StateQuery.coveredSeq state through
  let previous := state.get (a "handover")
  let before := integerValue ((← field state "compacted_through").default (i 0))
  let ackFloor := max before (integerValue ((← field state "last_ack_message_id").default (i 0)))
  let cut := integerValue through
  let messages := wrap ((← field state "messages").default (list []))
  let earlier := if previous.isMap then integerValue (pick previous "user_message_count") else 0
  let users := (messages.filter fun message =>
    let id := integerValue (CompactionQuery.compactionMessageId message)
    isUser message && id > before && id ≤ cut).length
  let count := earlier + Int.ofNat users
  let wait ← field state "wait"
  let waitFacts ← if wait.isMap then pure (select (← stringify wait) ["reason", "wait_id", "deadline_ms"]) else pure nil
  let tools ← activeAsyncTools state
  let preamble := Term.map [(b "generation", generation), (b "reason", b reason.name),
    (b "mode", b (if clear then "clear" else "afresh")),
    (b "handover_through", through), (b "previous_seq_through", covered),
    (b "user_message_count", i count), (b "long_chat", Term.bool (count > Int.ofNat HandoverQuery.longChat)),
    (b "pending_source_message_ids", list (pendingSources messages before ackFloor cut)),
    (b "recent_conversations", list (recentConversations messages)),
    (b "active_async_tools", list tools), (b "wait", waitFacts)]
  return .map [(b "type", b "handover"), (b "session_id", sid), (b "summary_sequence", generation),
    (b "compacted_through", through), (b "compacted_seq", covered), (b "handover", preamble),
    (b "created_at", ← seconds)]

/-! ## Prepare -/

/-- The last message id of `live`, else the watermark. -/
private def lastId (state : Term) (live : List Term) : KernelM Term := do
  match live.map (fun message => message.get (a "id")) with
  | [] => field state "compacted_through"
  | first :: rest => rest.foldlM maximum first

/-- One handover decision and its events. -/
def prepare (state args : Term) : KernelM Term := do
  let .tuple [mode, facts] := args | fail "function_clause"
  let manual : Option Manual :=
    if mode == a "handover" || mode == a "compact" then some .afresh
    else if mode == a "clear" then some .clear else none
  let source := pick facts "source_message_id"
  let sid ← field state "session_id"
  let done (status : String) (reason : Term) : KernelM Term := do
    let outcome := result status reason
    return .tuple [a "done", outcome, list (← resultEvents sid outcome source)]
  let defaultIncludeNoWake := manual != some .clear
  let live ← compactableLive state defaultIncludeNoWake
  let mut admitted ← CompactionQuery.admission state (.tuple [Term.bool manual.isSome, ← lastId state live])
  let mut includeNoWake := defaultIncludeNoWake
  if admitted == a "no_new_live_messages" && includeNoWake then
    if (← reasonFor state facts manual) == some .overflow then
      let overflowLive ← compactableLive state false
      admitted ← CompactionQuery.admission state (.tuple [Term.bool manual.isSome, ← lastId state overflowLive])
      if admitted == a "ok" then includeNoWake := false
  if admitted != a "ok" then return ← done "noop" admitted
  let some reason ← reasonFor state facts manual | return ← done "noop" (a "below_threshold")
  let watermark := (← field state "compacted_through").default (i 0)
  let mut throughOpt ← boundary state includeNoWake
  if reason == .overflow && includeNoWake then
    let needsFallback ← match throughOpt with
      | none => pure true
      | some t => atMost t watermark
    if needsFallback then
      throughOpt ← boundary state false
  let some through := throughOpt | return ← done "noop" (a "no_tool_closed_boundary")
  if ← atMost through watermark then
    return ← done "noop" (a "no_new_live_messages")
  let event ← handoverEvent state reason (manual == some .clear) through
  let outcome := result "handed_over" (b reason.name)
  return .tuple [a "done", outcome, list (event :: (← resultEvents sid outcome source))]

/-! ## External runtime -/

/-- A Session whose turns run on an external runtime (CMFT) makes no model call here, so the
policy never starts a generation for it and none of its input counts as read. The external
runtime keeps its own context; this Session keeps the turn's provenance, and the host
acknowledges the input each external turn took. Args: `{keep, over}`. The counts are of the
live window as a model reads it (`fencedLive`: `role: "event"` records are not in it, and a cut
moves them with the messages around them). When more than `over` messages of the live window
are acknowledged, a generation starts after the greatest message,
at most the one before the newest `keep` acknowledged, that ends a tool-closed group of the
whole live window. Unacknowledged input, the current turn, stays in the window. Answers the
events: none, or one `handover` event (`external_runtime`, `afresh`). -/
def externalPrepare (state args : Term) : KernelM Term := do
  let .tuple [keepT, overT] := args | fail "function_clause"
  let (some keep, some over) := (natOf keepT, natOf overT) | fail "function_clause"
  if (← field state "status") == a "active" then return list []
  let lastAck := integerValue ((← field state "last_ack_message_id").default (i 0))
  let full ← fencedLive state
  let acked := full.filter fun message =>
    let id := CompactionQuery.compactionMessageId message
    id.isInteger && integerValue id ≤ lastAck
  if acked.length ≤ max over keep then return list []
  let cut := integerValue (CompactionQuery.compactionMessageId (acked.getD (acked.length - keep - 1) nil))
  let groups ← CompactionQuery.toolClosedGroups full
  let ends : Std.HashSet Int := groups.foldl (fun acc grp =>
    match grp.getLast? with
    | some last => acc.insert (integerValue (CompactionQuery.compactionMessageId last))
    | none => acc) {}
  let mut found : Option Term := none
  for message in acked do
    let id := CompactionQuery.compactionMessageId message
    if integerValue id ≤ cut && ends.contains (integerValue id) then found := some id
  let some through := found | return list []
  if ← atMost through ((← field state "compacted_through").default (i 0)) then return list []
  return list [← handoverEvent state .external false through]

/-! ## Results outside a handover -/

/-- `{result, events}` of a request that settles without running: a noop or a
hard failure bound to its source message. -/
def settledResultEvents (state args : Term) : KernelM Term := do
  let .tuple [status, reason, source] := args | fail "function_clause"
  let status := match status with
    | .binary raw => (String.fromUTF8? raw).getD ""
    | .atom name => name
    | _ => ""
  let value := result status reason
  return .tuple [value, list (← resultEvents (← field state "session_id") value source)]

/-- The model failure a context overflow ends with when a handover could not
make the request fit. -/
def overflowFailure (reason : Term) : Term :=
  (Provider.Error.base (b "runtime") (b "context_overflow")
    (b "Context remains too large after recovery. Reduce the current input, tool output, or fixed prompt.")).put
    (b "details") (Provider.Error.preview reason)

/-! ## Activation entry -/

/-- How a materialization that runs a round enters its activation. Args:
`{prompt, facts}`, where `facts` are the cache facts. The answer holds:

- `compact`: a handover runs first.
- `args`: the `activate` command arguments: no leading events, no input
  high-water mark, the prompt, and an active round.
- `sequential`: a pending guard disposition runs the activation before any
  model call, so the host cannot start the call beside the activation fence. -/
def activationPlan (state args : Term) : KernelM Term := do
  let .tuple [prompt, facts] := args | fail "function_clause"
  return .map [(b "compact", Term.bool (← required state facts)),
    (b "args", .tuple [list [], nil, prompt, a "true"]),
    (b "sequential", Term.bool (← RoundQuery.guardDispositionPending state))]

/-- The handover reason the policy gives now, or `nil`. For status surfaces. -/
def reasonQuery (state facts : Term) : KernelM Term := do
  match ← reasonFor state facts none with
  | some reason => return b reason.name
  | none => return nil

/-- The newest model call: `%{"generation", "at_ms", "tokens"}`, or `nil`. For status surfaces. -/
def lastCallQuery (state : Term) : KernelM Term := do
  match ← lastCall state with
  | some c => return .map [(b "generation", i c.generation), (b "at_ms", i c.atMs), (b "tokens", i c.tokens)]
  | none => return nil

/-- Single-pass lookup of the newest fenced assistant call with authoritative Lean
`HandoverPolicy.expired` evaluation: returns `%{"tokens", "expired", "generation"}`. -/
def observedCallQuery (state facts : Term) : KernelM Term := do
  let generation := (natOf (← field state "summary_sequence")).getD 0
  let found ← StateQuery.findFirst (fun message => do
    if (← StateQuery.pick message "role") != b "assistant" then return false
    let tokens ← StateQuery.pick message "input_tokens"
    return tokens.isInteger && integerValue tokens > 0)
    (wrap (← field state "messages")).reverse
  if found == nil then
    return .map [(b "tokens", i 0), (b "expired", Term.bool false), (b "generation", i generation)]
  if !(← matchesObservedGeneration state found) then
    return .map [(b "tokens", i 0), (b "expired", Term.bool false), (b "generation", i generation)]
  let tokens := (natOf (← StateQuery.pick found "input_tokens")).getD 0
  let createdAt := (natOf (← StateQuery.pick found "created_at")).getD 0
  let repair ← StateQuery.repairRequired state
  let expired :=
    if repair then false
    else
      let call := HandoverPolicy.Call.mk generation (createdAt * 1000) tokens none none none
      HandoverPolicy.expired (cacheFacts generation facts none) call
  return .map [(b "tokens", i tokens), (b "expired", Term.bool expired), (b "generation", i generation)]

/-- Single-pass four-quadrant partition of the live window against the real handover `boundary`
and the newest fenced model call (`lcid` is the model's output, so `msgId < lcid` was observed
and `msgId >= lcid` was not yet in `observed_tokens`). Returns:
- `has_boundary`: whether a valid tool-closed cut exists after `compacted_through`
- `kept_observed_tokens`: `msgId < lcid` and kept after the cut (or `!hasBoundary`)
- `new_evictable_tokens`: `msgId >= lcid` and cuttable (`hasBoundary && msgId <= through`)
- `new_kept_tokens`: `msgId >= lcid` and kept after the cut (or `!hasBoundary`) -/
def marginalWindowQuery (state : Term) : KernelM Term := do
  let zero := Term.map [
    (b "has_boundary", Term.bool false),
    (b "kept_observed_tokens", i 0),
    (b "new_evictable_tokens", i 0),
    (b "new_kept_tokens", i 0)
  ]
  let found ← StateQuery.findFirst (fun message => do
    if (← StateQuery.pick message "role") != b "assistant" then return false
    let tokens ← StateQuery.pick message "input_tokens"
    return tokens.isInteger && integerValue tokens > 0)
    (wrap (← field state "messages")).reverse
  if found == nil then return zero
  if !(← matchesObservedGeneration state found) then return zero
  let lcid := integerValue (CompactionQuery.compactionMessageId found)
  let compactedThrough := integerValue ((← field state "compacted_through").default (i 0))
  let full ← fencedLive state
  let throughOpt ← boundaryFromFull state full
  let hasBoundary := match throughOpt with
    | some t => integerValue t > compactedThrough
    | none => false
  let through := match throughOpt with
    | some t => integerValue t
    | none => compactedThrough
  let mut keptObservedBytes : Int := 0
  let mut newEvictableBytes : Int := 0
  let mut newKeptBytes : Int := 0
  for msg in full do
    let bytes ← messageBytes msg
    let b := if bytes.isInteger && integerValue bytes > 0 then integerValue bytes else 0
    let msgId := integerValue (CompactionQuery.compactionMessageId msg)
    if msgId < lcid then
      if !hasBoundary || msgId > through then
        keptObservedBytes := keptObservedBytes + b
    else
      if hasBoundary && msgId <= through then
        newEvictableBytes := newEvictableBytes + b
      else
        newKeptBytes := newKeptBytes + b
  return .map [
    (b "has_boundary", Term.bool hasBoundary),
    (b "kept_observed_tokens", i (Int.ofNat (keptObservedBytes.toNat / 4))),
    (b "new_evictable_tokens", i (Int.ofNat (newEvictableBytes.toNat / 4))),
    (b "new_kept_tokens", i (Int.ofNat (newKeptBytes.toNat / 4)))
  ]

/-- Name → operation. -/
def table : OpTable :=
  [("compaction_required?", fun state facts => return Term.bool (← required state facts)),
   ("handover_reason", reasonQuery),
   ("handover_observed_call", observedCallQuery),
   ("handover_marginal_window", fun state _ => marginalWindowQuery state),
   ("last_model_call", fun state _ => lastCallQuery state),
   ("activation_plan", activationPlan),
   ("context_overflow_pending?", fun state _ => return Term.bool (← overflowPending state)),
   ("compaction_window", fun _ config => return window config),
   ("compaction_prepare", prepare),
   ("external_handover", externalPrepare),
   ("compaction_result_events", settledResultEvents),
   ("context_overflow_failure", fun _ reason => return overflowFailure reason)]

end VerifiedKernel.Session.HandoverHost
