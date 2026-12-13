// The strong anchors (pr2-contracts §2), the breakpoints at them, and the trigger body: what leaves this Mac is
// the seven whitelisted fields, never the URL or any screen text.
import { describe, expect, it } from "vitest";

import {
  anchorTriggerBody,
  AnchorPresence,
  AuthEpochFence,
  IDLE_PAUSE_MS,
  parseStrongAnchor,
  slackArchive,
} from "../anchor-trigger";

const key = (url: string) => {
  const parsed = parseStrongAnchor(url);
  return parsed.ok
    ? `${parsed.anchor.type} ${parsed.anchor.key}`
    : `rejected ${parsed.reason}`;
};

describe("strong anchors", () => {
  it.each([
    [
      "https://acme.slack.com/archives/C0123ABCD/p1700000000123456",
      "slack slack:acme/C0123ABCD/1700000000.123456",
    ],
    ["https://app.slack.com/client/T0123ABCD/C0123ABCD", "rejected bad_path"],
    [
      "https://app.slack.com/client/T0123ABCD/C0123ABCD/thread/C0123ABCD-1700000000.123456",
      "slack slack:acme/C0123ABCD/1700000000.123456",
    ],
    [
      "https://app.slack.com/client/T0123ABCD/C0123ABCD/thread/C0123ABCD-1700000000.123456?cdn_fallback=1",
      "slack slack:acme/C0123ABCD/1700000000.123456",
    ],
    [
      "https://app.slack.com/client/T0123ABCD/C0123ABCD/thread/C0123ABCD-1700000000.123456/?cdn_fallback=1#reply",
      "slack slack:acme/C0123ABCD/1700000000.123456",
    ],
    [
      "https://app.slack.com/client/T0123ABCD/C0123ABCD/thread/C0123ABCD-1700000000.123456/",
      "slack slack:acme/C0123ABCD/1700000000.123456",
    ],
    ["https://app.slack.com/client/T0123ABCD/D0123ABCD", "rejected bad_path"],
    [
      "https://acme.slack.com/archives/D0123ABCD/p1700000000123456",
      "rejected dm_or_private_group_out_of_scope",
    ],
    ["https://github.com/acme/api/issues/7", "github github:acme/api/issues/7"],
    ["https://github.com/Acme/API/pull/42", "github github:acme/api/pull/42"],
    [
      "https://linear.app/Acme/issue/eng-123/fix-the-thing",
      "linear linear:acme/ENG-123",
    ],
    ["https://mail.google.com/mail/u/0/#inbox/abc12345", "gmail gmail:abc12345"],
    [
      "https://outlook.office.com/mail/0/inbox/id/Ab-_c%2B%3D%3D?view=1",
      "outlook outlook:Ab-_c+==",
    ],
    ["https://team.feishu.cn/messenger/message/om_c", "feishu feishu:om_c"],
    ["https://team.feishu.cn/messenger/chat/oc_a", "feishu feishu:oc_a"],
    ["https://team.larksuite.com/messenger/message/om_c", "lark lark:om_c"],
    ["https://team.larksuite.com/messenger/chat/oc_a", "lark lark:oc_a"],
  ])("maps the browser address %s to %s", (url, expected) => {
    // A verified C channel can be public or private and visible to this member.
    const verified = { team: "T0123ABCD", channel: "C0123ABCD", host: "acme" };
    expect(key(slackArchive(url, verified) ?? url)).toBe(expected);
  });

  it("requires the verified team and channel on both sides of the Slack thread route", () => {
    const verified = { team: "T0123ABCD", channel: "C0123ABCD", host: "acme" };
    const web =
      "https://app.slack.com/client/T0123ABCD/C0123ABCD/thread/C0123ABCD-1700000000.123456";
    expect(slackArchive(web.replace("C0123", "C9999"), verified)).toBeNull();
    expect(slackArchive(web.replaceAll("C0123", "D0123"), verified)).toBeNull();
    expect(slackArchive(web.replaceAll("C0123", "G0123"), verified)).toBeNull();
    expect(slackArchive(web + "//", verified)).toBeNull();
    expect(slackArchive(web + "/extra", verified)).toBeNull();
    expect(slackArchive(web + "?a=1\\b", verified)).toBeNull();
    expect(slackArchive(web + "?a=1 2", verified)).toBeNull();
  });

  it("takes only the Gmail thread id from a mailbox or label", () => {
    const mail = "https://mail.google.com/mail/u/12/#";
    for (const view of [
      "inbox",
      "all",
      "sent",
      "starred",
      "snoozed",
      "drafts",
      "imp",
      "label/Team%20A",
      "label/%E8%AE%A2%E5%8D%95%26A",
    ]) {
      expect(parseStrongAnchor(mail + view + "/Ab_1-234")).toEqual({
        ok: true,
        anchor: { type: "gmail", key: "gmail:Ab_1-234", documentEdge: false },
      });
    }
    const max = "a".repeat(128);
    expect(key(mail + "inbox/" + max)).toBe("gmail gmail:" + max);
  });

  it("limits mail URLs by UTF-8 bytes, including the label", () => {
    const label = "https://mail.google.com/mail/u/0/#label/订单";
    const suffix = "/abcdefgh";
    const exact = label + "a".repeat(2_048 - Buffer.byteLength(label + suffix));
    expect(key(exact + suffix)).toBe("gmail gmail:abcdefgh");
    expect(parseStrongAnchor(exact + "a" + suffix).ok).toBe(false);
  });

  it("decodes Outlook thread ids once and counts padding in the length", () => {
    for (const host of [
      "outlook.office.com",
      "outlook.office365.com",
      "outlook.live.com",
    ]) {
      const mail = "https://" + host + "/mail/";
      expect(key(mail + "0/inbox/id/Ab-_c%2B%3D%3D?view=1")).toBe(
        "outlook outlook:Ab-_c+=="
      );
      expect(key(mail + "inbox/id/Abc+1234")).toBe("outlook outlook:Abc+1234");
      const max = "a".repeat(255) + "=";
      expect(key(mail + "id/" + max)).toBe("outlook outlook:" + max);
    }
  });

  it("rejects ambiguous mail views, traversal and invalid ids", () => {
    const gmail = "mail.google.com/mail/u/0/#";
    const outlook = "outlook.office.com/mail/";
    for (const path of [
      "mail.google.com/mail/u/me/#inbox/abcdefgh",
      "mail.google.com/mail/x/../u/0/#inbox/abcdefgh",
      "mail.google.com.example/mail/u/0/#inbox/abcdefgh",
      "outlook.live.com.example/mail/id/abcdefgh",
      "outlook.office.com/calendar/id/abcdefgh",
      ...[
        "inbox/1234567",
        "inbox/abcdefgh\u0000",
        "inbox/" + "x".repeat(129),
        "inbox/abc+1234",
        "inbox/%61bcdefgh",
        "inbox/abcdefgh/",
        "inbox//abcdefgh",
        "inbox/a/abcdefgh",
        "label/abcdefgh",
        "unknown/abcdefgh",
        "label/./abcdefgh",
        "label/a..b/abcdefgh",
        "label/a%252Fb/abcdefgh",
        "label/a%5Cb/abcdefgh",
        "label/a%C2%80b/abcdefgh",
        "label/%FF/abcdefgh",
        "label/../abcdefgh",
        "label/%2e%2e/abcdefgh",
        "label/a%2Fb/abcdefgh",
        "label//abcdefgh",
        "label/A/B/abcdefgh",
        "search/words/abcdefgh",
        "../abcdefgh",
      ].map((hash) => gmail + hash),
      ...[
        "inbox/../id/abcdefgh",
        "%2e/id/abcdefgh",
        "inbox//id/abcdefgh",
        "inbox\\id/abcdefgh",
        "id/abcdefgh/extra",
        "id/abcdefgh/",
        "id/abcdef=",
        "id/" + "a".repeat(255) + "==",
        "id/abcdef===",
        "id/abc=defg",
        "id/abc%252Bdefg",
        "id/abc%2fdefg",
        "id/abc%5Cdefg",
        "id/abc.defg",
        "id/abcdefgh%",
        "id/abc%0Adefg",
      ].map((suffix) => outlook + suffix),
    ])
      expect(parseStrongAnchor("https://" + path).ok, path).toBe(false);
  });

  it.each([
    ["feishu.cn", "feishu"],
    ["larksuite.com", "lark"],
  ] as const)("recognizes discussion URLs on %s", (domain, type) => {
    for (const [path, id] of [
      [`applink.${domain}/client/chat/open?openChatId=oc_A-b`, "oc_A-b"],
      [`applink.${domain}/client/message/open?id=om_x_2`, "om_x_2"],
      [`team.${domain}/messenger/chat/oc_a`, "oc_a"],
      [`team.${domain}/messenger/chat/oc_a?from=notification`, "oc_a"],
      [`team.${domain}/messenger/thread/omt_b`, "omt_b"],
      [`team.${domain}/messenger/thread/omt_b/`, "omt_b"],
      [`team.${domain}/messenger/message/om_c`, "om_c"],
      [`team.${domain}/messenger/message/om_c/?lang=en`, "om_c"],
      [`team.${domain}/messenger/oc_d`, "oc_d"],
      [`team.${domain}/messenger/om_a?token=unused`, "om_a"],
    ] as const) {
      expect(key("https://" + path)).toBe(`${type} ${type}:${id}`);
    }
  });

  it("rejects snapshot links, ambiguous app links and mismatched discussion ids", () => {
    for (const url of [
      "applink.feishu.cn/client/message/link/open?token=om_a",
      "applink.larksuite.com/client/message/open?id=om_a&id=om_b",
      "team.feishu.cn/client/chat/open?openChatId=oc_chat",
      "team.feishu.cn/messenger/chat/om_a",
      "applink.feishu.cn/messenger/oc_a",
      "applink.feishu.cn/client/chat/open?openChatId=oc_a&other=1",
      "team.feishu.cn/messenger/chat/oc_%61",
      "team.feishu.cn/messenger/thread/omt_a//",
      "team.feishu.cn/messenger/chat/oc_a/extra",
      "team.feishu.cn/other/../messenger/om_a",
      "team.larksuite.com/messenger/omt_",
      "team.feishu.cn/messenger/oc_" + "x".repeat(129),
      "team.feishu.cn.example.com/messenger/oc_a",
    ])
      expect(parseStrongAnchor("https://" + url).ok).toBe(false);
  });

  it("reads the other providers to its canonical key", () => {
    expect(
      key(
        "https://acme.slack.com/archives/C0123ABCD/p1700000099000001?thread_ts=1700000000.123456&cid=C0123ABCD"
      )
    ).toBe("slack slack:acme/C0123ABCD/1700000000.123456");
    expect(key("https://github.com/acme/api/issues/7#issuecomment-1")).toBe(
      "github github:acme/api/issues/7"
    );
    expect(key("https://github.com/acme/api/actions/runs/9001")).toBe(
      "github_run github_run:acme/api/9001"
    );
    expect(
      key("https://www.notion.so/acme/Spec-0123456789abcdef0123456789ABCDEF")
    ).toBe("notion notion:0123456789abcdef0123456789abcdef");
    expect(key("https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUv/edit")).toBe(
      "drive drive:1AbCdEfGhIjKlMnOpQrStUv"
    );
    expect(key("https://drive.google.com/file/d/1AbCdEfGhIjKlMnOpQrStUv/view")).toBe(
      "drive drive:1AbCdEfGhIjKlMnOpQrStUv"
    );
  });

  it("keeps the Linear workspace: the same issue key of two organizations is two anchors", () => {
    expect(key("https://linear.app/acme/issue/ENG-123")).not.toBe(
      key("https://linear.app/globex/issue/ENG-123")
    );
    expect(key("https://linear.app/issue/ENG-123")).toBe("rejected bad_path");
  });

  it("refuses Slack G groups, other schemes, user info, ports, other hosts and loose text", () => {
    expect(key("https://acme.slack.com/archives/G0123ABCD/p1700000000123456")).toBe(
      "rejected dm_or_private_group_out_of_scope"
    );
    expect(key("http://github.com/acme/api/issues/7")).toBe("rejected not_https");
    expect(key("https://me:secret@github.com/acme/api/issues/7")).toBe(
      "rejected userinfo"
    );
    expect(key("https://github.com:8443/acme/api/issues/7")).toBe("rejected port");
    expect(key("https://github.com.evil.example/acme/api/issues/7")).toBe(
      "rejected unknown_host"
    );
    expect(key("https://a.b.slack.com/archives/C0123ABCD/p1700000000123456")).toBe(
      "rejected unknown_host"
    );
    expect(key("https://github.com/acme/api/issues/0")).toBe("rejected bad_path");
    expect(key("https://github.com/acme/api/pull/42/files")).toBe("rejected bad_path");
    expect(key("see github.com/acme/api/issues/7 please")).toBe("rejected not_url");
    expect(key("https://www.notion.so/acme/Spec")).toBe("rejected bad_path");
  });

  it("marks Notion and Drive as document edges, which never claim a draft", () => {
    const notion = parseStrongAnchor(
      "https://notion.so/Spec-0123456789abcdef0123456789abcdef"
    );
    const github = parseStrongAnchor("https://github.com/acme/api/issues/7");
    expect(notion.ok && notion.anchor.documentEdge).toBe(true);
    expect(github.ok && github.anchor.documentEdge).toBe(false);
  });

  it("sends only the seven whitelisted fields", () => {
    const body = anchorTriggerBody({
      workspace_id: "ws",
      anchor_type: "github",
      anchor_key: "github:acme/api/issues/7",
      breakpoint_kind: "window_switch",
      device_id: "dev",
      auth_epoch: 3,
      client_ts: 1,
      // Anything else a caller slips in stays here.
      ...({
        anchor_url: "https://github.com/acme/api/issues/7",
        title: "Fix",
      } as object),
    } as Parameters<typeof anchorTriggerBody>[0]);
    expect(Object.keys(body).toSorted()).toEqual([
      "anchor_key",
      "anchor_type",
      "auth_epoch",
      "breakpoint_kind",
      "client_ts",
      "device_id",
      "workspace_id",
    ]);
  });

  it("passes local_writing through anchorTriggerBody and never parses desktop_note as a URL", () => {
    expect(key("desktop_note:0123456789abcdef0123456789abcdef")).toBe(
      "rejected not_url"
    );
    const body = anchorTriggerBody({
      workspace_id: "ws",
      anchor_type: "desktop_note",
      anchor_key: "desktop_note:0123456789abcdef0123456789abcdef",
      breakpoint_kind: "idle_pause",
      device_id: "dev",
      auth_epoch: 1,
      client_ts: 1,
      local_writing: {
        app_name: "Notes",
        title: "Spec",
        text: "Plan to build a prototype.",
      },
    });
    expect(body.local_writing).toEqual({
      app_name: "Notes",
      title: "Spec",
      text: "Plan to build a prototype.",
    });
  });
});

