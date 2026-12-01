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
   * The workspaces a send can go to, by name, and the one it goes to unless
   * the person chooses another (null: none can take it now). With two or more,
   * Quick Chat shows its target beside the words; a click or Tab chooses the
   * next, for its sends only (the app's own workspace stays). Its `preparing`
   * and `submit` events then carry the chosen `workspace`.
   */
  | {
      type: "workspaces";
      items: { id: string; label: string }[];
      target: string | null;
      /**
       * The team workspace the app worked in is gone: the target shows
       * `label`, and Return keeps the words, sends nothing and shows `message`
       * until the person chooses another.
       */
      lost?: { label: string; message: string };
    };
