import { describe, expect, it } from "vitest";

import {
  SensorProcess,
  SensorSession,
  type OpenSensorListener,
  type SensorEvents,
  type SensorLink,
} from "../sensor-bridge";
import { focus, testClock } from "./fakes";

const TOKEN = "t".repeat(43);

const ignoreLine = (_line: string) => undefined;
const ignore = () => undefined;

function link() {
  const written: string[] = [];
  let lineListener: (line: string) => void = ignoreLine;
  let closeListener: () => void = ignore;
  let closed = false;
  const value: SensorLink = {
    write: (line) => written.push(line),
    onLine: (listener) => {
      lineListener = listener;
    },
    onClose: (listener) => {
      closeListener = listener;
    },
    close: () => {
      closed = true;
    },
  };
  return {
    value,
    written,
    receive: (message: unknown) => lineListener(JSON.stringify(message)),
    peerClosed: () => closeListener(),
    isClosed: () => closed,
  };
}

function events() {
  const seen: string[] = [];
  const value: SensorEvents = {
    hello: () => seen.push("hello"),
    focus: (message) => seen.push(`focus:${message.element?.value ?? ""}`),
    clipboard: (message) => seen.push(`clipboard:${message.changeCount}`),
    environment: () => seen.push("environment"),
    closed: () => seen.push("closed"),
  };
  return { value, seen };
}

const hello = {
  type: "hello",
  token: TOKEN,
  protocol: 2,
  pid: 77,
  accessibilityGranted: true,
};

describe("SensorSession", () => {
  it("drops a connection whose first line is not the right hello", () => {
    const l = link();
    const e = events();
    const session = new SensorSession({
      link: l.value,
      token: TOKEN,
      events: e.value,
      clock: testClock(),
    });
    l.receive({ ...hello, token: "x".repeat(43) });
    expect(l.isClosed()).toBe(true);
    expect(session.admitted).toBe(false);
    expect(e.seen).toEqual([]);
  });

  it("passes events after the hello and matches answers to requests", async () => {
    const l = link();
    const e = events();
    const session = new SensorSession({
      link: l.value,
      token: TOKEN,
      events: e.value,
      clock: testClock(),
    });
    l.receive(hello);
    l.receive({ type: "clipboard", changeCount: 3, filePaths: [] });
    const pending = session.request((requestId) => ({ type: "sample", requestId }));
    expect(JSON.parse(l.written[0]!)).toEqual({ type: "sample", requestId: "r1" });
    l.receive(focus("hi", { requestId: "r1" }));
    expect(await pending).toMatchObject({ type: "focus", requestId: "r1" });
    expect(e.seen).toEqual(["hello", "clipboard:3", "focus:hi"]);
  });

  it("takes a 2,000-unit value of emoji as it is", () => {
    const l = link();
    const e = events();
    const session = new SensorSession({
      link: l.value,
      token: TOKEN,
      events: e.value,
      clock: testClock(),
    });
    l.receive(hello);
    l.receive(focus("😀".repeat(1_000)));
    expect(e.seen).toEqual(["hello", `focus:${"😀".repeat(1_000)}`]);
    expect(session.closed).toBe(false);
  });

  it("turns a focus it cannot read into a veto with no content", () => {
    const l = link();
    const e = events();
    const session = new SensorSession({
      link: l.value,
      token: TOKEN,
      events: e.value,
      clock: testClock(),
    });
    l.receive(hello);
    l.receive({ ...focus("secret"), veto: "secure_field" });
    // The schema refuses a vetoed focus with a value; what reaches Main is a content-free privacy veto.
    expect(e.seen).toEqual(["hello", "focus:"]);
    expect(session.admitted).toBe(true);
  });

  it("answers null to requests when the sensor goes away or does not answer in time", async () => {
    const clock = testClock();
    const l = link();
    const e = events();
    const session = new SensorSession({
      link: l.value,
      token: TOKEN,
      events: e.value,
      clock,
    });
    l.receive(hello);
    const late = session.request((requestId) => ({ type: "sample", requestId }));
    await clock.advanceTo(clock.now() + 1_000);
    expect(await late).toBeNull();
    const lost = session.request((requestId) => ({ type: "sample", requestId }));
    l.peerClosed();
    expect(await lost).toBeNull();
    expect(e.seen).toEqual(["hello", "closed"]);
  });
});

function deferredListener() {
  const closed: string[] = [];
  let open: (() => void) | undefined;
  const openListener: OpenSensorListener = () =>
    new Promise((resolve) => {
      open = () =>
        resolve({
          socketPath: "/tmp/cp-test/s",
          close: async () => {
            closed.push("closed");
          },
        });
    });
  return { openListener, closed, finishOpening: () => open?.() };
}

describe("SensorProcess", () => {
  it("takes down a socket that finished opening after stop, and never launches", async () => {
    const clock = testClock();
    const listener = deferredListener();
    const launched: string[] = [];
    const process = new SensorProcess({
      clock,
      prepareHelperApp: async () => "/Applications/Helper.app",
      launch: async ({ socketPath }) => {
        launched.push(socketPath);
      },
      socketParent: "/tmp",
      events: events().value,
      onFailure: () => undefined,
      openListener: listener.openListener,
    });
    const starting = process.start();
    await clock.advanceTo(clock.now());
    await process.stop();
    listener.finishOpening();
    await starting;
    expect(listener.closed).toEqual(["closed"]);
    expect(launched).toEqual([]);
  });

  it("turns away a sensor that says hello after its start already timed out", async () => {
    const clock = testClock();
    const failures: string[] = [];
    const e = events();
    let connect: ((link: SensorLink) => void) | undefined;
    const process = new SensorProcess({
      clock,
      prepareHelperApp: async () => "/Applications/Helper.app",
      launch: async () => undefined,
      socketParent: "/tmp",
      events: e.value,
      onFailure: (reason) => failures.push(reason),
      openListener: async (_parent, onConnection) => {
        connect = onConnection;
        return { socketPath: "/tmp/cp-test/s", close: async () => undefined };
      },
    });
    await process.start();
    await clock.advanceTo(clock.now() + 10_000);
    expect(failures).toEqual(["hello_timeout"]);
    const late = link();
    connect!(late.value);
    late.receive(hello);
    expect(late.isClosed()).toBe(true);
    expect(e.seen).toEqual([]);
    expect(process.session).toBeUndefined();
  });
});
