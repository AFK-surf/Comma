import Std.Data.HashMap.Basic
import VerifiedKernel.Json
import VerifiedKernel.Encoding
import VerifiedKernel.Session.Ops
import VerifiedKernel.Session.Kernel
import VerifiedKernel.Session.Query.StateCore
import VerifiedKernel.Session.Query.State
import VerifiedKernel.Session.Query.Reply
import VerifiedKernel.Session.Query.Handover
import VerifiedKernel.Session.TranscriptCore

/-! Queries ported from SalixAgent.Compaction, ContextProviders, Waits, TurnOutcome, and SessionHistory. See the README query catalog. -/

namespace VerifiedKernel.Session.CompactionQuery
open Data
open VerifiedKernel.Session.StateQuery

/-! ### Shared message readers

`Compaction` reads its transcript with `Map.get/2` rather than `Access`, so the
atom key wins and a struct-shaped value still reads. `message_role/1` funnels the
result through `to_string/1`, which turns `nil` into `""`. -/

/-- `Map.get(map, :key) || Map.get(map, "key")`. -/
@[inline] def both (value : Term) (key : String) : Term :=
  (value.get (a key)).default (value.get (b key))

/-- `Compaction.message_role/1`. -/
def messageRole (message : Term) : KernelM Term := stringChars (both message "role")

/-- `Compaction.message_id/1`. -/
def compactionMessageId (message : Term) : Term := (both message "id").default (i 0)

/-- `Compaction.tool_call_id/1`. -/
def toolCallId (call : Term) : Term := both call "id"

/-- `Compaction.tool_result_call_id/1`, including the legacy `tool_use_id` fallback. -/
def toolResultCallId (message : Term) : Term :=
  (both message "tool_call_id").default (both message "tool_use_id")

/-- `Compaction.int_value/1`: integers pass, complete decimal text parses, and
everything else — floats included — is zero. -/
def intValue (value : Term) : Term :=
  match value with
  | .integer n => i n
  | .binary _ => i (integerValue value)
  | _ => i 0

/-- The list a value enumerates when `Enum` is given a plain list, else `[]`. -/
def listItems (value : Term) : List Term :=
  match value with | .list xs => xs | _ => []

/-! ### `Compaction.live_messages/1` -/

/-- `Compaction.project_knowledge?/1`. -/
def projectKnowledge (message : Term) : KernelM Bool := do
  if (← messageRole message) != b "runtime" then return false
  return (← pick message "type") == b "project_knowledge"

/-- One step of `firstKnowledge`: the state is `(seen, kept)`, newest first. A project
knowledge block whose content an earlier block already holds is a duplicate. -/
def knowledgeStep (st : List Term × List Term) (message : Term) :
    KernelM (List Term × List Term) := do
  if ← projectKnowledge message then
    let content ← pick message "content"
    if st.1.contains content then return st
    return (content :: st.1, message :: st.2)
  return (st.1, message :: st.2)

/-- The messages in order, with each project knowledge block kept only where its
content first appears. Every message stays where it was committed: the decision
for a message reads only earlier messages, so a later message never changes how
an earlier one renders. -/
def firstKnowledge (messages : List Term) : KernelM (List Term) := do
  return (← messages.foldlM knowledgeStep ([], [])).2.reverse

/-- The atom-keyed fields `model_message/1` copies out of a runtime message, in order. -/
def runtimeModelFields : List String :=
  ["id", "role", "kind", "runtime_message_id", "type", "source_tool_call_id",
   "result_seq", "wait_id", "reason", "timeout_seconds", "deadline_ms", "source",
   "tool_call_id", "tool_call_ids", "failed_tool_calls",
   "pending_external_callback_tool_calls", "failed_llm_call", "diagnostic_visibility",
   "public_summary", "visible_reply_origin", "summary", "content_kind", "content",
   "source_refs"]

/-- `Compaction.model_message/1` for a message whose atom `:role` is `"runtime"`:
the fixed projection, with `role` and `kind` literal and every `nil` dropped. -/
def runtimeModelMessage (message : Term) : KernelM Term := do
  let read (name : String) : KernelM Term :=
    if name == "role" then pure (b "runtime")
    else if name == "kind" then pure (b "runtime_message")
    else access message (a name)
  let pairs ← runtimeModelFields.mapM (fun name => do return (a name, ← read name))
  return .map (pairs.filter (fun pair => pair.2 != nil))

