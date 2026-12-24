import type { QuickChatTapModifier } from "@comma/native-bridge";

// What Quick Chat's helper and Main say on its stdin and stdout, one JSON object per line: the macOS QuickChatHost's
// HostWire.swift and the Windows QuickChatHost's main.rs (native/windows/QuickChatHost) speak it.

/** The interface text in Comma's language (Main's `configure`). */
export interface QuickChatStrings {
  listening: string;
  close: string;
  send: string;
  preparing: string;
  microphoneDenied: string;
  speechUnavailable: string;
  sendFailed: string;
  resume: string;
  /** Quick CUA's words (macOS). */
  cua?: QuickCuaStrings;
}

/** Quick CUA's interface text: its label over the words, what it shows while it listens and works, and stop. */
export interface QuickCuaStrings {
  label: string;
  listening: string;
  working: string;
  stop: string;
  stopped: string;
  /** Skydive's confirmation card: its title, and its two buttons. */
  controls?: Record<
    "resume" | "paused" | "mute" | "unmute" | "clear" | "type" | "send" | "copied",
    string
  >;
  confirmTitle?: string;
  confirmContinue?: string;
  confirmCancel?: string;
}

/** Main → helper. */
export type HostCommand =
  | {
      type: "configure";
      strings: QuickChatStrings;
      /** Windows: Comma's AppUserModelID, which the helper notifies a failed send as. */
      appUserModelId?: string;
      /**
       * The modifier whose double tap opens Quick Chat and whose tap listens
       * again; null when a global shortcut, held by Main, opens it instead.
       */
      tap: QuickChatTapModifier | null;
    }
  | { type: "result"; requestId: string; ok: boolean; message?: string }
  | { type: "transcript"; clipId: string; text?: string | null }
  /** A ticket for live dictation (`dictationTicket`), or none (no `url`) when there is no live dictation. */
  | { type: "dictationTicket"; requestId: string; url?: string; ticket?: string }
  | { type: "listen" }
  /**
   * Quick CUA (macOS): listen for work on this Mac, its requests naming `epoch`; with `liveAudio`, as audio. With
   * `skydive`, SkydiveHost hears the person itself: the helper takes no microphone, and `cuaStatus.level` moves the
   * stop button's ring.
   */
  | {
      type: "listenCua";
      epoch: number;
      liveAudio?: boolean | undefined;
      skydive?: boolean | undefined;
    }
  /** Live Control's words for utterance `commandId`; final ones run there as its request. */
  | {
      type: "cuaTranscript";
      epoch: number;
      commandId: string;
      text: string;
      final: boolean;
    }
  /** Live Control took no request from utterance `commandId`: `asr_failed`, `empty_transcript`, `superseded`… */
  | { type: "cuaTranscriptError"; epoch: number; commandId: string; code: string }
  /** Quick CUA was turned off: its overlay goes. */
  | { type: "cuaClose" }
  /**
   * Quick CUA's run for its listening `epoch`: the Router's steps, oldest first, the requests still running, and the
   * title of the Task the newest of them runs as, once the Router named one (never the person's own words).
   */
  | {
      type: "cuaStatus";
      actions?: QuickCuaAction[];
      steps: QuickCuaStep[];
      speech?: string;
      statusLabel?: string;
      running: number;
      epoch: number;
      taskTitle?: string;
      /** Skydive: the microphone's level, 0 to 1. */
      draft?: string;
      draftNonce?: number;
      drafts?: string[];
      draftSession?: number;
      controls?: { paused: boolean; micOn: boolean; annotationsCount: number };
      level?: number;
      /** Skydive: an action waiting for the person's Continue or Cancel; null once there is none. */
      confirm?: QuickCuaConfirm | null;
    };

/** Main → helper: all but Quick Chat's own. The helper's `{ type: "cuaWarm", epoch, draft? }` hint takes no result. */
export type QuickCuaCommand = Exclude<
  HostCommand,
  { type: "configure" | "transcript" | "dictationTicket" | "listen" }
>;

/** An action Skydive waits on: what it would do, and how long it waits before it lets it go (`remainingMs`). */
export interface QuickCuaConfirm {
  id: string;
  action: string;
  remainingMs: number;
  totalMs: number;
}

export interface QuickCuaAction {
  id: "open_debug_settings" | "switch_live_control";
  label: string;
  primary?: boolean;
}

/** Helper → Main, Quick CUA's own events that Main reads by shape (`cuaConfirmReply`: the person's answer to a card). */
export type QuickCuaHostEvent =
  | { type: "cuaAction"; action: QuickCuaAction["id"]; epoch: number }
  | {
      type: "cuaConfirmReply";
      commandId: string;
      continue: boolean;
    };

/**
 * One step of a Quick CUA run, as its bubble shows it: the Router working on it, an earlier step, the result, a
 * failure, or the run stopped; with the Task it belongs to, when known.
 */
export interface QuickCuaStep {
  copyText?: string;
  text: string;
  state: "working" | "past" | "done" | "failed" | "stopped";
  taskId?: string;
}
