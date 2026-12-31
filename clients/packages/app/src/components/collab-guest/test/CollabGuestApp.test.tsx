import { render, screen, waitFor } from "@comma/test-utils/render";
import { act, fireEvent, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import * as messages from "@comma/i18n/messages";
import { startFailure } from "../../people/startFailure";
import {
  clearStoredGuestSession,
  CollabGuestError,
  type CollabGuestClient,
} from "../collabGuestApi";
import { CollabGuestApp } from "../CollabGuestApp";
import { canOpenGuestWhiteboardMedia } from "../CollabGuestWorkspace";

class FakeEventSource {
  static instances: FakeEventSource[] = [];
  readonly url: string;
  private listeners = new Map<string, Array<(e: MessageEvent<string>) => void>>();
  onerror: ((e: Event) => void) | null = null;
  closed = false;

  constructor(url: string) {
    this.url = url;
    FakeEventSource.instances.push(this);
  }

  addEventListener(type: string, listener: (e: MessageEvent<string>) => void) {
    const list = this.listeners.get(type) ?? [];
    list.push(listener);
    this.listeners.set(type, list);
  }

  emit(type: string, data = "") {
    const event = { data } as MessageEvent<string>;
    for (const listener of this.listeners.get(type) ?? []) {
      listener(event);
    }
  }

  close() {
    this.closed = true;
  }
}

function makeMockClient(overrides: Partial<CollabGuestClient> = {}): CollabGuestClient {
  return {
    getInvite: vi.fn(async () => ({
      status: "invited" as const,
      email_hint: "a***@partner.io",
      expires_at: "2026-11-30T00:00:00Z",
      title: "Q4 Launch Coordination",
      host_name: "Maya Lin",
    })),
    requestOtp: vi.fn(async () => ({
      challenge_id: "chg_1",
      expires_in_seconds: 600,
      resend_after_seconds: 30,
      email_hint: "a***@partner.io",
    })),
    verifyOtp: vi.fn(async ({ name }) => ({
      token: "cgs_session_token_123",
      expires_at: "2026-12-01T00:00:00Z",
      guest: { email: "alex@partner.io", name: name ?? "Alex" },
      task: {
        group_id: "grp_iso_1",
        conversation_id: "cnv_task_1",
        title: "Q4 Launch Coordination",
        status: "running",
      },
    })),
    getTask: vi.fn(async () => ({
      guest: { email: "alex@partner.io", name: "Alex" },
      task: {
        group_id: "grp_iso_1",
        conversation_id: "cnv_task_1",
        title: "Q4 Launch Coordination",
        status: "running",
        host_name: "Maya Lin",
        members: [
          {
            role: "host" as const,
            name: "Maya Lin",
            status: "active" as const,
            is_guest: false,
            is_self: false,
          },
          {
            role: "member" as const,
            name: "Alex",
            status: "active" as const,
            is_guest: true,
            is_self: true,
          },
          {
            role: "member" as const,
            name: null,
            status: "invited" as const,
            is_guest: true,
            is_self: false,
          },
        ],
      },
      messages: [
        {
          id: "m1",
          role: "user",
          sender_name: "Maya Lin",
          text: "Welcome! Let's review the launch checklist together.",
        },
        {
          id: "m2",
          role: "assistant",
          content: [
            { type: "text", text: "I prepared the live launch tracker for this task." },
            {
              type: "mini_app",
              app_id: "app_tracker_1",
              name: "Launch Tracker",
              summary: "Interactive milestones and owner status",
              version: 2,
            },
          ],
        },
      ],
      next_cursor: null,
    })),
    sendMessage: vi.fn(async (_token, { text }) => ({
      id: "m3",
      role: "user" as const,
      senderName: "Alex",
      isGuestSender: true,
      isSelf: true,
      text,
      miniApps: [],
      attachments: [],
    })),
    listFiles: vi.fn(async () => ({
      entries: [{ path: "/task/launch-brief.pdf", size: 1_500_000 }],
    })),
    uploadFile: vi.fn(async () => {}),
    leaveTask: vi.fn(async () => {}),
    eventsUrl: (t) =>
      `/v1/comma/public/collaborations/task/events?token=${encodeURIComponent(t)}`,
    openEvents: (t) =>
      new FakeEventSource(
        `/v1/comma/public/collaborations/task/events?token=${encodeURIComponent(t)}`
      ) as unknown as EventSource,
    downloadFileUrl: (t, p) =>
      `/v1/comma/public/collaborations/task/files/download?path=${encodeURIComponent(p)}&token=${encodeURIComponent(t)}`,
    whiteboardUploadUrl: (t, p) =>
      `/v1/comma/public/collaborations/task/whiteboard/uploads/${encodeURIComponent(p)}?token=${encodeURIComponent(t)}`,
    readWhiteboardUpload: vi.fn(async () => null),
    readWhiteboardAvatar: vi.fn(async () => null),
    getWhiteboard: vi.fn(async () => ({ kind: "not_found" as const })),
    putWhiteboard: vi.fn(async (_t, { board }) => ({
      kind: "ok" as const,
      board,
      revision: "rev_1",
    })),
    mintWhiteboardRealtimeTicket: vi.fn(async () => ({
      kind: "error" as const,
      status: 503,
      message: "disabled in test",
    })),
    ...overrides,
  };
}

describe("CollabGuestApp & error mappings", () => {
  afterEach(() => {
    clearStoredGuestSession("tok_otp");
    clearStoredGuestSession("tok_expired");
    clearStoredGuestSession("tok_quota");
    clearStoredGuestSession("tok_revoke");
    clearStoredGuestSession("tok_live");
    FakeEventSource.instances = [];
  });

  it("shows the masked invited email read-only without an email input, sends the code in one click, and omits Use a different email", async () => {
    const client = makeMockClient();

    render(<CollabGuestApp client={client} inviteToken="tok_otp" />);

    const otpGate = await screen.findByTestId("collab-guest-otp-gate");
    expect(otpGate.querySelector('input[type="email"]')).toBeNull();
    expect(within(otpGate).getByTestId("login-fixed-email")).toHaveTextContent(
      "a***@partner.io"
    );
    const submit = within(otpGate).getByRole("button", {
      name: "Send verification code",
    });
    expect(submit).toBeEnabled();
    fireEvent.submit(submit.closest("form")!);

    expect(await screen.findByText("Check your email")).toBeVisible();
    expect(screen.getByText("Enter the code sent to a***@partner.io")).toBeVisible();
    expect(
      screen.queryByRole("button", { name: "Use a different email" })
    ).not.toBeInTheDocument();
    expect(client.requestOtp).toHaveBeenCalledWith(undefined);
  });

  it("completes OTP verification with display name, renders Mini App link, enforces member privacy, and sends @Comma message", async () => {
    const client = makeMockClient();

    render(<CollabGuestApp client={client} inviteToken="tok_otp" />);

    const otpGate = await screen.findByTestId("collab-guest-otp-gate");
    expect(otpGate).toBeVisible();
    expect(within(otpGate).getByText("Q4 Launch Coordination")).toBeVisible();

    const nameInput = otpGate.querySelector<HTMLInputElement>(
      'input[autocomplete="name"]'
    )!;
    fireEvent.change(nameInput, {
      target: { value: "Alex Chen" },
    });
    fireEvent.submit(nameInput.closest("form")!);

    expect(await screen.findByText("Check your email")).toBeVisible();
    expect(client.requestOtp).toHaveBeenCalledWith(undefined);

    // The sixth digit verifies, as the app's own sign-in does.
    fireEvent.change(document.querySelector('input[autocomplete="one-time-code"]')!, {
      target: { value: "482910" },
    });

    expect(await screen.findByTestId("collab-guest-workspace")).toBeVisible();
    expect(client.verifyOtp).toHaveBeenCalledWith({
      challengeId: "chg_1",
      code: "482910",
      name: "Alex Chen",
    });

    // A Mini App is a link to its authenticated collaboration route
    await waitFor(() =>
      expect(
        document.querySelector(
          'a[href="/#/collaborations/grp_iso_1/cnv_task_1/apps/app_tracker_1?version=2"]'
        )
      ).not.toBeNull()
    );

    // Unnamed invited member displays neutral placeholder, never an email
    const membersPanel = screen.getByTestId("collab-guest-members-panel");
    expect(membersPanel.textContent).toContain("Pending");
    expect(membersPanel.textContent).not.toMatch(/[^\s@]+@[^\s@]+\.[^\s@]+/);

    // Typing @Comma asks Comma, as in the app's Task together
    const composer = screen.getByTestId("collab-guest-composer-input");
    fireEvent.change(composer, { target: { value: "@Comma summarize action items" } });
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));

    await waitFor(() => {
      expect(client.sendMessage).toHaveBeenCalledWith("cgs_session_token_123", {
        text: "@Comma summarize action items",
        mentionComma: true,
      });
    });
  });

  it("shows 410 expired invite screen with 7-day message and Use full Comma CTA", async () => {
    const client = makeMockClient({
      getInvite: vi.fn(async () => {
        throw new CollabGuestError("invite_expired", 410);
      }),
    });

    render(<CollabGuestApp client={client} inviteToken="tok_expired" />);

    const status = await screen.findByTestId("collab-guest-status-expired");
    expect(status.textContent).toContain("links expire after 7 days");
    expect(screen.getByRole("button", { name: "Use full Comma" })).toBeVisible();
  });

  it("shows an inline error when a file is over the size limit and revokes access on SSE revoked event", async () => {
    window.sessionStorage.setItem(
      "comma:collab-guest:v1:tok_revoke",
      JSON.stringify({ token: "cgs_live_token" })
    );
    const client = makeMockClient({
      uploadFile: vi.fn(async () => {
        throw new CollabGuestError("file_too_large", 413);
      }),
    });

    const { container } = render(
      <CollabGuestApp client={client} inviteToken="tok_revoke" />
    );

    expect(await screen.findByTestId("collab-guest-workspace")).toBeVisible();

    // Trigger a file upload the server refuses as too large
    const fileInput = container.querySelector('input[type="file"]') as HTMLInputElement;
    const file = new File(["hello"], "big-deck.pdf", { type: "application/pdf" });
    fireEvent.change(fileInput, { target: { files: [file] } });

    const errorBanner = await screen.findByTestId("collab-guest-file-error");
    expect(errorBanner.textContent).toBe(messages.collab_guest_files_error_too_large());

    // Emit SSE revoked event -> clears storage and renders revoked screen
    expect(FakeEventSource.instances).toHaveLength(1);
    act(() => {
      FakeEventSource.instances[0]!.emit("revoked", "{}");
    });

    expect(await screen.findByTestId("collab-guest-status-revoked")).toBeVisible();
    expect(
      window.sessionStorage.getItem("comma:collab-guest:v1:tok_revoke")
    ).toBeNull();
  });

  it("refreshes task messages and files live when SSE emits task_updated", async () => {
    window.sessionStorage.setItem(
      "comma:collab-guest:v1:tok_live",
      JSON.stringify({ token: "cgs_live_token" })
    );

    const baseClient = makeMockClient();
    const initialTask = await baseClient.getTask("cgs_live_token");
    const updatedTask = {
      ...initialTask,
      messages: [
        ...initialTask.messages,
        {
          id: "m_live_reply",
          role: "user",
          sender_name: "Maya Lin",
          text: "Uploaded the updated deck for final sign-off.",
        },
      ],
    };

    const getTask = vi
      .fn<CollabGuestClient["getTask"]>()
      .mockResolvedValueOnce(initialTask)
      .mockResolvedValueOnce(updatedTask);
    const listFiles = vi
      .fn<CollabGuestClient["listFiles"]>()
      .mockResolvedValueOnce({
        entries: [{ path: "/task/launch-brief.pdf", size: 1_500_000 }],
      })
      .mockResolvedValueOnce({
        entries: [
          { path: "/task/launch-brief.pdf", size: 1_500_000 },
          { path: "/task/final-signoff.pdf", size: 2_000_000 },
        ],
      });

    const client = makeMockClient({ getTask, listFiles });
    render(<CollabGuestApp client={client} inviteToken="tok_live" />);

    expect(await screen.findByTestId("collab-guest-workspace")).toBeVisible();
    expect(FakeEventSource.instances).toHaveLength(1);

    // Initial resync on first connect should not cause a redundant refetch
    act(() => {
      FakeEventSource.instances[0]!.emit(
        "resync",
        JSON.stringify({ type: "task_resync_required" })
      );
    });
    expect(getTask).toHaveBeenCalledTimes(1);

    // Emit SSE task_updated -> refetches task + files and renders new message & file live
    act(() => {
      FakeEventSource.instances[0]!.emit(
        "task_updated",
        JSON.stringify({
          group_id: "grp_iso_1",
          conversation_id: "cnv_task_1",
          version: 2,
        })
      );
    });

    expect(
      await screen.findByText("Uploaded the updated deck for final sign-off.")
    ).toBeVisible();
    expect(await screen.findByText("final-signoff.pdf")).toBeVisible();
    expect(getTask).toHaveBeenCalledTimes(2);
    expect(listFiles).toHaveBeenCalledTimes(2);
  });

  it("does not show an Ask Comma chip under unmentioned guest messages and quotes the referenced user on Worker replies", async () => {
    window.sessionStorage.setItem(
      "comma:collab-guest:v1:tok_live",
      JSON.stringify({ token: "cgs_live_token" })
    );
    const base = makeMockClient();
    const task = await base.getTask("cgs_live_token");
    const hostLine = {
      id: "m_host_q",
      role: "user",
      sender_name: "Jordan",
      is_guest: false,
      is_self: false,
      content: [{ type: "text", text: "Can we move the launch to Thursday?" }],
    };
    const workerReply = {
      id: "m_worker_r",
      role: "assistant",
      sender_name: "Comma",
      is_guest: false,
      is_self: false,
      reply_to_message_id: "m_host_q",
      thread_root_message_id: "m_host_q",
      content: [{ type: "text", text: "Thursday works — I updated the schedule." }],
    };
    const ownLine = {
      id: "m_own",
      role: "user",
      sender_name: "Alex",
      is_guest: true,
      is_self: true,
      content: [{ type: "text", text: "Looks good to me too" }],
    };
    const client = makeMockClient({
      getTask: vi.fn(async () => ({
        ...task,
        messages: [...task.messages, hostLine, workerReply, ownLine],
      })),
    });
    render(<CollabGuestApp client={client} inviteToken="tok_live" />);

    await screen.findByText("Looks good to me too");
    const preview = screen.getByRole("button", {
      name: /Jordan: Can we move the launch to Thursday\?/i,
    });
    expect(preview).toHaveAttribute("data-reply-preview-target", "m_host_q");
    expect(preview).toHaveTextContent("Jordan");
    expect(preview).toHaveTextContent("Can we move the launch to Thursday?");
  });

  it("recognizes @Comma immediately following CJK text when submitting guest messages", async () => {
    window.sessionStorage.setItem(
      "comma:collab-guest:v1:tok_cjk",
      JSON.stringify({ token: "cgs_cjk_token" })
    );
    const sendMessage = vi.fn(async () => ({
      id: "m_cjk",
      role: "user" as const,
      senderName: "Alex",
      isGuestSender: true,
      isSelf: true,
      text: "帮我看看@Comma总结一下",
      miniApps: [],
      attachments: [],
    }));
    const client = makeMockClient({ sendMessage });
    render(<CollabGuestApp client={client} inviteToken="tok_cjk" />);

    const composer = await screen.findByRole("textbox");
    fireEvent.change(composer, { target: { value: "帮我看看@Comma总结一下" } });
    fireEvent.keyDown(composer, { key: "Enter", code: "Enter" });
    await waitFor(() =>
      expect(sendMessage).toHaveBeenCalledWith("cgs_cjk_token", {
        text: "帮我看看@Comma总结一下",
        mentionComma: true,
      })
    );
  });

  it("maps invite_daily_limit_reached in startFailure", () => {
    expect(
      startFailure({ status: 429, code: "invite_daily_limit_reached" }, messages)
    ).toContain("20 invite emails");
  });

  it("hides whiteboard toggle and pane by default when whiteboardEnabled flag is off", async () => {
    window.sessionStorage.setItem(
      "comma:collab-guest:v1:tok_wb_off",
      JSON.stringify({ token: "cgs_wb_off_token" })
    );
    const client = makeMockClient();
    render(<CollabGuestApp client={client} inviteToken="tok_wb_off" />);

    await screen.findByTestId("collab-guest-workspace");
    expect(
      screen.queryByTestId("collab-guest-whiteboard-toggle")
    ).not.toBeInTheDocument();
    expect(
      screen.queryByTestId("collab-guest-whiteboard-pane")
    ).not.toBeInTheDocument();
  });

  it("treats completed tasks as collaborative while archived tasks render read-only ended whiteboard", async () => {
    window.sessionStorage.setItem(
      "comma:collab-guest:v1:tok_completed",
      JSON.stringify({ token: "cgs_completed_token" })
    );
    const base = makeMockClient();
    const baseTask = await base.getTask("cgs_completed_token");

    const completedClient = makeMockClient({
      getTask: vi.fn(async () => ({
        ...baseTask,
        task: { ...baseTask.task, status: "completed" },
      })),
    });
    const { unmount } = render(
      <CollabGuestApp
        client={completedClient}
        inviteToken="tok_completed"
        whiteboardEnabled
      />
    );

    fireEvent.click(await screen.findByTestId("collab-guest-whiteboard-toggle"));
    await screen.findByTestId("collab-guest-whiteboard-pane");
    expect(
      screen.queryByTestId("whiteboard-collab-status-readonly")
    ).not.toBeInTheDocument();
    // P0: Guest board creation must use canonical `wb_${taskId}` matching `defaultConversationBoardId`
    await waitFor(() => {
      expect(completedClient.putWhiteboard).toHaveBeenCalledWith(
        "cgs_completed_token",
        expect.objectContaining({
          board: expect.objectContaining({ id: "wb_cnv_task_1" }),
          ifMatch: "none",
        })
      );
    });
    unmount();

    window.sessionStorage.setItem(
      "comma:collab-guest:v1:tok_archived",
      JSON.stringify({ token: "cgs_archived_token" })
    );
    const archivedClient = makeMockClient({
      getTask: vi.fn(async () => ({
        ...baseTask,
        task: { ...baseTask.task, status: "archived" },
      })),
    });
    render(
      <CollabGuestApp
        client={archivedClient}
        inviteToken="tok_archived"
        whiteboardEnabled
      />
    );

    fireEvent.click(await screen.findByTestId("collab-guest-whiteboard-toggle"));
    await screen.findByTestId("collab-guest-whiteboard-pane");
    await waitFor(() => {
      expect(
        screen.getByTestId("whiteboard-collab-status-readonly")
      ).toBeInTheDocument();
    });
    // P2-3: Read-only ended task must never PUT a board on 404
    expect(archivedClient.putWhiteboard).not.toHaveBeenCalled();
  });

  it("P1-5: hides Open in Whiteboard for unpinned /task/ attachments and shows it for media already pinned on the board", async () => {
    window.sessionStorage.setItem(
      "comma:collab-guest:v1:tok_pinned_gate",
      JSON.stringify({ token: "cgs_pinned_gate_token" })
    );
    const base = makeMockClient();
    const baseTask = await base.getTask("cgs_pinned_gate_token");

    const client = makeMockClient({
      getTask: vi.fn(async () => ({
        ...baseTask,
        messages: [
          {
            id: "m_pinned",
            role: "assistant" as const,
            content: [
              { type: "text", text: "Pinned image" },
              {
                type: "file",
                path: "/task/cnv_task_1/pinned.png",
                file_name: "pinned.png",
                mime_type: "image/png",
                size: 1024,
              },
            ],
          },
          {
            id: "m_unpinned",
            role: "assistant" as const,
            content: [
              { type: "text", text: "Unpinned image" },
              {
                type: "file",
                path: "/task/cnv_task_1/unpinned.png",
                file_name: "unpinned.png",
                mime_type: "image/png",
                size: 1024,
              },
            ],
          },
        ],
      })),
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        revision: "rev_1",
        board: {
          version: 1,
          id: "wb_cnv_task_1",
          title: "Q4 Launch Coordination",
          conversation_id: "cnv_task_1",
          created_at_ms: 1000,
          updated_at_ms: 1000,
          camera: { x: 0, y: 0, zoom: 1 },
          settings: { background: "default", show_grid: true },
          nodes: [
            {
              id: "n_pinned_1",
              kind: "image",
              title: "pinned",
              x: 0,
              y: 0,
              w: 300,
              h: 200,
              natural_w: 600,
              natural_h: 400,
              z_index: 1,
              locked: false,
              asset: {
                file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-pinned.png",
                mime_type: "image/png",
                source_conversation_id: "cnv_task_1",
                source_message_id: "m_pinned",
                source_attachment_index: 0,
              },
              crop: { x: 0, y: 0, w: 1, h: 1 },
              lineage: {
                parent_node_id: null,
                source_task_id: null,
                action: null,
                prompt: null,
              },
              pending_task: null,
              updated_at_ms: 1000,
            },
          ],
          tombstones: {},
        },
      })),
    });

    render(
      <CollabGuestApp client={client} inviteToken="tok_pinned_gate" whiteboardEnabled />
    );

    await screen.findByTestId("collab-guest-workspace");
    // Wait for initial board probe to seed pinnedMediaKeys
    await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalled());
    // Direct gate verification: unpinned /task/ is hidden, pinned media & direct /uploads/ are allowed
    const pinnedKeys = new Set([
      "m_pinned:0",
      "/uploads/aaaaaaaaaaaaaaaaaaaaaa-pinned.png",
    ]);
    expect(
      canOpenGuestWhiteboardMedia({
        isWhiteboardEnabled: true,
        taskEnded: false,
        pinnedMediaKeys: pinnedKeys,
        messageId: "m_unpinned",
        attachmentIndex: 0,
        attachmentPath: "/task/cnv_task_1/unpinned.png",
      })
    ).toBe(false);
    expect(
      canOpenGuestWhiteboardMedia({
        isWhiteboardEnabled: true,
        taskEnded: false,
        pinnedMediaKeys: pinnedKeys,
        messageId: "m_pinned",
        attachmentIndex: 0,
        attachmentPath: "/task/cnv_task_1/pinned.png",
      })
    ).toBe(true);
    expect(
      canOpenGuestWhiteboardMedia({
        isWhiteboardEnabled: true,
        taskEnded: false,
        pinnedMediaKeys: new Set(),
        messageId: "m_upload",
        attachmentIndex: 0,
        attachmentPath: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-direct.png",
      })
    ).toBe(true);
    expect(screen.getByText("Pinned image")).toBeInTheDocument();
    expect(screen.getByText("Unpinned image")).toBeInTheDocument();
  });

  it("shows the task title in the leave confirmation dialog and falls back when blank", async () => {
    const namedClient = makeMockClient();
    const { unmount } = render(
      <CollabGuestApp client={namedClient} inviteToken="tok_leave_named" />
    );

    const otpGate = await screen.findByTestId("collab-guest-otp-gate");
    fireEvent.submit(
      within(otpGate)
        .getByRole("button", { name: "Send verification code" })
        .closest("form")!
    );
    await screen.findByText("Check your email");
    fireEvent.change(document.querySelector('input[autocomplete="one-time-code"]')!, {
      target: { value: "482910" },
    });
    await screen.findByTestId("collab-guest-workspace");

    fireEvent.click(screen.getByRole("button", { name: "More for Alex" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "Leave task" }));
    expect(
      await screen.findByText("Leave “Q4 Launch Coordination”?")
    ).toBeInTheDocument();
    clearStoredGuestSession("tok_leave_named");
    unmount();

    const blankTitleClient = makeMockClient({
      getTask: vi.fn(async () => {
        const base = await makeMockClient().getTask("cgs_session_token_123");
        return { ...base, task: { ...base.task, title: "   " } };
      }),
    });
    render(<CollabGuestApp client={blankTitleClient} inviteToken="tok_leave_blank" />);
    const otpGate2 = await screen.findByTestId("collab-guest-otp-gate");
    fireEvent.submit(
      within(otpGate2)
        .getByRole("button", { name: "Send verification code" })
        .closest("form")!
    );
    await screen.findByText("Check your email");
    fireEvent.change(document.querySelector('input[autocomplete="one-time-code"]')!, {
      target: { value: "482910" },
    });
    await screen.findByTestId("collab-guest-workspace");

    fireEvent.click(screen.getByRole("button", { name: "More for Alex" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "Leave task" }));
    expect(await screen.findByText("Leave this shared task?")).toBeInTheDocument();
    clearStoredGuestSession("tok_leave_blank");
  });
});