/-- `Compaction.model_message/1`: the runtime projection, else
`ContextProviders.strip_llm_private_metadata/1`. -/
def modelMessage (message : Term) : KernelM Term := do
  if message.isMap && message.get (a "role") == b "runtime" then
    return ← runtimeModelMessage message
  match message with
  | .map entries =>
    -- One pass for the four keys; a message without them stays as it is.
    let private? := fun (key : Term) => key == a "accepted_input" || key == b "accepted_input" ||
      key == a "do_not_send_to_llm" || key == b "do_not_send_to_llm"
    if entries.any (fun (key, _) => private? key) then
      return .map (entries.filter (fun (key, _) => !private? key))
    return message
  | _ => return message

/-- `Compaction.live_messages/1`: the stored window after the watermark, without
runtime events and with duplicate project knowledge left out, projected for the model. -/
def liveMessages (state : Term) : KernelM Term := do
  let watermark := (← field state "compacted_through").default (i 0)
  let stored ← asList ((← field state "messages").default (list []))
  let kept ← stored.filterM (fun message => do
    greater ((message.get (a "id")).default (i 0)) watermark)
  let kept ← kept.filterM (fun message => do return (← messageRole message) != b "event")
  return list (← (← firstKnowledge kept).mapM modelMessage)

/-- `Compaction.request_live_messages/1`: `live_messages/1` for the provider request.
History is append-only: a project knowledge block stays where it was committed for
every later request, and a later block with the same content is a duplicate. -/
def requestLiveMessages (state : Term) : KernelM Term := do
  -- `ProjectKnowledgeContext.prepare/3` also asks this of a bare message map,
  -- so the state fields are read with defaults rather than fetched.
  let watermark := (state.get (a "compacted_through")).default (i 0)
  let stored := listItems ((state.get (a "messages")).default (list []))
  let kept ← stored.filterM (fun message => do
    greater ((message.get (a "id")).default (i 0)) watermark)
  let kept ← kept.filterM (fun message => do return (← messageRole message) != b "event")
  return list (← (← firstKnowledge kept).mapM modelMessage)

/-! ### `Compaction.context/1` prefix -/

/-- `Compaction.provider_compaction_items/1`: the string-keyed shape is tried
whole before the atom-keyed one, as the two function clauses do. -/
def providerCompactionItems (state : Term) : KernelM Term := do
  let compaction ← field state "provider_compaction"
  if !compaction.isMap then return nil
  let byText := if compaction.get (b "protocol") == b "responses" then
    compaction.get (b "items") else nil
  match byText with
  | .list (_ :: _) => return byText
  | _ =>
    let byAtom := if compaction.get (a "protocol") == b "responses" then
      compaction.get (a "items") else nil
    match byAtom with
    | .list (_ :: _) => return byAtom
    | _ => return nil

/-- The prefix `Compaction.context/1` puts in front of the live window: the
handover preamble of the current generation, else a legacy summary or provider
compaction that older Sessions still replay. -/
def contextPrefix (state : Term) : KernelM Term := do
  let handover := state.get (a "handover")
  if handover.isMap then return list [HandoverQuery.message handover]
  let items ← providerCompactionItems state
  if items.truthy then
    return list [.map [(a "id", i 0), (a "role", b "provider_context"), (a "content", b ""),
      (a "provider_meta", .map [(b "responses_items", items)])]]
  let summary ← field state "summary"
  if summary.truthy then
    return list [.map [(a "id", i 0), (a "role", b "summary"), (a "content", summary)]]
  return list []

/-! ### `Compaction.unfinished_activation_start_id/2`

The argument is the already-projected message list; the state supplies the
acknowledgement watermark, the human-source rule, and the continuation gate. -/

/-- Whether `message` is a pre-delivery context record (such as `:source-context`,
`:multi-session-context`, or Slack channel/thread history) paired with the user
input whose `source_message_id` is `userSourceId`. -/
def isPairedPreDelivery (message userSourceId : Term) : KernelM Bool := do
  let role ← messageRole message
  if role != b "summary" && !(role == b "user" && (← pick message "no_wake") == a "true") then
    return false
  let .binary userBytes := userSourceId | return false
  if userBytes.isEmpty then return false
  let .binary msgBytes := both message "source_message_id" | return false
  let prefixBytes := userBytes ++ ":".toUTF8
  return msgBytes.size > prefixBytes.size &&
    msgBytes.extract 0 prefixBytes.size == prefixBytes

