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

/-! ### Monotonic `clear_floor` and `clear_seq` -/

/-- Integer value of a clear watermark (`0` when unset or non-integer). -/
def clearWatermark (v : Term) : Int :=
  if v.isInteger then integerValue v else 0

private theorem clearWatermark_default (v : Term) :
    clearWatermark (v.default (i 0)) = clearWatermark v := by
  cases v with
  | integer n => rfl
  | atom name =>
    by_cases hn : name = "nil"
    · subst hn; rfl
    · by_cases hf : name = "false"
      · subst hf; rfl
      · simp [Term.default, Term.truthy, hn, hf, clearWatermark, Term.isInteger]
  | _ => simp [Term.default, Term.truthy, clearWatermark, Term.isInteger]

theorem nextClearWatermark_monotone (current candidate : Term) (isClear : Bool) :
    clearWatermark (nextClearWatermark current candidate isClear) ≥ clearWatermark current := by
  rw [← clearWatermark_default current]
  unfold nextClearWatermark
  by_cases h : (isClear && candidate.isInteger) = true
  · rw [if_pos h]
    unfold clearWatermark
    simp only [Term.isInteger, integerValue, ↓reduceIte]
    exact Int.le_max_left _ _
  · rw [if_neg h]
    exact Int.le_refl _

theorem nextClearWatermark_non_clear (current candidate : Term) :
    nextClearWatermark current candidate false = current.default (i 0) := by
  simp [nextClearWatermark]

theorem nextClearWatermark_clear_ge (current candidate : Term) (hint : candidate.isInteger = true) :
    clearWatermark (nextClearWatermark current candidate true) ≥ integerValue candidate := by
  unfold nextClearWatermark
  simp only [hint, Bool.and_true, ↓reduceIte]
  unfold clearWatermark
  simp only [Term.isInteger, integerValue, ↓reduceIte]
  exact Int.le_max_right _ _