const at = (windowId: number, url: string | null) => ({ windowId, url, frame: null });

describe("breakpoints at anchors", () => {
  const issue = "https://github.com/acme/api/issues/7";
  const other = "https://github.com/acme/api/issues/8";

  it("leaving an anchor for another window, another tab, or after copying from it is a breakpoint", () => {
    const presence = new AnchorPresence();
    expect(presence.observe(at(1, issue), 0)).toBeNull();
    expect(presence.observe(at(2, null), 10)?.kind).toBe("window_switch");
    presence.observe(at(1, issue), 20);
    expect(presence.observe(at(1, other), 30)).toMatchObject({
      kind: "tab_switch",
      anchor: { key: "github:acme/api/issues/7" },
    });
    presence.noteClipboardChange();
    expect(presence.observe(at(3, null), 40)).toMatchObject({
      kind: "copy_then_switch",
      anchor: { key: "github:acme/api/issues/8" },
    });
  });

  it("staying still on an anchor is one idle pause", () => {
    const presence = new AnchorPresence();
    presence.observe(at(1, issue), 0);
    expect(presence.idle(IDLE_PAUSE_MS - 1)).toBeNull();
    expect(presence.idle(IDLE_PAUSE_MS)?.kind).toBe("idle_pause");
    expect(presence.idle(IDLE_PAUSE_MS * 2)).toBeNull();
  });

  it("knows how long ago the person left an anchor, and forgets it on reset", () => {
    const presence = new AnchorPresence();
    presence.observe(at(1, issue), 0);
    expect(presence.leftAgoMs("github:acme/api/issues/7", 5)).toBe(0);
    presence.observe(at(2, null), 1_000);
    expect(presence.leftAgoMs("github:acme/api/issues/7", 61_000)).toBe(60_000);
    presence.reset();
    expect(presence.leftAgoMs("github:acme/api/issues/7", 61_000)).toBe(
      Number.POSITIVE_INFINITY
    );
  });
});

describe("the authorization epoch", () => {
  it("aborts everything of the old epoch when it moves", () => {
    const fence = new AuthEpochFence();
    const old = fence.signal;
    const epoch = fence.epoch;
    fence.bump();
    expect(old.aborted).toBe(true);
    expect(fence.isCurrent(epoch)).toBe(false);
    expect(fence.signal.aborted).toBe(false);
  });
});
