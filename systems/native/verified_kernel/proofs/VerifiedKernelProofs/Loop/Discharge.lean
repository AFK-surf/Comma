import VerifiedKernelProofs.Loop.Shape
import VerifiedKernelProofs.Loop.QueryAnswers
import VerifiedKernelProofs.Loop.MachineSafety
import VerifiedKernelProofs.Loop.DischargeFrame
import VerifiedKernel.Session.PendingRevision
import VerifiedKernelProofs.Provider.TermRefl

/-!
# Property A: no false completion

A commit discharges when it moves the ack watermark or removes a ledger entry
(`activation_sources`). `DischargeFrame` shows that a discharge needs an `ack`
event or a `provider_reply_obligation_resolved` event in the batch. This module
shows where such events come from in the running loop, and why each is permitted.

* `ack_lands_closed`: an ack moves the watermark only when no open ledger entry
  is at or below it. Every person of the acknowledged activation has an outcome
  and no Task card is owed. This reducer fence is why any ack is permitted.
* Producer lemmas: every discharge event that a settlement query of
  `Settlement.lean` or `finish_output` appends is an ack or the outcome of one
  ledger entry (`Settlement.resolvedAs`).
* `Justified`: the permitted reasons. This list is product policy.
* `loop_discharge_justified`: every discharge event of a commit of `Loop.step`
  has one of these reasons.

External assumptions stay in theorem hypotheses. H1: the commit applies to the
state that the step read. H2: the host-built events are the host's real
results; the kernel checks only their kind (`Justified.host`). The host returns
the machine that the kernel produced (`LoopChain`, see
`loop_chain_discharge_justified`).
-/

namespace VerifiedKernel.Session.LoopDischarge
open Data WorkConservation LoopProof

set_option Elab.async false
set_option maxHeartbeats 1000000

/-! ## Computations and kernel-built events -/

/-- A Boolean kernel computation returns `v` for some observations. -/
def Decides (m : KernelM Bool) (v : Bool) : Prop := ∃ j j', m j = .ok (v, j')

/-- A kernel computation returns a truthy term for some observations. -/
def Truthy (m : KernelM Term) : Prop := ∃ v, Returns m v ∧ v.truthy = true

/-- The private `Settlement.terminalEvents`: the settlement fact, `wait_clear`, `ack`, and idle. -/
def terminalEventsOf : Term → Term → Term → Term → List Term :=
  native_decl% "VerifiedKernel.Session.Settlement.terminalEvents"

/-- The settlement fact that `terminalEventsOf` puts first. -/
def settlementFact (sid hwm kind details : Term) : Term :=
  .map [(b "type", b "session_event"), (b "session_id", sid), (b "kind", kind),
    (b "event", details.put (b "settled_ack_hwm") hwm)]

def waitClearEvent (sid : Term) : Term := .map [(b "type", b "wait_clear"), (b "session_id", sid)]

theorem terminalEventsOf_eq (sid hwm kind details : Term) :
    terminalEventsOf sid hwm kind details =
      [settlementFact sid hwm kind details, waitClearEvent sid, ackEvent sid hwm, statusIdle sid] := by
  unfold terminalEventsOf
  unfold_native "VerifiedKernel.Session.Settlement.terminalEvents"
  rfl

/-! ## Events that cannot discharge -/

theorem get_type_head (v : Term) (rest : List (Term × Term)) :
    (Term.map ((b "type", v) :: rest)).get (b "type") = v := by
  simp only [Term.get, List.find?_cons]
  rfl

theorem not_discharge {e : Term} (ack : (e.get (b "type") == b "ack") = false)
    (resolve : (e.get (b "type") == b "provider_reply_obligation_resolved") = false) : ¬DischargeEvent e := by
  rintro (found | found)
  · unfold AckEvent at found; rw [ack] at found; exact Bool.false_ne_true found
  · unfold ResolveEvent at found; rw [resolve] at found; exact Bool.false_ne_true found

/-- A binary-keyed map whose first entry is a literal type other than the two discharge types. -/
theorem literal_quiet {t : String} {rest : List (Term × Term)}
    (keys : rest.all (fun pair => pair.1.isBinary) = true)
    (ack : (b t == b "ack") = false) (resolve : (b t == b "provider_reply_obligation_resolved") = false) :
    RawQuiet (Term.map ((b "type", b t) :: rest)) := by
  intro event j r read
  have binary : BinaryKeys (Term.map ((b "type", b t) :: rest)) := by
    simp only [BinaryKeys, List.all_cons, keys, Bool.and_true]
    rfl
  rw [shallowStringify_binary_keys binary read]
  exact not_discharge (by rw [get_type_head]; exact ack) (by rw [get_type_head]; exact resolve)

theorem ackEvent_keys (sid hwm : Term) : BinaryKeys (ackEvent sid hwm) := by
  simp [ackEvent, BinaryKeys, b, Term.text, Term.isBinary]

theorem ackEvent_ack (sid hwm : Term) : AckEvent (ackEvent sid hwm) := by
  unfold AckEvent ackEvent
  rw [get_type_head]
  decide

theorem statusIdle_quiet (sid : Term) : RawQuiet (statusIdle sid) :=
  literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem waitClear_quiet (sid : Term) : RawQuiet (waitClearEvent sid) :=
  literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem settlementFact_quiet (sid hwm kind details : Term) : RawQuiet (settlementFact sid hwm kind details) :=
  literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem literal_raw_quiet {raw : Term} {t : String} {rest : List (Term × Term)}
    (same : raw = Term.map ((b "type", b t) :: rest)) (keys : rest.all (fun pair => pair.1.isBinary) = true)
    (ack : (b t == b "ack") = false) (resolve : (b t == b "provider_reply_obligation_resolved") = false)
    (normal : NormalizesTo raw DischargeEvent) : False := by
  subst raw
  obtain ⟨event, _, _, read, found⟩ := normal
  exact literal_quiet keys ack resolve event _ _ read found

theorem quiet_normal {raw : Term} (quiet : RawQuiet raw) (normal : NormalizesTo raw DischargeEvent) : False := by
  obtain ⟨event, _, _, read, found⟩ := normal
  exact quiet event _ _ read found

theorem list_ne_nil {xs : List Term} : list xs ≠ nil := by
  intro h
  cases h


/-- The only event of a settlement that can discharge is its ack. -/
theorem terminalEvents_discharge {sid hwm kind details raw : Term}
    (member : raw ∈ terminalEventsOf sid hwm kind details) (normal : NormalizesTo raw DischargeEvent) :
    raw = ackEvent sid hwm := by
  rw [terminalEventsOf_eq] at member
  obtain ⟨event, j, r, read, found⟩ := normal
  simp only [List.mem_cons, List.not_mem_nil, or_false] at member
  rcases member with same | same | same | same <;> subst raw
  · exact absurd found (settlementFact_quiet _ _ _ _ _ _ _ read)
  · exact absurd found (waitClear_quiet _ _ _ _ read)
  · rfl
  · exact absurd found (statusIdle_quiet _ _ _ _ read)

def completedRepairOf : Term → Term := native_decl% "VerifiedKernel.Session.Settlement.completedRepair"

theorem completedRepair_quiet (sid : Term) : RawQuiet (completedRepairOf sid) := by
  unfold completedRepairOf
  unfold_native "VerifiedKernel.Session.Settlement.completedRepair"
  exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem withoutWake_sub {events : List Term} {id raw : Term} (member : raw ∈ Settlement.withoutWake events id) :
    raw ∈ events := (List.mem_filter.mp member).1

/-- The transcript record of a consumed completion wake is a runtime message, not a discharge. -/
theorem notice_quiet {sid wake id e : Term} {j r : List Term}
    (h : Settlement.notice sid wake id j = .ok (e, r)) : RawQuiet e := by
  unfold Settlement.notice at h
  obtain ⟨_, _, _, h⟩ := bind_ok h
  obtain ⟨_, _, _, h⟩ := bind_ok h
  unfold StateQuery.runtimeEvent at h
  repeat obtain ⟨_, _, _, h⟩ := bind_ok h
  obtain rfl := pure_ok h
  intro event j r read
  rw [shallowStringify_binary_keys
    (by simp [BinaryKeys, StateQuery.stringKeyed, List.all_map, b, Term.text, Term.isBinary]) read]
  apply not_discharge <;>
  simp only [StateQuery.stringKeyed, Term.get, List.find?_map, List.find?_filter] <;>
  simp +decide [BEq.beq, Term.text, nil]

theorem notices_quiet {sid start : Term} {wakes notices : List Term} {j r : List Term}
    (h : Settlement.notices sid start wakes j = .ok (notices, r)) : ∀ raw ∈ notices, RawQuiet raw := by
  unfold Settlement.notices at h
  intro raw member
  obtain ⟨_, _, _, _, call⟩ := WorkConservation.mapM_outputs h raw member
  obtain ⟨_, _, _, call⟩ := bind_ok call
  exact notice_quiet call

def AllQ (Q : Term → Prop) (events : List Term) : Prop :=
  ∀ raw ∈ events, NormalizesTo raw DischargeEvent → Q raw