/-- Walk back from `found` across any immediately contiguous paired pre-delivery
messages with `id > watermark`, returning the earliest id that must stay verbatim
with `found`. -/
private def pairedPreDeliveryStartId (messages : List Term) (found watermark : Term) : KernelM Term := do
  let foundId := compactionMessageId found
  let userSourceId := both found "source_message_id"
  let before := messages.takeWhile (fun message =>
    !Term.numericEq (compactionMessageId message) foundId)
  let mut startId := foundId
  for message in before.reverse do
    let msgId := compactionMessageId message
    if !(← greater msgId watermark) then break
    if !(← isPairedPreDelivery message userSourceId) then break
    startId := msgId
  return startId

/-- Whether `message` carries `no_wake: true` under atom or string key/value. -/
private def isNoWake (message : Term) : KernelM Bool := do
  let noWakeAtom ← access message (a "no_wake")
  let noWakeText ← access message (b "no_wake")
  return noWakeAtom == a "true" || noWakeAtom == b "true" ||
    noWakeText == a "true" || noWakeText == b "true"

/-- Whether `message` or its raw transcript record in `state` carries `no_wake: true`.
(`runtimeModelMessage` strips `no_wake` when projecting `liveMessages`.) -/
private def isNoWakeInState (state message : Term) : KernelM Bool := do
  if ← isNoWake message then return true
  let msgId := compactionMessageId message
  let stored := listItems ((← field state "messages").default (list []))
  match stored.find? (fun m => Term.numericEq (compactionMessageId m) msgId) with
  | some raw => isNoWake raw
  | none => return false

/-- Maximum number and total bytes of unread `no_wake` user context records kept
verbatim across a normal handover before older ones archive to history. -/
def maxUnreadNoWakeUserCount : Nat := 20
def maxUnreadNoWakeUserBytes : Int := 65536

private def observedInputThrough (state : Term) (messages : List Term) : KernelM Term := do
  let assistants ← messages.filterM (fun message => do
    return (← messageRole message) == b "assistant")
  assistants.foldlM (fun through message => do
    let boundary ← pick message "request_input_through"
    if boundary.isInteger && integerValue boundary ≥ 0 then
      maximum boundary through
    else
      let msgId := integerValue (compactionMessageId message)
      if msgId > 1 then maximum (i (msgId - 1)) through else pure through)
    ((← field state "last_ack_message_id").default (i 0))

/-- Earliest unread wakeable input (`role == "user"` or `role == "runtime"` with
`no_wake != true`), plus any paired pre-delivery records immediately before it. -/
def freshWakeableInputStartId (state : Term) (messages : List Term) : KernelM Term := do
  let observed ← observedInputThrough state messages
  let found ← findFirst (fun message => do
    if !(← greater (compactionMessageId message) observed) then return false
    let role ← messageRole message
    if role != b "user" && role != b "runtime" then return false
    return !(← isNoWakeInState state message)) messages
  if found == nil then return nil
  pairedPreDeliveryStartId messages found observed

/-- `Compaction.fresh_user_input_start_id/2`: earliest unread input to keep verbatim.
Preserves `freshWakeableInputStartId` and a bounded tail (at most
`maxUnreadNoWakeUserCount` messages and `maxUnreadNoWakeUserBytes` bytes) of
unread `no_wake` user context records before it. -/
def freshUserInputStartId (state : Term) (messages : List Term) : KernelM Term := do
  let observed ← observedInputThrough state messages
  let wakeStart ← freshWakeableInputStartId state messages
  let unreadNoWake ← messages.filterM (fun message => do
    let msgId := compactionMessageId message
    if !(← greater msgId observed) then return false
    if wakeStart != nil && !(← greater wakeStart msgId) then return false
    if (← messageRole message) != b "user" then return false
    isNoWakeInState state message)
  let mut keptStart : Term := nil
  let mut keptCount : Nat := 0
  let mut keptBytes : Int := 0
  for message in unreadNoWake.reverse do
    if keptCount ≥ maxUnreadNoWakeUserCount then break
    let bytes := integerValue (← messageBytes message)
    let msgBytes := if bytes > 0 then bytes else 0
    if keptBytes + msgBytes > maxUnreadNoWakeUserBytes then break
    keptCount := keptCount + 1
    keptBytes := keptBytes + msgBytes
    keptStart := compactionMessageId message
  match keptStart, wakeStart with
  | .atom "nil", w => return w
  | k, .atom "nil" => return k
  | k, w => minimum k w

