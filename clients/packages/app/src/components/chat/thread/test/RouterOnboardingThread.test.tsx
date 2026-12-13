// @vitest-environment jsdom
import type { OnboardingTasksValue } from "@comma/core-client";
import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { RouterOnboardingThread } from "../RouterOnboardingThread";

let mockTasksValue: OnboardingTasksValue | null = null;
let mockPluginsValue: {
  status: "ready";
  workspace: string;
  plugins: Array<{ id: string; name: string; brand?: string; installed: boolean }>;
} | null = null;
let mockRecommendationsValue: Record<string, unknown> | null = null;
const mockCall = vi.fn().mockResolvedValue(null);
const mockInstall = vi.fn().mockResolvedValue(undefined);
const mockCancel = vi.fn();

vi.mock("@comma/core-client", () => ({
  useCall: () => mockCall,
  useTopic: (arg: { topic?: string } | null) => {
    if (!arg) return { value: null };
    if (arg.topic === "plugins") return { value: mockPluginsValue };
    if (arg.topic === "recommendations") return { value: mockRecommendationsValue };
    return { value: mockTasksValue };
  },
}));

vi.mock("../../../plugins/pluginInstall", () => ({
  usePluginInstall: () => ({
    install: mockInstall,
    cancel: mockCancel,
  }),
}));

vi.mock("../../../onboarding/onboardingPresence", () => ({
  useOnboardingOpen: () => false,
}));

beforeEach(() => {
  mockTasksValue = null;
  mockPluginsValue = null;
  mockRecommendationsValue = null;
  mockCall.mockClear();
  mockInstall.mockClear();
  mockCancel.mockClear();
});

afterEach(cleanup);

const starterValue: OnboardingTasksValue = {
  source: "starter",
  deviceName: null,
  observedAt: null,
  tasks: [
    {
      id: "starter_daily_inbox_brief",
      title: "Morning email & calendar brief",
      reason: "Summarize what matters before your first meeting",
      prompt: "Summarize my unread emails and today's calendar.",
      brand: "gmail",
      requiredPlugins: [
        { id: "gmail", name: "Gmail", brand: "gmail", installed: false },
        {
          id: "google-calendar",
          name: "Google Calendar",
          brand: "google-calendar",
          installed: false,
        },
      ],
    },
    {
      id: "starter_zero_auth_plan",
      title: "Break down a messy task",
      reason: "Turn a rough goal into concrete next steps",
      prompt: "Help me break down a project into concrete next steps.",
      brand: "comma",
      requiredPlugins: [],
    },
  ],
};

const computerValue: OnboardingTasksValue = {
  source: "computer",
  deviceName: "Lin’s MacBook",
  observedAt: 1795627000,
  tasks: [
    {
      id: "ctx_github_prs",
      title: "Review open pull requests",
      reason: "Active work in Cue",
      prompt: "Check my open PRs and tell me which need attention.",
      brand: "github",
      requiredPlugins: [
        { id: "github", name: "GitHub", brand: "github", installed: false },
      ],
    },
  ],
};