theorem allQ_append {Q : Term → Prop} {xs ys : List Term} (left : AllQ Q xs) (right : AllQ Q ys) :
    AllQ Q (xs ++ ys) := by
  intro raw member normal
  rcases List.mem_append.mp member with here | there
  · exact left raw here normal
  · exact right raw there normal

theorem allQ_quiet {Q : Term → Prop} {xs : List Term} (quiet : ∀ raw ∈ xs, RawQuiet raw) : AllQ Q xs := by
  intro raw member normal
  obtain ⟨event, _, _, read, found⟩ := normal
  exact absurd found (quiet raw member event _ _ read)

theorem default_step {Q : Term → Prop} {x : Term} {events : List Term}
    (shape : x = nil ∨ ∃ out, x = list out ∧ AllQ Q out) (base : AllQ Q events) :
    ∃ out, x.default (list events) = list out ∧ AllQ Q out := by
  rcases shape with same | ⟨out, same, all⟩ <;> subst x
  · exact ⟨events, rfl, base⟩
  · exact ⟨out, rfl, all⟩

/-- A settlement producer's result: nil, or a list whose discharge events satisfy `Q`. -/
def Produced (Q : Term → Prop) (x : Term) : Prop := x = nil ∨ ∃ out, x = list out ∧ AllQ Q out
/-! ## Final output -/

/-- The private `Presentation.finishOutput`. -/
def finishOutputOf : Term → Term → KernelM Term := native_decl% "VerifiedKernel.Session.Presentation.finishOutput"

theorem binaryKeys_put {m v : Term} {k : String} (keys : BinaryKeys m) : BinaryKeys (m.put (b k) v) := by
  cases m with
  | map entries =>
    unfold BinaryKeys at keys
    unfold BinaryKeys Term.put
    simp only [List.all_cons, Bool.and_eq_true, List.all_eq_true] at keys ⊢
    exact ⟨rfl, fun x member => keys x (List.mem_filter.mp member).1⟩
  | _ => rfl

theorem typed_quiet {e : Term} {t : String} (keys : BinaryKeys e) (typed : e.get (b "type") = b t)
    (ack : (b t == b "ack") = false) (resolve : (b t == b "provider_reply_obligation_resolved") = false) :
    RawQuiet e := by
  intro event j r read
  rw [shallowStringify_binary_keys keys read]
  exact not_discharge (by rw [typed]; exact ack) (by rw [typed]; exact resolve)

theorem bne_false_atom {t : Term} {k : String} (h : ¬(t != a k) = true) : t = a k := by
  unfold bne at h
  exact atom_beq_true (by simpa using h)

set_option backward.split false in
theorem transitionEvents_discharge {decision sid hwm : Term} {out : List Term} {j r : List Term}
    (call : Presentation.transitionEvents decision sid hwm j = .ok (out, r)) :
    ∀ raw ∈ out, NormalizesTo raw DischargeEvent →
      raw = ackEvent sid hwm ∧ ∃ attempts, decision = .tuple [a "exhausted", attempts] := by
  unfold Presentation.transitionEvents at call
  repeat' first
    | (execution_head_is call "Pure.pure"; have same := pure_ok call; subst out)
    | (execution_head_is call "Bind.bind"; obtain ⟨_, _, prior, call⟩ := bind_ok call
       try (execution_head_is prior "VerifiedKernel.fail"; exact (fail_ok prior).elim))
    | (execution_head_is call "VerifiedKernel.fail"; exact (fail_ok call).elim)
    | split at call
    | dsimp only at call
  all_goals intro raw member normal
  all_goals simp only [List.mem_cons, List.not_mem_nil, or_false] at member
  all_goals first
    | (subst raw
       exfalso
       obtain ⟨event, _, _, read, found⟩ := normal
       refine typed_quiet (t := "visible_reply_repair") ?_ ?_ (by decide) (by decide) _ _ _ read found
       · repeat' apply binaryKeys_put
         simp [BinaryKeys, b, Term.text, Term.isBinary]
       · simp +decide only [Term.put, Term.get, List.filter_cons, List.filter_nil, List.find?_cons]
         rfl)
    | (have negated := ‹¬(_ != a "exhausted") = true›
       have exhausted := bne_false_atom negated
       rcases member with same | same | same | same <;> subst raw
       · exfalso
         obtain ⟨event, _, _, read, found⟩ := normal
         refine typed_quiet (t := "visible_reply_repair") ?_ ?_ (by decide) (by decide) _ _ _ read found
         · repeat' apply binaryKeys_put
           simp [BinaryKeys, b, Term.text, Term.isBinary]
         · simp +decide only [Term.put, Term.get, List.filter_cons, List.filter_nil,
             List.find?_cons]
           rfl
       · exfalso
         obtain ⟨event, _, _, read, found⟩ := normal
         exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide) _ _ _ read found
       · exact ⟨rfl, _, by rw [exhausted]⟩
       · exfalso
         obtain ⟨event, _, _, read, found⟩ := normal
         exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide) _ _ _ read found)

theorem backgroundExhaustedEvents_discharge {attempts sid hwm : Term} {out : List Term} {j r : List Term}
    (call : Presentation.backgroundExhaustedEvents attempts sid hwm j = .ok (out, r)) :
    ∀ raw ∈ out, NormalizesTo raw DischargeEvent → raw = ackEvent sid hwm := by
  unfold Presentation.backgroundExhaustedEvents at call
  repeat' first
    | (execution_head_is call "Pure.pure"; have same := pure_ok call; subst out)
    | (execution_head_is call "Bind.bind"; obtain ⟨_, _, prior, call⟩ := bind_ok call
       try (execution_head_is prior "VerifiedKernel.fail"; exact (fail_ok prior).elim))
    | (execution_head_is call "VerifiedKernel.fail"; exact (fail_ok call).elim)
    | split at call
    | dsimp only at call
  intro raw member normal
  simp only [List.mem_cons, List.not_mem_nil, or_false] at member
  rcases member with rfl | rfl | rfl | rfl
  · exfalso
    obtain ⟨event, _, _, read, found⟩ := normal
    exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide) _ _ _ read found
  · exfalso
    obtain ⟨event, _, _, read, found⟩ := normal
    exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide) _ _ _ read found
  · rfl
  · exfalso
    obtain ⟨event, _, _, read, found⟩ := normal
    exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide) _ _ _ read found

theorem repairTransition_discharge {state decision sid hwm : Term} {out : List Term × Bool} {j r : List Term}
    (call : Presentation.repairTransition state decision sid hwm j = .ok (out, r)) :
    ∀ raw ∈ out.1, NormalizesTo raw DischargeEvent → raw = ackEvent sid hwm := by
  unfold Presentation.repairTransition at call
  split at call
  · obtain ⟨bg, _, _, call⟩ := bind_ok call
    split at call
    · obtain ⟨ev, _, hev, call⟩ := bind_ok call
      have same := pure_ok call
      subst out
      exact backgroundExhaustedEvents_discharge hev
    · obtain ⟨ev, _, hev, call⟩ := bind_ok call
      have same := pure_ok call
      subst out
      intro raw member normal
      exact (transitionEvents_discharge hev raw member normal).1
  · obtain ⟨ev, _, hev, call⟩ := bind_ok call
    have same := pure_ok call
    subst out
    intro raw member normal
    exact (transitionEvents_discharge hev raw member normal).1

/-- The facts behind an ack of `finish_output`. Either the model settled the
turn in a clean phase with no blocking card; or, in a repair phase, it ended a
`done` turn with `no_reply: true` and no carried reply (`terminal` is
`:silent`) while no card blocks and every origin of every wakeable message of
the open activation is background work (`backgroundOnlyActivation`); or a
repair phase ran out of its repair budget. The ack is at the record's `hwm`
argument. -/

theorem ite_cases {c : Prop} [Decidable c] {x y : Term} {P : Term → Prop} (hx : c → P x) (hy : ¬c → P y) :
    P (if c then x else y) := by
  split
  · exact hx ‹_›
  · exact hy ‹_›

theorem mem_ite_nil {c : Prop} [Decidable c] {x raw : Term} (member : raw ∈ (if c then [] else [x])) : raw = x := by
  split at member
  · simp at member
  · simpa using member

set_option backward.split false in
/-! ## Query registrations and quiet producers -/

/-- The private `Settlement.guardPrepare`. -/
def guardPrepareOf : Term → Term → KernelM Term := native_decl% "VerifiedKernel.Session.Settlement.guardPrepare"
/-- The private `Settlement.guardCleanupEvents`. -/
def guardCleanupEventsOf : Term → Term → KernelM Term :=
  native_decl% "VerifiedKernel.Session.Settlement.guardCleanupEvents"

-- These equations restate `QueryAnswers`. Each proof by `rfl` looks the query up in the whole
-- query table again.
theorem ask_local (s : Term) :
    Loop.queryAsk s "guard_failure_local_settlement" nil = Settlement.guardLocalSettlement s :=
  QueryAnswers.guard_local s nil
theorem ask_prepare (s x : Term) : Loop.queryAsk s "guard_failure_prepare" x = guardPrepareOf s x :=
  QueryAnswers.guard_prepare s x
theorem ask_cleanup (s x : Term) : Loop.queryAsk s "guard_failure_cleanup_events" x = guardCleanupEventsOf s x :=
  QueryAnswers.guard_cleanup s x
