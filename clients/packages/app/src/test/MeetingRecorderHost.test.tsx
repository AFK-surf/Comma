import type { MeetingRecorderValue } from "@comma/core-client";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import {
  act,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { messages } from "@comma/i18n";
import { renderWithLocale } from "./renderWithLocale";
import { toast, Toaster, type ToastText } from "@comma/ui/components/toast";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CommaAuthContext } from "../components/auth-context";
import { MeetingRecorderHost } from "../components/MeetingRecorderHost";
import {
  runApplicationMenuCommand,
  useEnabledApplicationMenuCommands,
} from "../components/application-menu/useApplicationMenu";
import { AppCommandPalette } from "../components/search/AppCommandPalette";
import { MeetingRecorderWindowApp } from "../components/MeetingRecorderWindowApp";
import { createTestCommaAuthValue } from "./productInboxProjectionHarness";

const navigate = vi.hoisted(() => vi.fn(async () => {}));
vi.mock("@tanstack/react-router", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@tanstack/react-router")>()),
  useNavigate: () => navigate,
  useRouter: () => ({ navigate }),
}));
const meeting = {
  key: "zoom:1",
  name: "Zoom",
  bundleIdentifier: "us.zoom.xos",
  kind: "native" as const,
  processId: 42,
  since: 1,
  status: "active" as const,
};
const toastText = (value: ToastText) => (typeof value === "function" ? value() : value);

const recording = {
  channels: 1,
  sampleRate: 16000,
  durationMs: 15000,
  file: { name: "meeting.m4a", size: 480044, mediaType: "audio/mp4" as const },
  driveFile: { space: "comma-drive", path: "recording/2026-09-08/meeting.m4a" },
};
const capture = {
  available: true,
  capped: false,
  channels: 2,
  durationMs: 0,
  level: 0.2,
  microphone: "on" as const,
  permission: "granted" as const,
  revision: 1,
  sampleRate: 48000,
  status: "recording" as const,
};
const task = { groupId: "group-1", taskId: "task-1", workspaceId: "ws-1" };
afterEach(() => {
  vi.restoreAllMocks();
  act(() => toast.dismissAll());
});

/** The core's meeting recorder as a test scripts it: what it shows, and the calls the UI makes. */
function setup(phase: MeetingRecorderValue["phase"] = "detected") {
  let revision = 1;
  let value: MeetingRecorderValue = {
    clientVisible: true,
    phase,
    revision,
    generation: 3,
    meeting,
    capture: { ...capture, status: phase === "detected" ? "idle" : "recording" },
    saved: null,
  };
  const calls: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "meetingRecorder" ? value : undefined),
    calls: (name, params) => {
      calls.push([name, params]);
      return name === "meetingRecorder.acknowledgeSaved" ? null : value;
    },
  });
  const show = (patch: Partial<MeetingRecorderValue>) =>
    act(async () => {
      value = { ...value, ...patch, revision: ++revision };
      core.changed("meetingRecorder");
    });
  installNativeBridgeMock({
    platform: "electron",
    audioCapture: {
      openSaved: vi.fn(async () => ({ status: "opened" as const })),
    } as never,
  });
  const saved = vi.spyOn(toast, "success");
  const view = render(
    core.wrap(
      <CommaAuthContext.Provider value={createTestCommaAuthValue()}>
        <MeetingRecorderHost />
        <MeetingRecorderWindowApp />
      </CommaAuthContext.Provider>
    )
  );
  return { ...view, core, calls, show, saved };
}
const desktop = () => screen.getByTestId("desktop-meeting-recorder");
const block = () =>
  document.querySelector('[data-slot="meeting-recording-block"]') as HTMLElement;
const named = (calls: [string, unknown][], name: string) =>
  calls.filter(([call]) => call === name).map(([, params]) => params);
function EnabledMenuProbe() {
  const enabled = useEnabledApplicationMenuCommands();
  return <output data-testid="enabled-menu">{enabled.join(",")}</output>;
}

