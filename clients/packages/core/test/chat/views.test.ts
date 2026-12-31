import { CoreClient, type Topic } from "@comma/core-kernel/client";
import { Effect } from "effect";
import { describe, expect, it } from "vitest";
import type { ChatRuntimeSnapshot } from "@comma/chat-contract";
import type { ChatViewValue } from "../../src/contract.ts";
import type { ChatPickAnswer } from "../../src/host.ts";
import { FakeDesktop } from "../../src/testing/fake-desktop.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../../src/testing/index.ts";

const base = "/v1/comma/groups/grp_1/conversations/cnv_1";
const files = "/v1/comma/groups/grp_1/files";
const view = {
  topic: "chatView",
  workspace: "wsp_1",
  group: "grp_1",
  conversation: "cnv_1",
  surface: "win_main",
};
const named = {
  workspace: "wsp_1",
  group: "grp_1",
  conversation: "cnv_1",
  surface: "win_main",
};

const message = (id: string, text: string, clientRequestId?: string) => ({
  message_id: id,
  kind: "message",
  actor_type: "user",
  content: [{ type: "text", text }],
  ...(clientRequestId ? { client_request_id: clientRequestId } : {}),
  created_at: 1,
});
const conversation = (messages: unknown[]) => ({
  group_id: "grp_1",
  id: "cnv_1",
  kind: "user_chat",
  title: "Thread",
  status: "completed",
  messages,
});

/** The messages sent so far, echoed by the server as it has them. */
function echoSends(host: FakeHost) {
  const sent: unknown[] = [];
  host.api.on("POST", `${base}/messages`, (request) => {
    const body = request.body as {
      client_request_id: string;
      message: { text: string };
    };
    sent.push(
      message(`m${sent.length + 1}`, body.message.text, body.client_request_id)
    );
    return json(200, conversation(sent));
  });
}

function setup({
  openDbMs = 0,
  uploadsLocalFiles = false,
  desktop,
}: { openDbMs?: number; uploadsLocalFiles?: boolean; desktop?: FakeDesktop } = {}) {
  const host = new FakeHost();
  if (desktop) host.desktop = desktop;
  host.uploadsLocalFiles = uploadsLocalFiles;
  // The host draws a preview: here the bytes it was given, marked.
  host.renderImagePreview = ({ bytes }) =>
    Effect.sync(() => Uint8Array.of(...bytes, 0));
  host.api
    .onStream(`${base}/events`)
    .onStream("/v1/comma/groups/grp_1/conversations/events")
    .on("GET", base, conversation([]));
  // How long the account's data takes to open (the web's takes a moment).
  host.openDbMs = openDbMs;
  const core = startTestCore(host);
  core.observeSession(signedIn());
  const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
    schedule: () => undefined,
  });
  const watch = <T>(topic: Topic) => {
    let value: T | undefined;
    const stop = client.subscribe(
      topic,
      (v) => (value = v as T),
      () => undefined
    );
    return { value: () => value, stop };
  };
  return { host, core, client, time: host.time!, watch };
}

const bodies = (host: FakeHost) =>
  host.api
    .seen("POST", `${base}/messages`)
    .map((r) => (r.body as { message: { text: string } }).message.text);

it("carries the authoritative assistant sources to a retained Home view", async () => {
  const t = setup();
  t.host.api.on(
    "GET",
    base,
    conversation([
      message("question", "What is this?"),
      {
        ...message("answer", "A chart"),
        actor_type: "agent",
        agent_id: "router",
        metadata: { source_message_ids: ["question", "other"] },
      },
    ])
  );
  const chat = t.watch<ChatViewValue>(view);
  await t.time.pass(100);
  expect(
    chat.value()?.state?.messages.find((m) => m.messageId === "answer")
      ?.sourceMessageIds
  ).toEqual(["question", "other"]);
  chat.stop();
});

