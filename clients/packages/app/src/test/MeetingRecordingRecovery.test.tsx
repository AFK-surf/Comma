import type { MeetingRecorderValue } from "@comma/core/contract";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { cleanup, render, screen, waitFor } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
const navigate = vi.hoisted(() => vi.fn(async () => {}));
vi.mock("@tanstack/react-router", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@tanstack/react-router")>()),
  useRouter: () => ({ navigate }),
}));

import { MeetingRecorderHost } from "../components/MeetingRecorderHost";
import { MeetingRecorderWindowApp } from "../components/MeetingRecorderWindowApp";
import { useMeetingRecordingRecovery } from "../components/meetings/useMeetingRecordingRecovery";
import { SettingsCategory } from "./settingsHarness";

function baseRecorder(
  overrides: Partial<MeetingRecorderValue> = {}
): MeetingRecorderValue {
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
      durationMs: 12_000,
      level: 0.35,
      microphone: "on",
      permission: "granted",
      revision: 1,
      sampleRate: 48_000,
      status: "idle",
    },
    saved: null,
    ...overrides,
  };
}

function RecoverySettingsProbe() {
  const section = useMeetingRecordingRecovery({ enabled: true });
  return (
    <SettingsCategory
      category={{
        id: "meeting",
        icon: "meeting",
        label: "Meeting",
        sections: section ? [section] : [],
      }}
    />
  );
}

