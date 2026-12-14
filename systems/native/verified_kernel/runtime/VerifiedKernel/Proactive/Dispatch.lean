import VerifiedKernel.Term
import VerifiedKernel.Proactive.Kernel

namespace VerifiedKernel.Proactive

private def boolean : Term → Except String Bool
  | .atom "true" => .ok true
  | .atom "false" => .ok false
  | _ => .error "expected_boolean"

private def integer : Term → Except String Int
  | .integer n => .ok n
  | _ => .error "expected_integer"

private def optInt : Term → Except String (Option Int)
  | .atom "nil" => .ok none
  | .integer n => .ok (some n)
  | _ => .error "expected_optional_integer"

private def encodeOptInt : Option Int → Term
  | none => .atom "nil"
  | some n => .integer n

private def decodeCardKind : String → CardKind
  | "options" => .options
  | "text" => .text
  | "login" => .login
  | "secret" => .secret
  | "vault" => .secret
  | "signin" => .signin
  | "device" => .device
  | "adb" => .device
  | "rig" => .rig
  | _ => .none

private def decodePhase : Term → Except String StopPhase
  | .atom "working" => .ok .working
  | .atom "done" => .ok .done
  | .atom "failed" => .ok .failed
  | .atom "need" => .ok (.need .none)
  | .tuple [.atom "need", .atom card] => .ok (.need (decodeCardKind card))
  | .tuple [.atom "need", .binary bytes] =>
    match String.fromUTF8? bytes with
    | some card => .ok (.need (decodeCardKind card))
    | none => .ok (.need .none)
  | _ => .error "invalid_stop_phase"

private def decodeTrack : Term → Except String MatterTrack
  | .atom "unseen" => .ok .unseen
  | .tuple [.atom "open", .integer tag, .integer atMs] =>
    .ok (.open { tag := tag, atMs := atMs })
  | .tuple [.atom "handled", .integer tag, .integer atMs] =>
    .ok (.handled { tag := tag, atMs := atMs })
  | .tuple [.atom "left", .integer tag, .integer atMs] =>
    .ok (.left { tag := tag, atMs := atMs })
  | _ => .error "invalid_matter_track"

private def encodeTrack : MatterTrack → Term
  | .unseen => .atom "unseen"
  | .open obs => .tuple [.atom "open", .integer obs.tag, .integer obs.atMs]
  | .handled obs => .tuple [.atom "handled", .integer obs.tag, .integer obs.atMs]
  | .left obs => .tuple [.atom "left", .integer obs.tag, .integer obs.atMs]

private def decodePool : Term → Except String PoolKind
  | .atom "ordinary" => .ok .ordinary
  | .atom "reserve" => .ok .reserve
  | .atom "code" => .ok .code
  | _ => .error "invalid_pool_kind"

private def encodePool : PoolKind → Term
  | .ordinary => .atom "ordinary"
  | .reserve => .atom "reserve"
  | .code => .atom "code"

private def encodeTransition : StopTransition → Term
  | .noop => .atom "noop"
  | .present obs pool high =>
    .tuple [
      .atom "present",
      .tuple [.integer obs.tag, .integer obs.atMs],
      encodePool pool,
      .atom (if high then "high" else "normal")
    ]
  | .close obs =>
    .tuple [.atom "close", .tuple [.integer obs.tag, .integer obs.atMs]]

private def decodeAnchorsLoop : List Term → List ByteArray → Except String (List ByteArray)
  | [], acc => .ok acc
  | .binary bytes :: rest, acc => decodeAnchorsLoop rest (bytes :: acc)
  | _ :: _, _ => .error "expected_binary_anchor"

private def decodeAnchors : Term → Except String (List ByteArray)
  | .list items => decodeAnchorsLoop items []
  | _ => .error "expected_anchor_list"

def invoke : Term → Term → Except String Term
  | .atom "step_stop", .tuple [track, phase, atMs, sinceMs] => do
    let (next, transition) :=
      stepStop (← decodeTrack track) (← decodePhase phase) (← integer atMs) (← integer sinceMs)
    return .tuple [encodeTrack next, encodeTransition transition]
  | .atom "router_replied", track => do
    let (next, changed) := routerReplied (← decodeTrack track)
    return .tuple [encodeTrack next, .atom (if changed then "true" else "false")]
  | .atom "effective_busy_until", .tuple [pool, meetingBusy] => do
    let out := effectiveBusyUntil (← decodePool pool) (← optInt meetingBusy)
    return encodeOptInt out
  | .atom "schedule_deferral",
    .tuple [opensAt, nowMs, leadMs, busyUntil, dueMs, reserveWindowAt, isAct] => do
    let (nextAt, dueWake) :=
      scheduleDeferral
        (← integer opensAt)
        (← integer nowMs)
        (← integer leadMs)
        (← optInt busyUntil)
        (← optInt dueMs)
        (← optInt reserveWindowAt)
        (← boolean isAct)
    return .tuple [.integer nextAt, encodeOptInt dueWake]
  | .atom "absorb_by_worker",
    .tuple [directHuman, codeHint, incomplete, itemAnchors, workerAnchors] => do
    let absorbed :=
      absorbByWorker
        (← boolean directHuman)
        (← boolean codeHint)
        (← boolean incomplete)
        (← decodeAnchors itemAnchors)
        (← decodeAnchors workerAnchors)
    return .atom (if absorbed then "true" else "false")
  | .atom "gate_jev", .tuple [isQuiet, probBp, thresholdBp] => do
    let quiet := gateJev (← boolean isQuiet) (← integer probBp) (← integer thresholdBp)
    return .atom (if quiet then "quiet" else "escalate_to_llm")
  | _, _ => .error "invalid_proactive_request"

end VerifiedKernel.Proactive
