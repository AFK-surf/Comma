import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { ChatPanelImageGroup } from "@comma/ui/components/chat-panel";
import { cleanup, fireEvent, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { testEpoch } from "@comma/test-utils/test-clock";
import { act, useContext, useState } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type {
  ChatActivity,
  ChatAttachment,
  ChatImagePreviewRef,
  ChatMessage,
  ChatParticipantStatus,
  LocalFilePreview,
} from "@comma/core/chat";
import { REVEAL_ANIM_DURATION_MS } from "../../../../whiteboard/engine/fsm";
import { MessageAttachments } from "../../attachments/MessageAttachments";
import {
  ChatImageGeneratingCard,
  ChatImageRevealOverlay,
  chatSkeletonScheduler,
} from "../ChatImageGeneratingCard";
import {
  advanceChatImageGenerationState,
  ChatImageRevealContext,
  createChatImageGenerationState,
  getActiveImageGeneratorKeys,
  isImageGeneratingActivity,
  markChatImageRevealed,
  PRIMARY_IMAGE_GENERATOR_KEY,
  useChatImageGenerationLifecycle,
} from "../chatImageGenerationLifecycle";

function makeAssistantMessage(messageId: string, withImage: boolean): ChatMessage {
  return {
    messageId,
    role: "assistant",
    text: withImage ? "Here is your image." : "Working on it.",
    createdAt: testEpoch,
    refs: [],
    attachments: withImage
      ? [
          {
            blockType: "image",
            fileName: `${messageId}.png`,
            mimeType: "image/png",
            attachmentIndex: 0,
            size: 4096,
          },
        ]
      : [],
  } as unknown as ChatMessage;
}

const activeImageGenActivity: ChatActivity = {
  status: "running",
  phase: "execution",
  toolName: "image.generate",
  summaryClass: "public",
};

const activeImageGenParticipant: ChatParticipantStatus = {
  conversationId: "conv_1",
  participantId: "router",
  actorId: "actor_router",
  actorRole: "router",
  name: "Comma",
  state: "active",
  status: "is generating an image...",
  toolName: "image.generate",
  updatedAt: 1,
};

let uninstallClock: (() => void) | undefined;

beforeEach(() => {
  initializeCommaI18n(["en"]);
  document.documentElement.removeAttribute("data-comma-reduced-motion");
});

afterEach(() => {
  cleanup();
  uninstallClock?.();
  uninstallClock = undefined;
  document.documentElement.removeAttribute("data-comma-reduced-motion");
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe("chatImageGenerationLifecycle", () => {
  it("detects live image.generate across activity, participantStatus, and participantStatuses", () => {
    expect(
      isImageGeneratingActivity(activeImageGenActivity, undefined, undefined)
    ).toBe(true);
    expect(
      isImageGeneratingActivity(undefined, activeImageGenParticipant, undefined)
    ).toBe(true);
    expect(
      isImageGeneratingActivity(undefined, undefined, [activeImageGenParticipant])
    ).toBe(true);

    // Non-image tools and stopped/error/loopWake states must not trigger.
    expect(
      isImageGeneratingActivity(
        { ...activeImageGenActivity, toolName: "web.search" },
        undefined,
        undefined
      )
    ).toBe(false);
    expect(
      isImageGeneratingActivity(
        activeImageGenActivity,
        { ...activeImageGenParticipant, state: "stopped" },
        undefined
      )
    ).toBe(false);
    expect(
      isImageGeneratingActivity(
        activeImageGenActivity,
        { ...activeImageGenParticipant, state: "error" },
        undefined
      )
    ).toBe(false);
    expect(
      isImageGeneratingActivity(
        undefined,
        { ...activeImageGenParticipant, loopWake: true },
        undefined
      )
    ).toBe(false);
  });

  it("renders historical messages with 0 animation and only reveals newly arrived images after live generation", () => {
    const hist1 = makeAssistantMessage("m_hist_1", true);
    let state = createChatImageGenerationState("conv_1");

    // Historical load: no skeleton, no reveal.
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [hist1],
      isGenerating: false,
      isTurnActive: false,
    });
    expect(state.revealMessageIds.size).toBe(0);
    expect(state.awaitingImage).toBe(false);

    // Live generation starts: watermark captures m_hist_1.
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [hist1],
      isGenerating: true,
      isTurnActive: true,
    });
    expect(state.awaitingImage).toBe(true);
    expect(state.arrivedThisRun).toBe(false);
    expect(state.revealMessageIds.size).toBe(0);

    // New assistant image arrives while tool is still reported running:
    // skeleton must immediately hide (`arrivedThisRun: true`) and only m_new_1 reveals.
    const newImg = makeAssistantMessage("m_new_1", true);
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [hist1, newImg],
      isGenerating: true,
      isTurnActive: true,
    });
    expect(state.arrivedThisRun).toBe(true);
    expect(state.awaitingImage).toBe(false);
    expect([...state.revealMessageIds]).toEqual(["m_new_1"]);

    // Completing the reveal removes it permanently so it never replays.
    state = markChatImageRevealed(state, "m_new_1");
    expect(state.revealMessageIds.size).toBe(0);
    expect(state.completedRevealIds.has("m_new_1")).toBe(true);
  });

  it("handles atomic tool completion + turn idle + message arrival in a single update", () => {
    let state = createChatImageGenerationState("conv_1");
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [],
      isGenerating: true,
      isTurnActive: true,
    });
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [makeAssistantMessage("m_atomic", true)],
      isGenerating: false,
      isTurnActive: false,
    });
    expect([...state.revealMessageIds]).toEqual(["m_atomic"]);
    expect(state.awaitingImage).toBe(false);
  });

  it("clears awaitingImage cleanly on failure/abort/idle without image and resets on thread switch", () => {
    let state = createChatImageGenerationState("conv_1");
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [],
      isGenerating: true,
      isTurnActive: true,
    });
    // Turn settles idle with text-only reply (or failed/aborted).
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [makeAssistantMessage("m_text_only", false)],
      isGenerating: false,
      isTurnActive: false,
    });
    expect(state.awaitingImage).toBe(false);
    expect(state.revealMessageIds.size).toBe(0);

    // Later historical/unrelated image message does not falsely reveal.
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [
        makeAssistantMessage("m_text_only", false),
        makeAssistantMessage("m_unrelated", true),
      ],
      isGenerating: false,
      isTurnActive: false,
    });
    expect(state.revealMessageIds.size).toBe(0);

    // Switching conversations clears any in-flight generation or reveal state.
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_1",
      messages: [],
      isGenerating: true,
      isTurnActive: true,
    });
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_2",
      messages: [makeAssistantMessage("m_conv2_hist", true)],
      isGenerating: false,
      isTurnActive: false,
    });
    expect(state.conversationKey).toBe("conv_2");
    expect(state.awaitingImage).toBe(false);
    expect(state.revealMessageIds.size).toBe(0);
  });

  it("ignores older history images prepended during live generation (m50 -> prepend m01 -> arrive m51)", () => {
    const m50: ChatMessage = {
      ...makeAssistantMessage("m50", false),
      createdAt: testEpoch + 5000,
    };
    const m01: ChatMessage = {
      ...makeAssistantMessage("m01", true),
      createdAt: testEpoch + 1000,
    };
    const m51: ChatMessage = {
      ...makeAssistantMessage("m51", true),
      createdAt: testEpoch + 5100,
    };

    let state = createChatImageGenerationState("conv_paginate");

    // 1. Live generation starts when tail is m50
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_paginate",
      messages: [m50],
      isGenerating: true,
      isTurnActive: true,
    });
    expect(state.awaitingImage).toBe(true);
    expect(state.arrivedThisRun).toBe(false);
    expect(state.watermarkTailId).toBe("m50");

    // 2. User scrolls up and older history page prepends m01 (an old assistant image)
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_paginate",
      messages: [m01, m50],
      isGenerating: true,
      isTurnActive: true,
    });
    // Must NOT hide skeleton or steal reveal for m01!
    expect(state.awaitingImage).toBe(true);
    expect(state.arrivedThisRun).toBe(false);
    expect([...state.revealMessageIds]).toEqual([]);

    // 3. Real newly generated image m51 arrives at the tail
    state = advanceChatImageGenerationState(state, {
      conversationKey: "conv_paginate",
      messages: [m01, m50, m51],
      isGenerating: true,
      isTurnActive: true,
    });
    expect(state.awaitingImage).toBe(false);
    expect(state.arrivedThisRun).toBe(true);
    expect([...state.revealMessageIds]).toEqual(["m51"]);
  });
});

