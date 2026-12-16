import { EventEmitter } from "node:events";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import type { Server, Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { duplexPair } from "node:stream";
import { afterEach, expect, it, vi } from "vitest";
import type {
  PointToAskDriveCommand,
  PointToAskDriveOptions,
  PointToAskDriveResult,
} from "../point-to-ask";
import {
  POINT_TO_ASK_BRIDGE_MAX_LINE_BYTES,
  PointToAskBridge,
  type PointToAskBridgePairing,
} from "../point-to-ask-bridge";
import { ManualMainClock } from "../test-clock";

const dirs: string[] = [];

function makeTempRuntimeRoot(): string {
  const dir = mkdtempSync(join(tmpdir(), "pta-bridge-"));
  dirs.push(dir);
  return dir;
}

afterEach(() => {
  for (const dir of dirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

/**
 * Deterministic in-memory Unix socket server backed by `duplexPair()` so the
 * bridge test exercises real socket framing, permissions, atomic pairing files,
 * and serial request queuing under the deterministic Vitest harness.
 */
function createMemoryUnixTransport() {
  const listeners = new Map<string, (socket: Socket) => void>();

  const createServer = (onConnection: (socket: Socket) => void): Server => {
    const emitter = new EventEmitter();
    let boundPath = "";
    const server = Object.assign(emitter, {
      listen(path: string) {
        boundPath = path;
        writeFileSync(path, "", { mode: 0o666 });
        listeners.set(path, onConnection);
        queueMicrotask(() => emitter.emit("listening"));
        return server;
      },
      close(cb?: () => void) {
        if (boundPath) listeners.delete(boundPath);
        queueMicrotask(() => cb?.());
        return server;
      },
    });
    return server as unknown as Server;
  };

  const send = (
    socketPath: string,
    payload: Record<string, unknown> | string
  ): Promise<Record<string, unknown> | null> =>
    new Promise((resolve, reject) => {
      const listener = listeners.get(socketPath);
      if (!listener) {
        reject(new Error(`ENOENT: no listener at ${socketPath}`));
        return;
      }
      const [clientSide, serverSide] = duplexPair({
        highWaterMark: POINT_TO_ASK_BRIDGE_MAX_LINE_BYTES * 2,
      });
      serverSide.on("close", () => {
        if (!clientSide.destroyed) clientSide.destroy();
      });
      listener(serverSide as unknown as Socket);

      let buffer = "";
      let settled = false;
      const finish = () => {
        if (settled) return;
        settled = true;
        const trimmed = buffer.trim();
        resolve(trimmed ? (JSON.parse(trimmed) as Record<string, unknown>) : null);
      };

      clientSide.setEncoding("utf8");
      clientSide.on("data", (chunk: string) => {
        buffer += chunk;
      });
      clientSide.on("end", finish);
      clientSide.on("close", finish);
      clientSide.on("error", reject);

      const line =
        typeof payload === "string" ? payload : `${JSON.stringify(payload)}\n`;
      clientSide.write(line);
    });

  return { createServer, send };
}

it("creates a 0600 Unix socket and atomic 0600 pairing file, validates token, and cleans up on disable/dispose", async () => {
  const runtimeRoot = makeTempRuntimeRoot();
  const transport = createMemoryUnixTransport();
  const clock = new ManualMainClock(1000);
  const drive = vi.fn(
    async (command: PointToAskDriveCommand): Promise<PointToAskDriveResult> => ({
      ok: true,
      state: {
        active: command.op !== "cancel",
        enabled: true,
        mode: "picking",
        messagesCount: 0,
      },
    })
  );
  const bridge = new PointToAskBridge({
    runtimeRoot,
    controller: { drive },
    clock,
    createServer: transport.createServer,
  });
  try {
    await bridge.sync(true);
    expect(bridge.active).toBe(true);
    expect(existsSync(bridge.pairingPath)).toBe(true);
    expect(existsSync(bridge.socketPath)).toBe(true);

    const pairingStat = statSync(bridge.pairingPath);
    expect(pairingStat.mode & 0o777).toBe(0o600);
    const socketStat = statSync(bridge.socketPath);
    expect(socketStat.mode & 0o777).toBe(0o600);

    const pairing = JSON.parse(
      readFileSync(bridge.pairingPath, "utf8")
    ) as PointToAskBridgePairing;
    expect(pairing.socketPath).toBe(bridge.socketPath);
    expect(pairing.pid).toBe(process.pid);
    expect(pairing.token).toMatch(/^[0-9a-f]{64}$/);

    // Invalid token is rejected.
    const unauthorized = await transport.send(pairing.socketPath, {
      token: "0".repeat(64),
      op: "state",
    });
    expect(unauthorized).toMatchObject({ ok: false, error: "unauthorized" });
    expect(drive).not.toHaveBeenCalled();

    // Valid token succeeds.
    const authorized = await transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "open",
    });
    expect(authorized).toMatchObject({
      ok: true,
      state: { active: true, enabled: true, mode: "picking" },
    });
    expect(drive).toHaveBeenCalledWith({ op: "open" }, expect.any(Object));

    // Oversized line is disconnected without calling controller.
    const oversized = await transport.send(
      pairing.socketPath,
      `${"x".repeat(POINT_TO_ASK_BRIDGE_MAX_LINE_BYTES + 128)}\n`
    );
    expect(oversized).toBeNull();

    // sync(false) removes pairing file synchronously and unlinks socket.
    const stopPromise = bridge.sync(false);
    expect(existsSync(bridge.pairingPath)).toBe(false);
    await stopPromise;
    expect(bridge.active).toBe(false);
    expect(existsSync(bridge.socketPath)).toBe(false);
  } finally {
    await bridge.dispose();
  }
});

it("serializes concurrent bridge requests in FIFO order and enforces request timeouts", async () => {
  const runtimeRoot = makeTempRuntimeRoot();
  const transport = createMemoryUnixTransport();
  const clock = new ManualMainClock(1000);
  const order: string[] = [];
  const hoverStarted = Promise.withResolvers<void>();
  const stateStarted = Promise.withResolvers<void>();
  const firstGate = Promise.withResolvers<void>();
  const hangGate = Promise.withResolvers<PointToAskDriveResult>();
  const drive = vi.fn(
    async (command: PointToAskDriveCommand): Promise<PointToAskDriveResult> => {
      order.push(`start:${command.op}`);
      if (command.op === "hover") {
        hoverStarted.resolve();
        await firstGate.promise;
      }
      if (command.op === "state") {
        stateStarted.resolve();
        return hangGate.promise;
      }
      order.push(`end:${command.op}`);
      return {
        ok: true,
        state: { active: true, enabled: true, mode: "picking", messagesCount: 0 },
      };
    }
  );
  const bridge = new PointToAskBridge({
    runtimeRoot,
    controller: { drive },
    clock,
    createServer: transport.createServer,
    requestTimeoutMs: 500,
  });
  try {
    await bridge.sync(true);
    const pairing = JSON.parse(
      readFileSync(bridge.pairingPath, "utf8")
    ) as PointToAskBridgePairing;

    const req1 = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "hover",
      x: 100,
      y: 200,
    });
    const req2 = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "select",
      x: 100,
      y: 200,
    });

    await hoverStarted.promise;
    expect(order).toEqual(["start:hover"]);

    firstGate.resolve();
    const [res1, res2] = await Promise.all([req1, req2]);
    expect(res1).toMatchObject({ ok: true });
    expect(res2).toMatchObject({ ok: true });
    expect(order).toEqual(["start:hover", "end:hover", "start:select", "end:select"]);

    // Timeout case resolves cleanly without wedging the queue.
    const timedOutReq = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "state",
    });
    await stateStarted.promise;
    await clock.advanceTo(1500);
    expect(await timedOutReq).toMatchObject({ ok: false, error: "timeout" });
  } finally {
    await bridge.dispose();
  }
});

