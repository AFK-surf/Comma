import {
  createServer,
  type IncomingMessage,
  type Server,
  type ServerResponse,
} from "node:http";
import { mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { duplexPair } from "node:stream";
import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  LOCAL_STATION_CHECK_TIMEOUT_MS,
  LOCAL_STATION_TIMEOUT_MS,
  LocalStationAdmin,
  type LocalStationAdminOptions,
} from "../modules/local-station";

const TOKEN = "secret-admin-token";
const ADDRESS = "/station/run/local-admin.sock";

const runtime = (source: "none" | "local" | "endpoint" | "workspace") => ({
  source,
  workspaceAvailable: true,
  workspaceAccounts: [{ name: "Team Codex" }],
  local: {
    installed: true,
    loggedIn: true,
    email: "me@example.com",
    usable: true,
    signIn: null,
  },
});
const view = {
  workspaces: [
    {
      workspaceId: "wsp/1",
      name: "Acme",
      runtimes: {
        codex: { ...runtime("local"), chosen: true },
        claude: runtime("none"),
      },
    },
  ],
};

type Handler = (
  request: IncomingMessage & { body: string },
  response: ServerResponse
) => void;

let dir: string;
const seen: {
  socket: string;
  method?: string | undefined;
  url?: string | undefined;
  auth?: string | undefined;
  openRuntimes?: string | string[] | undefined;
  body: string;
}[] = [];

/**
 * The station's admin interface: an HTTP server in this process, reached over an in-memory stream in place of the
 * socket named in `<data>/run/local-admin.address`, with the token in `<data>/local-admin.token`.
 */
async function station(
  handler: Handler,
  onConnect?: (client: ReturnType<typeof duplexPair>[0]) => void,
  options: Partial<LocalStationAdminOptions> = {}
) {
  await writeFile(join(dir, "local-admin.token"), `${TOKEN}\n`, { mode: 0o600 });
  await mkdir(join(dir, "run"), { recursive: true });
  await writeFile(join(dir, "run", "local-admin.address"), `${ADDRESS}\n`);
  const server: Server = createServer((request, response) => {
    let body = "";
    request.on("data", (chunk: Buffer) => (body += chunk.toString("utf8")));
    request.on("end", () => {
      seen.push({
        socket: current,
        method: request.method,
        url: request.url,
        auth: request.headers.authorization,
        openRuntimes: request.headers["x-comma-open-runtimes"],
        body,
      });
      handler(Object.assign(request, { body }), response);
    });
  });
  let current = "";
  return new LocalStationAdmin({
    data: dir,
    connect: (socketPath) => {
      current = socketPath;
      const [client, side] = duplexPair();
      server.emit("connection", side);
      onConnect?.(client);
      return client;
    },
    ...options,
  });
}

const answer =
  (status: number, body: unknown) => (_: unknown, response: ServerResponse) => {
    response.writeHead(status, { "content-type": "application/json" });
    response.end(JSON.stringify(body));
  };

/** Main's clock run by hand: `wall` is its `now()`, `advance` runs the timers due, `set` lists every timer's length. */
function manualClock() {
  let elapsed = 0;
  const timers: { due: number; run: () => void; live: boolean }[] = [];
  const clock = {
    wall: 1_000_000,
    set: [] as number[],
    now: () => clock.wall,
    setTimer: (ms: number, run: () => void) => {
      clock.set.push(ms);
      const timer = { due: elapsed + ms, run, live: true };
      timers.push(timer);
      return () => void (timer.live = false);
    },
    advance: (ms: number) => {
      elapsed += ms;
      for (const timer of timers)
        if (timer.live && timer.due <= elapsed) {
          timer.live = false;
          timer.run();
        }
    },
  };
  return clock;
}

beforeEach(async () => {
  // The station's answers come over in-memory streams; only the deadline is a timer.
  vi.useFakeTimers();
  dir = await mkdtemp(join(tmpdir(), "local-station-"));
  seen.length = 0;
});

