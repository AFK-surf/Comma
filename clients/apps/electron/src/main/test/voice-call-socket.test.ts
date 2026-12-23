import type { VoiceCallSocketEvent } from "@comma/core/utility-protocol";
import type { VoiceCallAudio } from "@comma/native-bridge";
import { expect, it } from "vitest";
import { VoiceCallSocket, type VoiceSocketLike } from "../modules/voice-call";
import { ManualMainClock } from "../test-clock";

// Main's end of the desktop voice call: the key goes to the socket only, audio and the marks around it reach the
// window in the order Salix sent them, every text message reaches the core, and the window's microphone and played
// marks reach Salix.

class FakeSocket implements VoiceSocketLike {
  readonly probes: string[] = [];
  ping(data: string): void {
    this.probes.push(data);
  }
  readonly sent: (string | number)[] = [];
  closed: number | "terminated" | null = null;
  readonly #listeners = new Map<string, (...args: never[]) => void>();
  on(event: string, listener: (...args: never[]) => void): void {
    this.#listeners.set(event, listener);
  }
  send(data: string | Uint8Array): void {
    this.sent.push(typeof data === "string" ? data : data.byteLength);
  }
  close(code: number): void {
    this.closed = code;
  }
  terminate(): void {
    this.closed = "terminated";
  }
  emit(event: string, ...args: unknown[]): void {
    (this.#listeners.get(event) as ((...a: unknown[]) => void) | undefined)?.(...args);
  }
}

function setup(clock?: ManualMainClock) {
  const told: VoiceCallSocketEvent[] = [];
  const heard: VoiceCallAudio[] = [];
  const opened: { url: string; key: string; socket: FakeSocket }[] = [];
  const voice = new VoiceCallSocket({
    tell: (event) => told.push(event),
    audio: (event) => heard.push(event),
    ...(clock ? { clock } : {}),
    connect: (url, key) => {
      const socket = new FakeSocket();
      opened.push({ url: url.href, key, socket });
      return socket;
    },
  });
  return { voice, told, heard, opened };
}

const url = "wss://salix.example/v1/agent-groups/grp_1/voice/sessions";

it("passes audio, marks and text in order, and the window's microphone and played marks back", () => {
  const t = setup();
  t.voice.command({ op: "open", url, key: "salix_vk_secret" });
  const { socket, key } = t.opened[0]!;
  expect(key).toBe("salix_vk_secret");
  // Nothing goes out before the socket opens.
  t.voice.microphone(new Uint8Array(960));
  expect(socket.sent).toEqual([]);

  socket.emit("open");
  expect(t.told).toEqual([{ kind: "open" }]);
  expect(t.heard).toEqual([{ kind: "start" }]);

  t.voice.command({ op: "send", text: '{"type":"session.start"}' });
  t.voice.microphone(new Uint8Array(960));
  t.voice.microphone(new Uint8Array(3)); // not PCM16: dropped
  t.voice.played("m1");
  expect(socket.sent).toEqual([
    '{"type":"session.start"}',
    960,
    JSON.stringify({ type: "output.played", name: "m1" }),
  ]);

  socket.emit("message", Buffer.alloc(480), true);
  socket.emit(
    "message",
    Buffer.from(JSON.stringify({ type: "output.mark", name: "m1" })),
    false
  );
  socket.emit("message", Buffer.from(JSON.stringify({ type: "output.clear" })), false);
  socket.emit(
    "message",
    Buffer.from('{"type":"transcript","role":"agent","text":"Hi","final":true}'),
    false
  );
  expect(t.heard.map((event) => event.kind)).toEqual([
    "start",
    "audio",
    "mark",
    "clear",
  ]);
  expect(t.heard[2]).toEqual({ kind: "mark", name: "m1" });
  expect(t.told.filter((event) => event.kind === "message")).toHaveLength(3);
  // The key is never in what the core or the window hears.
  expect(JSON.stringify([t.told, t.heard])).not.toContain("salix_vk_secret");

  // Salix ends the call: the core hears the close code and decides; the window's audio stops when the core closes.
  socket.emit("close", 1000, Buffer.from("completed"));
  expect(t.told.at(-1)).toEqual({ kind: "closed", code: 1000, reason: "completed" });
  expect(t.heard.at(-1)).toEqual({ kind: "clear" });
  t.voice.command({ op: "close" });
  expect(t.heard.at(-1)).toEqual({ kind: "stop" });
});

it("keeps audio running across a reconnect but sends session.resume first", () => {
  const t = setup();
  t.voice.command({ op: "open", url, key: "salix_vk_secret" });
  t.opened[0]!.socket.emit("open");
  t.voice.command({ op: "send", text: '{"type":"session.start"}' });
  t.opened[0]!.socket.emit("close", 1006, Buffer.from(""));
  t.voice.command({ op: "open", url, key: "salix_vk_secret" });
  const again = t.opened[1]!.socket;
  again.emit("open");
  t.voice.microphone(new Uint8Array(960));
  t.voice.played("old");
  t.voice.command({ op: "send", text: '{"type":"session.resume"}' });
  t.voice.microphone(new Uint8Array(960));
  t.voice.played("new");
  expect(again.sent).toEqual([
    '{"type":"session.resume"}',
    960,
    JSON.stringify({ type: "output.played", name: "new" }),
  ]);
  // One start for the whole call: the caller hears no restart.
  expect(t.heard).toEqual([{ kind: "start" }]);
  expect(t.told.map((event) => event.kind)).toEqual(["open", "closed", "open"]);
});

it("hangs up when the core closes it, without telling the core again", () => {
  const t = setup();
  t.voice.command({ op: "open", url, key: "salix_vk_secret" });
  const { socket } = t.opened[0]!;
  socket.emit("open");
  t.voice.command({ op: "close" });
  expect(socket.closed).toBe(1000);
  expect(t.heard.at(-1)).toEqual({ kind: "stop" });
  // A late close of the old socket is not this call's.
  socket.emit("close", 1000, Buffer.from(""));
  expect(t.told).toEqual([{ kind: "open" }]);
});

it("gives up a socket that has not opened yet", () => {
  const t = setup();
  t.voice.command({ op: "open", url, key: "salix_vk_secret" });
  t.voice.command({ op: "close" });
  expect(t.opened[0]!.socket.closed).toBe("terminated");
});

it("refuses a URL that is not a socket's", () => {
  const t = setup();
  t.voice.command({
    op: "open",
    url: "https://salix.example/voice",
    key: "salix_vk_secret",
  });
  expect(t.opened).toEqual([]);
  expect(t.told).toEqual([{ kind: "closed", code: 0, reason: "bad_url" }]);
});

it("keeps a text-only call alive with silence and plays its marks itself, with no window audio", async () => {
  const clock = new ManualMainClock();
  const t = setup(clock);
  t.voice.command({ op: "open", url, key: "salix_vk_secret", textOnly: true });
  const { socket } = t.opened[0]!;
  socket.emit("open");
  // Silence only after the session's first message: Salix reads audio before it as out of order.
  socket.emit("message", Buffer.from('{"type":"output.mark","name":"old"}'), false);
  await clock.advanceTo(clock.now() + 30_000);
  expect(socket.sent).toEqual([]);
  t.voice.command({ op: "send", text: '{"type":"session.start"}' });
  await clock.advanceTo(clock.now() + 30_000);
  expect(socket.sent).toEqual(['{"type":"session.start"}', 960, 960]);
  // The Router's audio has no speaker: its marks are played at once, and the microphone is never used.
  socket.emit("message", Buffer.alloc(480), true);
  socket.emit(
    "message",
    Buffer.from(JSON.stringify({ type: "output.mark", name: "m1" })),
    false
  );
  t.voice.microphone(new Uint8Array(960));
  expect(socket.sent.at(-1)).toBe(
    JSON.stringify({ type: "output.played", name: "m1" })
  );
  expect(t.heard).toEqual([]);
  // Closed, no silence follows.
  t.voice.command({ op: "close" });
  const sent = socket.sent.length;
  await clock.advanceTo(clock.now() + 60_000);
  expect(socket.sent).toHaveLength(sent);
});

it("measures matching pongs only on the current voice socket", async () => {
  const clock = new ManualMainClock();
  const t = setup(clock);
  t.voice.command({ op: "open", url, key: "test" });
  const { socket } = t.opened[0]!;
  socket.emit("open");
  await clock.advanceTo(clock.now() + 42);
  socket.emit("pong", Buffer.from("unrelated"));
  socket.emit("ping");
  expect(socket.probes).toHaveLength(1);
  expect(t.told).toHaveLength(1);
  socket.emit("pong", Buffer.from(socket.probes[0]!));
  expect(t.told.at(-1)).toEqual({ kind: "rtt", ms: 42 });
  await clock.advanceTo(clock.now() + 15_000);
  socket.emit("ping");
  expect(socket.probes).toHaveLength(2);
  t.voice.command({ op: "close" });
  socket.emit("pong", Buffer.from(socket.probes[1]!));
  expect(t.told).toHaveLength(2);
});