it("cancels in-flight submit before dispatch on timeout, reports timeout_in_flight after dispatch, and drops queued requests on stop", async () => {
  const runtimeRoot = makeTempRuntimeRoot();
  const transport = createMemoryUnixTransport();
  const clock = new ManualMainClock(1000);
  const preparedGate = Promise.withResolvers<void>();
  const sendGate = Promise.withResolvers<void>();
  const startedOps: string[] = [];
  const preparedEntered = Promise.withResolvers<void>();
  const dispatchedEntered = Promise.withResolvers<void>();
  const sendMessageSpy = vi.fn();

  const drive = vi.fn(
    async (
      command: PointToAskDriveCommand,
      options?: PointToAskDriveOptions
    ): Promise<PointToAskDriveResult> => {
      startedOps.push(command.op);
      if (command.op === "submit" && command.text === "before-dispatch") {
        preparedEntered.resolve();
        await preparedGate.promise;
        if (options?.signal?.aborted) {
          return { ok: false, error: "cancelled", message: "cancelled" };
        }
        sendMessageSpy(command.text);
        return {
          ok: true,
          state: { active: true, enabled: true, mode: "panel", messagesCount: 1 },
        };
      }
      if (command.op === "submit" && command.text === "after-dispatch") {
        options?.onDispatched?.();
        sendMessageSpy(command.text);
        dispatchedEntered.resolve();
        await sendGate.promise;
        return {
          ok: true,
          state: { active: true, enabled: true, mode: "panel", messagesCount: 1 },
        };
      }
      if (command.op === "hover") {
        return {
          ok: true,
          state: { active: true, enabled: true, mode: "picking", messagesCount: 0 },
        };
      }
      return {
        ok: true,
        state: { active: true, enabled: true, mode: "picking", messagesCount: 0 },
      };
    }
  );

  const bridge = new PointToAskBridge({
    runtimeRoot,
    controller: { drive },
    clock,
    createServer: transport.createServer,
    requestTimeoutMs: 500,
  });
  try {
    await bridge.sync(true);
    const pairing = JSON.parse(
      readFileSync(bridge.pairingPath, "utf8")
    ) as PointToAskBridgePairing;

    // 1. expectedWindowId passes through to drive.
    const hovered = await transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "hover",
      x: 50,
      y: 60,
      expectedWindowId: 42,
    });
    expect(hovered).toMatchObject({ ok: true });
    expect(drive).toHaveBeenLastCalledWith(
      { op: "hover", x: 50, y: 60, expectedWindowId: 42 },
      expect.any(Object)
    );

    // 2. Timeout during delayed prepared aborts signal so sendMessage is NEVER called.
    const preDispatchReq = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "submit",
      text: "before-dispatch",
    });
    await preparedEntered.promise;
    await clock.advanceTo(1500);
    expect(await preDispatchReq).toMatchObject({ ok: false, error: "timeout" });
    preparedGate.resolve();
    await Promise.resolve();
    expect(sendMessageSpy).not.toHaveBeenCalledWith("before-dispatch");

    // 3. Timeout after onDispatched returns timeout_in_flight.
    const postDispatchReq = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "submit",
      text: "after-dispatch",
    });
    await dispatchedEntered.promise;
    await clock.advanceTo(2000);
    expect(await postDispatchReq).toMatchObject({
      ok: false,
      error: "timeout_in_flight",
    });
    sendGate.resolve();

    // 4. Stopping the bridge while a request is in flight drops queued requests without running them.
    const blockerStarted = Promise.withResolvers<void>();
    const blockerGate = Promise.withResolvers<PointToAskDriveResult>();
    drive.mockImplementationOnce(async () => {
      blockerStarted.resolve();
      return blockerGate.promise;
    });
    const inFlightReq = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "state",
    });
    const queuedReq = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "open",
    });
    await blockerStarted.promise;
    await bridge.sync(false);
    blockerGate.resolve({
      ok: true,
      state: { active: false, enabled: true, messagesCount: 0 },
    });
    await Promise.all([inFlightReq.catch(() => null), queuedReq.catch(() => null)]);
    expect(startedOps).not.toContain("open");
    expect(sendMessageSpy).toHaveBeenCalledWith("after-dispatch");
  } finally {
    await bridge.dispose();
  }
});

