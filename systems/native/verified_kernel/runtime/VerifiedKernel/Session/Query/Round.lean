import VerifiedKernel.Session.Ops
import VerifiedKernel.Session.Kernel
import VerifiedKernel.Session.ProviderReplies
import VerifiedKernel.Session.Query.StateCore
import VerifiedKernel.Session.Query.Reply

/-! Queries ported from SalixAgent.Round, InternalSessionActor, SessionToolExecution, TerminalReply, and AgentControl. See the README query catalog. -/

namespace VerifiedKernel.Session.RoundQuery
open Data

/-! ## Field readers

The source modules read a field in four different ways and each distinction is
observable, so each reader is named after the Elixir function it mirrors. -/

/-- `Map.get(map, :key, Map.get(map, "key"))`: a present atom key answers even
with `nil` or `false`. `TerminalReply.value/2` and `ToolCallProvenance.value/2`. -/
@[inline] def valueOf (value : Term) (key : String) : Term :=
  if value.isMap then
    (if value.has (a key) then value.get (a key) else value.get (b key))
  else nil

/-- `Map.get(map, :key) || Map.get(map, "key")`: atom key under Elixir truthiness.
`Round.current_turn_source/2` and `PhaseTelemetry.field/2`. -/
@[inline] def atomFirst (value : Term) (key : String) : Term :=
  (value.get (a key)).default (value.get (b key))

/-- `map["key"]` through Access: the string key only. -/
@[inline] def textKey (value : Term) (key : String) : Term :=
  if value.isMap then value.get (b key) else nil

/-- `map[:key]` through Access: the atom key only. -/
@[inline] def atomKey (value : Term) (key : String) : Term :=
  if value.isMap then value.get (a key) else nil

/-- `ToolCallProvenance.present?/1`: a binary whose trim is not empty. -/
def presentId (value : Term) : Bool :=
  match value with | .binary raw => !(trim raw).isEmpty | _ => false

/-- `ToolCallProvenance.normalize_ids/1`. -/
def normalizeIds (value : Term) : List Term :=
  uniq ((wrap value).filter presentId)

private def anyM (f : Term → KernelM Bool) : List Term → KernelM Bool
  | [] => pure false
  | x :: xs => do if ← f x then pure true else anyM f xs

private def allM (f : Term → KernelM Bool) : List Term → KernelM Bool
  | [] => pure true
  | x :: xs => do if ← f x then allM f xs else pure false

private def lastAckOf (state : Term) : KernelM Term := do
  return (← field state "last_ack_message_id").default (i 0)

/-! ## `SalixAgent.Round` -/

/-- `Round.fresh_wakeable_input?/2`: a committed wakeable message at or past the
request's own next-id snapshot. Reads run through `Access`, so only atom keys. -/
def freshWakeableInput (state snapshot : Term) : KernelM Term := do
  let messages ← field state "messages"
  return Term.bool (← StateQuery.enumAny messages (fun message => do
    let id := (← access message (a "id")).default (i 0)
    if !(← atMost snapshot id) then return false
    let role ← access message (a "role")
    if !(role == b "user" || role == b "runtime") then return false
    return (← access message (a "no_wake")) != a "true"))

/-- `ToolCallProvenance.origins/1` over one message envelope. -/
def messageOriginList (message : Term) : List Term :=
  match valueOf message "trusted_origins" with
  | .list (x :: xs) => (x :: xs).filter Term.isMap
  | _ => (wrap (valueOf message "trusted_origin")).filter Term.isMap

/-- `ToolCallProvenance.message_origins/2`. -/
def messageOrigins (message : Term) (sources : List Term) : List Term :=
  let member := fun (value : Term) => sources.any (· == value)
  match valueOf message "role" with
  | .binary raw =>
    if raw == "user".toUTF8 then
      (if member (valueOf message "source_message_id")
        then (wrap (valueOf message "trusted_origin")).filter Term.isMap else [])
    else if raw == "runtime".toUTF8 then
      let inherited := normalizeIds (valueOf message "trusted_origin_source_message_ids")
      if inherited.any member then
        (messageOriginList message).filter (fun origin =>
          let sourceId := textKey origin "source_message_id"
          if presentId sourceId then inherited.any (· == sourceId) && member sourceId
          else true)
      else []
    else []
  | _ => []

