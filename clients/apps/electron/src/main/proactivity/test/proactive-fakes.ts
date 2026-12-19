// A scripted `/v1/comma/proactive` for lanes T and R's tests: each call is recorded with its body and signal, and
// answers what the test queued for it (or waits until the test answers it by hand).
import type { ProactiveDraftPreview, ProactiveImageMime } from "@comma/native-bridge";

import type {
  ApiResult,
  ProactiveApi,
  ProactiveDraftPreviewLease,
  ProposalWire,
  TriggerAnswer,
} from "../proactive-api";

export interface Call {
  method: keyof ProactiveApi;
  args: unknown[];
  signal: AbortSignal;
  answer: (result: ApiResult<unknown>) => void;
}

/** A call whose answer the test gives later. */
export const PENDING = Symbol("pending");
/** A call that throws (a bug, a broken transport) rather than answering. */
export const THROWS = Symbol("throws");

export class FakeProactiveApi {
  readonly calls: Call[] = [];
  readonly #queued = new Map<
    keyof ProactiveApi,
    (ApiResult<unknown> | typeof PENDING | typeof THROWS)[]
  >();

  /** The next answers of `method`, in order; past them it answers `{ ok: false, errorCode: "unscripted" }`. */
  queue(
    method: keyof ProactiveApi,
    ...answers: (ApiResult<unknown> | typeof PENDING | typeof THROWS)[]
  ) {
    this.#queued.set(method, [...(this.#queued.get(method) ?? []), ...answers]);
  }

  called(method: keyof ProactiveApi) {
    return this.calls.filter((call) => call.method === method);
  }

  readonly api: ProactiveApi = new Proxy({} as ProactiveApi, {
    get: (_target, property) => {
      const method = property as keyof ProactiveApi;
      if (method === "subscribeEvents" && !this.#queued.has("subscribeEvents")) {
        return undefined;
      }
      return (...args: unknown[]) => {
        // The signal is not always last (a renewal names its revision after it).
        const signal = args.find((arg) => arg instanceof AbortSignal) as AbortSignal;
        return new Promise((resolve, reject) => {
          const call: Call = {
            method,
            args: args.filter((arg) => !(arg instanceof AbortSignal)),
            signal,
            answer: (result) => resolve(signal.aborted ? aborted : result),
          };
          signal.addEventListener("abort", () => resolve(aborted), { once: true });
          this.calls.push(call);
          const next = this.#queued.get(method)?.shift();
          if (next === PENDING) return;
          if (next === THROWS) return reject(new Error("transport broke"));
          resolve(
            next ?? {
              ok: false,
              status: 500,
              errorCode: "unscripted",
              retryable: false,
              noEffect: false,
            }
          );
        });
      };
    },
  });
}

const aborted: ApiResult<never> = {
  ok: false,
  status: 0,
  errorCode: "aborted",
  retryable: false,
  noEffect: false,
};

export const ok = <T>(value: T): ApiResult<T> => ({ ok: true, value });
/** A failure; by default it had no effect only as the server's own 4xx (`createProactiveApi` decides it for real). */
export const refused = (
  status: number,
  errorCode: string,
  retryable = false,
  noEffect = status >= 400 && status < 500
): ApiResult<never> => ({
  ok: false,
  status,
  errorCode,
  retryable,
  noEffect,
});

export function proposal(overrides: Partial<ProposalWire> = {}): ProposalWire {
  return {
    key: "mail-1",
    lane: "T",
    rootKey: "rk1:0123456789abcdef0123456789abcdef",
    intentEpoch: "ie-1",
    draftId: null,
    draftRev: null,
    title: "API returns 500 when an invoice has no line items",
    sourceKind: "github",
    expiresAtMs: Number.MAX_SAFE_INTEGER,
    ...overrides,
  };
}

export function triggered(
  answer: Partial<TriggerAnswer> = {}
): ApiResult<TriggerAnswer> {
  return ok({ ok: true, skippedReason: null, proposal: null, ...answer });
}

export function draft(
  now: number,
  overrides: Partial<Extract<ProactiveDraftPreview, { artifactKind: "prd" }>> = {}
): Extract<ProactiveDraftPreview, { artifactKind: "prd" }> {
  return {
    artifactKind: "prd",
    draftId: "draft-1",
    draftRev: 1,
    rowGeneration: 1,
    rootKey: "rk1:0123456789abcdef0123456789abcdef",
    mailKey: "mail-1",
    intentEpoch: "ie-1",
    title: "API fix PRD",
    bodyMarkdown:
      "# API fix\n\nScope: A only ([msg](https://acme.slack.com/archives/C0123ABCD/p1700000000123456)).\n\n![](https://attacker.example/pixel.png)\n",
    evidenceRev: "ev-1",
    validUntilMs: now + 60_000,
    expiresAtMs: now + 24 * 60 * 60 * 1000,
    snapshotAtMs: now,
    staleUnverified: false,
    discussionUpdated: false,
    contributingSources: [
      {
        sourceId: "src-1",
        toolkit: "slack",
        label: "#api",
        url: "https://acme.slack.com/archives/C0123ABCD/p1700000000123456",
        readStatus: "verified",
      },
    ],
    ...overrides,
  };
}

export function previewLease(
  now: number,
  overrides: Partial<ProactiveDraftPreviewLease> = {}
): ProactiveDraftPreviewLease {
  return {
    leaseOnly: true,
    draftId: "draft-1",
    draftRev: 1,
    rowGeneration: 1,
    validUntilMs: now + 60_000,
    expiresAtMs: now + 24 * 60 * 60 * 1000,
    staleUnverified: false,
    discussionUpdated: false,
    ...overrides,
  };
}

export function imageDraft(
  now: number,
  artifactMime: ProactiveImageMime,
  imageBase64: string,
  overrides: Partial<Extract<ProactiveDraftPreview, { artifactKind: "image" }>> = {}
): Extract<ProactiveDraftPreview, { artifactKind: "image" }> {
  return {
    ...draft(now),
    artifactKind: "image",
    bodyMarkdown: "Diagram caption",
    artifactMime,
    imageBase64,
    ...overrides,
  };
}
