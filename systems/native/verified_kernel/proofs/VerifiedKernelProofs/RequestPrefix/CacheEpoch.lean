import VerifiedKernelProofs.RequestPrefix.Events

/-!
# Cache epochs

A provider keeps one prompt cache per account, model, and wire protocol, keyed by the exact
request prefix. A Session's **cache epoch** names everything that selects that prefix: the
context generation and its watermark, the frozen handover preamble, the stored prompt, and the
request configuration (profile, model, protocol, tools).

The runtime starts a new epoch only by a `handover` event (or a legacy compaction), a new stored
prompt, an acknowledgment that changes attachment inlining, or an archive advance
(`prefixEventTypes`). `HandoverPolicy.trigger` decides when the runtime writes a `handover`
event; when it answers `none`, the runtime writes none. That runtime boundary is tested in
Elixir, not here.

* `runs_keep_epoch`: a run of events outside `prefixEventTypes` keeps the Session part of the
  epoch.
* `same_epoch_share_prefix`: two dispatches in one epoch send the same durable history first,
  so their provider bodies share the prefix that `ProviderLoop.request_prefix_stable` describes.
  This closes `dispatch_prefix` (`EndToEnd`) for every request pair of one generation.
-/

namespace VerifiedKernel.RequestPrefix
open Data
open Session.PrefixEvents (PrefixRuns PrefixKept)

/-- The Session part of a cache epoch. -/
structure SessionEpoch where
  generation : Term
  through : Term
  handover : Term
  prompt : Term


/-- The request part: what the host sends with every request of the epoch. -/
structure RequestEpoch where
  profile : Term
  protocol : ByteArray
  cfg : Term
  tools : Term
  mode : Term

/-- A cache epoch. -/
structure CacheEpoch where
  session : SessionEpoch
  request : RequestEpoch

def SessionEpoch.of (s : Term) : SessionEpoch :=
  ⟨s.get (a "summary_sequence"), s.get (a "compacted_through"), s.get (a "handover"),
    s.get (a "system_prompt")⟩

/-- Fields that `PrefixKept` keeps keep the Session part of the epoch. -/
theorem epoch_of_kept {s s' : Term} (h : PrefixKept s s') : SessionEpoch.of s' = SessionEpoch.of s := by
  simp only [SessionEpoch.of, h.generation, h.through, h.handover, h.prompt]

/-- **Epoch stability.** A run of events outside `prefixEventTypes` keeps the Session part of
the cache epoch, and with it the window fields and stored prompt that `dispatch_prefix` needs. -/
theorem runs_keep_epoch {s s' : Term} (runs : PrefixRuns s s') :
    SessionEpoch.of s' = SessionEpoch.of s ∧ SameWindow s s' ∧
      s'.get (a "system_prompt") = s.get (a "system_prompt") :=
  ⟨epoch_of_kept runs.kept, runs.kept.window, runs.kept.prompt⟩

/-- **Requests of one epoch share a prefix.** `s'` follows `s` by events outside
`prefixEventTypes`, and both dispatches use the request part of one epoch. Then both start with
the durable history of `s`, and their provider bodies start with its projection. -/
theorem same_epoch_share_prefix {s s' delta delta' body body' : Term} {e : RequestEpoch}
    {xs : List Term} {pre pre' : List (Term × Term)} {J J' K K' : List Term} {host : Term → Term}
    (protocol : String.fromUTF8! e.protocol ∈ ["chat", "anthropic", "responses"])
    (hJ : HostAnswers host J) (hJ' : HostAnswers host J') (hpre : PrefetchSound host pre)
    (hpre' : PrefetchSound host pre')
    (runs : PrefixRuns s s') (msgs : s.get (a "messages") = list xs)
    (h : Session.Request.dispatch s (.tuple [delta, .binary e.protocol, e.cfg, e.tools, e.mode]) pre J =
      .ok (body, K))
    (h' : Session.Request.dispatch s' (.tuple [delta', .binary e.protocol, e.cfg, e.tools, e.mode]) pre' J' =
      .ok (body', K')) :
    SessionEpoch.of s' = SessionEpoch.of s ∧
    let pr := String.fromUTF8! e.protocol
    let md := String.fromUTF8! (Provider.bytes e.mode)
    ∃ D Y X X' tools' b₁ b₂, e.tools = list tools' ∧
      (∃ j k, Provider.Request.body pr e.cfg (wireMessages pr e.cfg (D ++ X)) (wire pr tools') md j = .ok (b₁, k)) ∧
      (∃ j k, Provider.encode (Provider.scrub b₁) j = .ok (body, k)) ∧
      (∃ j k, Provider.Request.body pr e.cfg (wireMessages pr e.cfg (D ++ (Y ++ X'))) (wire pr tools') md j = .ok (b₂, k)) ∧
      (∃ j k, Provider.encode (Provider.scrub b₂) j = .ok (body', k)) ∧
      (∃ C C', (∃ j k, Session.Request.context s j = .ok (list C, k)) ∧
        (∃ j k, Session.Request.context s' j = .ok (list (C ++ C'), k)) ∧
        D = (promptHead (Session.ReplyQuery.presentTerm (s.get (a "system_prompt"))) ++ C).map
          (inlineOne host (watermark s)) ∧
        Y = C'.map (inlineOne host (watermark s'))) ∧
      ∀ b₀ j k, Provider.Request.body pr e.cfg (wireMessages pr e.cfg D) (wire pr tools') md j = .ok (b₀, k) →
        ProviderLoop.ClosedHistory (wireMessages pr e.cfg D) → Undisturbed D X → Undisturbed D (Y ++ X') →
        ProviderLoop.headOf pr b₁ = ProviderLoop.headOf pr b₀ ∧ ProviderLoop.headOf pr b₂ = ProviderLoop.headOf pr b₀ ∧
          ProviderLoop.messagesOf pr b₀ <+: ProviderLoop.messagesOf pr b₁ ∧
          ProviderLoop.messagesOf pr b₀ <+: ProviderLoop.messagesOf pr b₂ :=
  ⟨epoch_of_kept runs.kept, runs_share_prefix protocol hJ hJ' hpre hpre' runs msgs h h'⟩

end VerifiedKernel.RequestPrefix
