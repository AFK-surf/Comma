import type {
  MeetingRecorderValue,
  PersonalMeetingItem,
  PersonalMeetingSettings,
  PersonalMeetingsValue,
  ResolvedWorkspace,
} from "@comma/core/contract";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { cleanup, render, screen, waitFor } from "@comma/test-utils/render";
import { MeetingRecorder } from "@comma/ui/components/meeting-recorder";
import userEvent from "@testing-library/user-event";
import type { ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { CommaWebClientSettingsProvider } from "../components/commaClientSettings";
import { MeetingRecorderHost } from "../components/MeetingRecorderHost";
import { PersonalMeetingJoinDialog } from "../components/meetings/PersonalMeetingJoinDialog";
import { usePersonalMeetingSettings } from "../components/meetings/usePersonalMeetingSettings";
import { SettingsCategory } from "./settingsHarness";

function withMeetingBotFlag(children: ReactNode, enabled = true) {
  return (
    <CommaWebClientSettingsProvider
      initialSettings={{
        ...defaultCommaClientSettings,
        personalMeetingBotEnabled: enabled,
      }}
    >
      {children}
    </CommaWebClientSettingsProvider>
  );
}

const baseSettings: PersonalMeetingSettings = {
  botName: null,
  effectiveBotName: "Lin's Comma",
  captionLanguage: "auto",
  calendarAutojoinMode: "off",
  preferLocalWhenDesktopActive: true,
  retainAudio: true,
  maxDurationSeconds: 10_800,
  maxActiveMeetings: 1,
  revision: 0,
};

function makeWorkspace(kind: "standard" | "team" | "guest"): ResolvedWorkspace {
  return {
    status: "ready",
    workspace: {
      id: `wsp_${kind}`,
      groupId: `grp_${kind}`,
      name: kind === "team" ? "Acme" : "Personal",
      kind,
    },
  };
}

function MeetingSettingsProbe({
  onOpenTask,
}: {
  onOpenTask?: (target: {
    workspaceId: string;
    groupId: string;
    conversationId: string;
  }) => void;
}) {
  const cloudBot = usePersonalMeetingSettings({
    enabled: true,
    ...(onOpenTask ? { onOpenTask } : {}),
  });
  return (
    <SettingsCategory
      category={{
        id: "meeting",
        icon: "meeting",
        label: "Meeting",
        sections: [
          {
            id: "meeting.recording",
            title: "Meeting",
            items: [],
          },
          ...(cloudBot ? [cloudBot.section] : []),
        ],
        ...(cloudBot ? { overlay: cloudBot.overlay } : {}),
      }}
    />
  );
}

describe("Personal cloud meeting bot UI", () => {
  beforeEach(() => {
    installNativeBridgeMock();
  });

  afterEach(() => {
    cleanup();
  });

  it("renders cloud bot settings on personal workspaces, saves updates, and lets the user leave an active bot", async () => {
    let settings = { ...baseSettings };
    let meetings: PersonalMeetingItem[] = [
      {
        meetingId: "mtg-active",
        groupId: "grp_standard",
        provider: "comma",
        status: "in_meeting",
        meetUrl: "https://meet.google.com/abc-defg-hij",
        meetCode: "abc-defg-hij",
        title: "Design Review",
        botName: "Lin's Comma",
        conversationId: "conv-design",
        startedAt: "2026-12-02T06:00:00Z",
        endedAt: null,
        errorReason: null,
      },
    ];
    const made: [string, Record<string, unknown>][] = [];
    const onOpenTask = vi.fn();

    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return makeWorkspace("standard");
        if (topic.topic === "personalMeetings") {
          const val: PersonalMeetingsValue = {
            workspace: "wsp_standard",
            groupId: "grp_standard",
            supported: true,
            settings,
            meetings,
            settingsError: false,
            meetingsError: false,
          };
          return val;
        }
        return undefined;
      },
      calls: (name, raw) => {
        const params = raw as Record<string, unknown>;
        made.push([name, params]);
        if (name === "personalMeetings.updateSettings") {
          settings = {
            ...settings,
            ...(params.botName !== undefined
              ? {
                  botName: params.botName as string | null,
                  effectiveBotName: (params.botName as string | null) ?? "Lin's Comma",
                }
              : {}),
            ...(params.retainAudio !== undefined
              ? { retainAudio: params.retainAudio as boolean }
              : {}),
            revision: settings.revision + 1,
          };
          core.changed("personalMeetings");
          return settings;
        }
        if (name === "personalMeetings.leave") {
          meetings = meetings.map((m) =>
            m.meetingId === params.meetingId ? { ...m, status: "leaving" } : m
          );
          core.changed("personalMeetings");
          return { meetingId: params.meetingId, status: "leaving" };
        }
        return null;
      },
    });

    const user = userEvent.setup();
    render(
      withMeetingBotFlag(core.wrap(<MeetingSettingsProbe onOpenTask={onOpenTask} />))
    );

    expect(await screen.findByText("Cloud meeting bot")).toBeTruthy();
    expect(await screen.findByText("Design Review")).toBeTruthy();

    await user.click(screen.getByRole("button", { name: "Meeting actions" }));
    await user.click(await screen.findByRole("menuitem", { name: "View task" }));
    expect(onOpenTask).toHaveBeenCalledWith({
      workspaceId: "wsp_standard",
      groupId: "grp_standard",
      conversationId: "conv-design",
    });

    await user.click(screen.getByRole("button", { name: "Meeting actions" }));
    await user.click(await screen.findByRole("menuitem", { name: "Leave" }));
    await waitFor(() =>
      expect(made).toContainEqual([
        "personalMeetings.leave",
        { groupId: "grp_standard", meetingId: "mtg-active" },
      ])
    );

    const retainToggle = screen.getByRole("switch", {
      name: /Save meeting audio/i,
    });
    await user.click(retainToggle);
    await waitFor(() =>
      expect(made).toContainEqual([
        "personalMeetings.updateSettings",
        { groupId: "grp_standard", retainAudio: false, revision: 0 },
      ])
    );
  });

  it("hides cloud meeting bot settings on team and guest workspaces", () => {
    for (const kind of ["team", "guest"] as const) {
      const core = createScriptedCore({
        values: (topic) => {
          if (topic.topic === "workspace") return makeWorkspace(kind);
          if (topic.topic === "personalMeetings") {
            return {
              workspace: `wsp_${kind}`,
              groupId: `grp_${kind}`,
              supported: false,
              settings: null,
              meetings: [],
              settingsError: false,
              meetingsError: false,
            } satisfies PersonalMeetingsValue;
          }
          return undefined;
        },
      });
      render(withMeetingBotFlag(core.wrap(<MeetingSettingsProbe />)));
      expect(screen.queryByText("Cloud meeting bot")).toBeNull();
      cleanup();
    }
  });

  it("hides cloud meeting bot UI and skips personalMeetings subscription when Debug flag is off", () => {
    const subscribedTopics: string[] = [];
    const core = createScriptedCore({
      values: (topic) => {
        if (typeof topic.topic === "string") subscribedTopics.push(topic.topic);
        if (topic.topic === "workspace") return makeWorkspace("standard");
        if (topic.topic === "personalMeetings") {
          return {
            workspace: "wsp_standard",
            groupId: "grp_standard",
            supported: true,
            settings: baseSettings,
            meetings: [
              {
                meetingId: "mtg-hidden",
                groupId: "grp_standard",
                provider: "comma",
                status: "in_meeting",
                meetUrl: "https://meet.google.com/abc-defg-hij",
                meetCode: "abc-defg-hij",
                title: "Hidden Call",
                botName: "Lin's Comma",
                conversationId: "conv-hidden",
                startedAt: "2026-12-02T06:00:00Z",
                endedAt: null,
                errorReason: null,
              },
            ],
            settingsError: false,
            meetingsError: false,
          } satisfies PersonalMeetingsValue;
        }
        return undefined;
      },
    });
    render(
      withMeetingBotFlag(
        core.wrap(
          <>
            <MeetingSettingsProbe />
            <MeetingRecorderHost />
          </>
        ),
        false
      )
    );
    expect(screen.queryByText("Cloud meeting bot")).toBeNull();
    expect(screen.queryByTestId("personal-meeting-bot-bar")).toBeNull();
    expect(subscribedTopics).not.toContain("personalMeetings");
  });

  it("validates Google Meet input, warns when local recording is active, and dispatches join", async () => {
    const made: [string, Record<string, unknown>][] = [];
    const onOpenChange = vi.fn();
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return makeWorkspace("standard");
        if (topic.topic === "personalMeetings") {
          return {
            workspace: "wsp_standard",
            groupId: "grp_standard",
            supported: true,
            settings: baseSettings,
            meetings: [],
            settingsError: false,
            meetingsError: false,
          } satisfies PersonalMeetingsValue;
        }
        if (topic.topic === "meetingRecorder") {
          return {
            clientVisible: true,
            phase: "recording",
            revision: 1,
            generation: 1,
            meeting: null,
            capture: {
              available: true,
              capped: false,
              channels: 1,
              durationMs: 5_000,
              level: 0.4,
              microphone: "on",
              permission: "granted",
              revision: 1,
              sampleRate: 48_000,
              status: "recording",
            },
            saved: null,
          } satisfies MeetingRecorderValue;
        }
        return undefined;
      },
      calls: (name, raw) => {
        made.push([name, raw as Record<string, unknown>]);
        if (name === "personalMeetings.join") {
          return {
            meetingId: "mtg-new",
            groupId: "grp_standard",
            provider: "comma",
            status: "joining",
            meetUrl: "https://meet.google.com/abc-defg-hij",
            meetCode: "abc-defg-hij",
            title: "Customer Sync",
            botName: "Lin's Comma",
            conversationId: "conv-new",
            startedAt: null,
            endedAt: null,
            errorReason: null,
          } satisfies PersonalMeetingItem;
        }
        return null;
      },
    });

    const user = userEvent.setup();
    render(
      withMeetingBotFlag(
        core.wrap(<PersonalMeetingJoinDialog open={true} onOpenChange={onOpenChange} />)
      )
    );

    expect(
      await screen.findByTestId("personal-meeting-double-record-warning")
    ).toBeTruthy();

    const submit = screen.getByRole("button", { name: "Invite bot" });
    expect((submit as HTMLButtonElement).disabled).toBe(true);

    await user.type(
      screen.getByRole("textbox", { name: "Google Meet link" }),
      "abc-defg-hij"
    );
    await user.type(
      screen.getByRole("textbox", { name: "Meeting title (optional)" }),
      "Customer Sync"
    );
    expect((submit as HTMLButtonElement).disabled).toBe(false);

    await user.click(submit);
    await waitFor(() =>
      expect(made).toContainEqual([
        "personalMeetings.join",
        {
          groupId: "grp_standard",
          meetUrl: "https://meet.google.com/abc-defg-hij",
          title: "Customer Sync",
        },
      ])
    );
    expect(onOpenChange).toHaveBeenCalledWith(false);
  });

  it("renders floating cloud bot status bar inside MeetingRecorderHost and supports Leave", async () => {
    const made: [string, Record<string, unknown>][] = [];
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return makeWorkspace("standard");
        if (topic.topic === "personalMeetings") {
          return {
            workspace: "wsp_standard",
            groupId: "grp_standard",
            supported: true,
            settings: baseSettings,
            meetings: [
              {
                meetingId: "mtg-wait",
                groupId: "grp_standard",
                provider: "comma",
                status: "waiting_room",
                meetUrl: "https://meet.google.com/abc-defg-hij",
                meetCode: "abc-defg-hij",
                title: "Product Sync",
                botName: "Lin's Comma",
                conversationId: "conv-sync",
                startedAt: null,
                endedAt: null,
                errorReason: null,
              },
            ],
            settingsError: false,
            meetingsError: false,
          } satisfies PersonalMeetingsValue;
        }
        return undefined;
      },
      calls: (name, raw) => {
        made.push([name, raw as Record<string, unknown>]);
        return { meetingId: "mtg-wait", status: "leaving" };
      },
    });

    const user = userEvent.setup();
    render(withMeetingBotFlag(core.wrap(<MeetingRecorderHost />)));

    expect(await screen.findByTestId("personal-meeting-bot-bar")).toBeTruthy();
    expect(screen.getByText("Waiting to be admitted")).toBeTruthy();
    expect(screen.getByText("Product Sync")).toBeTruthy();

    await user.click(screen.getByRole("button", { name: "Leave" }));
    await waitFor(() =>
      expect(made).toContainEqual([
        "personalMeetings.leave",
        { groupId: "grp_standard", meetingId: "mtg-wait" },
      ])
    );
  });

  it("offers the cloud bot from the Start menu on MeetingRecorder detected phase", async () => {
    const onSendBot = vi.fn();
    const user = userEvent.setup();
    render(
      <MeetingRecorder
        phase="detected"
        appName="Google Meet"
        onStart={vi.fn()}
        onSendBot={onSendBot}
        onDismiss={vi.fn()}
      />
    );
    await user.click(screen.getByRole("button", { name: "Other ways to record" }));
    await user.click(
      await screen.findByRole("menuitem", { name: "Send cloud bot instead" })
    );
    expect(onSendBot).toHaveBeenCalledTimes(1);
  });

  it("shows failed bot reason with one-click Retry, Use local fallback, and Dismiss inside MeetingRecorderHost", async () => {
    const made: [string, Record<string, unknown>][] = [];
    const failed: PersonalMeetingItem = {
      meetingId: "mtg-fail",
      groupId: "grp_standard",
      provider: "comma",
      status: "failed",
      meetUrl: "https://meet.google.com/abc-defg-hij",
      meetCode: "abc-defg-hij",
      title: "Customer Sync",
      botName: "Lin's Comma",
      conversationId: "conv-fail",
      startedAt: "2026-12-03T02:00:00Z",
      endedAt: "2026-12-03T02:02:00Z",
      errorReason: "meet-rejected",
    };
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return makeWorkspace("standard");
        if (topic.topic === "personalMeetings") {
          return {
            workspace: "wsp_standard",
            groupId: "grp_standard",
            supported: true,
            settings: baseSettings,
            meetings: [failed],
            failedMeeting: failed,
            settingsError: false,
            meetingsError: false,
          } satisfies PersonalMeetingsValue;
        }
        if (topic.topic === "meetingRecorder") {
          return {
            clientVisible: true,
            phase: "idle",
            revision: 1,
            generation: 1,
            meeting: null,
            capture: {
              available: true,
              capped: false,
              channels: 1,
              durationMs: 0,
              level: 0,
              microphone: "on",
              permission: "granted",
              revision: 1,
              sampleRate: 48_000,
              status: "idle",
            },
            saved: null,
          } satisfies MeetingRecorderValue;
        }
        return undefined;
      },
      calls: (name, raw) => {
        made.push([name, raw as Record<string, unknown>]);
        if (name === "personalMeetings.join") {
          return { ...failed, meetingId: "mtg-retry", status: "joining" };
        }
        return null;
      },
    });

    const user = userEvent.setup();
    render(withMeetingBotFlag(core.wrap(<MeetingRecorderHost />)));

    expect(await screen.findByText("Bot failed to join")).toBeTruthy();
    expect(screen.getByText("Google Meet refused guest join.")).toBeTruthy();

    await user.click(screen.getByRole("button", { name: "Retry" }));
    await waitFor(() =>
      expect(made).toContainEqual([
        "personalMeetings.join",
        {
          groupId: "grp_standard",
          meetUrl: "https://meet.google.com/abc-defg-hij",
          title: "Customer Sync",
        },
      ])
    );

    await user.click(screen.getByRole("button", { name: "Use local" }));
    await waitFor(() =>
      expect(made).toContainEqual([
        "personalMeetings.dismissFailed",
        { meetingId: "mtg-fail" },
      ])
    );
    expect(made.some(([name]) => name === "meetingRecorder.startManual")).toBe(true);
  });

  it("maps specific backend error codes in PersonalMeetingJoinDialog", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return makeWorkspace("standard");
        if (topic.topic === "personalMeetings") {
          return {
            workspace: "wsp_standard",
            groupId: "grp_standard",
            supported: true,
            settings: baseSettings,
            meetings: [],
            settingsError: false,
            meetingsError: false,
          } satisfies PersonalMeetingsValue;
        }
        return undefined;
      },
      calls: (name) => {
        if (name === "personalMeetings.join") {
          const err = Object.assign(new Error("disabled"), {
            code: "personal_meeting_bot_disabled",
            status: 403,
          });
          throw err;
        }
        return null;
      },
    });

    const user = userEvent.setup();
    render(
      withMeetingBotFlag(
        core.wrap(<PersonalMeetingJoinDialog open={true} onOpenChange={vi.fn()} />)
      )
    );
    await user.type(
      screen.getByRole("textbox", { name: "Google Meet link" }),
      "abc-defg-hij"
    );
    await user.click(screen.getByRole("button", { name: "Invite bot" }));
    expect(
      await screen.findByText("Cloud meeting bot is disabled in Settings.")
    ).toBeTruthy();
  });
});
