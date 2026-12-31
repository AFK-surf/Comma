import { renderWithLocale } from "./renderWithLocale";
import {
  DICTATION_BATCH_MAX_DURATION_MS,
  DICTATION_BATCH_MAX_SAMPLES,
  DICTATION_LIVE_BACKLOG_MAX_FRAMES,
  DICTATION_LIVE_MAX_DURATION_MS,
  DICTATION_TICKET_TIMEOUT_MS,
  insertDictationText,
  mergeDictationSegments,
  resampleTo16kPcm16,
  taskMentionPlainText,
} from "@comma/core/chat";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, fireEvent, render, screen, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { stubProperty } from "@comma/test-utils/stub-property";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { Toaster, toast } from "@comma/ui/components/toast";
import { useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { Composer } from "../components/chat/composer/Composer";
import { fixedDraftSource } from "../components/chat/composer/conversationDraft";
import { CommaWebClientSettingsProvider } from "../components/commaClientSettings";
import { DesktopAppPromptHost } from "../components/DesktopAppPrompt";

describe("composer dictation helpers", () => {
  it("inserts dictated text at caret with smart Latin/CJK spacing", () => {
    expect(insertDictationText("", "你好世界")).toEqual({
      caretOffset: 4,
      nextDraft: "你好世界",
    });
    expect(insertDictationText("Hello", "world")).toEqual({
      caretOffset: 11,
      nextDraft: "Hello world",
    });
    expect(insertDictationText("帮我查一下", "会议纪要")).toEqual({
      caretOffset: 9,
      nextDraft: "帮我查一下会议纪要",
    });
    expect(insertDictationText("Start end", "middle", { end: 6, start: 6 })).toEqual({
      caretOffset: 12,
      nextDraft: "Start middle end",
    });
  });

  it("merges ordered DictationSocket segments cleanly", () => {
    const segments = new Map<number, string>([
      [2, "world"],
      [0, "Hello"],
      [1, ""],
    ]);
    expect(mergeDictationSegments(segments)).toBe("Hello world");

    const zhSegments = new Map<number, string>([
      [0, "帮我整理一下"],
      [1, "今天的会议纪要"],
    ]);
    expect(mergeDictationSegments(zhSegments)).toBe("帮我整理一下今天的会议纪要");
  });

  it("resamples 48 kHz Float32 audio to 16 kHz PCM16 and computes level", () => {
    const samples = new Float32Array(480).fill(0.25);
    const { level, pcm } = resampleTo16kPcm16(samples, 48_000);
    expect(pcm.length).toBe(160);
    expect(pcm[0]).toBeGreaterThan(7000);
    expect(level).toBeGreaterThan(0.5);

    const silent = resampleTo16kPcm16(new Float32Array(160), 16_000);
    expect(silent.level).toBe(0);
  });
});

class FakeWebSocket {
  static readonly CONNECTING = 0;
  static readonly OPEN = 1;
  static readonly CLOSING = 2;
  static readonly CLOSED = 3;
  static instances: FakeWebSocket[] = [];

  readonly url: string;
  binaryType = "blob";
  readyState = FakeWebSocket.CONNECTING;
  sent: Array<ArrayBuffer | string> = [];
  #listeners = new Map<string, Set<(event: unknown) => void>>();

  constructor(url: string) {
    this.url = url;
    FakeWebSocket.instances.push(this);
  }

  addEventListener(type: string, listener: (event: unknown) => void) {
    const set = this.#listeners.get(type) ?? new Set();
    set.add(listener);
    this.#listeners.set(type, set);
  }

  send(data: ArrayBuffer | string) {
    this.sent.push(data);
  }

  close() {
    this.readyState = FakeWebSocket.CLOSED;
    this.emit("close", {});
  }

  open() {
    this.readyState = FakeWebSocket.OPEN;
    this.emit("open", {});
  }

  emitMessage(data: Record<string, unknown>) {
    this.emit("message", { data: JSON.stringify(data) });
  }

  emit(type: string, event: unknown) {
    for (const listener of this.#listeners.get(type) ?? []) listener(event);
  }
}

class FakeMp4MediaRecorder {
  static isTypeSupported = (mime: string) => mime.startsWith("audio/mp4");
  state: "inactive" | "recording" = "inactive";
  #listeners = new Map<string, Set<(event: unknown) => void>>();

  addEventListener(type: string, fn: (event: unknown) => void) {
    const set = this.#listeners.get(type) ?? new Set();
    set.add(fn);
    this.#listeners.set(type, set);
  }

  start() {
    this.state = "recording";
  }

  stop() {
    if (this.state === "inactive") return;
    this.state = "inactive";
    const data = new Blob([new Uint8Array([1, 2, 3, 4])], { type: "audio/mp4" });
    for (const fn of this.#listeners.get("dataavailable") ?? []) fn({ data });
    for (const fn of this.#listeners.get("stop") ?? []) fn({});
  }
}

function installFakeAudioEnv(options?: {
  audioContextThrows?: boolean;
  withMp4Recorder?: boolean;
}) {
  installNativeBridgeMock({ platform: "electron" });
  const stopTrack = vi.fn();
  const stream = {
    getTracks: () => [{ stop: stopTrack }],
  } as unknown as MediaStream;
  const getUserMedia = vi.fn(async () => stream);
  stubProperty(navigator, "mediaDevices", {
    value: { getUserMedia },
  });

  let audioProcessHandler:
    | ((event: { inputBuffer: { getChannelData: () => Float32Array } }) => void)
    | undefined;
  const close = vi.fn(async () => undefined);
  class FakeAudioContext {
    sampleRate = 16_000;
    destination = {};
    constructor() {
      if (options?.audioContextThrows) {
        throw new Error("AudioContext failed");
      }
    }
    createMediaStreamSource() {
      return { connect: vi.fn(), disconnect: vi.fn() };
    }
    createScriptProcessor() {
      return {
        addEventListener: (_type: string, fn: typeof audioProcessHandler) => {
          audioProcessHandler = fn;
        },
        connect: vi.fn(),
        disconnect: vi.fn(),
      };
    }
    createAnalyser() {
      return {
        fftSize: 1024,
        getFloatTimeDomainData: (buf: Float32Array) => buf.fill(0.1),
      };
    }
    close = close;
  }

  vi.stubGlobal("AudioContext", FakeAudioContext);
  vi.stubGlobal("WebSocket", FakeWebSocket);
  if (options?.withMp4Recorder) {
    vi.stubGlobal("MediaRecorder", FakeMp4MediaRecorder);
  } else {
    vi.stubGlobal("MediaRecorder", undefined);
  }
  FakeWebSocket.instances = [];

  return {
    close,
    emitAudio: (amplitude = 0.2, sampleCount = 2048) => {
      audioProcessHandler?.({
        inputBuffer: {
          getChannelData: () => new Float32Array(sampleCount).fill(amplitude),
        },
      });
    },
    getUserMedia,
    stopTrack,
  };
}

describe("Composer voice dictation", () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("offers the desktop app prompt on web browsers instead of opening the microphone", async () => {
    installNativeBridgeMock({ platform: "web" });
    const getUserMedia = vi.fn();
    stubProperty(navigator, "mediaDevices", {
      value: { getUserMedia },
    });
    const core = createScriptedCore();

    render(
      core.wrap(
        <>
          <Composer
            draftSource={fixedDraftSource("")}
            onDraftChange={() => {}}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
          <DesktopAppPromptHost />
        </>
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    expect(
      await screen.findByRole("dialog", { name: "Get the Comma desktop app" })
    ).toHaveTextContent("Voice input needs the Comma desktop app.");
    expect(getUserMedia).not.toHaveBeenCalled();
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();

    // Close the singleton DesktopAppPrompt so later tests in the shared jsdom worker start clean.
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("streams live dictation via DictationSocket, previews words, and inserts into the draft on confirm", async () => {
    const audio = installFakeAudioEnv();
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_live_1",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("已写内容：")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));

    const ws = FakeWebSocket.instances[0]!;
    expect(ws.url).toBe("wss://api.comma.test/v1/comma/dictation?ticket=tkt_live_1");

    await act(async () => {
      ws.open();
      audio.emitAudio(0.25);
      ws.emitMessage({ segment: 0, text: "帮我整理", type: "partial" });
    });

    expect(screen.getByText("帮我整理")).toBeVisible();
    expect(ws.sent.some((frame) => frame instanceof ArrayBuffer)).toBe(true);

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() => expect(screen.getByText("Transcribing…")).toBeVisible());
    expect(ws.sent).toContain(JSON.stringify({ type: "end" }));

    await act(async () => {
      ws.emitMessage({ segment: 0, text: "帮我整理今天的会议纪要", type: "final" });
      ws.emitMessage({ type: "done" });
    });

    await waitFor(() =>
      expect(onDraftChange).toHaveBeenCalledWith("已写内容：帮我整理今天的会议纪要")
    );
    expect(audio.stopTrack).toHaveBeenCalled();
  });

  it("aborts cleanly with an empty-speech toast and no leaked mic/socket when confirmed before any audio or ticket", async () => {
    const audio = installFakeAudioEnv();
    let resolveTicket!: (value: {
      expires_at: string;
      ticket: string;
      url: string;
    }) => void;
    const ticketPromise = new Promise<{
      expires_at: string;
      ticket: string;
      url: string;
    }>((resolve) => {
      resolveTicket = resolve;
    });
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") return ticketPromise;
        return undefined;
      },
    });
    const errorToast = vi.spyOn(toast, "error");

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={() => {}}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(audio.getUserMedia).toHaveBeenCalledOnce());

    // Confirm immediately before any audio frames or ticket arrive (Invariant 2: visible feedback, never silent).
    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() =>
      expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull()
    );
    expect(audio.stopTrack).toHaveBeenCalled();
    expect(errorToast).toHaveBeenCalledWith(
      "No speech was recognized. Try again.",
      expect.objectContaining({ testId: "chat-dictation-empty" })
    );

    await act(async () => {
      resolveTicket({
        expires_at: "2026-11-30T18:00:00Z",
        ticket: "tkt_late",
        url: "wss://api.comma.test/v1/comma/dictation",
      });
      await Promise.resolve();
      await Promise.resolve();
    });

    expect(FakeWebSocket.instances).toHaveLength(0);
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
  });

  it("starts capturing immediately on mic ready so a slow/hanging ticket still transcribes via batch on confirm (S5)", async () => {
    const clock = createVirtualUiClock();
    const restoreClock = installUiClock(clock);
    const audio = installFakeAudioEnv({ withMp4Recorder: true });
    const transcribe = vi.fn(async () => ({
      chunks: [],
      duration_seconds: 8,
      transcript: "Captured while ticket hung",
    }));
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") return new Promise(() => {});
        if (name === "recordings.transcribe") return transcribe();
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    try {
      render(
        core.wrap(
          <Composer
            draftSource={fixedDraftSource("")}
            onDraftChange={onDraftChange}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
        )
      );

      fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
      await waitFor(() => expect(audio.getUserMedia).toHaveBeenCalledOnce());
      await act(async () => {
        await Promise.resolve();
        await Promise.resolve();
      });

      await act(async () => {
        clock.advance(8000);
        await Promise.resolve();
      });
      expect(
        document.querySelector('[data-slot="ai-input-voice-duration"]')
      ).toHaveTextContent("0:08");

      fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
      await waitFor(() =>
        expect(onDraftChange).toHaveBeenCalledWith("Captured while ticket hung")
      );
      expect(transcribe).toHaveBeenCalledOnce();
      expect(FakeWebSocket.instances).toHaveLength(0);
      expect(audio.stopTrack).toHaveBeenCalled();
    } finally {
      restoreClock();
    }
  });

  it("keeps timer paused and prompt inert during mic acquisition, and never turns a released hold into hands-free recording (Invariants 1, 3, 5)", async () => {
    const clock = createVirtualUiClock();
    const restoreClock = installUiClock(clock);
    installNativeBridgeMock({ platform: "electron" });
    const stopTrack = vi.fn();
    let resolveMic!: (stream: MediaStream) => void;
    const micPromise = new Promise<MediaStream>((resolve) => {
      resolveMic = resolve;
    });
    stubProperty(navigator, "mediaDevices", {
      value: { getUserMedia: vi.fn(() => micPromise) },
    });
    const core = createScriptedCore({
      calls: (name) =>
        name === "quickChat.dictationTicket"
          ? {
              expires_at: "2026-11-30T18:00:00Z",
              ticket: "tkt_hold",
              url: "wss://api.comma.test/v1/comma/dictation",
            }
          : undefined,
    });
    const errorToast = vi.spyOn(toast, "error");

    try {
      render(
        core.wrap(
          <Composer
            draftSource={fixedDraftSource("Locked draft")}
            onDraftChange={() => {}}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
        )
      );

      fireEvent.pointerDown(screen.getByRole("button", { name: "Voice input" }), {
        button: 0,
        pointerId: 11,
      });

      // Invariant 1 & 5: timer stays 0:00 while acquiring mic, and draft is already inert.
      expect(
        document.querySelector('[data-slot="ai-input-voice-recording"]')
      ).toHaveAttribute("data-voice-pending", "true");
      expect(document.querySelector('[data-slot="ai-input-content"]')).toHaveAttribute(
        "inert"
      );

      act(() => clock.advance(500));
      expect(
        document.querySelector('[data-slot="ai-input-voice-duration"]')
      ).toHaveTextContent("0:00");

      // Invariant 3: releasing hold before mic resolves aborts cleanly and shows visible feedback.
      await act(async () => {
        window.dispatchEvent(
          new PointerEvent("pointerup", { pointerId: 11, bubbles: true })
        );
        await Promise.resolve();
      });

      expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
      expect(errorToast).toHaveBeenCalledWith(
        "No speech was recognized. Try again.",
        expect.objectContaining({ testId: "chat-dictation-empty" })
      );

      // Late getUserMedia resolution must immediately stop the track and stay idle.
      await act(async () => {
        resolveMic({
          getTracks: () => [{ stop: stopTrack }],
        } as unknown as MediaStream);
        await Promise.resolve();
        await Promise.resolve();
      });

      expect(stopTrack).toHaveBeenCalledOnce();
      expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
      expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
    } finally {
      restoreClock();
    }
  });

  it("falls back to PCM-to-M4A batch transcription when live socket drops with no MP4 MediaRecorder", async () => {
    const audio = installFakeAudioEnv({ withMp4Recorder: false });
    let uploadedAudio: Uint8Array | undefined;
    const transcribe = vi.fn(async (params: unknown) => {
      uploadedAudio = (params as { audio: Uint8Array }).audio;
      return {
        chunks: [],
        duration_seconds: 1,
        transcript: "Recovered via PCM M4A fallback",
      };
    });
    const core = createScriptedCore({
      calls: (name, params) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_pcm_fallback",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        if (name === "recordings.transcribe") return transcribe(params);
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
    const ws = FakeWebSocket.instances[0]!;
    await act(async () => {
      ws.open();
      audio.emitAudio(0.25);
      ws.readyState = FakeWebSocket.CLOSED;
      ws.emit("close", { code: 1006 });
    });

    // Recording stays active in PCM->M4A batch mode after live drop.
    expect(screen.getByRole("img", { name: "Voice recording" })).toBeVisible();
    await act(async () => {
      audio.emitAudio(0.3);
    });

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() =>
      expect(onDraftChange).toHaveBeenCalledWith("Recovered via PCM M4A fallback")
    );
    expect(transcribe).toHaveBeenCalledOnce();
    expect(uploadedAudio).toBeInstanceOf(Uint8Array);
    const ascii = String.fromCharCode(...uploadedAudio!.subarray(0, 600));
    expect(ascii).toContain("ftypM4A ");
    expect(ascii).toContain("sowt");
    expect(ascii).toContain("mdat");
  });

  it("rescues partial live text with an interrupted toast when both live socket and PCM-to-M4A batch fail", async () => {
    const audio = installFakeAudioEnv({ withMp4Recorder: false });
    const transcribe = vi.fn(async () => {
      throw new Error("batch_failed");
    });
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_partial_drop",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        if (name === "recordings.transcribe") return transcribe();
        return undefined;
      },
    });
    const errorToast = vi.spyOn(toast, "error");
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
    const ws = FakeWebSocket.instances[0]!;
    await act(async () => {
      ws.open();
      audio.emitAudio(0.25);
      ws.emitMessage({ segment: 0, text: "first sentence", type: "partial" });
      ws.readyState = FakeWebSocket.CLOSED;
      ws.emit("close", { code: 1006 });
    });

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() => expect(onDraftChange).toHaveBeenCalledWith("first sentence"));
    expect(transcribe).toHaveBeenCalledOnce();
    expect(audio.stopTrack).toHaveBeenCalled();
    expect(errorToast).toHaveBeenCalledWith(
      "Live dictation disconnected. Partial text inserted.",
      expect.objectContaining({ testId: "chat-dictation-interrupted" })
    );
  });

  it("caps PCM-to-M4A fallback buffer at 60 seconds (DICTATION_BATCH_MAX_SAMPLES)", async () => {
    const audio = installFakeAudioEnv({ withMp4Recorder: false });
    let uploadedAudio: Uint8Array | undefined;
    const transcribe = vi.fn(async (params: unknown) => {
      uploadedAudio = (params as { audio: Uint8Array }).audio;
      return { chunks: [], duration_seconds: 60, transcript: "Capped clip" };
    });
    const core = createScriptedCore({
      calls: (name, params) => {
        if (name === "quickChat.dictationTicket") {
          return Promise.reject(new Error("dictation_unavailable"));
        }
        if (name === "recordings.transcribe") return transcribe(params);
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() =>
      expect(screen.getByRole("img", { name: "Voice recording" })).toBeVisible()
    );
    await act(async () => {
      // Emit 1,000,000 samples (> 960,000 max) in 10 chunks.
      for (let i = 0; i < 10; i += 1) audio.emitAudio(0.2, 100_000);
    });

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() => expect(onDraftChange).toHaveBeenCalledWith("Capped clip"));
    expect(uploadedAudio).toBeInstanceOf(Uint8Array);
    const view = new DataView(
      uploadedAudio!.buffer,
      uploadedAudio!.byteOffset,
      uploadedAudio!.byteLength
    );
    const ftypSize = view.getUint32(0, false);
    const moovSize = view.getUint32(ftypSize, false);
    const mdatSize = view.getUint32(ftypSize + moovSize, false);
    expect(mdatSize).toBe(8 + DICTATION_BATCH_MAX_SAMPLES * 2);
  });

  it("preserves full live transcript instead of overwriting with truncated 60 s PCM when live drops after 60 s", async () => {
    const clock = createVirtualUiClock();
    const restoreClock = installUiClock(clock);
    const audio = installFakeAudioEnv({ withMp4Recorder: false });
    const transcribe = vi.fn(async () => ({
      chunks: [],
      duration_seconds: 60,
      transcript: "only first minute",
    }));
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_pcm_over60",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        if (name === "recordings.transcribe") return transcribe();
        return undefined;
      },
    });
    const errorToast = vi.spyOn(toast, "error");
    const onDraftChange = vi.fn();

    try {
      render(
        core.wrap(
          <Composer
            draftSource={fixedDraftSource("")}
            onDraftChange={onDraftChange}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
        )
      );

      fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
      await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
      const ws = FakeWebSocket.instances[0]!;
      await act(async () => {
        ws.open();
        for (let i = 0; i < 9; i += 1) audio.emitAudio(0.2, 100_000);
        audio.emitAudio(0.2, 76_000); // 976,000 > DICTATION_BATCH_MAX_SAMPLES (960,000)
        ws.emitMessage({ segment: 0, text: "first minute", type: "final" });
        ws.emitMessage({ segment: 1, text: "after sixty", type: "partial" });
      });

      await act(async () => {
        clock.advance(65_000);
        ws.readyState = FakeWebSocket.CLOSED;
        ws.emit("close", { code: 1006 });
        await Promise.resolve();
      });

      expect(onDraftChange).toHaveBeenCalledWith("first minute after sixty");
      expect(transcribe).not.toHaveBeenCalled();
      expect(audio.stopTrack).toHaveBeenCalled();
      expect(errorToast).toHaveBeenCalledWith(
        "Live dictation disconnected. Partial text inserted.",
        expect.objectContaining({ testId: "chat-dictation-interrupted" })
      );
    } finally {
      restoreClock();
    }
  });

  it("falls back to PCM-to-M4A batch when confirmed early while waiting for live and ticket fails", async () => {
    const audio = installFakeAudioEnv({ withMp4Recorder: false });
    let rejectTicket!: (error: Error) => void;
    const ticketPromise = new Promise<never>((_resolve, reject) => {
      rejectTicket = reject;
    });
    let uploadedAudio: Uint8Array | undefined;
    const transcribe = vi.fn(async (params: unknown) => {
      uploadedAudio = (params as { audio: Uint8Array }).audio;
      return {
        chunks: [],
        duration_seconds: 1,
        transcript: "Early confirm PCM fallback",
      };
    });
    const core = createScriptedCore({
      calls: (name, params) => {
        if (name === "quickChat.dictationTicket") return ticketPromise;
        if (name === "recordings.transcribe") return transcribe(params);
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(audio.getUserMedia).toHaveBeenCalledOnce());
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
      audio.emitAudio(0.25);
    });

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() => expect(screen.getByText("Transcribing…")).toBeVisible());

    await act(async () => {
      rejectTicket(new Error("ticket_failed"));
      await Promise.resolve();
      await Promise.resolve();
    });

    await waitFor(() =>
      expect(onDraftChange).toHaveBeenCalledWith("Early confirm PCM fallback")
    );
    expect(transcribe).toHaveBeenCalledOnce();
    expect(uploadedAudio).toBeInstanceOf(Uint8Array);
    const ascii = String.fromCharCode(...uploadedAudio!.subarray(0, 600));
    expect(ascii).toContain("ftypM4A ");
    expect(ascii).toContain("sowt");
    expect(ascii).toContain("mdat");
  });

  it("caps batch fallback duration to the remaining 60 s budget and rescues live segments if batch fails after 60 s (P2-C)", async () => {
    const clock = createVirtualUiClock();
    const restoreClock = installUiClock(clock);
    const audio = installFakeAudioEnv({ withMp4Recorder: true });
    const transcribe = vi.fn(async () => {
      throw new Error("timeout");
    });
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_over60",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        if (name === "recordings.transcribe") return transcribe();
        return undefined;
      },
    });
    const errorToast = vi.spyOn(toast, "error");
    const onDraftChange = vi.fn();

    try {
      render(
        core.wrap(
          <Composer
            draftSource={fixedDraftSource("")}
            onDraftChange={onDraftChange}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
        )
      );

      fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
      await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
      const ws = FakeWebSocket.instances[0]!;
      await act(async () => {
        ws.open();
        ws.emitMessage({ segment: 0, text: "Preserved before drop", type: "final" });
      });

      // Advance past the 60 s batch cap, then drop the live socket.
      await act(async () => {
        clock.advance(DICTATION_BATCH_MAX_DURATION_MS + 5_000);
        ws.readyState = FakeWebSocket.CLOSED;
        ws.emit("close", { code: 1006 });
        await Promise.resolve();
      });

      await waitFor(() =>
        expect(onDraftChange).toHaveBeenCalledWith("Preserved before drop")
      );
      expect(transcribe).toHaveBeenCalledOnce();
      expect(audio.stopTrack).toHaveBeenCalled();
      expect(errorToast).toHaveBeenCalledWith(
        "Live dictation disconnected. Partial text inserted.",
        expect.objectContaining({ testId: "chat-dictation-interrupted" })
      );
    } finally {
      restoreClock();
    }
  });

  it("falls back to batch when pre-connect PCM backlog exceeds the 64-frame bound without dropping opening speech", async () => {
    const audio = installFakeAudioEnv({ withMp4Recorder: true });
    let resolveTicket!: (value: {
      expires_at: string;
      ticket: string;
      url: string;
    }) => void;
    const ticketPromise = new Promise<{
      expires_at: string;
      ticket: string;
      url: string;
    }>((resolve) => {
      resolveTicket = resolve;
    });
    const transcribe = vi.fn(async () => ({
      chunks: [],
      duration_seconds: 9,
      transcript: "Full batch after backlog cap",
    }));
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") return ticketPromise;
        if (name === "recordings.transcribe") return transcribe();
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(audio.getUserMedia).toHaveBeenCalledOnce());
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });

    // Emit more than 64 frames before the ticket settles: live should be abandoned cleanly.
    await act(async () => {
      for (let i = 0; i <= DICTATION_LIVE_BACKLOG_MAX_FRAMES; i += 1) {
        audio.emitAudio(0.2);
      }
    });

    // Late ticket must not open a WebSocket once backlog overflowed into batch mode.
    await act(async () => {
      resolveTicket({
        expires_at: "2026-11-30T18:00:00Z",
        ticket: "tkt_after_backlog",
        url: "wss://api.comma.test/v1/comma/dictation",
      });
      await Promise.resolve();
    });
    expect(FakeWebSocket.instances).toHaveLength(0);

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() =>
      expect(onDraftChange).toHaveBeenCalledWith("Full batch after backlog cap")
    );
    expect(transcribe).toHaveBeenCalledOnce();
  });

  it("caps remaining recording duration to 60 s after ticket timeout falls back to batch", async () => {
    const clock = createVirtualUiClock();
    const restoreClock = installUiClock(clock);
    const audio = installFakeAudioEnv({ withMp4Recorder: true });
    const transcribe = vi.fn(async () => ({
      chunks: [],
      duration_seconds: 60,
      transcript: "Batch cap hit at 60s",
    }));
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") return new Promise(() => {});
        if (name === "recordings.transcribe") return transcribe();
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    try {
      render(
        core.wrap(
          <Composer
            draftSource={fixedDraftSource("")}
            onDraftChange={onDraftChange}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
        )
      );

      fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
      await waitFor(() => expect(audio.getUserMedia).toHaveBeenCalledOnce());
      await act(async () => {
        await Promise.resolve();
        await Promise.resolve();
      });

      // Ticket times out at 2 s -> switches to batch; advancing the remaining 58 s auto-confirms.
      await act(async () => {
        clock.advance(DICTATION_TICKET_TIMEOUT_MS + 10);
        await Promise.resolve();
      });
      expect(onDraftChange).not.toHaveBeenCalled();

      await act(async () => {
        clock.advance(
          DICTATION_BATCH_MAX_DURATION_MS - DICTATION_TICKET_TIMEOUT_MS + 10
        );
        await Promise.resolve();
      });

      await waitFor(() =>
        expect(onDraftChange).toHaveBeenCalledWith("Batch cap hit at 60s")
      );
      expect(transcribe).toHaveBeenCalledOnce();
      expect(audio.stopTrack).toHaveBeenCalled();
    } finally {
      restoreClock();
    }
  });

  it("flushes buffered PCM over live socket when confirmed early without MP4 backup", async () => {
    const audio = installFakeAudioEnv({ withMp4Recorder: false });
    let resolveTicket!: (value: {
      expires_at: string;
      ticket: string;
      url: string;
    }) => void;
    const ticketPromise = new Promise<{
      expires_at: string;
      ticket: string;
      url: string;
    }>((resolve) => {
      resolveTicket = resolve;
    });
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") return ticketPromise;
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(audio.getUserMedia).toHaveBeenCalledOnce());
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
      audio.emitAudio(0.25);
    });

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() => expect(screen.getByText("Transcribing…")).toBeVisible());
    expect(audio.stopTrack).toHaveBeenCalled();

    await act(async () => {
      resolveTicket({
        expires_at: "2026-11-30T18:00:00Z",
        ticket: "tkt_linux_early",
        url: "wss://api.comma.test/v1/comma/dictation",
      });
      await Promise.resolve();
      await Promise.resolve();
    });

    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
    const ws = FakeWebSocket.instances[0]!;
    await act(async () => {
      ws.open();
      ws.emitMessage({ segment: 0, text: "Buffered opening words", type: "final" });
      ws.emitMessage({ type: "done" });
    });

    await waitFor(() =>
      expect(onDraftChange).toHaveBeenCalledWith("Buffered opening words")
    );
    expect(ws.sent.some((frame) => frame instanceof ArrayBuffer)).toBe(true);
    expect(ws.sent).toContain(JSON.stringify({ type: "end" }));
  });

  it("preserves markdown mention tokens intact when inserting dictated text after a pill", async () => {
    installFakeAudioEnv();
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_mention",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        return undefined;
      },
    });
    const mention = taskMentionPlainText("Q3 plan", "cnv_1");
    const initialDraft = `Review ${mention} please`;
    let latestDraft = initialDraft;
    function StatefulComposer() {
      const [draft, setDraft] = useState(initialDraft);
      latestDraft = draft;
      return (
        <Composer
          draftSource={fixedDraftSource(draft)}
          onDraftChange={setDraft}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      );
    }

    render(core.wrap(<StatefulComposer />));

    // Place DOM caret right before "please" (after the projected mention pill).
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });
    const trailingText = [...textbox.childNodes].find(
      (node) => node.nodeType === Node.TEXT_NODE && node.textContent?.includes("please")
    ) as Text;
    expect(trailingText).toBeTruthy();
    const range = document.createRange();
    // The space after a token pill lives in [data-ai-input-token-spacer], so offset 0 is right before "please".
    range.setStart(trailingText, 0);
    range.collapse(true);
    const sel = document.getSelection()!;
    sel.removeAllRanges();
    sel.addRange(range);

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
    const ws = FakeWebSocket.instances[0]!;
    await act(async () => {
      ws.open();
      ws.emitMessage({ segment: 0, text: "today", type: "final" });
    });
    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await act(async () => {
      ws.emitMessage({ type: "done" });
    });

    await waitFor(() => expect(latestDraft).toBe(`Review ${mention} today please`));
  });

  it("resets recording UI immediately when dictationScopeKey changes mid-recording", async () => {
    const audio = installFakeAudioEnv();
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_scope",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        return undefined;
      },
    });

    const { rerender } = render(
      core.wrap(
        <Composer
          dictationScopeKey="cnv_a"
          draftSource={fixedDraftSource("")}
          onDraftChange={() => {}}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
    expect(screen.getByRole("img", { name: "Voice recording" })).toBeVisible();

    rerender(
      core.wrap(
        <Composer
          dictationScopeKey="cnv_b"
          draftSource={fixedDraftSource("")}
          onDraftChange={() => {}}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    expect(audio.stopTrack).toHaveBeenCalled();
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
  });

  it("falls back to batch recordings.transcribe when live WebSocket fails mid-recording", async () => {
    installFakeAudioEnv({ withMp4Recorder: true });
    const transcribe = vi.fn(async () => ({
      chunks: [],
      duration_seconds: 2,
      transcript: "Recovered after socket drop",
    }));
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_drop",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        if (name === "recordings.transcribe") return transcribe();
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
    const ws = FakeWebSocket.instances[0]!;

    await act(async () => {
      ws.emit("error", {});
      ws.close();
    });
    // Recording remains active via the parallel MP4 backup recorder.
    expect(screen.getByRole("img", { name: "Voice recording" })).toBeVisible();

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() =>
      expect(onDraftChange).toHaveBeenCalledWith("Recovered after socket drop")
    );
    expect(transcribe).toHaveBeenCalledOnce();
  });

  it("shows a failure toast and resets UI when live WebSocket fails and PCM batch transcription fails", async () => {
    const audio = installFakeAudioEnv({ withMp4Recorder: false });
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_fail",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        if (name === "recordings.transcribe") {
          return Promise.reject(new Error("transcribe_failed"));
        }
        return undefined;
      },
    });
    const errorToast = vi.spyOn(toast, "error");

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={() => {}}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
    const ws = FakeWebSocket.instances[0]!;

    await act(async () => {
      audio.emitAudio(0.2);
      ws.emit("error", {});
      ws.close();
    });

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));
    await waitFor(() =>
      expect(errorToast).toHaveBeenCalledWith(
        "Your recording could not be transcribed. Try again.",
        expect.objectContaining({ testId: "chat-dictation-error" })
      )
    );
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    expect(audio.stopTrack).toHaveBeenCalled();
  });

  it("automatically confirms and inserts transcript at the max duration limit", async () => {
    const clock = createVirtualUiClock();
    const restoreClock = installUiClock(clock);
    const audio = installFakeAudioEnv();
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_max",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    try {
      render(
        core.wrap(
          <Composer
            draftSource={fixedDraftSource("")}
            onDraftChange={onDraftChange}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
        )
      );

      fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
      await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
      const ws = FakeWebSocket.instances[0]!;
      await act(async () => {
        ws.open();
        ws.emitMessage({ segment: 0, text: "Auto finalized at cap", type: "final" });
      });

      await act(async () => {
        clock.advance(DICTATION_LIVE_MAX_DURATION_MS + 10);
        await Promise.resolve();
      });

      expect(ws.sent).toContain(JSON.stringify({ type: "end" }));
      await act(async () => {
        ws.emitMessage({ type: "done" });
      });
      await waitFor(() =>
        expect(onDraftChange).toHaveBeenCalledWith("Auto finalized at cap")
      );
      expect(audio.stopTrack).toHaveBeenCalled();
    } finally {
      restoreClock();
    }
  });

  it("stops the microphone stream and shows an error toast if AudioContext initialization throws", async () => {
    const audio = installFakeAudioEnv({ audioContextThrows: true });
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_ctx_err",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        return undefined;
      },
    });
    const errorToast = vi.spyOn(toast, "error");

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={() => {}}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(audio.stopTrack).toHaveBeenCalled());
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    expect(errorToast).toHaveBeenCalledWith(
      "Your recording could not be transcribed. Try again.",
      expect.objectContaining({ testId: "chat-dictation-error" })
    );
  });

  it("falls back to recordings.transcribe when live dictation ticket is unavailable", async () => {
    installFakeAudioEnv({ withMp4Recorder: true });
    const transcribe = vi.fn(async (_params: unknown) => ({
      chunks: [],
      duration_seconds: 2,
      transcript: "Fallback dictation text",
    }));
    const core = createScriptedCore({
      calls: (name, params) => {
        if (name === "quickChat.dictationTicket") {
          return Promise.reject(new Error("dictation_unavailable"));
        }
        if (name === "recordings.transcribe") {
          return transcribe(params);
        }
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() =>
      expect(screen.getByRole("img", { name: "Voice recording" })).toBeVisible()
    );
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });

    fireEvent.click(screen.getByRole("button", { name: "Confirm voice recording" }));

    await waitFor(() =>
      expect(onDraftChange).toHaveBeenCalledWith("Fallback dictation text")
    );
    expect(transcribe).toHaveBeenCalledWith(
      expect.objectContaining({
        audio: expect.any(Uint8Array),
        purpose: "dictation",
      })
    );
  });

  it("blocks dictation with a toast while a desktop voice call is active", async () => {
    const audio = installFakeAudioEnv();
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "voiceCall"
          ? {
              available: true,
              connectedAt: 1000,
              lastEnd: null,
              muted: false,
              phase: "connected" as const,
              workspace: "wsp_1",
            }
          : undefined,
    });
    const errorToast = vi.spyOn(toast, "error");

    render(
      core.wrap(
        <CommaWebClientSettingsProvider
          initialSettings={{ ...defaultCommaClientSettings, voiceLabsEnabled: true }}
        >
          <Composer
            draftSource={fixedDraftSource("")}
            onDraftChange={() => {}}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
        </CommaWebClientSettingsProvider>
      )
    );

    await act(async () => {
      await Promise.resolve();
    });
    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() =>
      expect(errorToast).toHaveBeenCalledWith(
        "You can’t dictate during a voice call.",
        expect.objectContaining({ testId: "chat-dictation-in-call" })
      )
    );
    expect(audio.getUserMedia).not.toHaveBeenCalled();
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
  });

  it("shows an Open Settings action when microphone permission is denied on Electron", async () => {
    const requestMic = vi.fn(async () => "denied" as const);
    installNativeBridgeMock({
      appPreferences: { requestMicrophoneAuthorization: requestMic } as never,
      platform: "electron",
    });
    const denied = new Error("Permission denied");
    denied.name = "NotAllowedError";
    stubProperty(navigator, "mediaDevices", {
      value: {
        getUserMedia: vi.fn(async () => {
          throw denied;
        }),
      },
    });
    const core = createScriptedCore();
    const { switchLocale: setLocale } = renderWithLocale(
      <>
        {core.wrap(
          <Composer
            draftSource={fixedDraftSource("")}
            onDraftChange={() => {}}
            onSend={() => {}}
            showVoiceButton
            submitDisabled={false}
          />
        )}
        <Toaster />
      </>
    );
    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    const notice = await screen.findByTestId("chat-dictation-permission");
    expect(notice).toHaveTextContent("Comma can’t access your microphone");
    const settings = screen.getByRole("button", { name: "Open Settings" });
    setLocale("zh-CN");
    expect(notice).toHaveTextContent("Comma 无法访问麦克风");
    expect(screen.getByRole("button", { name: "打开设置" })).toBe(settings);
    setLocale("en");
    expect(screen.getByRole("button", { name: "Open Settings" })).toBe(settings);
    fireEvent.click(settings);
    act(() => toast.dismissAll());
    expect(requestMic).toHaveBeenCalledOnce();
  });

  it("discards audio and leaves the draft untouched on cancel", async () => {
    const audio = installFakeAudioEnv();
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "quickChat.dictationTicket") {
          return {
            expires_at: "2026-11-30T18:00:00Z",
            ticket: "tkt_cancel",
            url: "wss://api.comma.test/v1/comma/dictation",
          };
        }
        return undefined;
      },
    });
    const onDraftChange = vi.fn();

    render(
      core.wrap(
        <Composer
          draftSource={fixedDraftSource("Original text")}
          onDraftChange={onDraftChange}
          onSend={() => {}}
          showVoiceButton
          submitDisabled={false}
        />
      )
    );

    fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1));
    await act(async () => {
      FakeWebSocket.instances[0]!.open();
      FakeWebSocket.instances[0]!.emitMessage({
        segment: 0,
        text: "discard me",
        type: "partial",
      });
    });

    fireEvent.click(screen.getByRole("button", { name: "Cancel voice recording" }));
    expect(audio.stopTrack).toHaveBeenCalled();
    expect(onDraftChange).not.toHaveBeenCalled();
    expect(screen.queryByText("discard me")).toBeNull();
  });
});
