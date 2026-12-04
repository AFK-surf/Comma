import VerifiedKernel.Data

/-! Classification of one model response. A response settles the turn only
when `end_turn` is its only tool call and its arguments are valid; every other
response executes its tools. The host acts on the verdict and does not inspect
the calls itself. -/

namespace VerifiedKernel.AgentLoop.TurnOutcome
open Data

/-- `Map.get(map, "key") || Map.get(map, :key)`. -/
private def value (m : Term) (key : String) : Term :=
  if !m.isMap then nil else (m.get (b key)).default (m.get (a key))

private def trimmed : Term → Term
  | .binary raw => .binary (trim raw)
  | _ => b ""

/-- The optional reply carried by `end_turn`: a target tool and its params. -/
private def reply (raw : Term) : Option Term :=
  if raw == nil then some nil else
  if !raw.isMap then none else
  let tool := value raw "tool"
  let params := value raw "params"
  if !(tool.isBinary && tool != b "" && params.isMap) then none else
  some (Term.map [(b "tool", tool), (b "params", params)])

/-- The settlement decision for valid `end_turn` arguments. -/
def decision (args : Term) : Option Term := do
  let carried ← reply (value args "reply")
  let reason := trimmed (value args "reason")
  let outcome := value args "outcome"
  let noReply := value args "no_reply" == a "true"
  let base ←
    if outcome == b "done" then some (Term.map [(a "outcome", b "done"), (a "reason", nil)])
    else if outcome == b "blocked" && reason != b "" then
      some (Term.map [(a "outcome", b "blocked"), (a "reason", reason)])
    else none
  -- Only a completed turn may declare deliberate silence: a blocked turn still
  -- owes its repair a visible result.
  let base := if carried == nil && noReply && outcome == b "done" then
    base.put (a "no_reply") (a "true") else base
  -- A deliberate silence names the people it leaves without a reply.
  let declined := (match value args "declined_source_message_ids" with
    | .list ids => ids
    | _ => []).filter (fun id => match id with | .binary raw => raw.size > 0 | _ => false)
  let base := if carried == nil && noReply && !declined.isEmpty then base.put (a "declined") (list declined) else base
  return if carried == nil then base else base.put (a "reply") carried

private def endTurn (call : Term) : Bool :=
  let name := value call "name"
  name == b "end_turn" || name == a "end_turn"

/-- `{:settle, decision}` for a standalone valid `end_turn`, else `:execute_tools`. -/
def classify : Term → Term
  | .list [call] =>
    if !endTurn call then a "execute_tools" else
    match decision (value call "args") with
    | some settled => .tuple [a "settle", settled]
    | none => a "execute_tools"
  | _ => a "execute_tools"

end VerifiedKernel.AgentLoop.TurnOutcome
