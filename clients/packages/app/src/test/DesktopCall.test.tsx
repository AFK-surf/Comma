import type { VoiceCallValue, VoiceValue, WorkspacesValue } from "@comma/core/contract";
import { getNativeBridge } from "@comma/native-bridge";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { uiClock } from "@comma/ui/clock";
import {
  claimToastObstructionRight,
  releaseToastObstructionRight,
  Toaster,
  toast,
} from "@comma/ui/components/toast";
import {
  act,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import { afterEach, expect, it, vi } from "vitest";
import { CallAudio, type CallAudioStats } from "../components/voice/callAudio";
import {
  DesktopCallAudio,
  formatElapsed,
  SidebarCallItem,
} from "../components/voice/DesktopCall";

// The desktop's call to the Router: a phone item in the rail while the active workspace can take calls; while a call
// is up, the item brings forward a surface with the Router, what it does and for how long, its work, mute and hang up, which expands to a panel with the
// captions, the work's Tasks and the call's devices; nothing after it ends.

const harness = vi.hoisted(() => ({ navigate: vi.fn() }));

vi.mock("@tanstack/react-router", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@tanstack/react-router")>()),
  useNavigate: () => harness.navigate,
}));

const workspace = "wsp_call";

const idleCall: VoiceCallValue = {
  available: true,
  phase: "idle",
  generation: null,
  callId: null,
  textOnly: false,
  workspace: null,
  muted: false,
  connectedAt: null,
  agentName: null,
  routerCall: null,
  callState: null,
  callMode: "voice",
  callDeviceId: null,
  transcripts: [],
  delegations: [],
};

function open({
  platform = "electron" as "electron" | "web",
  call = { phase: "idle" } as Partial<VoiceCallValue>,
  callReady = true,
  workspaces = {
    status: "ready",
    activeWorkspaceId: workspace,
    workspaces: [{ id: workspace, groupId: "grp_call", name: "Own", kind: "standard" }],
  } as WorkspacesValue,
  rail = true,
  containment = null as HTMLElement | null,
} = {}) {
  let currentWorkspaces = workspaces;
  installNativeBridgeMock({ platform });
  harness.navigate.mockClear();
  let current: VoiceCallValue = { ...idleCall, ...call };
  const made: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic): unknown =>
      topic.topic === "voiceCall"
        ? current
        : topic.topic === "workspaces"
          ? currentWorkspaces
          : topic.topic === "workspace"
            ? {
                status: "ready",
                workspace:
                  currentWorkspaces.status === "ready"
                    ? currentWorkspaces.workspaces.find(
                        (w) => w.id === currentWorkspaces.activeWorkspaceId
                      )
                    : undefined,
              }
            : topic.topic === "tasks"
              ? { workspaces: [{ id: workspace, group_id: "grp_call" }] }
              : topic.topic === "voice"
                ? ({
                    workspace,
                    integration: {
                      // No phone line: the desktop's call does not need one.
                      lines: [],
                      numbers: [],
                      readiness: { ready: false, reason: "no_platform_lines" },
                      call_readiness: callReady
                        ? { ready: true, reason: null }
                        : { ready: false, reason: "disabled" },
                      sessions_url: "wss://salix.example/s",
                      readiness_url: "https://salix.example/r",
                      preferences: {
                        voice: null,
                        custom_voice: null,
                        router_calls: true,
                      },
                      voices: [],
                    },
                    keys: [],
                    integrationError: false,
                    keysError: false,
                  } satisfies VoiceValue)
                : undefined,
    calls: (name, params) => {
      made.push([name, params]);
      if (name === "voiceCall.start")
        current = { ...current, phase: "calling", workspace };
      if (name === "voiceCall.end")
        current = { ...current, phase: "idle", workspace: null, connectedAt: null };
      if (name === "voiceCall.setMuted")
        current = { ...current, muted: (params as { muted: boolean }).muted };
      core.changed("voiceCall");
      return null;
    },
  } as Parameters<typeof createScriptedCore>[0]);
  const user = userEvent.setup();
  render(
    core.wrap(
      <>
        {rail ? <SidebarCallItem /> : null}
        <DesktopCallAudio containment={containment} />
      </>
    )
  );
  return {
    user,
    called: (name: string) => made.filter(([n]) => n === name).map(([, p]) => p),
    workspaces: (next: WorkspacesValue) => {
      currentWorkspaces = next;
      core.changed("workspaces");
      core.changed("workspace");
    },
    answer: (next: Partial<VoiceCallValue>) => {
      current = { ...current, ...next };
      core.changed("voiceCall");
    },
  };
}

