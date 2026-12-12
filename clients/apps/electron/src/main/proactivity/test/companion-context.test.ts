import {
  link,
  mkdir,
  mkdtemp,
  realpath,
  rm,
  symlink,
  utimes,
  writeFile,
} from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import {
  anchorTriggerBody,
  claimBody,
  parseStrongAnchor,
  type AnchorTriggerBody,
} from "../anchor-trigger";
import {
  CompanionHistory,
  collectAuthorizedLocalDocs,
  allowedDocRoot,
  authorizedDocFolder,
} from "../companion-context";
import { TEST_CLOCK_START as now } from "../../test-clock";

it("rejects broad and private draft folders before opening them", async () => {
  const home = homedir();
  for (const path of [
    "/",
    home,
    home + "/.ssh",
    home + "/.aws",
    home + "/.gnupg",
    home + "/Library/Logs",
    "/etc",
    "/System",
    "/private",
    "/Users",
    "/Users/lin/../other",
    "relative",
  ]) {
    expect(await authorizedDocFolder(path, home)).toBeNull();
  }
  expect(allowedDocRoot("/Users/lin/Notes", "/Users/lin")).toBe(true);
  expect(allowedDocRoot("/Volumes/Drive/Notes", "/Users/lin")).toBe(true);
});

const issueAnchor = (n: number) => ({
  anchor_type: "github",
  anchor_key: "github:acme/api/issues/" + n,
});

const entry = (path: string) => ({
  path,
  lastSeenMs: now,
  openedAtMs: null,
  t0SeenMs: null,
});

it("keeps only eight unique visits and returns three other live keys in recency order", () => {
  const history = new CompanionHistory();
  function visit(n: number, time: number) {
    const parsed = parseStrongAnchor(
      "https://github.com/acme/api/issues/" + n + "?private=ignored"
    );
    if (!parsed.ok) throw Error("bad issue");
    history.visit(parsed.anchor, time);
  }

  visit(1, now);
  for (let n = 2; n <= 9; n++) visit(n, now - 1);
  // The oldest insertion is evicted even if the wall clock moved back.
  expect(history.recent("", now + 599999)).toEqual([]);
  for (let n = 1; n <= 5; n++) visit(n, now);
  visit(2, now + 1);
  expect(history.recent(issueAnchor(4).anchor_key, now + 2)).toEqual([
    issueAnchor(2),
    issueAnchor(5),
    issueAnchor(3),
  ]);
  expect(history.recent("", now + 600000)).toEqual([issueAnchor(2)]);
  expect(history.recent("", now + 600001)).toEqual([]);
});

it("keeps a later trigger valid when a visit exceeds the companion key limits", () => {
  const history = new CompanionHistory();
  for (const url of [
    "https://linear.app/acme/issue/QA12345678-123456789",
    "https://acme.slack.com/archives/C0123456/p123456789012123456",
    "https://linear.app/acme/issue/QA123456789-1",
    "https://linear.app/acme/issue/QA-1234567890",
    "https://acme.slack.com/archives/C0123456/p1234567890123123456",
    "https://acme.slack.com/archives/C" + "1".repeat(250) + "/p1234567",
    "https://outlook.live.com/mail/id/" + "a".repeat(256),
  ]) {
    const parsed = parseStrongAnchor(url);
    if (parsed.ok) history.visit(parsed.anchor, now);
  }
  expect(history.recent("", now).map((item) => item.anchor_key)).toEqual([
    "outlook:" + "a".repeat(256),
    "slack:acme/C0123456/123456789012.123456",
    "linear:acme/QA12345678-123456789",
  ]);
});

it("projects only allowed fields and counts JSON escapes and UTF-8 bytes", () => {
  const row = {
    anchor_type: "slack" as const,
    anchor_key: "slack:acme/C0123456/11.000000",
    url: "omitted",
  };
  const doc = { name: "📘".repeat(33), excerpt: "字".repeat(2000), path: "omitted" };
  const fields: AnchorTriggerBody = {
    workspace_id: "w",
    device_id: "d",
    auth_epoch: 1,
    client_ts: now,
    breakpoint_kind: "tab_switch",
    anchor_type: "github",
    anchor_key: "github:acme/api/issues/7",
    companion_anchors: [row],
    local_docs: [doc, { name: "file.md", excerpt: '"\n'.repeat(3000) }, doc],
  };
  const body = anchorTriggerBody(fields);
  expect(body.companion_anchors).toEqual([
    { anchor_type: "slack", anchor_key: row.anchor_key },
  ]);
  expect(body.local_docs).toHaveLength(2);
  expect(body.local_docs![0]).toEqual({
    name: "📘".repeat(32),
    excerpt: "字".repeat(1365),
  });
  expect(Buffer.byteLength(JSON.stringify(body.local_docs))).toBeLessThanOrEqual(8192);
  expect(Buffer.byteLength(JSON.stringify(body.local_docs))).toBeGreaterThan(8189);
  expect(claimBody(fields)).not.toHaveProperty("local_docs");
  expect(claimBody(fields)).not.toHaveProperty("companion_anchors");
  expect(
    Object.keys(anchorTriggerBody({ ...fields, companion_anchors: [], local_docs: [] }))
  ).toHaveLength(7);
});

