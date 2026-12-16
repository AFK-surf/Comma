import VerifiedKernel.Data
import VerifiedKernel.Json
import VerifiedKernel.Session.ProviderReplies

/-! Admission of one tool call against the current terminal-reply scope.

Destination authorization and disclosure checks run elsewhere. This gate
owns the channel welcome, Telegram interactive cards, and replies carried by
runtime completion decisions. Only those three attach a terminal binding; an
ordinary send passes unchanged. The host supplies the call's name, arguments,
id and reply intent, and the scope from `terminal_reply_context`. -/

namespace VerifiedKernel.AgentLoop.TerminalReply
open Data

/-- `RoundQuery.onboardingSendTools`: Slack's channel post, and the chat send of
Feishu and Lark. -/
private def onboardingTools : List Term :=
  [b "im_api.slack.post_message", b "im_api.slack.post_channel_message",
   b "im_api.feishu.send_message", b "im_api.lark.send_message"]
private def chatSendTools : List Term := [b "im_api.feishu.send_message", b "im_api.lark.send_message"]
private def interactiveTools : List Term :=
  [b "question.request", b "permission.request", b "location.request", b "oauth.request_authorization"]

private def key (m : Term) (k : String) : Term := if m.isMap then m.get (b k) else nil

/-- Elixir `text/1`: `nil` is empty, anything else is `to_string/1`. -/
private def text (v : Term) : KernelM Term := if v == nil then pure (b "") else stringChars v

private def trimmed (v : Term) : KernelM Term := do
  match ← text v with
  | .binary raw => pure (.binary (trim raw))
  | other => pure other

/-- Fill omitted optional route parameters (such as `chat_id` for Signal, QQ,
LINE, and WeCom) from `scope.targets` only when every matching target for
`(tool, connect_id)` agrees on a single non-empty value. -/
private def defaultOptionalParams (name args scope : Term) : KernelM Term := do
  if !scope.isMap || !args.isMap then return args
  let optional := VerifiedKernel.Session.ProviderReplies.optionalParamsForTool name
  if optional.isEmpty then return args
  let connect ← text (key args "connect_id")
  let targets := match key scope "targets" with | .list xs => xs | _ => []
  optional.foldlM (fun acc paramName => do
    let current ← trimmed (key acc paramName)
    if current != b "" then return acc
    let values ← targets.filterMapM (fun target => do
      if key target "tool" != name then return none
      let params := key target "params"
      if (← text (key params "connect_id")) != connect then return none
      let val ← trimmed (key params paramName)
      return if val != b "" then some val else none)
    match uniq values with
    | [only] => return acc.put (b paramName) only
    | _ => return acc) args

private def terminalDecisionRefusal (scope : Term) : KernelM String := do
  let base := "A terminal decision reply must go to a person waiting in this activation."
  if !scope.isMap then return base
  let targets := match key scope "targets" with | .list xs => xs | _ => []
  let mut seenParams : List Term := []
  let mut formatted : List String := []
  for target in targets do
    if formatted.length ≥ 3 then break
    let tool := key target "tool"
    let params := key target "params"
    if !tool.isBinary || !params.isMap || seenParams.contains params then continue
    let .binary toolBytes := tool | continue
    let some toolName := String.fromUTF8? toolBytes | continue
    let some paramsBytes ← Json.encode params | continue
    let some paramsJson := String.fromUTF8? paramsBytes | continue
    seenParams := params :: seenParams
    formatted := formatted ++ [s!"{toolName} with params {paramsJson}"]
  let mut kept : List String := []
  for item in formatted do
    let candidate := kept ++ [item]
    let label := if candidate.length == 1 then " Valid reply target: " else " Valid reply targets: "
    let full := base ++ label ++ String.intercalate "; " candidate ++ "."
    if full.utf8ByteSize ≤ 450 then
      kept := candidate
    else
      break
  if kept.isEmpty then return base
  let label := if kept.length == 1 then " Valid reply target: " else " Valid reply targets: "
  return base ++ label ++ String.intercalate "; " kept ++ "."

private def matchingTarget (name args scope : Term) : KernelM Term := do
  let targets := key scope "targets"
  let targets := if targets.isList then targets else list []
  enumFind targets (fun target => do
    let tool := key target "tool"
    if name != tool then return false
    let params ← entries (key target "params")
    let paramsMatch ← params.allM (fun (k, expected) => do
      let .binary raw := k | return false
      let actual ← text (key args (String.fromUTF8! raw))
      return actual == expected)
    let broadcast := key args "reply_broadcast"
    let broadcasts := broadcast == a "true" || broadcast == b "true" || broadcast == i 1 || broadcast == b "1"
    let filter := key args "delivery_filter"
    return paramsMatch && !broadcasts &&
      (tool != b "im_api.internal.send_message" || filter == nil || filter == empty))

private def sourceSend (name args scope : Term) : KernelM Bool := do
  if !scope.isMap then return false
  if key scope "kind" == b "channel_onboarding" then
    if !(onboardingTools.contains name && (← text (key args "connect_id")) == key scope "connect_id") then
      return false
    -- A Feishu or Lark welcome is a new message to the joined chat itself.
    if chatSendTools.contains name then
      return (← text (key args "chat_id")) == key scope "chat_id" &&
        (← text (key args "user_id")) == b "" && (← text (key args "reply_to")) == b ""
    return (← text (key args "channel")) == key scope "chat_id" &&
      (← text (key args "thread_ts")) == b ""
  if scope.has (b "targets") then return (← matchingTarget name args scope) != nil
  return name == b "im_api.telegram.send_message" &&
    (← trimmed (key args "connect_id")) == (← trimmed (key scope "connect_id")) &&
    (← text (key args "chat_id")) == key scope "chat_id" &&
    (← text (key args "message_thread_id")) == key scope "message_thread_id"