theorem ask_finish (s x : Term) : Loop.queryAsk s "finish_output" x = finishOutputOf s x :=
  QueryAnswers.finish_output s x
theorem ask_batch (s x : Term) : Loop.queryAsk s "settle_tool_batch" x = Settlement.batch s x :=
  QueryAnswers.settle s x
theorem ask_timeout (s x : Term) : Loop.queryAsk s "wait_timeout_event" x = Command.waitTimeout s x :=
  QueryAnswers.wait_timeout s x
theorem ask_onboarding (s results events router : Term) :
    Loop.queryAsk s "onboarding_settlement" (.tuple [results, events, router]) =
      (do Settlement.onboarding s (← asList results) (← asList events) router.truthy) :=
  QueryAnswers.onboarding s _

syntax "leaf_walk" ident : tactic
macro_rules
  | `(tactic| leaf_walk $h:ident) => `(tactic|
    repeat' first
      | (execution_head_is $h "Pure.pure"; have same := pure_ok $h; subst same)
      | (execution_head_is $h "Bind.bind"; obtain ⟨_, _, prior, $h:ident⟩ := bind_ok $h
         try (execution_head_is prior "VerifiedKernel.fail"; exact (fail_ok prior).elim))
      | (execution_head_is $h "VerifiedKernel.fail"; exact (fail_ok $h).elim)
      | split at $h:ident
      | dsimp only at $h:ident)

theorem cleanupNotices_quiet (sid : Term) (stale results : List Term) (now : Term) :
    ∀ raw ∈ Settlement.cleanupNotices sid stale results now, RawQuiet raw := by
  intro raw member
  obtain ⟨id, _, rfl⟩ := List.mem_map.mp member
  dsimp only
  by_cases done : (Settlement.completedResult results id != nil) = true
  · simp only [done, if_true]
    exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)
  · simp only [done, Bool.false_eq_true, if_false]
    exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem cleanupCancels_quiet (sid : Term) (targets results : List Term) (now : Term) :
    ∀ raw ∈ Settlement.cleanupCancels sid targets results now, RawQuiet raw := by
  intro raw member
  obtain ⟨id, _, rfl⟩ := List.mem_map.mp member
  dsimp only
  split
  · exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)
  · exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

set_option backward.split false in
theorem guardCleanup_quiet {s x out : Term} {j r : List Term} (call : guardCleanupEventsOf s x j = .ok (out, r)) :
    out = nil ∨ ∃ xs, out = list xs ∧ ∀ raw ∈ xs, RawQuiet raw := by
  revert call
  unfold guardCleanupEventsOf
  unfold_native "VerifiedKernel.Session.Settlement.guardCleanupEvents"
  intro call
  split at call
  · obtain ⟨attempt, _, _, call⟩ := bind_ok call
    split at call
    · exact Or.inl (pure_ok call)
    obtain ⟨sid, _, _, call⟩ := bind_ok call
    dsimp only at call
    obtain ⟨stale, _, _, call⟩ := bind_ok call
    split at call
    · exact Or.inr ⟨_, pure_ok call, cleanupNotices_quiet _ _ _ _⟩
    obtain ⟨targets, _, _, call⟩ := bind_ok call
    refine Or.inr ⟨_, pure_ok call, fun raw member => ?_⟩
    rcases List.mem_append.mp member with here | there
    · exact cleanupNotices_quiet _ _ _ _ raw here
    · exact cleanupCancels_quiet _ _ _ _ raw there
  · exact (fail_ok call).elim
set_option backward.split false in
theorem waitTimeout_quiet {s x out : Term} {j r : List Term} (call : Command.waitTimeout s x j = .ok (out, r))
    (present : (out == nil) = false) : RawQuiet out := by
  unfold Command.waitTimeout at call
  leaf_walk call
  all_goals first
    | exact absurd present (by decide)
    | exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

/-! ## The ack fence -/

theorem write_last {s t v : Term} {name : String} {pre post : List (String × Term)} {j r : List Term}
    (h : write s (pre ++ (name, v) :: post) j = .ok (t, r))
    (later : post.all (fun entry => entry.1 != name) = true) : t.get (a name) = v := by
  induction pre generalizing s j with
  | nil =>
    obtain ⟨j', h⟩ := write_cons h
    rw [write_field_frame h later, get_put_same]
  | cons entry rest ih =>
    obtain ⟨j', h⟩ := write_cons (k := entry.1) (v := entry.2) h
    exact ih h

theorem entries_obligationMap (s : Term) : ∃ pairs, ∀ j, entries (obligationMap s) j = .ok (pairs, j) := by
  unfold obligationMap
  dsimp only
  split
  · rename_i map
    cases h : obligationValue s "activation_sources" <;> simp_all [Term.isMap, entries] <;> exact ⟨_, fun _ => rfl⟩
  · exact ⟨[], fun _ => rfl⟩