/-- `Compaction.human_source_activation_start_id/2`. -/
def humanSourceActivationStartId (state : Term) (messages : List Term) : KernelM Term := do
  let lastAck := (← field state "last_ack_message_id").default (i 0)
  let found ← findFirst (fun message => do
    if (← messageRole message) != b "user" then return false
    if !(← greater (compactionMessageId message) lastAck) then return false
    if both message "no_wake" == a "true" then return false
    humanSourceOrigin (both message "trusted_origin")) messages
  if found == nil then return nil
  pairedPreDeliveryStartId messages found lastAck

/-- `Compaction.assistant_tool_call_ids/1`: native call ids plus `responses_items`
function calls, with blanks dropped. -/
def assistantToolCallIds (message : Term) : List Term :=
  let native := if message.has (a "tool_calls") then wrap (message.get (a "tool_calls"))
    else if message.has (b "tool_calls") then wrap (message.get (b "tool_calls"))
    else []
  let nativeIds := native.map toolCallId
  let providerMeta := both message "provider_meta"
  let items := if providerMeta.isMap then
    listItems ((providerMeta.get (a "responses_items")).default (providerMeta.get (b "responses_items")))
    else []
  let providerIds := ((items.filter Term.isMap).filter
    (fun item => both item "type" == b "function_call")).map (fun item => both item "call_id")
  (nativeIds ++ providerIds).filter (fun id => id != nil && id != b "")

/-- `Compaction.tool_continuation_start_id/2`. -/
def toolContinuationStartId (state : Term) (messages : List Term) : KernelM Term := do
  if !(← needsContinuation state) then return nil
  let (results, earlier) ← splitWhile (fun message => do
    return (← messageRole message) == b "tool") messages.reverse
  let resultIds := (results.map toolResultCallId).filter (fun id => id != nil && id != b "")
  let request ← findFirst (fun message => do
    if (← messageRole message) != b "assistant" then return false
    return (assistantToolCallIds message).any (fun id => resultIds.any (· == id))) earlier
  let chosen := if request != nil then request else results.getLast?.getD nil
  if chosen == nil then return nil
  return compactionMessageId chosen

/-- `Compaction.unfinished_activation_start_id/2`: the earliest boundary that must
stay verbatim in the live window, or `nil`. -/
def unfinishedActivationStartId (state args : Term) : KernelM Term := do
  let messages := wrap args
  let candidates := [← freshUserInputStartId state messages,
    ← humanSourceActivationStartId state messages, ← pendingAssistantId state,
    ← toolContinuationStartId state messages]
  match candidates.filter (· != nil) with
  | [] => return nil
  | first :: rest => rest.foldlM minimum first

/-! ### Async result window -/

/-- `Compaction.resolve_async_result_for_request/3`: the window record for `seq`,
or `nil` when only the archive still holds it. -/
def asyncResultRecord (state args : Term) : KernelM Term := do
  if !args.isInteger then fail "function_clause"
  let records := (← field state "async_results").default (list [])
  enumFind records (fun record => do return (← access record (b "seq")) == args)

/-! ### `SalixAgent.ContextProviders` -/

/-- `ContextProviders.adopted_message?/1`. -/
def adoptedMessage (messages : Term) : KernelM Bool := do
  match messages with
  | .list xs => return xs.any (fun message =>
      message.isMap && (let role := both message "role"
        role == b "assistant" || role == b "tool"))
  | _ => return false

/-- `ContextProviders.adopted_llm_context?/1` over a session state.
A handover generation starts with no prior model context, so only live
messages after `compacted_through` count as adopted in that generation. -/
def adoptedLlmContext (state : Term) : KernelM Bool := do
  if (state.get (a "handover")).isMap then
    let watermark := (← field state "compacted_through").default (i 0)
    let stored ← asList ((← field state "messages").default (list []))
    let live ← stored.filterM (fun message => do
      greater ((message.get (a "id")).default (i 0)) watermark)
    return ← adoptedMessage (list live)
  if ← adoptedMessage ((← field state "messages").default (list [])) then return true
  let compaction ← field state "provider_compaction"
  if compaction.isMap then
    if !(← entries compaction).isEmpty then return true
  match ← field state "summary" with
  | .binary raw => return !(trim raw).isEmpty
  | .atom "nil" => return false
  | _ => return true

/-- The newest `"user"` message, which is the only one `TimeContext.prepare/3`
reads out of the session. -/
def latestUserInputMessage (state : Term) : KernelM Term := do
  let messages ← asList ((← field state "messages").default (list []))
  findFirst (fun message => do return both message "role" == b "user") messages.reverse