function ThreadImageLifecycleHarness({
  conversationKey,
  messages,
  activity,
  participantStatus,
  surfaceActive = true,
}: {
  conversationKey: string;
  messages: readonly ChatMessage[];
  activity?: ChatActivity | undefined;
  participantStatus?: ChatParticipantStatus | undefined;
  surfaceActive?: boolean | undefined;
}) {
  const { showSkeleton, revealContextValue } = useChatImageGenerationLifecycle({
    conversationKey,
    messages,
    activity,
    participantStatus,
    participantStatuses: undefined,
    streaming: false,
  });

  return (
    <CommaI18nProvider>
      <ChatImageRevealContext.Provider value={revealContextValue}>
        <div>
          {showSkeleton ? (
            <ChatImageGeneratingCard
              nodeId={conversationKey}
              surfaceActive={surfaceActive}
            />
          ) : null}
          {messages.map((msg) => (
            <HarnessMessageImages key={msg.messageId} message={msg} />
          ))}
        </div>
      </ChatImageRevealContext.Provider>
    </CommaI18nProvider>
  );
}

function HarnessMessageImages({ message }: { message: ChatMessage }) {
  const reveal = useContext(ChatImageRevealContext);
  const shouldReveal = reveal?.revealMessageIds.has(message.messageId) === true;
  if (message.attachments.length === 0) return null;
  return (
    <div data-testid={`msg-${message.messageId}`}>
      <ChatPanelImageGroup
        align="start"
        images={message.attachments.map((att, idx) => ({
          id: `${message.messageId}:${idx}`,
          alt: att.fileName ?? "Generated image",
          src: `blob:mock/${message.messageId}-${idx}`,
          ...(shouldReveal
            ? {
                overlay: (
                  <ChatImageRevealOverlay
                    nodeId={`${message.messageId}:${idx}`}
                    onComplete={() => reveal?.markRevealed(message.messageId)}
                  />
                ),
              }
            : {}),
        }))}
      />
    </div>
  );
}

