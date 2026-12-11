// This Mac's station, asked about its agents' accounts over its local admin interface (RFC43 §3.3): HTTP on the
// address the station writes in `<station data>/run/local-admin.address` (its Unix socket, `run/local-admin.sock`, on
// macOS; a named pipe on Windows), with the token it keeps in `<station data>/local-admin.token`. Both are read for
// each request, so a station that started again is found. The token stays in Main: it is never returned, logged or
// put in an error.
//
// Bounds: one request per call, at most `timeoutMs` (a station that does not answer fails fast with a retryable
// error, it is not waited for), and at most `MAX_ANSWER_BYTES` of answer. A model server's address given is checked by
// the station before it answers (its model list, read within 15 s): that call waits `LOCAL_STATION_CHECK_TIMEOUT_MS`.
import { request } from "node:http";
import { readFile } from "node:fs/promises";
import { createConnection } from "node:net";
import { join } from "node:path";
import type { Duplex } from "node:stream";
import {
  localCliAccountSourceSchema,
  localCliRuntimeSchema,
  localStationAccountsSchema,
  type LocalStationAccounts,
  type LocalStationAccountTarget,
  type LocalStationSetAccountSourceInput,
} from "@comma/native-bridge";
import { z } from "zod";
import { realMainClock, type MainClock } from "../../clock";
import type { LocalCliSend, LocalCliStationPort } from "../../proactivity/local-run";
import { NativeOperationError } from "../ipc/operation-error";

export const LOCAL_STATION_TIMEOUT_MS = 3_000;

// `available` and `account_source`: a station from before says neither (every runtime could run, on no account named).
const localCliPreferenceAnswer = z
  .object({
    runtime: localCliRuntimeSchema,
    enabled: z.boolean(),
    available: z.boolean().optional().default(true),
    account_source: localCliAccountSourceSchema.nullable().optional().default(null),
    updated_at_ms: z.number().int().nonnegative(),
  })
  .passthrough();
/** The scope's whole state, which every proactive-cli answer of the station carries (a refusal too). */
const localCliStateAnswer = z
  .object({
    preferences: z.array(localCliPreferenceAnswer).max(16),
    choice: z
      .object({
        runtime: localCliRuntimeSchema,
        target_dir: z.string().min(1).max(4_096),
      })
      .passthrough()
      .nullable(),
    revision: z.number().int().nonnegative(),
  })
  .passthrough();

/** A local admin query string of `input`. */
function query(input: Record<string, string | number>) {
  return new URLSearchParams(
    Object.entries(input).map(([key, value]) => [key, String(value)])
  ).toString();
}

function localCliError(code: string, state?: unknown) {
  const parsed = localCliStateAnswer.safeParse(state);
  return Object.assign(new Error(`The station refused: ${code}`), {
    code,
    ...(parsed.success ? { state: parsed.data } : {}),
  });
}
export const LOCAL_STATION_CHECK_TIMEOUT_MS = 20_000;
const MAX_ANSWER_BYTES = 256 * 1024;

export interface LocalStationProvider {
  accounts(input: void): Promise<LocalStationAccounts>;
  setAccountSource(
    input: LocalStationSetAccountSourceInput
  ): Promise<LocalStationAccounts>;
  signIn(input: LocalStationAccountTarget): Promise<LocalStationAccounts>;
  stopSignIn(input: LocalStationAccountTarget): Promise<LocalStationAccounts>;
}

export interface LocalStationAdminOptions {
  /** The station's data directory (`LocalStation.data`). Absent: there is no station, and every call fails. */
  data: string | undefined;
  timeoutMs?: number;
  /** For a call that has the station check a model server first. */
  checkTimeoutMs?: number;
  /** Main's clock for the answer deadline; a test gives its own. */
  clock?: MainClock | undefined;
  /**
   * A monotonic clock (ms), read right before a request is handed to the transport: the deadline's timer may not have
   * run yet when the time is up (a busy event loop). A test gives its own.
   */
  monotonicNow?: (() => number) | undefined;
  /** Opens the listen address (a socket or pipe path); a test gives an in-memory stream. */
  connect?: (address: string) => Duplex;
  /** Reads the token and address files; a test gives its own. */
  readText?: (path: string) => Promise<string>;
}

const unavailable = () =>
  new NativeOperationError(
    "The station on this computer did not answer.",
    "LOCAL_STATION_UNAVAILABLE"
  );

