import { describe, expect, it } from "vitest";

import {
  ContextTracker,
  hardVeto,
  hasFileIntent,
  hasNegativeIntent,
  redactOutboundText,
  scopeKey,
  stableTextDelayMs,
  windowExcluded,
} from "../scope-and-veto";
import { focus } from "./fakes";

const calm = { locked: false, sessionActive: true, screenSharing: false };
const noBlocks = { blockedAppBundleIds: [], blockedWindowPatterns: [] };

describe("hardVeto", () => {
  it("passes a plain chat draft", () => {
    expect(hardVeto(focus("把截图发你"), calm, noBlocks)).toBeNull();
  });

  it("drops password fields, password managers, private windows and user blocks", () => {
    expect(hardVeto(focus("x", { subrole: "AXSecureTextField" }), calm, noBlocks)).toBe(
      "secure_field"
    );
    expect(
      hardVeto(focus("x", { bundleId: "com.1password.1password" }), calm, noBlocks)
    ).toBe("blocked_app");
    expect(hardVeto(focus("x", { title: "New Incognito Tab" }), calm, noBlocks)).toBe(
      "private_window"
    );
    expect(
      hardVeto(focus("x", { title: "Payroll – Finance" }), calm, {
        blockedAppBundleIds: [],
        blockedWindowPatterns: ["payroll"],
      })
    ).toBe("user_blocked_window");
    expect(
      hardVeto(focus("x"), calm, {
        blockedAppBundleIds: ["com.tinyspeck.slackmacgap"],
        blockedWindowPatterns: [],
      })
    ).toBe("user_blocked_app");
  });

  it("drops locked screens, screen sharing, full screen, composing IME and non-chat fields", () => {
    expect(hardVeto(focus("x"), { ...calm, locked: true }, noBlocks)).toBe(
      "screen_locked"
    );
    expect(hardVeto(focus("x"), { ...calm, screenSharing: true }, noBlocks)).toBe(
      "screen_sharing"
    );
    expect(hardVeto(focus("x", { fullscreen: true }), calm, noBlocks)).toBe(
      "fullscreen"
    );
    expect(hardVeto(focus("jie tu", { markedTextLength: 6 }), calm, noBlocks)).toBe(
      "ime_composing"
    );
    expect(
      hardVeto(focus("ls", { bundleId: "com.apple.Terminal" }), calm, noBlocks)
    ).toBe("app_not_allowlisted");
    expect(hardVeto(focus("q", { subrole: "AXSearchField" }), calm, noBlocks)).toBe(
      "non_chat_field"
    );
    expect(hardVeto(focus("x", { editable: false }), calm, noBlocks)).toBe(
      "not_editable"
    );
    expect(hardVeto(focus("", { veto: "unknown_privacy" }), calm, noBlocks)).toBe(
      "unknown_privacy"
    );
  });

  it("default-denies unrelated apps and every browser, and tall canvases outside mail", () => {
    // Unlisted apps (Finder, Raycast) never get cards.
    expect(
      hardVeto(focus("report.pdf", { bundleId: "com.apple.finder" }), calm, noBlocks)
    ).toBe("app_not_allowlisted");
    expect(
      hardVeto(focus("report.pdf", { bundleId: "com.raycast.macos" }), calm, noBlocks)
    ).toBe("app_not_allowlisted");
    // PR 1 reads no browser: GitHub's file editor (a 700×450 text area) and a web mail composer alike.
    for (const pageOrigin of ["https://github.com", "https://mail.google.com", null])
      expect(
        hardVeto(
          focus("attach report.pdf", {
            bundleId: "com.google.Chrome",
            title: "Edit file · GitHub",
            pageOrigin,
            frame: { x: 240, y: 200, width: 700, height: 450 },
          }),
          calm,
          noBlocks
        )
      ).toBe("app_not_allowlisted");
    // A tall box is a canvas in a chat app, a message body in mail.
    const tall = { x: 240, y: 200, width: 700, height: 450 };
    expect(hardVeto(focus("report.pdf", { frame: tall }), calm, noBlocks)).toBe(
      "canvas_not_composer"
    );
    expect(
      hardVeto(
        focus("report.pdf", { bundleId: "com.apple.mail", frame: tall }),
        calm,
        noBlocks
      )
    ).toBeNull();
    // Top-bar search box or tiny rename field inside an allowlisted app is blocked.
    expect(
      hardVeto(
        focus("report.pdf", {
          bundleId: "com.tinyspeck.slackmacgap",
          frame: { x: 220, y: 24, width: 320, height: 28 },
        }),
        calm,
        noBlocks
      )
    ).toBe("chrome_or_tiny_field");
    expect(
      hardVeto(
        focus("report.pdf", {
          bundleId: "com.tinyspeck.slackmacgap",
          frame: { x: 220, y: 500, width: 90, height: 24 },
        }),
        calm,
        noBlocks
      )
    ).toBe("chrome_or_tiny_field");
    // AXComboBox is rejected outright.
    expect(hardVeto(focus("report.pdf", { role: "AXComboBox" }), calm, noBlocks)).toBe(
      "not_editable"
    );
  });

  it("never mistakes URLs or bare domains for shareable files", () => {
    expect(hasFileIntent("github.com")).toBe(false);
    expect(hasFileIntent("https://notion.so/acme/spec")).toBe(false);
    expect(hasFileIntent("www.google.com")).toBe(false);
    expect(hasFileIntent("把 Q4-review.pdf 发你")).toBe(true);
  });
});