it("calls the Router, shows the card while it rings and talks, and leaves nothing after hanging up", async () => {
  const t = open();
  await t.user.click(await screen.findByRole("button", { name: "Call" }));
  expect(t.called("voiceCall.start")).toEqual([{ workspace }]);
  const ringing = await screen.findByTestId("voice-call-status");
  expect(ringing).toHaveTextContent("Calling…");
  // While it rings: no time yet, and the voice pulses as the line connects.
  expect(screen.queryByRole("timer")).toBeNull();
  expect(screen.getByTestId("voice-call-card")).toHaveAttribute(
    "data-state",
    "calling"
  );

  // Salix answered: the time talked shows.
  t.answer({ phase: "connected", connectedAt: uiClock.now() - 4_000 });
  await waitFor(() => expect(screen.getByRole("timer")).toHaveTextContent("00:04"));

  await t.user.click(screen.getByRole("button", { name: "Mute" }));
  expect(t.called("voiceCall.setMuted")).toEqual([{ muted: true }]);
  expect(await screen.findByRole("button", { name: "Unmute" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );

  await t.user.click(screen.getByRole("button", { name: "Hang up" }));
  expect(t.called("voiceCall.end")).toEqual([{ textOnly: false }]);
  await waitFor(() => expect(screen.queryByTestId("voice-call-card")).toBeNull());
  expect(screen.getByRole("button", { name: "Call" })).toBeInTheDocument();
});

it("offers no call in a team workspace, and a personal call keeps its own workspace on its surface when the app switches", async () => {
  const team = {
    id: "wsp_team",
    groupId: "grp_team",
    name: "Team",
    kind: "team" as const,
    orgName: "Acme",
  };
  const workspaces: WorkspacesValue = {
    status: "ready",
    activeWorkspaceId: team.id,
    workspaces: [
      { id: workspace, groupId: "grp_call", name: "Own", kind: "standard" },
      team,
    ],
  };
  // The app works in the team workspace: no rail item, and no voice settings are read for it.
  open({ workspaces });
  expect(screen.queryByRole("button", { name: "Call" })).toBeNull();
  document.body.replaceChildren();

  // The person's own workspace: the item is named for its action alone.
  const t = open({ workspaces: { ...workspaces, activeWorkspaceId: workspace } });
  await t.user.click(await screen.findByRole("button", { name: "Call" }));
  expect(t.called("voiceCall.start")).toEqual([{ workspace }]);
  expect(await screen.findByTestId("voice-call-workspace")).toHaveTextContent(
    "Personal"
  );
  // The app now works in the team workspace; the call is still the person's own, and the rail still shows it.
  await act(async () => t.workspaces({ ...workspaces, activeWorkspaceId: team.id }));
  expect(screen.getByTestId("voice-call-workspace")).toHaveTextContent("Personal");
  expect(screen.getByTestId("voice-call-status")).toHaveTextContent("Calling…");
  expect(screen.getByRole("button", { name: "Show call" })).toBeInTheDocument();
});

it("offers the call by default on the desktop, but not on the web or while voice is off on the server", async () => {
  open();
  expect(await screen.findByRole("button", { name: "Call" })).toBeInTheDocument();
  document.body.replaceChildren();
  open({ callReady: false });
  expect(screen.queryByRole("button", { name: "Call" })).toBeNull();
  document.body.replaceChildren();
  open({ platform: "web" });
  expect(screen.queryByRole("button", { name: "Call" })).toBeNull();
});

it("says who it talks to and what they do, and reconnecting while the call is resumed", async () => {
  const t = open({
    call: {
      phase: "connected",
      workspace,
      connectedAt: uiClock.now() - 65_000,
      agentName: "Bocchi",
      callState: "listening",
    },
  });
  const card = await screen.findByTestId("voice-call-card");
  expect(card).toHaveAccessibleName("Bocchi");
  expect(screen.getByTestId("voice-call-status")).toHaveTextContent("Listening");
  expect(card).toHaveAttribute("data-state", "listening");
  expect(screen.getByRole("timer")).toHaveTextContent("01:05");
  t.answer({ callState: "working" });
  await waitFor(() =>
    expect(screen.getByTestId("voice-call-status")).toHaveTextContent("Working…")
  );
  expect(card).toHaveAttribute("data-state", "working");
  t.answer({ phase: "reconnecting", callState: null });
  await waitFor(() =>
    expect(screen.getByTestId("voice-call-status")).toHaveTextContent("Reconnecting…")
  );
});

it("expands to captions and work, opens the work's Task without hanging up, and collapses", async () => {
  const t = open({
    call: {
      phase: "connected",
      workspace,
      connectedAt: uiClock.now(),
      agentName: "Bocchi",
      callState: "working",
      transcripts: [
        { id: 1, role: "caller", text: "Fix the login timeout.", final: true },
        { id: 2, role: "agent", text: "On it.", final: true },
      ],
      delegations: [
        {
          id: "del_1",
          status: "progress",
          summary: "Reading the auth logs",
          taskId: "tsk_1",
          taskTitle: "Fix the login timeout",
          clientRequestId: null,
        },
      ],
    },
  });
  // The bar shows the work in hand.
  expect(await screen.findByTestId("voice-call-now")).toHaveTextContent(
    "Fix the login timeout"
  );
  expect(screen.queryByTestId("voice-call-captions-list")).toBeNull();

  await t.user.click(screen.getByRole("button", { name: "Expand call" }));
  const captions = await screen.findByTestId("voice-call-captions-list");
  expect(within(captions).getByText("Fix the login timeout.")).toBeInTheDocument();
  expect(within(captions).getByText("You")).toBeInTheDocument();
  expect(within(captions).getByText("Bocchi")).toBeInTheDocument();
  expect(screen.getByTestId("voice-call-work")).toHaveTextContent(
    "Reading the auth logs"
  );

  await t.user.click(screen.getByRole("button", { name: "Hide captions" }));
  expect(screen.queryByTestId("voice-call-captions-list")).toBeNull();

  await t.user.click(
    screen.getByRole("button", { name: "Open task Fix the login timeout" })
  );
  expect(harness.navigate).toHaveBeenCalledWith(
    expect.objectContaining({
      params: { conversationId: "tsk_1", groupId: "grp_call", workspaceId: workspace },
    })
  );
  // The panel collapses to the bar; the call goes on.
  expect(
    await screen.findByRole("button", { name: "Expand call" })
  ).toBeInTheDocument();
  expect(t.called("voiceCall.end")).toEqual([]);
});

it("captions words as they come, whole and with Chinese punctuation", async () => {
  const caller = { id: 1, role: "caller" as const, text: "上海", final: true };
  const t = open({
    call: {
      phase: "connected",
      workspace,
      connectedAt: uiClock.now(),
      agentName: "Bocchi",
      callState: "speaking",
      transcripts: [caller],
    },
  });
  await t.user.click(await screen.findByRole("button", { name: "Expand call" }));
  const captions = await screen.findByTestId("voice-call-captions-list");
  const says = (text: string, final = true) =>
    act(() =>
      t.answer({ transcripts: [caller, { id: 2, role: "agent", text, final }] })
    );
  const spoken = () =>
    within(captions).getByText("Bocchi").nextElementSibling?.textContent;

  await says("看不到你的位置,");
  await says("看不到你的位置,现在就查上海的天气.");
  expect(spoken()).toBe("看不到你的位置，现在就查上海的天气。");
  // A fragment that is not final gives way to the words that replace it.
  await says("看不到你的位置,现在就查上海的天气.明天多", false);
  await says("看不到你的位置,现在就查上海的天气.明天多云转晴,最高 20.5 度.");
  expect(spoken()).toBe(
    "看不到你的位置，现在就查上海的天气。明天多云转晴，最高 20.5 度。"
  );
});

it("shows the time talked as minutes and seconds, with hours past an hour", () => {
  expect(formatElapsed(4)).toBe("00:04");
  expect(formatElapsed(75)).toBe("01:15");
  expect(formatElapsed(3_725)).toBe("1:02:05");
});

it("drags the card within the window, but not from its buttons", async () => {
  open({ call: { phase: "calling", workspace } });
  const card = await screen.findByTestId("voice-call-card");
  // A 300 × 120 card at the top right of a 1200 × 800 window.
  // A 300 × 120 card at the top right of a 1200 × 800 window, where it is moved to.
  vi.spyOn(card, "getBoundingClientRect").mockImplementation(() => {
    const [, x = "0", y = "0"] =
      /translate\((-?\d+)px, (-?\d+)px\)/.exec(card.style.transform) ?? [];
    return DOMRect.fromRect({
      x: 880 + Number(x),
      y: 20 + Number(y),
      width: 300,
      height: 120,
    });
  });
  vi.spyOn(document.documentElement, "clientWidth", "get").mockReturnValue(1200);
  vi.spyOn(document.documentElement, "clientHeight", "get").mockReturnValue(800);
  const drag = (target: Element, from: [number, number], to: [number, number]) => {
    fireEvent.pointerDown(target, {
      button: 0,
      pointerId: 1,
      clientX: from[0],
      clientY: from[1],
    });
    fireEvent.pointerMove(card, { pointerId: 1, clientX: to[0], clientY: to[1] });
    fireEvent.pointerUp(card, { pointerId: 1, clientX: to[0], clientY: to[1] });
  };

  drag(card, [900, 40], [800, 90]);
  expect(card.style.transform).toBe("translate(-100px, 50px)");

  // Past the window's edge it stops at the edge.
  drag(card, [900, 40], [2000, -500]);
  expect(card.style.transform).toBe("translate(20px, -20px)");

  // A press on a button is a press, not a drag.
  drag(screen.getByRole("button", { name: "Mute" }), [900, 40], [500, 400]);
  expect(card.style.transform).toBe("translate(20px, -20px)");
});

/** A 300 × 120 card at the top right of a 1200 × 800 window, where it is moved to. */
function placeCard(card: HTMLElement) {
  vi.spyOn(card, "getBoundingClientRect").mockImplementation(() => {
    const [, x = "0", y = "0"] =
      /translate\((-?\d+)px, (-?\d+)px\)/.exec(card.style.transform) ?? [];
    return DOMRect.fromRect({
      x: 880 + Number(x),
      y: 20 + Number(y),
      width: 300,
      height: 120,
    });
  });
  vi.spyOn(document.documentElement, "clientWidth", "get").mockReturnValue(1200);
  vi.spyOn(document.documentElement, "clientHeight", "get").mockReturnValue(800);
}

it("keeps the card in the route area when the browser beside it opens or the window narrows", async () => {
  const area = document.createElement("div");
  document.body.append(area);
  let right = 1200;
  vi.spyOn(area, "getBoundingClientRect").mockImplementation(() =>
    DOMRect.fromRect({ x: 0, y: 0, width: right, height: 800 })
  );
  open({ call: { phase: "calling", workspace }, containment: area });
  const card = await screen.findByTestId("voice-call-card");
  placeCard(card);
  fireEvent(window, new Event("resize"));
  expect(card.style.transform).toBe("translate(0px, 0px)");

  // The browser sidebar opens: the route area ends at 800, and the card moves out from under the browser's view.
  right = 800;
  fireEvent(window, new Event("resize"));
  expect(card.style.transform).toBe("translate(-380px, 0px)");
  area.remove();
});

it("keeps the card clear of a native view's claim on the window's right edge without a route area", async () => {
  open({ call: { phase: "calling", workspace } });
  const card = await screen.findByTestId("voice-call-card");
  placeCard(card);
  claimToastObstructionRight("browser", 400);
  await waitFor(() => expect(card.style.transform).toBe("translate(-380px, 0px)"));
  releaseToastObstructionRight("browser");
});

afterEach(() => vi.unstubAllGlobals());

/** A `CallAudio` on a stand-in for the window's audio: the worklet nodes' ports, as the audio thread would see them. */
async function fakeCallAudio({
  devices = {},
  present = () => true,
  loaded,
}: {
  devices?: { microphone?: string | null; speaker?: string | null };
  present?: (deviceId: string) => boolean;
  /** When the worklet module has loaded (by default at once, and the call has started on return). */
  loaded?: Promise<void>;
} = {}) {
  const nodes = new Map<string, { posted: unknown[]; port: MessagePort }>();
  const contexts: { currentTime: number }[] = [];
  class FakeAudioContext {
    currentTime = 0;
    destination = {};
    audioWorklet = { addModule: () => loaded ?? Promise.resolve() };
    constructor() {
      contexts.push(this);
    }
    createMediaStreamSource = () => ({ connect: () => {}, disconnect: () => {} });
    close = async () => {};
    async setSinkId(id: string) {
      if (id && !present(id))
        throw Object.assign(new Error("gone"), { name: "NotFoundError" });
      sinks.push(id);
    }
  }
  class FakeWorkletNode {
    readonly posted: unknown[] = [];
    readonly port = {
      onmessage: null as ((event: { data: unknown }) => void) | null,
      postMessage: (data: unknown) => this.posted.push(data),
      close: () => {},
    };
    constructor(_: unknown, name: string) {
      nodes.set(name, this as never);
    }
    connect() {}
    disconnect() {}
  }
  vi.stubGlobal("AudioContext", FakeAudioContext);
  vi.stubGlobal("AudioWorkletNode", FakeWorkletNode);
  const opened: (string | null)[] = [];
  const sinks: string[] = [];
  vi.stubGlobal("navigator", {
    mediaDevices: {
      getUserMedia: async ({ audio }: { audio: { deviceId?: { exact: string } } }) => {
        const id = audio.deviceId?.exact ?? null;
        if (id && !present(id))
          throw Object.assign(new Error("gone"), { name: "OverconstrainedError" });
        opened.push(id);
        return { getTracks: () => [] };
      },
    },
  });
  const frames: Uint8Array[] = [];
  const played: string[] = [];
  const gone: string[] = [];
  const stats: CallAudioStats[] = [];
  const audio = new CallAudio(
    {
      microphone: (pcm) => frames.push(pcm),
      played: (name) => played.push(name),
      deviceGone: (kind) => gone.push(kind),
      stats: (next) => stats.push(next),
    },
    { moduleUrl: "blob:call-audio" }
  );
  const started = audio.start(devices);
  if (!loaded) await started;
  const port = (name: string) =>
    nodes.get(name)!.port as unknown as {
      onmessage: (event: { data: unknown }) => void;
    };
  return {
    audio,
    started,
    context: () => contexts[0]!,
    stats,
    frames,
    gone,
    opened,
    played,
    sinks,
    playout: () => nodes.get("comma-call-playout")!.posted,
    fromCapture: (data: unknown) => port("comma-call-capture").onmessage({ data }),
    fromPlayout: (data: unknown) => port("comma-call-playout").onmessage({ data }),
  };
}

it("calls through the system's microphone and speaker when the chosen ones are unplugged", async () => {
  const t = await fakeCallAudio({
    devices: { microphone: "usb-mic", speaker: "bt-headset" },
    present: () => false,
  });
  expect(t.opened).toEqual([null]);
  expect(t.sinks).toEqual([""]);
  expect(t.gone.toSorted()).toEqual(["microphone", "speaker"]);
  t.audio.stop();
});

it("keeps the last microphone chosen when choices overlap", async () => {
  const t = await fakeCallAudio();
  const { promise: slow, resolve: release } = Promise.withResolvers<void>();
  const mediaDevices = navigator.mediaDevices as unknown as {
    getUserMedia: (c: { audio: { deviceId?: { exact: string } } }) => Promise<unknown>;
  };
  const real = mediaDevices.getUserMedia;
  const stopped: string[] = [];
  mediaDevices.getUserMedia = async (c) => {
    const id = c.audio.deviceId?.exact ?? "default";
    if (id === "first") await slow;
    await real(c);
    return { getTracks: () => [{ stop: () => stopped.push(id) }] };
  };
  const first = t.audio.setMicrophone("first");
  await t.audio.setMicrophone("second");
  release();
  await first;
  // The first stream came last: it is let go, the second stays.
  expect(stopped).toEqual(["first"]);
  t.audio.stop();
  expect(stopped).toEqual(["first", "second"]);
});

it("shows the call's surface without the rail's item, with mute and hang up", async () => {
  const t = open({
    rail: false,
    call: {
      phase: "connected",
      workspace,
      connectedAt: uiClock.now(),
      agentName: "Bocchi",
    },
  });
  expect(await screen.findByTestId("voice-call-card")).toHaveAccessibleName("Bocchi");
  await t.user.click(screen.getByRole("button", { name: "Hang up" }));
  expect(t.called("voiceCall.end")).toEqual([{ textOnly: false }]);
});

it("brings the call's surface forward, expanded, from the rail's item while a call is up", async () => {
  const t = open({
    call: {
      phase: "connected",
      workspace,
      connectedAt: uiClock.now(),
      agentName: "Bocchi",
    },
  });
  expect(
    await screen.findByRole("button", { name: "Expand call" })
  ).toBeInTheDocument();
  // During a call the rail's item no longer calls: it shows the call.
  expect(screen.queryByRole("button", { name: "Call" })).toBeNull();
  await t.user.click(screen.getByRole("button", { name: "Show call" }));
  expect(
    await screen.findByRole("button", { name: "Collapse call" })
  ).toBeInTheDocument();
  expect(screen.getByTestId("voice-call-card")).toHaveFocus();
  expect(t.called("voiceCall.start")).toEqual([]);
});

it("moves the call's audio between Main and the audio thread, and the levels to the surface", async () => {
  const t = await fakeCallAudio();
  const levels: { user: number; agent: number }[] = [];
  t.audio.onLevels((next) => levels.push(next));
  // A microphone frame goes to Main as little-endian PCM16 bytes.
  t.fromCapture({ type: "frame", pcm: new Int16Array([1, -2]), level: 0.4, time: 0 });
  expect(t.frames).toEqual([new Uint8Array([1, 0, 254, 255])]);
  // The Router's audio goes to the playout as samples; marks and clears follow in order.
  t.audio.play(new Uint8Array([1, 0, 254, 255]));
  t.audio.mark("m1");
  t.audio.clear();
  expect(t.playout()).toEqual([
    { type: "audio", pcm: new Int16Array([1, -2]) },
    { type: "mark", name: "m1" },
    { type: "clear" },
  ]);
  t.fromPlayout({ type: "played", name: "m1" });
  t.fromPlayout({ type: "level", level: 0.7 });
  expect(t.played).toEqual(["m1"]);
  expect(levels.at(-1)).toEqual({ user: 0.4, agent: 0.7 });

  // Muted, the caller's level reads 0.
  t.audio.setMuted(true);
  expect(levels.at(-1)).toEqual({ user: 0, agent: 0.7 });
  t.audio.stop();
});

it("holds the Router's audio and marks until the worklet loads, and lets a clear answer the held marks", async () => {
  const { promise: loaded, resolve: load } = Promise.withResolvers<void>();
  const t = await fakeCallAudio({ loaded });
  t.audio.play(new Uint8Array([1, 0]));
  t.audio.mark("pace:1");
  load();
  await t.started;
  expect(t.playout()).toEqual([
    { type: "audio", pcm: new Int16Array([1]) },
    { type: "mark", name: "pace:1" },
  ]);
  t.audio.stop();

  const { promise: later, resolve: loadLater } = Promise.withResolvers<void>();
  const u = await fakeCallAudio({ loaded: later });
  u.audio.play(new Uint8Array([1, 0]));
  u.audio.mark("pace:2");
  u.audio.clear();
  // A clear plays nothing of what waited, and counts its marks as played.
  expect(u.played).toEqual(["pace:2"]);
  loadLater();
  await u.started;
  expect(u.playout()).toEqual([]);
  u.audio.stop();
});

it("drops microphone frames the main thread gets more than a second late", async () => {
  const t = await fakeCallAudio();
  t.context().currentTime = 5;
  t.fromCapture({ type: "frame", pcm: new Int16Array([1]), level: 0, time: 3.5 });
  t.fromCapture({ type: "frame", pcm: new Int16Array([2]), level: 0, time: 4.5 });
  expect(t.frames).toEqual([new Uint8Array([2, 0])]);
  t.audio.stop();
});

it("measures the Router's frames' jitter as their spacing against their length (RFC 3550)", async () => {
  const t = await fakeCallAudio();
  const frame = new Uint8Array(960); // 20 ms
  const stats = () => {
    t.fromPlayout({ type: "stats", underruns: 0, bufferMs: 80, queuedMs: 0 });
    return t.stats.at(-1)!.jitterMs;
  };
  // Every 20 ms: no jitter.
  for (let i = 0; i < 50; i++) {
    t.audio.play(frame);
    vi.advanceTimersByTime(20);
  }
  expect(stats()).toBe(0);
  // Alternately 10 ms and 30 ms apart: each 10 ms off, so the jitter settles near 10.
  for (let i = 0; i < 100; i++) {
    t.audio.play(frame);
    vi.advanceTimersByTime(i % 2 === 0 ? 10 : 30);
  }
  expect(stats()).toBe(10);
  // A pause between sentences is not jitter.
  vi.advanceTimersByTime(2_000);
  t.audio.play(frame);
  expect(stats()).toBe(10);
  t.audio.stop();
});

it("shows a billing toast once for lastEnd, dismisses it in core, and does not re-toast on remount", async () => {
  installNativeBridgeMock({ platform: "electron" });
  toast.dismissAll();
  let current: VoiceCallValue = {
    ...idleCall,
    lastEnd: { id: 7, phase: "calling", reason: "billing_unavailable" },
  };
  const dismissed: number[] = [];
  const core = createScriptedCore({
    values: (topic): VoiceCallValue | undefined =>
      topic.topic === "voiceCall" ? current : undefined,
    calls: (name, params) => {
      if (name === "voiceCall.dismissEnd") {
        const id = (params as { id: number }).id;
        dismissed.push(id);
        if (current.lastEnd?.id === id) {
          current = { ...current, lastEnd: null };
          core.changed("voiceCall");
        }
      }
      return null;
    },
  });

  const first = render(
    core.wrap(
      <>
        <Toaster />
        <DesktopCallAudio />
      </>
    )
  );
  await waitFor(() => expect(dismissed).toEqual([7]));
  expect(await screen.findByText(/Unable to start voice call:/i)).toBeInTheDocument();

  toast.dismissAll();
  first.unmount();

  const second = render(
    core.wrap(
      <>
        <Toaster />
        <DesktopCallAudio />
      </>
    )
  );
  await waitFor(() => expect(dismissed).toEqual([7]));
  expect(screen.queryByText(/Unable to start voice call:/i)).toBeNull();
  toast.dismissAll();
  second.unmount();
});

it("isolates textOnly QCC calls from sidebar phone UI and DesktopCall card, and stops CallAudio on preemption", async () => {
  const startSpy = vi.spyOn(CallAudio.prototype, "start").mockResolvedValue(undefined);
  const stopSpy = vi.spyOn(CallAudio.prototype, "stop").mockImplementation(() => {});
  try {
    // 1. textOnly QCC call is active: sidebar stays in start state, no floating call card rendered.
    const t = open({
      call: {
        phase: "connected",
        generation: 1,
        workspace,
        textOnly: true,
        muted: true,
        connectedAt: uiClock.now(),
        agentName: "Bocchi",
      },
    });
    expect(screen.queryByTestId("voice-call-card")).toBeNull();
    const startBtn = await screen.findByRole("button", { name: "Call" });
    expect(startBtn).not.toHaveClass("comma-sidebar-call-active");

    // Clicking sidebar phone button during textOnly QCC call directly invokes voiceCall.start.
    await t.user.click(startBtn);
    expect(t.called("voiceCall.start")).toEqual([{ workspace }]);

    // 2. Active voice call with CallAudio started -> preempted by textOnly QCC call -> CallAudio stops immediately.
    t.answer({
      phase: "connected",
      generation: 2,
      workspace,
      textOnly: false,
      muted: false,
      connectedAt: uiClock.now(),
      agentName: "Bocchi",
    });
    expect(await screen.findByTestId("voice-call-card")).toBeInTheDocument();
    const onAudio = (
      getNativeBridge().voiceCall.onAudio as unknown as {
        mock: { calls: [[(ev: { kind: string }) => void]] };
      }
    ).mock.calls[0]?.[0];
    expect(onAudio).toBeTypeOf("function");
    act(() => onAudio!({ kind: "start" }));
    expect(startSpy).toHaveBeenCalledTimes(1);
    stopSpy.mockClear();

    t.answer({
      phase: "calling",
      generation: 3,
      workspace,
      textOnly: true,
      muted: true,
      connectedAt: null,
    });
    await waitFor(() => expect(screen.queryByTestId("voice-call-card")).toBeNull());
    expect(stopSpy).toHaveBeenCalledTimes(1);
    expect(await screen.findByRole("button", { name: "Call" })).toBeInTheDocument();
  } finally {
    startSpy.mockRestore();
    stopSpy.mockRestore();
  }
});

it("opens the rail call button hover tooltip immediately", async () => {
  open();
  const user = userEvent.setup();
  const button = await screen.findByRole("button", { name: "Call" });
  setInteractionModality("pointer");

  await user.hover(button);
  const tooltip = screen.getByRole("tooltip");
  expect(tooltip).toHaveAttribute("data-instant", "true");
  expect(tooltip).toHaveTextContent("Call");
});
