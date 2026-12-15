import VerifiedKernel.Data

/-! # The handover preamble

A handover freezes its metadata in the Session's `handover` field. Every request of that
generation renders the same preamble from it, so the preamble is part of the generation's stable
prompt prefix. The preamble holds no conversation text: only the generation, its reason, the
covered range, the request still in progress, recent conversation ids, and running background
work. It tells the agent how to read back what it needs with the `history` tools.

The rendering is a pure function of the frozen metadata. It never reads the clock or the
transcript. -/

namespace VerifiedKernel.Session.HandoverQuery
open Data

/-- `LONG_CHAT`: from more than this many user messages, the agent is told to check the original
requests, decisions, and corrections. -/
def longChat : Nat := 20

/-- At most this many recent conversations are named. -/
def recentLimit : Nat := 5

@[inline] private def pick (value : Term) (key : String) : Term :=
  if value.has (b key) then value.get (b key) else value.get (a key)

private def textOf (value : Term) : String :=
  match value with
  | .binary raw => (String.fromUTF8? raw).getD ""
  | .atom name => if name == "nil" then "" else name
  | .integer n => toString n
  | _ => ""

private def items (value : Term) : List Term :=
  match value with | .list xs => xs | _ => []

private def ids (value : Term) : String :=
  ", ".intercalate ((items value).map textOf |>.filter (· != ""))

private def segment (text : String) : Term :=
  .map [(b "content", b text)]

/-- The lines of the preamble. -/
def segments (handover : Term) : List Term :=
  let generation := textOf (pick handover "generation")
  let reason := textOf (pick handover "reason")
  let through := textOf (pick handover "handover_through")
  let seq := textOf (pick handover "previous_seq_through")
  let clear := pick handover "mode" == b "clear"
  let head := segment s!"<context-handover generation=\"{generation}\" reason=\"{reason}\">"
  let range := segment (s!"This is context generation {generation} of the same Session. The messages through " ++
    s!"id {through} (session seq 1..{seq}) are no longer in front of you. They stay in the Session history.")
  let guide := if clear then
      segment ("People cleared your context: this generation starts without the earlier conversation. " ++
        "Do not read your earlier work back by default. Use history.list, history.search, or history.get " ++
        "only when you need something from it.")
    else
      segment ("Before you act on what comes below, read back what you need: history.list (newest first; " ++
        "older pages with before_seq), history.search, and history.get.")
  let pending := ids (pick handover "pending_source_message_ids")
  let pendingLine := if pending == "" then [] else
    [segment s!"The request in progress started with source message {pending}. Read it with history.get before you continue."]
  let count := integerValue (pick handover "user_message_count")
  let long := if count > Int.ofNat longChat then
      [segment (s!"This Session is long ({count} user messages), and most of it is no longer in front of you. " ++
        "Before you go on, read back what people said (history.list with role: \"user\", older pages with " ++
        "before_seq): their requests, decisions, and corrections from the start. Check that what you do still " ++
        "follows them.")]
    else []
  let conversations := ((items (pick handover "recent_conversations")).take recentLimit).filterMap fun entry =>
    let id := textOf (pick entry "id")
    if id == "" then none else some (segment s!"Recent conversation to read back: {id}.")
  let tools := (items (pick handover "active_async_tools")).filterMap fun entry =>
    let id := textOf (pick entry "id")
    if id == "" then none else
      some (segment s!"Background tool call still running: {textOf (pick entry "name")} ({id}). Its result arrives as a new message.")
  let wait := pick handover "wait"
  let waitLine := if wait.isMap then
      [segment s!"An active wait is set ({textOf (pick wait "reason")}). Its timeout arrives as a new message."]
    else []
  [head, range, guide] ++ pendingLine ++ long ++ conversations ++ tools ++ waitLine ++ [segment "</context-handover>"]

/-- The preamble text: every segment, one per line. -/
def text (handover : Term) : String :=
  "\n".intercalate ((segments handover).map fun s => textOf (s.get (b "content")))

/-- The preamble as the first context message of its generation. -/
def message (handover : Term) : Term :=
  .map [(a "id", i 0), (a "role", b "summary"), (a "content", b (text handover)),
    (a "system_part", b "handover_preamble")]

end VerifiedKernel.Session.HandoverQuery