/-- `ack_lands_closed`: an ack that moves the watermark lands only on a state in
which no open ledger entry is at or below the new watermark: every person of the
acknowledged activation has an outcome and no Task card is owed. -/
theorem ack_lands_closed {s e t : Term} {j r : List Term} (call : sessionAck s e j = .ok (t, r))
    (moved : (ackOf t == ackOf s) = false) :
    ∃ next pairs, ackOf t = next ∧ (∀ j', entries (obligationMap s) j' = .ok (pairs, j')) ∧
      pairs.all (fun pair => !fences (integerValue next) pair.2) = true := by
  obtain ⟨pairs, read⟩ := entries_obligationMap s
  unfold sessionAck at call
  obtain ⟨previous, _, hprevious, call⟩ := bind_ok call
  obtain ⟨requested, _, _, call⟩ := bind_ok call
  obtain ⟨next, _, _, call⟩ := bind_ok call
  obtain ⟨advanced, _, _, call⟩ := bind_ok call
  obtain ⟨pairs', _, hpairs, call⟩ := bind_ok call
  rw [read] at hpairs
  obtain ⟨rfl, _⟩ := Prod.mk.inj (Except.ok.inj hpairs)
  have prev : previous = ackOf s := by
    simp only [field, fetch_ok_iff] at hprevious
    exact hprevious.2.2.1
  split at call
  · rw [pure_ok call, VerifiedKernel.Term.beq_self] at moved
    exact absurd moved (by decide)
  rename_i open_
  iterate 8 obtain ⟨_, _, _, call⟩ := bind_ok call
  have last := write_last (pre := []) call rfl
  refine ⟨next, pairs, last, read, ?_⟩
  have changed : (next != previous) = true := by
    unfold ackOf at moved last prev
    rw [prev, ← last]
    simp [bne, moved]
  simp only [changed, Bool.true_and, Bool.not_eq_true] at open_
  simp only [List.all_eq_true, Bool.not_eq_true']
  intro pair member
  simpa using List.any_eq_false.mp open_ pair member

/-- M4: `obligationBlocking` (the fence `yieldableProviderWait` reads) and
`blockingObligationCount` (the count settlement and `finish_output` read) agree
on every Session: every open ledger entry counts in both. -/
theorem blocking_agree (s : Term) {count : Term} {j r : List Term}
    (counted : ReplyQuery.blockingObligationCount s j = .ok (count, r)) :
    obligationBlocking s = decide (0 < integerValue count) := by
  obtain ⟨pairs, read⟩ := entries_obligationMap s
  have shape : obligationMap s = .map pairs := by
    have h := read []
    cases hm : obligationMap s <;> rw [hm] at h <;> simp [entries] at h
    all_goals first
      | (obtain ⟨rfl, _⟩ := h; rfl)
      | exact (fail_ok h).elim
      | (cases h)
  unfold ReplyQuery.blockingObligationCount at counted
  obtain ⟨xs, _, hxs, counted⟩ := bind_ok counted
  rw [read] at hxs
  obtain ⟨rfl, _⟩ := Prod.mk.inj (Except.ok.inj hxs)
  have same := pure_ok counted
  subst count
  unfold obligationBlocking
  rw [shape]
  cases pairs <;> simp [integerValue, i]

/-! ## The ledger outcomes the kernel builds -/

/-- The outcome of one ledger entry (`Settlement.resolvedAs`). -/
def Resolved (raw : Term) : Prop := (∃ sid key outcome, raw = Settlement.resolvedAs sid key outcome) ∨
  ∃ sid key ids, raw = Presentation.declinedAs sid key ids

/-- A discharge event that the kernel appends: an ack, or the outcome of one ledger entry. -/
def Appended (raw : Term) : Prop := (∃ sid hwm, raw = ackEvent sid hwm) ∨ Resolved raw

theorem allQ_nil {Q : Term → Prop} : AllQ Q [] := fun _ member => by simp at member

theorem allQ_resolved {Q : Term → Prop} (lift : ∀ raw, Resolved raw → Q raw) {xs : List Term}
    (shape : ∀ raw ∈ xs, Resolved raw) : AllQ Q xs := fun raw member _ => lift raw (shape raw member)

theorem allQ_mono {Q R : Term → Prop} {xs : List Term} (all : AllQ Q xs) (lift : ∀ raw, Q raw → R raw) :
    AllQ R xs := fun raw member normal => lift raw (all raw member normal)

theorem allQ_filter {Q : Term → Prop} {xs : List Term} (all : AllQ Q xs) (f : Term → Bool) :
    AllQ Q (xs.filter f) := fun raw member normal => all raw (List.mem_filter.mp member).1 normal

theorem allQ_withoutWakes {Q : Term → Prop} {xs : List Term} (ids : List Term) (all : AllQ Q xs) :
    AllQ Q (ids.foldl (fun acc id => Settlement.withoutWake acc id) xs) := by
  induction ids generalizing xs with
  | nil => exact all
  | cons id rest ih =>
    simp only [List.foldl_cons]
    apply ih
    unfold Settlement.withoutWake
    exact allQ_filter all _

theorem leftEvents_resolved (sid outcome : Term) (open_ : List Term) :
    ∀ raw ∈ Settlement.leftEvents sid open_ outcome, Resolved raw := by
  intro raw member
  obtain ⟨entry, _, rfl⟩ := List.mem_map.mp member
  exact Or.inl ⟨_, _, _, rfl⟩

theorem resolutions_resolved (sid outcome : Term) (keys : List Term) :
    ∀ raw ∈ keys.map (fun key => Settlement.resolvedAs sid key outcome), Resolved raw := by
  intro raw member
  obtain ⟨key, _, rfl⟩ := List.mem_map.mp member
  exact Or.inl ⟨_, _, _, rfl⟩

theorem declinedEvents_allQ {Q : Term → Prop} (lift : ∀ raw, Resolved raw → Q raw) (sid : Term)
    (named open_ : List Term) : AllQ Q (Presentation.declinedEvents sid named open_) := by
  unfold Presentation.declinedEvents
  refine allQ_append ?_ (allQ_quiet ?_)
  · intro raw member _
    obtain ⟨entry, _, rfl⟩ := List.mem_map.mp member
    exact lift _ (Or.inr ⟨sid, _, _, rfl⟩)
  · intro raw member
    split at member
    · simp at member
    · simp only [List.mem_singleton] at member
      subst raw
      exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem abandonEvents_quiet (sid intent repair : Term) :
    ∀ raw ∈ Settlement.abandonEvents sid intent repair, RawQuiet raw := by
  intro raw member
  simp only [Settlement.abandonEvents, List.mem_append] at member
  rcases member with member | member <;> split at member <;>
    simp only [List.mem_singleton, List.not_mem_nil] at member <;> subst raw <;>
    exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem blockedFact_quiet (sid hwm : Term) : RawQuiet (Presentation.blockedFact sid hwm) :=
  literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem prepareEvents_allQ {Q : Term → Prop} (lift : ∀ raw, Resolved raw → Q raw) (sid attempt : Term)
    (keys : List Term) : AllQ Q (Settlement.prepareEvents sid keys attempt) := by
  unfold Settlement.prepareEvents
  refine allQ_append (allQ_resolved lift (resolutions_resolved _ _ _)) (allQ_quiet ?_)
  intro raw member
  simp only [List.mem_singleton] at member
  subst raw
  exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem terminalEvents_allQ {Q : Term → Prop} (lift : ∀ sid hwm, Q (ackEvent sid hwm)) (sid hwm kind details : Term) :
    AllQ Q (terminalEventsOf sid hwm kind details) := by
  intro raw member normal
  rw [terminalEvents_discharge member normal]
  exact lift _ _

/-- Each event of a literal list of binary-keyed maps whose types are not discharge types is quiet. -/
syntax "quiet_literals" : tactic
macro_rules
  | `(tactic| quiet_literals) => `(tactic|
    (apply allQ_quiet
     intro raw member
     simp only [List.mem_cons, List.mem_map, List.not_mem_nil, or_false] at member
     repeat' first
       | (rcases member with rfl | member)
       | (obtain ⟨_, _, rfl⟩ := member)
       | (subst raw)
     all_goals exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)))

/-! ## Settlement producers -/

set_option backward.split false in
/-- The local settlement of a stopped activation appends the outcome of every
entry it leaves, what a runaway abandons, and its settlement with the ack. -/
theorem guardLocal_discharge {s output : Term} {j r : List Term}
    (call : Settlement.guardLocalSettlement s j = .ok (output, r)) :
    output = nil ∨ ∃ events, output = list events ∧ AllQ Appended events := by
  unfold Settlement.guardLocalSettlement at call
  obtain ⟨_, _, _, call⟩ := bind_ok call
  split at call
  · exact Or.inl (pure_ok call)
  obtain ⟨_, _, _, call⟩ := bind_ok call
  obtain ⟨_, _, _, call⟩ := bind_ok call
  split at call
  · exact Or.inl (pure_ok call)
  dsimp only at call
  obtain ⟨_, _, _, call⟩ := bind_ok call
  split at call
  · exact Or.inl (pure_ok call)
  iterate 9 obtain ⟨_, _, _, call⟩ := bind_ok call
  right
  refine ⟨_, pure_ok call, ?_⟩
  refine allQ_append (allQ_append (allQ_resolved (fun _ found => Or.inr found) (leftEvents_resolved _ _ _)) ?_)
    (terminalEvents_allQ (fun sid hwm => Or.inl ⟨sid, hwm, rfl⟩) _ _ _ _)
  split
  · exact allQ_quiet (abandonEvents_quiet _ _ _)
  · exact allQ_nil
theorem events_of_reservation (attempt events : Term) :
    (Term.map [(b "attempt", attempt), (b "events", events)]).get (b "events") = events := by
  simp +decide [Term.get, b, Term.text]

set_option backward.split false in
/-- The reservation of the runtime failure notices appends the outcome of each
person without a destination. -/
theorem guardPrepare_discharge {s x out : Term} {j r : List Term} (call : guardPrepareOf s x j = .ok (out, r)) :
    out = nil ∨ AllQ Appended (wrap (out.get (b "events"))) := by
  revert call
  unfold guardPrepareOf
  unfold_native "VerifiedKernel.Session.Settlement.guardPrepare"
  intro call
  obtain ⟨_, _, _, call⟩ := bind_ok call
  split at call
  · exact Or.inl (pure_ok call)
  obtain ⟨_, _, _, call⟩ := bind_ok call
  dsimp only at call
  split at call
  · exact Or.inl (pure_ok call)
  iterate 4 obtain ⟨_, _, _, call⟩ := bind_ok call
  iterate 5 obtain ⟨_, _, _, call⟩ := bind_ok call
  right
  rw [pure_ok call, events_of_reservation]
  exact prepareEvents_allQ (fun _ found => Or.inr found) _ _ _
/-- The terminal settlement appends no outcome: only the reply's own
completion notices, a completed repair, and its settlement with the ack. -/
theorem terminal_discharge {s record result output : Term} {input j r : List Term}
    (call : Settlement.terminal s record result input j = .ok (output, r)) :
    output = nil ∨ ∃ events, output = list events ∧ AllQ (fun raw => raw ∈ input ∨ Appended raw) events := by
  unfold Settlement.terminal at call
  obtain ⟨owned, _, hmatches, call⟩ := bind_ok call
  split at call
  · left; exact pure_ok call
  obtain ⟨sid, _, hsid, call⟩ := bind_ok call
  obtain ⟨mid, _, -, call⟩ := bind_ok call
  obtain ⟨start, _, -, call⟩ := bind_ok call
  obtain ⟨notices, _, hnotices, call⟩ := bind_ok call
  obtain ⟨next, _, hnext, call⟩ := bind_ok call
  obtain ⟨after, _, hafter, call⟩ := bind_ok call
  obtain ⟨phase, _, hphase, call⟩ := bind_ok call
  obtain ⟨ready, _, hready, call⟩ := bind_ok call
  obtain ⟨running, _, hrunning, call⟩ := bind_ok call
  split at call
  · left; exact pure_ok call
  obtain ⟨nid, _, hnid, call⟩ := bind_ok call
  obtain ⟨hwm, _, hhwm, call⟩ := bind_ok call
  right
  refine ⟨_, pure_ok call, ?_⟩
  intro raw member normal
  rcases List.mem_append.mp member with pre | settled
  · rcases List.mem_append.mp pre with pre | notice
    · rcases List.mem_append.mp pre with kept | repair
      · exact Or.inl (withoutWake_sub kept)
      · exfalso
        split at repair
        · simp only [List.mem_cons, List.not_mem_nil, or_false] at repair
          subst raw
          obtain ⟨event, _, _, read, found⟩ := normal
          exact completedRepair_quiet _ _ _ _ read found
        · simp at repair
    · exfalso
      obtain ⟨event, _, _, read, found⟩ := normal
      exact notices_quiet hnotices raw notice _ _ _ read found
  · exact Or.inr (Or.inl ⟨_, _, terminalEvents_discharge settled normal⟩)

theorem ownWait_quiet (sid : Term) (ids : List Term) :
    ∀ raw ∈ ids.map (fun id => Term.map [(b "type", b "wait_clear"), (b "session_id", sid), (b "tool_call_id", id)]),
      RawQuiet raw := by
  intro raw member
  obtain ⟨_, _, rfl⟩ := List.mem_map.mp member
  exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

theorem receipt_idle_quiet (sid details : Term) :
    ∀ raw ∈ [Term.map [(b "type", b "session_event"), (b "session_id", sid),
        (b "kind", b "runtime_failure_reply_settled"), (b "event", details)],
      Term.map [(b "type", b "status"), (b "session_id", sid), (b "status", b "idle")]], RawQuiet raw := by
  intro raw member
  simp only [List.mem_cons, List.not_mem_nil, or_false] at member
  rcases member with rfl | rfl
  · exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)
  · exact statusIdle_quiet sid

theorem repair_exhausted_quiet (sid hwm : Term) :
    ∀ raw ∈ [Term.map [(b "type", b "visible_reply_repair"), (b "session_id", sid),
      (b "status", b "exhausted"), (b "diagnostic_hwm", hwm)]], RawQuiet raw := by
  intro raw member
  simp only [List.mem_cons, List.not_mem_nil, or_false] at member
  subst raw
  exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)