/-! ### Registry -/

private def query (f : Term → KernelM Term) : Op := fun state _ => f state
private def predicate (f : Term → KernelM Bool) : Op :=
  fun state _ => return Term.bool (← f state)

def admission (state args : Term) : KernelM Term := do
  let .tuple [explicit, lastId] := args | fail "function_clause"
  if explicit.truthy && (← StateQuery.repairRequired state) then return a "visible_reply_repair_required"
  if (← field state "status") == a "active" then return a "session_active"
  if ← atMost lastId (← field state "compacted_through") then return a "no_new_live_messages"
  return a "ok"

/-- The text a message or send carries: a non-empty string, or the non-empty
text blocks of a content list joined by newlines. -/
def conversationText (content : Term) : Option ByteArray :=
  match content with
  | .binary bytes => if bytes.size > 0 then some bytes else none
  | .list blocks =>
    let texts := blocks.filterMap (fun block =>
      if both block "type" == b "text" then
        match both block "text" with
        | .binary bytes => if bytes.size > 0 then some bytes else none
        | _ => none
      else none)
    match texts with
    | [] => none
    | first :: rest => some (rest.foldl (fun acc text => acc ++ "\n".toUTF8 ++ text) first)
  | _ => none

/-- Message-sending tools: what a person or another Agent actually receives
from this Session. Raw assistant text is private and never counts. -/
def conversationSendTool (tool : Term) : Bool :=
  match tool with
  | .binary bytes =>
    match String.fromUTF8? bytes with
    | some name =>
      name == "im_api.internal.task.create" ||
        (name.startsWith "im_api." &&
          ["send_message", "send_text", "send_dm", "reply_message", "reply_text",
            "post_message", "post_channel_message", "say"].any
            (fun suffix => name.endsWith ("." ++ suffix)))
    | none => false
  | _ => false

/-- The outbound entry of one tool call, if it sends text. `end_turn` carries
its final send in `reply`. -/
def conversationSend (call : Term) : KernelM (Option Term) := do
  let name ← stringChars (both call "name")
  let args := ReplyQuery.decodeArgs (both call "args")
  let (target, params) ← if name == b "end_turn" then
      let reply := ReplyQuery.decodeArgs (both args "reply")
      pure (← stringChars (both reply "tool"), ReplyQuery.decodeArgs (both reply "params"))
    else do
      let tool ← ReplyQuery.targetTool call
      pure (tool, if name == b "call" then ReplyQuery.decodeArgs (both args "params") else args)
  if !conversationSendTool target then return none
  let text := (conversationText (both params "text")).orElse (fun _ =>
    (conversationText (both params "content")).orElse (fun _ => conversationText (both params "message")))
  return text.map (fun text =>
    .map [(b "direction", b "out"), (b "tool", target), (b "text", .binary text)])

