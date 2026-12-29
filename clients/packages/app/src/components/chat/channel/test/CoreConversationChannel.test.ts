import type { ChatViewValue } from "@comma/core/contract";
import {
  draftUploadPreviewRef,
  STALE_WARNING_BACKOFF_MS,
  idleConversationChannelState,
  MAX_ATTACHMENT_BYTES,
  type ChatMessage,
  type ConversationChannelState,
  type DraftAttachment,
} from "@comma/core/chat";
import { getNativeBridge } from "@comma/native-bridge";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { testProductLease } from "../../../../test/productInboxProjectionHarness";
import { CoreConversationChannel } from "../CoreConversationChannel";

const session = {
  sessionId: testProductLease.sessionId,
  audience: testProductLease.audience,
};

const pastedImage = () => {
  const data = new File([new ArrayBuffer(MAX_ATTACHMENT_BYTES + 1)], "shot.png");
  return { data, name: "shot.png", size: data.size };
};

const message = (messageId: string, text: string): ChatMessage => ({
  attachments: [],
  delivery: "sent",
  messageId,
  parts: [{ kind: "markdown", text }],
  refs: [],
  role: "assistant",
  source: "server",
  text,
});

/** A message still sending with one image, as the core shows it. */
const sentImage = (
  attachment: Partial<ChatMessage["attachments"][number]>
): ChatMessage => ({
  attachments: [{ blockType: "image", fileName: "photo.png", ...attachment }],
  clientRequestId: "req_1",
  delivery: "sending",
  messageId: "pending:req_1",
  parts: [{ kind: "markdown", text: "Look" }],
  refs: [],
  role: "user",
  source: "pending",
  text: "Look",
});

/**
 * The core's view of the conversation, as a test sets it (`show`), and the answers to the window's calls (`answer`,
 * by call name; a promise holds the answer back).
 */
function scriptView(answer: (name: string, params: unknown) => unknown = () => null) {
  let value: ChatViewValue | undefined;
  const views = { shown: 0 };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "chatView" ? value : undefined),
    calls: (name, params) => answer(name, params) ?? { revision: value?.revision ?? 0 },
    onSubscribe: () => (views.shown += 1),
    onUnsubscribe: () => (views.shown -= 1),
  });
  return {
    core,
    /** How many views of the conversation the window holds now. */
    views,
    show(
      state: Partial<ConversationChannelState> | null,
      {
        revision = 1,
        draftEpoch = 0,
        hosted,
        sessionId = session.sessionId,
      }: {
        revision?: number;
        draftEpoch?: number;
        hosted?: boolean;
        sessionId?: string;
      } = {}
    ) {
      value = {
        session: { ...session, sessionId },
        revision,
        draftEpoch,
        ...(hosted !== undefined ? { hosted } : {}),
        lease: { leaseId: "lease_1", subscriberId: "win_main:grp_1/cnv_1" },
        state: state && { ...idleConversationChannelState, status: "ready", ...state },
      };
      core.changed("chatView");
    },
  };
}

function open(
  core: ReturnType<typeof createScriptedCore>,
  initialState?: ConversationChannelState
) {
  const channel = new CoreConversationChannel({
    bridge: getNativeBridge(),
    client: core.client,
    conversationId: "cnv_1",
    groupId: "grp_1",
    ...(initialState ? { initialState } : {}),
    locale: "en",
    session: testProductLease,
    workspaceId: "wsp_1",
  });
  channel.start();
  return channel;
}

/** A file whose bytes read at once (a promise already settled), so a test waits on no I/O. */
const file = (name: string, text = "abc") => {
  const bytes = new TextEncoder().encode(text);
  return {
    data: { arrayBuffer: () => Promise.resolve(bytes.buffer) } as Blob,
    name,
    size: bytes.length,
  };
};

/** Lets every continuation already due run: the scripted core answers in microtasks, and nothing here waits on time. */
async function flush(rounds = 50) {
  for (let round = 0; round < rounds; round += 1) await Promise.resolve();
}