describe("shared meeting recorder surfaces", () => {
  it("shows the desktop prompt, and both surfaces control the meeting the core shows", async () => {
    const h = setup();
    await waitFor(() => expect(desktop()).toHaveAttribute("data-phase", "detected"));
    expect(block()).toBeNull();
    fireEvent.click(within(desktop()).getByRole("button", { name: "Start recording" }));
    await waitFor(() =>
      expect(named(h.calls, "meetingRecorder.action")).toEqual([
        { action: "start", meetingKey: meeting.key, generation: 3 },
      ])
    );
    await h.show({ phase: "recording" });
    await waitFor(() => expect(block()).not.toBeNull());
    expect(desktop()).toHaveAttribute("data-phase", "recording");
    fireEvent.click(within(block()).getByRole("button", { name: /^Pause$/ }));
    await h.show({ phase: "paused", capture: { ...capture, status: "paused" } });
    fireEvent.click(
      within(desktop()).getByRole("button", { name: "Resume recording" })
    );
    await h.show({ phase: "recording", capture });
    fireEvent.click(within(block()).getByRole("button", { name: "Stop recording" }));
    await waitFor(() =>
      expect(
        named(h.calls, "meetingRecorder.action").map(
          (p) => (p as { action: string }).action
        )
      ).toEqual(["start", "pause", "resume", "stop"])
    );
    await h.show({ phase: "saving" });
    expect(block()).toHaveAttribute("data-phase", "saving");
    expect(h.saved).not.toHaveBeenCalled();
    await h.show({ phase: "idle", meeting: null, saved: { receiptId: 1, recording } });
    expect(block()).toBeNull();
    await waitFor(() => expect(h.saved).toHaveBeenCalledOnce());
    expect(screen.queryByTestId("desktop-meeting-recorder")).toBeNull();
    await waitFor(() =>
      expect(named(h.calls, "meetingRecorder.acknowledgeSaved")).toEqual([
        { receiptId: 1 },
      ])
    );
    const options = h.saved.mock.calls[0]![1]!;
    expect(options.testId).toBe("meeting-recording-saved");
    await act(async () => {
      options.actions![0]!.onPress!();
    });
    expect(navigate).toHaveBeenCalledWith(
      expect.objectContaining({
        to: "/drive",
        search: expect.objectContaining({ path: recording.driveFile.path }),
      })
    );
    expect(options.actions).toHaveLength(1);
  });

  it("shows the recording again after the client projection remounts", async () => {
    const h = setup("recording");
    await waitFor(() => expect(block()).not.toBeNull());
    h.unmount();
    render(h.core.wrap(<MeetingRecorderHost />));
    await waitFor(() => expect(block()).not.toBeNull());
  });

  it("keeps a pending receipt until its Task accepts it, then opens the Task", async () => {
    const h = setup("saving");
    await h.show({
      phase: "idle",
      meeting: null,
      saved: { receiptId: 1, recording, smartSummary: true, summary: "pending" },
    });
    await waitFor(() => expect(h.saved).toHaveBeenCalled());
    expect(named(h.calls, "meetingRecorder.acknowledgeSaved")).toEqual([]);
    expect(
      h.saved.mock.calls.at(-1)![1]!.actions?.map(({ label }) => toastText(label))
    ).toEqual(["Show in Drive"]);
    await h.show({
      saved: { receiptId: 1, recording, smartSummary: true, summary: "queued", task },
    });
    await waitFor(() =>
      expect(named(h.calls, "meetingRecorder.acknowledgeSaved")).toEqual([
        { receiptId: 1 },
      ])
    );
    const options = h.saved.mock.calls.at(-1)![1]!;
    expect(options.actions?.map(({ label }) => toastText(label))).toEqual([
      "Check the summary",
      "Show in Drive",
    ]);
    await act(async () => {
      options.actions![0]!.onPress!();
    });
    expect(navigate).toHaveBeenCalledWith({
      params: { conversationId: "task-1", groupId: "group-1", workspaceId: "ws-1" },
      to: "/tasks/$workspaceId/$groupId/$conversationId",
    });
  });

  it("translates the failed retry in place without submitting another retry", async () => {
    const retry = Promise.withResolvers<void>();
    const receipt: MeetingRecorderValue = {
      clientVisible: true,
      phase: "idle",
      revision: 1,
      generation: 3,
      meeting: null,
      capture,
      saved: { receiptId: 1, recording, archive: "error" },
    };
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "meetingRecorder" ? receipt : undefined),
      calls: (name) =>
        name === "meetingRecorder.retryTaskSync" ? retry.promise : null,
    });
    const { switchLocale } = renderWithLocale(
      core.wrap(
        <CommaAuthContext.Provider value={createTestCommaAuthValue()}>
          <MeetingRecorderHost />
          <Toaster />
        </CommaAuthContext.Provider>
      )
    );
    const saved = await screen.findByTestId("meeting-recording-saved");
    fireEvent.click(within(saved).getByRole("button", { name: "Retry" }));
    switchLocale("zh-CN");
    await act(async () => retry.reject(new Error("Offline")));
    const failure = await screen.findByText(
      messages.recording_summary_failed(undefined, { locale: "zh-CN" })
    );
    switchLocale("en");
    expect(
      screen.getByText(messages.recording_summary_failed(undefined, { locale: "en" }))
    ).toBe(failure);
    expect(screen.getByTestId("meeting-recording-saved")).toBe(saved);
    expect(core.sentTo("meetingRecorder.retryTaskSync")).toEqual([{}]);
  });

  it("retries a failed submission while keeping the Task and Drive", async () => {
    const h = setup("saving");
    const failed = vi.spyOn(toast, "error").mockImplementation(() => "failed");
    await h.show({
      phase: "idle",
      meeting: null,
      saved: {
        receiptId: 1,
        recording,
        smartSummary: true,
        summary: "error",
        summaryError: "Meeting submission (submit): HTTP 503.",
        task,
      },
    });
    await waitFor(() => expect(failed).toHaveBeenCalled());
    const options = failed.mock.calls.at(-1)![1]!;
    expect(options.actions?.map(({ label }) => toastText(label))).toEqual([
      "Check the summary",
      "Retry",
      "Show in Drive",
    ]);
    await act(async () => {
      options.actions![1]!.onPress!();
    });
    await waitFor(() =>
      expect(named(h.calls, "meetingRecorder.retryTaskSync")).toEqual([{}])
    );
    expect(named(h.calls, "meetingRecorder.acknowledgeSaved")).toEqual([]);
  });

  it("tells a Task without summary files apart from one still preparing them and a failed Drive save", async () => {
    const h = setup("idle");
    const failed = vi.spyOn(toast, "error").mockImplementation(() => "failed");
    const saved = { recording, smartSummary: true, summary: "queued" as const, task };
    await h.show({ saved: { ...saved, receiptId: 1, archive: "missing" } });
    await waitFor(() => expect(failed).toHaveBeenCalledTimes(1));
    expect(toastText(failed.mock.calls[0]![0])).toBe(
      "The meeting Task has no summary files yet. Continue the Task, then retry."
    );
    expect(
      failed.mock.calls[0]![1]!.actions?.map(({ label }) => toastText(label))
    ).toEqual(["Check the summary", "Retry", "Show in Drive"]);
    await h.show({ saved: { ...saved, receiptId: 2, archive: "error" } });
    await waitFor(() => expect(failed).toHaveBeenCalledTimes(2));
    expect(toastText(failed.mock.calls[1]![0])).toMatch(/could not be saved to Drive/);
    await h.show({ saved: { ...saved, receiptId: 3, archive: "pending" } });
    await waitFor(() => expect(failed).toHaveBeenCalledTimes(3));
    expect(toastText(failed.mock.calls[2]![0])).toBe(
      "The meeting Task is still preparing its summary files. Retry later."
    );
    expect(named(h.calls, "meetingRecorder.acknowledgeSaved")).toEqual([]);
  });

  it("registers record-start globally when idle and starts manual recording from Cmd+K", async () => {
    let revision = 1;
    let value: MeetingRecorderValue = {
      clientVisible: true,
      phase: "idle",
      revision,
      generation: 5,
      meeting: null,
      capture: { ...capture, status: "idle" },
      saved: null,
    };
    const calls: [string, unknown][] = [];
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "meetingRecorder" ? value : undefined),
      calls: (name, params) => {
        calls.push([name, params]);
        if (name === "search.tasks") return { status: "ok", results: [], scope: null };
        if (name === "search.taskFiles") return { files: [], scope: null };
        return value;
      },
    });
    const show = (patch: Partial<MeetingRecorderValue>) =>
      act(async () => {
        value = { ...value, ...patch, revision: ++revision };
        core.changed("meetingRecorder");
      });
    installNativeBridgeMock({
      platform: "electron",
      applicationMenu: {
        update: vi.fn(async () => {}),
        onCommand: () => () => {},
      },
      audioCapture: {
        openSaved: vi.fn(async () => ({ status: "opened" as const })),
      } as never,
    });

    const onOpenChange = vi.fn();
    render(
      core.wrap(
        <CommaAuthContext.Provider value={createTestCommaAuthValue()}>
          <MeetingRecorderHost />
          <EnabledMenuProbe />
          <AppCommandPalette
            open
            onOpenChange={onOpenChange}
            onActionClose={() => onOpenChange(false)}
          />
        </CommaAuthContext.Provider>
      )
    );

    await waitFor(() =>
      expect(screen.getByTestId("enabled-menu")).toHaveTextContent("record-start")
    );
    const input = screen.getByRole("combobox");
    fireEvent.change(input, { target: { value: "录制" } });
    const startItem = await screen.findByRole("option", { name: /Start Recording/i });
    fireEvent.click(startItem);

    await waitFor(() =>
      expect(named(calls, "meetingRecorder.startManual")).toEqual([{ generation: 5 }])
    );

    // While recording, record-start is withdrawn and pause/stop take over.
    await show({
      phase: "recording",
      meeting: {
        bundleIdentifier: "surf.comma.manual",
        key: "manual:1:1",
        kind: "manual",
        name: "Meeting",
        processId: 0,
        since: 1,
        status: "active",
      },
      capture: { ...capture, status: "recording" },
    });
    await waitFor(() => {
      const text = screen.getByTestId("enabled-menu").textContent ?? "";
      expect(text).not.toContain("record-start");
      expect(text).toContain("record-pause");
      expect(text).toContain("record-stop");
    });

    // When capture is unavailable, record-start stays disabled.
    await show({
      phase: "idle",
      meeting: null,
      capture: { ...capture, available: false, status: "unavailable" },
    });
    await waitFor(() =>
      expect(screen.getByTestId("enabled-menu")).toHaveTextContent("")
    );
    await act(async () => runApplicationMenuCommand("record-start"));
    expect(named(calls, "meetingRecorder.startManual")).toHaveLength(1);
  });

  it("opens the local recordings folder instead of navigating to Drive for Team Workspace local-only recordings", async () => {
    const openRecordingsFolder = vi.fn(async () => ({
      opened: true,
      repairedCount: 0,
    }));
    const h = setup("saving");
    installNativeBridgeMock({
      platform: "electron",
      audioCapture: {
        openRecordingsFolder,
        openSaved: vi.fn(async () => ({ status: "opened" as const })),
      } as never,
    });
    const localRecording = {
      ...recording,
      driveFile: {
        space: "local:ws-team",
        path: "recording/2026-09-08/meeting.m4a",
      },
    };
    const failed = vi.spyOn(toast, "error");
    navigate.mockClear();

    await h.show({
      phase: "idle",
      meeting: null,
      saved: {
        receiptId: 1,
        recording: localRecording,
        smartSummary: true,
        summary: "queued",
        archive: "done",
        task,
      },
    });
    await waitFor(() => expect(h.saved).toHaveBeenCalled());
    const doneCall = h.saved.mock.calls.at(-1)!;
    expect(toastText(doneCall[0])).toBe("Meeting files saved to this device.");
    expect(doneCall[1]!.actions?.map(({ label }) => toastText(label))).toEqual([
      "Check the summary",
      "Open folder",
    ]);

    await act(async () => {
      doneCall[1]!.actions![1]!.onPress!();
    });
    expect(openRecordingsFolder).toHaveBeenCalledTimes(1);
    expect(navigate).not.toHaveBeenCalled();

    await h.show({
      saved: {
        receiptId: 2,
        recording: localRecording,
        smartSummary: true,
        summary: "queued",
        archive: "error",
        task,
      },
    });
    await waitFor(() => expect(failed).toHaveBeenCalled());
    expect(toastText(failed.mock.calls.at(-1)![0])).toMatch(
      /could not be saved to this device/
    );
  });
});
