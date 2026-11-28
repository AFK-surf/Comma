import { afterEach, describe, expect, it } from "vitest";
import "../suggestionAcceptance.css";
import { animateSuggestionAcceptance } from "../suggestionAcceptanceMotion";

afterEach(() => {
  document.body.replaceChildren();
});

function mountComposerLayout(text: string) {
  const root = document.createElement("div");
  Object.assign(root.style, {
    display: "flex",
    flexDirection: "column",
    height: "260px",
    width: "480px",
  });

  // Sibling transcript scrollport with a removable chip tail at the bottom.
  const transcript = document.createElement("div");
  Object.assign(transcript.style, {
    flex: "1 1 auto",
    overflowY: "auto",
  });
  const messages = document.createElement("div");
  messages.style.height = "600px";
  const chips = document.createElement("div");
  chips.style.height = "48px";
  transcript.append(messages, chips);

  // Ancestor scroll container wrapping the composer host + editor.
  const composerAncestor = document.createElement("div");
  Object.assign(composerAncestor.style, {
    height: "90px",
    overflowY: "auto",
  });
  const host = document.createElement("div");
  Object.assign(host.style, {
    position: "relative",
    minHeight: "140px",
    padding: "8px 12px",
  });
  const editor = document.createElement("div");
  editor.setAttribute("contenteditable", "true");
  editor.setAttribute("role", "textbox");
  Object.assign(editor.style, {
    font: "14px/20px sans-serif",
    color: "rgb(17, 24, 39)",
    outline: "none",
    whiteSpace: "pre-wrap",
    overflowY: "auto",
    maxHeight: "48px",
  });
  editor.style.setProperty("--color-bg-brand-solid", "#205bff");
  editor.style.setProperty("--color-brand-200", "#bfdbfe");
  editor.textContent = text;

  host.append(editor);
  composerAncestor.append(host);
  root.append(transcript, composerAncestor);
  document.body.append(root);

  editor.focus();

  return { chips, composerAncestor, editor, host, transcript };
}

function nextTask(): Promise<void> {
  return new Promise((resolve) => {
    const channel = new MessageChannel();
    channel.port1.addEventListener(
      "message",
      () => {
        channel.port1.close();
        channel.port2.close();
        resolve();
      },
      { once: true }
    );
    channel.port1.start();
    channel.port2.postMessage(undefined);
  });
}

function waitForOverlay(host: HTMLElement): Promise<HTMLElement> {
  const existing = host.querySelector<HTMLElement>(".comma-suggestion-acceptance");
  if (existing) return Promise.resolve(existing);
  return new Promise((resolve) => {
    const observer = new MutationObserver(() => {
      const overlay = host.querySelector<HTMLElement>(".comma-suggestion-acceptance");
      if (overlay) {
        observer.disconnect();
        resolve(overlay);
      }
    });
    observer.observe(host, { childList: true, subtree: true });
  });
}

function waitForShimmer(editor: HTMLElement): Promise<void> {
  if (editor.dataset.suggestionShimmer === "true") return Promise.resolve();
  return new Promise((resolve) => {
    const observer = new MutationObserver(() => {
      if (editor.dataset.suggestionShimmer === "true") {
        observer.disconnect();
        resolve();
      }
    });
    observer.observe(editor, {
      attributes: true,
      attributeFilter: ["data-suggestion-shimmer"],
    });
  });
}

function waitForScroll(target: HTMLElement, trigger: () => void): Promise<void> {
  return new Promise((resolve) => {
    target.addEventListener(
      "scroll",
      () => {
        // A fresh task observes the DOM after every capture-phase scroll listener
        // on document has finished running.
        void nextTask().then(resolve);
      },
      { once: true }
    );
    trigger();
  });
}

describe("animateSuggestionAcceptance scroll scoping", () => {
  it("keeps the glyph wave alive when a sibling transcript viewport scrolls", async () => {
    const { chips, editor, host, transcript } =
      mountComposerLayout("请检查修改并补充测试。");
    await waitForScroll(transcript, () => {
      transcript.scrollTop = transcript.scrollHeight;
    });

    const stop = animateSuggestionAcceptance(editor);
    try {
      const overlay = await waitForOverlay(host);
      const animations = overlay.getAnimations({ subtree: true });
      animations.forEach((animation) => animation.pause());

      // Removing the suggestion chips shrinks the sibling viewport and clamps scrollTop.
      await waitForScroll(transcript, () => {
        chips.remove();
      });

      expect(overlay.isConnected).toBe(true);
      expect(editor.dataset.suggestionAccepting).toBe("true");
      expect(animations.length).toBeGreaterThan(0);
      expect(animations.map((animation) => animation.playState)).toEqual(
        animations.map(() => "paused")
      );
    } finally {
      stop();
    }
  });

  it("keeps the shimmer sweep alive when a sibling transcript viewport scrolls", async () => {
    const { chips, editor, transcript } = mountComposerLayout(
      "Review every change in this pull request, add the missing parser tests, and summarize the remaining release risks before Friday."
    );
    await waitForScroll(transcript, () => {
      transcript.scrollTop = transcript.scrollHeight;
    });

    const stop = animateSuggestionAcceptance(editor);
    try {
      await waitForShimmer(editor);
      const animations = editor.getAnimations();
      animations.forEach((animation) => animation.pause());

      await waitForScroll(transcript, () => {
        chips.remove();
      });

      expect(editor.dataset.suggestionShimmer).toBe("true");
      expect(animations.length).toBeGreaterThan(0);
      expect(animations.map((animation) => animation.playState)).toEqual(
        animations.map(() => "paused")
      );
    } finally {
      stop();
    }
  });

  it("cancels the wave when the editor itself or an ancestor scrolls", async () => {
    const { composerAncestor, editor, host } =
      mountComposerLayout("请检查修改并补充测试。");

    // 1. Editor scroll cancels immediately.
    const stopFirst = animateSuggestionAcceptance(editor);
    try {
      const overlay = await waitForOverlay(host);
      overlay
        .getAnimations({ subtree: true })
        .forEach((animation) => animation.pause());

      await waitForScroll(editor, () => {
        editor.dispatchEvent(new Event("scroll"));
      });

      expect(overlay.isConnected).toBe(false);
      expect(editor.dataset.suggestionAccepting).toBeUndefined();
    } finally {
      stopFirst();
    }

    // 2. Ancestor scroll container scrolling also cancels immediately.
    const stopSecond = animateSuggestionAcceptance(editor);
    try {
      const overlay = await waitForOverlay(host);
      overlay
        .getAnimations({ subtree: true })
        .forEach((animation) => animation.pause());

      await waitForScroll(composerAncestor, () => {
        composerAncestor.scrollTop = 24;
      });

      expect(overlay.isConnected).toBe(false);
      expect(editor.dataset.suggestionAccepting).toBeUndefined();
    } finally {
      stopSecond();
    }
  });
});