describe("a window's view of a conversation", () => {
  it("keeps an unsent draft of a team workspace's chat where it is when the workspace goes away, and sends it nowhere", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    const team = {
      id: "wsp_1",
      group_id: "grp_1",
      name: "Team",
      kind: "team",
      org_name: "Acme",
    };
    const own = { id: "wsp_own", group_id: "grp_own", name: "Own", kind: "standard" };
    host.api.on("GET", "/v1/comma/workspaces", { data: [own, team] });
    const active = watch<{ workspace: { id: string } | null; lost?: { id: string } }>({
      topic: "workspace",
    });
    const home = watch<{ status: string }>({ topic: "workspaceChat" });
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);
    await client.call("workspace.select", { workspace: "wsp_1" });
    await client.call("chatView.setDraft", { ...named, draft: "Q4 numbers for Acme" });
    await time.pass(100);

    const before = host.api.requests.length;
    // The person left the organization while the draft waited.
    host.api.on("GET", "/v1/comma/workspaces", { data: [own] });
    await client.call("workspace.refresh", {});
    await time.pass(1_500);

    expect(active.value()).toMatchObject({ workspace: null, lost: { id: "wsp_1" } });
    // Home does not move to the person's own workspace, and the draft stays as typed in its chat.
    expect(home.value()?.status).toBe("hidden");
    expect(shown.value()?.state).toMatchObject({ draft: "Q4 numbers for Acme" });
    const quick = await client
      .call("quickChat.sendMessage", {
        client_request_id: "0b8f2c4e-4f1a-4c6d-9b7e-2a1d3c5e7f90",
        text: "Q4 numbers for Acme",
      })
      .catch((error: { code: string }) => error);
    expect(quick).toMatchObject({ code: "workspace_lost" });
    await time.pass(1_500);
    // Nothing was posted since: no message, and no Home of the person's own workspace.
    expect(
      host.api.requests
        .slice(before)
        .filter((r) => r.method === "POST")
        .map((r) => r.path)
    ).toEqual([]);
    expect(bodies(host)).toEqual([]);
    client.close();
  });

  it("retains the conversation while the window shows it, and lets it go after", async () => {
    const { host, client, time, watch } = setup();
    host.api.on("GET", base, conversation([message("m1", "Hi")]));
    const shown = watch<ChatViewValue>(view);
    const all = watch<{ snapshot: ChatRuntimeSnapshot }>({ topic: "chat" });
    await time.pass(1_500);
    expect(shown.value()?.state?.messages.map((m) => m.text)).toEqual(["Hi"]);
    expect(shown.value()?.lease?.subscriberId).toBe("win_main:grp_1/cnv_1");

    shown.stop();
    // The coordinator keeps a conversation nobody shows warm for 30 s.
    await time.pass(31_000);
    expect(all.value()?.snapshot.sessions).toEqual([]);
    client.close();
  });

  it("retains a conversation a window showed while the account was opening, once it opens", async () => {
    const { host, client, time, watch } = setup({ openDbMs: 500 });
    host.api.on("GET", base, conversation([message("m1", "Hi")]));
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);
    expect(shown.value()?.state ?? null).toBeNull();

    await time.pass(1_500);
    expect(shown.value()?.state?.messages.map((m) => m.text)).toEqual(["Hi"]);
    client.close();
  });

  it("applies a window's calls in the order it made them: an edit after a send is the next draft's", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    const typed = client.call("chatView.setDraft", { ...named, draft: "Hello" });
    const sent = client.call("chatView.send", { ...named, text: "Hello" });
    const next = client.call("chatView.setDraft", { ...named, draft: "Next" });
    await time.pass(1_500);
    await Promise.all([typed, sent, next]);

    expect(bodies(host)).toEqual(["Hello"]);
    expect(shown.value()?.state).toMatchObject({ draft: "Next" });
    expect(shown.value()?.state?.messages.map((m) => m.text)).toEqual(["Hello"]);
    client.close();
  });

  it("sends under the request id the window names", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    watch<ChatViewValue>(view);
    await time.pass(100);

    const sent = client.call("chatView.send", {
      ...named,
      text: "Hello",
      clientRequestId: "req-window-1",
    });
    await time.pass(1_500);
    await sent;
    expect(
      host.api
        .seen("POST", `${base}/messages`)
        .map((r) => (r.body as { client_request_id: string }).client_request_id)
    ).toEqual(["req-window-1"]);
    client.close();
  });

  it("sends attached texts after the text's quotes and before its words", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    const sent = client.call("chatView.send", {
      ...named,
      text: "Quoted from this conversation:\n> The plan\n\nStart with the API",
      attachedTexts: [
        { source: "Linear", text: "Review COMMA-1" },
        { text: "Reply to Dana" },
      ],
    });
    await time.pass(1_500);
    await sent;
    expect(bodies(host)).toEqual([
      "Quoted from this conversation:\n> The plan\n\nAttached text from Linear:\n> Review COMMA-1\n\nAttached text:\n> Reply to Dana\n\nStart with the API",
    ]);
    expect(shown.value()?.state?.messages[0]?.display).toMatchObject({
      body: "Start with the API",
      quotes: ["The plan"],
      texts: [{ source: "Linear", text: "Review COMMA-1" }, { text: "Reply to Dana" }],
    });
    client.close();
  });

  it("takes a send while its file uploads, and sends the message once the file uploaded", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    const path = `/uploads/${"p".repeat(22)}-photo.png`;
    host.api.on("POST", files, { name: "photo.png", path, size: 3 });
    const uploaded = host.api.hold("POST", files);
    const answered = host.api.hold("POST", `${base}/messages`);
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    await client.call("chatView.attach", {
      ...named,
      files: [{ name: "photo.png", size: 3, bytes: new Uint8Array([1, 2, 3]) }],
    });
    await time.pass(10);
    expect(shown.value()?.state?.draftAttachments).toMatchObject([
      { name: "photo.png", status: "uploading" },
    ]);
    const progress: unknown[] = [];
    let done = false;
    const sending = client
      .call("chatView.send", { ...named, text: "See attached" }, (value) =>
        progress.push(value)
      )
      .then(() => (done = true));
    await time.pass(100);
    // Accepted at once: the draft is free, the message shows with its image still loading, and waits for it.
    expect(progress).toEqual([{ accepted: true }]);
    expect(shown.value()?.state?.draftAttachments).toEqual([]);
    expect(shown.value()?.state?.messages.at(-1)).toMatchObject({
      attachments: [{ blockType: "image", fileName: "photo.png" }],
      delivery: "sending",
      display: { body: "See attached" },
    });
    expect(shown.value()?.state?.messages.at(-1)?.attachments[0]?.workspacePath).toBe(
      undefined
    );
    expect(host.api.seen("POST", `${base}/messages`)).toEqual([]);
    // The image shows from the bytes the core holds while it uploads.
    const uploadingId = shown.value()?.state?.messages.at(-1)
      ?.attachments[0]?.uploadingId;
    expect(uploadingId).toBeTruthy();
    const read = client.call("chat.readGroupImage", {
      attachmentId: uploadingId,
      groupId: "grp_1",
      source: "draft-upload",
    });
    await time.pass(10);
    expect(new Uint8Array((await read) as Uint8Array)).toEqual(
      Uint8Array.of(1, 2, 3, 0)
    );

    uploaded();
    await time.pass(100);
    expect(bodies(host)[0]).toContain(path);
    // Uploaded: the message is what it would be had it been sent after the upload.
    expect(shown.value()?.state?.messages.at(-1)).toMatchObject({
      attachments: [],
      delivery: "sending",
      display: { body: "See attached", files: [{ name: "photo.png", path }] },
    });
    expect(done).toBe(false);

    answered();
    await time.pass(100);
    await sending;
    client.close();
  });

  it("uploads a file the host holds in parts, each read from where it is, and sends it with the draft", async () => {
    const { host, client, time, watch } = setup({ uploadsLocalFiles: true });
    echoSends(host);
    const localFileRef = `lfi1_${"v".repeat(43)}`;
    host.localFiles.set(localFileRef, new TextEncoder().encode("0123456789"));
    const path = `/uploads/${"p".repeat(22)}-clip.mp4`;
    const upload = "/v1/comma/groups/grp_1/uploads/up_1";
    host.api.on("POST", "/v1/comma/groups/grp_1/uploads", {
      upload_id: "up_1",
      part_size: 4,
    });
    for (const n of [1, 2, 3])
      host.api.on("PUT", `${upload}/parts/${n}`, { etag: `e${n}` });
    host.api.on("POST", `${upload}/complete`, { name: "clip.mp4", path, size: 10 });
    const completed = host.api.hold("POST", `${upload}/complete`);
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    await client.call("chatView.attachLocalFiles", {
      ...named,
      files: [{ localFileRef, mediaType: "video/mp4", name: "clip.mp4", size: 10 }],
    });
    await time.pass(10);
    expect(shown.value()?.state?.draftAttachments).toMatchObject([
      { id: localFileRef, name: "clip.mp4", status: "uploading" },
    ]);
    expect(host.api.seen("POST", "/v1/comma/groups/grp_1/uploads")[0]!.body).toEqual({
      size: 10,
    });
    // No request carries more than a part, each read from the host's file.
    const parts = [1, 2, 3].map(
      (n) => host.api.seen("PUT", `${upload}/parts/${n}`)[0]!.body as Uint8Array
    );
    expect(parts.map((part) => new TextDecoder().decode(part))).toEqual([
      "0123",
      "4567",
      "89",
    ]);
    expect(host.api.seen("POST", `${upload}/complete`)[0]!.body).toEqual({
      name: "clip.mp4",
      etags: ["e1", "e2", "e3"],
    });

    completed();
    await time.pass(100);
    expect(shown.value()?.state?.draftAttachments).toMatchObject([
      { id: localFileRef, path, status: "uploaded" },
    ]);
    await client.call("chatView.send", { ...named, text: "Watch this" });
    await time.pass(100);
    expect(bodies(host)).toHaveLength(1);
    expect(bodies(host)[0]).toContain(path);
    client.close();
  });

  it("tells a file too large for the server by the server's limit, and offers no retry for it", async () => {
    const { host, client, time, watch } = setup({ uploadsLocalFiles: true });
    const localFileRef = `lfi1_${"w".repeat(43)}`;
    host.api.on(
      "POST",
      "/v1/comma/groups/grp_1/uploads",
      json(413, { error: "file_too_large" })
    );
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    await client.call("chatView.attachLocalFiles", {
      ...named,
      files: [
        { localFileRef, mediaType: "video/mp4", name: "TF.mp4", size: 211_500_000 },
      ],
    });
    await time.pass(100);
    expect(shown.value()?.state?.draftAttachments).toMatchObject([
      {
        id: localFileRef,
        status: "failed",
        error: { code: "too_large", limit: 512 * 1024 * 1024 },
        refused: true,
      },
    ]);
    client.close();
  });

  it("sends a message after one still waiting for its file only once that one was answered", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    const path = `/uploads/${"p".repeat(22)}-photo.png`;
    host.api.on("POST", files, { name: "photo.png", path, size: 3 });
    const uploaded = host.api.hold("POST", files);
    const answered = host.api.hold("POST", `${base}/messages`);
    watch<ChatViewValue>(view);
    await time.pass(100);

    await client.call("chatView.attach", {
      ...named,
      files: [{ name: "photo.png", size: 3, bytes: new Uint8Array([1, 2, 3]) }],
    });
    const first = client.call("chatView.send", { ...named, text: "See attached" });
    await time.pass(100);
    const second = client.call("chatView.send", { ...named, text: "And this" });
    await time.pass(100);
    // The second waits behind the first, which waits for its file.
    expect(bodies(host)).toEqual([]);

    uploaded();
    await time.pass(100);
    await time.pass(1_000);
    // Sent, not yet answered: the second still waits.
    expect(bodies(host)).toHaveLength(1);
    expect(bodies(host)[0]).toContain(path);

    answered();
    await time.pass(100);
    await Promise.all([first, second]);
    expect(bodies(host)).toHaveLength(2);
    expect(bodies(host)[1]).toBe("And this");
    client.close();
  });

  it("fails a taken send whose file then fails to upload, and its retry uploads the file again", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    const path = `/uploads/${"p".repeat(22)}-notes.txt`;
    host.api.on("POST", files, json(500, { error: "nope" }));
    const failing = host.api.hold("POST", files);
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    await client.call("chatView.attach", {
      ...named,
      files: [{ name: "notes.txt", size: 3, bytes: new Uint8Array([1, 2, 3]) }],
    });
    const sending = client
      .call("chatView.send", { ...named, text: "See attached" })
      .catch((error: unknown) => error);
    await time.pass(100);
    failing();
    await time.pass(100);

    expect(await sending).toMatchObject({ code: "chat_refused" });
    expect(host.api.seen("POST", `${base}/messages`)).toEqual([]);
    const failed = shown.value()?.state?.messages.at(-1);
    expect(failed).toMatchObject({
      attachments: [{ blockType: "file", fileName: "notes.txt" }],
      delivery: "failed",
    });
    expect(shown.value()?.state?.draftAttachments).toEqual([]);

    host.api.on("POST", files, { name: "notes.txt", path, size: 3 });
    await client.call("chatView.retry", {
      ...named,
      clientRequestId: failed!.clientRequestId!,
    });
    await time.pass(100);
    expect(host.api.seen("POST", files)).toHaveLength(2);
    expect(bodies(host)[0]).toContain(path);
    client.close();
  });

  it("refuses a send whose file did not upload, keeping the draft", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    host.api.on("POST", files, json(500, { error: "nope" }));
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    await client.call("chatView.setDraft", { ...named, draft: "See attached" });
    await client.call("chatView.attach", {
      ...named,
      files: [{ name: "notes.txt", size: 3, bytes: new Uint8Array([1, 2, 3]) }],
    });
    const refused = client
      .call("chatView.send", { ...named, text: "See attached" })
      .catch((error: unknown) => error);
    await time.pass(1_000);

    expect(await refused).toMatchObject({ code: "attachment_not_ready" });
    expect(host.api.seen("POST", `${base}/messages`)).toEqual([]);
    expect(shown.value()?.state).toMatchObject({
      draft: "See attached",
      draftAttachments: [{ name: "notes.txt", status: "failed" }],
    });
    client.close();
  });

  it("refuses a send on a not-found conversation, keeping the draft and attachments", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    host.api.on("GET", base, json(404, { error: "not_found" }));
    host.api.on("POST", files, {
      name: "notes.txt",
      path: "/uploads/notes.txt",
      size: 3,
    });
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);
    expect(shown.value()?.state?.errorKind).toBe("not-found");

    await client.call("chatView.setDraft", { ...named, draft: "Keep this draft" });
    await client.call("chatView.attach", {
      ...named,
      files: [{ name: "notes.txt", size: 3, bytes: new Uint8Array([1, 2, 3]) }],
    });
    await time.pass(100);

    const refused = client
      .call("chatView.send", { ...named, text: "Keep this draft" })
      .catch((error: unknown) => error);
    await time.pass(100);

    expect(await refused).toMatchObject({ code: "chat_refused" });
    expect(host.api.seen("POST", `${base}/messages`)).toEqual([]);
    expect(shown.value()?.state).toMatchObject({
      draft: "Keep this draft",
      draftAttachments: [{ name: "notes.txt", status: "uploaded" }],
      messages: [],
    });
    client.close();
  });

  it("refuses a send on a forbidden conversation, keeping the draft", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    host.api.on("GET", base, json(403, { error: "forbidden" }));
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);
    expect(shown.value()?.state?.errorKind).toBe("forbidden");

    await client.call("chatView.setDraft", { ...named, draft: "Private draft" });
    const refused = client
      .call("chatView.send", { ...named, text: "Private draft" })
      .catch((error: unknown) => error);
    await time.pass(100);

    expect(await refused).toMatchObject({ code: "chat_refused" });
    expect(host.api.seen("POST", `${base}/messages`)).toEqual([]);
    expect(shown.value()?.state).toMatchObject({
      draft: "Private draft",
      messages: [],
    });
    client.close();
  });

  it("still allows sending when initial read failed with a 500 server error", async () => {
    const { host, client, time, watch } = setup();
    echoSends(host);
    host.api.on("GET", base, json(500, { error: "server_error" }));
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);
    expect(shown.value()?.state?.errorKind).toBe("network");

    await client.call("chatView.setDraft", { ...named, draft: "Still sends" });
    await client.call("chatView.send", { ...named, text: "Still sends" });
    await time.pass(100);

    expect(bodies(host)).toEqual(["Still sends"]);
    client.close();
  });

  it("refuses chatView.retry after a conversation becomes not-found, keeping the failed row", async () => {
    const { host, client, time, watch } = setup();
    host.api.on("GET", base, json(500, { error: "server_error" }));
    host.api.on("POST", `${base}/messages`, json(500, { error: "server_error" }));
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);
    expect(shown.value()?.state?.errorKind).toBe("network");

    await client
      .call("chatView.send", { ...named, text: "Queued before 404" })
      .catch(() => undefined);
    await time.pass(100);
    const failed = shown.value()?.state?.messages.at(-1);
    expect(failed).toMatchObject({ delivery: "failed", text: "Queued before 404" });
    expect(host.api.seen("POST", `${base}/messages`)).toHaveLength(1);

    host.api.on("GET", base, json(404, { error: "not_found" }));
    await client.call("chatView.refresh", named);
    await time.pass(100);
    expect(shown.value()?.state?.errorKind).toBe("not-found");

    const refused = client
      .call("chatView.retry", { ...named, clientRequestId: failed!.clientRequestId! })
      .catch((error: unknown) => error);
    await time.pass(100);

    expect(await refused).toMatchObject({ code: "chat_refused" });
    expect(host.api.seen("POST", `${base}/messages`)).toHaveLength(1);
    expect(shown.value()?.state?.messages.at(-1)).toMatchObject({
      clientRequestId: failed!.clientRequestId,
      delivery: "failed",
      text: "Queued before 404",
    });
    client.close();
  });

  it("refuses chatView.retry after a conversation becomes forbidden, keeping the failed row", async () => {
    const { host, client, time, watch } = setup();
    host.api.on("GET", base, json(500, { error: "server_error" }));
    host.api.on("POST", `${base}/messages`, json(500, { error: "server_error" }));
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    await client
      .call("chatView.send", { ...named, text: "Queued before 403" })
      .catch(() => undefined);
    await time.pass(100);
    const failed = shown.value()?.state?.messages.at(-1);
    expect(failed).toMatchObject({ delivery: "failed" });
    expect(host.api.seen("POST", `${base}/messages`)).toHaveLength(1);

    host.api.on("GET", base, json(403, { error: "forbidden" }));
    await client.call("chatView.refresh", named);
    await time.pass(100);
    expect(shown.value()?.state?.errorKind).toBe("forbidden");

    const refused = client
      .call("chatView.retry", { ...named, clientRequestId: failed!.clientRequestId! })
      .catch((error: unknown) => error);
    await time.pass(100);

    expect(await refused).toMatchObject({ code: "chat_refused" });
    expect(host.api.seen("POST", `${base}/messages`)).toHaveLength(1);
    expect(shown.value()?.state?.messages.at(-1)).toMatchObject({
      clientRequestId: failed!.clientRequestId,
      delivery: "failed",
    });
    client.close();
  });

  it("still allows chatView.retry when the conversation has a network error", async () => {
    const { host, client, time, watch } = setup();
    host.api.on("GET", base, json(500, { error: "server_error" }));
    host.api.on("POST", `${base}/messages`, json(500, { error: "server_error" }));
    const shown = watch<ChatViewValue>(view);
    await time.pass(100);

    await client
      .call("chatView.send", { ...named, text: "Retry on network" })
      .catch(() => undefined);
    await time.pass(100);
    const failed = shown.value()?.state?.messages.at(-1);
    expect(failed).toMatchObject({ delivery: "failed" });
    expect(host.api.seen("POST", `${base}/messages`)).toHaveLength(1);

    echoSends(host);
    await client.call("chatView.retry", {
      ...named,
      clientRequestId: failed!.clientRequestId!,
    });
    await time.pass(100);

    expect(host.api.seen("POST", `${base}/messages`)).toHaveLength(2);
    expect(shown.value()?.state?.messages.at(-1)).toMatchObject({
      text: "Retry on network",
    });
    client.close();
  });

  it("refuses a send when the conversation becomes not-found during in-flight attachment intake", async () => {
    const desktop = new FakeDesktop();
    let answer!: (picked: ChatPickAnswer) => void;
    desktop.pick = () => new Promise((resolve) => (answer = resolve));
    const { host, core, client, time, watch } = setup({ desktop });
    const main = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    host.api.on("GET", base, json(500, { error: "server_error" }));
    echoSends(host);

    const shown = watch<ChatViewValue>(view);
    await time.pass(100);
    expect(shown.value()?.state?.errorKind).toBe("network");

    await client.call("chatView.setDraft", { ...named, draft: "Wait for intake" });
    const picking = client
      .call("chatView.pickAttachments", named)
      .catch((error: unknown) => error);
    await time.pass(100);
    expect(desktop.picks).toHaveLength(1);
    // Close the picker dialog so sendCommit enters drainAttachmentIntake and waits for settlement.
    await main.call("chat.intake.dialogClosed", {
      intakeId: desktop.picks[0]!.intakeId,
    });
    await time.pass(100);

    // Send starts while conversation is sendable (transient 500), passes the initial check,
    // and then blocks waiting for the in-flight attachment intake to settle.
    const refused = client
      .call("chatView.send", { ...named, text: "Wait for intake" })
      .catch((error: unknown) => error);
    await time.pass(100);
    expect(host.api.seen("POST", `${base}/messages`)).toEqual([]);

    // While intake is in flight, the channel's poll loop receives 404 and marks the conversation not-found.
    host.api.on("GET", base, json(404, { error: "not_found" }));
    await time.pass(5_000);
    expect(shown.value()?.state?.errorKind).toBe("not-found");

    // Intake settles cleanly, so sendCommit must enforce its post-drain availability check.
    answer({ cancelled: false, errors: [], items: [] });
    await time.pass(100);
    await picking;

    expect(await refused).toMatchObject({ code: "chat_refused" });
    expect(host.api.seen("POST", `${base}/messages`)).toEqual([]);
    expect(shown.value()?.state).toMatchObject({
      draft: "Wait for intake",
      messages: [],
    });
    main.close();
    client.close();
  });

  it("lets a window act only on its own views", async () => {
    const { client, time, watch } = setup();
    watch<ChatViewValue>(view);
    await time.pass(100);

    await expect(
      client.call("chatView.setDraft", { ...named, surface: "win_other", draft: "x" })
    ).rejects.toMatchObject({ code: "forbidden" });
    await expect(
      client.call("chatView.setDraft", { ...named, conversation: "cnv_2", draft: "x" })
    ).rejects.toMatchObject({ code: "not_retained" });
    client.close();
  });
});
