import { describe, expect, it } from "vitest";

import {
  allowsFullscreenFocus,
  anchorVetoed,
  ContextTracker,
  decodeAndValidateDocPath,
  hardVeto,
  hasHardRefusal,
  hasResidualSecret,
  hasSendOrFileCue,
  isAllowedBrowserDocOrigin,
  laneFEntry,
  redactOutboundText,
  redactOutboundTextSafe,
  redactSensitiveTextSafe,
  scopeKey,
  siteMuteCovers,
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

  // Apple Mail and Apple Notes may use a WebKit AXWebArea composer; other apps and browsers never do.
  it("takes a web area as the composer of mail apps and Apple Notes only", () => {
    const body = {
      role: "AXWebArea",
      frame: { x: 0, y: 200, width: 700, height: 500 },
    };
    for (const bundleId of ["com.apple.mail", "com.apple.Notes"]) {
      expect(
        hardVeto(
          focus("请把 Q4 Review.pdf 发你", {
            ...body,
            bundleId,
            title: "New Message",
          }),
          calm,
          noBlocks
        )
      ).toBeNull();
    }
    expect(hardVeto(focus("x", body), calm, noBlocks)).toBe("not_editable");
    expect(
      hardVeto(focus("x", { ...body, bundleId: "com.google.Chrome" }), calm, noBlocks)
    ).toBe("not_editable");
    // A message being read: the sensor says it cannot be edited, and Main never takes it as a composer.
    expect(
      hardVeto(
        focus("x", { ...body, editable: false, bundleId: "com.apple.mail" }),
        calm,
        noBlocks
      )
    ).toBe("not_editable");
  });

  it("drops password fields, password managers, Comma's own apps, private windows and user blocks", () => {
    expect(hardVeto(focus("x", { subrole: "AXSecureTextField" }), calm, noBlocks)).toBe(
      "secure_field"
    );
    expect(
      hardVeto(focus("x", { bundleId: "com.1password.1password" }), calm, noBlocks)
    ).toBe("blocked_app");
    expect(
      hardVeto(focus("x", { bundleId: "com.apple.Passwords" }), calm, noBlocks)
    ).toBe("blocked_app");
    expect(
      anchorVetoed(focus("x", { bundleId: "com.apple.Passwords" }), calm, noBlocks)
    ).toBe(true);
    expect(
      hardVeto(focus("x", { bundleId: "com.apple.Settings" }), calm, noBlocks)
    ).toBe("blocked_app");
    expect(
      hardVeto(focus("x", { bundleId: "surf.comma.desktop" }), calm, noBlocks)
    ).toBe("blocked_app");
    expect(
      anchorVetoed(focus("x", { bundleId: "surf.comma.desktop" }), calm, noBlocks)
    ).toBe(true);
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
    expect(
      hardVeto(
        focus("x", { bundleId: "com.apple.QuickTimePlayerX", fullscreen: true }),
        calm,
        noBlocks
      )
    ).toBe("fullscreen");
    expect(
      hardVeto(
        focus("x", {
          bundleId: "com.google.Chrome",
          role: "AXTextArea",
          fullscreen: true,
        }),
        calm,
        noBlocks
      )
    ).toBe("fullscreen");
    expect(
      anchorVetoed(
        focus("x", { bundleId: "com.apple.QuickTimePlayerX", fullscreen: true }),
        calm,
        noBlocks
      )
    ).toBe(true);
    for (const bundleId of [
      "com.tinyspeck.slackmacgap",
      "com.tencent.xinWeChat",
      "org.telegram.desktop",
      "com.microsoft.teams2",
      "org.whispersystems.signal-desktop",
      "com.tencent.qq",
      "com.alibaba.DingTalkMac",
      "com.apple.Notes",
      "notion.id",
      "md.obsidian",
    ]) {
      expect(
        hardVeto(focus("x", { bundleId, fullscreen: true }), calm, noBlocks),
        bundleId
      ).toBeNull();
      expect(
        anchorVetoed(focus("x", { bundleId, fullscreen: true }), calm, noBlocks),
        bundleId
      ).toBe(false);
    }
    expect(hardVeto(focus("jie tu", { markedTextLength: 6 }), calm, noBlocks)).toBe(
      "ime_composing"
    );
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

  it("allows general apps, tall editors and browser AXTextArea while blocking single-line browser fields and chrome", () => {
    const tall = { x: 240, y: 200, width: 700, height: 450 };
    // Non-blocked general apps (Notes, Notion, Obsidian) and tall editors pass.
    for (const bundleId of ["com.apple.Notes", "notion.id", "md.obsidian"]) {
      expect(
        hardVeto(focus("report.pdf", { bundleId, frame: tall }), calm, noBlocks)
      ).toBeNull();
    }
    // Browsers allow multiline AXTextArea composers, but reject single-line AXTextField inputs.
    for (const pageOrigin of ["https://github.com", "https://mail.google.com", null]) {
      expect(
        hardVeto(
          focus("attach report.pdf", {
            bundleId: "com.google.Chrome",
            role: "AXTextArea",
            title: "Edit file · GitHub",
            pageOrigin,
            frame: tall,
          }),
          calm,
          noBlocks
        )
      ).toBeNull();
      expect(
        hardVeto(
          focus("attach report.pdf", {
            bundleId: "com.google.Chrome",
            role: "AXTextField",
            title: "Sign in",
            pageOrigin,
            frame: { x: 240, y: 200, width: 320, height: 32 },
          }),
          calm,
          noBlocks
        )
      ).toBe("non_chat_field");
    }
    // Top-bar search box or tiny rename field is still blocked.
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
    // Tall multiline AXTextArea near top of window (e.g. macOS Notes.app: window.y=38, element.y=86, h=680) is allowed.
    const notesFocus = focus("我想开发一个 app", {
      bundleId: "com.apple.Notes",
      role: "AXTextArea",
      frame: { x: 260, y: 86, width: 700, height: 680 },
    });
    notesFocus.window = {
      ...notesFocus.window!,
      frame: { x: 0, y: 38, width: 1000, height: 800 },
    };
    expect(hardVeto(notesFocus, calm, noBlocks)).toBeNull();

    // Short top-bar AXTextArea (< 100pt) is still vetoed as chrome.
    const shortTopArea = focus("search", {
      bundleId: "com.apple.Notes",
      role: "AXTextArea",
      frame: { x: 260, y: 86, width: 320, height: 32 },
    });
    shortTopArea.window = {
      ...shortTopArea.window!,
      frame: { x: 0, y: 38, width: 1000, height: 800 },
    };
    expect(hardVeto(shortTopArea, calm, noBlocks)).toBe("chrome_or_tiny_field");

    // Tall allowlisted AXWebArea near top of window (e.g. Apple Notes / Mail below 52pt toolbar) is allowed;
    // short AXWebArea (< 100pt) at top is still vetoed as chrome.
    for (const bundleId of ["com.apple.Notes", "com.apple.mail"]) {
      const tallWebArea = focus("请把 Q4 Review.pdf 发你", {
        bundleId,
        role: "AXWebArea",
        frame: { x: 260, y: 90, width: 700, height: 680 },
      });
      tallWebArea.window = {
        ...tallWebArea.window!,
        frame: { x: 0, y: 38, width: 1000, height: 800 },
      };
      expect(hardVeto(tallWebArea, calm, noBlocks), bundleId).toBeNull();

      const shortWebArea = focus("x", {
        bundleId,
        role: "AXWebArea",
        frame: { x: 260, y: 90, width: 320, height: 48 },
      });
      shortWebArea.window = {
        ...shortWebArea.window!,
        frame: { x: 0, y: 38, width: 1000, height: 800 },
      };
      expect(hardVeto(shortWebArea, calm, noBlocks), bundleId).toBe(
        "chrome_or_tiny_field"
      );
    }

    // AXComboBox is rejected outright.
    expect(hardVeto(focus("report.pdf", { role: "AXComboBox" }), calm, noBlocks)).toBe(
      "not_editable"
    );

    // Browser doc origin allowlist requires credential-free HTTPS, and Feishu/Lark requires doc path prefixes.
    expect(isAllowedBrowserDocOrigin("https://notion.so")).toBe(true);
    expect(isAllowedBrowserDocOrigin("https://www.notion.so")).toBe(true);
    expect(isAllowedBrowserDocOrigin("https://docs.google.com")).toBe(true);
    expect(
      isAllowedBrowserDocOrigin(
        "https://acme.feishu.cn",
        "https://acme.feishu.cn/docx/abc123"
      )
    ).toBe(true);
    expect(
      isAllowedBrowserDocOrigin(
        "https://acme.larksuite.com",
        "https://acme.larksuite.com/wiki/xyz"
      )
    ).toBe(true);
    expect(isAllowedBrowserDocOrigin("https://acme.feishu.cn")).toBe(false);
    expect(
      isAllowedBrowserDocOrigin(
        "https://acme.feishu.cn",
        "https://acme.feishu.cn/messenger/chat/oc_1"
      )
    ).toBe(false);
    expect(
      isAllowedBrowserDocOrigin(
        "https://acme.feishu.cn",
        "https://acme.feishu.cn/mail/"
      )
    ).toBe(false);
    expect(isAllowedBrowserDocOrigin("http://notion.so")).toBe(false);
    expect(isAllowedBrowserDocOrigin("http://docs.google.com")).toBe(false);
    expect(isAllowedBrowserDocOrigin("https://user@notion.so")).toBe(false);
    expect(isAllowedBrowserDocOrigin("javascript://notion.so")).toBe(false);
    expect(isAllowedBrowserDocOrigin("https://bank.example.com")).toBe(false);

    // NB2: Notion AXWebArea stays vetoed for Lane F (no file card).
    const notionWebArea = focus("发你这个 PDF", {
      bundleId: "com.google.Chrome",
      role: "AXWebArea",
      pageOrigin: "https://www.notion.so",
    });
    expect(hardVeto(notionWebArea, calm, noBlocks)).toBe("not_editable");
  });

  it("never mistakes URLs or bare domains for shareable file cues", () => {
    expect(hasSendOrFileCue("github.com")).toBe(false);
    expect(hasSendOrFileCue("https://notion.so/acme/spec")).toBe(false);
    expect(hasSendOrFileCue("www.google.com")).toBe(false);
    expect(hasSendOrFileCue("哈哈")).toBe(false);
    expect(hasSendOrFileCue("好的")).toBe(false);
    expect(hasSendOrFileCue("把 Q4-review.pdf 发你")).toBe(true);
    expect(hasSendOrFileCue("看下这个")).toBe(true);
    expect(hasSendOrFileCue("发你")).toBe(true);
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

  it("matchesIdentity recognizes same target without mutating epoch and rejects window or thread changes", () => {
    const tracker = new ContextTracker();
    const base = focus("发 PDF", { windowId: 1, title: "(2) Grace - Slack" });
    expect(tracker.matchesIdentity(base)).toBe(false);
    tracker.observe(base, "slack:T1/C1");
    const ep = tracker.epoch;
    expect(
      tracker.matchesIdentity(
        focus("", { windowId: 1, title: "Grace - Slack" }),
        "slack:T1/C1"
      )
    ).toBe(true);
    expect(
      tracker.matchesIdentity(
        focus("", { windowId: 2, title: "Grace - Slack" }),
        "slack:T1/C1"
      )
    ).toBe(false);
    expect(
      tracker.matchesIdentity(
        focus("", { windowId: 1, title: "Grace - Slack" }),
        "slack:T1/C2"
      )
    ).toBe(false);
    expect(tracker.epoch).toBe(ep);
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
      350
    );
    expect(stableTextDelayMs(focus("a", { cjk: true, markedTextLength: 0 }))).toBe(250);
  });
});

describe("outbound text", () => {
  it("gates length and hard refusals at laneFEntry", () => {
    expect(laneFEntry("a")).toEqual({ kind: "length" });
    expect(laneFEntry("字".repeat(501))).toEqual({ kind: "length" });
    expect(laneFEntry("先不发了，看下这个")).toEqual({ kind: "refused" });
    expect(laneFEntry("严禁发送这个文件")).toEqual({ kind: "refused" });
    expect(laneFEntry("严禁发送 “report.pdf”")).toEqual({ kind: "refused" });
    expect(laneFEntry("禁止发这个")).toEqual({ kind: "refused" });
    expect(laneFEntry("看下这个")).toEqual({ kind: "evaluate" });
  });

  it("stops a refusal, a deferral, a send already done or a hesitation of the send itself, whatever follows", () => {
    for (const text of [
      "不要把预算发给他",
      "不能把 red.pdf 发给我",
      "别把 red.pdf 发过去",
      "明天再发给你",
      "把预算发给你，等审批通过以后",
      "发过了",
      "发 PDF，算了",
      "Please don’t attach red.pdf",
      "Please do not open red.pdf",
      "sending Q4 doc, not sure if I should yet",
      "No red.pdf please",
      // A phrase of the list stops the text, whatever follows it.
      "Please do not send the Northstar attachment.",
      "Please do not send or share Northstar.",
      "Please do not send Northstar. The attachment is confidential.",
      "Do not send Northstar, nor share it.",
      "刚才发你的那个改了，再发一版",
      "already sent it, sending the new one",
    ])
      expect(hasHardRefusal(text), text).toBe(true);
    for (const text of [
      // The refusal is of something else.
      "我不想再改了先发你",
      "别忘了发给我",
      // Other negations are the ranker's to read.
      "把 Q4 的预算发你，不是上版那个",
      "还没呢，我只弄了第一部分，先发你？",
      "Please attach “blue.pdf”, not “red.pdf”",
    ])
      expect(hasHardRefusal(text), text).toBe(false);
  });

  it("redacts addresses, numbers and secrets and keeps at most 500 characters", () => {
    const redacted = redactOutboundText(
      "mail lin@example.com call +86 138 0013 8000 key sk-proj-abcdefghijklmnopqrstuvwx"
    );
    expect(redacted).toBe("mail [email] call [phone] key [secret]");
    expect([...redactOutboundText("字".repeat(600))]).toHaveLength(500);
  });

  it("redacts PEM private keys, URL sensitive params, extended cloud prefixes, and Luhn-valid cards", () => {
    const pem =
      "before -----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA1234\n-----END RSA PRIVATE KEY----- after";
    const pemRes = redactSensitiveTextSafe(pem);
    expect(pemRes).toEqual({
      ok: true,
      text: "before [secret] after",
      redactionsCount: 1,
    });

    const unterminatedPem = "leak -----BEGIN PRIVATE KEY-----\nabcdef123456";
    const unterminatedRes = redactSensitiveTextSafe(unterminatedPem);
    expect(unterminatedRes).toEqual({
      ok: true,
      text: "leak [secret]",
      redactionsCount: 1,
    });

    const pgpPem =
      "pgp -----BEGIN PGP PRIVATE KEY BLOCK-----\nVersion: GnuPG\n-----END PGP PRIVATE KEY BLOCK----- end";
    expect(redactSensitiveTextSafe(pgpPem)).toEqual({
      ok: true,
      text: "pgp [secret] end",
      redactionsCount: 1,
    });

    const url =
      "see https://example.com/cb?page=2&token=abc123&api_key=my_secret_key&code=oauth_code_123&X-Amz-Signature=deadbeef#sig=xyz789&tab=info";
    const urlRes = redactSensitiveTextSafe(url);
    expect(urlRes).toEqual({
      ok: true,
      text: "see https://example.com/cb?page=2&token=[secret]&api_key=[secret]&code=[secret]&X-Amz-Signature=[secret]#sig=[secret]&tab=info",
      redactionsCount: 5,
    });

    // Prefix `[secret]` (including double `]`) followed by leaked suffix must not bypass redaction or residual check
    for (const bypassUrl of [
      "https://example.com/?token=[secret]REAL_LEAK_123",
      "https://example.com/?token=[secret]]REALTOKEN",
    ]) {
      expect(hasResidualSecret(bypassUrl), bypassUrl).toBe(true);
      expect(redactSensitiveTextSafe(bypassUrl), bypassUrl).toEqual({
        ok: true,
        text: "https://example.com/?token=[secret]",
        redactionsCount: 1,
      });
    }

    // 500-char outbound truncation crossing `?token=[secret]` must trim cleanly and stay ok: true
    const boundaryText = `${"word ".repeat(96)}https://x.test/?token=rawsecret123`;
    const boundaryRes = redactOutboundTextSafe(boundaryText);
    expect(boundaryRes.ok).toBe(true);
    if (boundaryRes.ok) {
      expect([...boundaryRes.text].length).toBeGreaterThanOrEqual(470);
      expect([...boundaryRes.text].length).toBeLessThanOrEqual(500);
      expect(boundaryRes.text).not.toContain("rawsecret123");
      expect(hasResidualSecret(boundaryRes.text)).toBe(false);
    }

    const prefixes = [
      "glpat-abcdefghijkl1234",
      "npm_1234567890abcdef12",
      "AIzaSyA1234567890abcdefghijk",
      "ya29.a0AfH6SMBx1234567890",
      "hf_abcdefghijklmnopqrstuvwxyz",
      "whsec_1234567890abcdef+/==",
      "SG.abcdefghijklmnop.1234567890abcdef",
    ];
    for (const secret of prefixes) {
      const res = redactSensitiveTextSafe(`token ${secret} done`);
      expect(res, secret).toEqual({
        ok: true,
        text: "token [secret] done",
        redactionsCount: 1,
      });
    }

    // Luhn-valid card (4111-1111-1111-1111) -> [card]; non-Luhn order ID -> never [card]
    const cardRes = redactSensitiveTextSafe("pay with 4111-1111-1111-1111 today");
    expect(cardRes).toEqual({
      ok: true,
      text: "pay with [card] today",
      redactionsCount: 1,
    });
    const orderRes = redactSensitiveTextSafe("order 4111-1111-1111-1112");
    expect(orderRes.ok).toBe(true);
    if (orderRes.ok) {
      expect(orderRes.text).not.toContain("[card]");
    }

    // Plain text has 0 redactions
    expect(redactSensitiveTextSafe("ship the Q4 release notes")).toEqual({
      ok: true,
      text: "ship the Q4 release notes",
      redactionsCount: 0,
    });
  });

  it("fails closed on residual secrets or redaction exceptions", () => {
    expect(hasResidualSecret("clean text [secret]")).toBe(false);
    expect(hasResidualSecret("leak sk_live_1234567890abcdef1234")).toBe(true);
    expect(hasResidualSecret("https://example.com/?token=rawvalue")).toBe(true);
    expect(hasResidualSecret("https://example.com/?token=[secret]")).toBe(false);
    expect(hasResidualSecret("card 4111 1111 1111 1111")).toBe(true);

    expect(
      redactSensitiveTextSafe("sk_live_1234567890abcdef1234", {
        transform: (s) => ({ text: s, redactionsCount: 0 }),
      })
    ).toEqual({ ok: false, reason: "residual_secret" });

    expect(
      redactOutboundTextSafe("https://example.com/?api_key=rawkey123", {
        transform: (s) => ({ text: s, redactionsCount: 0 }),
      })
    ).toEqual({ ok: false, reason: "residual_secret" });

    expect(
      redactSensitiveTextSafe("anything", {
        transform: () => {
          throw new Error("boom");
        },
      })
    ).toEqual({ ok: false, reason: "redaction_failed" });

    expect(redactSensitiveTextSafe(null as unknown as string)).toEqual({
      ok: false,
      reason: "redaction_failed",
    });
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

function fullscreenWin(pageOrigin: string | null, anchorUrl: string | null) {
  return {
    windowId: 1,
    title: "Doc",
    frame: { x: 0, y: 0, width: 1200, height: 800 },
    documentPath: null,
    pageOrigin,
    anchorUrl,
    fullscreen: true,
  };
}

describe("staging parity: doc path decoding, fullscreen doc allowlist, and site mute coverage", () => {
  it("decodeAndValidateDocPath blocks traversal, encoded slashes, backslashes, NUL, and bad escapes", () => {
    expect(decodeAndValidateDocPath("/docx/doxcn123")).toBe("/docx/doxcn123");
    expect(decodeAndValidateDocPath("/document/d/abc-123/edit")).toBe(
      "/document/d/abc-123/edit"
    );
    for (const bad of [
      "/docx/../secret",
      "/docx/%2e%2e/secret",
      "/docx/%2fsecret",
      "/docx/%5csecret",
      "/docx/%00secret",
      "/docx/%zz",
      "/docx/a\\b",
    ]) {
      expect(decodeAndValidateDocPath(bad), bad).toBeNull();
    }
  });

  it("allowsFullscreenFocus admits Notion, Feishu, and Google Docs/Sheets/Slides but rejects view-only or unrelated hosts", () => {
    const fsWin = fullscreenWin;
    expect(
      allowsFullscreenFocus(
        "com.google.Chrome",
        fsWin(
          "https://www.notion.so",
          "https://www.notion.so/Q3-Spec-0123456789abcdef0123456789abcdef"
        )
      )
    ).toBe(true);
    expect(
      allowsFullscreenFocus(
        "com.google.Chrome",
        fsWin("https://acme.feishu.cn", "https://acme.feishu.cn/docx/doxcn123")
      )
    ).toBe(true);
    expect(
      allowsFullscreenFocus(
        "com.google.Chrome",
        fsWin("https://docs.google.com", "https://docs.google.com/document/d/123/edit")
      )
    ).toBe(true);
    // Reject Google Forms, presentation viewer, and non-doc hosts in fullscreen
    expect(
      allowsFullscreenFocus(
        "com.google.Chrome",
        fsWin("https://docs.google.com", "https://docs.google.com/forms/d/123/viewform")
      )
    ).toBe(false);
    expect(
      allowsFullscreenFocus(
        "com.google.Chrome",
        fsWin(
          "https://docs.google.com",
          "https://docs.google.com/presentation/d/123/present"
        )
      )
    ).toBe(false);
    expect(
      allowsFullscreenFocus(
        "com.google.Chrome",
        fsWin("https://acme.feishu.cn", "https://acme.feishu.cn/docx/../admin")
      )
    ).toBe(false);
    expect(
      allowsFullscreenFocus(
        "com.google.Chrome",
        fsWin("https://video.example.test", "https://video.example.test/watch")
      )
    ).toBe(false);
  });

  it("siteMuteCovers matches exact host and platform subdomains only", () => {
    expect(siteMuteCovers("acme.feishu.cn", "acme.feishu.cn")).toBe(true);
    expect(siteMuteCovers("acme.feishu.cn", "beta.feishu.cn")).toBe(false);
    expect(siteMuteCovers("feishu.cn", "acme.feishu.cn")).toBe(true);
    expect(siteMuteCovers("larksuite.com", "team.larksuite.com")).toBe(true);
    expect(siteMuteCovers("notion.so", "www.notion.so")).toBe(true);
    expect(siteMuteCovers("example.test", "sub.example.test")).toBe(false);
  });
});