describe("a window's channel on a conversation", () => {
  it("reports loading while waiting for the core's first view instead of idle", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const view = scriptView();
    const channel = open(view.core);

    // Before the core delivers its first `chatView` snapshot, the started
    // unseeded channel is loading, never idle (which would paint EmptyThread).
    expect(channel.getSnapshot()).toMatchObject({
      connection: "connecting",
      conversation: undefined,
      messages: [],
      status: "loading",
    });

    view.show({ messages: [message("m1", "Loaded")] });
    await flush();
    expect(channel.getSnapshot()).toMatchObject({
      messages: [message("m1", "Loaded")],
      status: "ready",
    });

    channel.stop();
  });

  it("holds the view under a new thread scope before letting the old one go, keeping the draft", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const scopes: unknown[] = [];
    let value: ChatViewValue | undefined;
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "chatView" ? value : undefined),
      calls: () => ({ revision: 1 }),
      onSubscribe: (topic) => scopes.push(["+", topic.scope]),
      onUnsubscribe: (topic) => scopes.push(["-", topic.scope]),
    });
    const channel = new CoreConversationChannel({
      bridge: getNativeBridge(),
      client: core.client,
      conversationId: "cnv_1",
      groupId: "grp_1",
      locale: "en",
      scope: "main",
      session: testProductLease,
      workspaceId: "wsp_1",
    });
    channel.start();
    value = {
      session,
      revision: 1,
      draftEpoch: 0,
      lease: { leaseId: "lease_1", subscriberId: "win_main:grp_1/cnv_1" },
      state: {
        ...idleConversationChannelState,
        draft: "half written",
        status: "ready",
      },
    };
    core.changed("chatView");
    await flush();

    channel.setScope("all");
    channel.setScope("all");
    await flush();
    // The new view is held first: the core never sees the conversation let go between the two.
    expect(scopes).toEqual([
      ["+", "main"],
      ["+", "all"],
      ["-", "main"],
    ]);
    expect(channel.getSnapshot().draft).toBe("half written");

    channel.stop();
    await flush();
    expect(scopes.at(-1)).toEqual(["-", "all"]);
  });

  it("shows the core's view for its own session only, and lets the view go when it stops", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const view = scriptView();
    const channel = open(view.core);
    view.show({ messages: [message("m1", "Hi")] });
    await flush();
    expect(channel.getSnapshot().messages.map((m) => m.text)).toEqual(["Hi"]);

    view.show(
      { messages: [message("m2", "Another account's")] },
      { sessionId: "other" }
    );
    await flush();
    expect(channel.getSnapshot().messages.map((m) => m.text)).toEqual(["Hi"]);

    expect(view.views.shown).toBe(1);
    channel.stop();
    await flush();
    expect(view.views.shown).toBe(0);
  });

  it("tells no one of a view the core publishes again unchanged, as it does when another conversation moves", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const view = scriptView();
    const channel = open(view.core);
    const messages = [message("m1", "Hi")];
    view.show({ messages }, { revision: 1 });
    await flush();
    const shown = channel.getSnapshot();
    const listener = vi.fn();
    channel.subscribe(listener);

    // Another conversation moved the core's revision: this one's view comes back the same.
    view.show({ messages }, { revision: 2 });
    await flush();
    expect(listener).not.toHaveBeenCalled();
    expect(channel.getSnapshot()).toBe(shown);

    // A change to this conversation still shows.
    view.show({ messages: [...messages, message("m2", "There")] }, { revision: 3 });
    await flush();
    expect(listener).toHaveBeenCalledTimes(1);
    expect(channel.getSnapshot().messages.map((m) => m.text)).toEqual(["Hi", "There"]);
  });

  it("keeps an edit typed here until the core's draft is as new, so a late echo cannot restore deleted text", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const answers: ((receipt: unknown) => void)[] = [];
    const view = scriptView((name) =>
      name === "chatView.setDraft"
        ? new Promise((resolve) => answers.push(resolve))
        : null
    );
    const channel = open(view.core);
    view.show({ draft: "" }, { draftEpoch: 0 });
    await flush();

    channel.setDraft("Hello");
    channel.setDraft("");
    expect(channel.getSnapshot().draft).toBe("");
    // The core's echo of the first edit arrives before its answers.
    view.show({ draft: "Hello" }, { draftEpoch: 1 });
    await flush();
    expect(channel.getSnapshot().draft).toBe("");

    answers[0]!({ revision: 2, draftEpoch: 1 });
    answers[1]!({ revision: 3, draftEpoch: 2 });
    await flush();
    expect(channel.getSnapshot().draft).toBe("");
    view.show({ draft: "" }, { draftEpoch: 2, revision: 3 });
    await flush();
    expect(channel.getSnapshot().draft).toBe("");

    // Another window's edit, newer than any here, shows.
    view.show({ draft: "From another window" }, { draftEpoch: 3, revision: 4 });
    await flush();
    expect(channel.getSnapshot().draft).toBe("From another window");
  });

  it("paints a carried transcript until the core's is ready, keeping it beneath an error", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const carried = message("m-carried", "Carried history");
    const seed = {
      ...idleConversationChannelState,
      messages: [carried],
      serverMessages: [carried],
      status: "ready" as const,
    };
    const view = scriptView();
    const channel = open(view.core, seed);
    expect(channel.getSnapshot().messages).toEqual([carried]);
    expect(channel.getSnapshot().syncWarning).toBeUndefined();

    view.show({ status: "loading" });
    await flush();
    expect(channel.getSnapshot()).toMatchObject({
      messages: [carried],
      status: "ready",
      syncWarning: undefined,
    });

    view.show(
      { status: "error", errorKind: "network", lastBackoffMs: 4_000 },
      { revision: 2 }
    );
    await flush();
    expect(channel.getSnapshot()).toMatchObject({
      errorKind: "network",
      messages: [carried],
      status: "error",
      syncWarning: undefined,
    });

    view.show(
      {
        status: "error",
        errorKind: "network",
        lastBackoffMs: STALE_WARNING_BACKOFF_MS,
      },
      { revision: 3 }
    );
    await flush();
    expect(channel.getSnapshot()).toMatchObject({
      errorKind: "network",
      messages: [carried],
      status: "error",
      syncWarning: "stale",
    });

    view.show({ messages: [], serverMessages: [], status: "ready" }, { revision: 4 });
    await flush();
    expect(channel.getSnapshot().messages).toEqual([]);
  });

  it("shows a file it reads as uploading until the core shows it, and sends after it", async () => {
    installNativeBridgeMock({
      platform: "web",
      self: { role: "main-window", windowId: "win_main" },
    });
    const view = scriptView((name) =>
      name === "chatView.attach" ? { revision: 2 } : null
    );
    const channel = open(view.core);
    view.show({});
    await flush();

    channel.attachFiles([file("notes.txt")]);
    channel.send("See attached");
    expect(channel.getSnapshot().draftAttachments).toMatchObject([
      { name: "notes.txt", status: "uploading" },
    ]);
    await flush();
    // The file went first: the send waited for it.
    expect(view.core.sent.map(([name]) => name)).toEqual([
      "chatView.attach",
      "chatView.send",
    ]);
    expect(view.core.sentTo("chatView.attach")).toMatchObject([
      { files: [{ name: "notes.txt", size: 3, bytes: new Uint8Array([97, 98, 99]) }] },
    ]);
    // Answered, but the core has not shown it yet: the row stays.
    expect(channel.getSnapshot().draftAttachments).toHaveLength(1);

    const shown: DraftAttachment = {
      error: undefined,
      id: "att_1",
      isImage: false,
      name: "notes.txt",
      path: undefined,
      size: 3,
      status: "uploading",
    };
    view.show({ draftAttachments: [shown] }, { revision: 2 });
    await flush();
    expect(channel.getSnapshot().draftAttachments).toEqual([shown]);
  });

  it("shows a file it could not hand over as failed, retries it and removes it here", async () => {
    installNativeBridgeMock({
      platform: "web",
      self: { role: "main-window", windowId: "win_main" },
    });
    let refuse = true;
    const view = scriptView((name) => {
      if (name !== "chatView.attach") return null;
      if (refuse) throw new Error("The draft is full.");
      return { revision: 2 };
    });
    const channel = open(view.core);
    view.show({});
    await flush();

    channel.attachFiles([file("notes.txt")]);
    await flush();
    const [failed] = channel.getSnapshot().draftAttachments;
    expect(failed).toMatchObject({ status: "failed", error: "The draft is full." });

    refuse = false;
    channel.retryAttachment(failed!.id);
    await flush();
    expect(view.core.sentTo("chatView.attach")).toHaveLength(2);
    expect(channel.getSnapshot().draftAttachments).toMatchObject([
      { name: "notes.txt", status: "uploading" },
    ]);

    refuse = true;
    channel.attachFiles([file("other.txt")]);
    await flush();
    const other = channel
      .getSnapshot()
      .draftAttachments.find((row) => row.name === "other.txt")!;
    channel.removeAttachment(other.id);
    expect(channel.getSnapshot().draftAttachments.map((row) => row.name)).toEqual([
      "notes.txt",
    ]);
    expect(view.core.sentTo("chatView.removeAttachment")).toEqual([]);
  });

  it("sends under the id its sender follows it by", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const view = scriptView((name) =>
      name === "chatView.send" ? { revision: 2 } : null
    );
    const channel = open(view.core);
    view.show({});
    await flush();
    void channel.send("Rain", { clientRequestId: "request-of-a-widget" });
    await flush();
    expect(view.core.sentTo("chatView.send")).toMatchObject([
      { clientRequestId: "request-of-a-widget" },
    ]);
  });

  it("sends again a message the core lost as it started again, once the new core shows the view", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    let lost = true;
    const view = scriptView((name) =>
      name === "chatView.send" && lost
        ? new Promise(() => undefined)
        : name === "chatView.send"
          ? { revision: 2 }
          : null
    );
    const channel = open(view.core);
    view.show({});
    await flush();

    let sent = false;
    void Promise.resolve(channel.send("Still there?")).then(() => (sent = true));
    await flush();
    expect(view.core.sentTo("chatView.send")).toHaveLength(1);
    // The core goes (another tab ran it) before it answered: the new one forgot this window.
    lost = false;
    view.core.client.resume();
    await flush();
    const sends = view.core.sentTo("chatView.send") as { clientRequestId?: string }[];
    expect(sends).toHaveLength(2);
    expect(typeof sends[0]?.clientRequestId).toBe("string");
    expect(sends[0]?.clientRequestId?.length).toBeGreaterThan(0);
    expect(sends[1]?.clientRequestId).toBe(sends[0]?.clientRequestId);
    await flush();
    expect(sent).toBe(true);
  });

  it("keeps a sent image's thumbnail as its message reads it by the path it uploaded to", async () => {
    installNativeBridgeMock({
      platform: "web",
      self: { role: "main-window", windowId: "win_main" },
    });
    let nextObjectUrl = 0;
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockImplementation(() => `blob:preview-${++nextObjectUrl}`);
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const png = Uint8Array.from([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]);
    const view = scriptView((name) => (name === "chat.readGroupImage" ? png : null));
    const channel = open(view.core);
    const uploading: DraftAttachment = {
      error: undefined,
      id: "att_1",
      isImage: true,
      name: "photo.png",
      path: undefined,
      size: 12,
      status: "uploading",
    };
    view.show({ draftAttachments: [uploading] });
    await flush();

    // The Composer previews the upload from the bytes the core holds.
    const thumbnail = await channel.previewLocalFile(draftUploadPreviewRef("att_1"));
    expect(thumbnail?.url).toBe("blob:preview-1");
    expect(view.core.sentTo("chat.readGroupImage")).toMatchObject([
      { attachmentId: "att_1", groupId: "grp_1", source: "draft-upload" },
    ]);

    const path = "/uploads/AAAAAAAAAAAAAAAAAAAAAA-photo.png";
    view.show(
      { draftAttachments: [{ ...uploading, path, status: "uploaded" }] },
      { revision: 2 }
    );
    await flush();

    // Sent: the Composer's tile leaves and the message mounts in the same
    // commit, reading the image by its path.
    thumbnail?.release();
    const shown = await channel.previewLocalFile(path);
    await flush();
    expect(shown?.url).toBe(thumbnail?.url);
    expect(createObjectURL).toHaveBeenCalledOnce();
    expect(view.core.sentTo("chat.readGroupImage")).toHaveLength(1);
    expect(revokeObjectURL).not.toHaveBeenCalled();

    // Once nothing shows it, a later read of the path goes to the core again.
    shown?.release();
    await flush();
    expect(revokeObjectURL).toHaveBeenCalledWith("blob:preview-1");
    const reread = await channel.previewLocalFile(path);
    expect(reread?.url).toBe("blob:preview-2");
    expect(view.core.sentTo("chat.readGroupImage").at(-1)).toMatchObject({
      path,
      source: "group-file",
    });
    reread?.release();
    channel.stop();
    vi.restoreAllMocks();
  });

  it("keeps the thumbnail of an image sent while it uploaded once its message reads it by its path", async () => {
    installNativeBridgeMock({
      platform: "web",
      self: { role: "main-window", windowId: "win_main" },
    });
    let nextObjectUrl = 0;
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockImplementation(() => `blob:preview-${++nextObjectUrl}`);
    vi.spyOn(URL, "revokeObjectURL").mockImplementation(() => {});
    const png = Uint8Array.from([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]);
    const view = scriptView((name) => (name === "chat.readGroupImage" ? png : null));
    const channel = open(view.core);
    // Sent before the upload finished: the message shows from the bytes the core holds.
    view.show({ messages: [sentImage({ uploadingId: "att_1" })] });
    await flush();
    const uploading = await channel.previewLocalFile(draftUploadPreviewRef("att_1"));
    expect(uploading?.url).toBe("blob:preview-1");

    // Uploaded: the message reads the image by its path, in the commit that drops the upload's ref.
    const path = "/uploads/AAAAAAAAAAAAAAAAAAAAAA-photo.png";
    view.show({ messages: [sentImage({ workspacePath: path })] }, { revision: 2 });
    await flush();
    uploading?.release();
    const shown = await channel.previewLocalFile(path);
    await flush();

    expect(shown?.url).toBe(uploading?.url);
    expect(createObjectURL).toHaveBeenCalledOnce();
    expect(view.core.sentTo("chat.readGroupImage")).toHaveLength(1);
    shown?.release();
    channel.stop();
    vi.restoreAllMocks();
  });

  it("previews collaborative task images through chat.readGroupImage with conversationId", async () => {
    installNativeBridgeMock({
      platform: "web",
      self: { role: "main-window", windowId: "win_main" },
    });
    let nextObjectUrl = 0;
    vi.spyOn(URL, "createObjectURL").mockImplementation(
      () => `blob:task-preview-${++nextObjectUrl}`
    );
    vi.spyOn(URL, "revokeObjectURL").mockImplementation(() => {});
    const png = Uint8Array.from([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]);
    const view = scriptView((name) => (name === "chat.readGroupImage" ? png : null));
    const channel = open(view.core);
    view.show({});
    await flush();

    const taskUploadPath = "/task/cnv_1/uploads/AAAAAAAAAAAAAAAAAAAAAA-image.png";
    const uploaded = await channel.previewLocalFile(taskUploadPath);
    expect(uploaded?.url).toBe("blob:task-preview-1");
    expect(view.core.sentTo("chat.readGroupImage").at(-1)).toMatchObject({
      conversationId: "cnv_1",
      groupId: "grp_1",
      path: taskUploadPath,
      source: "group-file",
    });

    const taskFolderPath = "/task/charts/plot.png";
    const workerImage = await channel.previewLocalFile(taskFolderPath);
    expect(workerImage?.url).toBe("blob:task-preview-2");
    expect(view.core.sentTo("chat.readGroupImage").at(-1)).toMatchObject({
      conversationId: "cnv_1",
      groupId: "grp_1",
      path: taskFolderPath,
      source: "group-file",
    });

    uploaded?.release();
    workerImage?.release();
    channel.stop();
    vi.restoreAllMocks();
  });

  it("marks only station-hosted attachment previews as thumbnails", async () => {
    installNativeBridgeMock({
      platform: "web",
      self: { role: "main-window", windowId: "win_main" },
    });
    let nextObjectUrl = 0;
    vi.spyOn(URL, "createObjectURL").mockImplementation(
      () => `blob:thumb-flag-${++nextObjectUrl}`
    );
    vi.spyOn(URL, "revokeObjectURL").mockImplementation(() => {});
    const png = Uint8Array.from([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]);

    const hostedView = scriptView((name) =>
      name === "chat.readGroupImage" ? png : null
    );
    const hostedChannel = open(hostedView.core);
    hostedView.show({}, { hosted: true });
    await flush();
    const hostedAttachment = await hostedChannel.previewLocalFile({
      fileName: "station.png",
      index: 0,
      kind: "attachment",
      messageId: "msg_1",
    });
    expect(hostedAttachment?.isThumbnail).toBe(true);
    const hostedWorkspaceFile = await hostedChannel.previewLocalFile(
      "/task/charts/plot.png"
    );
    expect(hostedWorkspaceFile?.isThumbnail).toBeUndefined();
    hostedAttachment?.release();
    hostedWorkspaceFile?.release();
    hostedChannel.stop();

    const cloudView = scriptView((name) =>
      name === "chat.readGroupImage" ? png : null
    );
    const cloudChannel = open(cloudView.core);
    cloudView.show({});
    await flush();
    const cloudAttachment = await cloudChannel.previewLocalFile({
      fileName: "cloud.png",
      index: 0,
      kind: "attachment",
      messageId: "msg_2",
    });
    expect(cloudAttachment?.isThumbnail).toBeUndefined();
    cloudAttachment?.release();
    cloudChannel.stop();
    vi.restoreAllMocks();
  });

  it("hands Electron's Main files from disk with the view's lease and room, and sends only once Main attached them", async () => {
    let attached!: () => void;
    const pickAttachments = vi.fn(
      () =>
        new Promise((resolve) => {
          attached = () =>
            resolve({
              cancelled: false,
              errors: [],
              intakeId: "intake_1",
              revision: 2,
            });
        })
    );
    installNativeBridgeMock({
      chat: { pickAttachments } as never,
      platform: "electron",
      self: { role: "main-window", windowId: "win_main" },
    });
    const view = scriptView();
    const channel = open(view.core);
    view.show({});
    await flush();

    const dropped = new File(["abc"], "report.pdf");
    channel.attachFiles([{ data: dropped, name: "report.pdf", size: 3 }]);
    channel.send("Here it is");
    await flush();
    expect(pickAttachments).toHaveBeenCalledWith(
      expect.objectContaining({
        conversationId: "cnv_1",
        files: [dropped],
        groupId: "grp_1",
        leaseId: "lease_1",
        maxFiles: 50,
        maxUploadFiles: 8,
        subscriberId: "win_main:grp_1/cnv_1",
        surfaceId: "win_main",
        workspaceId: "wsp_1",
      })
    );
    expect(view.core.sentTo("chatView.send")).toEqual([]);

    attached();
    await flush();
    expect(view.core.sentTo("chatView.send")).toMatchObject([{ text: "Here it is" }]);
  });

  describe("an image too large for the server", () => {
    const fitted = new File(["small"], "shot.jpg", { type: "image/jpeg" });
    beforeEach(() => {
      vi.stubGlobal(
        "createImageBitmap",
        vi.fn(async () => ({ close: () => undefined, height: 10, width: 10 }))
      );
      vi.stubGlobal(
        "OffscreenCanvas",
        class {
          constructor(
            readonly width: number,
            readonly height: number
          ) {}
          getContext() {
            return {
              drawImage: () => undefined,
              getImageData: () => ({ data: new Uint8ClampedArray([0, 0, 0, 255]) }),
            };
          }
          async convertToBlob({ type }: { type: string }) {
            return type === "image/png"
              ? new Blob([new ArrayBuffer(MAX_ATTACHMENT_BYTES + 1)], { type })
              : fitted;
          }
        }
      );
    });
    afterEach(() => vi.unstubAllGlobals());

    it("goes to Main made to fit, ahead of a send", async () => {
      const picked = Promise.withResolvers<{ files: File[] }>();
      const pickAttachments = vi.fn(async (input: { files: File[] }) => {
        picked.resolve(input);
        return { cancelled: false, errors: [], intakeId: "intake_1", revision: 2 };
      });
      installNativeBridgeMock({
        chat: { pickAttachments } as never,
        platform: "electron",
        self: { role: "main-window", windowId: "win_main" },
      });
      const view = scriptView();
      const channel = open(view.core);
      view.show({});
      await flush();

      channel.attachFiles([pastedImage()]);
      channel.send("Here it is");
      const { files } = await picked.promise;
      expect(files[0]).toMatchObject({ name: "shot.jpg", size: fitted.size });
      await flush();
      expect(view.core.sentTo("chatView.send")).toMatchObject([{ text: "Here it is" }]);
    });

    it("is read here made to fit", async () => {
      installNativeBridgeMock({
        platform: "web",
        self: { role: "main-window", windowId: "win_main" },
      });
      const attached = Promise.withResolvers<void>();
      const view = scriptView((name) => {
        if (name !== "chatView.attach") return null;
        attached.resolve();
        return { revision: 2 };
      });
      const channel = open(view.core);
      view.show({});
      await flush();

      channel.attachFiles([pastedImage()]);
      await attached.promise;
      expect(view.core.sentTo("chatView.attach")).toMatchObject([
        { files: [{ name: "shot.jpg", size: fitted.size }] },
      ]);
    });
  });

  it("writes the paths of dropped folders into the draft after its text, attaching nothing for them", async () => {
    const pickAttachments = vi.fn(async () => ({
      cancelled: false,
      errors: [],
      folderPaths: ["/Users/me/SiriStudy", "/Users/me/Other"],
      intakeId: "intake_1",
      revision: 2,
    }));
    installNativeBridgeMock({
      chat: { pickAttachments } as never,
      platform: "electron",
      self: { role: "main-window", windowId: "win_main" },
    });
    const view = scriptView();
    const channel = open(view.core);
    view.show({ draft: "Look at" });
    await flush();

    const folder = new File([], "SiriStudy");
    channel.attachFiles([{ data: folder, name: "SiriStudy", size: 0 }]);
    await flush();

    expect(view.core.sentTo("chatView.setDraft")).toMatchObject([
      { draft: "Look at /Users/me/SiriStudy /Users/me/Other" },
    ]);
    expect(channel.getSnapshot().draft).toBe(
      "Look at /Users/me/SiriStudy /Users/me/Other"
    );
    expect(channel.getSnapshot().draftAttachments).toEqual([]);
  });

  it("forwards hidden attachedTexts in ChatSendOptions to chatView.send", async () => {
    const view = scriptView();
    const channel = open(view.core);
    view.show({});
    await flush();

    channel.send("Refresh Weather", {
      attachedTexts: [{ source: "home_widget", text: "target_widget_id: hwg_123" }],
    });
    await flush();

    expect(view.core.sentTo("chatView.send")).toMatchObject([
      {
        text: "Refresh Weather",
        attachedTexts: [{ source: "home_widget", text: "target_widget_id: hwg_123" }],
      },
    ]);
  });
});