/-- A Telegram send to a waiting person replies to their message unless the
call names one. -/
private def defaultReplyTarget (name args scope : Term) : KernelM Term := do
  let entries := match key scope "telegram" with | .list xs => xs | _ => []
  let chat ← text (key args "chat_id")
  let thread ← text (key args "message_thread_id")
  let found := if name == b "im_api.telegram.send_message" then
      entries.find? (fun entry => key entry "chat_id" == chat && key entry "message_thread_id" == thread)
    else none
  let id := match found with
    | some entry => key entry "reply_to_message_id"
    | none => key scope "reply_to_message_id"
  let current := key args "reply_to_message_id"
  return if id.isBinary && id != b "" && (current == nil || current == b "") then
    (args.put (b "reply_to_message_id") id).put (b "allow_sending_without_reply") (a "true")
  else args

private def binding (scope outcome id : Term) : Term :=
  ((scope.put (b "outcome") outcome).put (b "tool_call_id") id) |> fun m =>
    match m with
    | .map xs => .map (xs.filter (fun (k, _) => k != b "eligible"))
    | other => other

/-- A settling source reply: the scope without eligibility or targets, the
matched target, the outcome and the tool call id. -/
private def replyBinding (name args scope outcome id : Term) : KernelM Term := do
  let target ← matchingTarget name args scope
  let base := match binding scope outcome id with
    | .map xs => Term.map (xs.filter (fun (k, _) => k != b "targets"))
    | other => other
  return if scope.has (b "targets") then base.put (b "reply_target") target else base

private def finalOutcome (intent : Term) : Term :=
  let outcome := key intent "final_outcome"
  if key intent "reply_mode" == b "final" && (outcome == b "done" || outcome == b "blocked") then outcome
  else nil

private def ok (args bound : Term) : Term := .tuple [a "ok", args, bound]
private def refuse (message : String) : Term := .tuple [a "error", b message]

/-- The Telegram entry of the scope an interactive prompt binds to: the one its
`source_message_id` names, or the only one. -/
private def promptEntry (args scope : Term) : Term :=
  let entries := match key scope "telegram" with | .list xs => xs | _ => []
  let named := key args "source_message_id"
  let chosen := if named.isBinary && named != b "" then
      entries.filter (fun entry => match key entry "source_message_ids" with
        | .list ids => ids.contains named
        | _ => false)
    else entries
  match chosen with
  | [entry] => entry
  | _ => nil

/-- `{:ok, args, binding | nil}` or `{:error, reason}`. `flags` carries
`llm_tool_envelope`, `runtime_failure_delivery` and `terminal_decision_outcome`, the
outcome of the model's `end_turn` whose reply this call delivers. A binding
marks a reply that may end the activation once every person of it has an
outcome; an interactive Telegram prompt binds to its person's entry. -/
def admit (call scope flags : Term) : KernelM Term := do
  let name := key call "name"
  let args := (key call "args").default empty
  let id := key call "id"
  let intent := (key call "reply_intent").default empty
  let envelope := key flags "llm_tool_envelope" == a "true"
  let eligible := key scope "eligible" == a "true"
  let failure := key flags "runtime_failure_delivery" == a "true"
  let decisionOutcome := key flags "terminal_decision_outcome"
  let decision := decisionOutcome != nil
  if scope.isMap && key scope "kind" == b "channel_onboarding" && onboardingTools.contains name then
    if (← sourceSend name args scope) && eligible && envelope then
      return ok args (binding scope (b "done") id)
    return refuse "A channel welcome must be one standalone send to the joined channel, with no running work."
  if interactiveTools.contains name && scope.isMap && key scope "kind" == b "ledger" &&
      key scope "telegram" != list [] then
    let entry := promptEntry args scope
    if !entry.isMap then
      return refuse "Name the person's source_message_id: several Telegram people wait in this activation."
    if envelope then
      return ok args (.map [(b "kind", b "telegram"), (b "obligation_key", key entry "obligation_key"),
        (b "telegram", entry), (b "outcome", b "blocked"), (b "tool_call_id", id),
        (b "assistant_id", key scope "assistant_id"), (b "last_ack_message_id", key scope "last_ack_message_id"),
        (b "agent_id", key scope "agent_id"), (b "session_id", key scope "session_id")])
    return refuse "Telegram questions must be calls of this activation's person."
  let args ← defaultOptionalParams name args scope
  if ← sourceSend name args scope then
    let args ← defaultReplyTarget name args scope
    let outcome := finalOutcome intent
    if failure then
      if key intent "reply_mode" == b "progress" then return ok args nil
      if outcome == nil then
        return refuse "A runtime failure reply requires reply_mode=progress or final with final_outcome."
      return ok args nil
    if decision then
      if decisionOutcome != b "done" && decisionOutcome != b "blocked" then
        return refuse "A terminal decision reply requires a final outcome."
      if eligible && envelope then
        return ok args (← replyBinding name args scope decisionOutcome id)
      return ok args nil
    return ok args nil
  if decision then
    return refuse (← terminalDecisionRefusal scope)
  if failure && key intent "reply_mode" == b "final" then
    return refuse "A runtime failure reply must target the current accepted source destination."
  return ok args nil

end VerifiedKernel.AgentLoop.TerminalReply