private theorem field_ok_get {s v : Term} {k : String} {j r : List Term}
    (h : field s k j = .ok (v, r)) : v = s.get (a k) := by
  unfold field fetch at h
  cases s with
  | map entries =>
    simp only [Term.isMap, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h
    split at h
    · exact pure_ok h
    · simp [Session.fail_ok_iff] at h
  | _ => simp [Term.isMap, Session.fail_ok_iff] at h

private theorem pruneResultRefs_clear_kept {s t : Term} {j r : List Term}
    (h : pruneResultRefs s j = .ok (t, r)) :
    t.get (a "clear_floor") = s.get (a "clear_floor") ∧ t.get (a "clear_seq") = s.get (a "clear_seq") := by
  unfold pruneResultRefs at h
  repeat' first
    | exact ⟨write_field_frame h (by keys_absent), write_field_frame h (by keys_absent)⟩
    | (have same := pure_ok h; subst t; exact ⟨rfl, rfl⟩)
    | split at h
    | (obtain ⟨_, _, _, h⟩ := bind_ok h)

private theorem pruneCompactResults_clear_kept {s t : Term} {j r : List Term}
    (h : pruneCompactResults s j = .ok (t, r)) :
    t.get (a "clear_floor") = s.get (a "clear_floor") ∧ t.get (a "clear_seq") = s.get (a "clear_seq") := by
  unfold pruneCompactResults at h
  repeat' first
    | exact ⟨write_field_frame h (by keys_absent), write_field_frame h (by keys_absent)⟩
    | (have same := pure_ok h; subst t; exact ⟨rfl, rfl⟩)
    | split at h
    | (obtain ⟨_, _, _, h⟩ := bind_ok h)

private theorem recomputeContext_clear_kept {s t : Term} {j r : List Term}
    (h : recomputeContext s j = .ok (t, r)) :
    t.get (a "clear_floor") = s.get (a "clear_floor") ∧ t.get (a "clear_seq") = s.get (a "clear_seq") := by
  unfold recomputeContext at h
  repeat' first
    | exact ⟨write_field_frame h (by keys_absent), write_field_frame h (by keys_absent)⟩
    | (have same := pure_ok h; subst t; exact ⟨rfl, rfl⟩)
    | split at h
    | (obtain ⟨_, _, _, h⟩ := bind_ok h)

private theorem historyHandover_clear_values {s e t : Term} {j r : List Term}
    (h : historyHandover s e j = .ok (t, r)) :
    (t = s) ∨
    ∃ through nextSeq expectedSeq preamble jSeq rSeq jPre rPre,
      through.isInteger = true ∧ nextSeq.isInteger = true ∧
      integerValue through > integerValue ((s.get (a "compacted_through")).default (i 0)) ∧
      compactedSequence s through nil jSeq = .ok (expectedSeq, rSeq) ∧
      integerValue nextSeq = integerValue expectedSeq ∧
      Data.event e "handover" jPre = .ok (preamble, rPre) ∧
      t.get (a "compacted_through") = through ∧
      t.get (a "compacted_seq") = nextSeq ∧
      t.get (a "clear_floor") = nextClearWatermark ((s.get (a "clear_floor")).default (i 0)) through (isClearPreamble preamble) ∧
      t.get (a "clear_seq") = nextClearWatermark ((s.get (a "clear_seq")).default (i 0)) nextSeq (isClearPreamble preamble) := by
  unfold historyHandover at h
  obtain ⟨gen, j₁, _, h⟩ := bind_ok h
  by_cases hgen : (!gen.isInteger) = true
  · rw [if_pos hgen] at h; exact Or.inl (pure_ok h)
  · rw [if_neg hgen] at h
    obtain ⟨_, j₂, _, h⟩ := bind_ok h
    obtain ⟨stale, j₃, _, h⟩ := bind_ok h
    by_cases hstale : stale = true
    · rw [if_pos hstale] at h; exact Or.inl (pure_ok h)
    · rw [if_neg hstale] at h
      obtain ⟨stThrough, j₄, hstThrough, h⟩ := bind_ok h
      have hstThroughEq := field_ok_get hstThrough
      subst hstThroughEq
      obtain ⟨rawThrough, j₅, _, h⟩ := bind_ok h
      obtain ⟨rawSeq, j₆, _, h⟩ := bind_ok h
      by_cases hboth : (!rawThrough.isInteger || !rawSeq.isInteger) = true
      · rw [if_pos hboth] at h; exact Or.inl (pure_ok h)
      · rw [if_neg hboth] at h
        have hti : rawThrough.isInteger = true := by
          cases h1 : rawThrough.isInteger <;> simp [h1] at hboth; rfl
        have hsi : rawSeq.isInteger = true := by
          cases h2 : rawSeq.isInteger <;> simp [hti, h2] at hboth; rfl
        by_cases hgt : (!((s.get (a "compacted_through")).default (i 0)).isInteger ||
            !decide (integerValue rawThrough > integerValue ((s.get (a "compacted_through")).default (i 0)))) = true
        · rw [if_pos hgt] at h; exact Or.inl (pure_ok h)
        · rw [if_neg hgt] at h
          have hgtVal : integerValue rawThrough > integerValue ((s.get (a "compacted_through")).default (i 0)) :=
            Classical.byContradiction fun hle => by
              have hdec : decide (integerValue rawThrough > integerValue ((s.get (a "compacted_through")).default (i 0))) = false :=
                decide_eq_false hle
              simp [hdec] at hgt
          obtain ⟨_, j₇, _, h⟩ := bind_ok h
          obtain ⟨foundThrough, j₈, _, h⟩ := bind_ok h
          by_cases hfound : (foundThrough == nil) = true
          · rw [if_pos hfound] at h; exact Or.inl (pure_ok h)
          · rw [if_neg hfound] at h
            obtain ⟨stSeq, j₉, _, h⟩ := bind_ok h
            obtain ⟨expectedSeq, j₁₀, hexp, h⟩ := bind_ok h
            by_cases hexpBad : (!expectedSeq.isInteger ||
                (integerValue rawSeq != integerValue expectedSeq)) = true
            · rw [if_pos hexpBad] at h; exact Or.inl (pure_ok h)
            · rw [if_neg hexpBad] at h
              have hseqEq : integerValue rawSeq = integerValue expectedSeq :=
                Classical.byContradiction fun hne => by
                  have hbne : (integerValue rawSeq != integerValue expectedSeq) = true := bne_iff_ne.mpr hne
                  simp [hbne] at hexpBad
              by_cases hseqReg : ((stSeq.default (i 0)).isInteger &&
                  decide (integerValue rawSeq < integerValue (stSeq.default (i 0)))) = true
              · rw [if_pos hseqReg] at h; exact Or.inl (pure_ok h)
              · rw [if_neg hseqReg] at h
                obtain ⟨preamble, j₁₁, hpre, h⟩ := bind_ok h
                obtain ⟨cf, j₁₂, hcf, h⟩ := bind_ok h
                obtain ⟨cs, j₁₃, hcs, h⟩ := bind_ok h
                have hcfEq := field_ok_get hcf
                have hcsEq := field_ok_get hcs
                subst hcfEq; subst hcsEq
                obtain ⟨handed, j₁₄, hwrite, h⟩ := bind_ok h
                obtain ⟨pruned, j₁₅, hpr, h⟩ := bind_ok h
                obtain ⟨compacted, j₁₆, hpc, h⟩ := bind_ok h
                have hrc := recomputeContext_clear_kept h
                have hpc' := pruneCompactResults_clear_kept hpc
                have hpr' := pruneResultRefs_clear_kept hpr
                have hct : t.get (a "compacted_through") = rawThrough := by
                  have h1 : t.get (a "compacted_through") = compacted.get (a "compacted_through") := by
                    unfold recomputeContext at h
                    repeat' first
                      | exact write_field_frame h (by keys_absent)
                      | (have same := pure_ok h; subst t; rfl)
                      | split at h
                      | (obtain ⟨_, _, _, h⟩ := bind_ok h)
                  have h2 : compacted.get (a "compacted_through") = pruned.get (a "compacted_through") := by
                    unfold pruneCompactResults at hpc
                    repeat' first
                      | exact write_field_frame hpc (by keys_absent)
                      | (have same := pure_ok hpc; subst compacted; rfl)
                      | split at hpc
                      | (obtain ⟨_, _, _, hpc⟩ := bind_ok hpc)
                  have h3 : pruned.get (a "compacted_through") = handed.get (a "compacted_through") := by
                    unfold pruneResultRefs at hpr
                    repeat' first
                      | exact write_field_frame hpr (by keys_absent)
                      | (have same := pure_ok hpr; subst pruned; rfl)
                      | split at hpr
                      | (obtain ⟨_, _, _, hpr⟩ := bind_ok hpr)
                  rw [h1, h2, h3, write_get_key "compacted_through" (v := rawThrough) hwrite rfl]
                have hcsq : t.get (a "compacted_seq") = rawSeq := by
                  have h1 : t.get (a "compacted_seq") = compacted.get (a "compacted_seq") := by
                    unfold recomputeContext at h
                    repeat' first
                      | exact write_field_frame h (by keys_absent)
                      | (have same := pure_ok h; subst t; rfl)
                      | split at h
                      | (obtain ⟨_, _, _, h⟩ := bind_ok h)
                  have h2 : compacted.get (a "compacted_seq") = pruned.get (a "compacted_seq") := by
                    unfold pruneCompactResults at hpc
                    repeat' first
                      | exact write_field_frame hpc (by keys_absent)
                      | (have same := pure_ok hpc; subst compacted; rfl)
                      | split at hpc
                      | (obtain ⟨_, _, _, hpc⟩ := bind_ok hpc)
                  have h3 : pruned.get (a "compacted_seq") = handed.get (a "compacted_seq") := by
                    unfold pruneResultRefs at hpr
                    repeat' first
                      | exact write_field_frame hpr (by keys_absent)
                      | (have same := pure_ok hpr; subst pruned; rfl)
                      | split at hpr
                      | (obtain ⟨_, _, _, hpr⟩ := bind_ok hpr)
                  rw [h1, h2, h3, write_get_key "compacted_seq" (v := rawSeq) hwrite rfl]
                have hf := write_get_key "clear_floor"
                  (v := nextClearWatermark ((s.get (a "clear_floor")).default (i 0)) rawThrough (isClearPreamble preamble))
                  hwrite rfl
                have hs := write_get_key "clear_seq"
                  (v := nextClearWatermark ((s.get (a "clear_seq")).default (i 0)) rawSeq (isClearPreamble preamble))
                  hwrite rfl
                refine Or.inr ⟨rawThrough, rawSeq, expectedSeq, preamble, j₉, j₁₀, j₁₀, j₁₁,
                  hti, hsi, hgtVal, hexp, hseqEq, hpre, hct, hcsq, ?_, ?_⟩
                · rw [hrc.1, hpc'.1, hpr'.1, hf]
                · rw [hrc.2, hpc'.2, hpr'.2, hs]

/-- **Clear watermarks are monotonic across every handover.** Neither `clear_floor` nor
`clear_seq` ever decreases on any `historyHandover` event. -/
theorem historyHandover_clear_monotone {s e t : Term} {j r : List Term}
    (h : historyHandover s e j = .ok (t, r)) :
    clearWatermark (t.get (a "clear_floor")) ≥ clearWatermark (s.get (a "clear_floor")) ∧
    clearWatermark (t.get (a "clear_seq")) ≥ clearWatermark (s.get (a "clear_seq")) := by
  rcases historyHandover_clear_values h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, hf, hs⟩
  · exact ⟨Int.le_refl _, Int.le_refl _⟩
  · rw [hf, hs, ← clearWatermark_default (s.get (a "clear_floor")),
      ← clearWatermark_default (s.get (a "clear_seq"))]
    exact ⟨nextClearWatermark_monotone _ _ _, nextClearWatermark_monotone _ _ _⟩

/-- **Non-clear handovers preserve `clear_floor` and `clear_seq` strictly** (when already set). -/
theorem historyHandover_non_clear_unchanged {s e t : Term} {j r : List Term}
    (h : historyHandover s e j = .ok (t, r))
    (hcf : (s.get (a "clear_floor")).truthy = true) (hcs : (s.get (a "clear_seq")).truthy = true)
    (nonClear : ∀ preamble j' r', Data.event e "handover" j' = .ok (preamble, r') →
      isClearPreamble preamble = false) :
    t.get (a "clear_floor") = s.get (a "clear_floor") ∧
    t.get (a "clear_seq") = s.get (a "clear_seq") := by
  rcases historyHandover_clear_values h with rfl | ⟨_, _, _, preamble, _, _, j', r', _, _, _, _, _, hpre, _, _, hf, hs⟩
  · exact ⟨rfl, rfl⟩
  · have hnc := nonClear preamble j' r' hpre
    rw [hf, hs, hnc, nextClearWatermark_non_clear, nextClearWatermark_non_clear]
    simp [Term.default, hcf, hcs]