it("counts queue wait time toward request timeout budget and never executes expired queued requests", async () => {
  const runtimeRoot = makeTempRuntimeRoot();
  const transport = createMemoryUnixTransport();
  const clock = new ManualMainClock(1000);
  const firstStarted = Promise.withResolvers<void>();
  const firstGate = Promise.withResolvers<PointToAskDriveResult>();
  const executedOps: string[] = [];

  const drive = vi.fn(
    async (command: PointToAskDriveCommand): Promise<PointToAskDriveResult> => {
      executedOps.push(command.op);
      if (command.op === "hover") {
        firstStarted.resolve();
        return firstGate.promise;
      }
      return {
        ok: true,
        state: { active: true, enabled: true, mode: "picking", messagesCount: 0 },
      };
    }
  );

  const bridge = new PointToAskBridge({
    runtimeRoot,
    controller: { drive },
    clock,
    createServer: transport.createServer,
    requestTimeoutMs: 500,
  });
  try {
    await bridge.sync(true);
    const pairing = JSON.parse(
      readFileSync(bridge.pairingPath, "utf8")
    ) as PointToAskBridgePairing;

    // Request 1 occupies the serial queue; Request 2 is queued behind it at t=1000.
    const req1 = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "hover",
      x: 10,
      y: 20,
    });
    const req2 = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "open",
    });
    await firstStarted.promise;

    // Advance past the 500ms budget while req2 is still queued -> req2 times out without ever running.
    await clock.advanceTo(1500);
    expect(await req1).toMatchObject({ ok: false, error: "timeout" });
    expect(await req2).toMatchObject({ ok: false, error: "timeout" });

    // Release req1 after timeout; req2 must be skipped completely.
    firstGate.resolve({
      ok: true,
      state: { active: true, enabled: true, mode: "picking", messagesCount: 0 },
    });
    await Promise.resolve();
    await Promise.resolve();
    expect(executedOps).toEqual(["hover"]);
  } finally {
    await bridge.dispose();
  }
});