/-- `Round.current_turn_trusted_origins/2`. -/
def currentTurnTrustedOrigins (state args : Term) : KernelM Term := do
  let .list (first :: rest) := args | return list []
  let sources := first :: rest
  let messages := wrap (atomFirst state "messages")
  let lastAck := (atomFirst state "last_ack_message_id").default (i 0)
  let collected ← messages.foldlM (fun acc message => do
    let id := (atomFirst message "id").default (i 0)
    if id.isInteger && (← greater id lastAck) then return acc ++ messageOrigins message sources
    return acc) []
  return list (uniq collected)

/-- `GroupSearch` requesters: the ids among `args` that name only `no_wake`
input of the open activation. Such input (a context-only Telegram or API
message, a context note) is staged for whichever ordinary input activates next
and asks nothing itself, so it names no requester. An id that also names a
wakeable input is not context-only. -/
def contextOnlySourceIds (state args : Term) : KernelM Term := do
  let .list sources := args | return list []
  let messages := wrap (atomFirst state "messages")
  let lastAck := (atomFirst state "last_ack_message_id").default (i 0)
  let unacked ← messages.filterM (fun message => do
    let id := (atomFirst message "id").default (i 0)
    if (atomFirst message "role") != b "user" then return false
    if !id.isInteger then return false
    greater id lastAck)
  let quiet := unacked.filter (fun message => atomFirst message "no_wake" == a "true")
  let wakeable := unacked.filter (fun message => atomFirst message "no_wake" != a "true")
  return list (uniq (sources.filter (fun id =>
    quiet.any (fun message => atomFirst message "source_message_id" == id) &&
      !wakeable.any (fun message => atomFirst message "source_message_id" == id))))

/-- `Round.current_turn_source/2`: the input an effect that names none acts on, and
where a reply goes: the last person among this activation's wakeable human sources,
else the last of them, else the last declared id, with the origin that carries it.
An effect that names an input takes that input's origin instead. -/
def currentTurnSource (state args : Term) : KernelM Term := do
  let .list (first :: rest) := args | return .tuple [nil, nil]
  let sources := first :: rest
  let messages := wrap ((atomKey state "messages").default ((textKey state "messages").default (list [])))
  let lastAck := (atomFirst state "last_ack_message_id").default (i 0)
  let wakeable ← messages.filterM (fun message => do
    let id := (atomFirst message "id").default (i 0)
    if (atomFirst message "role") != b "user" then return false
    if !id.isInteger then return false
    if !(← greater id lastAck) then return false
    if (atomFirst message "no_wake") == a "true" then return false
    if !sources.any (· == atomFirst message "source_message_id") then return false
    StateQuery.humanSourceOrigin (atomFirst message "trusted_origin"))
  let people := wakeable.filter (fun message =>
    let actor := textKey (atomFirst message "trusted_origin") "source_actor_type"
    actor == b "provider_user" || actor == b "user")
  let chosen := match people.getLast?.orElse (fun _ => wakeable.getLast?) with
    | some message => atomFirst message "source_message_id"
    | none => nil
  let sourceId := chosen.default (sources.getLast?.getD nil)
  let origins ← currentTurnTrustedOrigins state (list [sourceId])
  return .tuple [sourceId, (← asList origins).head?.getD nil]

/-- `ToolCallProvenance.current_source_ids/1`: the activation's declared ids plus
the ones inherited by its runtime continuations. -/
def currentSourceIds (state : Term) : KernelM Term := do
  let lastAck := (valueOf state "last_ack_message_id").default (i 0)
  let messages := wrap (valueOf state "messages")
  let continuation ← messages.foldlM (fun acc message => do
    let id := valueOf message "id"
    if id.isInteger && (← greater id lastAck) && valueOf message "role" == b "runtime" &&
        !(messageOriginList message).isEmpty then
      return acc ++ normalizeIds (valueOf message "trusted_origin_source_message_ids")
    return acc) []
  let declared ← asList (← ReplyQuery.currentSourceMessageIds state)
  return list (uniq (declared ++ continuation))

