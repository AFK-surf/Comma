import VerifiedKernel.Session.Ops
import VerifiedKernel.Session.Kernel
import VerifiedKernel.Session.Query.StateCore
import VerifiedKernel.Session.Query.Reply

/-! Session queries ported from SalixAgent.OrganizationScopes and the activation
projection `SalixAgent.ProjectKnowledgeContext` reads before it calls its
provider. See the README query catalog. -/

namespace VerifiedKernel.Session.ProvenanceQuery
open Data

/-! ## Field readers

A present key answers with its value, `nil` included. -/

/-- `ProjectKnowledgeContext.value/3`: the atom key, the string key, the default. -/
@[inline] def pv (value : Term) (key : String) (fallback : Term := nil) : Term :=
  if value.isMap then
    (if value.has (a key) then value.get (a key)
     else if value.has (b key) then value.get (b key) else fallback)
  else fallback

/-- `nil` is the empty string, everything else is its `to_string/1`, trimmed. -/
def text (value : Term) : KernelM Term := do
  match ← stringChars value with
  | .binary raw => return .binary (trim raw)
  | other => return other

/-- `Enum.join/2` over binaries. -/
-- A part that is not a binary contributes no bytes but still takes a
-- separator. One left fold over a uniquely owned accumulator keeps the join
-- linear in the total size, where a right-recursive `head ++ rest` copied the
-- whole tail once per part.
private def joinText (separator : String) (parts : List Term) : ByteArray :=
  let sep := separator.toUTF8
  (parts.foldl (fun (acc, first) part =>
    let raw := match part with | .binary raw => raw | _ => ByteArray.empty
    (if first then acc ++ raw else acc ++ sep ++ raw, false)) (ByteArray.empty, true)).1

/-- `Enum.max/2` with the `fn -> 0 end` empty default these reducers use. -/
private def maxOr0 : List Term → KernelM Term
  | [] => pure (i 0)
  | x :: xs => xs.foldlM maximum x

/-- `SalixAgent.OrganizationScopes.of/3` on args `{source_message_ids, kind}`:
the organization grants of the consumed inputs that a person or an assigned
agent commanded (their sealed `authority`), independent of the latest input. -/
def organizationScopes (state args : Term) : KernelM Term := do
  let .tuple [sourceIdsRaw, kind] := args | fail "function_clause"
  if !kind.isBinary then fail "badarg" [kind]
  let sourceIds := wrap sourceIdsRaw
  let messages := (wrap (pv state "messages")).filter Term.isMap
  let scopes ← messages.foldlM (fun acc message => do
    let origin := (pv message "trusted_origin").default empty
    let role := pv message "role"
    let integrity ← access (← access origin (b "authority")) (b "integrity")
    if (role == a "user" || role == b "user") &&
        sourceIds.any (· == pv message "source_message_id") && integrity == b "command" then
      let scope ← access origin kind
      if scope.isMap then return acc ++ [scope] else return acc
    return acc) []
  return list (uniq scopes)

/-! ## `SalixAgent.ProjectKnowledgeContext` -/

/-- `activation_ack_id/2`: the acknowledged watermark, else the last user id. -/
def activationAckId (state : Term) (messages : List Term) : KernelM Term := do
  let stored := pv state "last_ack_message_id"
  if stored.truthy then return stored
  maxOr0 (((messages.filter (fun message => pv message "role" == b "user")).map
    (fun message => pv message "id")).filter Term.isInteger)

/-- `activation_user_messages/2`: the user messages of the current activation —
everything after the assistant answer the acknowledged watermark covers, or the
last user message when nothing is acknowledged yet. -/
def activationUserMessages (state : Term) (messages : List Term) : KernelM (List Term) := do
  let ackId ← activationAckId state messages
  if ackId.isInteger && (← greater ackId (i 0)) then
    let answered ← messages.filterM (fun message => do
      let id := pv message "id"
      if !(pv message "role" == b "assistant" && id.isInteger) then return false
      atMost id ackId)
    let previous ← maxOr0 (answered.map (fun message => pv message "id"))
    messages.filterM (fun message => do
      let id := pv message "id"
      if !(pv message "role" == b "user" && id.isInteger) then return false
      if !(← greater id previous) then return false
      atMost id ackId)
  else
    match messages.reverse.find? (fun message => pv message "role" == b "user") with
    | some message => return [message]
    | none => return []

private def messageActivationId (message : Term) : Option Term :=
  match pv message "id" with
  | .integer n => some (.binary ("message:".toUTF8 ++ (toString n).toUTF8))
  | .binary raw => if raw.isEmpty then none else some (.binary ("message:".toUTF8 ++ raw))
  | _ => none

/-- `user_activation_id/1`: the admitted source id, else the message id. -/
def userActivationId (message : Term) : Option Term :=
  match pv message "source_message_id" with
  | .binary raw => if raw.isEmpty then messageActivationId message
      else some (.binary ("source:".toUTF8 ++ raw))
  | _ => messageActivationId message

/-- `fresh_question/1`: `{:ok, question, activation_ids}`, or `:none` when this
activation has no fully identified user question. -/
def freshQuestion (state : Term) : KernelM Term := do
  let messages := wrap (pv state "messages" (list []))
  let userMessages ← activationUserMessages state messages
  if userMessages.isEmpty then return a "none"
  -- Accumulated in reverse: appending to the end once per message is
  -- quadratic in the number of activation messages.
  let collected := userMessages.foldl (fun acc message =>
    match acc with
    | none => none
    | some (questions, ids) =>
      match pv message "content" with
      | .binary raw =>
        let trimmed := trim raw
        if trimmed.isEmpty then none
        else match userActivationId message with
          | some id => some (Term.binary trimmed :: questions, id :: ids)
          | none => none
      | _ => none) (some ([], []))
  match collected with
  | none => return a "none"
  | some (questions, ids) =>
    return .tuple [a "ok", .binary (joinText "\n\n" questions.reverse), list ids.reverse]

/-- `activation_id/2`'s boundary: `next_message_id` is the stable pre-commit
boundary for one model activation, and the transcript head stands in when the
session does not carry one. -/
def activationBoundary (state : Term) : KernelM Term := do
  let stored := pv state "next_message_id"
  if stored.truthy then return stored
  let messages := wrap (pv state "messages" (list []))
  add (← maxOr0 ((messages.map (fun message => pv message "id" (i 0))).filter Term.isInteger))
    (i 1)

/-- `already_committed?/2`. -/
def alreadyCommitted (state args : Term) : KernelM Term := do
  let messages := wrap (pv state "messages" (list []))
  return Term.bool (messages.any (fun message => pv message "runtime_message_id" == args))

/-- Name → operation. Names match the Elixir functions they replace. -/
def table : OpTable :=
  [("organization_scopes", organizationScopes),
   ("project_knowledge_question", fun state _ => freshQuestion state),
   ("project_knowledge_activation_boundary", fun state _ => activationBoundary state),
   ("project_knowledge_committed?", alreadyCommitted)]

end VerifiedKernel.Session.ProvenanceQuery
