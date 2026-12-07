import type { MeetingRecorderValue } from "@comma/core/contract";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { cleanup, render, screen, waitFor } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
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
      expect(made).toContainEqual(["meetingRecorder.retryTaskSync", {}])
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
});