/-- `Round.resolve_async_result_for_request/4`: the live window's record for one
result sequence, or `nil` when only the archive still holds it. -/
def asyncResultBySeq (state args : Term) : KernelM Term := do
  if !args.isInteger then fail "function_clause"
  enumFind ((← field state "async_results").default (list [])) (fun record =>
    return textKey record "seq" == args)

/-! ## `SalixAgent.PhaseTelemetry` -/

/-- `PhaseTelemetry.earliest_delivered_at_ms/2`: the arrival stamp of the oldest
wakeable input the runtime has not begun answering.

A `no_wake` delivery commits durably but schedules no round: it is context
staged for whichever ordinary input activates next, not work the runtime owes
an answer to. Its arrival therefore has no processing entry to wait for, and
reporting one would charge `delivery_wait` for the entire gap until the next
unrelated input happened to arrive. Such a message is skipped here for the
same reason `currentTurnSource` skips it. -/
def earliestDeliveredAt (state args : Term) : KernelM Term := do
  if !args.isList then return nil
  let sources ← asList args
  let messages := wrap (atomFirst state "messages")
  let assistantIds := (messages.filter (fun message => atomFirst message "role" == b "assistant")).map
    (fun message => (atomFirst message "id").default (i 0))
  let stamps ← messages.filterMapM (fun message => do
    let id := (atomFirst message "id").default (i 0)
    if !sources.any (· == atomFirst message "source_message_id") then return none
    if (atomFirst message "no_wake") == a "true" then return none
    if !(atomFirst message "delivered_at_ms").isInteger then return none
    if ← anyM (fun other => greater other id) assistantIds then return none
    return some (atomFirst message "delivered_at_ms"))
  match stamps with
  | [] => return nil
  | first :: rest => rest.foldlM minimum first

/-! ## `SalixAgent.InternalSessionActor` -/

/-- `InternalSessionActor.input_queue_full?/2` and
`SessionToolExecution.internal_runtime_message_envelope/3` read this length. -/
def inputQueueLength (state : Term) : KernelM Term := do
  return i (Int.ofNat (← StateQuery.properList ((← field state "input_queue").default (list []))).length)

/-- `InternalSessionActor.duplicate_delivery?/2`. -/
def duplicateDelivery (state args : Term) : KernelM Term := do
  if args == nil then return Term.bool false
  return Term.bool (← setMember (← field state "input_dedupe") args)

/-- Admit the complete delivery batch. A committed duplicate still succeeds at capacity. -/
def deliveryAdmission (state args : Term) : KernelM Term := do
  let .tuple [source, payload, limit] := args | fail "function_clause"
  if (← duplicateDelivery state source).truthy then return a "duplicate"
  if source.isMap || source.isList then
    let normalized ← stringify source
    if normalized != source && (← duplicateDelivery state normalized).truthy then
      return a "duplicate"
  let pre := wrap (((payload.get (a "pre_deliveries")).default (payload.get (b "pre_deliveries"))).default (list []))
  let events := wrap (if payload.has (a "events") then payload.get (a "events")
    else (payload.get (b "events")).default (list []))
  let incoming := 1 + pre.length + (events.filter (fun event =>
    event.isMap && (event.get (a "type")).default (event.get (b "type")) == b "queue_append")).length
  if ← greater (← add (← inputQueueLength state) (i (Int.ofNat incoming))) limit then
    return a "saturated"
  if (← ReplyQuery.admissionFull state (.tuple [payload, limit])).truthy then
    return a "saturated"
  return a "accept"

/-- `InternalSessionActor.wait_expired?/1`: a due deadline on the current wait. -/
def waitExpired (state : Term) : KernelM Term := do
  let wait ← field state "wait"
  if !wait.isMap then return Term.bool false
  let deadline := integerValue ((textKey wait "deadline_ms").default (atomKey wait "deadline_ms"))
  if deadline ≤ 0 then return Term.bool false
  let now ← observe (a "time")
  return Term.bool (deadline ≤ integerValue now)

/-- `InternalSessionActor.terminal_async_status?/1`. -/
def terminalAsyncStatus (status : Term) : Bool :=
  status == b "completed" || status == b "failed" || status == b "cancelled"