describe("ChatImageGeneratingCard & ChatImageRevealOverlay", () => {
  it("shows live skeleton card, immediately unmounts it when image arrives, runs 1150ms reveal, and hits idle_2s == 0", () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    uninstallClock = installUiClock(clock);

    const hist = makeAssistantMessage("m_hist", true);
    const { rerender } = render(
      <ThreadImageLifecycleHarness
        conversationKey="conv_live"
        messages={[hist]}
        activity={undefined}
      />
    );

    // Historical message: 0 skeleton, 0 reveal, 0 scheduled frames.
    expect(screen.queryByTestId("chat-image-generating-card")).toBeNull();
    expect(screen.queryByTestId("chat-image-reveal-canvas")).toBeNull();
    expect(chatSkeletonScheduler.activeCardCount).toBe(0);
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);

    // Live image.generate starts: skeleton card mounts and schedules rAF.
    rerender(
      <ThreadImageLifecycleHarness
        conversationKey="conv_live"
        messages={[hist]}
        activity={activeImageGenActivity}
      />
    );
    expect(screen.getByTestId("chat-image-generating-card")).toBeTruthy();
    expect(chatSkeletonScheduler.activeCardCount).toBe(1);
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(true);

    // Advance several frames during generation.
    act(() => {
      clock.advance(64);
    });
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(true);

    // Newly generated assistant image arrives while activity is still running:
    // skeleton card immediately unmounts (never two cards at once!) and reveal overlay mounts.
    const generated = makeAssistantMessage("m_gen_1", true);
    rerender(
      <ThreadImageLifecycleHarness
        conversationKey="conv_live"
        messages={[hist, generated]}
        activity={activeImageGenActivity}
      />
    );
    expect(screen.queryByTestId("chat-image-generating-card")).toBeNull();
    const revealCanvases = screen.getAllByTestId("chat-image-reveal-canvas");
    expect(revealCanvases).toHaveLength(1);

    // Trigger image load so the 1150ms reveal wave begins.
    const newMsgEl = screen.getByTestId("msg-m_gen_1");
    const imgEl = newMsgEl.querySelector("img")!;
    fireEvent.load(imgEl);

    // Mid-reveal (600ms < 1150ms): reveal canvas still active.
    act(() => {
      clock.advance(600);
    });
    expect(screen.getByTestId("chat-image-reveal-canvas")).toBeTruthy();
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(true);

    // Finish reveal (>= 1150ms): reveal canvas unmounts completely and loop stops (idle_2s == 0).
    act(() => {
      clock.advance(REVEAL_ANIM_DURATION_MS);
    });
    expect(screen.queryByTestId("chat-image-reveal-canvas")).toBeNull();
    expect(chatSkeletonScheduler.activeCardCount).toBe(0);
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);

    // Confirm 2 full seconds of idle produce 0 further frames.
    act(() => {
      clock.advance(2_000);
    });
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);
  });

  it("unmounts skeleton cleanly with idle_2s == 0 when generation fails or aborts", () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    uninstallClock = installUiClock(clock);

    const { rerender } = render(
      <ThreadImageLifecycleHarness
        conversationKey="conv_fail"
        messages={[]}
        activity={activeImageGenActivity}
      />
    );
    expect(screen.getByTestId("chat-image-generating-card")).toBeTruthy();
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(true);

    // Generation fails -> skeleton unmounts immediately, 0 pending frames.
    rerender(
      <ThreadImageLifecycleHarness
        conversationKey="conv_fail"
        messages={[]}
        activity={{ ...activeImageGenActivity, status: "failed" }}
      />
    );
    expect(screen.queryByTestId("chat-image-generating-card")).toBeNull();
    expect(chatSkeletonScheduler.activeCardCount).toBe(0);
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);
  });

  it("pauses rAF when offscreen (IntersectionObserver) or surfaceActive is false", () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    uninstallClock = installUiClock(clock);

    let observerCallback:
      | ((entries: Partial<IntersectionObserverEntry>[]) => void)
      | undefined;
    class MockIntersectionObserver {
      constructor(cb: (entries: Partial<IntersectionObserverEntry>[]) => void) {
        observerCallback = cb;
      }
      observe() {}
      disconnect() {}
      unobserve() {}
    }
    vi.stubGlobal("IntersectionObserver", MockIntersectionObserver);

    const { rerender } = render(
      <ThreadImageLifecycleHarness
        conversationKey="conv_vis"
        messages={[]}
        activity={activeImageGenActivity}
        surfaceActive={true}
      />
    );
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(true);

    // Leaves viewport -> after one-shot redraw, continuous rAF stops.
    act(() => {
      observerCallback?.([{ isIntersecting: false }]);
      clock.advance(32);
    });
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);

    // Re-enters viewport -> rAF resumes.
    act(() => {
      observerCallback?.([{ isIntersecting: true }]);
      clock.advance(32);
    });
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(true);

    // Surface becomes inactive -> rAF stops.
    rerender(
      <ThreadImageLifecycleHarness
        conversationKey="conv_vis"
        messages={[]}
        activity={activeImageGenActivity}
        surfaceActive={false}
      />
    );
    act(() => {
      clock.advance(32);
    });
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);
  });

  it("renders static skeleton without rAF loop and instant reveal under prefers-reduced-motion", () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    uninstallClock = installUiClock(clock);
    document.documentElement.setAttribute("data-comma-reduced-motion", "true");

    const { rerender } = render(
      <ThreadImageLifecycleHarness
        conversationKey="conv_rm"
        messages={[]}
        activity={activeImageGenActivity}
      />
    );
    expect(screen.getByTestId("chat-image-generating-card")).toBeTruthy();

    // After the single initial static draw frame, no continuous rAF loop runs.
    act(() => {
      clock.advance(32);
    });
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);

    // Image arrives: reveal completes immediately with 0 overlay canvas.
    rerender(
      <ThreadImageLifecycleHarness
        conversationKey="conv_rm"
        messages={[makeAssistantMessage("m_rm_1", true)]}
        activity={undefined}
      />
    );
    expect(screen.queryByTestId("chat-image-generating-card")).toBeNull();
    expect(screen.queryByTestId("chat-image-reveal-canvas")).toBeNull();
    expect(chatSkeletonScheduler.activeCardCount).toBe(0);
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);
  });
});