describe("LocalStationAdmin", () => {
  it("asks the station with its token and returns the view, without this Mac's login unless its source is local", async () => {
    const admin = await station(answer(200, view));

    const read = await admin.accounts();
    expect(seen[0]).toMatchObject({
      socket: ADDRESS,
      method: "GET",
      url: "/local/accounts",
      auth: `Bearer ${TOKEN}`,
    });
    expect(read.workspaces[0]?.runtimes.codex.local?.email).toBe("me@example.com");
    // The station must not show the machine's login for `none`; Main drops it if it does.
    expect(read.workspaces[0]?.runtimes.claude.local).toBeNull();
    // A recorded choice passes through; a station that sends no `chosen` has none recorded.
    expect(read.workspaces[0]?.runtimes.codex.chosen).toBe(true);
    expect(read.workspaces[0]?.runtimes.claude.chosen).toBe(false);

    await admin.setAccountSource({
      workspaceId: "wsp/1",
      runtime: "claude",
      source: "workspace",
    });
    await admin.signIn({ workspaceId: "wsp/1", runtime: "codex" });
    await admin.stopSignIn({ workspaceId: "wsp/1", runtime: "codex" });
    expect(seen.slice(1).map(({ method, url, body }) => [method, url, body])).toEqual([
      ["PUT", "/local/accounts/wsp%2F1/claude", '{"source":"workspace"}'],
      ["POST", "/local/accounts/wsp%2F1/codex/sign-in", ""],
      ["DELETE", "/local/accounts/wsp%2F1/codex/sign-in", ""],
    ]);
  });

  it("maps 409 to a conflict, and a refused token or a bad answer to a retryable error without the token", async () => {
    const admin = await station((request, response) => {
      if (request.method === "PUT")
        return answer(409, { error: "workspace_accounts_unavailable" })(
          request,
          response
        );
      if (request.url === "/local/accounts")
        return answer(401, { error: "unauthorized" })(request, response);
      return answer(200, { workspaces: "not a list" })(request, response);
    });

    await expect(
      admin.setAccountSource({
        workspaceId: "wsp_1",
        runtime: "codex",
        source: "workspace",
      })
    ).rejects.toMatchObject({ code: "LOCAL_STATION_CONFLICT" });
    const refused = await admin.accounts().catch((error: unknown) => error);
    expect(refused).toMatchObject({ code: "LOCAL_STATION_UNAVAILABLE" });
    expect(String((refused as Error).message)).not.toContain(TOKEN);
    await expect(
      admin.signIn({ workspaceId: "wsp_1", runtime: "codex" })
    ).rejects.toMatchObject({ code: "LOCAL_STATION_UNAVAILABLE" });
  });

  it("gives a model server's address and key to the station and waits past the usual deadline for its check of it", async () => {
    let held: ServerResponse | undefined;
    const admin = await station((_request, response) => {
      held = response;
    });
    const endpoint = {
      address: "http://ollama.test",
      keyed: true,
      state: "ok",
      detail: "2 models",
      models: ["qwen3:8b", "gemma3"],
    };
    let settled = false;
    const chosen = admin
      .setAccountSource({
        workspaceId: "wsp/1",
        runtime: "claude",
        source: "endpoint",
        endpoint: "http://ollama.test",
        key: "sk-local",
      })
      .finally(() => (settled = true));
    await vi.advanceTimersByTimeAsync(LOCAL_STATION_TIMEOUT_MS);
    expect([held !== undefined, settled]).toEqual([true, false]);
    const [workspace] = view.workspaces;
    answer(200, {
      workspaces: [
        {
          ...workspace,
          runtimes: {
            ...workspace!.runtimes,
            claude: { ...runtime("endpoint"), chosen: true, local: null, endpoint },
          },
        },
      ],
    })(undefined, held!);
    const read = await chosen;
    expect(seen.map(({ method, url, body }) => [method, url, body])).toEqual([
      [
        "PUT",
        "/local/accounts/wsp%2F1/claude",
        '{"source":"endpoint","endpoint":"http://ollama.test","key":"sk-local"}',
      ],
    ]);
    expect(read.workspaces[0]?.runtimes.claude.endpoint).toEqual(endpoint);
    // A station from before sends none.
    expect(read.workspaces[0]?.runtimes.codex.endpoint).toBeNull();
    expect(LOCAL_STATION_CHECK_TIMEOUT_MS).toBeGreaterThan(15_000);
  });

  it("reads a local run scope's whole state with every runtime the station names, whether each could run here and on whose account", async () => {
    const preferences = [
      {
        runtime: "claude",
        enabled: true,
        available: true,
        account_source: "workspace",
        updated_at_ms: 5,
      },
      {
        runtime: "dsh",
        enabled: true,
        available: false,
        account_source: null,
        updated_at_ms: 6,
      },
      // A station from before says neither.
      { runtime: "codex", enabled: false, updated_at_ms: 0 },
      // A runtime this app has no name of its own for is read as the station names it.
      {
        runtime: "agy",
        enabled: true,
        available: true,
        account_source: "local_cli",
        updated_at_ms: 7,
      },
    ];
    const admin = await station(
      answer(200, {
        preferences,
        state: {
          preferences,
          choice: { runtime: "agy", target_dir: "/a" },
          revision: 3,
        },
      })
    );
    const read = await admin.proactiveLocalCli().state({
      user_id: "user-ada",
      workspace_id: "ws-1",
      device_id: "dev-1",
    });
    expect(seen[0]?.url).toBe(
      "/local/proactive-cli/preferences?user_id=user-ada&workspace_id=ws-1&device_id=dev-1"
    );
    expect(seen[0]?.openRuntimes).toBe("1");
    expect(
      read.preferences.map((p) => [p.runtime, p.enabled, p.available, p.account_source])
    ).toEqual([
      ["claude", true, true, "workspace"],
      ["dsh", true, false, null],
      ["codex", false, true, null],
      ["agy", true, true, "local_cli"],
    ]);
    expect(read.choice).toMatchObject({ runtime: "agy", target_dir: "/a" });
  });

  it("takes a runtime name that is not a bounded identifier for no answer", async () => {
    const preferences = [{ runtime: "Agy CLI", enabled: true, updated_at_ms: 1 }];
    const admin = await station(
      answer(200, { preferences, state: { preferences, choice: null, revision: 0 } })
    );
    await expect(
      admin
        .proactiveLocalCli()
        .state({ user_id: "user-ada", workspace_id: "ws-1", device_id: "dev-1" })
    ).rejects.toMatchObject({ code: "station_unavailable" });
  });

  it("passes a station's refusal on with its code and the scope's state", async () => {
    const state = { preferences: [], choice: null, revision: 4 };
    const admin = await station(answer(409, { error: "stale_write", state }));
    const refused = await admin
      .proactiveLocalCli()
      .setChoice({
        user_id: "user-ada",
        workspace_id: "ws-1",
        device_id: "dev-1",
        runtime: "claude",
        target_dir: "/a",
        revision: 3,
      })
      .catch((error: unknown) => error);
    expect(JSON.parse(seen[0]!.body)).toMatchObject({ revision: 3 });
    expect(refused).toMatchObject({ code: "stale_write", state });
  });

  it("sends nothing once three seconds passed, reading the token and address included, nor once what it was for is gone", async () => {
    // The token and address take the whole time to read: the request is given up, and nothing goes out after.
    let read!: () => void;
    const slow = new Promise<string>((resolve) => (read = () => resolve("x")));
    const timed = new LocalStationAdmin({ data: dir, readText: () => slow });
    const given = timed
      .proactiveLocalCli()
      .clearChoice({ user_id: "user-ada", workspace_id: "ws-1", device_id: "dev-1" })
      .catch((error: unknown) => error);
    await vi.advanceTimersByTimeAsync(LOCAL_STATION_TIMEOUT_MS);
    expect(await given).toMatchObject({ code: "station_unavailable" });
    read();
    await vi.advanceTimersByTimeAsync(0);
    expect(seen).toEqual([]);
    // Read in time, but what it was for no longer stands when it would go out: not sent.
    const admin = await station(
      answer(200, { state: { preferences: [], choice: null, revision: 0 } })
    );
    let stands = true;
    const reading = admin
      .proactiveLocalCli()
      .setChoice(
        {
          user_id: "user-ada",
          workspace_id: "ws-1",
          device_id: "dev-1",
          runtime: "claude",
          target_dir: "/a",
          revision: 0,
        },
        { canSend: () => stands }
      )
      .catch((error: unknown) => error);
    stands = false;
    expect(await reading).toMatchObject({ code: "aborted" });
    expect(seen).toEqual([]);
  });

  it("holds one three-second deadline from the first read to the answer, whatever the wall clock does meanwhile", async () => {
    // Main's clock as the test drives it: the wall clock goes back a minute while the token is read.
    const clock = manualClock();
    let read!: () => void;
    const held = new Promise<void>((resolve) => (read = resolve));
    let reached!: () => void;
    const inFlight = new Promise<void>((resolve) => (reached = resolve));
    const connections: ReturnType<typeof duplexPair>[0][] = [];
    const admin = await station(
      (request, response) => {
        // The first request is taken and never answered; the next is.
        if (request.method === "PUT") return reached();
        answer(200, { state: { preferences: [], choice: null, revision: 1 } })(
          request,
          response
        );
      },
      (client) => connections.push(client),
      {
        clock,
        monotonicNow: () => 0,
        readText: async (path) => {
          await held;
          return readFile(path, "utf8");
        },
      }
    );
    const port = admin.proactiveLocalCli();
    const who = { user_id: "user-ada", workspace_id: "ws-1", device_id: "dev-1" };
    const saving = port
      .setChoice({ ...who, runtime: "claude", target_dir: "/a", revision: 0 })
      .catch((error: unknown) => error);
    clock.wall -= 60_000;
    read();
    await inFlight;
    // One timer for the whole request, the read and the wait for its answer alike.
    expect(clock.set).toEqual([LOCAL_STATION_TIMEOUT_MS]);
    clock.advance(LOCAL_STATION_TIMEOUT_MS);
    expect(await saving).toMatchObject({ code: "station_unavailable" });
    expect(connections[0]!.destroyed).toBe(true);
    // What the scope asks next goes out at once.
    await expect(port.clearChoice(who)).resolves.toMatchObject({ revision: 1 });
    expect(seen.map((request) => request.method)).toEqual(["PUT", "DELETE"]);
  });

  it("sends nothing when the deadline passed while the token was read, even before its timer ran", async () => {
    // A busy event loop: three seconds are over on the monotonic clock, and the deadline's timer has not run yet.
    const clock = manualClock();
    let monotonic = 0;
    let read!: () => void;
    const held = new Promise<void>((resolve) => (read = resolve));
    let connects = 0;
    const admin = await station(
      answer(200, { state: { preferences: [], choice: null, revision: 1 } }),
      () => connects++,
      {
        clock,
        monotonicNow: () => monotonic,
        readText: async (path) => {
          await held;
          return readFile(path, "utf8");
        },
      }
    );
    const forgetting = admin
      .proactiveLocalCli()
      .clearChoice({ user_id: "user-ada", workspace_id: "ws-1", device_id: "dev-1" })
      .catch((error: unknown) => error);
    monotonic = LOCAL_STATION_TIMEOUT_MS;
    read();
    expect(await forgetting).toMatchObject({ code: "station_unavailable" });
    expect(connects).toBe(0);
    expect(seen).toEqual([]);
  });

  it("fails fast with a retryable error when the station does not answer or has not started", async () => {
    // Takes the request and never answers.
    let connected!: () => void;
    const reached = new Promise<void>((resolve) => (connected = resolve));
    const silent = await station(
      () => undefined,
      () => connected()
    );
    const read = silent.accounts().catch((error: unknown) => error);
    await reached;
    // The deadline is set with the request; past it the call fails, it does not wait on.
    await vi.advanceTimersByTimeAsync(LOCAL_STATION_TIMEOUT_MS);
    expect(await read).toMatchObject({ code: "LOCAL_STATION_UNAVAILABLE" });

    // No token or address file: the station has not started.
    const empty = await mkdtemp(join(tmpdir(), "local-station-"));
    await expect(
      new LocalStationAdmin({ data: empty }).accounts()
    ).rejects.toMatchObject({ code: "LOCAL_STATION_UNAVAILABLE" });
    await expect(
      new LocalStationAdmin({ data: undefined }).accounts()
    ).rejects.toMatchObject({ code: "LOCAL_STATION_UNAVAILABLE" });
  });
});
