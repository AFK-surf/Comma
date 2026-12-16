/-! # Handover policy

When a Session starts a new context generation. The decision is a pure function of the
Session's own facts (`PolicyState`) and of the facts the host passes for this request
(`CacheFacts`). The host owns every volatile fact: the clock, the provider's cache time to live,
the price of a reread, the Group and Session settings, and the soft context cap. Lean fixes none
of these values; it fixes only how they combine.

The triggers, in priority order:

1. `manual` / `clear`: a person asked for a handover.
2. `overflow`: the provider rejected the request as too large, once per transcript watermark.
3. `window`: the newest request of this generation used more than 90% of the window.
4. `context_cap`: it used more than the optional soft cap.
5. `switch`: this request goes to another profile, model, or protocol than the newest request of
   this generation, and that request was large. A prompt cache belongs to one account and model.
6. `cold_cache`: the provider cache of the newest request has expired, and rereading the context
   is worth a new generation.

Triggers 3–6 are automatic. Each reads the newest model call of the current generation only
(`inGeneration`). A new generation has no call yet, so a handover can never trigger another
handover before the agent has made a model call (generation fencing). -/

namespace VerifiedKernel.Session.HandoverPolicy

/-- Why a generation starts. -/
inductive Reason where
  | manual | clear | overflow | window | contextCap | switch | coldCache | external
  deriving DecidableEq, Repr, Inhabited

/-- The wire name of a reason. -/
def Reason.name : Reason → String
  | .manual => "manual"
  | .clear => "manual_clear"
  | .overflow => "context_overflow"
  | .window => "context_limit"
  | .contextCap => "context_cap"
  | .switch => "model_or_profile_switch"
  | .coldCache => "cold_cache"
  | .external => "external_runtime"

/-- An automatic reason: one that the Session's own model calls cause. -/
def Reason.automatic : Reason → Bool
  | .window | .contextCap | .switch | .coldCache => true
  | _ => false

/-- The newest model call of a Session, from its newest assistant record. -/
structure Call where
  generation : Nat
  atMs : Nat
  tokens : Nat
  profile : Option String := none
  model : Option String := none
  protocol : Option String := none
  deriving Repr, Inhabited

/-- What the Session itself records. -/
structure PolicyState where
  generation : Nat
  last : Option Call := none
  overflow : Bool := false
  deriving Repr, Inhabited

/-- What a person asked for. -/
inductive Manual where
  | afresh | clear
  deriving DecidableEq, Repr, Inhabited

/-- The facts the host passes. Costs are micro-USD estimates at list price. -/
structure CacheFacts where
  nowMs : Nat
  /-- The provider cache time to live of the newest call; `none`: unknown, never cold. -/
  ttlMs : Option Nat := none
  /-- The newest confirmed keepalive of the current generation. -/
  touchMs : Option Nat := none
  /-- The estimated cost of rereading the context uncached. -/
  cost : Option Nat := none
  /-- The cold threshold; `none` is the default. -/
  threshold : Option Nat := none
  /-- The Session's explicit choice: it wins over the Group's default. -/
  override : Option Bool := none
  /-- The Group's default. -/
  enabled : Bool := true
  window : Nat := 128000
  cap : Option Nat := none
  profile : Option String := none
  model : Option String := none
  protocol : Option String := none
  manual : Option Manual := none
  /-- Optional evictable (variable history) token count for marginal `cold_cache` sizing. -/
  evictableTokens : Option Nat := none
  /-- Optional minimum evictable tokens for marginal `cold_cache` (defaults to `coldFrom`). -/
  marginalMinTokens : Option Nat := none
  /-- Estimated cold-write cost (micro-USD) of keeping the full context in this generation. -/
  keepCostMicros : Option Nat := none
  /-- Estimated cold-write cost (micro-USD) of rebuilding the new generation after handover. -/
  handoverCostMicros : Option Nat := none
  deriving Repr, Inhabited

/-- From this many prompt tokens a cold or switched context is worth a new generation. -/
def coldFrom : Nat := 50000

