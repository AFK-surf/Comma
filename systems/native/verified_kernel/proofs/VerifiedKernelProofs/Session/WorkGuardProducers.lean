import VerifiedKernelProofs.Session.WorkPresentationProducers
import VerifiedKernelProofs.Proof.NativeProducerTactic
import VerifiedKernelProofs.Proof.OwnerControlFrameTactic

namespace VerifiedKernel.Session.WorkConservation
open Data
set_option Elab.async false

abbrev guardPrepareNative : Term → Term → KernelM Term :=
  native_decl% "VerifiedKernel.Session.Settlement.guardPrepare"

abbrev guardCleanupNative : Op :=
  native_decl% "VerifiedKernel.Session.Settlement.guardCleanupEvents"

theorem prepare_events_ordinary (sid : Term) (keys : List Term) (attempt : Term) :
    OrdinaryBatch (Settlement.prepareEvents sid keys attempt) := by
  intro event member
  simp only [Settlement.prepareEvents, List.mem_append, List.mem_map, List.mem_singleton] at member
  rcases member with ⟨_, _, rfl⟩ | rfl
  all_goals constructor
  all_goals simp +decide [Settlement.resolvedAs, OrdinaryKind, BinaryKeys, Term.get, b, Term.text, Term.isBinary]

theorem events_of_reservation (attempt events : Term) :
    (Term.map [(b "attempt", attempt), (b "events", events)]).get (b "events") = events := by
  simp +decide [Term.get, b, Term.text]

/-- The reservation of the runtime failure notices commits an ordinary batch. -/
theorem guard_prepare_event_ordinary {state aid output : Term} {journal rest : List Term}
    (call : guardPrepareNative state aid journal = .ok (output, rest)) :
    output = nil ∨ OrdinaryBatch (wrap (output.get (b "events"))) := by
  unfold guardPrepareNative at call
  unfold_execution_head call
  repeat' first
    | (execution_head_is call "Pure.pure"; rw [pure_ok call]; left; rfl)
    | (execution_head_is call "Pure.pure"; rw [pure_ok call]; right
       rw [events_of_reservation]
       exact prepare_events_ordinary _ _ _)
    | (execution_head_is call "Bind.bind"
       have bound := bind_ok call; clear call; rcases bound with ⟨_, _, _, call⟩)
    | dsimp only at call
    | split at call

theorem cleanup_notices_ordinary (sid : Term) (stale results : List Term) (now : Term) :
    OrdinaryBatch (Settlement.cleanupNotices sid stale results now) := by
  intro event member
  obtain ⟨id, _, rfl⟩ := List.mem_map.mp member
  dsimp only
  constructor
  · simp +decide [BinaryKeys, b, Term.text, Term.isBinary]
  · by_cases done : (Settlement.completedResult results id != nil) = true <;>
      simp +decide [done, OrdinaryKind, Term.get, b, Term.text]

theorem cleanup_cancels_ordinary (sid : Term) (targets results : List Term) (now : Term) :
    OrdinaryBatch (Settlement.cleanupCancels sid targets results now) := by
  intro event member
  obtain ⟨id, _, rfl⟩ := List.mem_map.mp member
  dsimp only
  split
  all_goals constructor
  all_goals simp +decide [OrdinaryKind, BinaryKeys, Term.get, b, Term.text, Term.isBinary]

theorem guard_cleanup_events_ordinary {state result now output : Term} {journal rest : List Term}
    (call : guardCleanupNative state (.tuple [result, now]) journal = .ok (output, rest)) :
    output = nil ∨ ∃ events, output = list events ∧ OrdinaryBatch events := by
  unfold guardCleanupNative at call
  unfold_execution_head call
  repeat' first
    | (execution_head_is call "Pure.pure"; rw [pure_ok call]; left; rfl)
    | (execution_head_is call "Pure.pure"; rw [pure_ok call]; right; refine ⟨_, rfl, ?_⟩
       first
         | exact cleanup_notices_ordinary _ _ _ _
         | exact ordinary_append.mpr ⟨cleanup_notices_ordinary _ _ _ _, cleanup_cancels_ordinary _ _ _ _⟩)
    | (execution_head_is call "Bind.bind"
       have bound := bind_ok call; clear call; rcases bound with ⟨_, _, _, call⟩)
    | dsimp only at call
    | split at call

end VerifiedKernel.Session.WorkConservation