set_option backward.split false in
/-- The settlement of the runtime failure notices appends each noticed
person's outcome, the outcome of every entry a non-model stop leaves, what a
runaway abandons, and its settlement with the ack. -/
theorem guardSettlement_discharge {s output : Term} {results input j r : List Term}
    (call : Settlement.guardSettlement s results input j = .ok (output, r)) :
    output = nil ∨ ∃ events, output = list events ∧ AllQ (fun raw => raw ∈ input ∨ Appended raw) events := by
  have base : AllQ (fun raw => raw ∈ input ∨ Appended raw) input := fun raw member _ => Or.inl member
  unfold Settlement.guardSettlement at call
  repeat' first
    | exact (fail_ok call).elim
    | (execution_head_is call "Pure.pure"
       rw [pure_ok call]
       first
         | exact Or.inl rfl
         | (right; refine ⟨_, rfl, ?_⟩
            repeat' first
              | exact base
              | exact allQ_nil
              | exact allQ_resolved (fun _ found => Or.inr (Or.inr found)) (resolutions_resolved _ _ _)
              | exact allQ_resolved (fun _ found => Or.inr (Or.inr found)) (leftEvents_resolved _ _ _)
              | exact allQ_quiet (abandonEvents_quiet _ _ _)
              | exact allQ_quiet (ownWait_quiet _ _)
              | exact allQ_quiet (receipt_idle_quiet _ _)
              | exact allQ_quiet (repair_exhausted_quiet _ _)
              | exact terminalEvents_allQ (fun sid hwm => Or.inr (Or.inl ⟨sid, hwm, rfl⟩)) _ _ _ _
              | apply allQ_withoutWakes
              | (apply allQ_append; done)
              | apply allQ_append
              | split))
    | (execution_head_is call "Bind.bind"
       have bound := bind_ok call; clear call; rcases bound with ⟨_, _, _, call⟩)
    | split at call
    | dsimp only at call
set_option backward.split false in
/-- The channel welcome's settlement appends a completed repair and its
settlement with the ack. -/
theorem onboarding_discharge {s output : Term} {results input j r : List Term} {router : Bool}
    (call : Settlement.onboarding s results input router j = .ok (output, r)) :
    output = nil ∨ ∃ events, output = list events ∧ AllQ (fun raw => raw ∈ input ∨ Appended raw) events := by
  unfold Settlement.onboarding at call
  obtain ⟨_, _, _, call⟩ := bind_ok call
  split at call
  · exact Or.inl (pure_ok call)
  obtain ⟨_, _, _, call⟩ := bind_ok call
  split at call
  · exact Or.inl (pure_ok call)
  iterate 5 obtain ⟨_, _, _, call⟩ := bind_ok call
  try dsimp only at call
  iterate 3 obtain ⟨_, _, _, call⟩ := bind_ok call
  split at call
  · exact Or.inl (pure_ok call)
  iterate 2 obtain ⟨_, _, _, call⟩ := bind_ok call
  right
  refine ⟨_, pure_ok call, ?_⟩
  refine allQ_append (allQ_append (fun raw member _ => Or.inl member) ?_)
    (terminalEvents_allQ (fun sid hwm => Or.inr (Or.inl ⟨sid, hwm, rfl⟩)) _ _ _ _)
  intro raw member normal
  simp only [List.mem_singleton] at member
  subst raw
  obtain ⟨event, _, _, read, found⟩ := normal
  exact absurd found (completedRepair_quiet _ _ _ _ read)
theorem guard_quiet {track reset : Term} {results : List Term} (resetQuiet : RawQuiet reset) :
    ∀ raw ∈ (if (track.truthy && !(results.all fun result => result.get (a "status") == b "guidance")) = true
        then [reset] else []), RawQuiet raw := by
  intro raw member
  split at member
  · simp only [List.mem_cons, List.not_mem_nil, or_false] at member
    subst raw
    exact resetQuiet
  · simp at member

theorem idle_quiet {c : Bool} {sid : Term} :
    ∀ raw ∈ (if c = true then [Term.map [(b "type", b "status"), (b "session_id", sid), (b "status", b "idle")]]
      else []), RawQuiet raw := by
  intro raw member
  split at member
  · simp only [List.mem_cons, List.not_mem_nil, or_false] at member
    subst raw
    exact statusIdle_quiet sid
  · simp at member

theorem produced_input {Q : Term → Prop} {input : List Term} {x : Term} (base : AllQ Q input)
    (lift : ∀ raw, Appended raw → Q raw)
    (shape : x = nil ∨ ∃ events, x = list events ∧ AllQ (fun raw => raw ∈ input ∨ Appended raw) events) :
    Produced Q x := by
  rcases shape with none | ⟨events, same, all⟩
  · exact Or.inl none
  · refine Or.inr ⟨events, same, fun raw member normal => ?_⟩
    rcases all raw member normal with kept | appended
    · exact base raw kept normal
    · exact lift raw appended

set_option backward.split false in
/-- A tool batch's settlement appends only what its settlement producers append. -/
theorem batch_discharge {s hostEvents stored track unsettled reset router output : Term} {j r : List Term}
    (unsettledQuiet : RawQuiet unsettled) (resetQuiet : RawQuiet reset)
    (call : Settlement.batch s (.tuple [hostEvents, stored, track, unsettled, reset, router]) j = .ok (output, r)) :
    ∃ events, output = list events ∧ AllQ (fun raw =>
      (∃ xs, hostEvents = .list xs ∧ raw ∈ xs) ∨ Appended raw) events := by
  unfold Settlement.batch at call
  try dsimp only at call
  obtain ⟨host, _, hhost, call⟩ := bind_ok call
  have hostIs := (asList_ok_iff.mp hhost).1
  obtain ⟨results, _, hresults, call⟩ := bind_ok call
  try dsimp only at call
  obtain ⟨next, _, hnext, call⟩ := bind_ok call
  obtain ⟨_, _, _, call⟩ := bind_ok call
  obtain ⟨_, _, _, call⟩ := bind_ok call
  obtain ⟨_, _, _, call⟩ := bind_ok call
  obtain ⟨sid, _, hsid, call⟩ := bind_ok call
  try dsimp only at call
  have hostQ : AllQ (fun raw => (∃ xs, hostEvents = .list xs ∧ raw ∈ xs) ∨ Appended raw) host :=
    fun raw member _ => Or.inl ⟨host, hostIs, member⟩
  have base := fun c => allQ_append (allQ_append hostQ (allQ_quiet (guard_quiet (track := track)
    (results := results) resetQuiet))) (allQ_quiet (idle_quiet (c := c) (sid := sid)))
  have lift : ∀ raw, Appended raw → (∃ xs, hostEvents = .list xs ∧ raw ∈ xs) ∨ Appended raw :=
    fun raw found => Or.inr found
  have tail : ∀ {events rest : List Term} {output : Term} {j r : List Term},
      AllQ (fun raw => (∃ xs, hostEvents = .list xs ∧ raw ∈ xs) ∨ Appended raw) events →
      (if Settlement.settled events = true then pure (list events)
        else do
          let x ← Settlement.onboarding s rest events router.truthy
          pure (x.default (list events))) j = .ok (output, r) →
      ∃ out, output = list out ∧ AllQ (fun raw => (∃ xs, hostEvents = .list xs ∧ raw ∈ xs) ∨ Appended raw) out := by
    intro events rest output j r all call
    split at call
    · exact ⟨events, pure_ok call, all⟩
    · obtain ⟨x, _, hx, call⟩ := bind_ok call
      rw [pure_ok call]
      exact default_step (produced_input all lift (onboarding_discharge hx)) all
  split at call
  · obtain ⟨te, _, hte, call⟩ := bind_ok call
    have tp := produced_input (base _) lift (terminal_discharge hte)
    split at call
    · rename_i present
      obtain ⟨ev, _, hev, call⟩ := bind_ok call
      obtain ⟨evs, _, hevs, call⟩ := bind_ok call
      have same := pure_ok hev
      subst ev
      rcases tp with none | ⟨out, listed, all⟩
      · rw [none] at present
        exact absurd present (by decide)
      · subst te
        have := (asList_ok_iff.mp hevs).1
        cases this
        exact tail all call
    · obtain ⟨g, _, hg, call⟩ := bind_ok call
      have gp := produced_input (base _) lift (guardSettlement_discharge hg)
      obtain ⟨ev, _, hev, call⟩ := bind_ok call
      have same := pure_ok hev
      subst ev
      obtain ⟨evs, _, hevs, call⟩ := bind_ok call
      obtain ⟨out, listed, all⟩ := default_step gp (base _)
      rw [listed] at hevs
      have := (asList_ok_iff.mp hevs).1
      cases this
      exact tail all call
  · obtain ⟨ev, _, hev, call⟩ := bind_ok call
    obtain ⟨evs, _, hevs, call⟩ := bind_ok call
    have same := pure_ok hev
    subst ev
    have := (asList_ok_iff.mp hevs).1
    cases this
    exact tail (base _) call
  · obtain ⟨g, _, hg, call⟩ := bind_ok call
    have gp := produced_input (base _) lift (guardSettlement_discharge hg)
    obtain ⟨ev, _, hev, call⟩ := bind_ok call
    have same := pure_ok hev
    subst ev
    obtain ⟨evs, _, hevs, call⟩ := bind_ok call
    obtain ⟨out, listed, all⟩ := default_step gp (base _)
    rw [listed] at hevs
    have := (asList_ok_iff.mp hevs).1
    cases this
    exact tail all call