describe("Local meeting recording safeguards and recovery UI", () => {
  beforeEach(() => {
    installNativeBridgeMock();
  });

  afterEach(() => {
    cleanup();
    navigate.mockClear();
  });

  it("surfaces capture.reason microphone drop warnings in MeetingRecorderWindowApp", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "meetingRecorder") {
          return baseRecorder({
            phase: "recording",
            meeting: {
              bundleIdentifier: "us.zoom.xos",
              key: "zoom-1",
              kind: "native",
              name: "Zoom",
              processId: 123,
              since: 1_796_200_000_000,
              status: "active",
            },
            capture: {
              available: true,
              capped: false,
              channels: 1,
              durationMs: 12_000,
              level: 0.25,
              microphone: "unavailable",
              permission: "granted",
              reason: "Microphone stopped: Bluetooth device disconnected.",
              revision: 2,
              sampleRate: 48_000,
              status: "recording",
            },
          });
        }
        return undefined;
      },
    });

    render(core.wrap(<MeetingRecorderWindowApp />));
    expect(
      await screen.findByText("Microphone stopped: Bluetooth device disconnected.")
    ).toBeTruthy();
  });

  it("shows failed upload recovery controls in MeetingRecorderHost and Settings → Meetings", async () => {
    const made: [string, Record<string, unknown>][] = [];
    const openFolder = vi.fn(async () => ({ opened: true, repairedCount: 1 }));
    installNativeBridgeMock({
      audioCapture: {
        openRecordingsFolder: openFolder,
      },
    });

    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "meetingRecorder") {
          return baseRecorder({
            phase: "idle",
            pendingSyncs: [
              {
                occurrenceId: "occ-failed-1",
                title: "Weekly Design Review",
                archiveDate: "2026-12-03",
                startedAt: 1_796_200_000_000,
                status: "error",
                error: "Network timed out while uploading part 4 of 12.",
                uploadProgress: { uploadedParts: 3, totalParts: 12 },
                recording: {
                  channels: 1,
                  durationMs: 2_400_000,
                  driveFile: {
                    space: "comma-drive",
                    path: "recording/2026-12-03/Zoom 2026-12-03 10.00-10.40.m4a",
                  },
                  file: {
                    mediaType: "audio/mp4",
                    name: "Zoom 2026-12-03 10.00-10.40.m4a",
                    size: 14_500_000,
                  },
                  sampleRate: 16_000,
                },
              },
            ],
          });
        }
        return undefined;
      },
      calls: (name, raw) => {
        made.push([name, raw as Record<string, unknown>]);
        return null;
      },
    });

    const user = userEvent.setup();
    render(core.wrap(<MeetingRecorderHost />));

    expect(await screen.findByText("Upload failed")).toBeTruthy();
    expect(
      screen.getByText("Network timed out while uploading part 4 of 12.")
    ).toBeTruthy();

    await user.click(screen.getByRole("button", { name: "Retry" }));
    await waitFor(() =>
      expect(made).toContainEqual([
        "meetingRecorder.retryTaskSync",
        { occurrenceId: "occ-failed-1" },
      ])
    );

    await user.click(screen.getByRole("button", { name: "Open folder" }));
    await waitFor(() => expect(openFolder).toHaveBeenCalledTimes(1));

    cleanup();
    render(core.wrap(<RecoverySettingsProbe />));

    expect(await screen.findByText("Local recordings & recovery")).toBeTruthy();
    expect(screen.getByText("Weekly Design Review")).toBeTruthy();

    await user.click(screen.getByRole("button", { name: "Open folder" }));
    await waitFor(() => expect(openFolder).toHaveBeenCalledTimes(2));

    await user.click(screen.getByRole("button", { name: "Meeting actions" }));
    await user.click(
      await screen.findByRole("menuitem", { name: "Remove from queue" })
    );
    await waitFor(() =>
      expect(made).toContainEqual([
        "meetingRecorder.discardPendingSync",
        { occurrenceId: "occ-failed-1" },
      ])
    );
  });

  it("replaces Show in Drive with Open folder for Team Workspace local-only pending recordings", async () => {
    const openFolder = vi.fn(async () => ({ opened: true, repairedCount: 0 }));
    installNativeBridgeMock({
      audioCapture: {
        openRecordingsFolder: openFolder,
      },
    });

    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "meetingRecorder") {
          return baseRecorder({
            phase: "idle",
            pendingSyncs: [
              {
                occurrenceId: "occ-team-local-1",
                title: "Team Sync",
                archiveDate: "2026-12-03",
                startedAt: 1_796_200_000_000,
                status: "error",
                error: "Network timed out.",
                recording: {
                  channels: 1,
                  durationMs: 60_000,
                  driveFile: {
                    space: "local:ws-team",
                    path: "recording/2026-12-03/Zoom 2026-12-03 10.00-10.01.m4a",
                  },
                  file: {
                    mediaType: "audio/mp4",
                    name: "Zoom 2026-12-03 10.00-10.01.m4a",
                    size: 120_000,
                  },
                  sampleRate: 16_000,
                },
              },
            ],
          });
        }
        return undefined;
      },
    });

    const user = userEvent.setup();
    render(core.wrap(<RecoverySettingsProbe />));

    await user.click(await screen.findByRole("button", { name: "Meeting actions" }));
    expect(screen.queryByRole("menuitem", { name: "Show in Drive" })).toBeNull();
    await user.click(await screen.findByRole("menuitem", { name: "Open folder" }));
    await waitFor(() => expect(openFolder).toHaveBeenCalledTimes(1));
  });

  it("offers Send to current workspace when a failed recording belongs to another workspace", async () => {
    const made: [string, Record<string, unknown>][] = [];
    installNativeBridgeMock({
      audioCapture: {
        openRecordingsFolder: vi.fn(async () => ({ opened: true, repairedCount: 0 })),
      },
    });

    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            workspace: {
              id: "ws-team",
              group_id: "grp-team",
              name: "Acme Team",
              kind: "team",
              org_id: "org-1",
            },
          };
        }
        if (topic.topic === "meetingRecorder") {
          return baseRecorder({
            phase: "idle",
            pendingSyncs: [
              {
                occurrenceId: "occ-personal-402",
                title: "Stuck Personal Recording",
                archiveDate: "2026-12-03",
                startedAt: 1_796_200_000_000,
                status: "error",
                error: "Out of Comma credits.",
                workspaceId: "ws-personal",
                workspaceName: "Personal",
                workspaceKind: "standard",
                recording: {
                  channels: 1,
                  durationMs: 60_000,
                  driveFile: {
                    space: "comma-drive",
                    path: "recording/2026-12-03/Zoom 2026-12-03 10.00-10.01.m4a",
                  },
                  file: {
                    mediaType: "audio/mp4",
                    name: "Zoom 2026-12-03 10.00-10.01.m4a",
                    size: 120_000,
                  },
                  sampleRate: 16_000,
                },
              },
            ],
          });
        }
        return undefined;
      },
      calls: (name, raw) => {
        made.push([name, raw as Record<string, unknown>]);
        return null;
      },
    });

    const user = userEvent.setup();
    render(core.wrap(<MeetingRecorderHost />));

    expect(await screen.findByText("[Personal] Out of Comma credits.")).toBeTruthy();
    await user.click(screen.getByRole("button", { name: "Retry" }));
    await waitFor(() =>
      expect(made).toContainEqual([
        "meetingRecorder.retryTaskSync",
        { occurrenceId: "occ-personal-402" },
      ])
    );
    await user.click(screen.getByRole("button", { name: "Send to current workspace" }));
    await waitFor(() =>
      expect(made).toContainEqual([
        "meetingRecorder.retryTaskSync",
        { occurrenceId: "occ-personal-402", rebindToActive: true },
      ])
    );

    cleanup();
    made.length = 0;
    render(core.wrap(<RecoverySettingsProbe />));
    await user.click(await screen.findByRole("button", { name: "Meeting actions" }));
    await user.click(
      await screen.findByRole("menuitem", { name: "Send to current workspace" })
    );
    await waitFor(() =>
      expect(made).toContainEqual([
        "meetingRecorder.retryTaskSync",
        { occurrenceId: "occ-personal-402", rebindToActive: true },
      ])
    );
  });

  it("keeps archive failures out of the floating upload-failed block and offers Check the summary in Settings", async () => {
    installNativeBridgeMock({
      audioCapture: {
        openRecordingsFolder: vi.fn(async () => ({ opened: true, repairedCount: 0 })),
      },
    });

    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            workspace: {
              id: "ws-team",
              group_id: "grp-team",
              name: "Acme Team",
              kind: "team",
              org_id: "org-1",
            },
          };
        }
        if (topic.topic === "meetingRecorder") {
          return baseRecorder({
            phase: "idle",
            pendingSyncs: [
              {
                occurrenceId: "occ-archive-missing",
                title: "Silent Meeting",
                archiveDate: "2026-12-07",
                startedAt: 1_796_200_000_000,
                status: "error",
                archive: "missing",
                error:
                  "The meeting Task has no summary files yet. Continue the Task, then retry.",
                workspaceId: "ws-personal",
                workspaceName: "Personal",
                workspaceKind: "standard",
                task: {
                  groupId: "grp-personal",
                  taskId: "cnv-silent-1",
                  workspaceId: "ws-personal",
                },
                recording: {
                  channels: 1,
                  durationMs: 10_200,
                  driveFile: {
                    space: "comma-drive",
                    path: "recording/2026-12-07/Meeting 2026-12-07 11.00-11.00.m4a",
                  },
                  file: {
                    mediaType: "audio/mp4",
                    name: "Meeting 2026-12-07 11.00-11.00.m4a",
                    size: 92_874,
                  },
                  sampleRate: 16_000,
                },
              },
              {
                occurrenceId: "occ-archive-err",
                title: "Archive Disk Error",
                archiveDate: "2026-12-07",
                startedAt: 1_796_100_000_000,
                status: "error",
                archive: "error",
                error:
                  "Summary files could not be saved to this device. You can view them in the meeting Task and retry.",
                workspaceId: "ws-team",
                workspaceName: "Acme Team",
                workspaceKind: "team",
                task: {
                  groupId: "grp-team",
                  taskId: "cnv-err-1",
                  workspaceId: "ws-team",
                },
                recording: {
                  channels: 1,
                  durationMs: 30_000,
                  driveFile: {
                    space: "local:ws-team",
                    path: "recording/2026-12-07/Meeting 2026-12-07 10.00-10.00.m4a",
                  },
                  file: {
                    mediaType: "audio/mp4",
                    name: "Meeting 2026-12-07 10.00-10.00.m4a",
                    size: 120_000,
                  },
                  sampleRate: 16_000,
                },
              },
            ],
          });
        }
        return undefined;
      },
      calls: () => null,
    });

    const user = userEvent.setup();
    const { container } = render(core.wrap(<MeetingRecorderHost />));
    expect(container.querySelector('[data-slot="meeting-recording-block"]')).toBeNull();
    expect(screen.queryByRole("alert")).toBeNull();

    cleanup();
    render(core.wrap(<RecoverySettingsProbe />));
    expect(await screen.findByText("No summary yet")).toBeTruthy();
    expect(screen.getByText("Archive failed")).toBeTruthy();
    expect(
      screen.getByText(
        "The meeting Task has no summary files yet. Continue the Task, then retry."
      )
    ).toBeTruthy();

    const menus = screen.getAllByRole("button", { name: "Meeting actions" });
    await user.click(menus[0]!);
    expect(
      screen.queryByRole("menuitem", { name: "Send to current workspace" })
    ).toBeNull();
    await user.click(
      await screen.findByRole("menuitem", { name: "Check the summary" })
    );
    await waitFor(() =>
      expect(navigate).toHaveBeenCalledWith({
        to: "/tasks/$workspaceId/$groupId/$conversationId",
        params: {
          workspaceId: "ws-personal",
          groupId: "grp-personal",
          conversationId: "cnv-silent-1",
        },
      })
    );
  });
});
