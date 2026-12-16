import VerifiedKernel.Session.Async
import VerifiedKernel.Session.Queue
import VerifiedKernel.Session.ProviderReplies

namespace VerifiedKernel.Session
open Data

def bounded (value : Term) (limit : Nat) : Term :=
  match value with
  | .binary raw =>
    if (String.fromUTF8? raw).isNone then b "" else
      let bytes := trim raw
      if bytes.size ≤ limit then .binary bytes else b ""
  | _ => b ""

def putBounded (target key value : Term) (limit : Nat) : Term :=
  let value := bounded value limit
  if value == b "" then target else target.put key value

def obligationKey (target : Term) : KernelM Term := do
  let parts := if target.get (b "kind") == b "task_card" then
      [target.get (b "provider"), b "task_card", target.get (b "conversation_id")]
    else [target.get (b "provider"), target.get (b "connect_id"), target.get (b "channel"), target.get (b "thread_ts")] ++
      (if (target.get (b "epoch")).isInteger then [target.get (b "epoch")] else [])
  let some bytes ← Json.encode (list parts) | fail "invalid_term"
  return .binary (hex (← digest bytes))

/-- The source ids an entry answers for: bounded, present binaries, unique. -/
def entrySources (value : Term) : List Term :=
  uniq ((wrap value).filter (fun id => match id with
    | .binary raw => raw.size > 0 && raw.size ≤ 256
    | _ => false))

/-- An entry of the activation source ledger, normalized. A `task_card` entry is
one owed Slack Task card. Any other entry is one destination a person of the
open activation waits on: `provider`, `connect_id`, `channel` (the chat or
conversation) and `thread_ts` (empty outside a thread) identify it; Slack keeps
its exact thread. `source_message_ids` and `trusted_origin` say who waits there. -/
def normalizeObligation (value : Term) : KernelM Term := do
  if !value.isMap then return nil
  let raw ← stringify value
  let kind := bounded (← Data.event raw "kind") 32
  if kind != b "" && kind != b "task_card" then return nil
  let provider := bounded (← Data.event raw "provider") 32
  if provider == b "" then return nil
  if kind == b "task_card" then
    if provider != b "slack" then return nil
    let conversation := bounded (← Data.event raw "conversation_id") 128
    if conversation == b "" then return nil
    let base := Term.map [(b "provider", b "slack"), (b "kind", b "task_card"), (b "conversation_id", conversation)]
    let target := putBounded base (b "connect_id") (← Data.event raw "connect_id") 256
    let target := putBounded target (b "channel") (← Data.event raw "channel") 128
    let target := putBounded target (b "thread_ts") (← Data.event raw "thread_ts") 64
    return target.put (b "key") (← obligationKey target)
  else
    let connect := bounded (← Data.event raw "connect_id") 256
    let channel := bounded (← Data.event raw "channel") 128
    if channel == b "" then return nil
    let thread := bounded (← Data.event raw "thread_ts") 64
    let target := Term.map [(b "provider", provider), (b "connect_id", connect), (b "channel", channel), (b "thread_ts", thread)]
    let epoch ← Data.event raw "epoch"
    let target := if epoch.isInteger then target.put (b "epoch") epoch else target
    let target := target.put (b "key") (← obligationKey target)
    let sources := entrySources (← Data.event raw "source_message_ids")
    let target := if sources.isEmpty then target else target.put (b "source_message_ids") (list sources)
    let origin ← Data.event raw "trusted_origin"
    let target := if origin.isMap then target.put (b "trusted_origin") origin else target
    let targets := (wrap (← Data.event raw "targets")).filter Term.isMap
    let target := if targets.isEmpty then target else target.put (b "targets") (list targets)
    let opened ← Data.event raw "message_id"
    let target := if opened.isInteger then target.put (b "message_id") opened else target
    let answers ← Data.event raw "answers_prompt"
    return if answers.isBinary then target.put (b "answers_prompt") answers else target

@[inline] def obligationValue (value : Term) (key : String) : Term :=
  (value.get (b key)).default (value.get (a key))

def obligationMap (state : Term) : Term :=
  let value := obligationValue state "activation_sources"
  if value.isMap then value else empty

def addObligation (state raw : Term) : KernelM Term := do
  let target ← normalizeObligation raw
  if target.isMap && target.has (b "key") then
    write state [("activation_sources", (obligationMap state).put (target.get (b "key")) target)]
  else pure state

/-- `Map.get(map, "key") || Map.get(map, :key)` as text, or `""`. -/
private def originText (value : Term) (key : String) : KernelM Term := do
  let v := obligationValue value key
  if v == nil then return b ""
  match v with
  | .binary _ | .integer _ | .atom _ => stringChars v
  | _ => return b ""