/-- `Compaction.request_conversation_tail/2`: the newest `limit` entries of the
visible conversation in `request_live_messages/1`. An inbound entry is a
user-role message with text, from a person or another Agent (`from` is its
trusted origin's `source_actor_type`). An outbound entry is the text of a
message-sending tool call. Raw assistant text, tool results and runtime
messages are left out, so a caller such as the Condensed Workspace check
exports exactly what people and Agents exchanged. A limit that is not a
non-negative integer fails. -/
def requestConversationTail (state limit : Term) : KernelM Term := do
  let n ← match limit with
    | .integer n => if n >= 0 then pure n.toNat else fail "function_clause"
    | _ => fail "function_clause"
  let messages := listItems (← requestLiveMessages state)
  let entries ← messages.foldlM (init := ([] : List Term)) (fun acc message => do
    let role ← messageRole message
    if role == b "user" then
      match conversationText (both message "content") with
      | some text =>
        let actor := both (both message "trusted_origin") "source_actor_type"
        let actor := if actor.isBinary && actor != b "" then actor else b "user"
        return acc ++ [.map [(b "direction", b "in"), (b "from", actor), (b "text", .binary text)]]
      | none => return acc
    else if role == b "assistant" then
      let calls := listItems (both message "tool_calls")
      let sends ← calls.filterMapM conversationSend
      return acc ++ sends
    else return acc)
  return list (entries.drop (entries.length - n))

/-! ### Tool-closed boundaries -/

private def termKey : Term → Option String
  | .binary bytes => if bytes.isEmpty then none else String.fromUTF8? bytes
  | .atom name => if name == "nil" || name.isEmpty then none else some name
  | _ => none

/-- Call ids answered by `message`, covering both native `role: "tool"` results
and `provider_meta.responses_items` `function_call_output` entries. -/
def messageOutputCallIds (message : Term) : KernelM (List String) := do
  let mut ids : Array String := #[]
  if (← messageRole message) == b "tool" then
    if let some key := termKey (toolResultCallId message) then
      ids := ids.push key
  let providerMeta := both message "provider_meta"
  if providerMeta.isMap then
    let items := listItems
      ((providerMeta.get (b "responses_items")).default (providerMeta.get (a "responses_items")))
    for item in items do
      if item.isMap && both item "type" == b "function_call_output" then
        if let some key := termKey (both item "call_id") then
          ids := ids.push key
  return ids.toList

/-- Call ids emitted by an assistant message (native `tool_calls` and
`provider_meta.responses_items` `function_call`). -/
def messageInputCallIds (message : Term) : KernelM (List String) := do
  if (← messageRole message) != b "assistant" then return []
  return (assistantToolCallIds message).filterMap termKey

/-- Partition `live` into contiguous tool-closed groups using stackless loops.
A boundary between message `i` and `i+1` is valid iff no tool call from `<= i`
has a matching tool result or `function_call_output` at `> i`, message `i` is
not a paired pre-delivery attached to the following user input, AND message
`i+1` has `role == "user"`, `role == "assistant"`, or `role == "summary"`. -/
def toolClosedGroups (live : List Term) : KernelM (List (List Term)) := do
  let arr := live.toArray
  if arr.isEmpty then return []
  let mut latestOutput : Std.HashMap String Nat := {}
  for idx in [:arr.size] do
    for cid in ← messageOutputCallIds arr[idx]! do
      latestOutput := latestOutput.insert cid idx
  let mut pairedWithNext : Array Bool := Array.replicate arr.size false
  let mut currentUserSource : Term := nil
  for revIdx in [:arr.size] do
    let idx := arr.size - 1 - revIdx
    let msg := arr[idx]!
    if currentUserSource != nil && (← isPairedPreDelivery msg currentUserSource) then
      pairedWithNext := pairedWithNext.set! idx true
    else
      let role ← messageRole msg
      if role == b "user" && (← pick msg "no_wake") != a "true" then
        currentUserSource := both msg "source_message_id"
      else
        currentUserSource := nil
  let mut groups : Array (List Term) := #[]
  let mut current : Array Term := #[]
  let mut maxNeeded : Nat := 0
  for idx in [:arr.size] do
    let msg := arr[idx]!
    for cid in ← messageInputCallIds msg do
      match latestOutput.get? cid with
      | some outIdx => if outIdx > maxNeeded then maxNeeded := outIdx
      | none => pure ()
    current := current.push msg
    let isBoundary ←
      if idx + 1 == arr.size then pure true
      else if maxNeeded <= idx && !pairedWithNext[idx]! then do
        let nextRole ← messageRole arr[idx + 1]!
        pure (nextRole == b "user" || nextRole == b "assistant" || nextRole == b "summary" || nextRole == b "runtime")
      else pure false
    if isBoundary then
      groups := groups.push current.toList
      current := #[]
  if !current.isEmpty then
    groups := groups.push current.toList
  return groups.toList

/-- True iff `through` is the last message id of a tool-closed group in `live`. -/
def isToolClosedBoundary (live : List Term) (through : Term) : KernelM Bool := do
  let groups ← toolClosedGroups live
  for grp in groups do
    if let some lastMsg := grp.getLast? then
      if Term.numericEq (compactionMessageId lastMsg) through then
        return true
  return false

/-- Name → operation. Names match the Elixir functions they replace. -/
def table : OpTable :=
  [("compaction_live_messages", query liveMessages),
   ("request_live_messages", query requestLiveMessages),
   ("request_conversation_tail", requestConversationTail),
   ("compaction_admission", admission),
   ("compaction_context_prefix", query contextPrefix),
   ("provider_compaction_items", query providerCompactionItems),
   ("unfinished_activation_start_id", unfinishedActivationStartId),
   ("async_result_record", asyncResultRecord),
   ("adopted_llm_context?", predicate adoptedLlmContext),
   ("latest_user_input_message", query latestUserInputMessage)]

end VerifiedKernel.Session.CompactionQuery
