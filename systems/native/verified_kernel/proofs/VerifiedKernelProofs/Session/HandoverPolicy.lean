import VerifiedKernel.Session.HandoverPolicy

/-!
# Handover policy: fencing, override precedence, and monotonicity

The theorems are about `HandoverPolicy.trigger`, the pure decision that `HandoverHost` asks
before every activation and after a context overflow. The host decodes the Session state and its
own facts into `PolicyState` and `CacheFacts`; the decoding is outside these theorems. The
volatile values (clock, time to live, prices, thresholds, caps) are inputs, never constants of
the proofs.

* **Generation fencing** (`trigger_fenced`, `no_handover_loop`): without a model call in the
  current generation, no automatic reason fires. A handover starts a generation without a call,
  so it cannot trigger another handover by itself.
* **Override precedence** (`cold_override`, `cold_override_ignores_group`): a Session's explicit
  choice decides `cold_cache` alone; the Group default, the threshold, and the price do not.
* **Zero threshold** (`cold_zero_threshold`): with the Group default on and threshold zero,
  every expired cache is cold, priced or not.
* **Cost monotonicity** (`cold_cost_monotone`, `trigger_cost_monotone`): a higher reread cost
  never turns a handover off.
-/

namespace VerifiedKernel.Session.HandoverPolicy

/-! ### Generation fencing -/

/-- A reason that fires without a call in the current generation is not automatic. -/
theorem trigger_fenced {s : PolicyState} {f : CacheFacts} {r : Reason}
    (fresh : inGeneration s = none) (h : trigger s f = some r) : r.automatic = false := by
  unfold trigger at h
  cases hm : f.manual with
  | some m => cases m <;> simp_all <;> subst h <;> rfl
  | none =>
    simp only [hm] at h
    by_cases ho : s.overflow = true
    · simp only [ho, ↓reduceIte, Option.some.injEq] at h; subst h; rfl
    · simp [ho, fresh] at h

/-- `inGeneration` is `none` when the newest call belongs to an earlier generation. -/
theorem inGeneration_older {s : PolicyState} {c : Call} (last : s.last = some c)
    (older : c.generation ≠ s.generation) : inGeneration s = none := by
  simp [inGeneration, last, older]

/-- **No handover loop.** Right after a handover, the newest call is of the earlier generation.
Without a person asking and without a pending overflow recovery, nothing triggers. -/
theorem no_handover_loop {s : PolicyState} {f : CacheFacts} {c : Call} (last : s.last = some c)
    (older : c.generation < s.generation) (asked : f.manual = none) (quiet : s.overflow = false) :
    trigger s f = none := by
  have fresh := inGeneration_older last (Nat.ne_of_lt older)
  simp [trigger, asked, quiet, fresh]

/-- A Session that never made a model call has no automatic handover. -/
theorem no_call_no_automatic {s : PolicyState} {f : CacheFacts} {r : Reason}
    (none_yet : s.last = none) (h : trigger s f = some r) : r.automatic = false :=
  trigger_fenced (by simp [inGeneration, none_yet]) h

/-! ### Override precedence and thresholds -/

/-- The Session's explicit choice decides `cold_cache` for an expired cache. -/
theorem cold_override {f : CacheFacts} {c : Call} {choice : Bool} (chosen : f.override = some choice) :
    cold f c = (expired f c && choice) := by
  simp [cold, coldWorth, chosen]

/-- The Group default, threshold, and price do not matter once the Session chose. -/
theorem cold_override_ignores_group {f g : CacheFacts} {c : Call} {choice : Bool}
    (chosen : f.override = some choice) (same : g.override = f.override)
    (clock : g.nowMs = f.nowMs) (ttl : g.ttlMs = f.ttlMs) (touch : g.touchMs = f.touchMs) :
    cold g c = cold f c := by
  have e : expired g c = expired f c := by simp [expired, clock, ttl, touch]
  rw [cold_override chosen, cold_override (same.trans chosen), e]

/-- An explicit `false` never hands over for a cold cache. -/
theorem cold_override_off {f : CacheFacts} {c : Call} (off : f.override = some false) :
    cold f c = false := by
  simp [cold_override off]

/-- An explicit `true` hands over for every expired cache, whatever its size or price. -/
theorem cold_override_on {f : CacheFacts} {c : Call} (on : f.override = some true)
    (old : expired f c = true) : cold f c = true := by
  simp [cold_override on, old]

