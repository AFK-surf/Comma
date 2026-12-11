// The six strong anchors (pr2-contracts §2), the breakpoints at them, and the trigger body: what leaves this Mac is
// the seven whitelisted fields, never the URL or any screen text.
import { describe, expect, it } from "vitest";

import {
  anchorTriggerBody,
  AnchorPresence,
  AuthEpochFence,
  IDLE_PAUSE_MS,
  parseStrongAnchor,
} from "../anchor-trigger";

const key = (url: string) => {
  const parsed = parseStrongAnchor(url);
  return parsed.ok
    ? `${parsed.anchor.type} ${parsed.anchor.key}`
    : `rejected ${parsed.reason}`;
};

describe("strong anchors", () => {
  it("reads each of the six kinds to its canonical key", () => {
    expect(key("https://acme.slack.com/archives/C0123ABCD/p1700000000123456")).toBe(
      "slack slack:acme/C0123ABCD/1700000000.123456"
    );
    expect(
      key(
        "https://acme.slack.com/archives/C0123ABCD/p1700000099000001?thread_ts=1700000000.123456&cid=C0123ABCD"
      )
    ).toBe("slack slack:acme/C0123ABCD/1700000000.123456");
    expect(key("https://github.com/Acme/API/pull/42")).toBe(
      "github github:acme/api/pull/42"
    );
    expect(key("https://github.com/acme/api/issues/7#issuecomment-1")).toBe(
      "github github:acme/api/issues/7"
    );
    expect(key("https://github.com/acme/api/actions/runs/9001")).toBe(
      "github_run github_run:acme/api/9001"
    );
    expect(key("https://linear.app/Acme/issue/eng-123/fix-the-thing")).toBe(
      "linear linear:acme/ENG-123"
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

  it("refuses DMs and private groups, other schemes, user info, ports, other hosts and loose text", () => {
    expect(key("https://acme.slack.com/archives/D0123ABCD/p1700000000123456")).toBe(
      "rejected dm_or_private_group_out_of_scope"
    );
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
