import VerifiedKernelProofs.Provider.AnthropicCache

/-!
# Anthropic cache breakpoints are stable

An Anthropic request marks its cache breakpoints with `cache_control`. A breakpoint caches the
prefix up to it, so a change of the marker or of its place in the head breaks every cache read
of the next request. These theorems fix the contract that `Request.cache` keeps:

* `cacheMarker_cases`: a request carries the one-hour marker (`{"type": "ephemeral",
  "ttl": "1h"}`, for a Claude model) or the five-minute one. The marker reads only the model, so
  every request of one cache epoch uses the same marker (`cacheMarker_model`).
* `cache_head_breakpoint`: the system text (or, without one, the tools) carries the first
  breakpoint, and the marked head does not depend on the messages. Two requests with one system
  text and tool list mark their head identically, whatever messages follow.
* `cache_breakpoints_durable`: a message breakpoint lands only below the durable bound (before
  the trailing request-time messages), and the marked messages erase to the original ones.

The provider side (markers do not take part in prefix matching; a string content equals one text
block) is an assumption outside Lean, as in `Provider.RequestPrefix`.
-/

namespace VerifiedKernel.ProviderLoop
open Data Provider Messages

/-- The one-hour marker. -/
def hourMarker : Term := obj [("type", b "ephemeral"), ("ttl", b "1h")]

/-- The marker of a request is the one-hour or the five-minute marker. -/
theorem cacheMarker_cases (cfg : Term) :
    Request.cacheMarker cfg = hourMarker ∨ Request.cacheMarker cfg = Request.ephemeral := by
  unfold Request.cacheMarker hourMarker
  split
  · exact Or.inl rfl
  · exact Or.inr rfl

/-- The marker reads only the model. -/
theorem cacheMarker_model {cfg cfg' : Term} (same : cfg'.get (a "model") = cfg.get (a "model")) :
    Request.cacheMarker cfg' = Request.cacheMarker cfg := by
  unfold Request.cacheMarker
  rw [same]

/-- **Head breakpoint stability.** With caching on, the marked system text and tools of a
request do not depend on its messages or on how many of them trail. -/
theorem cache_head_breakpoint (system tools enabled marker : Term) (on : (enabled == a "false") = false)
    (msgs₁ msgs₂ : List Term) (trailing₁ trailing₂ : Term) :
    ∃ system' tools' out₁ out₂,
      Request.cache system tools (list msgs₁) enabled trailing₁ marker = .tuple [system', tools', list out₁] ∧
      Request.cache system tools (list msgs₂) enabled trailing₂ marker = .tuple [system', tools', list out₂] := by
  obtain ⟨system', tools', h⟩ := cache_marked system tools enabled marker on
  obtain ⟨out₁, h₁, -⟩ := h msgs₁ trailing₁
  obtain ⟨out₂, h₂, -⟩ := h msgs₂ trailing₂
  exact ⟨system', tools', out₁, out₂, h₁, h₂⟩

/-- A system text carries the head breakpoint, with the request's marker. -/
theorem cache_system_breakpoint (system tools enabled marker trailing : Term) (msgs : List Term)
    (on : (enabled == a "false") = false) (present : nonempty system = true) :
    ∃ out, Request.cache system tools (list msgs) enabled trailing marker =
      .tuple [list [Request.mark marker (obj [("type", b "text"), ("text", system)])], tools, list out] := by
  have hp : Request.systemBlocks system = [] := by
    cases system <;> simp [nonempty, Term.isBinary, Request.systemBlocks] at present ⊢
  simp only [Request.cache, on, hp, present, Bool.false_eq_true, ↓reduceIte, items_list]
  exact ⟨_, rfl⟩

/-- **Message breakpoints are durable.** A message that `cache` changes lies below the durable
bound, and every message erases to the original. -/
theorem cache_breakpoints_durable (system tools enabled marker : Term) (msgs : List Term) (n : Int) :
    ∃ system' tools' out,
      Request.cache system tools (list msgs) enabled (.integer n) marker = .tuple [system', tools', list out] ∧
      out.map eraseMessage = msgs.map eraseMessage ∧ out.length = msgs.length ∧
      ∀ i : Nat, out[i]? ≠ msgs[i]? → (i : Int) < (msgs.length : Int) - max n 0 := by
  obtain ⟨system', tools', out, h, erase, len, -, idx⟩ := cache_erase system tools msgs enabled (.integer n) marker
  exact ⟨system', tools', out, h, erase, len, fun i ne => idx i n rfl ne⟩

end VerifiedKernel.ProviderLoop