/-- The default cold threshold: one US dollar. -/
def defaultThreshold : Nat := 1000000

/-- The threshold in force. -/
def threshold (f : CacheFacts) : Nat := f.threshold.getD defaultThreshold

/-- The estimated reread cost reaches the threshold. An unpriced reread never does. -/
def pricedAbove (f : CacheFacts) : Bool :=
  match f.cost with
  | some cost => decide (threshold f ≤ cost)
  | none => false

/-- The newest call, if it belongs to the current generation. -/
def inGeneration (s : PolicyState) : Option Call :=
  match s.last with
  | some c => if c.generation = s.generation then some c else none
  | none => none

/-- The cache of call `c` has expired at `now`: its last write or confirmed touch is older than
the time to live. An unknown time to live never expires. -/
def expired (f : CacheFacts) (c : Call) : Bool :=
  match f.ttlMs with
  | none => false
  | some ttl => decide (max c.atMs (f.touchMs.getD 0) + ttl < f.nowMs)

/-- Marginal `cold_cache` decision when marginal mode is active (`evictableTokens` is `some`).
Requires both `evictable ≥ minTok` and `keepCost - handoverCost ≥ threshold f`. When
`evictableTokens` is `some` but either cost is missing (unpriced model), returns `some false`
so marginal mode does not fall back to legacy total-token sizing. Returns `none` when
`evictableTokens` is `none` (legacy mode). -/
def marginalWorth (f : CacheFacts) : Option Bool :=
  match f.evictableTokens with
  | none => none
  | some evictable =>
    match f.keepCostMicros, f.handoverCostMicros with
    | some keepCost, some handoverCost =>
      let minTok := f.marginalMinTokens.getD coldFrom
      some (decide (minTok ≤ evictable) && decide (threshold f ≤ keepCost - handoverCost))
    | _, _ => some false

/-- The context is worth rereading in a new generation: the Session's choice; else the Group's
default, with a zero threshold for every expired cache, marginal savings when marginal mode is
active, or (legacy mode) a large context or a reread that costs at least the threshold. -/
def coldWorth (f : CacheFacts) (tokens : Nat) : Bool :=
  match f.override with
  | some choice => choice
  | none =>
    if !f.enabled then false
    else if threshold f == 0 then true
    else
      match marginalWorth f with
      | some w => w
      | none => decide (coldFrom ≤ tokens) || pricedAbove f

/-- `cold_cache` for call `c`. -/
def cold (f : CacheFacts) (c : Call) : Bool := expired f c && coldWorth f c.tokens

/-- A recorded value differs from the current one. A call that did not record it, or a request
whose host does not name it, never counts as switched. -/
def differs (recorded current : Option String) : Bool :=
  match recorded, current with
  | some value, some now => now != value
  | _, _ => false

/-- `model_or_profile_switch` for call `c`. -/
def switched (f : CacheFacts) (c : Call) : Bool :=
  decide (coldFrom ≤ c.tokens) &&
    (differs c.profile f.profile || differs c.model f.model || differs c.protocol f.protocol)

/-- `context_limit`: more than 90% of the window. -/
def overWindow (f : CacheFacts) (c : Call) : Bool := decide (f.window * 9 < c.tokens * 10)

/-- `context_cap`: more than the soft cap. -/
def overCap (f : CacheFacts) (c : Call) : Bool :=
  match f.cap with
  | some cap => decide (cap < c.tokens)
  | none => false

/-- The automatic reason for call `c`, if any. -/
def automatic (f : CacheFacts) (c : Call) : Option Reason :=
  if overWindow f c then some .window
  else if overCap f c then some .contextCap
  else if switched f c then some .switch
  else if cold f c then some .coldCache
  else none

/-- **The decision.** `none`: the Session keeps its generation. -/
def trigger (s : PolicyState) (f : CacheFacts) : Option Reason :=
  match f.manual with
  | some .afresh => some .manual
  | some .clear => some .clear
  | none =>
    if s.overflow then some .overflow
    else match inGeneration s with
      | some c => automatic f c
      | none => none

end VerifiedKernel.Session.HandoverPolicy