export class LocalStationAdmin implements LocalStationProvider {
  readonly #data: string | undefined;
  readonly #timeoutMs: number;
  readonly #checkTimeoutMs: number;
  readonly #clock: MainClock;
  readonly #monotonicNow: () => number;
  readonly #connect: (address: string) => Duplex;
  readonly #readText: (path: string) => Promise<string>;

  constructor(options: LocalStationAdminOptions) {
    this.#data = options.data;
    this.#timeoutMs = options.timeoutMs ?? LOCAL_STATION_TIMEOUT_MS;
    this.#checkTimeoutMs = options.checkTimeoutMs ?? LOCAL_STATION_CHECK_TIMEOUT_MS;
    this.#clock = options.clock ?? realMainClock;
    this.#monotonicNow = options.monotonicNow ?? (() => performance.now());
    this.#connect = options.connect ?? ((address) => createConnection(address));
    this.#readText = options.readText ?? ((path) => readFile(path, "utf8"));
  }

  accounts(): Promise<LocalStationAccounts> {
    return this.#ask("GET", "/local/accounts");
  }

  setAccountSource(
    input: LocalStationSetAccountSourceInput
  ): Promise<LocalStationAccounts> {
    if (input.endpoint === undefined)
      return this.#ask("PUT", accountPath(input), { source: input.source });
    return this.#ask(
      "PUT",
      accountPath(input),
      {
        source: input.source,
        endpoint: input.endpoint,
        ...(input.key === undefined ? {} : { key: input.key }),
      },
      this.#checkTimeoutMs
    );
  }

  signIn(input: LocalStationAccountTarget): Promise<LocalStationAccounts> {
    return this.#ask("POST", `${accountPath(input)}/sign-in`);
  }

  stopSignIn(input: LocalStationAccountTarget): Promise<LocalStationAccounts> {
    return this.#ask("DELETE", `${accountPath(input)}/sign-in`);
  }

  /**
   * REQ-GOV-05's local half (proactivity/tr-orchestrator.ts): the station's record of the person's local CLI switches
   * and confirmed launches, which its task.invite gate checks. A refusal rejects with the station's `code`
   * (`local_cli_preference_disabled`, `target_dir_missing`, …); a station that does not answer, with
   * `station_unavailable`.
   */
  proactiveLocalCli(): LocalCliStationPort {
    // The scope's state the answer carries: every answer, a refusal too, has it.
    const answer = async (
      method: string,
      path: string,
      body: unknown,
      send: LocalCliSend | undefined
    ) => {
      const reply = await this.#request(
        method,
        path,
        body,
        this.#timeoutMs,
        send?.canSend,
        { "x-comma-open-runtimes": "1" }
      ).catch((error: unknown) => {
        throw localCliError(
          (error as { aborted?: boolean } | undefined)?.aborted
            ? "aborted"
            : "station_unavailable"
        );
      });
      let parsed: unknown;
      try {
        parsed = JSON.parse(reply.body);
      } catch {
        throw localCliError("station_unavailable");
      }
      const said = parsed as { error?: unknown; state?: unknown } | null;
      if (reply.status !== 200)
        throw localCliError(
          typeof said?.error === "string"
            ? said.error.slice(0, 64)
            : "station_unavailable",
          said?.state
        );
      const state = localCliStateAnswer.safeParse(said?.state);
      if (!state.success) throw localCliError("station_unavailable");
      return state.data;
    };
    return {
      state: (who, send) =>
        answer(
          "GET",
          `/local/proactive-cli/preferences?${query({ ...who })}`,
          undefined,
          send
        ),
      setPreference: (input, send) =>
        answer("PUT", "/local/proactive-cli/preferences", input, send),
      setChoice: (input, send) =>
        answer("PUT", "/local/proactive-cli/choice", input, send),
      clearChoice: (who, send) =>
        answer(
          "DELETE",
          `/local/proactive-cli/choice?${query({ ...who })}`,
          undefined,
          send
        ),
      recordConfirmation: (input, send) =>
        answer("POST", "/local/proactive-cli/confirmations", input, send),
    };
  }

  /**
   * One request, within `timeoutMs` from now: reading the token and address included. One timer holds that deadline
   * until the answer is in; when it runs, the request fails and its connection is ended. Right before the request is
   * handed to the transport the same deadline is checked on the monotonic clock (its timer may not have run yet), and
   * `canSend` is asked: either not standing, it is not sent (`aborted` for `canSend`). Nothing goes out once the time is
   * up.
   */
  async #request(
    method: string,
    path: string,
    body: unknown,
    timeoutMs: number,
    canSend?: () => boolean,
    headers?: Record<string, string>
  ) {
    const data = this.#data;
    if (!data) throw unavailable();
    const due = this.#monotonicNow() + timeoutMs;
    let late = false;
    let end: (() => void) | undefined;
    let fail!: (error: unknown) => void;
    const deadline = new Promise<never>((_, reject) => (fail = reject));
    // A rejection nobody awaits yet (the deadline passing after the answer settled) is not an unhandled one.
    deadline.catch(() => undefined);
    const cancelDeadline = this.#clock.setTimer(timeoutMs, () => {
      late = true;
      end?.();
      fail(unavailable());
    });
    try {
      let token: string;
      let address: string;
      try {
        [token, address] = (
          await Promise.race([
            Promise.all([
              this.#readText(join(data, "local-admin.token")),
              this.#readText(join(data, "run", "local-admin.address")),
            ]),
            deadline,
          ])
        ).map((text) => text.trim()) as [string, string];
      } catch {
        // The station has not started yet, this app carries none, or it took too long.
        throw unavailable();
      }
      if (!token || !address) throw unavailable();
      if (late || this.#monotonicNow() >= due) throw unavailable();
      if (canSend && !canSend()) throw Object.assign(unavailable(), { aborted: true });
      return await Promise.race([
        this.#send(
          address,
          {
            method,
            path,
            token,
            payload: body === undefined ? undefined : JSON.stringify(body),
            headers,
          },
          (ender) => (end = ender)
        ),
        deadline,
      ]);
    } finally {
      cancelDeadline();
    }
  }

  async #ask(
    method: string,
    path: string,
    body?: unknown,
    timeoutMs = this.#timeoutMs
  ): Promise<LocalStationAccounts> {
    const answer = await this.#request(method, path, body, timeoutMs);
    if (answer.status === 409)
      throw new NativeOperationError(
        "The station did not allow this change now.",
        "LOCAL_STATION_CONFLICT"
      );
    // 401: the station is not ready yet, or started again with a new token that the next read takes. 404
    // (unknown_workspace) and 400 are not answers to show either; the view read again says what the station holds.
    if (answer.status !== 200) throw unavailable();
    let parsed: unknown;
    try {
      parsed = JSON.parse(answer.body);
    } catch {
      throw unavailable();
    }
    const view = localStationAccountsSchema.safeParse(parsed);
    if (!view.success) throw unavailable();
    // The machine's own login is shown only while its source is `local` (RFC43 §3.3).
    for (const workspace of view.data.workspaces)
      for (const runtime of Object.values(workspace.runtimes))
        if (runtime && runtime.source !== "local") runtime.local = null;
    return view.data;
  }

  /** Sends the request; `onEnd` is given what ends it (its connection destroyed, the answer failed), for the deadline. */
  #send(
    address: string,
    {
      method,
      path,
      token,
      payload,
      headers,
    }: {
      method: string;
      path: string;
      token: string;
      payload: string | undefined;
      headers?: Record<string, string> | undefined;
    },
    onEnd: (end: () => void) => void
  ): Promise<{ status: number; body: string }> {
    return new Promise((resolve, reject) => {
      let settled = false;
      const fail = () => {
        if (settled) return;
        settled = true;
        reject(unavailable());
      };
      const req = request(
        {
          createConnection: () => this.#connect(address),
          method,
          path,
          headers: {
            accept: "application/json",
            authorization: `Bearer ${token}`,
            ...headers,
            ...(payload === undefined
              ? {}
              : {
                  "content-type": "application/json",
                  "content-length": Buffer.byteLength(payload),
                }),
          },
        },
        (res) => {
          const chunks: Buffer[] = [];
          let size = 0;
          res.on("data", (chunk: Buffer) => {
            size += chunk.length;
            if (size > MAX_ANSWER_BYTES) {
              req.destroy();
              fail();
              return;
            }
            chunks.push(chunk);
          });
          res.on("end", () => {
            if (settled) return;
            settled = true;
            resolve({
              status: res.statusCode ?? 0,
              body: Buffer.concat(chunks).toString("utf8"),
            });
          });
          res.on("error", fail);
        }
      );
      // The request's one deadline ends it: connecting, sending and the whole answer.
      onEnd(() => {
        req.destroy();
        fail();
      });
      req.on("error", fail);
      req.end(payload);
    });
  }
}

function accountPath({ workspaceId, runtime }: LocalStationAccountTarget) {
  return `/local/accounts/${encodeURIComponent(workspaceId)}/${runtime}`;
}