/-- `InternalSessionActor.completion_target/2`: whether this exact call is still
running, already settled, or unknown to the session. -/
def completionTarget (state args : Term) : KernelM Term := do
  let calls ← field state "async_tool_calls"
  let calls := if calls.isMap then calls else empty
  let call := calls.get args
  if call.isMap then
    let status := call.get (b "status")
    if call.has (b "status") then
      return (if terminalAsyncStatus status then a "already_resolved" else .tuple [a "running", call])
    return .tuple [a "running", call]
  if call != nil then return a "unknown"
  match ← resolveResult state args with
  | .tuple [.atom "ok", _] => return a "already_resolved"
  | .tuple [.atom "archived", _] => return a "already_resolved"
  | _ => return a "unknown"

/-! ## `SalixAgent.TerminalReply` and the activation source ledger

An activation has a set of sources. The ledger (`activation_sources`) holds one
entry per destination a person of the activation waits on; the ACK waits for
all of them. Replies, failure notices and channel welcomes bind to entries. -/

/-- The sends a channel welcome can make: Slack's channel post, and the chat
send of Feishu and Lark. -/
def onboardingSendTools : List Term :=
  [b "im_api.slack.post_message", b "im_api.slack.post_channel_message",
   b "im_api.feishu.send_message", b "im_api.lark.send_message"]

/-- The bot joined a place. Slack
names a channel (`member_joined_channel`); Feishu and Lark name a chat
(`im.chat.member.bot.added_v1`). -/
def channelOnboardingOrigin (origin : Term) : KernelM Bool := do
  let provider := textKey origin "provider"
  let (eventType, place) :=
    if provider == b "slack" then ("member_joined_channel", "channel_id")
    else if provider == b "feishu" || provider == b "lark" then ("im.chat.member.bot.added_v1", "chat_id")
    else ("", "")
  if eventType == "" then return false
  let context := textKey origin "provider_context"
  if !context.isMap then return false
  if textKey context "event_type" != b eventType then return false
  let connect := textKey context "connect_id"
  let channel := textKey context place
  let event := textKey context "event_id"
  if !(connect.isBinary && connect != b "") then return false
  if !(channel.isBinary && channel != b "") then return false
  if !(event.isBinary && event != b "") then return false
  let .binary provider := provider | return false
  let .binary connect := connect | return false
  let .binary channel := channel | return false
  let .binary event := event | return false
  let expected := "im_provider:".toUTF8 ++ provider ++ ":".toUTF8 ++ connect ++ ":channel_joined:".toUTF8 ++
    channel ++ ":".toUTF8 ++ event
  return textKey origin "source_message_id" == .binary expected

/-- Explicit source-bound reply operations. Routing comes only from trusted ingress,
not from a tool name heuristic. Telegram and channel welcome retain their legacy
bindings for in-flight calls; other providers use these exact target records. -/
def replyTargets (origin : Term) : KernelM Term := do
  let provider := textKey origin "provider"
  let destination := textKey origin "provider_context"
  let actor := textKey origin "source_actor_type"
  if provider == b "internal" then
    let conversation := textKey origin "conversation_id"
    if actor != b "user" || textKey origin "conversation_kind" != b "user_chat" ||
      !conversation.isBinary || conversation == b "" then return list []
    return list [.map [(b "tool", b "im_api.internal.send_message"),
      (b "params", .map [(b "connect_id", b "internal"), (b "conversation_id", conversation)])]]
  if actor != b "provider_user" || !destination.isMap then return list []
  let connect := textKey destination "connect_id"
  if !connect.isBinary || connect == b "" then return list []
  let some route := ProviderReplies.routeFor provider | return list []
  if route.excludeOnboarding then
    if ← channelOnboardingOrigin origin then return list []
  let mut params := Term.map [(b "connect_id", connect)]
  for param in route.params do
    let value := textKey destination param.contextKey
    let value := match param.fallbackKey with
      | some key => value.default (textKey destination key)
      | none => value
    if !value.isBinary || value == b "" then return list []
    params := params.put (b param.name) value
  return list (route.operations.map (fun operation =>
    Term.map [(b "tool", b ("im_api." ++ route.provider ++ "." ++ operation)), (b "params", params)]))