describe("authorized draft documents from the Lane F pool", () => {
  let base: string;
  let root: string;
  beforeEach(async () => {
    base = await realpath(await mkdtemp(join(tmpdir(), "draft-docs-")));
    root = join(base, "docs");
    await mkdir(root);
  });
  afterEach(async () => {
    await rm(base, { recursive: true, force: true });
  });

  async function put(name: string, text: string | Buffer = "body", age = 0) {
    const path = join(root, name);
    await writeFile(path, text);
    await utimes(path, now / 1000, (now - age) / 1000);
    return path;
  }

  const read = (paths: string[], roots = () => [root]) =>
    collectAuthorizedLocalDocs(
      paths.map(entry),
      roots,
      now,
      new AbortController().signal
    );

  it("uses only the latest two distinct admitted text files with live consent", async () => {
    const paths = await Promise.all(
      ["one.md", "two.CSV", "three.rst", "four.txt"].map((name) => put(name))
    );
    expect(await read(paths, () => [])).toEqual([]);
    expect(await read(paths, () => [root.slice(0, -1)])).toEqual([]);
    expect(await read([])).toEqual([]);
    expect(await read([paths[0]!, ...paths])).toEqual([
      { name: "one.md", excerpt: "body" },
      { name: "two.CSV", excerpt: "body" },
    ]);
    expect(await read(paths.slice(2))).toEqual([
      { name: "three.rst", excerpt: "body" },
      { name: "four.txt", excerpt: "body" },
    ]);
    let consent = true;
    const result = read(paths, () => (consent ? [root] : []));
    consent = false;
    expect(await result).toEqual([]);
  });

  it("keeps Markdown about idempotency keys but rejects sensitive CSV headers", async () => {
    const text = "## API key\nRotate the session token\nUse an idempotency key";
    expect(await read([await put("design.md", text)])).toEqual([
      { name: "design.md", excerpt: text },
    ]);
    expect(await read([await put("export.CSV", "email,api_key\nlin,hidden")])).toEqual(
      []
    );
    expect(
      await read([await put("plain.csv", "topic,description\napi,session token")])
    ).toHaveLength(1);
  });

  it("skips hidden and sensitive names, binary files and oversized documents", async () => {
    for (const name of [
      ".env",
      ".hidden.txt",
      "notes.env.md",
      "Secret.txt",
      "toKen.csv",
      "Key.md",
      "credential.rst",
      "password.txt",
      "x.pem.md",
      "x.p12.txt",
      "image.png",
    ])
      expect(await read([await put(name)]), name).toEqual([]);
    expect(
      await read([await put("export.csv", "token,note\nprivate-value,test")])
    ).toEqual([]);
    const bad = await put("invalid.txt", Buffer.from([255]));
    const binary = await put("binary.md", "a\0b");
    const big = await put("large.csv", "a".repeat(256 * 1024 + 1));
    expect(await read([bad, binary, big])).toEqual([]);
    const exact = await put("ok.md", "📘".repeat(65536));
    expect(await read([exact])).toEqual([
      { name: "ok.md", excerpt: "📘".repeat(1024) },
    ]);
  });

  it("rejects traversal, sibling prefixes, directory and leaf links, and hard links", async () => {
    const other = join(base, "docs-other");
    await mkdir(other);
    const outside = join(other, "a.txt");
    await writeFile(outside, "outside");
    await utimes(outside, now / 1000, now / 1000);
    await symlink(other, join(root, "alias"));
    await symlink(outside, join(root, "link.md"));
    expect(
      await read([
        outside,
        root + "/../docs-other/a.txt",
        join(root, "alias/a.txt"),
        join(root, "link.md"),
      ])
    ).toEqual([]);
    await link(outside, join(root, "hard.txt"));
    expect(await read([join(root, "hard.txt")])).toEqual([]);
  });

  it("checks actual modification or reference time and removes secrets before truncation", async () => {
    const text = [
      "plan",
      "api_key = private-value",
      "access_token: private-value",
      "password:",
      "  private-value",
      "Bearer private-value",
      "-----BEGIN RSA PRIVATE KEY-----",
      "private-value",
      "-----END RSA PRIVATE KEY-----",
      "next",
      "-----BEGIN PRIVATE KEY-----",
      "private-value",
    ].join("\n");
    const path = await put("plan.md", text, 1801000);
    expect(await read([path])).toEqual([]);
    const docs = await collectAuthorizedLocalDocs(
      [{ ...entry(path), openedAtMs: now - 1000 }],
      () => [root],
      now,
      new AbortController().signal
    );
    expect(docs[0]?.excerpt).toContain("plan");
    expect(docs[0]?.excerpt).toContain("next");
    expect(docs[0]?.excerpt).not.toContain("private-value");
  });
});