/-- **An applied `clear` handover advances `clear_floor` and `clear_seq` to at least the new
`compacted_through` and `compacted_seq`.** -/
theorem historyHandover_clear_advances {s e t : Term} {j r : List Term}
    (h : historyHandover s e j = .ok (t, r)) (applied : t ≠ s)
    (isClear : ∀ preamble j' r', Data.event e "handover" j' = .ok (preamble, r') →
      isClearPreamble preamble = true) :
    clearWatermark (t.get (a "clear_floor")) ≥ integerValue (t.get (a "compacted_through")) ∧
    clearWatermark (t.get (a "clear_seq")) ≥ integerValue (t.get (a "compacted_seq")) := by
  rcases historyHandover_clear_values h with rfl | ⟨_, _, _, preamble, _, _, j', r', hti, hsi, _, _, _, hpre, hct, hcsq, hf, hs⟩
  · exact absurd rfl applied
  · have hcl := isClear preamble j' r' hpre
    rw [hct, hcsq, hf, hs, hcl]
    exact ⟨nextClearWatermark_clear_ge _ _ hti, nextClearWatermark_clear_ge _ _ hsi⟩

/-- **Applied handovers carry valid, strictly advancing, and seq-consistent coordinates.** -/
theorem historyHandover_applied_coords {s e t : Term} {j r : List Term}
    (h : historyHandover s e j = .ok (t, r)) (applied : t ≠ s) :
    (t.get (a "compacted_through")).isInteger = true ∧
    (t.get (a "compacted_seq")).isInteger = true ∧
    integerValue (t.get (a "compacted_through")) > integerValue ((s.get (a "compacted_through")).default (i 0)) ∧
    ∃ expectedSeq j' r',
      compactedSequence s (t.get (a "compacted_through")) nil j' = .ok (expectedSeq, r') ∧
      integerValue (t.get (a "compacted_seq")) = integerValue expectedSeq := by
  rcases historyHandover_clear_values h with rfl | ⟨_, _, expectedSeq, _, jSeq, rSeq, _, _, hti, hsi, hgt, hexp, hseqEq, _, hct, hcsq, _, _⟩
  · exact absurd rfl applied
  · rw [hct, hcsq]
    exact ⟨hti, hsi, hgt, expectedSeq, jSeq, rSeq, hexp, hseqEq⟩

end VerifiedKernel.Session.WorkConservation
