import VerifiedKernel.Session.PendingRevision
import VerifiedKernel.Session.Command

namespace VerifiedKernel.Session.Revision
open Data
abbrev Output := BatchExecution.Output

inductive Cursor where
  | fresh (state : Term)
  | committed (state etag : Term)
  | pending (cursor : PendingRevision.Cursor)

def Cursor.pack : Cursor → Term
  | .fresh state => .tuple [a "session_fresh_revision", state]
  | .committed state etag => .tuple [a "session_committed_revision", state, etag]
  | .pending cursor => cursor.pack

def unpack : Term → Option Cursor
  | .tuple [.atom "session_fresh_revision", state] => some (.fresh state)
  | .tuple [.atom "session_committed_revision", state, etag] => some (.committed state etag)
  | saved => (PendingRevision.unpack saved).map Cursor.pending

def Cursor.candidate : Cursor → PendingRevision.Cursor
  | .fresh state => ⟨state, state, nil, [], nil, []⟩
  | .committed state etag => ⟨state, state, etag, [], nil, []⟩
  | .pending cursor => cursor

def Cursor.isPending : Cursor → Bool
  | .fresh _ => true
  | .committed _ _ => false
  | .pending _ => true

def Cursor.baseline : Cursor → Cursor
  | .fresh state => .fresh state
  | .committed state etag => .committed state etag
  | .pending cursor =>
    if cursor.revision == nil then .fresh cursor.baseline else .committed cursor.baseline cursor.revision

def committedResult : Output → Output
  | (some state, .tuple [.atom "ok", etag]) =>
    (some (Cursor.committed state etag).pack, .tuple [a "committed"])
  | other => other

def invalid : Output := (none, .tuple [a "raised", .tuple [a "invalid_observation", list []]])

def withInputHits (context : Cursor) (hits : List Term) : KernelM Cursor := do
  let augment (state : Term) := do
    let cache ← addDedupe ((← field state "input_dedupe").default Lifecycle.emptySet) hits
    write state [("input_dedupe", cache)]
  match context with
  | .fresh state => return .fresh (← augment state)
  | .committed state revision => return .committed (← augment state) revision
  | .pending cursor =>
    return .pending { cursor with baseline := ← augment cursor.baseline, working := ← augment cursor.working }

def acceptPlanBatch (outcome : Term) : Output → Output
  | (some saved, .tuple [.atom "done"]) => (some saved, .tuple [a "planned", .tuple [outcome, Term.bool true]])
  | (some saved, response) => (some (.tuple [a "session_revision_plan_batch", outcome, saved]), response)
  | (none, response) => (none, response)

def stagePlan (cursor : Cursor) (events : List Term) (hwm outcome : Term) : Output :=
  if events.isEmpty then (some cursor.pack, .tuple [a "planned", .tuple [outcome, Term.bool false]])
  else acceptPlanBatch outcome (PendingRevision.write cursor.candidate events hwm)

def acceptPlan (cursor : Cursor) (mode : Term) : Term → Output
  | .atom "fallback" => (some cursor.pack, .tuple [a "planned", .tuple [a "fallback", Term.bool false]])
  | .atom "idle" => (some cursor.pack, .tuple [a "planned", .tuple [a "idle", Term.bool false]])
  | .tuple [.atom "activate", .list events, hwm] =>
    if mode == a "fast" then stagePlan cursor events hwm (a "run") else invalid
  | .tuple [.list events, hwm, outcome] =>
    if mode == a "fast" then invalid else stagePlan cursor events hwm outcome
  | _ => invalid

def plan (cursor : Cursor) (mode : Term) (observations : List Term) : Output :=
  match Command.revisionPlan cursor.candidate.working mode observations with
  | .ok (result, rest) => if settled rest then acceptPlan cursor mode result else invalid
  | .error (.observe request) =>
    (some (.tuple [a "session_revision_plan", cursor.pack, mode, list observations]), .tuple [a "observe", request])
  | .error (.raised reason) => (none, .tuple [a "raised", reason])

