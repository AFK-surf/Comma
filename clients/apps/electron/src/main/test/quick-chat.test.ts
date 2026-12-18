import type { ChildProcessWithoutNullStreams } from "node:child_process";
import { EventEmitter } from "node:events";
import { PassThrough } from "node:stream";
import type {
  ProductInboxListResult,
  QuickChatMessage,
  WorkspacesValue,
} from "@comma/core/contract";
import type { NotchHostEvent, NotchTaskItem } from "@comma/native-bridge";
import {
  signedInSessionSnapshotSchema,
  signedOutSessionSnapshotSchema,
} from "@comma/session-contract";
import type { CommaLocale } from "@comma/i18n";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { realMainClock } from "../clock";
import { PointToAskController } from "../point-to-ask";
import { QuickChatService, type QuickChatServiceOptions } from "../quick-chat";

vi.mock("electron-log/main", () => ({
  default: { warn: vi.fn() },
}));

const requestId = "0f8fad5b-d9cb-469f-a165-70867728950e";
/** The n-th of many requests, in the helper's id shape. */
const nthRequest = (n: number) => String(n).padStart(16, "r");
const click = (fixture: ReturnType<typeof createFixture>, id: string) =>
  fixture.emitNotch({ payload: { action: "task:open", value: id }, type: "action" });

const signedIn = (generation: number, kind?: "guest" | "registered") =>
  signedInSessionSnapshotSchema.parse({
    contractVersion: 1,
    authority: { authorityInstanceId: "main", kind: "electron_main" },
    cleanup: { revocation: "idle" },
    generation,
    revision: generation,
    phase: "signed_in",
    principal: {
      email: "ada@example.test",
      userId: "user-1",
      ...(kind ? { kind } : {}),
    },
    session: {
      audience: "https://api.example.test",
      expiresAtEpochSeconds: 1_900_000_000,
      sessionId: `session-${generation}`,
    },
  });

const signedOut = (generation: number) =>
  signedOutSessionSnapshotSchema.parse({
    contractVersion: 1,
    authority: { authorityInstanceId: "main", kind: "electron_main" },
    cleanup: { revocation: "idle" },
    generation,
    revision: generation,
    phase: "signed_out",
    principal: null,
    reason: "user_signed_out",
    session: null,
  });

function list(
  items: Array<{
    id: string;
    status: string;
    title: string;
    latestAgentText?: string;
    parentMessageId?: string;
    statusBucket?: "in_progress" | "done";
    workspaceId?: string;
  }>
): ProductInboxListResult {
  return {
    activeWorkspaceId: "workspace-1",
    items: items.map(
      ({
        id,
        status,
        title,
        latestAgentText,
        parentMessageId,
        statusBucket,
        workspaceId,
      }) => ({
        ...(latestAgentText !== undefined ? { latestAgentText } : {}),
        ...(parentMessageId ? { parentMessageId } : {}),
        ...(statusBucket ? { statusBucket } : {}),
        conversationId: id.split(":")[1]!,
        groupId: id.split(":")[0]!,
        id,
        kind: "agent_task",
        source: "salix.conversation",
        status,
        title,
        updatedAt: 1,
        workspaceId: workspaceId ?? "workspace-1",
        workspaceName: "Ada",
      })
    ),
    source: "live-sync",
    workspaces: [{ group_id: "group-1", id: "workspace-1", name: "Ada" }],
  };
}

function deferred<Value>() {
  let resolve!: (value: Value) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<Value>((onResolve, onReject) => {
    resolve = onResolve;
    reject = onReject;
  });
  return { promise, reject, resolve };
}

function createFixture(overrides: Partial<QuickChatServiceOptions> = {}) {
  const hosts: FakeQuickChatHost[] = [];
  const shown: Array<{ items: NotchTaskItem[]; notify: boolean | undefined }> = [];
  const notchListeners = new Set<(event: NotchHostEvent) => void>();
  let locale: CommaLocale = "en";
  let listListener: ((list: ProductInboxListResult) => void) | undefined;
  let workspacesListener: ((value: WorkspacesValue) => void) | undefined;
  const unsubscribeTasks = vi.fn(() => {
    listListener = undefined;
  });
  const sendMessage = vi.fn(
    (_params: { client_request_id: string; text: string }) =>
      deferred<QuickChatMessage>().promise
  );
  const prepareMessage = vi.fn(
    (_params: { client_request_id: string; text: string; workspace: string }) =>
      Promise.resolve<unknown>(null)
  );
  const failPreparation = vi.fn(
    (_params: { client_request_id: string; workspace: string }) =>
      Promise.resolve<unknown>(null)
  );
  const transcribe = vi.fn(
    (_audio: Uint8Array, _purpose: "dictation" | "quick_chat_send") =>
      deferred<string>().promise
  );
  const notch = {
    close: vi.fn(),
    onEvent: (listener: (event: NotchHostEvent) => void) => {
      notchListeners.add(listener);
      return () => notchListeners.delete(listener);
    },
    setMainTasks: vi.fn(
      (items: readonly NotchTaskItem[], options?: { notify?: boolean }) => {
        shown.push({ items: [...items], notify: options?.notify });
      }
    ),
    showsMainTask: vi.fn(() => true),
  };
  const selectWorkspace = vi.fn(
    (_workspace: string): Promise<unknown> => Promise.resolve(null)
  );
  const openRoute = vi.fn();
  const service = new QuickChatService({
    sendMessage,
    prepareMessage,
    failPreparation,
    hostPath: "/comma/QuickChatHost",
    isTestRun: () => false,
    locale: () => locale,
    notch,
    clock: { ...realMainClock, now: () => 1_787_563_260_000 },
    openRoute,
    osRelease: () => "25.6.0",
    pathExists: () => true,
    platform: "darwin",
    productName: "Comma",
    spawnHost: () => {
      const host = new FakeQuickChatHost();
      hosts.push(host);
      return host as unknown as ChildProcessWithoutNullStreams;
    },
    selectWorkspace,
    subscribeTasks: (listener) => {
      listListener = listener;
      return unsubscribeTasks;
    },
    subscribeWorkspaces: (listener) => {
      workspacesListener = listener;
      return () => {
        workspacesListener = undefined;
      };
    },
    transcribe,
    ...overrides,
  });
  return {
    sendMessage,
    prepareMessage,
    failPreparation,
    transcribe,
    hosts,
    notch,
    openRoute,
    selectWorkspace,
    /** The Task list in focus, and the workspaces it names with the one the app works in. */
    publishList: (value: ProductInboxListResult) => {
      listListener?.(value);
      workspacesListener?.({
        status: "ready",
        activeWorkspaceId: value.activeWorkspaceId ?? null,
        workspaces: (value.workspaces ?? []).map((w) => ({
          id: w.id,
          groupId: w.group_id,
          name: w.name,
        })),
      });
    },
    publishWorkspaces: (value: WorkspacesValue) => workspacesListener?.(value),
    service,
    setLocale: (next: CommaLocale) => {
      locale = next;
    },
    emitNotch: (event: NotchHostEvent) => {
      for (const listener of notchListeners) listener(event);
    },
    lastShown: () => shown.at(-1),
    shown,
    unsubscribeTasks,
  };
}

/**
 * A running helper that said it is ready, with its first `configure` read,
 * and (unless `list: false`) the Task list naming the workspace in focus.
 */
async function readyHost(
  fixture: ReturnType<typeof createFixture>,
  { list: listed = true }: { list?: boolean } = {}
) {
  fixture.service.sessionChanged(signedIn(1));
  const host = fixture.hosts.at(-1)!;
  host.emitEvent({ type: "ready" });
  await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });
  if (listed) fixture.publishList(list([]));
  return host;
}

