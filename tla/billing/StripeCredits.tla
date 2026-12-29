------------------------- MODULE StripeCredits -------------------------
(***************************************************************************)
(* Paid provider facts (Stripe, App Store, Google Play) create grantable   *)
(* cycles. Provider retries may replay transitions, but each cycle/payment *)
(* allocation issues at most once. Refunds and disputes affect only this   *)
(* payment and never negative credits. A store replacement ends the old    *)
(* period: its unissued cycles never issue. A paid Stripe monthly upgrade  *)
(* supersedes the old period: its credits are revoked and the new period   *)
(* issues in full.                                                         *)
(*                                                                         *)
(* Runtime anchors: BillingStripe.Events, BillingCommerce.Subscriptions,    *)
(* BillingCommerce.PaidCycles, BillingCommerce.TeamWorkspacePool,           *)
(* BillingCore.Credits.                                                     *)
(* Team Workspace pool mapping: each `team_workspace_pool_allocations` row  *)
(* is a monthly cycle/payment allocation (`planned` -> `active` when due,   *)
(* `suspended` during open disputes, terminal `revoked` on full refund/loss)*)
(* enforcing `IssuedOnlyWhenDue` (`issued \subseteq due`).                  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Cycles, Plans, UnsafeIssueBeforePayment, UnsafeIssueReplaced,
          UnsafeSupersedeKeepsOld

ASSUME Cycles # {} /\ Plans # {} /\ UnsafeIssueBeforePayment \in BOOLEAN
ASSUME UnsafeIssueReplaced \in BOOLEAN /\ UnsafeSupersedeKeepsOld \in BOOLEAN

VARIABLES paid, due, issued, remaining, refunded, subscriptionStatus, currentPlan, held, replaced,
          superseded, upgradeRemaining

upgradeVars == <<superseded, upgradeRemaining>>
vars == <<paid, due, issued, remaining, refunded, subscriptionStatus, currentPlan, held, replaced,
          upgradeVars>>

Init ==
  /\ held = FALSE
  /\ paid = FALSE
  /\ due = {}
  /\ issued = {}
  /\ remaining = 2
  /\ refunded = 0
  /\ subscriptionStatus = "unknown"
  /\ currentPlan = CHOOSE p \in Plans : TRUE
  /\ replaced = {}
  /\ superseded = FALSE
  /\ upgradeRemaining = 0

InvoicePaid ==
  /\ ~paid
  /\ paid' = TRUE
  /\ due' = {CHOOSE c \in Cycles : TRUE}
  /\ subscriptionStatus' = "active"
  /\ UNCHANGED <<upgradeVars, replaced, held, issued, remaining, refunded, currentPlan>>

CycleBecomesDue(c) ==
  /\ paid
  /\ c \notin due
  /\ due' = due \cup {c}
  /\ UNCHANGED <<upgradeVars, replaced, held, paid, issued, remaining, refunded, subscriptionStatus, currentPlan>>

Issue(c) ==
  /\ c \notin issued
  /\ UnsafeIssueReplaced \/ c \notin replaced
  /\ IF UnsafeIssueBeforePayment THEN c \in Cycles ELSE c \in due /\ paid /\ ~held /\ refunded < 2
  /\ issued' = issued \cup {c}
  /\ UNCHANGED <<upgradeVars, replaced, held, paid, due, remaining, refunded, subscriptionStatus, currentPlan>>

ReplayIssue(c) ==
  /\ c \in issued
  /\ UNCHANGED vars

Cancel ==
  /\ subscriptionStatus # "canceled"
  /\ subscriptionStatus' = "canceled"
  /\ UNCHANGED <<upgradeVars, replaced, held, paid, due, issued, remaining, refunded, currentPlan>>

ChangePlan(plan) ==
  /\ subscriptionStatus = "active"
  /\ plan \in Plans
  /\ plan # currentPlan
  /\ currentPlan' = plan
  /\ UNCHANGED <<upgradeVars, replaced, held, paid, due, issued, remaining, refunded, subscriptionStatus>>

\* PaidCycles.replace!: a store upgrade or immediate change starts a new
\* period. The old payment's unissued cycles become `replaced`; issued
\* grants keep their credits. The new period is a new payment allocation.
Replace(plan) ==
  /\ paid /\ subscriptionStatus = "active"
  /\ plan \in Plans /\ plan # currentPlan
  /\ replaced' = replaced \cup (Cycles \ issued)
  /\ currentPlan' = plan
  /\ UNCHANGED <<upgradeVars, held, paid, due, issued, remaining, refunded, subscriptionStatus>>

\* PaidCycles.supersede!: a paid monthly upgrade restarts the billing cycle.
\* One transaction revokes the old payment's credits, retires its unissued
\* cycles, and issues the new payment's full allocation. A replay finds its
\* invoice already recorded, so the action occurs once.
Supersede(plan) ==
  /\ paid /\ subscriptionStatus = "active" /\ ~superseded
  /\ plan \in Plans /\ plan # currentPlan
  /\ superseded' = TRUE
  /\ upgradeRemaining' = 2
  /\ remaining' = IF UnsafeSupersedeKeepsOld THEN remaining ELSE 0
  /\ replaced' = replaced \cup (Cycles \ issued)
  /\ currentPlan' = plan
  /\ UNCHANGED <<held, paid, due, issued, refunded, subscriptionStatus>>

PartialRefund ==
  /\ paid
  /\ refunded = 0
  /\ refunded' = 1
  /\ remaining' = remaining
  /\ UNCHANGED <<upgradeVars, replaced, held, paid, due, issued, subscriptionStatus, currentPlan>>

FullRefund ==
  /\ paid
  /\ refunded < 2
  /\ refunded' = 2
  /\ remaining' = 0
  /\ UNCHANGED <<upgradeVars, replaced, held, paid, due, issued, subscriptionStatus, currentPlan>>

DisputeHold ==
  /\ paid
  /\ ~held
  /\ held' = TRUE
  /\ UNCHANGED <<upgradeVars, replaced, paid, due, issued, remaining, refunded, subscriptionStatus, currentPlan>>

DisputeWin ==
  /\ held
  /\ held' = FALSE
  /\ UNCHANGED <<upgradeVars, replaced, paid, due, issued, remaining, refunded, subscriptionStatus, currentPlan>>

Consume ==
  /\ paid /\ ~held /\ remaining > 0
  /\ remaining' = remaining - 1
  /\ UNCHANGED <<upgradeVars, replaced, paid, due, issued, refunded, subscriptionStatus, currentPlan, held>>

\* Refunds and disputes of the old payment do not affect the upgrade's credits.
ConsumeUpgrade ==
  /\ upgradeRemaining > 0
  /\ upgradeRemaining' = upgradeRemaining - 1
  /\ UNCHANGED <<superseded, replaced, held, paid, due, issued, remaining, refunded,
                 subscriptionStatus, currentPlan>>

Next ==
  \/ InvoicePaid
  \/ \E c \in Cycles : CycleBecomesDue(c)
  \/ \E c \in Cycles : Issue(c)
  \/ \E c \in Cycles : ReplayIssue(c)
  \/ Cancel
  \/ \E plan \in Plans : ChangePlan(plan)
  \/ \E plan \in Plans : Replace(plan)
  \/ \E plan \in Plans : Supersede(plan)
  \/ PartialRefund
  \/ FullRefund
  \/ DisputeHold
  \/ DisputeWin
  \/ Consume
  \/ ConsumeUpgrade

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ held \in BOOLEAN
  /\ paid \in BOOLEAN
  /\ due \subseteq Cycles
  /\ issued \subseteq Cycles
  /\ remaining \in 0..2
  /\ refunded \in 0..2
  /\ subscriptionStatus \in {"unknown", "active", "canceled"}
  /\ currentPlan \in Plans
  /\ replaced \subseteq Cycles
  /\ superseded \in BOOLEAN
  /\ upgradeRemaining \in 0..2

NoGrantBeforePayment == issued # {} => paid
IssuedOnlyWhenDue == issued \subseteq due
RefundNeverIncreasesCredits == remaining <= 2 /\ (refunded = 2 => remaining = 0)
ReplacedNeverIssues == replaced \cap issued = {}
\* Holds after every later step, including ReplayIssue and DisputeWin.
SupersededNeverSpendable == superseded => remaining = 0 /\ Cycles \ issued \subseteq replaced
NoUpgradeCreditsBeforeSupersede == upgradeRemaining > 0 => superseded

Safety ==
  /\ TypeOK /\ NoGrantBeforePayment /\ IssuedOnlyWhenDue /\ RefundNeverIncreasesCredits
  /\ ReplacedNeverIssues /\ SupersededNeverSpendable /\ NoUpgradeCreditsBeforeSupersede

=============================================================================
