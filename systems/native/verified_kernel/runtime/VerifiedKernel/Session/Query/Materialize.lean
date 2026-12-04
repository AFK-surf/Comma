import VerifiedKernel.Session.Query.StateCore

/-! `State.materialize_pending_input_events/2`.

Every unacked queue item, up to the batch limit, joins the current activation in
queue order: people, bots, apps, schedules, Loops, runtime completions and
context-only messages alike, from any thread. No input waits for another
activation to end. -/

namespace VerifiedKernel.Session.StateQuery
open Data

/-- `Enum.find/2`. -/
def findFirst (f : Term → KernelM Bool) : List Term → KernelM Term
  | [] => pure nil
  | x :: rest => do if ← f x then pure x else findFirst f rest

/-- `Enum.any?/2` with the same early exit. -/
def anyOf (f : Term → KernelM Bool) : List Term → KernelM Bool
  | [] => pure false
  | x :: rest => do if ← f x then pure true else anyOf f rest

/-- `put_present/3`: absent for `nil` and for the empty binary. -/
def putPresent (target : Term) (name : String) (value : Term) : Term :=
  if value == nil || value == b "" then target else target.put (b name) value

def stringKeyed (entries : List (String × Term)) : Term :=
  .map (entries.map (fun pair => (b pair.1, pair.2)))

/-- Immutable work fields from the queue. Retry and wake bookkeeping are not input content. -/
def acceptedInput (item : Term) : Term :=
  .tuple [item.get (b "queue_id"), item.get (b "kind"),
    item.get (b "dedupe_key"), item.get (b "payload")]

/-- `Map.new` over the runtime event literal, dropping every `nil` value. -/
def runtimeEvent (sessionId item payload nextId : Term) : KernelM Term := do
  let wake ← queueWake item
  let dedupe ← access item (b "dedupe_key")
  let read (name : String) : KernelM Term := access payload (b name)
  let created := (← access item (b "created_at")).default (← read "created_at")
  let identity := ((← read "runtime_message_id").default (← read "source_message_id")).default dedupe
  let summary := (← read "summary").default (← read "content")
  let carried ← ["source_message_id", "content", "source_tool_call_id", "wait_id", "reason",
    "timeout_seconds", "deadline_ms", "source", "elapsed_ms", "overdue_ms", "tool_call_id",
    "tool_call_ids", "failed_tool_calls", "pending_external_callback_tool_calls",
    "failed_llm_call", "diagnostic_visibility", "public_summary", "visible_reply_origin",
    "trusted_origin", "trusted_origins", "trusted_origin_source_message_ids",
    "source_refs"].mapM (fun name => do return (name, ← read name))
  let entries : List (String × Term) :=
    [("type", b "runtime_message"), ("session_id", sessionId), ("from_queue", a "true"),
     ("message_id", nextId), ("runtime_message_id", identity),
     ("runtime_message_type", ← read "type"), ("dedupe_key", dedupe),
     ("summary", summary), ("accepted_input", acceptedInput item)] ++ carried ++
    [("no_wake", Term.bool (!wake)), ("created_at", created)]
  return stringKeyed (entries.filter (fun pair => pair.2 != nil))

/-- The delivery event literal. It keeps its `nil` values; only the three
`put_present/3` fields are conditional. -/
def deliveryEvent (sessionId item payload nextId : Term) : KernelM Term := do
  let wake ← queueWake item
  let dedupe ← access item (b "dedupe_key")
  let read (name : String) : KernelM Term := access payload (b name)
  let created := (← access item (b "created_at")).default (← read "created_at")
  let event := stringKeyed
    [("type", b "delivery"), ("session_id", sessionId), ("message_id", nextId),
     ("source_message_id", (← read "source_message_id").default dedupe),
     ("dedupe_key", dedupe), ("role", (← read "role").default (b "user")),
     ("content", ← read "content"), ("accepted_input", acceptedInput item),
     ("trusted_attachment_refs", ← read "trusted_attachment_refs"),
     ("trusted_origin", ← read "trusted_origin"),
     ("provider_reply_obligation", ← read "provider_reply_obligation"),
     ("no_wake", Term.bool (!wake)), ("from_queue", a "true"), ("created_at", created)]
  let event := putPresent event "billing_context" (← read "billing_context")
  let event := putPresent event "delivered_at_ms" (← read "delivered_at_ms")
  return putPresent event "input_time" (← read "input_time")