/-- The report target of a Worker's own Task: the internal `agent_task`
Conversation that `origin` came from. Empty for any other origin. -/
def taskReplyTargets (origin : Term) : Term :=
  let conversation := textKey origin "conversation_id"
  if textKey origin "provider" != b "internal" || textKey origin "conversation_kind" != b "agent_task" ||
    !conversation.isBinary || conversation == b "" then list []
  else list [.map [(b "tool", b "im_api.internal.send_message"),
    (b "params", .map [(b "connect_id", b "internal"), (b "conversation_id", conversation)])]]

/-- The Home target of a Router's internal system wakeup (such as a proactive
handoff or advice closure): the internal Conversation that `origin` came from,
never an `agent_task`. Empty for any other origin. -/
def internalSystemReplyTargets (origin : Term) : Term :=
  let conversation := textKey origin "conversation_id"
  if textKey origin "provider" != b "internal" || textKey origin "source_actor_type" != b "system" ||
    textKey origin "conversation_kind" == b "agent_task" ||
    !conversation.isBinary || conversation == b "" then list []
  else list [.map [(b "tool", b "im_api.internal.send_message"),
    (b "params", .map [(b "connect_id", b "internal"), (b "conversation_id", conversation)])]]

/-- The open person entries of the ledger (not owed Task cards), in key order. -/
def ledgerPeople (state : Term) : KernelM (List Term) := do
  return (← ledgerOpen state).filter (fun entry => entry.get (b "kind") != b "task_card")

/-- The channel welcome the open activation owes: its unacked input names one
channel-onboarding origin. `nil` otherwise. -/
def onboardingScope (state : Term) : KernelM Term := do
  let lastAck ← lastAckOf state
  let messages ← StateQuery.properList ((← field state "messages").default (list []))
  let found ← messages.filterM (fun message => do
    if valueOf message "role" != b "user" then return false
    if !(← greater (valueOf message "id") lastAck) then return false
    channelOnboardingOrigin (valueOf message "trusted_origin"))
  let [welcome] := found | return nil
  let origin := valueOf welcome "trusted_origin"
  let source := valueOf welcome "source_message_id"
  if !(source.isBinary && source != b "") || textKey origin "source_message_id" != source then return nil
  return .map [(b "source_message_id", source), (b "context_source_message_ids", ← currentSourceIds state),
    (b "trusted_origin", origin)]

/-- `TerminalReply.matches?/2`: the binding still owns the open activation: the
same agent, session and ACK, and nothing after its assistant message but its
own result and its no-wake completion. -/
def bindingMatches (state args : Term) : KernelM Term := do
  if !args.isMap then return Term.bool false
  if (← field state "agent_id") != textKey args "agent_id" then return Term.bool false
  if (← field state "session_id") != textKey args "session_id" then return Term.bool false
  if (← field state "last_ack_message_id") != textKey args "last_ack_message_id" then
    return Term.bool false
  let assistantId := textKey args "assistant_id"
  let toolCallId := textKey args "tool_call_id"
  return Term.bool (← allM (fun message => do
    if ← atMost (valueOf message "id") assistantId then return true
    return (valueOf message "role" == b "tool" && valueOf message "tool_call_id" == toolCallId) ||
      (valueOf message "role" == b "runtime" && valueOf message "source_tool_call_id" == toolCallId &&
        valueOf message "no_wake" == a "true"))
    (← StateQuery.properList ((← field state "messages").default (list []))))

/-- `TerminalReply.running?/1`: a process-local background call still running. -/
def replyRunning (state : Term) : KernelM Term := do
  let calls ← field state "async_tool_calls"
  let calls := if calls.isMap then calls else empty
  return Term.bool ((← entries calls).any (fun pair => pair.2.get (b "status") == b "running"))

/-- The transcript id of the welcome's own source message, from
`TerminalReply.settle_onboarding/3`; `nil` when the window no longer holds it. -/
def onboardingSourceMessageId (state args : Term) : KernelM Term := do
  let found ← enumFind ((← field state "messages").default (list [])) (fun message =>
    return valueOf message "source_message_id" == args)
  if !found.isMap then return nil
  return valueOf found "id"

