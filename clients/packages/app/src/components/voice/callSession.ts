// The window's side of a desktop call, shared by the parts that play and show it (DesktopCallAudio, mounted once per
// main window) and the rail's call item: the call's audio while it runs, the item's requests to bring the surface
// forward, and the microphone and speaker the person chose, kept for later calls in this browser's storage until they
// are gone.
import { useSyncExternalStore } from "react";
import type { CallAudio, CallAudioDevices } from "./callAudio";

const DEVICES_KEY = "comma.voiceCall.devices";

type Listener = () => void;

function readDevices(): Required<CallAudioDevices> {
  try {
    const raw = JSON.parse(globalThis.localStorage?.getItem(DEVICES_KEY) ?? "null") as {
      microphone?: unknown;
      speaker?: unknown;
    } | null;
    return {
      microphone: typeof raw?.microphone === "string" ? raw.microphone : null,
      speaker: typeof raw?.speaker === "string" ? raw.speaker : null,
    };
  } catch {
    return { microphone: null, speaker: null };
  }
}

class CallSession {
  #audio: CallAudio | null = null;
  #reveals = 0;
  #devices: Required<CallAudioDevices> | null = null;
  readonly #listeners = new Set<Listener>();

  readonly subscribe = (listener: Listener) => {
    this.#listeners.add(listener);
    return () => {
      this.#listeners.delete(listener);
    };
  };

  readonly audio = () => this.#audio;

  readonly devices = () => (this.#devices ??= readDevices());

  /** How many times the surface was asked to come forward: each request moves it on by one. */
  readonly reveals = () => this.#reveals;

  /** The rail's call item, pressed during a call: the surface comes forward. */
  reveal(): void {
    this.#reveals += 1;
    this.#changed();
  }

  /** A chosen device that is gone (unplugged): calls use the system's again. */
  forget(kind: "microphone" | "speaker"): void {
    if (this.devices()[kind] === null) return;
    this.#save({ ...this.devices(), [kind]: null });
  }

  setAudio(audio: CallAudio | null): void {
    if (this.#audio === audio) return;
    this.#audio = audio;
    this.#changed();
  }

  /** Chooses a microphone or speaker (null: the system's), for this call and the next. */
  choose(kind: "microphone" | "speaker", deviceId: string | null): void {
    this.#save({ ...this.devices(), [kind]: deviceId });
    const audio = this.#audio;
    if (audio)
      void (
        kind === "microphone"
          ? audio.setMicrophone(deviceId)
          : audio.setSpeaker(deviceId)
      ).catch(() => undefined);
  }

  #save(devices: Required<CallAudioDevices>): void {
    this.#devices = devices;
    try {
      globalThis.localStorage?.setItem(DEVICES_KEY, JSON.stringify(devices));
    } catch {
      // Kept for this window only.
    }
    this.#changed();
  }

  #changed(): void {
    for (const listener of this.#listeners) listener();
  }
}

export const callSession = new CallSession();

/** The running call's audio in this window, or null. */
export function useCallAudio(): CallAudio | null {
  return useSyncExternalStore(callSession.subscribe, callSession.audio, () => null);
}

/** The microphone and speaker chosen for calls (null: the system's). */
export function useCallDevices(): Required<CallAudioDevices> {
  return useSyncExternalStore(
    callSession.subscribe,
    callSession.devices,
    callSession.devices
  );
}

/** The count of requests to bring the call's surface forward. */
export function useCallReveals(): number {
  return useSyncExternalStore(callSession.subscribe, callSession.reveals, () => 0);
}