describe("QuickChatService", () => {
  it("preempts voice call, sends listenCua, then delivers cuaStatus in order for that listening", async () => {
    const order: string[] = [];
    let service: { tellCua(c: unknown): void } | undefined;
    const cua = {
      workspace: () => "ws_a",
      preemptVoiceCall: vi.fn(() => {
        order.push("preemptVoiceCall");
      }),
      // As QuickCua.listen: #changed(true) tells the overlay's run synchronously.
      listen: vi.fn((epoch: number) => {
        order.push("listen");
        service!.tellCua({
          type: "cuaStatus",
          steps: [{ text: "Opening Calendar", state: "working" }],
          running: 1,
          epoch,
        });
      }),
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true } as never);
    service = fixture.service as never;
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await host.nextCommand();
    expect(fixture.service.listenCua()).toBe(true);
    // The helper drops a status whose epoch it was not yet told (QuickCuaController.receive guard).
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 1 });
    expect(await host.nextCommand()).toMatchObject({
      type: "cuaStatus",
      epoch: 1,
      running: 1,
    });
    expect(order).toEqual(["preemptVoiceCall", "listen"]);
  });

  // Stopping a helper and restarting one set timers; they run on the test clock.
  beforeEach(() => {
    vi.useFakeTimers();
  });

  it("starts no helper before macOS 26, for a guest, or in a test run", () => {
    const older = createFixture({ osRelease: () => "24.6.0" });
    older.service.sessionChanged(signedIn(1));
    const guest = createFixture();
    guest.service.sessionChanged(signedIn(1, "guest"));
    const testRun = createFixture({ isTestRun: undefined });
    testRun.service.sessionChanged(signedIn(1));

    expect(older.hosts).toHaveLength(0);
    expect(guest.hosts).toHaveLength(0);
    expect(testRun.hosts).toHaveLength(0);
  });

  it("starts Windows' native helper from Windows 10 2004 and tells it Comma's AppUserModelID", async () => {
    const started: Array<{
      path: string;
      args: readonly string[];
      env: NodeJS.ProcessEnv;
      host: FakeQuickChatHost;
    }> = [];
    const windows = (osRelease: string) =>
      createFixture({
        hostPath: "C:/Comma/resources/native/win32/x64/QuickChatHost.exe",
        appUserModelId: "surf.comma.desktop",
        osRelease: () => osRelease,
        platform: "win32",
        spawnHost: (path, env, args) => {
          const host = new FakeQuickChatHost();
          started.push({ path, args, env, host });
          return host as unknown as ChildProcessWithoutNullStreams;
        },
      });
    windows("10.0.18363").service.sessionChanged(signedIn(1));
    expect(started).toHaveLength(0);

    windows("10.0.26100").service.sessionChanged(signedIn(1));
    expect(started).toHaveLength(1);
    expect(started[0]).toMatchObject({
      path: "C:/Comma/resources/native/win32/x64/QuickChatHost.exe",
      args: [],
    });
    // What a Windows program needs to start, and nothing of Main's own.
    expect(Object.keys(started[0]!.env)).not.toContain("LANG");
    const host = started[0]!.host;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({
      type: "configure",
      appUserModelId: "surf.comma.desktop",
    });
  });

  it("shows a send immediately, then opens its acknowledged Home without inventing a Task", async () => {
    const fixture = createFixture();
    const sent = deferred<QuickChatMessage>();
    fixture.sendMessage.mockReturnValueOnce(sent.promise);
    const host = await readyHost(fixture);
    const id = `quick-chat:${requestId}`;
    const submit = {
      requestId,
      text: "Plan the design review for Friday",
      type: "submit",
    };
    host.emitEvent(submit);
    expect(fixture.lastShown()).toEqual({
      items: [
        expect.objectContaining({
          id,
          title: "Plan the design review for Friday",
          status: "in_progress",
          subtitle: "Sending…",
        }),
      ],
      notify: true,
    });
    expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      text: submit.text,
      workspace: "workspace-1",
    });
    sent.resolve({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-1",
    });
    await expect(host.nextCommand()).resolves.toEqual({
      ok: true,
      requestId,
      type: "result",
    });
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id,
        conversationId: "home-1",
        title: "Plan the design review for Friday",
        status: "sent",
        subtitle: "Sent",
      }),
    ]);
    // Neither a duplicate helper event nor an unrelated Task can change this receipt.
    host.emitEvent(submit);
    fixture.publishList(
      list([{ id: "group-1:unrelated", status: "active", title: "Another task" }])
    );
    expect(fixture.sendMessage).toHaveBeenCalledTimes(1);
    // A sent message opens Home, once the app works in the workspace it went to.
    const selected = deferred<unknown>();
    fixture.selectWorkspace.mockReturnValueOnce(selected.promise);
    click(fixture, id);
    expect(fixture.selectWorkspace).toHaveBeenCalledExactlyOnceWith("workspace-1");
    expect(fixture.openRoute).not.toHaveBeenCalled();
    selected.resolve(null);
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.openRoute).toHaveBeenCalledExactlyOnceWith(
      "/?workspace=workspace-1"
    );
    fixture.setLocale("zh-CN");
    fixture.service.localeChanged();
    expect(fixture.lastShown()?.items[0]?.title).toBe(submit.text);
    expect(fixture.lastShown()?.items[0]?.subtitle).toBe("已发送");
    fixture.service.close();
  });

  it("opens Home for a sent message even when its workspace cannot be selected", async () => {
    const fixture = createFixture();
    fixture.sendMessage.mockResolvedValue({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-1",
    });
    fixture.selectWorkspace.mockRejectedValueOnce(new Error("signed out"));
    const host = await readyHost(fixture);
    host.emitEvent({ requestId, text: "Plan the design review", type: "submit" });
    await expect(host.nextCommand()).resolves.toMatchObject({
      type: "result",
      ok: true,
    });

    click(fixture, `quick-chat:${requestId}`);
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.openRoute).toHaveBeenCalledExactlyOnceWith(
      "/?workspace=workspace-1"
    );
    fixture.service.close();
  });

  it("turns a sent message into the Task the Router made of it, in the same row", async () => {
    const fixture = createFixture();
    fixture.sendMessage.mockResolvedValue({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-1",
    });
    const host = await readyHost(fixture);
    const id = `quick-chat:${requestId}`;
    host.emitEvent({
      requestId,
      text: "Plan the design review for Friday",
      type: "submit",
    });
    await expect(host.nextCommand()).resolves.toMatchObject({
      type: "result",
      ok: true,
    });
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({ id, status: "sent", subtitle: "Sent" }),
    ]);

    // The Router answers the message with a Task: the row becomes that Task.
    const task = {
      id: "group-1:task-1",
      parentMessageId: "message-1",
      status: "active",
      statusBucket: "in_progress" as const,
      title: "Design review",
    };
    fixture.publishList(list([task]));
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id,
        standsFor: "group-1:task-1",
        conversationId: "task-1",
        groupId: "group-1",
        status: "in_progress",
        subtitle: "",
        title: "Design review",
      }),
    ]);
    expect(fixture.lastShown()?.items[0]?.progressText).toBeUndefined();

    // Latest agent text updates the bound Task row with normalized progress and survives locale changes.
    fixture.publishList(
      list([
        {
          ...task,
          latestAgentText: "  Drafting\nagenda   for Friday  ",
          title: "Friday design review",
        },
      ])
    );
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id,
        progressText: "Drafting agenda for Friday",
        subtitle: "Drafting agenda for Friday",
        title: "Friday design review",
      }),
    ]);

    fixture.setLocale("zh-CN");
    fixture.service.localeChanged();
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id,
        progressText: "Drafting agenda for Friday",
        subtitle: "Drafting agenda for Friday",
        title: "Friday design review",
      }),
    ]);

    // The row is that Task now: a click makes its workspace the app's, then opens the Task's chat, not Home.
    click(fixture, id);
    expect(fixture.selectWorkspace).toHaveBeenCalledExactlyOnceWith("workspace-1");
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.openRoute).toHaveBeenCalledExactlyOnceWith(
      "/inbox/workspace-1/group-1/task-1"
    );

    // A Task that stops running leaves the Notch, as the renderer's rows do.
    fixture.publishList(list([{ ...task, status: "done", statusBucket: "done" }]));
    expect(fixture.lastShown()?.items).toEqual([]);
    fixture.service.close();
  });

  it("omits personal prefix on bound Task rows and keeps team workspace names without shimmering bare names", async () => {
    const fixture = createFixture();
    const workspaces: WorkspacesValue = {
      status: "ready",
      activeWorkspaceId: "workspace-1",
      workspaces: [
        { id: "workspace-1", groupId: "group-1", name: "Ada", kind: "standard" },
        {
          id: "workspace-2",
          groupId: "group-2",
          name: "Team",
          kind: "team",
          orgName: "Acme",
        },
      ],
    };
    fixture.sendMessage
      .mockResolvedValueOnce({
        workspace_id: "workspace-1",
        group_id: "group-1",
        conversation_id: "home-1",
        message_id: "msg-personal",
      })
      .mockResolvedValueOnce({
        workspace_id: "workspace-2",
        group_id: "group-2",
        conversation_id: "home-2",
        message_id: "msg-team",
      });
    const host = await readyHost(fixture, { list: false });
    fixture.publishWorkspaces(workspaces);

    const personalReq = nthRequest(1);
    host.emitEvent({ requestId: personalReq, text: "Check alerts", type: "submit" });
    await expect(host.nextCommand()).resolves.toMatchObject({
      type: "result",
      ok: true,
    });
    // Before binding to a Task, delivery feedback still shows the personal workspace label.
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id: `quick-chat:${personalReq}`,
        status: "sent",
        subtitle: "Personal · Sent",
      }),
    ]);

    fixture.publishWorkspaces({ ...workspaces, activeWorkspaceId: "workspace-2" });
    const teamReq = nthRequest(2);
    host.emitEvent({ requestId: teamReq, text: "Sync roadmap", type: "submit" });
    await expect(host.nextCommand()).resolves.toMatchObject({
      type: "result",
      ok: true,
    });

    // Bind both rows to running Tasks: personal has progress (no "Personal · "), team has no progress ("Acme" alone, no hasProgress).
    fixture.publishList(
      list([
        {
          id: "group-1:task-p",
          latestAgentText: "Inspecting alert logs",
          parentMessageId: "msg-personal",
          status: "active",
          statusBucket: "in_progress",
          title: "Check alerts",
          workspaceId: "workspace-1",
        },
        {
          id: "group-2:task-t",
          parentMessageId: "msg-team",
          status: "active",
          statusBucket: "in_progress",
          title: "Sync roadmap",
          workspaceId: "workspace-2",
        },
      ])
    );
    fixture.publishWorkspaces(workspaces);
    const items = fixture.lastShown()?.items ?? [];
    const personalRow = items.find((i) => i.id === `quick-chat:${personalReq}`);
    const teamRow = items.find((i) => i.id === `quick-chat:${teamReq}`);
    expect(personalRow).toMatchObject({
      progressText: "Inspecting alert logs",
      subtitle: "Inspecting alert logs",
    });
    expect(teamRow).toMatchObject({ subtitle: "Acme" });
    expect(teamRow?.progressText).toBeUndefined();

    // Once the team Task gets progress, it shows "Acme · <progress>" with progressText set to the raw step.
    fixture.publishList(
      list([
        {
          id: "group-1:task-p",
          latestAgentText: "Inspecting alert logs",
          parentMessageId: "msg-personal",
          status: "active",
          statusBucket: "in_progress",
          title: "Check alerts",
          workspaceId: "workspace-1",
        },
        {
          id: "group-2:task-t",
          latestAgentText: "Comparing milestone dates",
          parentMessageId: "msg-team",
          status: "active",
          statusBucket: "in_progress",
          title: "Sync roadmap",
          workspaceId: "workspace-2",
        },
      ])
    );
    fixture.publishWorkspaces(workspaces);
    const updatedTeam = fixture
      .lastShown()
      ?.items.find((i) => i.id === `quick-chat:${teamReq}`);
    expect(updatedTeam).toMatchObject({
      progressText: "Comparing milestone dates",
      subtitle: "Acme · Comparing milestone dates",
    });

    // When a team Task's progress equals its team name, it collapses to the bare team name with progressText cleared,
    // and counts a lost team workspace the same way workspace-label does.
    fixture.publishList(
      list([
        {
          id: "group-2:task-t",
          latestAgentText: "Acme",
          parentMessageId: "msg-team",
          status: "active",
          statusBucket: "in_progress",
          title: "Sync roadmap",
          workspaceId: "workspace-2",
        },
      ])
    );
    fixture.publishWorkspaces({
      status: "ready",
      activeWorkspaceId: "workspace-1",
      workspaces: [
        { id: "workspace-1", groupId: "group-1", name: "Ada", kind: "standard" },
      ],
      lost: {
        id: "workspace-2",
        groupId: "group-2",
        name: "Team",
        kind: "team",
        orgName: "Acme",
      },
    });
    const collapsedTeam = fixture
      .lastShown()
      ?.items.find((i) => i.id === `quick-chat:${teamReq}`);
    expect(collapsedTeam).toMatchObject({ subtitle: "Acme" });
    expect(collapsedTeam?.progressText).toBeUndefined();
    fixture.service.close();
  });

  it("sends the server's transcript after the text the audio continued", async () => {
    const fixture = createFixture();
    fixture.sendMessage.mockResolvedValue({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-1",
    });
    const heard = deferred<string>();
    fixture.transcribe.mockReturnValueOnce(heard.promise);
    const host = await readyHost(fixture);
    fixture.publishList(list([]));

    host.emitEvent({
      audio: Buffer.from("m4a audio").toString("base64"),
      draft: "帮我",
      requestId,
      text: "帮我把 Githop上那个评论总结一下",
      type: "submit",
    });
    // The helper's local words appear immediately; sending waits for the server transcript.
    expect(fixture.lastShown()?.items[0]?.title).toBe(
      "帮我把 Githop上那个评论总结一下"
    );
    expect(new TextDecoder().decode(fixture.transcribe.mock.calls[0]![0])).toBe(
      "m4a audio"
    );
    // A send's audio waits for its turn at the server, unlike a pause's.
    expect(fixture.transcribe.mock.calls[0]![1]).toBe("quick_chat_send");
    expect(fixture.sendMessage).not.toHaveBeenCalled();

    heard.resolve(" 把 GitHub 上那个评论总结一下\n");
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenCalledWith({
      client_request_id: requestId,
      text: "帮我把 GitHub 上那个评论总结一下",
      workspace: "workspace-1",
    });
    expect(fixture.lastShown()?.items[0]?.title).toBe(
      "帮我把 GitHub 上那个评论总结一下"
    );

    // Latin words keep a space between the draft and the server's words.
    const next = "1b4e28ba-2fa1-11d2-883f-0016d3cca427";
    fixture.transcribe.mockResolvedValueOnce("and remind me at three");
    host.emitEvent({
      audio: "bTRh",
      draft: "Book the room",
      requestId: next,
      text: "Book the room and remind me",
      type: "submit",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: next,
      text: "Book the room and remind me at three",
      workspace: "workspace-1",
    });

    // Chinese and a Latin word get one space, as the helper writes them.
    const third = "2c5f39cb-3fa2-42e3-994f-1127e4ddb538";
    fixture.transcribe.mockResolvedValueOnce("Kevin 下午开个 sync");
    host.emitEvent({
      audio: "bTRh",
      draft: "提醒我约",
      requestId: third,
      text: "提醒我约 Kevin",
      type: "submit",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: third,
      text: "提醒我约 Kevin 下午开个 sync",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("shows preparation immediately, then sends the finished words once in the same row", async () => {
    const fixture = createFixture();
    const created = deferred<QuickChatMessage>();
    fixture.sendMessage.mockReturnValueOnce(created.promise);
    const host = await readyHost(fixture);
    const id = `quick-chat:${requestId}`;
    const preparing = { requestId, text: "Plan the revue", type: "preparing" };
    host.emitEvent(preparing);
    host.emitEvent(preparing);

    expect(fixture.shown).toEqual([
      {
        items: [
          expect.objectContaining({
            id,
            title: "Plan the revue",
            status: "in_progress",
          }),
        ],
        notify: true,
      },
    ]);
    expect(fixture.sendMessage).not.toHaveBeenCalled();

    const submit = {
      prepared: true,
      requestId,
      text: "Plan the review",
      type: "submit",
    };
    host.emitEvent(submit);
    host.emitEvent(submit);
    host.emitEvent(preparing);
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({ id, title: "Plan the review", status: "in_progress" }),
    ]);
    expect(fixture.shown.filter((update) => update.notify)).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    expect(fixture.transcribe).not.toHaveBeenCalled();

    created.resolve({
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-1",
      workspace_id: "workspace-1",
    });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: true, requestId });
    host.emitEvent(submit);
    host.emitEvent(preparing);
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fixture.sendMessage).toHaveBeenCalledTimes(1);
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id: `quick-chat:${requestId}`,
        title: "Plan the review",
        status: "sent",
      }),
    ]);
    expect(host.queuedCommands()).toEqual([]);
    fixture.service.close();
  });

  it("shows preparing words in Home from Return, replaces them, and sends only after Home has them", async () => {
    const fixture = createFixture();
    const shownInHome = deferred<unknown>();
    fixture.prepareMessage
      .mockReturnValueOnce(Promise.resolve(null))
      .mockReturnValueOnce(shownInHome.promise);
    const host = await readyHost(fixture);
    host.emitEvent({ requestId, text: "Plan the revue", type: "preparing" });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.prepareMessage.mock.calls).toEqual([
      [
        {
          client_request_id: requestId,
          text: "Plan the revue",
          workspace: "workspace-1",
        },
      ],
    ]);

    host.emitEvent({
      requestId,
      text: "Plan the revue\ntomorrow",
      type: "preparing",
      update: true,
    });
    host.emitEvent({
      prepared: true,
      requestId,
      text: "Plan the review tomorrow",
      type: "submit",
    });
    await vi.advanceTimersByTimeAsync(0);
    // Home keeps the words whole; the Notch's title is their one line.
    expect(fixture.prepareMessage).toHaveBeenLastCalledWith({
      client_request_id: requestId,
      text: "Plan the revue\ntomorrow",
      workspace: "workspace-1",
    });
    expect(fixture.sendMessage).not.toHaveBeenCalled();

    shownInHome.resolve(null);
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      text: "Plan the review tomorrow",
      workspace: "workspace-1",
    });
    expect(fixture.failPreparation).not.toHaveBeenCalled();
    fixture.service.close();
  });

  it("ends the held Home message when Quick Chat stops while its preparation call is pending", async () => {
    const fixture = createFixture();
    const shownInHome = deferred<unknown>();
    fixture.prepareMessage.mockReturnValueOnce(shownInHome.promise);
    const host = await readyHost(fixture);
    host.emitEvent({ requestId, text: "Book a table", type: "preparing" });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.prepareMessage).toHaveBeenCalledOnce();
    host.emitEvent({
      prepared: true,
      requestId,
      text: "Book a table for four",
      type: "submit",
    });
    fixture.service.setEnabled(false);
    shownInHome.resolve(null);
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    expect(fixture.failPreparation).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("ends the message Home shows when its preparation fails or Quick Chat stops, and only then", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    const second = nthRequest(2);
    const third = nthRequest(3);
    host.emitEvent({ requestId, text: "Too slow", type: "preparing" });
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fixture.failPreparation.mock.calls).toEqual([
      [{ client_request_id: requestId, workspace: "workspace-1" }],
    ]);

    // A rejected send can fail before the core starts transmission, so end any held message too.
    fixture.sendMessage.mockRejectedValueOnce(new Error("offline"));
    host.emitEvent({ requestId: second, text: "Sent words", type: "preparing" });
    host.emitEvent({
      prepared: true,
      requestId: second,
      text: "Sent words",
      type: "submit",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenCalledOnce();
    expect(fixture.failPreparation).toHaveBeenCalledTimes(2);

    host.emitEvent({ requestId: third, text: "Still preparing", type: "preparing" });
    await vi.advanceTimersByTimeAsync(0);
    fixture.service.setEnabled(false);
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.failPreparation.mock.calls.at(-1)).toEqual([
      { client_request_id: third, workspace: "workspace-1" },
    ]);
    expect(fixture.failPreparation).toHaveBeenCalledTimes(3);
    fixture.service.close();
  });

  it("shows nothing in Home for words whose workspace the list has not named yet", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture, { list: false });
    host.emitEvent({ requestId, text: "Plan the review", type: "preparing" });
    host.emitEvent({
      prepared: true,
      requestId,
      text: "Plan the review",
      type: "submit",
    });
    fixture.publishList(list([]));
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.prepareMessage).not.toHaveBeenCalled();
    expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("bounds preparation from Return, keeps a retryable row and rejects late prepared words", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    const id = `quick-chat:${requestId}`;
    const preparing = { requestId, text: "Plan the review", type: "preparing" };
    host.emitEvent(preparing);
    await vi.advanceTimersByTimeAsync(20_000);
    host.emitEvent(preparing);
    host.emitEvent({
      requestId,
      text: "Plan the review tomorrow",
      type: "preparing",
      update: true,
    });
    await vi.advanceTimersByTimeAsync(10_000);
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false, requestId });
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id,
        status: "failed",
        title: "Plan the review tomorrow",
        subtitle: "Send failed, click to try again",
      }),
    ]);

    const late = {
      prepared: true,
      requestId,
      text: "Late corrected words",
      type: "submit",
    };
    host.emitEvent(late);
    host.emitEvent({
      requestId,
      text: "Late updated words",
      type: "preparing",
      update: true,
    });
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    click(fixture, id);
    host.emitEvent(late);
    expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      text: "Plan the review tomorrow",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("rejects an expired prepared submit even after its failed row leaves the Notch", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    for (let n = 1; n <= 6; n += 1) {
      host.emitEvent({
        requestId: nthRequest(n),
        text: `Send ${n}`,
        type: "preparing",
      });
    }
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fixture.lastShown()?.items).toHaveLength(5);
    expect(
      fixture
        .lastShown()
        ?.items.some((item) => item.id === `quick-chat:${nthRequest(1)}`)
    ).toBe(false);
    host.emitEvent({
      requestId: nthRequest(1),
      text: "Late updated words",
      type: "preparing",
      update: true,
    });
    host.emitEvent({
      prepared: true,
      requestId: nthRequest(1),
      text: "Late words",
      type: "submit",
    });
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    expect(fixture.lastShown()?.items).toHaveLength(5);
    fixture.service.close();
  });

  it("keeps words retryable when their preparing helper exits and fences its late submit", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    const id = `quick-chat:${requestId}`;
    host.emitEvent({ requestId, text: "Plan the review", type: "preparing" });
    host.emitEvent({
      requestId,
      text: "Plan the review tomorrow",
      type: "preparing",
      update: true,
    });
    host.emit("exit", 1, null);
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id,
        title: "Plan the review tomorrow",
        status: "failed",
      }),
    ]);
    await vi.advanceTimersByTimeAsync(1_000);
    const restarted = fixture.hosts.at(-1)!;
    const late = { prepared: true, requestId, text: "Late words", type: "submit" };
    host.emitEvent(late);
    restarted.emitEvent({
      requestId,
      text: "New helper words",
      type: "preparing",
      update: true,
    });
    restarted.emitEvent(late);
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      text: "Plan the review tomorrow",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("sends the helper's words when the server cannot transcribe the audio", async () => {
    const fixture = createFixture();
    fixture.transcribe.mockRejectedValueOnce(new Error("Transcription is busy."));
    const host = await readyHost(fixture);

    host.emitEvent({
      audio: "bTRh",
      requestId,
      text: "Plan the review",
      type: "submit",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenCalledWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("transcribes background clips directly and waits for admission for clips finishing a send", async () => {
    const fixture = createFixture();
    fixture.transcribe
      .mockResolvedValueOnce(" 把 GitHub 上那个评论总结一下。\n")
      .mockRejectedValueOnce(new Error("Transcription is busy."));
    const host = await readyHost(fixture);

    host.emitEvent({ audio: "bTRh", clipId: requestId, type: "transcribe" });
    expect(await host.nextCommand()).toEqual({
      clipId: requestId,
      text: "把 GitHub 上那个评论总结一下。",
      type: "transcript",
    });
    expect(fixture.transcribe.mock.calls[0]![1]).toBe("dictation");
    const next = "1b4e28ba-2fa1-11d2-883f-0016d3cca427";
    host.emitEvent({
      audio: "bTRh",
      clipId: next,
      type: "transcribe",
      waitForSlot: true,
    });
    expect(await host.nextCommand()).toEqual({
      clipId: next,
      text: null,
      type: "transcript",
    });
    expect(fixture.transcribe.mock.calls[1]![1]).toBe("quick_chat_send");
    // Clip transcription alone does not send a message.
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    fixture.service.close();
  });

  it("hands Quick CUA's requests, stop and close to Quick CUA, and tells the helper what Quick CUA says", async () => {
    const cua = {
      warm: vi.fn(),
      listen: vi.fn(),
      workspace: vi.fn(() => "ws_a"),
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true });
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({
      type: "configure",
      strings: { cua: { label: "Quick Control Computer", stop: "Stop" } },
    });

    cua.sessionEnded.mockClear();
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 1 });
    expect(cua.listen).toHaveBeenCalledExactlyOnceWith(1, "ws_a");
    fixture.service.tellCua({
      type: "cuaStatus",
      steps: [{ text: "Opening Calendar", state: "working" }],
      running: 1,
      epoch: 1,
    });
    expect(await host.nextCommand()).toEqual({
      type: "cuaStatus",
      steps: [{ text: "Opening Calendar", state: "working" }],
      running: 1,
      epoch: 1,
    });
    host.emitEvent({
      epoch: 1,
      requestId,
      text: "  Open Calendar ",
      type: "cuaSubmit",
    });
    // A stop names its listening: one of no listening or an earlier one stops nothing.
    host.emitEvent({ type: "cuaStop" });
    host.emitEvent({ epoch: 0, type: "cuaStop" });
    expect(cua.stop).not.toHaveBeenCalled();
    host.emitEvent({ epoch: 1, type: "cuaStop" });
    host.emitEvent({ epoch: 1, type: "cuaWarm", draft: "late" });
    host.emitEvent({ epoch: 1, requestId, text: "Open Mail", type: "cuaSubmit" });
    expect(cua.warm).not.toHaveBeenCalled();
    expect(cua.submit).toHaveBeenCalledTimes(1);
    expect(cua.dismiss).toHaveBeenCalledOnce();
    expect(await host.nextCommand()).toMatchObject({ requestId, ok: false });
    host.emitEvent({ taskId: "task_1", type: "cuaOpenTask" });
    host.emitEvent({ epoch: 1, type: "cuaDismiss" });
    // Arriving after its listening closed, it stops nothing either.
    host.emitEvent({ epoch: 1, type: "cuaStop" });
    expect(cua.submit).toHaveBeenCalledWith(requestId, "Open Calendar", "ws_a");
    expect(cua.stop).toHaveBeenCalledExactlyOnceWith("ws_a");
    expect(cua.openTask).toHaveBeenCalledWith("task_1");
    expect(cua.dismiss).toHaveBeenCalledTimes(1);
    host.emitEvent({ epoch: 1, requestId, text: "   ", type: "cuaSubmit" });
    expect(await host.nextCommand()).toMatchObject({
      requestId,
      ok: false,
      type: "result",
    });

    // tellCua({ type: "cuaClose" }) closes the overlay and clears listening epoch so late submits are rejected.
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 2 });
    fixture.service.tellCua({ type: "cuaClose" });
    expect(await host.nextCommand()).toEqual({ type: "cuaClose" });
    cua.submit.mockClear();
    host.emitEvent({
      epoch: 2,
      requestId,
      text: "Late request",
      type: "cuaSubmit",
    });
    expect(cua.submit).not.toHaveBeenCalled();
    expect(await host.nextCommand()).toMatchObject({
      requestId,
      ok: false,
      type: "result",
    });

    // Quick Chat stopping ends what the session had for Quick CUA.
    fixture.service.close();
    expect(cua.sessionEnded).toHaveBeenCalledTimes(1);

    // Windows' helper is never asked for it.
    const windows = createFixture({
      cua,
      osRelease: () => "10.0.26100",
      platform: "win32",
    });
    windows.service.sessionChanged(signedIn(1));
    windows.hosts.at(-1)!.emitEvent({ type: "ready" });
    await expect(windows.hosts.at(-1)!.nextCommand()).resolves.not.toMatchObject({
      strings: { cua: expect.anything() },
    });
    expect(windows.service.listenCua()).toBe(false);
    windows.service.close();
  });

  it("takes no Quick CUA request in a listening without a workspace", async () => {
    const cua = {
      listen: vi.fn(),
      workspace: vi.fn((): string | undefined => undefined),
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true });
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 1 });
    host.emitEvent({ epoch: 1, requestId, text: "Open Notes", type: "cuaSubmit" });
    expect(await host.nextCommand()).toMatchObject({
      requestId,
      ok: false,
      type: "result",
    });
    expect(cua.submit).not.toHaveBeenCalled();
    host.emitEvent({ epoch: 1, type: "cuaStop" });
    expect(cua.dismiss).toHaveBeenCalledOnce();
    expect(cua.stop).not.toHaveBeenCalled();
    fixture.service.close();
  });

  it("forwards trimmed activeApp from cuaSubmit to QuickChatCua.submit", async () => {
    const cua = {
      listen: vi.fn(),
      workspace: vi.fn(() => "ws_a"),
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true });
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 1 });
    host.emitEvent({
      epoch: 1,
      requestId,
      text: "Check inbox",
      activeApp: "  Mail  ",
      type: "cuaSubmit",
    });
    expect(cua.submit).toHaveBeenCalledWith(requestId, "Check inbox", "ws_a", "Mail");
    fixture.service.close();
  });

  it("takes Quick CUA's requests only from its latest listening, and only in the workspace it began in", async () => {
    let focus = "ws_a";
    const cua = {
      listen: vi.fn(),
      warm: vi.fn(),
      cancel: vi.fn(),
      workspace: vi.fn(() => focus),
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true });
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });

    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 1 });
    // The shortcut again over the open overlay: a new listening, which the overlay carries on as.
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 2 });
    expect(cua.listen).toHaveBeenLastCalledWith(2, "ws_a");
    host.emitEvent({ epoch: 1, type: "cuaWarm" });
    expect(cua.warm).not.toHaveBeenCalled();
    host.emitEvent({ epoch: 2, type: "cuaWarm" });
    expect(cua.warm).toHaveBeenCalledExactlyOnceWith("ws_a", undefined);
    host.emitEvent({ epoch: 2, type: "cuaWarm", draft: "  Open Notes " });
    expect(cua.warm).toHaveBeenLastCalledWith("ws_a", "Open Notes");
    host.emitEvent({ epoch: 2, type: "cuaStop", keepListening: true });
    expect(cua.cancel).toHaveBeenCalledExactlyOnceWith("ws_a");
    expect(cua.stop).not.toHaveBeenCalled();
    host.emitEvent({ epoch: 1, requestId, text: "Open Calendar", type: "cuaSubmit" });
    expect(await host.nextCommand()).toMatchObject({
      requestId,
      ok: false,
      type: "result",
    });

    // Said in A; the focus moves to B before its words settle: the overlay closes, and A's words go nowhere.
    focus = "ws_b";
    host.emitEvent({ epoch: 2, type: "cuaWarm" });
    expect(cua.warm).toHaveBeenCalledTimes(2);
    fixture.service.workspaceChanged();
    expect(await host.nextCommand()).toEqual({ type: "cuaClose" });
    expect(cua.dismiss).toHaveBeenCalledTimes(1);
    host.emitEvent({ epoch: 2, requestId, text: "Open Calendar", type: "cuaSubmit" });
    expect(await host.nextCommand()).toMatchObject({
      requestId,
      ok: false,
      type: "result",
    });
    expect(cua.submit).not.toHaveBeenCalled();

    // A new listening in B takes B's requests; A's overlay closing late leaves it open.
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 3 });
    expect(cua.listen).toHaveBeenLastCalledWith(3, "ws_b");
    host.emitEvent({ epoch: 2, type: "cuaDismiss" });
    expect(cua.dismiss).toHaveBeenCalledTimes(1);
    host.emitEvent({ epoch: 3, requestId, text: "Open Mail", type: "cuaSubmit" });
    expect(cua.submit).toHaveBeenCalledExactlyOnceWith(requestId, "Open Mail", "ws_b");
    host.emitEvent({ epoch: 3, type: "cuaDismiss" });
    expect(cua.dismiss).toHaveBeenCalledTimes(2);
    fixture.service.close();
  });

  it("ends Quick CUA's listening when Quick Chat opens, so the old overlay's late close leaves the next one alone", async () => {
    const cua = {
      listen: vi.fn(),
      workspace: vi.fn(() => "ws_a"),
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true });
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });

    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 1 });
    expect(fixture.service.listen()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listen" });
    expect(cua.dismiss).toHaveBeenCalledTimes(1);
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 2 });
    // The first overlay's close, late.
    host.emitEvent({ epoch: 1, type: "cuaDismiss" });
    expect(cua.dismiss).toHaveBeenCalledTimes(1);
    host.emitEvent({ epoch: 2, requestId, text: "Open Mail", type: "cuaSubmit" });
    expect(cua.submit).toHaveBeenCalledExactlyOnceWith(requestId, "Open Mail", "ws_a");
    fixture.service.close();
  });

  it("keeps Quick Control Computer off until Settings › Debug turns it on, and closes it when turned off", async () => {
    const cua = {
      listen: vi.fn(),
      workspace: vi.fn(() => "ws_a"),
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua });
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });

    // Off by default: no shortcut or menu row starts it, and a request is refused.
    expect(fixture.service.cuaAvailable).toBe(false);
    expect(fixture.service.listenCua()).toBe(false);
    host.emitEvent({ requestId, text: "Open Calendar", type: "cuaSubmit" });
    expect(await host.nextCommand()).toMatchObject({
      requestId,
      ok: false,
      type: "result",
    });
    expect(cua.submit).not.toHaveBeenCalled();
    expect(cua.listen).not.toHaveBeenCalled();

    fixture.service.setCuaEnabled(true);
    expect(fixture.service.cuaAvailable).toBe(true);
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 1 });

    // Turned off while it runs: the overlay closes, and Quick CUA ends what it made.
    fixture.service.setCuaEnabled(false);
    expect(await host.nextCommand()).toEqual({ type: "cuaClose" });
    expect(cua.shutDown).toHaveBeenCalledTimes(1);
    expect(fixture.service.listenCua()).toBe(false);
    fixture.service.close();
  });

  it("gives the helper a live dictation ticket, or none when the server has no live dictation", async () => {
    const dictationTicket = vi
      .fn<() => Promise<{ url: string; ticket: string }>>()
      .mockResolvedValueOnce({
        url: "wss://api.comma.test/v1/comma/dictation",
        ticket: "t.s",
      })
      .mockRejectedValueOnce(new Error("dictation_unavailable"));
    const fixture = createFixture({ dictationTicket });
    const host = await readyHost(fixture);

    host.emitEvent({ requestId, type: "dictationTicket" });
    expect(await host.nextCommand()).toEqual({
      requestId,
      ticket: "t.s",
      type: "dictationTicket",
      url: "wss://api.comma.test/v1/comma/dictation",
    });
    const next = "1b4e28ba-2fa1-11d2-883f-0016d3cca427";
    host.emitEvent({ requestId: next, type: "dictationTicket" });
    expect(await host.nextCommand()).toEqual({
      requestId: next,
      type: "dictationTicket",
    });
    fixture.service.close();
  });

  it("asks a dictation ticket as Quick CUA opens and gives it once to the helper's ask, asking again when it failed or aged", async () => {
    const dictation = "wss://api.comma.test/v1/comma/dictation";
    const dictationTicket = vi
      .fn<() => Promise<{ url: string; ticket: string }>>()
      .mockResolvedValueOnce({ url: dictation, ticket: "ahead" })
      .mockResolvedValueOnce({ url: dictation, ticket: "asked" })
      .mockRejectedValueOnce(new Error("dictation_unavailable"))
      .mockResolvedValueOnce({ url: dictation, ticket: "after failure" })
      .mockResolvedValueOnce({ url: dictation, ticket: "aged" })
      .mockResolvedValueOnce({ url: dictation, ticket: "fresh" });
    const cua = {
      listen: vi.fn(),
      workspace: () => "ws_a",
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    let now = 1_787_563_260_000;
    const fixture = createFixture({
      cua,
      cuaEnabled: true,
      dictationTicket,
      clock: { ...realMainClock, now: () => now },
    } as never);
    const host = await readyHost(fixture);
    const asks = async (id: string) => {
      host.emitEvent({ requestId: id, type: "dictationTicket" });
      return (await host.nextCommand()) as { ticket?: string };
    };

    expect(fixture.service.listenCua()).toBe(true);
    expect(dictationTicket).toHaveBeenCalledTimes(1);
    expect(await host.nextCommand()).toEqual({ type: "listenCua", epoch: 1 });
    expect(await asks(requestId)).toEqual({
      requestId,
      ticket: "ahead",
      type: "dictationTicket",
      url: dictation,
    });
    // Taken once: the next ask asks anew.
    expect((await asks("1b4e28ba-2fa1-11d2-883f-0016d3cca427")).ticket).toBe("asked");
    // A failed ticket ahead frees its place at once, and the helper's ask asks anew.
    expect(fixture.service.listenCua()).toBe(true);
    await host.nextCommand();
    await Promise.resolve();
    expect((await asks("2c5f39cb-3fb2-42e3-994a-1127e4ddb538")).ticket).toBe(
      "after failure"
    );
    // One older than 30 s is not given.
    expect(fixture.service.listenCua()).toBe(true);
    await host.nextCommand();
    now += 30_000;
    expect((await asks("3d6a4adc-40c3-43f4-aa5b-2238f5eec649")).ticket).toBe("fresh");
    expect(dictationTicket).toHaveBeenCalledTimes(6);
    fixture.service.close();
  });

  it("asks no dictation ticket with Live Control audio and gives it only the open listening's audio", async () => {
    const dictationTicket = vi.fn<() => Promise<{ url: string; ticket: string }>>();
    let focus = "ws_a";
    const cua = {
      liveAudio: true,
      audio: vi.fn(),
      listen: vi.fn(),
      workspace: () => focus,
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true, dictationTicket } as never);
    const host = await readyHost(fixture);
    expect(fixture.service.listenCua()).toBe(true);
    expect(await host.nextCommand()).toEqual({
      type: "listenCua",
      epoch: 1,
      liveAudio: true,
    });
    expect(dictationTicket).not.toHaveBeenCalled();
    const begin = { type: "cuaAudioBegin", epoch: 1, commandId: "u1" };
    host.emitEvent(begin);
    host.emitEvent({ type: "cuaAudioChunk", epoch: 0, pcm: "AAA=" });
    expect(cua.audio.mock.calls).toEqual([[begin, "ws_a"]]);
    // Live Control's text answers reach the helper as Quick CUA's own commands.
    fixture.service.tellCua({
      type: "cuaTranscript",
      epoch: 1,
      commandId: "u1",
      text: "Open Mail",
      final: true,
    });
    expect(await host.nextCommand()).toMatchObject({
      type: "cuaTranscript",
      final: true,
    });
    // The focus moved: the listening ends and its audio goes nowhere.
    focus = "ws_b";
    fixture.service.workspaceChanged();
    host.emitEvent(begin);
    expect(cua.audio).toHaveBeenCalledTimes(1);
    fixture.service.close();
  });

  it("drops a failed ticket ahead at once and asks none for a session that ended", async () => {
    const late = deferred<{ url: string; ticket: string }>();
    const dictationTicket = vi
      .fn<() => Promise<{ url: string; ticket: string }>>()
      .mockRejectedValueOnce(new Error("dictation_unavailable"))
      .mockReturnValueOnce(late.promise);
    const cua = {
      listen: vi.fn(),
      workspace: () => "ws_a",
      submit: vi.fn(),
      stop: vi.fn(),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true, dictationTicket } as never);
    const host = await readyHost(fixture);
    expect(fixture.service.listenCua()).toBe(true);
    await host.nextCommand();
    await Promise.resolve();
    // Its place is free: the next opening asks again.
    expect(fixture.service.listenCua()).toBe(true);
    await host.nextCommand();
    expect(dictationTicket).toHaveBeenCalledTimes(2);
    host.emitEvent({ requestId, type: "dictationTicket" });
    fixture.service.sessionChanged(signedOut(2));
    late.reject(new Error("signed out"));
    for (let i = 0; i < 5; i++) await Promise.resolve();
    expect(dictationTicket).toHaveBeenCalledTimes(2);
    fixture.service.close();
  });

  it("keeps a send that could not be made in the Notch, and a click sends it again as it was", async () => {
    const fixture = createFixture();
    const created = deferred<QuickChatMessage>();
    fixture.sendMessage.mockReturnValueOnce(created.promise);
    const host = await readyHost(fixture);
    const id = `quick-chat:${requestId}`;

    host.emitEvent({ requestId, text: "Plan the review", type: "submit" });
    // The row names the workspace in focus as it was sent.
    expect(fixture.lastShown()?.items[0]).toMatchObject({
      groupId: "group-1",
      workspaceId: "workspace-1",
    });

    created.reject(new Error("network unavailable"));
    await expect(host.nextCommand()).resolves.toEqual({
      message: "network unavailable",
      ok: false,
      requestId,
      type: "result",
    });
    // On the wire the row is a failed one: the Notch draws no progress beside it.
    expect(fixture.lastShown()).toEqual({
      items: [
        expect.objectContaining({
          id,
          status: "failed",
          subtitle: "Send failed, click to try again",
          title: "Plan the review",
        }),
      ],
      notify: undefined,
    });
    // The row says so in Main's language.
    fixture.setLocale("zh-CN");
    fixture.service.localeChanged();
    await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });
    expect(fixture.lastShown()?.items[0]?.subtitle).toBe("发送失败，点击重试");
    fixture.setLocale("en");
    fixture.service.localeChanged();
    await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });

    // A click sends the same request, with the same words; the row is under way again, and
    // nothing opens. The helper was answered once and hears no more of it.
    const again = deferred<QuickChatMessage>();
    fixture.sendMessage.mockReturnValueOnce(again.promise);
    click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenCalledTimes(2);
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    expect(fixture.openRoute).not.toHaveBeenCalled();
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({ id, status: "in_progress", subtitle: "Sending…" }),
    ]);
    click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenCalledTimes(2);

    again.resolve({
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-1",
      workspace_id: "workspace-1",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({
        id: `quick-chat:${requestId}`,
        title: "Plan the review",
        status: "sent",
      }),
    ]);
    expect(host.queuedCommands()).toEqual([]);
    fixture.service.close();
  });

  it("does not send words too long to send, or again what the server refused; a click takes the row out", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    const tooLong = `quick-chat:${nthRequest(1)}`;
    const noCredits = `quick-chat:${nthRequest(2)}`;
    const invalid = `quick-chat:${nthRequest(3)}`;
    const row = (id: string) =>
      fixture.lastShown()?.items.find((item) => item.id === id);

    // 5,334 three-byte characters: 16,002 bytes, past the server's 16,000.
    host.emitEvent({
      requestId: nthRequest(1),
      text: "好".repeat(5_334),
      type: "submit",
    });
    await expect(host.nextCommand()).resolves.toEqual({
      message: "The words are too long to send.",
      ok: false,
      requestId: nthRequest(1),
      type: "result",
    });
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    expect(row(tooLong)).toMatchObject({ subtitle: "Too long to send" });

    fixture.sendMessage
      .mockRejectedValueOnce(
        Object.assign(new Error("budget_exhausted"), { status: 402 })
      )
      .mockRejectedValueOnce(
        Object.assign(new Error("Invalid request"), { status: 400 })
      );
    host.emitEvent({ requestId: nthRequest(2), text: "Book the room", type: "submit" });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false });
    host.emitEvent({ requestId: nthRequest(3), text: "Remind me", type: "submit" });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false });
    expect(row(noCredits)).toMatchObject({
      subtitle: "Out of Comma credits, not sent",
    });
    expect(row(invalid)).toMatchObject({ subtitle: "Couldn’t send" });

    for (const id of [tooLong, noCredits, invalid]) click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenCalledTimes(2);
    expect(fixture.openRoute).not.toHaveBeenCalled();
    expect(fixture.lastShown()).toEqual({ items: [], notify: undefined });
    fixture.service.close();
  });

  it("distinguishes team member cap and org pool exhaustion on 402 refusals", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    const capId = `quick-chat:${nthRequest(1)}`;
    const poolId = `quick-chat:${nthRequest(2)}`;
    const row = (id: string) =>
      fixture.lastShown()?.items.find((item) => item.id === id);

    fixture.sendMessage
      .mockRejectedValueOnce(
        Object.assign(new Error("billing_unavailable"), {
          status: 402,
          detail: {
            error: "billing_unavailable",
            reason: "insufficient_credits",
            exhaustion_scope: "team_member_cap",
          },
        })
      )
      .mockRejectedValueOnce(
        Object.assign(new Error("billing_unavailable"), {
          status: 402,
          detail: {
            error: "billing_unavailable",
            reason: "insufficient_credits",
            exhaustion_scope: "team_pool_exhausted",
          },
        })
      );

    host.emitEvent({ requestId: nthRequest(1), text: "Team cap", type: "submit" });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false });
    host.emitEvent({ requestId: nthRequest(2), text: "Team pool", type: "submit" });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false });

    expect(row(capId)).toMatchObject({ subtitle: "Monthly personal limit reached" });
    expect(row(poolId)).toMatchObject({
      subtitle: "Organization credit pool depleted",
    });
    fixture.service.close();
  });

  it("dismisses a refused message without changing its id or resending its words", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    const id = `quick-chat:${requestId}`;
    fixture.sendMessage.mockRejectedValueOnce(
      Object.assign(new Error("not_found"), { status: 404 })
    );
    host.emitEvent({ requestId, text: "Plan the review", type: "submit" });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false, requestId });
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({ id, status: "failed", subtitle: "Couldn’t send" }),
    ]);
    click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenCalledTimes(1);
    expect(fixture.lastShown()?.items).toEqual([]);
    fixture.service.close();
  });

  it("sends and retries in the workspace in focus when the words were sent, not one chosen after", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    fixture.publishList(list([]));
    const id = `quick-chat:${requestId}`;
    fixture.sendMessage.mockRejectedValueOnce(new Error("network unavailable"));
    host.emitEvent({ requestId, text: "Plan the review", type: "submit" });
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false, requestId });

    // Another workspace comes into focus; the failed send stays, and a click sends it where it was sent.
    fixture.publishList({
      ...list([]),
      activeWorkspaceId: "workspace-2",
      workspaces: [{ group_id: "group-2", id: "workspace-2", name: "Bo" }],
    });
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({ id, status: "failed" }),
    ]);
    click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("holds a send made before the list loads until it names the workspace, and retries there", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture, { list: false });
    const id = `quick-chat:${requestId}`;
    fixture.sendMessage.mockRejectedValueOnce(new Error("network unavailable"));
    host.emitEvent({ requestId, text: "Plan the review", type: "submit" });
    // No list yet: the row shows, and nothing is sent to a workspace the core would pick later.
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({ id, status: "in_progress" }),
    ]);
    expect(fixture.sendMessage).not.toHaveBeenCalled();

    fixture.publishList(list([]));
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false, requestId });

    fixture.publishList({
      ...list([]),
      activeWorkspaceId: "workspace-2",
      workspaces: [{ group_id: "group-2", id: "workspace-2", name: "Bo" }],
    });
    click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("fails a send as retryable when no list names a workspace within 30 s", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture, { list: false });
    const id = `quick-chat:${requestId}`;
    host.emitEvent({ requestId, text: "Plan the review", type: "submit" });
    await vi.advanceTimersByTimeAsync(30_000);
    await expect(host.nextCommand()).resolves.toMatchObject({
      message: "Quick Chat has no workspace yet.",
      ok: false,
      requestId,
    });
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({ id, status: "failed" }),
    ]);
    // The list comes later; a click sends the words there.
    fixture.publishList(list([]));
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: requestId,
      text: "Plan the review",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  it("keeps the preparing workspace through clip completion, a focus change and a failed retry", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);
    fixture.publishList(list([]));
    const id = `quick-chat:${requestId}`;
    fixture.sendMessage.mockRejectedValueOnce(new Error("network unavailable"));
    host.emitEvent({ requestId, text: "Plan the review", type: "preparing" });
    expect(fixture.sendMessage).not.toHaveBeenCalled();

    fixture.publishList({
      ...list([]),
      activeWorkspaceId: "workspace-2",
      workspaces: [{ group_id: "group-2", id: "workspace-2", name: "Bo" }],
    });
    host.emitEvent({
      requestId,
      text: "Plan the review tomorrow",
      type: "preparing",
      update: true,
    });
    host.emitEvent({
      prepared: true,
      requestId,
      text: "Plan the review tomorrow",
      type: "submit",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      text: "Plan the review tomorrow",
      workspace: "workspace-1",
    });
    await expect(host.nextCommand()).resolves.toMatchObject({ ok: false, requestId });
    expect(fixture.lastShown()?.items).toEqual([
      expect.objectContaining({ id, status: "failed", workspaceId: "workspace-1" }),
    ]);

    click(fixture, id);
    expect(fixture.sendMessage).toHaveBeenCalledTimes(2);
    expect(fixture.sendMessage).toHaveBeenLastCalledWith({
      client_request_id: requestId,
      text: "Plan the review tomorrow",
      workspace: "workspace-1",
    });
    fixture.service.close();
  });

  describe("with several workspaces", () => {
    const own = {
      id: "workspace-1",
      groupId: "group-1",
      name: "Ada",
      kind: "standard" as const,
    };
    const team = {
      id: "workspace-team",
      groupId: "group-team",
      name: "Team",
      kind: "team" as const,
      orgName: "Acme",
    };
    const both: WorkspacesValue = {
      status: "ready",
      activeWorkspaceId: own.id,
      workspaces: [own, team],
    };

    it("sends to the workspace the app works in, and its row names it", async () => {
      const fixture = createFixture();
      fixture.sendMessage.mockResolvedValueOnce({
        workspace_id: team.id,
        group_id: team.groupId,
        conversation_id: "home-team",
        message_id: "message-1",
      });
      const host = await readyHost(fixture, { list: false });
      fixture.publishWorkspaces({ ...both, activeWorkspaceId: team.id });

      host.emitEvent({ requestId, text: "Plan the review", type: "submit" });
      expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
        client_request_id: requestId,
        text: "Plan the review",
        workspace: team.id,
      });
      expect(fixture.lastShown()?.items).toEqual([
        expect.objectContaining({ subtitle: "Acme · Sending…", workspaceId: team.id }),
      ]);
      // The helper is told no workspaces: the next line it reads is the result.
      await expect(host.nextCommand()).resolves.toMatchObject({
        type: "result",
        ok: true,
        requestId,
      });
      fixture.service.close();
    });

    it("sends nothing anywhere while the team workspace the app worked in is gone", async () => {
      const fixture = createFixture();
      const host = await readyHost(fixture, { list: false });
      fixture.publishWorkspaces({ ...both, activeWorkspaceId: team.id });
      // The person left the organization: the core names no workspace, not the person's own.
      fixture.publishWorkspaces({
        status: "ready",
        activeWorkspaceId: null,
        workspaces: [own],
        lost: team,
      });

      const id = `quick-chat:${requestId}`;
      host.emitEvent({ requestId, text: "Ship the release notes", type: "submit" });
      await expect(host.nextCommand()).resolves.toMatchObject({
        type: "result",
        ok: false,
        requestId,
      });
      expect(fixture.sendMessage).not.toHaveBeenCalled();
      expect(fixture.lastShown()?.items).toEqual([
        expect.objectContaining({
          id,
          status: "failed",
          subtitle: "Acme · Company workspace unavailable. Not sent.",
        }),
      ]);

      // A click takes the row out; it never sends the words to the person's own workspace.
      click(fixture, id);
      expect(fixture.sendMessage).not.toHaveBeenCalled();
      expect(fixture.lastShown()?.items ?? []).toEqual([]);
      fixture.service.close();
    });
  });

  it("runs no helper while Settings turns Quick Chat off, and starts one when it is on again", async () => {
    const onAvailableChanged = vi.fn();
    const fixture = createFixture({ enabled: false, onAvailableChanged });
    expect(fixture.service.supported).toBe(true);
    fixture.service.sessionChanged(signedIn(1));
    expect(fixture.hosts).toHaveLength(0);
    expect(fixture.service.listen()).toBe(false);

    fixture.service.setEnabled(true);
    expect(fixture.hosts).toHaveLength(1);
    const host = fixture.hosts[0]!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({ type: "configure" });
    expect(onAvailableChanged).toHaveBeenLastCalledWith(true);
    host.emitEvent({ requestId, text: "Plan the review", type: "submit" });
    expect(fixture.lastShown()?.items).toHaveLength(1);

    // Off: the helper quits on stdin EOF, its delivery rows leave the Notch, and it is not restarted.
    fixture.service.setEnabled(false);
    expect(host.stdin.writableEnded).toBe(true);
    expect(onAvailableChanged).toHaveBeenLastCalledWith(false);
    expect(fixture.lastShown()).toEqual({ items: [], notify: undefined });
    host.emit("exit", 0, null);
    await vi.advanceTimersByTimeAsync(60_000);
    expect(fixture.hosts).toHaveLength(1);
    // A new session while off starts nothing either.
    fixture.service.sessionChanged(signedIn(2));
    expect(fixture.hosts).toHaveLength(1);
    fixture.service.close();
  });

  it("keeps the newest five failed sends, and the newest twenty sent messages", async () => {
    let clock = 1_787_563_260_000;
    const fixture = createFixture({
      clock: { ...realMainClock, now: () => (clock += 1_000) },
    });
    const host = await readyHost(fixture);
    const titles = () => fixture.lastShown()?.items.map((item) => item.title);

    fixture.sendMessage.mockRejectedValue(new Error("offline"));
    for (let n = 1; n <= 6; n += 1) {
      host.emitEvent({ requestId: nthRequest(n), text: `Send ${n}`, type: "submit" });
      await vi.advanceTimersByTimeAsync(0);
    }
    expect(titles()).toEqual(["Send 2", "Send 3", "Send 4", "Send 5", "Send 6"]);

    fixture.sendMessage.mockImplementation(async ({ client_request_id }) => ({
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: `message-${client_request_id}`,
      workspace_id: "workspace-1",
    }));
    for (let n = 7; n <= 27; n += 1) {
      host.emitEvent({ requestId: nthRequest(n), text: `Task ${n}`, type: "submit" });
      await vi.advanceTimersByTimeAsync(0);
    }
    const shown = titles()!;
    expect(shown).toHaveLength(25);
    expect(shown.filter((title) => title.startsWith("Task "))).toHaveLength(20);
    expect(shown).not.toContain("Task 7");
    expect(shown).toContain("Task 27");
    fixture.service.close();
  });

  it("preserves Return order across transcript completion and waits for each message acknowledgement", async () => {
    const fixture = createFixture();
    const first = deferred<QuickChatMessage>();
    const second = deferred<QuickChatMessage>();
    fixture.sendMessage
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(second.promise);
    const host = await readyHost(fixture);
    const next = nthRequest(2);
    host.emitEvent({ requestId, text: "First local words", type: "preparing" });
    host.emitEvent({ requestId: next, text: "Then these words", type: "preparing" });
    host.emitEvent({
      requestId: next,
      text: "Then these words",
      type: "submit",
      prepared: true,
    });
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    host.emitEvent({
      requestId,
      text: "First corrected words",
      type: "submit",
      prepared: true,
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenCalledExactlyOnceWith({
      client_request_id: requestId,
      text: "First corrected words",
      workspace: "workspace-1",
    });
    first.resolve({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-1",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(
      fixture.sendMessage.mock.calls.map(([params]) => params.client_request_id)
    ).toEqual([requestId, next]);
    second.resolve({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-2",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(
      fixture.lastShown()?.items.map(({ id, status }) => ({ id, status }))
    ).toEqual([
      { id: `quick-chat:${requestId}`, status: "sent" },
      { id: `quick-chat:${next}`, status: "sent" },
    ]);
    fixture.service.close();
  });

  it("places an explicit retry after messages already queued, preserving its original identity and words", async () => {
    const fixture = createFixture();
    const first = deferred<QuickChatMessage>();
    const second = deferred<QuickChatMessage>();
    const third = deferred<QuickChatMessage>();
    fixture.sendMessage
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(second.promise)
      .mockReturnValueOnce(third.promise);
    const host = await readyHost(fixture);
    const next = nthRequest(2);
    const queued = nthRequest(3);
    host.emitEvent({ requestId, text: "First words", type: "submit" });
    host.emitEvent({ requestId: next, text: "Later words", type: "submit" });
    expect(fixture.sendMessage).toHaveBeenCalledTimes(1);
    first.reject(new Error("answer lost"));
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage).toHaveBeenCalledTimes(2);
    host.emitEvent({ requestId: queued, text: "Already queued words", type: "submit" });
    click(fixture, `quick-chat:${requestId}`);
    expect(fixture.sendMessage).toHaveBeenCalledTimes(2);
    second.resolve({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-2",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(
      fixture.sendMessage.mock.calls.map(([params]) => params.client_request_id)
    ).toEqual([requestId, next, queued]);
    third.resolve({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "message-3",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage.mock.calls.map(([params]) => params)).toEqual([
      { client_request_id: requestId, text: "First words", workspace: "workspace-1" },
      { client_request_id: next, text: "Later words", workspace: "workspace-1" },
      {
        client_request_id: queued,
        text: "Already queued words",
        workspace: "workspace-1",
      },
      { client_request_id: requestId, text: "First words", workspace: "workspace-1" },
    ]);
    fixture.service.close();
  });

  it("listens when the menu-bar item is clicked, while the helper is ready", async () => {
    const onAvailableChanged = vi.fn();
    const fixture = createFixture({ onAvailableChanged });
    expect(fixture.service.listen()).toBe(false);

    const host = await readyHost(fixture);
    expect(onAvailableChanged).toHaveBeenLastCalledWith(true);
    expect(fixture.service.listen()).toBe(true);
    expect(await host.nextCommand()).toEqual({ type: "listen" });

    // A helper that is gone, until the next one is ready, starts nothing.
    host.emit("exit", 1, null);
    expect(onAvailableChanged).toHaveBeenLastCalledWith(false);
    expect(fixture.service.listen()).toBe(false);
    expect(onAvailableChanged).toHaveBeenCalledTimes(2);
  });

  it("stops the helper and clears its delivery rows when the session ends", async () => {
    const onAvailableChanged = vi.fn();
    const fixture = createFixture({ onAvailableChanged });
    const host = await readyHost(fixture);
    host.emitEvent({ requestId, text: "Plan the review", type: "preparing" });
    expect(fixture.lastShown()?.items).toHaveLength(1);

    fixture.service.sessionChanged(signedOut(2));

    // stdin EOF is how QuickChatHost quits.
    expect(host.stdin.writableEnded).toBe(true);
    // A click on the menu-bar item opens its menu again.
    expect(onAvailableChanged).toHaveBeenLastCalledWith(false);
    expect(fixture.service.listen()).toBe(false);
    expect(fixture.unsubscribeTasks).toHaveBeenCalledOnce();
    expect(fixture.lastShown()).toEqual({ items: [], notify: undefined });
    // The helper ending now is not a crash to recover from.
    host.emit("exit", 0, null);
    host.emitEvent({
      prepared: true,
      requestId,
      text: "Plan the review",
      type: "submit",
    });
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fixture.sendMessage).not.toHaveBeenCalled();
    // The next session's Home shows none of these words.
    expect(fixture.prepareMessage).not.toHaveBeenCalled();
    expect(fixture.lastShown()).toEqual({ items: [], notify: undefined });
    expect(fixture.hosts).toHaveLength(1);
  });

  it("drops queued messages at session end and ignores an old acknowledgement", async () => {
    const fixture = createFixture();
    const old = deferred<QuickChatMessage>();
    fixture.sendMessage.mockReturnValueOnce(old.promise);
    const host = await readyHost(fixture);
    host.emitEvent({ requestId, text: "Old first", type: "submit" });
    host.emitEvent({ requestId: nthRequest(2), text: "Old queued", type: "submit" });
    fixture.service.sessionChanged(signedOut(2));
    fixture.service.sessionChanged(signedIn(3));
    const current = fixture.hosts.at(-1)!;
    current.emitEvent({ type: "ready" });
    await current.nextCommand();
    fixture.publishList(list([]));
    current.emitEvent({
      requestId: nthRequest(3),
      text: "Current first",
      type: "submit",
    });
    current.emitEvent({
      requestId: nthRequest(4),
      text: "Current queued",
      type: "submit",
    });
    old.resolve({
      workspace_id: "workspace-1",
      group_id: "group-1",
      conversation_id: "home-1",
      message_id: "old-message",
    });
    await vi.advanceTimersByTimeAsync(0);
    expect(fixture.sendMessage.mock.calls.map(([params]) => params.text)).toEqual([
      "Old first",
      "Current first",
    ]);
    expect(fixture.lastShown()?.items.map((item) => item.title)).toEqual([
      "Current first",
      "Current queued",
    ]);
    expect(current.queuedCommands()).toEqual([]);
    fixture.service.close();
  });

  it("starts a new helper after one exits on its own", async () => {
    const fixture = createFixture();
    const host = await readyHost(fixture);

    host.emit("exit", 1, null);
    expect(fixture.hosts).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1_000);
    expect(fixture.hosts).toHaveLength(2);
    fixture.service.close();
  });

  it("sends the helper's text again when Main's language changes", async () => {
    // System Settings lists the release's own app, such as Comma Staging.
    const fixture = createFixture({ productName: "Comma Staging" });
    const host = await readyHost(fixture);

    fixture.setLocale("zh-CN");
    fixture.service.localeChanged();

    await expect(host.nextCommand()).resolves.toEqual({
      strings: {
        close: "关闭",
        listening: "正在聆听…",
        microphoneDenied: "请在“系统设置”中允许 Comma Staging 使用麦克风。",
        preparing: "正在准备语音识别…",
        resume: "按 ⌘ 继续",
        send: "发送",
        sendFailed: "发送失败，请在刘海处重试。",
        speechUnavailable: "语音识别不可用。",
      },
      tap: "meta",
      type: "configure",
    });
    fixture.service.close();
  });

  it("tells the helper the shortcut the person chose: the modifier it taps, or none for a chord", async () => {
    const fixture = createFixture({ shortcut: { tap: "alt" } });
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({
      strings: { resume: "Press ⌥ to continue" },
      tap: "alt",
      type: "configure",
    });

    // A global shortcut is Main's to hold: the helper watches no modifier.
    fixture.service.setShortcut({
      key: "space",
      modifiers: { alt: true, control: false, meta: false, shift: false },
    });
    await expect(host.nextCommand()).resolves.toMatchObject({
      strings: { resume: "Press ⌥Space to continue" },
      tap: null,
      type: "configure",
    });

    // Back to the platform's own: ⌘.
    fixture.service.setShortcut(null);
    await expect(host.nextCommand()).resolves.toMatchObject({
      strings: { resume: "Press ⌘ to continue" },
      tap: "meta",
      type: "configure",
    });
    fixture.service.close();
  });

  it("taps Ctrl on Windows unless the person chose another modifier", async () => {
    const fixture = createFixture({
      platform: "win32",
      osRelease: () => "10.0.26100",
      hostPath: "C:/Comma/resources/native/win32/x64/QuickChatHost.exe",
    });
    fixture.service.sessionChanged(signedIn(1));
    const host = fixture.hosts.at(-1)!;
    host.emitEvent({ type: "ready" });
    await expect(host.nextCommand()).resolves.toMatchObject({
      strings: { resume: "Press Ctrl to continue" },
      tap: "control",
    });
    fixture.service.setShortcut({ tap: "shift" });
    await expect(host.nextCommand()).resolves.toMatchObject({
      strings: { resume: "Press Shift to continue" },
      tap: "shift",
    });
    fixture.service.close();
  });

  it("coordinates QCC and Point-to-Ask mutual exclusion via onCuaOpen and closeCua", async () => {
    const onCuaOpen = vi.fn();
    const cua = {
      preemptVoiceCall: vi.fn(),
      listen: vi.fn(),
      workspace: vi.fn(() => "workspace-1"),
      submit: vi.fn(),
      stop: vi.fn(async () => undefined),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    const fixture = createFixture({ cua, cuaEnabled: true, onCuaOpen });
    const host = await readyHost(fixture);

    expect(fixture.service.listenCua()).toBe(true);
    expect(onCuaOpen).toHaveBeenCalledTimes(1);
    expect(cua.preemptVoiceCall).toHaveBeenCalledWith("workspace-1");
    await expect(host.nextCommand()).resolves.toEqual({ type: "listenCua", epoch: 1 });

    // Opening Point-to-Ask closes QCC overlay without shutting down running cloud Tasks.
    fixture.service.closeCua();
    expect(cua.dismiss).toHaveBeenCalledTimes(1);
    expect(cua.shutDown).not.toHaveBeenCalled();
    await expect(host.nextCommand()).resolves.toEqual({ type: "cuaClose" });
    fixture.service.close();
  });

  it("keeps QCC listening during bridge PointToAsk.drive while preserving manual mutual exclusion", async () => {
    const cua = {
      preemptVoiceCall: vi.fn(),
      listen: vi.fn(),
      workspace: vi.fn(() => "workspace-1"),
      submit: vi.fn(),
      stop: vi.fn(async () => undefined),
      openTask: vi.fn(),
      dismiss: vi.fn(),
      sessionEnded: vi.fn(),
      shutDown: vi.fn(),
    };
    let activeWorkspace: string | undefined = "workspace-1";
    let pointToAsk!: PointToAskController;
    const fixture = createFixture({
      cua,
      cuaEnabled: true,
      onCuaOpen: () => {
        if (pointToAsk.isUserOwned()) pointToAsk.cancel();
      },
    });
    const host = await readyHost(fixture);

    const published: {
      view: import("@comma/native-bridge").PointToAskView | null;
    } = { view: null };
    const dictationTicket = vi.fn(async () => ({
      ticket: "tok_manual",
      url: "wss://example.test/dictation",
    }));
    const hit = {
      found: true,
      protected: false,
      windowOnly: false,
      pid: 101,
      windowId: 11,
      appName: "Safari",
      bundleId: "com.apple.Safari",
      summary: "Submit button",
      bounds: { x: 10, y: 10, w: 80, h: 30 },
    };
    const snap = {
      aborted: false,
      protected: false,
      windowOnly: false,
      screenContext: {
        app: { name: "Safari", bundle_id: "com.apple.Safari" },
        window: { title: "Docs" },
        target: { role: "AXButton", bounds: hit.bounds },
        siblings: [],
      },
      screenshotPngBase64: "AAAA",
    };

    pointToAsk = new PointToAskController({
      clock: realMainClock,
      pointer: () => ({
        beginSession: vi.fn(),
        endSession: vi.fn(),
        hitTestAsync: vi.fn(async () => hit),
        snapshotAsync: vi.fn(async () => snap),
        snapshotRegionAsync: vi.fn(),
        fillBackAsync: vi.fn(),
      }),
      shortcut: { set: vi.fn(), dispose: vi.fn() },
      prewarm: vi.fn(),
      destroyWindow: vi.fn(),
      currentScope: () => activeWorkspace,
      openWindow: () => ({
        originX: 0,
        originY: 0,
        anchor: () => ({ x: 0, y: 0 }),
        setInteractive: vi.fn(),
        paint: vi.fn(),
        show: vi.fn(),
        close: vi.fn(),
      }),
      openMain: vi.fn(),
      publish: (v) => {
        published.view = v;
      },
      subscribeHome: vi.fn(async () => () => undefined),
      prepareScreenshotRef: vi.fn(async () => ({
        localFileRef: "file_1",
        displayName: "Selection.png",
        mediaType: "image/png",
        size: 4,
      })),
      sendMessage: vi.fn(),
      dictationTicket,
      onOpen: () => fixture.service.closeCua(),
    });
    pointToAsk.setEnabled(true);

    // 1. listenCua -> bridge drive({op: "open"}) -> listenCua keeps both active (true, true).
    expect(fixture.service.listenCua()).toBe(true);
    await expect(host.nextCommand()).resolves.toEqual({ type: "listenCua", epoch: 1 });

    const opened = await pointToAsk.drive({ op: "open" });
    expect(opened).toMatchObject({
      ok: true,
      state: { active: true, mode: "picking" },
    });
    expect(published.view?.bridgeOwned).toBe(true);
    expect(pointToAsk.isUserOwned()).toBe(false);
    expect(cua.dismiss).not.toHaveBeenCalled();

    expect(fixture.service.listenCua()).toBe(true);
    await expect(host.nextCommand()).resolves.toEqual({ type: "listenCua", epoch: 2 });
    expect(await pointToAsk.drive({ op: "state" })).toMatchObject({
      ok: true,
      state: { active: true, mode: "picking" },
    });

    // 2. Bridge selects target into panel: bridgeOwned stays true, QCC stays sole active mic, and Main rejects panel dictation.
    const selected = await pointToAsk.drive({ op: "select", x: 15, y: 15 });
    expect(selected).toMatchObject({
      ok: true,
      state: { active: true, mode: "panel" },
    });
    expect(published.view?.bridgeOwned).toBe(true);
    expect(pointToAsk.isUserOwned()).toBe(false);
    await expect(pointToAsk.dictationTicket()).rejects.toThrow(
      "Point & Ask dictation unavailable while Quick Control Computer is active"
    );
    await expect(
      pointToAsk.transcribeDictation({ audio: new Uint8Array([1, 2, 3]) })
    ).rejects.toThrow(
      "Point & Ask dictation unavailable while Quick Control Computer is active"
    );
    expect(dictationTicket).not.toHaveBeenCalled();
    expect(cua.dismiss).not.toHaveBeenCalled();

    // 3. Manual user startPicking closes QCC, clears bridgeOwned, and allows panel dictation.
    pointToAsk.startPicking();
    expect(published.view?.bridgeOwned).toBeUndefined();
    expect(pointToAsk.isUserOwned()).toBe(true);
    expect(cua.dismiss).toHaveBeenCalledTimes(1);
    await expect(host.nextCommand()).resolves.toEqual({ type: "cuaClose" });
    await expect(pointToAsk.dictationTicket()).resolves.toEqual({
      ticket: "tok_manual",
      url: "wss://example.test/dictation",
    });

    // 4. Re-opening QCC cancels manual user-owned Point-to-Ask.
    expect(fixture.service.listenCua()).toBe(true);
    await expect(host.nextCommand()).resolves.toEqual({ type: "listenCua", epoch: 3 });
    expect(pointToAsk.isUserOwned()).toBe(false);
    expect(await pointToAsk.drive({ op: "state" })).toMatchObject({
      ok: true,
      state: { active: false },
    });

    // 5. Bridge cancel and workspace-switch callback clear bridge sessions and ownership cleanly.
    await pointToAsk.drive({ op: "open" });
    expect(await pointToAsk.drive({ op: "cancel" })).toMatchObject({
      ok: true,
      state: { active: false },
    });
    expect(pointToAsk.isUserOwned()).toBe(false);

    await pointToAsk.drive({ op: "select", x: 15, y: 15 });
    const onWorkspaceChanged = (nextWorkspaceId: string) => {
      if (nextWorkspaceId !== activeWorkspace) {
        activeWorkspace = nextWorkspaceId;
        pointToAsk.cancel();
      }
    };
    onWorkspaceChanged("workspace-2");
    expect(await pointToAsk.drive({ op: "state" })).toMatchObject({
      ok: true,
      state: { active: false },
    });
    expect(pointToAsk.isUserOwned()).toBe(false);

    pointToAsk.setEnabled(false);
    fixture.service.close();
  });
});

class FakeQuickChatHost extends EventEmitter {
  readonly stdin = new PassThrough();
  readonly stdout = new PassThrough();
  readonly stderr = new PassThrough();
  exitCode: number | null = null;
  killed = false;
  signalCode: NodeJS.Signals | null = null;
  readonly #commands: unknown[] = [];
  readonly #waiting: Array<(command: unknown) => void> = [];
  #buffer = "";

  constructor() {
    super();
    this.stdin.on("data", (chunk) => {
      this.#buffer += chunk.toString();
      for (;;) {
        const newline = this.#buffer.indexOf("\n");
        if (newline < 0) return;
        const command: unknown = JSON.parse(this.#buffer.slice(0, newline));
        this.#buffer = this.#buffer.slice(newline + 1);
        const waiting = this.#waiting.shift();
        if (waiting) waiting(command);
        else this.#commands.push(command);
      }
    });
  }

  /** Writes one line as QuickChatHost does; Main reads it synchronously. */
  emitEvent(event: unknown) {
    this.stdout.emit("data", Buffer.from(`${JSON.stringify(event)}\n`));
  }

  nextCommand(): Promise<unknown> {
    const command = this.#commands.shift();
    if (command !== undefined) return Promise.resolve(command);
    return new Promise((resolve) => this.#waiting.push(resolve));
  }

  /** The commands written and not yet read. */
  queuedCommands(): unknown[] {
    return [...this.#commands];
  }

  kill() {
    this.killed = true;
    return true;
  }
}