/-- `settle_onboarding/3`'s committed-send test: a terminal welcome send result
inside this activation. -/
def onboardingSendCompleted (state args : Term) : KernelM Term := do
  return Term.bool (← StateQuery.enumAny ((← field state "messages").default (list []))
    (fun message => do
      if !(← greater (valueOf message "id") args) then return false
      if valueOf message "role" != b "tool" then return false
      if !onboardingSendTools.contains (valueOf message "tool_name") then return false
      let status := valueOf message "status"
      return status != b "running" && status != b "async_running"))

/-- The running local calls of the open activation: their provenance lies within
its sources. A guard cancels only these; a call of an earlier activation keeps
its own lifecycle. -/
def guardCleanupTargets (state : Term) : KernelM Term := do
  let context := wrap (← currentSourceIds state)
  let calls := (← field state "async_tool_calls").default empty
  let running := (← entries calls).filter (fun pair => pair.2.get (b "status") == b "running")
  let own := running.filter (fun pair =>
    let ids := normalizeIds (pair.2.get (b "trusted_origin_source_message_ids"))
    !ids.isEmpty && ids.all (fun id => context.contains id))
  return list (own.map Prod.fst)

/-- The model ended the open activation `blocked` while people still waited. -/
def turnBlocked (state : Term) : KernelM Bool := do
  let lastAck ← lastAckOf state
  let facts ← StateQuery.properList ((← field state "events").default (list []))
  match facts.reverse.find? (fun fact => fact.get (b "kind") == b "turn_blocked") with
  | some fact => greater ((fact.get (b "event")).get (b "assistant_id")) lastAck
  | none => return false

private def unackedTranscript (state : Term) : KernelM Bool := do
  return integerValue (← field state "next_message_id") - 1 > integerValue (← field state "last_ack_message_id")

/-- Why the open activation stops without the model: `model` (the model request
failed for good), `runaway` (unsettled rounds), `guard` (repeated results or the
round budget), `blocked` (the model gave up while people waited), or `nil`. -/
def failureReason (state : Term) : KernelM Term := do
  if (← terminalFailure state) || (← StateQuery.failuresExhausted state) then return b "model"
  if (← StateQuery.runawayExhausted state) && (← unackedTranscript state) then return b "runaway"
  if ← StateQuery.modelGuardExhausted state then return b "guard"
  -- An exhausted visible-reply repair stops the activation like a guard: each
  -- person still waiting gets the runtime notice, not a silent ACK.
  if (← VerifiedKernel.Session.repairExhausted state) && !(← ledgerPeople state).isEmpty then return b "repair"
  if ← turnBlocked state then return b "blocked"
  return nil

/-- A stopped activation whose disposition is not yet reserved: each person of
it gets one runtime notice, or the activation settles locally. -/
def guardDispositionPending (state : Term) : KernelM Bool := do
  if (← field state "runtime_failure_reply").isMap then return false
  if (← failureReason state) == nil then return false
  unackedTranscript state

/-- Model failure acknowledges the failed transcript only after every person of
it has had the notice and its accepted work settled. -/
def llmFailureAck (state : Term) : KernelM Bool := do
  let attempt ← field state "runtime_failure_reply"
  if (attempt.get (b "notification_outcome")).isBinary then
    return !(← replyRunning state).truthy &&
      integerValue (← ReplyQuery.blockingObligationCount state) == 0 && !(← StateQuery.pendingVisibleReply state)
  if !(← ledgerPeople state).isEmpty then return false
  if (← failureReason state) == nil then return false
  return integerValue (← ReplyQuery.blockingObligationCount state) == 0 && !(← StateQuery.pendingVisibleReply state)


/-! ### Registry -/

private def normOptText (v : Term) : Term :=
  if v.isBinary && v != b "" then v else nil

private def firstPresent : List Term → Term
  | [] => nil
  | v :: rest =>
    let n := normOptText v
    if n != nil then n else firstPresent rest

private def miniskillAudienceKey (origin : Term) : Option (Term × Term × Term) :=
  if origin.isMap then
    let provider := normOptText (textKey origin "provider")
    if provider == nil then
      none
    else
      let rawPc := textKey origin "provider_context"
      let pc := if rawPc.isMap then rawPc else empty
      let connectScope := firstPresent [
        textKey pc "connect_id",
        textKey origin "connect_id",
        textKey pc "workspace_id",
        textKey pc "tenant_key",
        textKey pc "api_key_id"
      ]
      let placeScope := firstPresent [
        textKey pc "channel_id",
        textKey pc "chat_id",
        textKey pc "conversation_id",
        textKey pc "wechat_id",
        textKey pc "meeting_id",
        textKey origin "channel_id",
        textKey origin "chat_id",
        textKey origin "conversation_id"
      ]
      if placeScope == nil then
        none
      else
        some (provider, connectScope, placeScope)
  else
    none