describe("RouterOnboardingThread", () => {
  it("renders fallback when onboarding tasks are not loaded yet", () => {
    render(
      <RouterOnboardingThread
        fallback={<div>Fallback empty state</div>}
        onSendPrompt={vi.fn()}
        workspaceId="ws_1"
      />
    );
    expect(screen.getByText("Fallback empty state")).toBeInTheDocument();
  });

  it("renders conversational starter bubbles, installs missing plugin on click, and sends ready tasks directly", async () => {
    const user = userEvent.setup();
    const onSendPrompt = vi.fn();
    const onOpenPlugins = vi.fn();
    mockTasksValue = starterValue;

    const { rerender } = render(
      <RouterOnboardingThread
        assistantName="Comma"
        fallback={<div>Fallback</div>}
        onOpenPlugins={onOpenPlugins}
        onSendPrompt={onSendPrompt}
        userName="Lin"
        workspaceId="ws_1"
      />
    );

    expect(screen.getByText("Hi Lin, I’m Comma.")).toBeInTheDocument();
    expect(screen.getByText("Connect Gmail")).toBeInTheDocument();
    expect(screen.getByText("Try now")).toBeInTheDocument();

    // Uninstalled plugin task triggers targeted plugin install (not generic Google)
    await user.click(
      screen.getByRole("button", { name: /Morning email & calendar brief/i })
    );
    expect(mockInstall).toHaveBeenCalledExactlyOnceWith({
      origin: "onboarding",
      pluginId: "gmail",
      workspaceId: "ws_1",
    });
    expect(onSendPrompt).not.toHaveBeenCalled();

    // Once required plugins become installed, pending task auto-starts
    mockTasksValue = {
      ...starterValue,
      tasks: starterValue.tasks.map((t) =>
        t.id === "starter_daily_inbox_brief"
          ? {
              ...t,
              requiredPlugins: t.requiredPlugins.map((p) => ({
                ...p,
                installed: true,
              })),
            }
          : t
      ),
    };
    rerender(
      <RouterOnboardingThread
        assistantName="Comma"
        fallback={<div>Fallback</div>}
        onOpenPlugins={onOpenPlugins}
        onSendPrompt={onSendPrompt}
        userName="Lin"
        workspaceId="ws_1"
      />
    );
    expect(onSendPrompt).toHaveBeenCalledWith(
      "Summarize my unread emails and today's calendar."
    );

    // Zero-auth ready task sends its prompt directly
    await user.click(screen.getByRole("button", { name: /Break down a messy task/i }));
    expect(onSendPrompt).toHaveBeenCalledWith(
      "Help me break down a project into concrete next steps."
    );
  });

  it("switches copy when desktop computer context tasks are available", () => {
    mockTasksValue = computerValue;
    render(
      <RouterOnboardingThread
        assistantName="Comma"
        fallback={<div>Fallback</div>}
        onSendPrompt={vi.fn()}
        workspaceId="ws_1"
      />
    );

    expect(
      screen.getByText(
        "Nice to meet you — we can start with a few things from Lin’s MacBook if you’d like."
      )
    ).toBeInTheDocument();
    expect(screen.getByText("Connect GitHub")).toBeInTheDocument();
  });

  it("lists all past-7-days recommended tasks with platform logos once connected platforms are scanned", async () => {
    const user = userEvent.setup();
    const onSendPrompt = vi.fn();
    mockTasksValue = computerValue;
    mockPluginsValue = {
      status: "ready",
      workspace: "ws_1",
      plugins: [
        { id: "github", name: "GitHub", brand: "github", installed: true },
        { id: "google-workspace", name: "Gmail", brand: "gmail", installed: true },
      ],
    };
    mockRecommendationsValue = {
      workspace: "ws_1",
      discovering: false,
      refreshing: false,
      failure: null,
      envelope: {
        state: "fresh",
        settings: {
          autoEnableNewSources: true,
          schedule: { enabled: true, hour: 9, minute: 0, timezone: "UTC" },
          sourcesCheckedAt: "2026-12-13T10:00:00Z",
          sourceRevision: 2,
          sources: [
            {
              appId: "github",
              appName: "GitHub",
              connectionId: "conn_gh",
              enabled: true,
              kind: "native_mcp_oauth",
              label: "alex",
            },
            {
              appId: "gmail",
              appName: "Gmail",
              connectionId: "conn_gmail",
              enabled: true,
              kind: "managed_oauth",
              label: "alex@example.com",
            },
          ],
        },
        snapshot: {
          generation: 1,
          summary: [],
          cards: [
            {
              id: "card_gh",
              template: "text-list@1",
              title: "GitHub",
              fallbackText: "GitHub recommendations",
              sourceIds: ["conn_gh"],
              items: [
                {
                  id: "gh_1",
                  parts: [
                    {
                      kind: "inline-link",
                      link: {
                        href: "https://github.com/acme/app/pull/412",
                        label: "PR #412",
                        objective: "Review billing retry PR #412 before release",
                        sourceId: "conn_gh",
                      },
                    },
                  ],
                  action: {
                    type: "send_to_comma",
                    label: "Create task",
                    requiresConfirmation: true,
                    prompt:
                      "Review billing retry PR #412 before release\n\nhttps://github.com/acme/app/pull/412",
                  },
                },
              ],
            },
            {
              id: "card_gmail",
              template: "text-list@1",
              title: "Gmail",
              fallbackText: "Gmail recommendations",
              sourceIds: ["conn_gmail"],
              items: [
                {
                  id: "mail_1",
                  parts: [
                    {
                      kind: "inline-link",
                      link: {
                        href: "https://mail.google.com/mail/u/0/#inbox/123",
                        label: "Q4 renewal",
                        objective: "Draft reply to Acme Corp on Q4 renewal terms",
                        sourceId: "conn_gmail",
                      },
                    },
                  ],
                  action: {
                    type: "send_to_comma",
                    label: "Create task",
                    requiresConfirmation: true,
                    prompt:
                      "Draft reply to Acme Corp on Q4 renewal terms\n\nhttps://mail.google.com/mail/u/0/#inbox/123",
                  },
                },
              ],
            },
          ],
        },
      },
    };

    render(
      <RouterOnboardingThread
        assistantName="Comma"
        fallback={<div>Fallback</div>}
        onOpenPlugins={vi.fn()}
        onSendPrompt={onSendPrompt}
        workspaceId="ws_1"
      />
    );

    expect(
      screen.getByText(
        "Looks like you’ve had a busy week — here are a few things I can help take off your plate:"
      )
    ).toBeInTheDocument();
    expect(
      screen.getByText("Review billing retry PR #412 before release")
    ).toBeInTheDocument();
    expect(
      screen.getByText("Draft reply to Acme Corp on Q4 renewal terms")
    ).toBeInTheDocument();
    expect(screen.getAllByText("Create task")).toHaveLength(2);
    expect(mockCall).toHaveBeenCalledWith(
      "recommendations.start",
      expect.objectContaining({ workspace: "ws_1" })
    );

    await user.click(
      screen.getByRole("button", { name: /Review billing retry PR #412/i })
    );
    expect(onSendPrompt).toHaveBeenCalledWith(
      "Review billing retry PR #412 before release\n\nhttps://github.com/acme/app/pull/412"
    );
  });

  it("unblocks authorizing state immediately from live plugins catalog even before onboardingTasks refetches", async () => {
    const user = userEvent.setup();
    const onSendPrompt = vi.fn();
    mockTasksValue = computerValue;
    mockPluginsValue = {
      status: "ready",
      workspace: "ws_1",
      plugins: [{ id: "github", name: "GitHub", brand: "github", installed: false }],
    };

    const { rerender } = render(
      <RouterOnboardingThread
        assistantName="Comma"
        fallback={<div>Fallback</div>}
        onOpenPlugins={vi.fn()}
        onSendPrompt={onSendPrompt}
        workspaceId="ws_1"
      />
    );

    await user.click(
      screen.getByRole("button", { name: /Review open pull requests/i })
    );
    expect(
      screen.getByText(/Finish connecting GitHub in your browser/i)
    ).toBeInTheDocument();

    // Only pluginsCatalog updates (onboardingTasks still has installed: false)
    mockPluginsValue = {
      status: "ready",
      workspace: "ws_1",
      plugins: [{ id: "github", name: "GitHub", brand: "github", installed: true }],
    };
    rerender(
      <RouterOnboardingThread
        assistantName="Comma"
        fallback={<div>Fallback</div>}
        onOpenPlugins={vi.fn()}
        onSendPrompt={onSendPrompt}
        workspaceId="ws_1"
      />
    );

    expect(screen.queryByText(/Finish connecting GitHub/i)).not.toBeInTheDocument();
    expect(onSendPrompt).toHaveBeenCalledWith(computerValue.tasks[0]!.prompt);
  });

  it("calls recommendations.start once without duplicate recommendations.refresh on first OAuth completion", async () => {
    const user = userEvent.setup();
    const onSendPrompt = vi.fn();
    mockTasksValue = computerValue;
    mockPluginsValue = {
      status: "ready",
      workspace: "ws_1",
      plugins: [{ id: "github", name: "GitHub", brand: "github", installed: false }],
    };
    mockRecommendationsValue = {
      discovering: false,
      refreshing: false,
      envelope: { state: "idle", snapshot: null },
    };

    const { rerender } = render(
      <RouterOnboardingThread
        assistantName="Comma"
        fallback={<div>Fallback</div>}
        onOpenPlugins={vi.fn()}
        onSendPrompt={onSendPrompt}
        workspaceId="ws_1"
      />
    );

    await user.click(
      screen.getByRole("button", { name: /Review open pull requests/i })
    );

    mockPluginsValue = {
      status: "ready",
      workspace: "ws_1",
      plugins: [{ id: "github", name: "GitHub", brand: "github", installed: true }],
    };
    rerender(
      <RouterOnboardingThread
        assistantName="Comma"
        fallback={<div>Fallback</div>}
        onOpenPlugins={vi.fn()}
        onSendPrompt={onSendPrompt}
        workspaceId="ws_1"
      />
    );

    expect(mockCall).toHaveBeenCalledWith(
      "recommendations.start",
      expect.objectContaining({ workspace: "ws_1" })
    );
    expect(mockCall).not.toHaveBeenCalledWith(
      "recommendations.refresh",
      expect.anything()
    );
    expect(onSendPrompt).not.toHaveBeenCalled();
  });
});