it("releases the serial queue immediately on timeout or timeout_in_flight even when the hung drive never resolves", async () => {
  const runtimeRoot = makeTempRuntimeRoot();
  const transport = createMemoryUnixTransport();
  const clock = new ManualMainClock(1000);
  const selectHungStarted = Promise.withResolvers<void>();
  const submitHungStarted = Promise.withResolvers<void>();
  const executed: string[] = [];
  const dispatchedTexts: string[] = [];

  const drive = vi.fn(
    async (
      command: PointToAskDriveCommand,
      options?: PointToAskDriveOptions
    ): Promise<PointToAskDriveResult> => {
      executed.push(command.op);
      if (command.op === "select") {
        selectHungStarted.resolve();
        // Intentionally never resolves.
        return new Promise<PointToAskDriveResult>(() => {});
      }
      if (command.op === "submit") {
        options?.onDispatched?.();
        dispatchedTexts.push(command.text);
        submitHungStarted.resolve();
        // Intentionally never resolves even after dispatch.
        return new Promise<PointToAskDriveResult>(() => {});
      }
      return {
        ok: true,
        state: {
          active: command.op !== "cancel",
          enabled: true,
          mode: "picking",
          messagesCount: 0,
        },
      };
    }
  );

  const bridge = new PointToAskBridge({
    runtimeRoot,
    controller: { drive },
    clock,
    createServer: transport.createServer,
    requestTimeoutMs: 500,
  });
  try {
    await bridge.sync(true);
    const pairing = JSON.parse(
      readFileSync(bridge.pairingPath, "utf8")
    ) as PointToAskBridgePairing;

    // 1. Hung select + stale queued open both expire at t=1500; select NEVER resolves.
    const hungSelect = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "select",
    });
    const staleOpen = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "open",
    });
    await selectHungStarted.promise;
    await clock.advanceTo(1500);
    expect(await hungSelect).toMatchObject({ ok: false, error: "timeout" });
    expect(await staleOpen).toMatchObject({ ok: false, error: "timeout" });

    // Fresh state & cancel succeed immediately even though hungSelect never resolved,
    // and staleOpen was never executed.
    expect(
      await transport.send(pairing.socketPath, {
        token: pairing.token,
        op: "state",
      })
    ).toMatchObject({ ok: true, state: { active: true } });
    expect(
      await transport.send(pairing.socketPath, {
        token: pairing.token,
        op: "cancel",
      })
    ).toMatchObject({ ok: true, state: { active: false } });
    expect(executed).toEqual(["select", "state", "cancel"]);

    // 2. Hung submit after onDispatched expires with timeout_in_flight at t=2000; submit NEVER resolves.
    const hungSubmit = transport.send(pairing.socketPath, {
      token: pairing.token,
      op: "submit",
      text: "Check status",
    });
    await submitHungStarted.promise;
    await clock.advanceTo(2000);
    expect(await hungSubmit).toMatchObject({
      ok: false,
      error: "timeout_in_flight",
    });

    // Fresh state succeeds immediately and submit was never re-dispatched.
    expect(
      await transport.send(pairing.socketPath, {
        token: pairing.token,
        op: "state",
      })
    ).toMatchObject({ ok: true, state: { active: true } });
    expect(dispatchedTexts).toEqual(["Check status"]);
  } finally {
    await bridge.dispose();
  }
});

it("times out a client connection that never sends a newline and cleans up its socket", async () => {
  const runtimeRoot = makeTempRuntimeRoot();
  const transport = createMemoryUnixTransport();
  const clock = new ManualMainClock(1000);
  const bridge = new PointToAskBridge({
    runtimeRoot,
    controller: {
      drive: vi.fn(async () => ({
        ok: true as const,
        state: { active: false, enabled: true, messagesCount: 0 },
      })),
    },
    clock,
    createServer: transport.createServer,
    requestTimeoutMs: 500,
  });
  try {
    await bridge.sync(true);
    const pairing = JSON.parse(
      readFileSync(bridge.pairingPath, "utf8")
    ) as PointToAskBridgePairing;
    const silentResponse = transport.send(pairing.socketPath, '{"op":"state"');
    await clock.advanceTo(1500);
    expect(await silentResponse).toMatchObject({ ok: false, error: "timeout" });
  } finally {
    await bridge.dispose();
  }
});