/-- `materialize_queue_item_event/4`: the event plus the next id and high watermark. -/
def queueItemEvent (sessionId item nextId hwm : Term) : KernelM (Term × Term × Term) := do
  let payload ← stringify ((← access item (b "payload")).default empty)
  let event ← if (← access item (b "kind")) == b "runtime_message" then
      runtimeEvent sessionId item payload nextId
    else deliveryEvent sessionId item payload nextId
  return (event, ← add nextId (i 1), ← maximum hwm nextId)

/-- `materialize_batch/3`: the admitted items, the queue-ack item, and the exact
consumes. Every unacked item joins, up to `limit`, so the ACK covers the whole
admitted prefix and nothing is consumed out of order. -/
def materializeBatch (_state : Term) (items : List Term) (limit : Int) :
    KernelM (List Term × Term × List Term) := do
  let selected := takeUpTo items limit
  return (selected, selected.getLast?.getD nil, [])

/-- `provider_activation_retry_events/2`: one durable retry budget per queued human input. -/
def activationRetryEvents (state : Term) (materialized : List Term) : KernelM (List Term) := do
  if !materialized.isEmpty then return []
  if (← field state "status") != a "idle" then return []
  if ← waiting state then return []
  if !((← failuresExhausted state) || (← modelNotificationParked state)) then return []
  if (← activeHumanSourceIds state).isEmpty then return []
  let found ← findFirst (fun item => do
    if ← humanSourceWakeable item then
      return (← access item (b "activation_retry_consumed")) != a "true"
    return false) (← unackedItems state)
  if found == nil then return []
  return [stringKeyed
    [("type", b "session_event"), ("session_id", ← field state "session_id"),
     ("kind", b "provider_activation_retry"),
     ("event", stringKeyed [("queue_id", ← queueItemId found)])]]

/-- Generate each selected record before the batch's queue retirement events. -/
def materializeItems (sessionId : Term) (items : List Term)
    (initial : List Term × Term × Term × Bool) : KernelM (List Term × Term × Term × Bool) :=
  items.foldlM (fun acc item => do
      let (events, nextId, hwm, wake) := acc
      let (event, nextId, hwm) ← queueItemEvent sessionId item nextId hwm
      return (event :: events, nextId, hwm, wake || (← queueWake item)))
    initial

/-- `State.materialize_pending_input_events/2`: `{events, wake?, hwm}`. -/
def materialize (state : Term) (limit : Int) : KernelM Term := do
  let sessionId ← field state "session_id"
  let (items, ackItem, consumes) ← materializeBatch state (← unackedItems state) limit
  let (events, _, hwm, wake) ← materializeItems sessionId items
    ([], (← field state "next_message_id").default (i 1), i 0, false)
  let events := events.reverse
  let ackEvents ← if ackItem == nil then pure [] else do
    pure [stringKeyed [("type", b "queue_ack"), ("session_id", sessionId),
      ("queue_ack_id", ← queueItemId ackItem)]]
  let consumeEvents ← consumes.mapM (fun item => do
    return stringKeyed [("type", b "queue_consume"), ("session_id", sessionId),
      ("queue_id", ← queueItemId item)])
  let retries ← activationRetryEvents state events
  return .tuple [list (events ++ ackEvents ++ consumeEvents ++ retries),
    Term.bool (wake || !retries.isEmpty), hwm]


end VerifiedKernel.Session.StateQuery