/-- An origin whose sender is a person waiting for an answer: a provider user or
a Comma user. Bots, apps, schedules, Loops and agents ask nothing of the
activation that a reply must settle. -/
def personOrigin (origin : Term) : KernelM Bool := do
  if !origin.isMap then return false
  let actor ← originText origin "source_actor_type"
  if !(actor == b "provider_user" || actor == b "user") then return false
  return (← originText origin "provider") != b ""

private def firstText (context : Term) : List String → KernelM Term
  | [] => pure (b "")
  | key :: rest => do
    let v ← originText context key
    if v != b "" then pure v else firstText context rest

/-- The destination a person's input waits on: one entry per place and thread,
so every input of one thread shares the entry and one reply there answers it. -/
def destinationOf (origin source : Term) : KernelM Term := do
  let provider ← originText origin "provider"
  if provider == b "internal" then
    return .map [(b "provider", provider), (b "connect_id", b ""),
      (b "channel", ← originText origin "conversation_id"), (b "thread_ts", b "")]
  let context := obligationValue origin "provider_context"
  let context := if context.isMap then context else empty
  let channel ← firstText context ["channel_id", "chat_id", "wechat_id", "open_chat_id", "conversation_id"]
  let thread ← firstText context (if provider == b "slack" then ["thread_ts", "message_ts"]
    else ["thread_ts", "message_thread_id", "root_message_id"])
  -- A place the origin does not name is this input alone.
  let channel := if channel == b "" then (match source with
    | .binary raw => .binary ("source:".toUTF8 ++ raw) | _ => b "") else channel
  return .map [(b "provider", provider), (b "connect_id", ← firstText context ["connect_id"]),
    (b "channel", channel), (b "thread_ts", thread)]

/-- The exact reply operations a person's origin admits: its provider's
route, Telegram's chat send, or the Comma conversation. -/
def originTargets (origin : Term) : KernelM (List Term) := do
  let provider ← originText origin "provider"
  let actor ← originText origin "source_actor_type"
  if provider == b "internal" then
    let conversation ← originText origin "conversation_id"
    if actor != b "user" || (← originText origin "conversation_kind") != b "user_chat" ||
        conversation == b "" then return []
    return [.map [(b "tool", b "im_api.internal.send_message"),
      (b "params", .map [(b "connect_id", b "internal"), (b "conversation_id", conversation)])]]
  let context := obligationValue origin "provider_context"
  if actor != b "provider_user" || !context.isMap then return []
  let connect ← originText context "connect_id"
  if connect == b "" then return []
  if provider == b "telegram" then
    let chat ← firstText context ["chat_id", "channel_id"]
    if chat == b "" then return []
    return [.map [(b "tool", b "im_api.telegram.send_message"), (b "params", .map [(b "connect_id", connect),
      (b "chat_id", chat), (b "message_thread_id", ← originText context "message_thread_id")])]]
  let some route := ProviderReplies.routeFor provider | return []
  let mut params := Term.map [(b "connect_id", connect)]
  for param in route.params do
    let value ← originText context param.contextKey
    let value ← match value, param.fallbackKey with
      | .binary raw, some key => if raw.isEmpty then originText context key else pure value
      | _, _ => pure value
    if value == b "" then return []
    params := params.put (b param.name) value
  return route.operations.map (fun operation => Term.map
    [(b "tool", b ("im_api." ++ route.provider ++ "." ++ operation)), (b "params", params)])

/-- The operations whose success puts a message in front of the people of a place. -/
def sendOperations : List String :=
  ["send_message", "send_text", "send_dm", "reply_message", "reply_text", "reply_image",
   "reply_file", "reply_video", "post_message", "post_channel_message", "say", "send_photo",
   "send_document", "send_image", "send_file", "upload_file"]

/-- The provider and operation of an `im_api.<provider>.<operation>` send. -/
def sendOperation (operation : Term) : Option (ByteArray × String) :=
  match operation with
  | .binary raw =>
    match (String.fromUTF8? raw).map (fun name => name.splitOn ".") with
    | some ["im_api", provider, op] => if sendOperations.contains op then some (provider.toUTF8, op) else none
    | _ => none
  | _ => none

/-! ## Provider egress

A send settles a ledger entry only by where it went: the provider seam records
an egress fact (`provider_reply_obligation_resolved` with `egress`) once the
provider confirmed the send, at the moment it confirmed it (an async send at its
completion), whichever path sent it. The fact names the provider, connection,
chat, thread and the message it replied to, and the call that sent it. The
same matcher answers `send_resolves` for a send not made yet
(`FollowupReplyGuard`). -/