/-- **Zero threshold.** With the Group default on and no Session choice, a zero threshold makes
every expired cache cold, with or without a price. -/
theorem cold_zero_threshold {f : CacheFacts} {c : Call} (unset : f.override = none)
    (on : f.enabled = true) (zero : threshold f = 0) (old : expired f c = true) : cold f c = true := by
  simp [cold, coldWorth, unset, on, zero, old]

/-- The default threshold is one dollar and the size floor 50,000 tokens. -/
theorem defaults : defaultThreshold = 1000000 ∧ coldFrom = 50000 := ⟨rfl, rfl⟩

/-! ### Cost monotonicity -/

/-- `f` with another reread cost. -/
def CacheFacts.withCost (f : CacheFacts) (cost : Option Nat) : CacheFacts := { f with cost }

theorem pricedAbove_withCost (f : CacheFacts) (c : Nat) :
    pricedAbove (f.withCost (some c)) = decide (threshold f ≤ c) := rfl

theorem coldWorth_withCost (f : CacheFacts) (tokens c : Nat) :
    coldWorth (f.withCost (some c)) tokens =
      match f.override with
      | some choice => choice
      | none =>
        if !f.enabled then false
        else if threshold f == 0 then true
        else
          match marginalWorth f with
          | some w => w
          | none => decide (coldFrom ≤ tokens) || decide (threshold f ≤ c) := rfl

