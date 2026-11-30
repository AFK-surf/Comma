import VerifiedKernelProofs.Session.WorkQueueFrames
import VerifiedKernelProofs.Session.WorkLedgerFrames
import VerifiedKernelProofs.Session.WorkAuxiliaryFrames
import VerifiedKernelProofs.Loop.DischargeFrame

/-!
# Work conservation across a handover (`WorkHandover`)

A `handover` event starts a new context generation. It moves the watermark and replaces the
context prefix. It must not lose work:

* the input queue, its ids and acknowledgment are unchanged (`QueueFrame`), so no accepted
  input that was not acknowledged is dropped;
* the transcript only grows (`TranscriptExtends`; here it is unchanged), so every message stays
  readable through the history tools;
* the input dedupe ledger is unchanged (`LedgerFrame`), so no input is admitted twice;
* the reply acknowledgment and the provider reply obligations are unchanged (`ReplyFrame`);
* the fact and stored-result lists are unchanged (`AuxiliaryFrame`);
* running background tool calls and the active wait are unchanged (`ActiveWorkKept`).

`historyHandover_keeps_work` proves all of them for the reducer.
-/

namespace VerifiedKernel.Session.WorkConservation
open Data
set_option maxHeartbeats 4000000
set_option Elab.async false

/-- Background tool calls and the active wait are unchanged. -/
def ActiveWorkKept (s t : Term) : Prop :=
  t.get (a "async_tool_calls") = s.get (a "async_tool_calls") ∧ t.get (a "wait") = s.get (a "wait")

theorem active_work_refl (s : Term) : ActiveWorkKept s s := ⟨rfl, rfl⟩

theorem active_work_trans {s t u : Term} (left : ActiveWorkKept s t) (right : ActiveWorkKept t u) :
    ActiveWorkKept s u := ⟨right.1.trans left.1, right.2.trans left.2⟩

theorem write_active_work {s t : Term} {entries : List (String × Term)} {j r : List Term}
    (h : write s entries j = .ok (t, r))
    (calls : entries.all (fun entry => entry.1 != "async_tool_calls") = true)
    (wait : entries.all (fun entry => entry.1 != "wait") = true) : ActiveWorkKept s t :=
  ⟨write_field_frame h calls, write_field_frame h wait⟩

theorem pruneResultRefs_active_work {s t : Term} {j r : List Term}
    (h : pruneResultRefs s j = .ok (t, r)) : ActiveWorkKept s t := by
  unfold pruneResultRefs at h
  repeat' first
    | exact write_active_work h (by keys_absent) (by keys_absent)
    | (have same := pure_ok h; subst t; exact active_work_refl _)
    | split at h
    | (obtain ⟨_, _, _, h⟩ := bind_ok h)

theorem pruneCompactResults_active_work {s t : Term} {j r : List Term}
    (h : pruneCompactResults s j = .ok (t, r)) : ActiveWorkKept s t := by
  unfold pruneCompactResults at h
  repeat' first
    | exact write_active_work h (by keys_absent) (by keys_absent)
    | (have same := pure_ok h; subst t; exact active_work_refl _)
    | split at h
    | (obtain ⟨_, _, _, h⟩ := bind_ok h)

theorem recomputeContext_active_work {s t : Term} {j r : List Term}
    (h : recomputeContext s j = .ok (t, r)) : ActiveWorkKept s t := by
  unfold recomputeContext at h
  repeat' first
    | exact write_active_work h (by keys_absent) (by keys_absent)
    | (have same := pure_ok h; subst t; exact active_work_refl _)
    | split at h
    | (obtain ⟨_, _, _, h⟩ := bind_ok h)

set_option backward.split false in
/-- A handover keeps running background tool calls and the active wait. -/
theorem historyHandover_active_work {s e t : Term} {j r : List Term}
    (h : historyHandover s e j = .ok (t, r)) : ActiveWorkKept s t := by
  unfold historyHandover at h
  repeat' first
    | (execution_head_is h "VerifiedKernel.Session.recomputeContext"
       exact recomputeContext_active_work h)
    | (execution_head_is h "Pure.pure"
       have same := pure_ok h
       subst t
       exact active_work_refl _)
    | (execution_head_is h "Bind.bind"
       have bound := bind_ok h
       clear h
       obtain ⟨value, _, prior, h⟩ := bound
       first
         | (execution_head_is prior "VerifiedKernel.Data.write"
            refine active_work_trans (write_active_work prior (by keys_absent) (by keys_absent)) ?_)
         | (execution_head_is prior "VerifiedKernel.Session.pruneResultRefs"
            refine active_work_trans (pruneResultRefs_active_work prior) ?_)
         | (execution_head_is prior "VerifiedKernel.Session.pruneCompactResults"
            refine active_work_trans (pruneCompactResults_active_work prior) ?_)
         | (execution_head_is prior "Pure.pure"
            have same := pure_ok prior
            subst value)
         | skip)
    | dsimp only at h
    | split at h

/-- What a handover keeps of the Session's work. -/
structure HandoverKeepsWork (s t : Term) : Prop where
  queue : QueueFrame s t
  transcript : TranscriptExtends s t
  ledger : LedgerFrame s t
  replies : LoopDischarge.ReplyFrame s t
  records : AuxiliaryFrame s t
  active : ActiveWorkKept s t

/-- **Work conservation across a handover.** -/
theorem historyHandover_keeps_work {s e t : Term} {j r : List Term}
    (h : historyHandover s e j = .ok (t, r)) : HandoverKeepsWork s t :=
  ⟨historyHandover_queue_frame h, historyHandover_extends h, historyHandover_ledger_frame h,
    LoopDischarge.historyHandover_reply_frame h, historyHandover_auxiliary_frame h, historyHandover_active_work h⟩

/-- The input queue of a handover is the queue before it, item for item. -/
theorem historyHandover_queue {s e t : Term} {j r : List Term}
    (h : historyHandover s e j = .ok (t, r)) : t.get (a "input_queue") = s.get (a "input_queue") :=
  (historyHandover_keeps_work h).queue.1

end VerifiedKernel.Session.WorkConservation