const TINY_PNG_URL =
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg==";

function makeLocalImageAttachment(index: number): ChatAttachment {
  return {
    blockType: "image",
    fileName: `gen-${index + 1}.png`,
    localFileRef: `lfi1_${String(index).repeat(43).slice(0, 43)}`,
    mimeType: "image/png",
    size: 67,
  };
}

describe("MessageAttachments live reveal edge cases (P1-A, P1-B, P2-C)", () => {
  it("P1-A: renders fill normal-map skeleton in both placeholder and progressive loading slots while blobs fetch", async () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    uninstallClock = installUiClock(clock);
    const core = createScriptedCore();

    // 1. Single image still fetching -> placeholder card renders fill skeleton (no gray flash).
    let resolveFirst!: (value: LocalFilePreview | undefined) => void;
    const singlePreview = vi.fn(
      () =>
        new Promise<LocalFilePreview | undefined>((resolve) => {
          resolveFirst = resolve;
        })
    );
    const { container: singleContainer, unmount: unmountSingle } = render(
      core.wrap(
        <ChatImageRevealContext.Provider
          value={{
            revealMessageIds: new Set(["msg_p1a_single"]),
            markRevealed: vi.fn(),
          }}
        >
          <MessageAttachments
            attachments={[makeLocalImageAttachment(0)]}
            fromAgent
            messageId="msg_p1a_single"
            onPreviewLocalFile={singlePreview}
            section="all"
          />
        </ChatImageRevealContext.Provider>
      )
    );
    const placeholderFill = singleContainer.querySelector(
      '[data-comma-image-group-placeholder] [data-testid="chat-image-generating-card"][data-fill="true"]'
    );
    expect(placeholderFill).not.toBeNull();
    resolveFirst(undefined);
    unmountSingle();

    // 2. Two images: #0 ready, #1 still loading -> loading slot in ChatPanelImageGroup renders fill skeleton.
    let resolveSecond!: (value: LocalFilePreview | undefined) => void;
    const multiPreview = vi.fn((ref: ChatImagePreviewRef) => {
      if (typeof ref === "string" && ref.startsWith("lfi1_0")) {
        return Promise.resolve({ url: TINY_PNG_URL, release: vi.fn() });
      }
      return new Promise<LocalFilePreview | undefined>((resolve) => {
        resolveSecond = resolve;
      });
    });
    const { container: multiContainer } = render(
      core.wrap(
        <ChatImageRevealContext.Provider
          value={{
            revealMessageIds: new Set(["msg_p1a_multi"]),
            markRevealed: vi.fn(),
          }}
        >
          <MessageAttachments
            attachments={[makeLocalImageAttachment(0), makeLocalImageAttachment(1)]}
            fromAgent
            messageId="msg_p1a_multi"
            onPreviewLocalFile={multiPreview}
            section="all"
          />
        </ChatImageRevealContext.Provider>
      )
    );

    await screen.findByRole("img", { name: "gen-1.png" });
    const loadingCardFill = multiContainer.querySelector(
      '.chat-panel-image-group-card[data-loading="true"] [data-testid="chat-image-generating-card"][data-fill="true"]'
    );
    expect(loadingCardFill).not.toBeNull();
    expect(screen.getAllByTestId("chat-image-reveal-canvas")).toHaveLength(1);
    resolveSecond(undefined);
  });

  it("P1-B: aligns position-based imageIds with non-image leading attachments and marks revealed when late sibling fails", async () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    uninstallClock = installUiClock(clock);
    const core = createScriptedCore();
    const markRevealed = vi.fn();

    let resolveSecond!: (value: LocalFilePreview | undefined) => void;
    const preview = vi.fn((ref: ChatImagePreviewRef) => {
      if (typeof ref === "string" && ref.startsWith("lfi1_0")) {
        return Promise.resolve({ url: TINY_PNG_URL, release: vi.fn() });
      }
      return new Promise<LocalFilePreview | undefined>((resolve) => {
        resolveSecond = resolve;
      });
    });

    const mixedAttachments: ChatAttachment[] = [
      {
        blockType: "file",
        fileName: "notes.pdf",
        mimeType: "application/pdf",
        size: 1024,
      },
      makeLocalImageAttachment(0),
      makeLocalImageAttachment(1),
    ];

    render(
      core.wrap(
        <ChatImageRevealContext.Provider
          value={{
            revealMessageIds: new Set(["msg_p1b"]),
            markRevealed,
          }}
        >
          <MessageAttachments
            attachments={mixedAttachments}
            fromAgent
            messageId="msg_p1b"
            onPreviewLocalFile={preview}
            section="all"
          />
        </ChatImageRevealContext.Provider>
      )
    );

    const img = await screen.findByRole("img", { name: "gen-1.png" });
    fireEvent.load(img);
    act(() => {
      clock.advance(REVEAL_ANIM_DURATION_MS + 32);
    });
    // Image 1 finished revealing, but image 2 is still pending so group is not settled yet.
    expect(markRevealed).not.toHaveBeenCalled();

    // Now image 2 settles as unavailable -> imageGroupSettled flips true -> effect must call markRevealed!
    await act(async () => {
      resolveSecond(undefined);
      await Promise.resolve();
    });
    expect(markRevealed).toHaveBeenCalledWith("msg_p1b");
  });

  it("P2-C: reveals only visible cards in a >3 collapsed stack and marks revealed without replaying on later expand", async () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    uninstallClock = installUiClock(clock);
    const core = createScriptedCore();
    const markRevealedSpy = vi.fn();

    const preview = vi.fn(async () => ({ url: TINY_PNG_URL, release: vi.fn() }));
    const fiveImages = Array.from({ length: 5 }, (_, i) => makeLocalImageAttachment(i));

    function StatefulRevealWrapper() {
      const [revealIds, setRevealIds] = useState<ReadonlySet<string>>(
        () => new Set(["msg_p2c"])
      );
      return (
        <ChatImageRevealContext.Provider
          value={{
            revealMessageIds: revealIds,
            markRevealed: (id) => {
              markRevealedSpy(id);
              setRevealIds((prev) => {
                const next = new Set(prev);
                next.delete(id);
                return next;
              });
            },
          }}
        >
          <MessageAttachments
            attachments={fiveImages}
            fromAgent
            messageId="msg_p2c"
            onPreviewLocalFile={preview}
            section="all"
          />
        </ChatImageRevealContext.Provider>
      );
    }

    const { container } = render(core.wrap(<StatefulRevealWrapper />));

    await screen.findByRole("img", { name: "gen-1.png" });
    // Collapsed 5-image stack paints 3 visible cards (0, r1, r2), so exactly 3 reveal overlays mount.
    expect(screen.getAllByTestId("chat-image-reveal-canvas")).toHaveLength(3);

    const visibleImgs = container.querySelectorAll("img");
    expect(visibleImgs).toHaveLength(3);
    for (const img of visibleImgs) {
      fireEvent.load(img);
    }

    act(() => {
      clock.advance(REVEAL_ANIM_DURATION_MS + 32);
    });

    expect(markRevealedSpy).toHaveBeenCalledWith("msg_p2c");
    expect(screen.queryByTestId("chat-image-reveal-canvas")).toBeNull();
    expect(chatSkeletonScheduler.activeCardCount).toBe(0);
    expect(chatSkeletonScheduler.isLoopScheduled).toBe(false);

    // Expanding the stack later must show all 5 images with 0 replayed reveal overlays.
    fireEvent.click(screen.getByRole("button", { name: "5 Images" }));
    expect(container.querySelectorAll("img")).toHaveLength(5);
    expect(screen.queryByTestId("chat-image-reveal-canvas")).toBeNull();
  });

  it("P1-11: tracks parallel multi-worker image.generate keys independently so M1 reveals while Worker B keeps skeleton alive until M2 arrives", () => {
    const workerA: ChatParticipantStatus = {
      participantId: "worker_a",
      state: "active",
      toolName: "image.generate",
    } as ChatParticipantStatus;
    const workerB: ChatParticipantStatus = {
      participantId: "worker_b",
      state: "active",
      toolName: "image.generate",
    } as ChatParticipantStatus;

    expect(
      getActiveImageGeneratorKeys(undefined, undefined, [workerA, workerB])
    ).toEqual(["worker_a", "worker_b"]);
    expect(
      getActiveImageGeneratorKeys(activeImageGenActivity, undefined, undefined)
    ).toEqual([PRIMARY_IMAGE_GENERATOR_KEY]);

    const hist = makeAssistantMessage("m_hist_mw", true);
    let st = createChatImageGenerationState("conv_mw");

    // Both Worker A and Worker B start generating
    st = advanceChatImageGenerationState(st, {
      conversationKey: "conv_mw",
      messages: [hist],
      isGenerating: true,
      activeGeneratorKeys: ["worker_a", "worker_b"],
      isTurnActive: true,
    });
    expect(st.awaitingImage).toBe(true);
    expect(st.arrivedThisRun).toBe(false);

    // Worker A finishes and delivers M1 while Worker B is still active
    const m1 = {
      ...makeAssistantMessage("m_worker_a", true),
      actorId: "worker_a",
    } as ChatMessage;
    st = advanceChatImageGenerationState(st, {
      conversationKey: "conv_mw",
      messages: [hist, m1],
      isGenerating: true,
      activeGeneratorKeys: ["worker_b"],
      isTurnActive: true,
    });
    expect(st.revealMessageIds.has("m_worker_a")).toBe(true);
    expect(st.deliveredGeneratorKeys.has("worker_a")).toBe(true);
    // Worker B is still active and undelivered -> keep awaitingImage & skeleton visible!
    expect(st.awaitingImage).toBe(true);
    expect(st.arrivedThisRun).toBe(false);

    // Worker B finishes and delivers M2 -> M2 also enters revealMessageIds and skeleton hides
    const m2 = {
      ...makeAssistantMessage("m_worker_b", true),
      actorId: "worker_b",
    } as ChatMessage;
    st = advanceChatImageGenerationState(st, {
      conversationKey: "conv_mw",
      messages: [hist, m1, m2],
      isGenerating: false,
      activeGeneratorKeys: [],
      isTurnActive: false,
    });
    expect(st.revealMessageIds.has("m_worker_a")).toBe(true);
    expect(st.revealMessageIds.has("m_worker_b")).toBe(true);
    expect(st.awaitingImage).toBe(false);

    // Race check: Worker A exits activeGeneratorKeys BEFORE M1 arrives (and M1 has no actorId) ->
    // M1 must be attributed to exited Worker A, NEVER marking still-active Worker B as delivered!
    let race = createChatImageGenerationState("conv_mw_race");
    race = advanceChatImageGenerationState(race, {
      conversationKey: "conv_mw_race",
      messages: [hist],
      isGenerating: true,
      activeGeneratorKeys: ["worker_a", "worker_b"],
      isTurnActive: true,
    });
    // Frame 2: worker_a exits activeGeneratorKeys before M1 lands
    race = advanceChatImageGenerationState(race, {
      conversationKey: "conv_mw_race",
      messages: [hist],
      isGenerating: true,
      activeGeneratorKeys: ["worker_b"],
      isTurnActive: true,
    });
    expect(race.awaitingImage).toBe(true);
    expect(race.arrivedThisRun).toBe(false);
    // Frame 3: M1 arrives with NO actorId while worker_b is still running
    const m1NoActor = makeAssistantMessage("m_race_1", true);
    race = advanceChatImageGenerationState(race, {
      conversationKey: "conv_mw_race",
      messages: [hist, m1NoActor],
      isGenerating: true,
      activeGeneratorKeys: ["worker_b"],
      isTurnActive: true,
    });
    expect(race.revealMessageIds.has("m_race_1")).toBe(true);
    expect(race.deliveredGeneratorKeys.has("worker_a")).toBe(true);
    expect(race.deliveredGeneratorKeys.has("worker_b")).toBe(false);
    expect(race.awaitingImage).toBe(true);
    expect(race.arrivedThisRun).toBe(false);
    // Frame 4: M2 arrives from worker_b
    const m2NoActor = makeAssistantMessage("m_race_2", true);
    race = advanceChatImageGenerationState(race, {
      conversationKey: "conv_mw_race",
      messages: [hist, m1NoActor, m2NoActor],
      isGenerating: false,
      activeGeneratorKeys: [],
      isTurnActive: false,
    });
    expect(race.revealMessageIds.has("m_race_2")).toBe(true);
    expect(race.awaitingImage).toBe(false);
  });
});