def rebaseArchiveCommit (cursor : Cursor) (etag expectedThrough newThrough addedCatalog addedRefs : Term) :
    KernelM (Option Cursor) := do
  let working := cursor.candidate.working
  if !expectedThrough.isInteger || !newThrough.isInteger || !addedCatalog.isList || !addedRefs.isMap then
    return none
  let currentThrough := (← field working "archived_through").default (i 0)
  if currentThrough != expectedThrough then return none
  if !(← greater newThrough currentThrough) then return none
  if !(← atMost newThrough ((← field working "last_seq").default (i 0))) then return none
  let added := wrap addedCatalog
  if added.isEmpty || !added.all validSegment then return none
  let existingRefs := (← field working "archive_refs").default empty
  if !existingRefs.isMap then return none
  let existingCatalog := wrap ((← field working "segment_catalog").default (list []))
  let committedBase ← StorageDelta.committedView working
  let event := Term.map [
    (b "archived_through", newThrough),
    (b "segments", list (existingCatalog ++ added))
  ]
  let advanced ← archiveAdvance committedBase event
  let refPairs ← entries addedRefs
  let mergedRefs := refPairs.foldl (fun acc pair => acc.put pair.1 pair.2) existingRefs
  let finalState ← write advanced [("archive_refs", mergedRefs)]
  return some (Cursor.committed finalState etag)

def resident (current : Option Term) (operation args : Term) : Output :=
  match operation, current with
  | .atom "fresh", some state =>
    (some (Cursor.fresh state).pack, .tuple [a "done"])
  | .atom "init", some state =>
    (some (Cursor.committed state args).pack, .tuple [a "done"])
  | .atom "resume", some (.tuple [.atom "session_revision_plan", saved, mode, .list observations]) =>
    match unpack saved with
    | some cursor => plan cursor mode (observations ++ [args])
    | none => invalid
  | _, some (.tuple [.atom "session_revision_plan_batch", outcome, batch]) =>
    if operation == a "run" || operation == a "resume" then
      acceptPlanBatch outcome (PendingRevision.resident (some batch) operation args)
    else invalid
  | _, some (.tuple [.atom "session_delta_batch", _, _]) =>
    PendingRevision.resident current operation args
  | _, some (.tuple [.atom "session_delta_observe", _, _, _, _]) =>
    PendingRevision.resident current operation args
  | _, some saved =>
    match unpack saved with
    | some cursor =>
      match operation, args with
      | .atom "working", _ =>
        (some cursor.candidate.working, .tuple [a "revision", cursor.candidate.revision, Term.bool cursor.isPending])
      | .atom "is_pending", _ => (some saved, .tuple [a "pending", Term.bool cursor.isPending])
      | .atom "baseline", _ =>
        (some cursor.baseline.pack, .tuple [a "done"])
      | .atom "metadata", _ =>
        (some saved, .tuple [a "metadata", list cursor.candidate.events, cursor.candidate.hwm])
      | .atom "delta", _ =>
        let archiveChanged := cursor.candidate.events.any (fun event =>
          event.get (b "type") == b "archive_advance")
        match StorageDelta.project cursor.candidate.baseline cursor.candidate.working
            (cursor.candidate.revision == nil) cursor.candidate.dedupeAdded archiveChanged [] with
        | .ok (delta, []) => (some saved, .tuple [a "value", delta])
        | .error (.raised reason) => (none, .tuple [a "raised", reason])
        | _ => invalid
      | .atom "commit_delta", .integer revision =>
        match (do
            let state ← StorageDelta.committedView cursor.candidate.working
            if (state.get (a "archive_refs")).isMap then pure state
            else write state [("archive_refs", empty)]) [] with
        | .ok (state, []) => (some (Cursor.committed state (i revision)).pack, .tuple [a "done"])
        | .error (.raised reason) => (none, .tuple [a "raised", reason])
        | _ => invalid
      | .atom "rebase_archive_commit", .tuple [.integer revision, expectedThrough, newThrough, addedCatalog, addedRefs] =>
        match rebaseArchiveCommit cursor (i revision) expectedThrough newThrough addedCatalog addedRefs [] with
        | .ok (some next, []) => (some next.pack, .tuple [a "done"])
        | .ok (none, []) => (some saved, .tuple [a "fallback"])
        | .error (.raised reason) => (none, .tuple [a "raised", reason])
        | _ => invalid
      | .atom "input_hits", .list hits =>
        match withInputHits cursor hits [] with
        | .ok (next, []) => (some next.pack, .tuple [a "done"])
        | .error (.raised reason) => (none, .tuple [a "raised", reason])
        | _ => invalid
      | .atom "write", .tuple [.list events, hwm] =>
        PendingRevision.resident (some cursor.candidate.pack) (a "write") (.tuple [list events, hwm])
      | .atom "plan", .tuple [mode, .list observations] => plan cursor mode observations
      | _, _ => invalid
    | none => invalid
  | _, none => invalid

end VerifiedKernel.Session.Revision