set_option backward.split false in
/-- `finish_output` appends the outcome `declined` of each person a deliberate
silence leaves, or an ack, besides the record's own events. -/
theorem finishOutput_discharge {s leading assistant hwm phase terminal unsettled output : Term} {j r : List Term}
    (unsettledQuiet : RawQuiet unsettled)
    (call : finishOutputOf s (.tuple [leading, assistant, hwm, phase, terminal, unsettled]) j = .ok (output, r)) :
    ∃ events fopts plan, output = .tuple [a "ok", list events, fopts, plan] ∧
      AllQ (fun raw => (∃ xs, leading = .list xs ∧ raw ∈ xs) ∨ raw = assistant ∨ Appended raw) events := by
  revert call
  unfold finishOutputOf
  unfold_native "VerifiedKernel.Session.Presentation.finishOutput"
  intro call
  try dsimp only at call
  obtain ⟨sid, _, hsid, call⟩ := bind_ok call
  obtain ⟨xs, _, hxs, call⟩ := bind_ok call
  have leadingIs := (asList_ok_iff.mp hxs).1
  have baseQ : AllQ (fun raw => (∃ xs, leading = .list xs ∧ raw ∈ xs) ∨ raw = assistant ∨ Appended raw)
      (xs ++ [assistant]) := by
    intro raw member _
    rcases List.mem_append.mp member with here | there
    · exact Or.inl ⟨xs, leadingIs, here⟩
    · simp only [List.mem_cons, List.not_mem_nil, or_false] at there
      exact Or.inr (Or.inl there)
  try dsimp only at call
  split at call
  · obtain ⟨_, _, _, call⟩ := bind_ok call
    obtain ⟨_, _, _, call⟩ := bind_ok call
    try dsimp only at call
    split at call
    · refine ⟨_, _, _, pure_ok call, allQ_append baseQ ?_⟩
      intro raw member normal
      simp only [List.mem_cons, List.not_mem_nil, or_false] at member
      rcases member with rfl | rfl
      · exact absurd normal (fun n => quiet_normal (blockedFact_quiet _ _) n)
      · exact absurd normal (fun n => quiet_normal (statusIdle_quiet _) n)
    · refine ⟨_, _, _, pure_ok call, allQ_append (allQ_append baseQ
        (declinedEvents_allQ (fun _ found => Or.inr (Or.inr (Or.inr found))) _ _ _)) ?_⟩
      intro raw member normal
      simp only [List.mem_cons, List.not_mem_nil, or_false] at member
      rcases member with rfl | rfl
      · revert normal
        exact ite_cases (P := fun t => NormalizesTo t DischargeEvent →
            (∃ xs, leading = .list xs ∧ t ∈ xs) ∨ t = assistant ∨ Appended t)
          (fun _ _ => Or.inr (Or.inr (Or.inl ⟨_, _, rfl⟩)))
          (fun _ normal => absurd normal (fun n => quiet_normal unsettledQuiet n))
      · exact absurd normal (fun n => quiet_normal (statusIdle_quiet _) n)
  · obtain ⟨silentOk, _, hsilent, call⟩ := bind_ok call
    split at call
    · obtain ⟨extra, _, hextra, call⟩ := bind_ok call
      refine ⟨_, _, _, pure_ok call, allQ_append (allQ_append baseQ ?_) ?_⟩
      · intro raw member normal
        obtain ⟨same, _⟩ := transitionEvents_discharge hextra raw member normal
        exact Or.inr (Or.inr (Or.inl ⟨_, _, same⟩))
      · intro raw member normal
        simp only [List.mem_cons, List.not_mem_nil, or_false] at member
        rcases member with rfl | rfl
        · exact Or.inr (Or.inr (Or.inl ⟨_, _, rfl⟩))
        · exact absurd normal (fun n => quiet_normal (statusIdle_quiet _) n)
    · obtain ⟨decision, _, hdecision, call⟩ := bind_ok call
      obtain ⟨extra, _, hextra, call⟩ := bind_ok call
      refine ⟨_, _, _, pure_ok call, allQ_append (allQ_append baseQ ?_) ?_⟩
      · intro raw member normal
        exact Or.inr (Or.inr (Or.inl ⟨_, _, repairTransition_discharge hextra raw member normal⟩))
      · apply allQ_quiet
        intro raw member
        rw [mem_ite_nil member]
        exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)
/-! ## Justification of a loop commit -/

/-- An event that the host built and the kernel committed after it checked only
the event kind. -/
def HostBuilt (event raw : Term) : Prop :=
  (∃ record, event = .tuple [a "record", record] ∧
    (raw ∈ wrap (mkey record "leading") ∨ raw = mkey record "assistant" ∨ raw ∈ intentEvents record)) ∨
  (∃ hostEvents hwm base stored, event = .tuple [a "results_stored", hostEvents, hwm, base, stored] ∧
    raw ∈ wrap hostEvents)

/-- The permitted reasons for one discharge event of a loop commit. This list
is product policy and needs owner review. -/
inductive Justified (s machine event raw : Term) : Prop where
  /-- H2: the host built the event and the kernel checks only its kind: the
  `results_stored` events and planned admission events of `finish_tool_batch`
  (its acks for a contained scheduled-task failure or an exhausted repair), and
  the outcome of each ledger entry a successful send, Task or interactive
  prompt reached (`ProviderReplyObligation.resolution_events`). -/
  | host (built : HostBuilt event raw)
  /-- An ack. It moves the watermark only when no open ledger entry is at or
  below it (`ack_lands_closed`): every person of the acknowledged activation has
  an outcome and no Task card is owed. -/
  | closed (sid hwm : Term) (ack : raw = ackEvent sid hwm ∨ raw = failureAckEvent sid hwm)
  /-- The outcome of a ledger entry the kernel records itself: a person a
  stopped activation notified or could not reach, an abandoned Task card, or a
  person a deliberate silence named. -/
  | outcome (is : Resolved raw)

theorem appended_justified {s machine event raw : Term} (found : Appended raw) : Justified s machine event raw := by
  rcases found with ⟨sid, hwm, rfl⟩ | resolved
  · exact .closed sid hwm (Or.inl rfl)
  · exact .outcome resolved



