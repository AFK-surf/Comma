import VerifiedKernelProofs.RequestPrefix.Context
import VerifiedKernelProofs.RequestPrefix.DispatchRun
import VerifiedKernelProofs.Provider.RequestPrefix

/-!
# Consecutive provider requests share a prefix

Two provider dispatches of one Session, for states `s` and then `s'`, start with the same durable
history `D`: the stored prompt and the Session context of `s`, with attachments inlined. The
first request sends `D ++ X`, the second `D ++ X'`. With the request prefix theorem
(`ProviderLoop.request_prefix_stable`), both provider bodies start with the projection of `D`.

The states must agree on the window fields and the stored prompt (`SameWindow`), the transcript
must only grow, and attachment inlining must read the earlier messages the same way (`AckFrame`). The host must answer each request the same way in both dispatches
(`HostAnswers`, `PrefetchSound`).
-/

namespace VerifiedKernel.RequestPrefix
open Data

set_option maxHeartbeats 4000000

/-- Attachment inlining reads the context of `s` the same way at the watermark of `s'`. -/
def AckFrame (host : Term → Term) (s s' : Term) : Prop :=
  ∀ C j k, Session.Request.context s j = .ok (list C, k) →
    ∀ m ∈ C, inlineOne host (watermark s') m = inlineOne host (watermark s) m

theorem inlineOne_summary (host : Term → Term) (w p : Term) :
    inlineOne host w (Session.Request.summary p) = Session.Request.summary p := rfl

theorem inlineOne_promptHead (host : Term → Term) (w w' p : Term) :
    (promptHead p).map (inlineOne host w') = (promptHead p).map (inlineOne host w) := by
  unfold promptHead; split <;> simp [inlineOne_summary]

/-- **Durable history.** Both dispatches send the durable history `D` first. -/
theorem dispatch_prefix {s s' delta delta' cfg tools mode
      body body' : Term} {name : ByteArray} {xs ys : List Term} {pre pre' : List (Term × Term)}
    {J J' K K' : List Term} {host : Term → Term}
    (hJ : HostAnswers host J) (hJ' : HostAnswers host J') (hpre : PrefetchSound host pre)
    (hpre' : PrefetchSound host pre')
    (window : SameWindow s s') (stored : s'.get (a "system_prompt") = s.get (a "system_prompt"))
    (msgs : s.get (a "messages") = list xs) (msgs' : s'.get (a "messages") = list (xs ++ ys))
    (ack : AckFrame host s s')
    (h : Session.Request.dispatch s (.tuple [delta, .binary name, cfg, tools, mode]) pre J =
      .ok (body, K))
    (h' : Session.Request.dispatch s' (.tuple [delta', .binary name, cfg, tools, mode]) pre' J' =
      .ok (body', K')) :
    ∃ D X Y X' tools', tools = list tools' ∧
      (∃ j k, Provider.Request.encodedBody (String.fromUTF8! name) cfg (D ++ X) tools'
        (String.fromUTF8! (Provider.bytes mode)) j = .ok (body, k)) ∧
      (∃ j k, Provider.Request.encodedBody (String.fromUTF8! name) cfg (D ++ (Y ++ X')) tools'
        (String.fromUTF8! (Provider.bytes mode)) j = .ok (body', k)) ∧
      ∃ C C', (∃ j k, Session.Request.context s j = .ok (list C, k)) ∧
        (∃ j k, Session.Request.context s' j = .ok (list (C ++ C'), k)) ∧
        D = (promptHead (Session.ReplyQuery.presentTerm (s.get (a "system_prompt"))) ++ C).map
          (inlineOne host (watermark s)) ∧
        Y = C'.map (inlineOne host (watermark s')) := by
  obtain ⟨prompt, C, X, tl, ⟨hd, _, _, hsnap⟩, ⟨_, _, hctx⟩, rfl, ⟨_, _, hb⟩⟩ :=
    dispatch_run hJ hpre h
  obtain ⟨prompt', C', X', tl', ⟨hd', _, _, hsnap'⟩, ⟨_, _, hctx'⟩, et, ⟨_, _, hb'⟩⟩ :=
    dispatch_run hJ' hpre' h'
  injection et with et; subst et
  have ep := promptSnapshot_nil hsnap
  have ep' := promptSnapshot_nil hsnap'
  rw [stored] at ep'
  simp only [Term.tuple.injEq, List.cons.injEq, and_true] at ep ep'
  obtain ⟨-, rfl⟩ := ep
  obtain ⟨-, rfl⟩ := ep'
  obtain ⟨Y, rfl⟩ := context_append window msgs msgs' hctx hctx'
  refine ⟨(promptHead (Session.ReplyQuery.presentTerm (s.get (a "system_prompt"))) ++ C).map (inlineOne host (watermark s)),
    X.map (inlineOne host (watermark s)),
    Y.map (inlineOne host (watermark s')), X'.map (inlineOne host (watermark s')), tl, rfl, ?_, ?_,
    C, Y, ⟨_, _, hctx⟩, ⟨_, _, hctx'⟩, rfl, rfl⟩
  · rw [← List.map_append, List.append_assoc]; exact ⟨_, _, hb⟩
  · have hC : C.map (inlineOne host (watermark s')) = C.map (inlineOne host (watermark s)) :=
      List.map_congr_left (ack C _ _ hctx)
    have e : (promptHead (Session.ReplyQuery.presentTerm (s.get (a "system_prompt"))) ++ (C ++ Y ++ X')).map
          (inlineOne host (watermark s')) =
        (promptHead (Session.ReplyQuery.presentTerm (s.get (a "system_prompt"))) ++ C).map (inlineOne host (watermark s)) ++
          (Y ++ X').map (inlineOne host (watermark s')) := by
      simp only [List.map_append, List.append_assoc, hC, inlineOne_promptHead host (watermark s') (watermark s)
        (Session.ReplyQuery.presentTerm (s.get (a "system_prompt")))]
    rw [e, List.map_append (f := inlineOne host (watermark s')) (l₁ := Y) (l₂ := X')] at hb'
    exact ⟨_, _, hb'⟩

/-- What `encodedBody` gives `Request.body`: Anthropic lists as they are, other lists scrubbed. -/
def wire (protocol : String) (xs : List Term) : List Term :=
  if protocol == "anthropic" then xs else xs.map Provider.scrub

theorem wire_append (protocol : String) (xs ys : List Term) :
    wire protocol (xs ++ ys) = wire protocol xs ++ wire protocol ys := by
  unfold wire; split <;> simp

theorem thinkingReplay_append (protocol : String) (cfg : Term) (xs ys : List Term) :
    Provider.Request.thinkingReplay protocol cfg (xs ++ ys) =
      Provider.Request.thinkingReplay protocol cfg xs ++ Provider.Request.thinkingReplay protocol cfg ys := by
  unfold Provider.Request.thinkingReplay; split <;> simp

theorem thinkingReplay_length (protocol : String) (cfg : Term) (xs : List Term) :
    (Provider.Request.thinkingReplay protocol cfg xs).length = xs.length := by
  unfold Provider.Request.thinkingReplay; split <;> simp

theorem withoutThinking_after_boundary {m : Term} {boundary id : Int}
    (hunack : (Provider.field m "acknowledged" == a "true") = false)
    (hid : Provider.field m "id" = .integer id)
    (hgt : boundary < id) :
    Provider.Request.withoutThinking m (.integer boundary) = m := by
  unfold Provider.Request.withoutThinking Provider.Request.dropThinkingAt
  have hle : ¬ (id ≤ boundary) := Int.not_le.mpr hgt
  simp [hunack, hid, Term.isInteger, Data.integerValue, hle]

theorem withoutThinking_at_or_before_boundary {m : Term} {boundary id : Int}
    (hid : Provider.field m "id" = .integer id)
    (hle : id ≤ boundary) :
    Provider.Request.withoutThinking m (.integer boundary) = Provider.Request.stripThinking m := by
  unfold Provider.Request.withoutThinking Provider.Request.dropThinkingAt
  by_cases h : Provider.field m "acknowledged" == a "true"
  · simp [h]
  · simp [h, hid, Term.isInteger, Data.integerValue, hle]

/-- No message of `ys` takes a message of `xs` as input that arrived during its model call
(`Provider.Messages.arrivedDuring`). `xs` was read before each reply of `ys` was requested. -/
def Undisturbed (xs ys : List Term) : Prop :=
  ∀ r ∈ ys, ∀ m ∈ xs, Provider.Messages.arrivedDuring r m = false

theorem mem_foldl_replyStep {m : Term} : ∀ {acc l : List Term},
    m ∈ l.foldl Provider.Messages.replyStep acc → m ∈ acc ∨ m ∈ l
  | _, [], h => Or.inl h
  | acc, x :: l, h => by
    rcases mem_foldl_replyStep (acc := Provider.Messages.replyStep acc x) (l := l) h with h | h
    · unfold Provider.Messages.replyStep at h
      split at h
      · simp only [List.mem_append, List.mem_cons, List.mem_filter] at h
        rcases h with ⟨h, _⟩ | rfl | ⟨h, _⟩
        · exact Or.inl h
        · exact Or.inr (by simp)
        · exact Or.inl h
      · rcases List.mem_cons.mp h with rfl | h
        · exact Or.inr (by simp)
        · exact Or.inl h
    · exact Or.inr (by simp [h])

theorem replyStep_append {new old : List Term} {m : Term}
    (h : ∀ z ∈ old, Provider.Messages.arrivedDuring m z = false) :
    Provider.Messages.replyStep (new ++ old) m = Provider.Messages.replyStep new m ++ old := by
  have hf : old.filter (Provider.Messages.arrivedDuring m) = [] :=
    List.filter_eq_nil_iff.mpr (fun z hz => by simp [h z hz])
  have hg : old.filter (fun x => !Provider.Messages.arrivedDuring m x) = old :=
    List.filter_eq_self.mpr (fun z hz => by simp [h z hz])
  have ha : old.any (Provider.Messages.arrivedDuring m) = false :=
    List.any_eq_false.mpr (fun z hz => by simp [h z hz])
  unfold Provider.Messages.replyStep
  rw [List.any_append, ha, Bool.or_false, List.filter_append, List.filter_append, hf, hg, List.append_nil]
  split <;> simp

theorem foldl_replyStep_append {old : List Term} : ∀ {new ys : List Term},
    (∀ r ∈ ys, ∀ z ∈ old, Provider.Messages.arrivedDuring r z = false) →
    ys.foldl Provider.Messages.replyStep (new ++ old) = ys.foldl Provider.Messages.replyStep new ++ old
  | _, [], _ => rfl
  | new, y :: ys, h => by
    simp only [List.foldl_cons]
    rw [replyStep_append (h y (by simp))]
    exact foldl_replyStep_append (fun r hr => h r (by simp [hr]))

/-- `replyOrder` moves a message only behind a later reply, so it orders an undisturbed
history and the messages after it apart. -/
theorem replyOrder_append {xs ys : List Term} (h : Undisturbed xs ys) :
    Provider.Messages.replyOrder (xs ++ ys) =
      Provider.Messages.replyOrder xs ++ Provider.Messages.replyOrder ys := by
  unfold Provider.Messages.replyOrder
  rw [List.foldl_append]
  have e := foldl_replyStep_append (old := xs.foldl Provider.Messages.replyStep []) (new := []) (ys := ys)
    (fun r hr z hz => (mem_foldl_replyStep hz).elim (fun h' => by simp at h') (h r hr z))
  rw [List.nil_append] at e
  rw [e, List.reverse_append]

/-- The messages `encodedBody` gives `Request.body`: each reply before the input that arrived
during its call, settled turns shown with their call, the thinking that `cfg` replays, each
call id bounded, then `wire`. -/
def wireMessages (protocol : String) (cfg : Term) (xs : List Term) : List Term :=
  wire protocol ((Provider.Request.thinkingReplay protocol cfg
    (Provider.Messages.settledTurns (protocol == "responses") (Provider.Messages.replyOrder xs))).map
      Provider.Messages.boundedCallIds)

theorem wireMessages_append (protocol : String) (cfg : Term) {xs ys : List Term} (h : Undisturbed xs ys) :
    wireMessages protocol cfg (xs ++ ys) = wireMessages protocol cfg xs ++ wireMessages protocol cfg ys := by
  unfold wireMessages Provider.Messages.settledTurns
  rw [replyOrder_append h, List.flatMap_append, thinkingReplay_append, List.map_append, wire_append]

theorem encodedBody_run {protocol mode : String} {cfg body : Term} {msgs tools : List Term} {j k : List Term}
    (h : Provider.Request.encodedBody protocol cfg msgs tools mode j = .ok (body, k)) :
    ∃ b, (∃ j k, Provider.Request.body protocol cfg (wireMessages protocol cfg msgs) (wire protocol tools) mode j =
      .ok (b, k)) ∧ ∃ j k, Provider.encode (Provider.scrub b) j = .ok (body, k) := by
  unfold Provider.Request.encodedBody at h
  obtain ⟨b, j₁, hb, h⟩ := Session.bind_ok_iff.mp h
  exact ⟨b, ⟨_, _, by unfold wireMessages wire; exact hb⟩, _, _, h⟩

/-- **Consecutive requests share a prefix.** Two dispatches of one Session send bodies `b₁` and
`b₂` (then scrubbed and JSON-encoded). If the durable history `D` is closed, both bodies have the
head of the projection `b₀` of `D` alone, and the messages of `b₀` are a prefix of the messages of
each. The messages after `D` (the context that `s'` adds and request-time input) need only
leave `D` in place: no reply among them has input in `D` that arrived during its call
(`Undisturbed`). -/
theorem consecutive_requests_share_prefix {s s' delta delta' cfg tools mode body body' : Term} {name : ByteArray} {xs : List Term} {pre pre' : List (Term × Term)}
    {J J' K K' : List Term} {host : Term → Term}
    (protocol : String.fromUTF8! name ∈ ["chat", "anthropic", "responses"])
    (hJ : HostAnswers host J) (hJ' : HostAnswers host J') (hpre : PrefetchSound host pre)
    (hpre' : PrefetchSound host pre')
    (window : SameWindow s s') (stored : s'.get (a "system_prompt") = s.get (a "system_prompt"))
    (msgs : s.get (a "messages") = list xs) (grown : Session.TranscriptExtends s s')
    (ack : AckFrame host s s')
    (h : Session.Request.dispatch s (.tuple [delta, .binary name, cfg, tools, mode]) pre J =
      .ok (body, K))
    (h' : Session.Request.dispatch s' (.tuple [delta', .binary name, cfg, tools, mode]) pre' J' =
      .ok (body', K')) :
    let pr := String.fromUTF8! name
    let md := String.fromUTF8! (Provider.bytes mode)
    ∃ D Y X X' tools' b₁ b₂, tools = list tools' ∧
      (∃ j k, Provider.Request.body pr cfg (wireMessages pr cfg (D ++ X)) (wire pr tools') md j = .ok (b₁, k)) ∧
      (∃ j k, Provider.encode (Provider.scrub b₁) j = .ok (body, k)) ∧
      (∃ j k, Provider.Request.body pr cfg (wireMessages pr cfg (D ++ (Y ++ X'))) (wire pr tools') md j = .ok (b₂, k)) ∧
      (∃ j k, Provider.encode (Provider.scrub b₂) j = .ok (body', k)) ∧
      (∃ C C', (∃ j k, Session.Request.context s j = .ok (list C, k)) ∧
        (∃ j k, Session.Request.context s' j = .ok (list (C ++ C'), k)) ∧
        D = (promptHead (Session.ReplyQuery.presentTerm (s.get (a "system_prompt"))) ++ C).map
          (inlineOne host (watermark s)) ∧
        Y = C'.map (inlineOne host (watermark s'))) ∧
      ∀ b₀ j k, Provider.Request.body pr cfg (wireMessages pr cfg D) (wire pr tools') md j = .ok (b₀, k) →
        ProviderLoop.ClosedHistory (wireMessages pr cfg D) → Undisturbed D X → Undisturbed D (Y ++ X') →
        ProviderLoop.headOf pr b₁ = ProviderLoop.headOf pr b₀ ∧ ProviderLoop.headOf pr b₂ = ProviderLoop.headOf pr b₀ ∧
          ProviderLoop.messagesOf pr b₀ <+: ProviderLoop.messagesOf pr b₁ ∧
          ProviderLoop.messagesOf pr b₀ <+: ProviderLoop.messagesOf pr b₂ := by
  intro pr md
  obtain ⟨ys, msgs'⟩ := grown xs msgs
  obtain ⟨D, X, Y, X', tl, rfl, ⟨_, _, hb⟩, ⟨_, _, hb'⟩, durable⟩ :=
    dispatch_prefix hJ hJ' hpre hpre' window stored msgs msgs' ack h h'
  obtain ⟨b₁, ⟨_, _, hb₁⟩, e₁⟩ := encodedBody_run hb
  obtain ⟨b₂, ⟨_, _, hb₂⟩, e₂⟩ := encodedBody_run hb'
  refine ⟨D, Y, X, X', tl, b₁, b₂, rfl, ⟨_, _, hb₁⟩, e₁, ⟨_, _, hb₂⟩, e₂, durable, ?_⟩
  intro b₀ j k h₀ closed u₁ u₂
  rw [wireMessages_append _ _ u₁] at hb₁
  rw [wireMessages_append _ _ u₂] at hb₂
  exact ProviderLoop.request_prefix_stable protocol closed h₀ hb₁ hb₂

end VerifiedKernel.RequestPrefix

namespace VerifiedKernel.RequestPrefix

/-- With the same acknowledgment watermark, inlining reads every message the same way. -/
theorem AckFrame.of_watermark {host : Term → Term} {s s' : Term} (h : watermark s' = watermark s) :
    AckFrame host s s' := fun _ _ _ _ m _ => by rw [h]

end VerifiedKernel.RequestPrefix