private def lookupAudience (buckets : List ((Term × Term × Term) × List Term))
    (key : Option (Term × Term × Term)) : List Term :=
  match key with
  | none => []
  | some k =>
    match buckets.find? (fun pair => pair.1 == k) with
    | some (_, msgs) => msgs
    | none => []

private def pushAudience (buckets : List ((Term × Term × Term) × List Term))
    (key : Term × Term × Term) (entry : Term) : List ((Term × Term × Term) × List Term) :=
  let existing := lookupAudience buckets (some key)
  let updated := (entry :: existing).take 6
  (key, updated) :: buckets.filter (fun pair => pair.1 != key)

private def recordActivationAudience
    (openFlag : Bool)
    (curAud : Option (Term × Term × Term))
    (curOrig : Option Term)
    (ambig : Bool)
    (aud : Option (Term × Term × Term))
    (orig : Term) :
    Bool × Option (Term × Term × Term) × Option Term × Bool :=
  if !openFlag then
    (true, aud, if aud.isSome then some orig else none, aud.isNone)
  else if !ambig && (aud.isNone || curAud != aud) then
    (true, none, none, true)
  else
    (true, curAud, curOrig, ambig)

private def runtimeOrigins (message : Term) : List Term :=
  let single := valueOf message "trusted_origin"
  let fromSingle := if single.isMap then [single] else []
  let fromList := (wrap (valueOf message "trusted_origins")).filter (fun o => o.isMap)
  fromSingle ++ fromList