/-- Every discharge event of a loop commit has a permitted justification. -/
theorem commit_events_justified {s machine event opts mode raw : Term} {events : List Term}
    (source : CommitSource s machine event events opts mode)
    (carried : mkey machine "entry" = b "wait_timeout" → RawQuiet (mkey machine "timeout_event"))
    (member : raw ∈ events) (normal : NormalizesTo raw DischargeEvent) : Justified s machine event raw := by
  cases source with
  | overflow sid hwm eventId created seq compacted recovery =>
    exfalso
    simp only [List.mem_cons, List.not_mem_nil, or_false] at member
    rcases member with same | same
    · exact literal_raw_quiet same (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide) normal
    · exact quiet_normal (by rw [same]; exact statusIdle_quiet sid) normal
  | modelFailure sid hwm raw' info eventId created projected answer entry session ackHwm retry project ackQuery =>
    simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at member
    rcases member with (same | same) | acked
    · exact absurd normal (fun normal =>
        literal_raw_quiet same (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide) normal)
    · exact absurd normal (fun normal => quiet_normal (by rw [same]; exact statusIdle_quiet sid) normal)
    · split at acked
      · simp only [List.mem_cons, List.not_mem_nil, or_false] at acked
        exact .closed sid hwm (Or.inr acked)
      · simp at acked
  | boundaryIdle sid p entry phase named session =>
    simp only [List.mem_cons, List.not_mem_nil, or_false] at member
    exact absurd normal (fun normal => quiet_normal (by rw [member]; exact statusIdle_quiet sid) normal)
  | guardLocal events entry settle =>
    obtain ⟨j, j', call⟩ := settle
    rw [ask_local] at call
    rcases guardLocal_discharge call with none | ⟨out, same, all⟩
    · exact absurd none list_ne_nil
    · injection same with same
      subst out
      exact appended_justified (all raw member normal)
  | notice settle reply sid aid reserved entry settleAnswer settleNotList replyField noReply config session nextId
      prepare reservedMap =>
    simp only [List.mem_cons] at member
    rcases member with same | member
    · exact absurd normal (fun normal => literal_raw_quiet same (by simp [b, Term.text, Term.isBinary])
        (by decide) (by decide) normal)
    · obtain ⟨j, j', call⟩ := prepare
      rw [ask_prepare] at call
      rcases guardPrepare_discharge call with none | all
      · rw [none] at reservedMap; exact absurd reservedMap (by decide)
      · have read : mkey reserved "events" = reserved.get (b "events") := by simp [mkey, reservedMap]
        rw [read] at member
        exact appended_justified (all raw member normal)
  | noticeCleanup now events entry cleanup nonempty =>
    exfalso
    obtain ⟨j, j', call⟩ := cleanup
    rw [ask_cleanup] at call
    rcases guardCleanup_quiet call with none | ⟨out, same, quiet⟩
    · exact list_ne_nil none
    · cases same
      exact quiet_normal (quiet raw member) normal
  | finalOutput record nmid sid aid unsettledId created tag outputEvents fopts plan onboarding events entry
      phase nextId fresh checked aidIs session finish onboardingCase committed =>
    obtain ⟨j, j', call⟩ := finish
    rw [ask_finish] at call
    obtain ⟨finished, fopts', plan', shape, all⟩ := finishOutput_discharge
      (literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)) call
    cases shape
    have fromFinish : ∀ raw, raw ∈ finished → NormalizesTo raw DischargeEvent → Justified s machine event raw := by
      intro raw member normal
      rcases all raw member normal with ⟨xs, leading, present⟩ | assistant | found
      · exact .host (Or.inl ⟨record, entry, Or.inl (by rw [leading]; exact present)⟩)
      · exact .host (Or.inl ⟨record, entry, Or.inr (Or.inl assistant)⟩)
      · exact appended_justified found
    rcases onboardingCase with ⟨_, router, answer⟩ | ⟨_, none⟩
    · split at committed
      · obtain ⟨j, j', call⟩ := answer
        rw [ask_onboarding] at call
        obtain ⟨_, _, empty, call⟩ := bind_ok call
        obtain ⟨input, _, hinput, call⟩ := bind_ok call
        have same := (asList_ok_iff.mp hinput).1
        cases same
        rcases onboarding_discharge call with none | ⟨out, listed, all⟩
        · rw [none] at committed; cases committed
        · rw [listed] at committed
          cases committed
          rcases all raw member normal with kept | found
          · exact fromFinish raw kept normal
          · exact appended_justified found
      · cases committed
        exact fromFinish raw member normal
    · subst onboarding
      cases committed
      exact fromFinish raw member normal
  | intent record nmid entry phase nextId fresh checked roundStart roundCommitted =>
    exact .host (Or.inl ⟨record, entry, Or.inr (Or.inr member)⟩)
  | settle hostEvents hwm base stored nmid sid unsettledId unsettledAt resetId resetAt router events entry
      phase nextId fresh checked session settleAnswer =>
    obtain ⟨j, j', call⟩ := settleAnswer
    rw [ask_batch] at call
    obtain ⟨out, same, all⟩ := batch_discharge
      (literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide))
      (literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)) call
    cases same
    rcases all raw member normal with ⟨xs, listed, present⟩ | found
    · exact .host (Or.inr ⟨hostEvents, hwm, base, stored, entry, by rw [listed]; exact present⟩)
    · exact appended_justified found
  | waitExtend sid wait busy now ceiling next entry session waitField ceilingIs decided =>
    exfalso
    simp only [List.mem_cons, List.not_mem_nil, or_false] at member
    exact literal_raw_quiet member (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide) normal
  | waitTimeoutFresh waitId source timeout entry answer present =>
    exfalso
    simp only [List.mem_cons, List.not_mem_nil, or_false] at member
    subst raw
    obtain ⟨j, j', call⟩ := answer
    rw [ask_timeout] at call
    exact quiet_normal (waitTimeout_quiet call present) normal
  | waitTimeoutCarried value entry timer =>
    exfalso
    simp only [List.mem_cons, List.not_mem_nil, or_false] at member
    subst raw
    exact quiet_normal (carried timer) normal



theorem hwmEvents_quiet (hwm : Term) : ∀ raw ∈ PendingRevision.hwmEvents hwm, RawQuiet raw := by
  intro raw member
  unfold PendingRevision.hwmEvents at member
  split at member
  · simp only [List.mem_cons, List.not_mem_nil, or_false] at member
    subst raw
    exact literal_quiet (by simp [b, Term.text, Term.isBinary]) (by decide) (by decide)
  · simp at member

/-- A discharging commit of a commit source: some event of the commit is a
discharge event, and every such event has a permitted justification. `extra`
is the host's watermark tail, which must not discharge. -/
theorem commit_discharge_justified {s machine event opts mode t : Term} {events extra : List Term}
    (source : CommitSource s machine event events opts mode)
    (carried : mkey machine "entry" = b "wait_timeout" → RawQuiet (mkey machine "timeout_event"))
    (extraQuiet : ∀ raw ∈ extra, RawQuiet raw)
    (apply : ResidentBatch s (events ++ extra) t) (discharges : Discharges s t) :
    (∃ raw ∈ events, NormalizesTo raw DischargeEvent) ∧
      ∀ raw ∈ events, NormalizesTo raw DischargeEvent → Justified s machine event raw := by
  refine ⟨?_, fun raw member normal => commit_events_justified source carried member normal⟩
  obtain ⟨raw, member, normal⟩ := resident_batch_discharge_source apply discharges
  rcases List.mem_append.mp member with here | there
  · exact ⟨raw, here, normal⟩
  · exact absurd normal (fun normal => quiet_normal (extraQuiet raw there) normal)

/-- Property A for one step of the loop. Suppose the host applies a commit of
`Loop.step` to the state that the step read (H1), and the application lowers
the ack watermark or removes an obligation key. Then the commit carries an ack
or a resolution, and each such event has a permitted justification.
`carried` says that the timeout event that the machine carries for a
`wait_timeout` entry is quiet. `loop_chain_discharge_justified` proves it for
every machine of a `LoopChain`. -/
theorem loop_discharge_justified {s machine event machine' opts mode hwm t : Term}
    {effects events : List Term}
    (step : StepOK Loop.queryAsk s machine event machine' effects)
    (committed : commitEffect events opts mode ∈ effects)
    (carried : mkey machine "entry" = b "wait_timeout" → RawQuiet (mkey machine "timeout_event"))
    (apply : ResidentBatch s (events ++ PendingRevision.hwmEvents hwm) t) (discharges : Discharges s t) :
    (∃ raw ∈ events, NormalizesTo raw DischargeEvent) ∧
      ∀ raw ∈ events, NormalizesTo raw DischargeEvent → Justified s machine event raw :=
  commit_discharge_justified (step_commit_source step committed) carried (hwmEvents_quiet hwm) apply discharges

/-! ## The machine invariant for the carried timeout event

`LoopChain` (from `WorkEmbedding`) holds the machines that the kernel returned
and the host passed back unchanged. Every such machine keeps its carried
timeout event quiet: the event comes from `wait_timeout_event`, which never
builds an ack or a resolution. The walk copies `LoopChain.safe` with `RawQuiet`
in place of `RawOrdinary`. -/

theorem raw_quiet_non_map {v : Term} (plain : v.isMap = false) : RawQuiet v := by
  intro normalized journal rest call
  unfold shallowStringify at call
  obtain ⟨xs, _, read, _⟩ := bind_ok call
  cases v <;> simp_all [entries, Term.isMap, fail, throw, throwThe, MonadExceptOf.throw, StateT.lift,
    Functor.map, Except.map]

/-- The carried timeout event of a machine whose entry is `wait_timeout` is quiet. -/
def MachineQuiet (machine : Term) : Prop :=
  mkey machine "entry" = b "wait_timeout" → RawQuiet (mkey machine "timeout_event")

def QuietOut (out : Term) : Prop := ∃ machine effects, out = .tuple [machine, list effects] ∧ MachineQuiet machine

theorem quiet_nil_entry {m : Term} (absent : mkey m "entry" = nil) : MachineQuiet m := by
  intro he
  rw [absent] at he
  cases he

syntax "close_quiet" : tactic
macro_rules
  | `(tactic| close_quiet) => `(tactic|
    (refine ⟨_, _, rfl, ?_⟩
     unfold MachineQuiet
     try split
     all_goals
       safe_norm
       first
         | assumption
         | (intro he; cases he)
         | (intro _; exact raw_quiet_non_map rfl)))

theorem guardOutcome_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% guardOutcome) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop guardOutcome
  run_split
  all_goals close_quiet

theorem park_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% park) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop park
  run_split
  all_goals first
    | close_quiet

theorem guardNotice_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% guardNotice) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop guardNotice
  unfold_loop finalStop
  run_split
  all_goals first
    | close_quiet

theorem noticeCleanup_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% noticeCleanup) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop noticeCleanup
  run_split
  all_goals first
    | close_quiet

theorem finalize_quiet {state m out : Term} {terminal : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% finalize) Loop.queryAsk state m terminal j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop finalize
  run_split
  all_goals first
    | close_quiet