/-- The parameters that name a send's chat, thread and quoted message. -/
private def chatKeys : List String :=
  ["channel", "channel_id", "chat_id", "conversation_id", "open_chat_id", "receive_id", "wechat_id"]
private def threadKeys : List String := ["thread_ts", "message_thread_id", "root_id"]
private def replyKeys : List String := ["reply_to_message_id", "reply_to", "message_id"]
/-- Every parameter that may name the place of a send (a DM names its person). -/
private def placeKeys : List String := chatKeys ++ ["user_id", "open_id"]

/-- Where a send of `provider` with `params` went. The provider's answer
(`result`) speaks over the parameters for the chat and thread it confirmed;
the quoted message comes from the request alone (an answer's message id is
the new message's). -/
def egressOf (provider params result : Term) : KernelM Term := do
  let params := if params.isMap then params else empty
  let result := if result.isMap then result else empty
  let confirmed ← firstText result chatKeys
  let chat ← if confirmed != b "" then pure confirmed else firstText params chatKeys
  let confirmedThread ← firstText result ["thread_ts", "message_thread_id"]
  let thread ← if confirmedThread != b "" then pure confirmedThread else firstText params threadKeys
  let places ← placeKeys.filterMapM (fun key => do
    let value ← originText params key
    return if value == b "" then none else some value)
  let places := uniq (if chat == b "" then places else chat :: places)
  -- Whom the provider says the message reached when it narrowed the audience
  -- (a Comma Message's delivery filter); absent, everyone at the place.
  let reached := obligationValue (obligationValue result "delivered_to") "participant_ids"
  let base := Term.map [(b "provider", provider), (b "connect_id", ← originText params "connect_id"),
    (b "chat", chat), (b "places", list places), (b "thread", thread),
    (b "reply_to", ← firstText params replyKeys)]
  return if reached.isList then base.put (b "participant_ids") reached else base

/-- The provider of an `im_api.<provider>.<operation>` operation, as text. -/
private def providerOf (operation : Term) : Term :=
  match operation with
  | .binary raw =>
    match (String.fromUTF8? raw).map (fun name => name.splitOn ".") with
    | some ["im_api", provider, _] => b provider
    | _ => b ""
  | _ => b ""

/-- An egress that is one of the entry's exact reply operations: it quotes the
message a target quotes, or goes to a target's chat and thread when the target
quotes none. -/
def egressExact (entry egress : Term) : KernelM Bool :=
  (wrap (obligationValue entry "targets")).anyM (fun target => do
    let tool := obligationValue target "tool"
    if providerOf tool != obligationValue egress "provider" then return false
    let expected ← egressOf (providerOf tool) (obligationValue target "params") nil
    -- Another connection of the provider is another workspace.
    let connect := obligationValue expected "connect_id"
    let sent := obligationValue egress "connect_id"
    if connect != b "" && sent != b "" && connect != sent then return false
    let quoted := obligationValue expected "reply_to"
    if quoted != b "" then return quoted == obligationValue egress "reply_to"
    let chat := obligationValue expected "chat"
    -- A route that names no chat replies where its connection talks (WeChat):
    -- the same reply operation through the same connection is exact.
    if chat == b "" then return tool == obligationValue egress "operation"
    return chat == obligationValue egress "chat" &&
      obligationValue expected "thread" == obligationValue egress "thread")

/-- An entry whose origin names no place: it stands for its input alone. -/
def aloneEntry (entry : Term) : Bool :=
  match obligationValue entry "channel" with
  | .binary raw => "source:".toUTF8.toList.isPrefixOf raw.toList
  | _ => false

/-- The entry's inputs a narrowed egress reached: those whose sender is among
the participants the provider delivered to. -/
def reachedSources (entry egress : Term) : List Term :=
  let reached := wrap (obligationValue egress "participant_ids")
  uniq ((wrap (obligationValue entry "targets")).filterMap (fun target =>
    let sender := obligationValue target "participant"
    if sender.isBinary && reached.contains sender then some (obligationValue target "source") else none))

/-- Whether an egress reaches an entry: exactly, or at its place and thread (a
message outside a thread answers only an input outside a thread). -/
def egressAnswers (entry egress : Term) : KernelM Bool := do
  if obligationValue entry "kind" == b "task_card" then return false
  if obligationValue entry "provider" != obligationValue egress "provider" then return false
  -- A message the provider narrowed answers only the inputs whose sender it
  -- reached; an input that names no sender is not reached.
  if (obligationValue egress "participant_ids").isList && (reachedSources entry egress).isEmpty then
    return false
  if ← egressExact entry egress then return true
  let channel := obligationValue entry "channel"
  if !aloneEntry entry && !(wrap (obligationValue egress "places")).contains channel then return false
  -- A send through another connection of the provider reaches another workspace.
  let connect := obligationValue egress "connect_id"
  let entryConnect := obligationValue entry "connect_id"
  if connect != b "" && entryConnect.isBinary && entryConnect != b "" && connect != entryConnect then return false
  let thread := obligationValue egress "thread"
  if thread != b "" then return thread == obligationValue entry "thread_ts"
  let context := obligationValue (obligationValue entry "trusted_origin") "provider_context"
  let context := if context.isMap then context else empty
  return (← firstText context ["thread_ts", "message_thread_id", "root_message_id"]) == b ""

/-- The egress fact of a send the provider confirmed: `nil` for an operation
that sends nothing. -/
def egressEvent (sessionId operation params result callId : Term) (round : Term := nil) :
    KernelM Term := do
  let some _ := sendOperation operation | return nil
  let event := Term.map [(b "type", b "provider_reply_obligation_resolved"), (b "session_id", sessionId),
    (b "egress", (← egressOf (providerOf operation) params result).put (b "operation") operation),
    (b "outcome", b "answered")]
  let event := if callId.isBinary then event.put (b "tool_call_id") callId else event
  -- The transcript round the send belongs to, as the host knew it: it stays
  -- known after compaction removed the round's record.
  return if round.isInteger then event.put (b "round") round else event

/-- The transcript id of the assistant round that made call `id`, else `nil`. -/
def callRound (state id : Term) : Term :=
  if !id.isBinary then nil else
  let messages := wrap ((obligationValue state "messages").default (list []))
  match messages.find? (fun message => obligationValue message "role" == b "assistant" &&
      (wrap (obligationValue message "tool_calls")).any (fun tool => obligationValue tool "id" == id)) with
  | some message => obligationValue message "id"
  | none => nil

/-- The round a resolution belongs to: the one its event names (a send's
egress fact), else the round that made its call. -/
def eventRound (state event : Term) : KernelM Term := do
  let round ← Data.event event "round"
  if round.isInteger then return round
  return callRound state (← Data.event event "tool_call_id")

/-- The entry a `provider_reply_obligation_resolved` event resolves: the key it
names; else the entry a confirmed send reached (its `egress`);
else the entry of the source a Task now carries (`source_message_id`), or the
only person's when the Task names none. `nil` resolves nothing. -/
def resolvedKey (state event : Term) : KernelM Term := do
  let key ← Data.event event "obligation_key"
  if key.isBinary then return key
  let people := ((← entries (obligationMap state)).map Prod.snd).filter
    (fun entry => obligationValue entry "kind" != b "task_card")
  let egress ← Data.event event "egress"
  if egress.isMap then
    let call ← Data.event event "tool_call_id"
    -- A runtime notice answers the entry it was reserved for.
    let notices := wrap ((obligationValue (obligationValue state "runtime_failure_reply") "notices").default (list []))
    match notices.find? (fun notice => call.isBinary && obligationValue notice "tool_call_id" == call) with
    | some notice =>
      let key := obligationValue notice "key"
      if ((obligationMap state).get key).isMap then return key
    | none => pure ()
    let reached ← people.filterM (fun entry => egressAnswers entry egress)
    -- A send that is none of an entry's exact reply operations reaches it only
    -- by its place (or, without a place, by its provider): it counts only when
    -- no other entry is reached that way, else the send names none of them.
    let loose ← reached.filterM (fun entry => do return !(← egressExact entry egress))
    let reached := if loose.length > 1 then reached.filter (fun entry => !loose.contains entry) else reached
    -- Of several entries at one place, the reply answers one its round saw.
    let sent ← eventRound state event
    let seen := reached.filter (fun entry => match obligationValue entry "message_id", sent with
      | .integer opened, .integer round => opened ≤ round
      | _, _ => false)
    return match seen ++ reached with | entry :: _ => entry.get (b "key") | [] => nil
  if (← Data.event event "handed_off") == a "true" then
    let source ← Data.event event "source_message_id"
    let carried := if source.isBinary && source != b "" then
        people.filter (fun entry => (wrap (obligationValue entry "source_message_ids")).contains source)
      else if people.length == 1 then people else []
    return match carried with | entry :: _ => entry.get (b "key") | [] => nil
  return nil

/-- The open entries in key order. -/
def ledgerOpen (state : Term) : KernelM (List Term) := do
  let targets := (← entries (obligationMap state)).map Prod.snd
  sortBy targets (fun target => Data.event target "key")

/-- What the model is told about the people still waiting. -/
def ledgerWaiting (state : Term) : KernelM Term := do
  let open_ ← ledgerOpen state
  return list (open_.map (fun entry =>
    if obligationValue entry "kind" == b "task_card" then
      Term.map [(b "owed", b "task_card"), (b "conversation_id", obligationValue entry "conversation_id")]
    else
      let base := Term.map [(b "provider", obligationValue entry "provider"), (b "place", obligationValue entry "channel"),
        (b "thread", obligationValue entry "thread_ts"),
        (b "source_message_ids", (obligationValue entry "source_message_ids").default (list []))]
      match wrap (obligationValue entry "targets") with
      | primary :: _ =>
        let tool := obligationValue primary "tool"
        let params := obligationValue primary "params"
        if tool.isBinary && params.isMap then
          base.put (b "reply_target") (Term.map [(b "tool", tool), (b "params", params)])
        else base
      | [] => base))

/-- The owed Task cards. -/
def cardCount (state : Term) : KernelM Nat := do
  return ((← entries (obligationMap state)).filter (fun pair => obligationValue pair.2 "kind" == b "task_card")).length

/-- The prompt a person's answer may reply to: the latest interactive prompt
that left this entry's person waiting (`activation_source_awaiting`). -/
private def awaitedPrompt (state key : Term) : KernelM Term := do
  let facts := wrap ((state.get (a "events")).default (list []))
  match facts.reverse.find? (fun fact => obligationValue fact "kind" == b "activation_source_awaiting" &&
      obligationValue (obligationValue fact "event") "obligation_key" == key) with
  | some fact => return obligationValue (obligationValue fact "event") "tool_call_id"
  | none => return nil

/-- The entry a delivered person's input opens, or extends while it is open, for
`addObligation`; `nil` for any other input. Its sources accumulate, the latest
origin speaks for it, and the earliest input still waiting opened it. An answer
to an interactive prompt opens it again, naming the prompt. -/
def sourceEntry (state message : Term) : KernelM Term := do
  if obligationValue message "role" != b "user" || obligationValue message "no_wake" == a "true" then return nil
  let origin := obligationValue message "trusted_origin"
  if !(← personOrigin origin) then return nil
  let source := obligationValue message "source_message_id"
  if !source.isBinary || source == b "" then return nil
  -- Each input's exact reply operations stay with the entry, newest first,
  -- so a reply to any of its inputs answers it.
  -- A Comma input names its sender (`source_participant_id`): a filtered
  -- Message answers only the inputs of the people it reached.
  let sender := obligationValue origin "source_participant_id"
  let targets := (← originTargets origin).map (fun target =>
    let target := target.put (b "source") source
    if sender.isBinary then target.put (b "participant") sender else target)
  let place ← destinationOf origin source
  -- Input after a stopped activation reserved its notices opens an entry of
  -- its own: the notice answers only the inputs it was reserved for.
  let attempt := state.get (a "runtime_failure_reply")
  let stopped := attempt.isMap && (attempt.get (b "assistant_id")).isInteger
  let place := if stopped then place.put (b "epoch") (attempt.get (b "assistant_id")) else place
  let target ← normalizeObligation (place
    |>.put (b "source_message_ids") (list [source]) |>.put (b "trusted_origin") origin
    |>.put (b "targets") (list targets))
  if !(target.isMap && target.has (b "key")) then return nil
  -- Once the stopped activation settled, later input of the place joins the
  -- entry its input opened during the notice: one place, one entry again.
  let samePlace := fun (entry : Term) => ["provider", "connect_id", "channel", "thread_ts"].all
    (fun name => obligationValue entry name == obligationValue target name)
  let open_ := (← entries (obligationMap state)).map Prod.snd
  let joined := if stopped || ((obligationMap state).get (target.get (b "key"))).isMap then none
    else open_.find? (fun entry =>
      obligationValue entry "kind" != b "task_card" && (obligationValue entry "epoch").isInteger && samePlace entry)
  let target := match joined with
    | some (entry : Term) => (target.put (b "key") (entry.get (b "key"))).put (b "epoch") (entry.get (b "epoch"))
    | none => target
  let key := target.get (b "key")
  let previous := (obligationMap state).get key
  let sources := entrySources (list (wrap (previous.get (b "source_message_ids")) ++ [source]))
  let earlier := (wrap (previous.get (b "targets"))).filter (fun old =>
    Term.isMap old && obligationValue old "source" != source)
  let target := target.put (b "targets") (list (targets ++ earlier))
  let opened := (previous.get (b "message_id")).default (obligationValue message "id")
  let target := if opened.isInteger then target.put (b "message_id") opened else target
  let prompt ← if previous.isMap then pure nil else awaitedPrompt state key
  let target := if prompt.isBinary then target.put (b "answers_prompt") prompt else target
  return target.put (b "source_message_ids") (list sources)

def queuedObligations (state : Term) : KernelM (List Term) :=
  (wrap (obligationValue state "input_queue")).foldlM (fun acc item => do
    let payload := obligationValue item "payload"
    let target ← normalizeObligation (obligationValue payload "provider_reply_obligation")
    return if target.has (b "key") then acc ++ [target.get (b "key")] else acc) []

/-- Every open entry fences the ACK: a person still waits, or a Task card is owed. -/
def obligationBlocking (state : Term) : Bool :=
  match obligationMap state with
  | .map xs => !xs.isEmpty
  | _ => false

/-- The transcript id of the person input that carried `source`. -/
private def inputId (messages : List Term) (source : Term) : Term :=
  match messages.find? (fun message => obligationValue message "role" == b "user" &&
      obligationValue message "source_message_id" == source) with
  | some message => obligationValue message "id"
  | none => nil

/-- The trusted origin of the person input that carried `source`. -/
private def inputOrigin (messages : List Term) (source : Term) : Term :=
  match messages.find? (fun message => obligationValue message "role" == b "user" &&
      obligationValue message "source_message_id" == source) with
  | some message => obligationValue message "trusted_origin"
  | none => nil

/-- What an entry keeps open after its resolution, `nil` when nothing: a Task
hands off only the request it names, a silence or an external runtime's turn
only the requests it names, and a reply answers only the inputs its assistant round could see. An
input that reached the destination while the reply was still in flight keeps
the entry open with that input alone. When the reply names its call but
compaction removed that round, which inputs it saw is unknown, and the entry
stays open as it was. -/
def remainingEntry (state key event : Term) : KernelM Term := do
  let entry := (obligationMap state).get key
  if !entry.isMap || obligationValue entry "kind" == b "task_card" then return nil
  let sources := entrySources (obligationValue entry "source_message_ids")
  let messages := wrap ((obligationValue state "messages").default (list []))
  -- A resolution that names the requests it settles (a silence, or an
  -- external runtime's turn) leaves the entry's other requests open.
  let declined := entrySources (← Data.event event "source_message_ids")
  let call ← Data.event event "tool_call_id"
  let kept ← if (← Data.event event "handed_off") == a "true" then do
      let source ← Data.event event "source_message_id"
      pure (if source.isBinary && source != b "" then sources.filter (· != source) else [])
    else if !declined.isEmpty then pure (sources.filter (fun source => !declined.contains source))
    else do
      match ← eventRound state event with
      | .integer round => pure (sources.filter (fun source => match inputId messages source with
          | .integer x => x > round
          | _ => false))
      | _ =>
        -- Only a round that compaction removed is unknown; a runtime notice
        -- or a host send has no round, and answers the whole entry.
        let compacted := (obligationValue state "compacted_through").default (i 0)
        let opened := (obligationValue entry "message_id").default (i 0)
        let notice := match call with
          | .binary raw => "runtime-failure-reply:".toUTF8.toList.isPrefixOf raw.toList
          | _ => false
        let lost := call.isBinary && !notice && compacted.isInteger && opened.isInteger &&
          integerValue compacted > 0 && integerValue compacted ≥ integerValue opened
        pure (if lost then sources else [])
  -- A narrowed egress leaves open the inputs of the people it did not reach.
  let egress ← Data.event event "egress"
  let kept := if (obligationValue egress "participant_ids").isList then
      let reached := reachedSources entry egress
      uniq (kept ++ sources.filter (fun source => !reached.contains source))
    else kept
  if kept.isEmpty then return nil
  let ids := kept.filterMap (fun source => match inputId messages source with
    | .integer x => some x
    | _ => none)
  let opened := match ids.min? with
    | some x => i x
    | none => obligationValue entry "message_id"
  -- What stays open keeps only the reply operations of its own inputs, and
  -- the latest of its own inputs speaks for it.
  let targets := (wrap (obligationValue entry "targets")).filter (fun target =>
    match obligationValue target "source" with
    | .binary _ => kept.contains (obligationValue target "source")
    | _ => true)
  let origin := (kept.reverse.map (inputOrigin messages)).find? Term.isMap
  let entry := (entry.put (b "source_message_ids") (list kept)).put (b "targets") (list targets)
  let entry := match origin with | some origin => entry.put (b "trusted_origin") origin | none => entry
  return if opened.isInteger then entry.put (b "message_id") opened else entry

/-- The table after a resolution: `rest`, or `rest` with the entry left open. -/
def reopenEntry (rest key left : Term) : KernelM Term :=
  if left.isMap then put rest key left else pure rest

/-- A resolution closes its entry, except what `remainingEntry` keeps open. -/
def obligationResolve (state key event : Term) : KernelM Term := do
  if !key.isBinary then return state
  let rest ← remove (obligationMap state) key
  let left ← remainingEntry state key event
  write state [("activation_sources", ← reopenEntry rest key left)]

/-- Admit cards only while their gate is open and capacity remains. -/
def obligationCard (state conversation limit : Term) : KernelM Term := do
  let targets := (← entries (obligationMap state)).map Prod.snd
  let targets ← sortBy targets (fun target => Data.event target "key")
  let replies := targets.filter (fun target =>
    let kind := obligationValue target "kind"
    (kind == nil || kind == b "") && obligationValue target "provider" == b "slack")
  if replies.isEmpty || !limit.isInteger || integerValue limit ≤ 0 then return state
  let base := Term.map [(b "provider", b "slack"), (b "kind", b "task_card"), (b "conversation_id", conversation)]
  let raw ← match replies with
    | [only] => merge base (select only ["connect_id", "channel", "thread_ts"])
    | _ => pure base
  let target ← normalizeObligation raw
  if !target.has (b "key") then return state
  let key := target.get (b "key")
  let obligations := obligationMap state
  let queued ← queuedObligations state
  let occupied := uniq ((← entries obligations).map Prod.fst ++ queued)
  if obligations.has key || Int.ofNat occupied.length < integerValue limit then
    write state [("activation_sources", obligations.put key target)]
  else pure state

def presentString (value : Term) : Bool := value.isBinary && value != b ""

@[inline] def scopeValue (value : Term) (key : String) : Term :=
  if value.has (b key) then value.get (b key) else value.get (a key)

def validResponseIdentity (value : Term) : Bool :=
  match value with
  | .binary bytes =>
    bytes.size == 28 && bytes.extract 0 4 == "rsp_".toUTF8 &&
      (bytes.extract 4 28).toList.all (fun byte =>
        let n := byte.toNat
        (65 ≤ n && n ≤ 90) || (97 ≤ n && n ≤ 122) || (48 ≤ n && n ≤ 57) || n == 45 || n == 95)
  | _ => false

def validScope (scope : Term) : Bool :=
  let ids := scopeValue scope "source_message_ids"
  let messages := scopeValue scope "source_messages"
  validResponseIdentity (scopeValue scope "response_identity") &&
    presentString (scopeValue scope "conversation_id") &&
    match ids, messages with
    | .list ids, .list messages =>
      !ids.isEmpty && ids.all presentString && uniq ids == ids &&
        messages.length == ids.length && messages.map (fun message => scopeValue message "source_message_id") == ids
    | _, _ => false

/-- A person's input after `hwm` reached the transcript. -/
def laterPersonInput (state hwm : Term) : KernelM Bool := do
  if !hwm.isInteger then return false
  let messages := wrap ((← field state "messages").default (list []))
  return messages.any (fun message =>
    let get := fun key => (message.get (a key)).default (message.get (b key))
    integerValue (get "id") > integerValue hwm && get "role" == b "user" && get "no_wake" != a "true")

/-- The repair an event leaves: none once completed or aborted; the current one
when a person's input reached the transcript after the tail the event judged
(a round that began before that input; the input already cleared the repair,
and the older decision does not return); else the event's. -/
def repairAfter (state event repair : Term) : KernelM Term := do
  if [b "completed", b "aborted"].contains (← Data.event event "status") then return nil
  if ← laterPersonInput state (← Data.event event "diagnostic_hwm") then
    return ← field state "visible_reply_repair"
  return repair

def replyRepair (state event : Term) : KernelM Term := do
  let repair := select event ["status", "attempts", "revision", "diagnostic_hwm", "completed_at_hwm", "public_summary", "created_at"] true
  let current ← repairAfter state event repair
  let updated ← write state [("visible_reply_repair", current)]
  let seq ← add ((← field updated "last_seq").default (i 0)) (i 1)
  let fact := repair.put (b "kind") (b "visible_reply_repair") |>.put (b "seq") seq
  let events ← append ((← field updated "events").default (list [])) (list [fact])
  let time := (← Data.event event "created_at").default (← field updated "last_activity_at")
  write updated [("events", events), ("last_seq", seq), ("llm_failure_streak", nil), ("last_activity_at", metadataSeconds time)]

def replyIntent (state event : Term) : KernelM Term := do
  let intent ← stringify (select event ["assistant_message_id", "content", "scope", "idempotency_key", "created_at"])
  let time := (← Data.event event "created_at").default (← field state "last_activity_at")
  write state [("visible_reply_intent", intent), ("last_activity_at", metadataSeconds time)]

def retireIntent (state event : Term) : KernelM Term := do
  let intent ← field state "visible_reply_intent"
  let current ← if intent.isMap then alias intent (b "idempotency_key") (a "idempotency_key") else pure nil
  if current.isBinary && current == (← Data.event event "idempotency_key") then
    write state [("visible_reply_intent", nil)]
  else pure state

def activationStarted (state raw : Term) : KernelM Term := do
  let scope ← stringify raw
  if validScope scope then
    write state [("visible_reply_activation_scope", scope), ("last_activity_at", ← field state "last_activity_at")]
  else pure state

def activationFinished (state identity : Term) : KernelM Term := do
  let scope ← field state "visible_reply_activation_scope"
  let current ← if scope.isMap then alias scope (b "response_identity") (a "response_identity") else pure nil
  if current.isBinary && current == identity then write state [("visible_reply_activation_scope", nil)] else pure state

/-- The value an advancing ACK leaves behind: `cleared`, or the stored value.
A named choice over unconditional reads, not a monadic `if` per field: each
`let x ← if …` duplicates the rest of the reducer into both branches, and the
append-only and ledger-frame walkers cannot digest that term past five fields. -/
def clearedWhen (advanced : Bool) (cleared value : Term) : Term := if advanced then cleared else value

/-- Whether an entry fences an ACK to `hwm`: a person whose input is at or below
it, or an owed Task card. -/
def fences (hwm : Int) (entry : Term) : Bool :=
  match entry.get (b "message_id") with
  | .integer opened => obligationValue entry "kind" == b "task_card" || opened ≤ hwm
  | _ => true

/-- An open ledger entry at or below the ACK prevents it: an activation ends only
when every person in it has an outcome and no Task card is owed. Entries of
later input stay for the next activation. An ACK marked
`keep_round_budget` does not start the round budget over: only fresh input
does that. A model-failure ACK carries the mark. -/
def sessionAck (state event : Term) : KernelM Term := do
  let previous ← field state "last_ack_message_id"
  let next ← maximum previous ((← Data.event event "last_ack_message_id").default (i 0))
  let advanced ← greater next previous
  let pairs ← entries (obligationMap state)
  if next != previous && pairs.any (fun pair => fences (integerValue next) pair.2) then return state
  let keepRounds := (← Data.event event "keep_round_budget") == a "true"
  -- Entries of later input outlive the ACK.
  let kept := pairs.filter (fun pair => !fences (integerValue next) pair.2)
  let obligations := clearedWhen advanced (.map kept) (← field state "activation_sources")
  let sources := clearedWhen advanced (list []) (← field state "active_source_message_ids")
  let scope := clearedWhen advanced nil (← field state "visible_reply_activation_scope")
  let egress := clearedWhen advanced empty ((← field state "visible_reply_egress_facts").default empty)
  let streak := clearedWhen advanced nil (← field state "runaway_unsettled_streak")
  let rounds := clearedWhen (advanced && !keepRounds) nil (← field state "input_round_streak")
  let attempt ← field state "runtime_failure_reply"
  let attempt := if attempt.isMap && integerValue next ≥ integerValue (attempt.get (b "assistant_id")) then nil else attempt
  write state [("last_ack_message_id", next), ("activation_sources", obligations),
    ("active_source_message_ids", sources), ("visible_reply_activation_scope", scope),
    ("visible_reply_egress_facts", egress), ("runaway_unsettled_streak", streak), ("input_round_streak", rounds),
    ("runtime_failure_reply", attempt)]

def waitExact (state id : Term) : KernelM Bool := do
  let wait := state.get (a "wait")
  if !wait.isMap then return false
  let raw := (← Data.event wait "tool_call_id") :: wrap (← Data.event wait "tool_call_ids")
  let ids := uniq (raw.filter presentString)
  if (← Data.event wait "source") != b "auto_wait" || !ids.any (· == id) then return false
  ids.allM (fun key => do
    match ← resolveResult state key with
    | .tuple [.atom "ok", record] => return terminal record
    | .tuple [.atom "archived", .integer seq] => return seq > 0
    | _ => return false)

def waitClear (state event : Term) : KernelM Term := do
  let id := event.get (b "tool_call_id")
  if presentString id then
    if !(← waitExact state id) then return state
  pruneResultRefs (← write state [("wait", nil)])

end VerifiedKernel.Session