theorem coldWorth_cost_monotone {f : CacheFacts} {tokens c₁ c₂ : Nat} (le : c₁ ≤ c₂)
    (h : coldWorth (f.withCost (some c₁)) tokens = true) : coldWorth (f.withCost (some c₂)) tokens = true := by
  rw [coldWorth_withCost] at h ⊢
  cases ho : f.override with
  | some v => rw [ho] at h; exact h
  | none =>
    rw [ho] at h
    by_cases he : f.enabled = true
    · simp only [he, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h ⊢
      by_cases hz : (threshold f == 0) = true
      · simp only [hz, ↓reduceIte]
      · simp only [hz, Bool.false_eq_true, ↓reduceIte] at h ⊢
        cases hm : marginalWorth f with
        | some w => rw [hm] at h; exact h
        | none =>
          rw [hm] at h
          simp only [Bool.or_eq_true, decide_eq_true_eq] at h ⊢
          rcases h with big | priced
          · exact Or.inl big
          · exact Or.inr (Nat.le_trans priced le)
    · simp [he] at h

theorem expired_withCost (f : CacheFacts) (c : Call) (cost : Option Nat) :
    expired (f.withCost cost) c = expired f c := rfl

/-- A higher reread cost keeps a cold cache cold. -/
theorem cold_cost_monotone {f : CacheFacts} {c : Call} {c₁ c₂ : Nat} (le : c₁ ≤ c₂)
    (h : cold (f.withCost (some c₁)) c = true) : cold (f.withCost (some c₂)) c = true := by
  unfold cold at h ⊢
  rw [expired_withCost] at h ⊢
  simp only [Bool.and_eq_true] at h ⊢
  exact ⟨h.1, coldWorth_cost_monotone le h.2⟩

/-- The non-cold automatic reasons do not read the cost. -/
theorem overWindow_cost (f : CacheFacts) (c : Call) (cost : Option Nat) :
    overWindow (f.withCost cost) c = overWindow f c := rfl

theorem overCap_cost (f : CacheFacts) (c : Call) (cost : Option Nat) :
    overCap (f.withCost cost) c = overCap f c := rfl

theorem switched_cost (f : CacheFacts) (c : Call) (cost : Option Nat) :
    switched (f.withCost cost) c = switched f c := rfl

theorem automatic_cost_monotone {f : CacheFacts} {c : Call} {r : Reason} {c₁ c₂ : Nat}
    (le : c₁ ≤ c₂) (h : automatic (f.withCost (some c₁)) c = some r) :
    automatic (f.withCost (some c₂)) c = some r := by
  unfold automatic at h ⊢
  rw [overWindow_cost, overCap_cost, switched_cost] at h ⊢
  by_cases a1 : overWindow f c = true
  · simp only [a1, ↓reduceIte] at h ⊢; exact h
  simp only [a1, Bool.false_eq_true, ↓reduceIte] at h ⊢
  by_cases a2 : overCap f c = true
  · simp only [a2, ↓reduceIte] at h ⊢; exact h
  simp only [a2, Bool.false_eq_true, ↓reduceIte] at h ⊢
  by_cases a3 : switched f c = true
  · simp only [a3, ↓reduceIte] at h ⊢; exact h
  simp only [a3, Bool.false_eq_true, ↓reduceIte] at h ⊢
  by_cases a4 : cold (f.withCost (some c₁)) c = true
  · simp only [a4, ↓reduceIte] at h
    simp only [cold_cost_monotone le a4, ↓reduceIte]
    exact h
  · simp [a4] at h

theorem manual_withCost (f : CacheFacts) (cost : Option Nat) : (f.withCost cost).manual = f.manual := rfl

/-- **Cost monotonicity.** A decision to hand over stays the same decision at a higher reread
cost. -/
theorem trigger_cost_monotone {s : PolicyState} {f : CacheFacts} {r : Reason} {c₁ c₂ : Nat}
    (le : c₁ ≤ c₂) (h : trigger s (f.withCost (some c₁)) = some r) :
    trigger s (f.withCost (some c₂)) = some r := by
  unfold trigger at h ⊢
  rw [manual_withCost] at h ⊢
  cases hm : f.manual with
  | some m => rw [hm] at h; cases m <;> exact h
  | none =>
    rw [hm] at h
    simp only at h ⊢
    by_cases ho : s.overflow = true
    · simp only [ho, ↓reduceIte] at h ⊢; exact h
    · simp only [ho, Bool.false_eq_true, ↓reduceIte] at h ⊢
      cases hg : inGeneration s with
      | none => rw [hg] at h; exact h
      | some c =>
        rw [hg] at h
        exact automatic_cost_monotone le h

/-! ### Priority -/

/-- A person's request wins over every other reason. -/
theorem manual_first {s : PolicyState} {f : CacheFacts} (asked : f.manual = some .afresh) :
    trigger s f = some .manual := by simp [trigger, asked]

theorem clear_first {s : PolicyState} {f : CacheFacts} (asked : f.manual = some .clear) :
    trigger s f = some .clear := by simp [trigger, asked]

/-- A pending overflow recovery wins over every automatic reason. -/
theorem overflow_first {s : PolicyState} {f : CacheFacts} (asked : f.manual = none)
    (pending : s.overflow = true) : trigger s f = some .overflow := by simp [trigger, asked, pending]

/-! ### Marginal cost sizing -/

theorem coldWorth_marginal_none {f : CacheFacts} {tokens : Nat}
    (h : f.evictableTokens = none) :
    coldWorth f tokens =
      match f.override with
      | some choice => choice
      | none => f.enabled && (threshold f == 0 || decide (coldFrom ≤ tokens) || pricedAbove f) := by
  unfold coldWorth
  cases f.override with
  | some choice => rfl
  | none =>
    have hm : marginalWorth f = none := by simp [marginalWorth, h]
    rw [hm]
    cases f.enabled <;> cases (threshold f == 0) <;> simp

/-- Under marginal mode with positive threshold and no session override, `cold_cache` requires
both sufficient evictable tokens and net cost savings reaching the threshold. -/
theorem cold_marginal_requires_both {f : CacheFacts} {c : Call}
    {evictable keepCost handoverCost : Nat}
    (no_ov : f.override = none) (pos : threshold f > 0)
    (he : f.evictableTokens = some evictable)
    (hk : f.keepCostMicros = some keepCost)
    (hh : f.handoverCostMicros = some handoverCost)
    (h : cold f c = true) :
    f.marginalMinTokens.getD coldFrom ≤ evictable ∧ threshold f ≤ keepCost - handoverCost := by
  have hnz : (threshold f == 0) = false := by
    simp [Nat.ne_of_gt pos]
  unfold cold coldWorth at h
  simp only [no_ov, Bool.and_eq_true] at h
  have hw := h.2
  by_cases hen : f.enabled = true
  · simp only [hen, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hnz, marginalWorth, he, hk, hh,
      Bool.and_eq_true, decide_eq_true_eq] at hw
    exact hw
  · simp [hen] at hw

/-- Larger `evictableTokens` never turns marginal `cold_cache` off. -/
theorem cold_marginal_evictable_monotone {f : CacheFacts} {c : Call} {e₁ e₂ : Nat} (le : e₁ ≤ e₂)
    (h : cold { f with evictableTokens := some e₁ } c = true) :
    cold { f with evictableTokens := some e₂ } c = true := by
  unfold cold coldWorth at h ⊢
  simp only [Bool.and_eq_true] at h ⊢
  refine ⟨h.1, ?_⟩
  have hw := h.2
  cases ho : f.override with
  | some v => simpa [ho] using hw
  | none =>
    simp only [ho, threshold] at hw ⊢
    by_cases hen : f.enabled = true
    · simp only [hen, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hw ⊢
      by_cases hz : (f.threshold.getD defaultThreshold == 0) = true
      · simp only [hz, ↓reduceIte]
      · simp only [hz, Bool.false_eq_true, ↓reduceIte, marginalWorth, threshold] at hw ⊢
        cases hk : f.keepCostMicros <;> cases hh : f.handoverCostMicros <;> simp only [hk, hh] at hw ⊢
        · exact hw
        · exact hw
        · exact hw
        · simp only [Bool.and_eq_true, decide_eq_true_eq] at hw ⊢
          exact ⟨Nat.le_trans hw.1 le, hw.2⟩
    · simp [hen] at hw

/-- Larger `keepCostMicros` never turns marginal `cold_cache` off. -/
theorem cold_marginal_keepCost_monotone {f : CacheFacts} {c : Call} {k₁ k₂ : Nat} (le : k₁ ≤ k₂)
    (h : cold { f with keepCostMicros := some k₁ } c = true) :
    cold { f with keepCostMicros := some k₂ } c = true := by
  unfold cold coldWorth at h ⊢
  simp only [Bool.and_eq_true] at h ⊢
  refine ⟨h.1, ?_⟩
  have hw := h.2
  cases ho : f.override with
  | some v => simpa [ho] using hw
  | none =>
    simp only [ho, threshold] at hw ⊢
    by_cases hen : f.enabled = true
    · simp only [hen, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hw ⊢
      by_cases hz : (f.threshold.getD defaultThreshold == 0) = true
      · simp only [hz, ↓reduceIte]
      · simp only [hz, Bool.false_eq_true, ↓reduceIte, marginalWorth, threshold] at hw ⊢
        cases he : f.evictableTokens <;> cases hh : f.handoverCostMicros <;> simp only [he, hh] at hw ⊢
        · exact hw
        · exact hw
        · exact hw
        · simp only [Bool.and_eq_true] at hw ⊢
          exact ⟨hw.1, decide_eq_true (Nat.le_trans (of_decide_eq_true hw.2) (Nat.sub_le_sub_right le _))⟩
    · simp [hen] at hw

/-- Larger `handoverCostMicros` never makes marginal `cold_cache` more aggressive. -/
theorem cold_marginal_handoverCost_antitone {f : CacheFacts} {c : Call} {h₁ h₂ : Nat} (le : h₁ ≤ h₂)
    (h : cold { f with handoverCostMicros := some h₂ } c = true) :
    cold { f with handoverCostMicros := some h₁ } c = true := by
  unfold cold coldWorth at h ⊢
  simp only [Bool.and_eq_true] at h ⊢
  refine ⟨h.1, ?_⟩
  have hw := h.2
  cases ho : f.override with
  | some v => simpa [ho] using hw
  | none =>
    simp only [ho, threshold] at hw ⊢
    by_cases hen : f.enabled = true
    · simp only [hen, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hw ⊢
      by_cases hz : (f.threshold.getD defaultThreshold == 0) = true
      · simp only [hz, ↓reduceIte]
      · simp only [hz, Bool.false_eq_true, ↓reduceIte, marginalWorth, threshold] at hw ⊢
        cases he : f.evictableTokens <;> cases hk : f.keepCostMicros <;> simp only [he, hk] at hw ⊢
        · exact hw
        · exact hw
        · exact hw
        · simp only [Bool.and_eq_true] at hw ⊢
          exact ⟨hw.1, decide_eq_true (Nat.le_trans (of_decide_eq_true hw.2) (Nat.sub_le_sub_left le _))⟩
    · simp [hen] at hw

end VerifiedKernel.Session.HandoverPolicy