theorem finalRecord_quiet {state m out : Term} {record : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% finalRecord) Loop.queryAsk state m record j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop finalRecord
  run_split
  all_goals first
    | close_quiet
    | exact finalize_quiet safe h
    | exact finalize_quiet safe prior

theorem modelFailure_quiet {state m out : Term} {info : Term} {recover : Bool} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% modelFailure) Loop.queryAsk state m info recover j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop modelFailure
  run_split
  all_goals first
    | close_quiet

theorem modelFailed_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% modelFailed) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop modelFailed
  run_split
  all_goals first
    | close_quiet

theorem toolTurn_quiet {m out : Term} {outcome : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% toolTurn) m outcome j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop toolTurn
  run_split
  all_goals first
    | close_quiet

theorem intentRecord_quiet {state m out : Term} {record : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% intentRecord) state m record j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop intentRecord
  run_split
  all_goals first
    | close_quiet
    | exact toolTurn_quiet safe h
    | exact toolTurn_quiet safe prior
    | (obtain ⟨_, rfl⟩ := advance_ok (hyp% (loop% advance) m _ _ _ = _)
       obtain ⟨_, rfl⟩ := advance_ok (hyp% (loop% advance) _ _ _ _ = _)
       close_quiet)

theorem toolsDone_quiet {state m out : Term} {results async : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% toolsDone) Loop.queryAsk state m results async j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop toolsDone
  run_split
  all_goals first
    | close_quiet
    | (obtain ⟨_, rfl⟩ := advance_ok (hyp% (loop% advance) m _ _ _ = _)
       close_quiet)

theorem resultsStored_quiet {state m out : Term} {events hwm base stored : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% resultsStored) Loop.queryAsk state m events hwm base stored j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop resultsStored
  run_split
  all_goals first
    | close_quiet

theorem quiet_after_park {next parked : Term} {prefix_ : List Term}
    (parkOut : QuietOut (.tuple [next, parked])) : QuietOut (.tuple [next, list (prefix_ ++ wrap parked)]) := by
  obtain ⟨m, effs, same, safe⟩ := parkOut
  simp only [Term.tuple.injEq, List.cons.injEq, and_true] at same
  obtain ⟨rfl, _⟩ := same
  exact ⟨_, _, rfl, safe⟩

theorem outputCommitted_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% outputCommitted) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  have safe' := safe
  unfold MachineQuiet at safe
  unfold_loop outputCommitted
  run_split
  all_goals first
    | close_quiet
    | exact quiet_after_park (park_quiet safe' prior)

theorem continuation_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% continuation) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  have safe' := safe
  unfold MachineQuiet at safe
  unfold_loop continuation
  run_split
  all_goals try (obtain ⟨_, rfl⟩ := advance_ok (hyp% (loop% advance) m _ _ _ = _))
  all_goals first
    | close_quiet
    | (refine quiet_after_park (park_quiet ?_ prior)
       unfold MachineQuiet
       safe_norm
       exact safe)

theorem expire_quiet {state m busy out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% expire) state m busy j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop expire
  run_split
  all_goals try split_decide
  all_goals run_split
  all_goals close_quiet

theorem expireEntry_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% expireEntry) state m j = .ok (out, j')) : QuietOut out := by
  have safe' := safe
  unfold MachineQuiet at safe
  unfold_loop expireEntry
  run_split
  all_goals first
    | close_quiet
    | (refine expire_quiet ?_ h
       unfold MachineQuiet
       safe_norm
       exact safe)

theorem activation_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% activation) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop activation
  run_split
  all_goals first
    | close_quiet
    | (refine expireEntry_quiet ?_ h
       unfold MachineQuiet
       safe_norm
       exact safe)

theorem timeoutEntry_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% timeoutEntry) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  unfold MachineQuiet at safe
  unfold_loop timeoutEntry
  run_split
  all_goals first
    | close_quiet
    | (refine expireEntry_quiet ?_ h
       unfold MachineQuiet
       safe_norm
       intro _
       have call := (hyp% Loop.queryAsk state "wait_timeout_event" _ _ = _)
       rw [ask_timeout] at call
       exact waitTimeout_quiet call (not_true_false ‹_›))

theorem classify_quiet {state m out : Term} {j j' : List Term} (safe : MachineQuiet m)
    (h : (loop% classify) Loop.queryAsk state m j = .ok (out, j')) : QuietOut out := by
  have safe' := safe
  unfold MachineQuiet at safe
  open_classify
  -- Select the helper lemma by the execution head. A failed `exact` against another helper
  -- unfolds both helper bodies before it fails.
  all_goals first
    | (execution_head_is h "VerifiedKernel.Session.Loop.finalize"; refine finalize_quiet ?_ h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.toolTurn"; refine toolTurn_quiet ?_ h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.modelFailure"; refine modelFailure_quiet ?_ h)
    | (execution_head_is prior "VerifiedKernel.Session.Loop.finalize"; refine finalize_quiet ?_ prior)
    | (execution_head_is prior "VerifiedKernel.Session.Loop.toolTurn"; refine toolTurn_quiet ?_ prior)
    | (execution_head_is prior "VerifiedKernel.Session.Loop.modelFailure"
       refine modelFailure_quiet ?_ prior)
  all_goals first
    | exact safe'
    | (unfold MachineQuiet
       safe_norm
       exact safe)

theorem step_quiet_out {state machine event out : Term} {j j' : List Term} (safe : MachineQuiet machine)
    (h : Loop.stepWith Loop.queryAsk state (.tuple [machine, event]) j = .ok (out, j')) : QuietOut out := by
  have safe' := safe
  unfold MachineQuiet at safe
  unfold Loop.stepWith at h
  unfold_loop finalStop
  run_split
  all_goals first
    | (execution_head_is h "Pure.pure"; close_quiet)
    | close_quiet
    | (execution_head_is h "VerifiedKernel.Session.Loop.finalRecord"
       exact finalRecord_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.intentRecord"
       exact intentRecord_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.toolsDone"
       exact toolsDone_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.resultsStored"
       exact resultsStored_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.expire"
       exact expire_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.classify"
       exact classify_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.outputCommitted"
       exact outputCommitted_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.modelFailed"
       exact modelFailed_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.noticeCleanup"
       exact noticeCleanup_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.guardOutcome"
       exact guardOutcome_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.continuation"
       exact continuation_quiet safe' h)
    | (execution_head_is h "VerifiedKernel.Session.Loop.guardNotice"
       refine guardNotice_quiet ?_ h
       first
         | exact safe'
         | (refine quiet_nil_entry ?_
            safe_norm
            simp))
    | (execution_head_is h "VerifiedKernel.Session.Loop.modelFailure"
       refine modelFailure_quiet (quiet_nil_entry ?_) h
       safe_norm
       simp)
    | (execution_head_is h "VerifiedKernel.Session.Loop.activation"
       refine activation_quiet ?_ h
       first
         | exact safe'
         | (intro he
            safe_norm
            simp only [↓reduceIte, show ("round" = "entry") = False from by decide] at he
            exact absurd he (binary_ne (by decide)))
         | (unfold MachineQuiet
            safe_norm
            exact safe))
    | (execution_head_is h "VerifiedKernel.Session.Loop.timeoutEntry"
       refine timeoutEntry_quiet ?_ h
       first
         | exact safe'
         | (intro _
            refine raw_quiet_non_map ?_
            safe_norm
            simp [nil, Term.isMap]))

/-- The kernel keeps every machine it returns safe: a carried timeout event is
ordinary. -/
theorem step_machine_quiet {state machine event machine' : Term} {effects : List Term}
    (h : StepOK Loop.queryAsk state machine event machine' effects) (safe : MachineQuiet machine) :
    MachineQuiet machine' := by
  obtain ⟨j, j', h⟩ := h
  obtain ⟨m, effs, same, safeOut⟩ := step_quiet_out safe h
  simp only [Term.tuple.injEq, List.cons.injEq, and_true] at same
  rw [same.1]
  exact safeOut

/-- The machine before the first event is safe. -/
theorem initial_machine_quiet : MachineQuiet nil := fun he => Term.noConfusion he

theorem loopChain_quiet {machine : Term} (chain : LoopChain machine) : MachineQuiet machine := by
  induction chain with
  | initial => exact initial_machine_quiet
  | step _ h ih => exact step_machine_quiet h ih


/-- Property A for a loop step on a machine that the kernel produced and the
host passed back unchanged (`LoopChain`). The carried timeout event needs no
separate hypothesis. -/
theorem loop_chain_discharge_justified {s machine event machine' opts mode hwm t : Term}
    {effects events : List Term} (chain : LoopChain machine)
    (step : StepOK Loop.queryAsk s machine event machine' effects)
    (committed : commitEffect events opts mode ∈ effects)
    (apply : ResidentBatch s (events ++ PendingRevision.hwmEvents hwm) t) (discharges : Discharges s t) :
    (∃ raw ∈ events, NormalizesTo raw DischargeEvent) ∧
      ∀ raw ∈ events, NormalizesTo raw DischargeEvent → Justified s machine event raw :=
  loop_discharge_justified step committed (loopChain_quiet chain) apply discharges

end VerifiedKernel.Session.LoopDischarge