/-- New human inputs needing optional miniskill preparation. The owner commits the result. -/
def miniskillInputs (state : Term) : KernelM Term := do
  let saved := valueOf state "miniskills"
  let through := (saved.get (b "through")).default (i 0)
  let ack := (valueOf state "last_ack_message_id").default (i 0)
  let clearFloor := (valueOf state "clear_floor").default (i 0)
  let clearFloorInt := if clearFloor.isInteger then integerValue clearFloor else 0
  let archivedThrough := (valueOf state "archived_through").default (i 0)
  let archivedThroughInt := if archivedThrough.isInteger then integerValue archivedThrough else 0
  let compactedSeq := (valueOf state "compacted_seq").default (i 0)
  let compactedSeqInt := if compactedSeq.isInteger then integerValue compactedSeq else 0
  let clearSeq := (valueOf state "clear_seq").default (i 0)
  let clearSeqInt := if clearSeq.isInteger then integerValue clearSeq else 0
  let releasedSeqInt := min archivedThroughInt compactedSeqInt
  let prefixTruncated := releasedSeqInt > clearSeqInt
  let messages := wrap (valueOf state "messages")
  let mut recentByAudience : List ((Term × Term × Term) × List Term) := []
  let mut activationOpen : Bool := prefixTruncated
  let mut activationAudience : Option (Term × Term × Term) := none
  let mut activationOrigin : Option Term := none
  let mut activationAmbiguous : Bool := prefixTruncated
  let mut inputs : List Term := []
  for message in messages do
    let id := valueOf message "id"
    if clearFloorInt > 0 && (!id.isInteger || integerValue id ≤ clearFloorInt) then
      continue
    let role := valueOf message "role"
    let origin := valueOf message "trusted_origin"
    if role == b "user" then
      let aud := miniskillAudienceKey origin
      if id.isInteger && (← greater id through) && (← greater id ack) &&
          valueOf message "no_wake" != a "true" &&
          [b "user", b "provider_user"].contains (origin.get (b "source_actor_type")) &&
          (← StateQuery.humanSourceOrigin origin) then
        let input := Term.map (["id", "source_message_id", "content", "trusted_origin"].map
          fun key => (b key, valueOf message key))
        let recent := lookupAudience recentByAudience aud
        inputs := input.put (b "recent_messages") (list recent.reverse) :: inputs
      match aud with
      | some key =>
        let entry := Term.map [
          (b "role", role),
          (b "content", valueOf message "content"),
          (b "trusted_origin", origin)
        ]
        recentByAudience := pushAudience recentByAudience key entry
      | none => pure ()
      let (nextOpen, nextAud, nextOrig, nextAmbig) :=
        recordActivationAudience activationOpen activationAudience activationOrigin
          activationAmbiguous aud origin
      activationOpen := nextOpen
      activationAudience := nextAud
      activationOrigin := nextOrig
      activationAmbiguous := nextAmbig
    else if role == b "runtime" && valueOf message "no_wake" != a "true" then
      let origins := runtimeOrigins message
      if origins.isEmpty then
        let (nextOpen, nextAud, nextOrig, nextAmbig) :=
          recordActivationAudience activationOpen activationAudience activationOrigin
            activationAmbiguous none nil
        activationOpen := nextOpen
        activationAudience := nextAud
        activationOrigin := nextOrig
        activationAmbiguous := nextAmbig
      else
        for o in origins do
          let (nextOpen, nextAud, nextOrig, nextAmbig) :=
            recordActivationAudience activationOpen activationAudience activationOrigin
              activationAmbiguous (miniskillAudienceKey o) o
          activationOpen := nextOpen
          activationAudience := nextAud
          activationOrigin := nextOrig
          activationAmbiguous := nextAmbig
    else if role == b "tool" then
      if !activationOpen then
        activationOpen := true
        activationAudience := none
        activationOrigin := none
        activationAmbiguous := true
    else if role == b "assistant" then
      let (assistantAud, assistantOrig) :=
        match miniskillAudienceKey origin with
        | some key => (some key, origin)
        | none =>
          if activationOpen && !activationAmbiguous then
            match activationAudience, activationOrigin with
            | some key, some orig => (some key, orig)
            | _, _ => (none, nil)
          else
            (none, nil)
      match assistantAud with
      | some key =>
        let base := [(b "role", role), (b "content", valueOf message "content")]
        let pairs := if assistantOrig.isMap then base ++ [(b "trusted_origin", assistantOrig)] else base
        recentByAudience := pushAudience recentByAudience key (Term.map pairs)
      | none => pure ()
      if (wrap (valueOf message "tool_calls")).isEmpty then
        activationOpen := false
        activationAudience := none
        activationOrigin := none
        activationAmbiguous := false
      else if !activationOpen then
        let (nextOpen, nextAud, nextOrig, nextAmbig) :=
          recordActivationAudience false none none false (miniskillAudienceKey origin) origin
        activationOpen := nextOpen
        activationAudience := nextAud
        activationOrigin := nextOrig
        activationAmbiguous := nextAmbig
  return list inputs.reverse

def table : OpTable :=
  [("miniskill_inputs", fun state _ => miniskillInputs state)] ++
  [("runtime_failure_reason", fun state _ => failureReason state),
   ("llm_failure_ack?", fun state _ => return Term.bool (← llmFailureAck state)),
   ("guard_disposition_pending?", fun state _ => return Term.bool (← guardDispositionPending state)),
   ("fresh_wakeable_input?", freshWakeableInput),
   ("current_source_ids", fun state _ => currentSourceIds state),
   ("current_turn_trusted_origins", currentTurnTrustedOrigins),
   ("current_turn_source", currentTurnSource),
   ("context_only_source_ids", contextOnlySourceIds),
   ("async_result_by_seq", asyncResultBySeq),
   ("earliest_delivered_at_ms", earliestDeliveredAt),
   ("input_queue_length", fun state _ => inputQueueLength state),
   ("duplicate_delivery?", duplicateDelivery),
   ("wait_expired?", fun state _ => waitExpired state),
   ("completion_target", completionTarget),
   ("ledger_people", fun state _ => return list (← ledgerPeople state)),
   ("onboarding_scope", fun state _ => onboardingScope state),
   ("terminal_reply_matches?", bindingMatches),
   ("terminal_reply_running?", fun state _ => replyRunning state),
   ("onboarding_source_message_id", onboardingSourceMessageId),
   ("onboarding_send_completed?", onboardingSendCompleted)]

end VerifiedKernel.Session.RoundQuery