describe("scope", () => {
  it("separates two tabs with the same title and frame by window, and bumps on a cleared box", () => {
    const tracker = new ContextTracker();
    tracker.observe(focus("发 PDF", { windowId: 1 }));
    const first = tracker.epoch;
    expect(tracker.observe(focus("发 PDF 给你", { windowId: 1 }))).toBe(false);
    expect(tracker.observe(focus("发 PDF 给你", { windowId: 2 }))).toBe(true);
    expect(scopeKey(focus("a", { windowId: 1 }), 0, first)).not.toBe(
      scopeKey(focus("a", { windowId: 2 }), 0, first)
    );
    const beforeClear = tracker.epoch;
    expect(tracker.observe(focus("", { windowId: 2 }))).toBe(true);
    expect(tracker.epoch).toBe(beforeClear + 1);
  });

  it("keeps the scope through an unread counter in the title", () => {
    expect(scopeKey(focus("a", { title: "(3) Grace - Slack" }), 0, 1)).toBe(
      scopeKey(focus("a", { title: "Grace - Slack" }), 0, 1)
    );
  });

  it("tells two inputs of one window and title apart, but keeps a box that grows", () => {
    const tracker = new ContextTracker();
    tracker.observe(focus("发 PDF", { elementHash: 1 }));
    expect(tracker.observe(focus("发 PDF", { elementHash: 2 }))).toBe(true);
    expect(
      tracker.observe(focus("发 PDF", { elementHash: 2, focusChangeEpoch: 9 }))
    ).toBe(true);
    expect(
      tracker.observe(
        focus("发 PDF\n给你", {
          elementHash: 2,
          focusChangeEpoch: 9,
          frame: { x: 300, y: 676, width: 800, height: 64 },
        })
      )
    ).toBe(false);
  });

  it("waits longer for CJK input that does not expose marked text", () => {
    expect(stableTextDelayMs(focus("a"))).toBe(250);
    expect(stableTextDelayMs(focus("a", { cjk: true, markedTextLength: null }))).toBe(
      600
    );
    expect(stableTextDelayMs(focus("a", { cjk: true, markedTextLength: 0 }))).toBe(250);
  });
});

describe("outbound text", () => {
  it("takes back the wish to send or attach in either language, including mixed exclusion clauses", () => {
    expect(hasNegativeIntent("发 PDF，算了")).toBe(true);
    expect(hasNegativeIntent("不要发 PDF")).toBe(true);
    expect(hasNegativeIntent("不要附 red.pdf")).toBe(true);
    expect(hasNegativeIntent("不要把 red.pdf 发给我")).toBe(true);
    expect(hasNegativeIntent("不能把 red.pdf 发给我")).toBe(true);
    expect(hasNegativeIntent("不能发 red.pdf")).toBe(true);
    expect(hasNegativeIntent("别把 red.pdf 发过去")).toBe(true);
    expect(hasNegativeIntent("先不传这个截图了")).toBe(true);
    expect(hasNegativeIntent("never mind, I'll do it later")).toBe(true);
    expect(hasNegativeIntent("Please do not attach red.pdf")).toBe(true);
    expect(hasNegativeIntent("Please don’t attach red.pdf")).toBe(true);
    expect(hasNegativeIntent("Please dont attach red.pdf")).toBe(true);
    expect(hasNegativeIntent("Please do not open red.pdf")).toBe(true);
    expect(hasNegativeIntent("Please don't upload screenshot.png")).toBe(true);
    expect(hasNegativeIntent("No need to attach the pdf")).toBe(true);
    expect(hasNegativeIntent("No red.pdf please")).toBe(true);
    expect(hasNegativeIntent("Please attach “blue.pdf”, not “red.pdf”")).toBe(true);
    expect(hasNegativeIntent("Please attach blue.pdf, not red.pdf")).toBe(true);
    expect(hasNegativeIntent("Please send blue.pdf instead of red.pdf")).toBe(true);
    expect(hasNegativeIntent("请发“blue.pdf”，不是“red.pdf”")).toBe(true);
    // Ambiguous negation scope fails closed rather than guessing which clause is negated.
    expect(
      hasNegativeIntent("Sorry I did not see it earlier, please attach blue.pdf")
    ).toBe(true);
    expect(hasNegativeIntent("发一下 PDF")).toBe(false);
    expect(hasNegativeIntent("Please attach blue.pdf")).toBe(false);
    expect(hasNegativeIntent("Please attach Notes.pdf")).toBe(false);
    expect(hasNegativeIntent("Thanks, no rush, please attach blue.pdf")).toBe(false);
    expect(hasNegativeIntent("这份特别重要，发给别人看 Q4 Review.pdf")).toBe(false);
  });

  it("redacts addresses, numbers and secrets and keeps at most 500 characters", () => {
    const redacted = redactOutboundText(
      "mail lin@example.com call +86 138 0013 8000 key sk-proj-abcdefghijklmnopqrstuvwx"
    );
    expect(redacted).toBe("mail [email] call [phone] key [secret]");
    expect([...redactOutboundText("字".repeat(600))]).toHaveLength(500);
  });
});

describe("window exclusions", () => {
  it("match the window title of the apps lane F reads", () => {
    const settings = { blockedAppBundleIds: [], blockedWindowPatterns: ["payroll"] };
    expect(hardVeto(focus("x", { title: "Payroll – Finance" }), calm, settings)).toBe(
      "user_blocked_window"
    );
    expect(windowExcluded("payroll", "Grace Hopper (DM) - Slack")).toBe(false);
  });
});
