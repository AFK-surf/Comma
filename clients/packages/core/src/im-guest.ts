// Unbound IM Guest Magic Link claim flow: unauthenticated preview before sign-in
// (`imGuest.claim.preview`) and authenticated redemption into a registered Workspace
// (`imGuest.claim.redeem`) with bounded retry on workspace provisioning or channel
// lock contention (`409 workspace_provisioning` / `*_link_busy`).
//
// Bounds: preview times out at 15 s; one redemption per core at a time; bounded
// retry schedule totals 60 s across transient 409s and aborts if the session ends
// or switches accounts.
import { lazySchema } from "@comma/chat-contract";
import { CoreError, fromUtf8 } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  ImGuestClaimPreviewResult,
  ImGuestClaimRedeemResult,
  ImGuestProvider,
} from "./contract.ts";
import type { Ctx } from "./ctx.ts";

const PREVIEW_TIMEOUT_MS = 15_000;
const RETRY_DELAYS_MS = [
  1_000, 2_000, 3_000, 5_000, 5_000, 5_000, 5_000, 5_000, 5_000, 5_000, 5_000, 5_000,
  5_000, 4_000,
] as const;

const providerSchema = lazySchema(() => z.enum(["imessage", "telegram"]));

const previewResponseSchema = lazySchema(() =>
  z
    .object({
      provider: providerSchema,
      peer_hint: z.string().min(1).max(256),
      expires_at: z.number().int().positive(),
    })
    .strip()
);

const redeemResponseSchema = lazySchema(() =>
  z
    .object({
      provider: providerSchema,
      workspace_id: z.string().nullable().optional(),
      already_redeemed: z.boolean().optional(),
      return_url: z.string().max(256).nullable().optional(),
      import: z
        .object({
          status: z.string().optional(),
        })
        .strip()
        .nullable()
        .optional(),
    })
    .strip()
);

const IMESSAGE_RETURN_URL = /^sms:(?:\+[1-9]\d{6,14}|[^\s@]+@[^\s@]+\.[a-z]{2,})$/i;
const TELEGRAM_RETURN_URL = /^https:\/\/t\.me\/[A-Za-z][A-Za-z0-9_]{3,31}$/;

function sanitizeReturnUrl(
  provider: ImGuestProvider,
  raw: string | null | undefined
): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (provider === "imessage") {
    return IMESSAGE_RETURN_URL.test(trimmed) ? trimmed : null;
  }
  return TELEGRAM_RETURN_URL.test(trimmed) ? trimmed : null;
}

const RETRYABLE_CONFLICT_CODES = new Set([
  "workspace_provisioning",
  "imessage_link_busy",
  "telegram_link_busy",
]);

function parseToken(raw: unknown): string {
  const token = (raw as { token?: unknown } | null)?.token;
  if (typeof token !== "string" || token.trim() === "" || token.trim().length > 256) {
    throw CoreError.invalid("token is required");
  }
  return token.trim();
}

function parseOptionalWorkspaceId(raw: unknown): string | undefined {
  const value = (raw as { workspaceId?: unknown } | null)?.workspaceId;
  if (value === undefined) return undefined;
  if (typeof value !== "string" || value.trim() === "" || value.trim().length > 256) {
    throw CoreError.invalid("workspaceId must be a non-empty string");
  }
  return value.trim();
}

function parseProviderFromDetail(detail: unknown): ImGuestProvider {
  const raw =
    typeof detail === "object" && detail !== null
      ? (detail as { provider?: unknown }).provider
      : undefined;
  return raw === "imessage" ? "imessage" : "telegram";
}

function parseJsonBody(body: Uint8Array): unknown {
  const text = fromUtf8(body);
  if (text === "") return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

export function registerImGuest(ctx: Ctx): void {
  let redeemInFlight = false;

  ctx.kernel.calls({
    "imGuest.claim.preview": {
      run: (raw): Effect.Effect<ImGuestClaimPreviewResult, CoreError> => {
        const token = parseToken(raw);
        if (!ctx.host.authFetch) {
          return Effect.succeed({ status: "unavailable" });
        }
        return ctx.host
          .authFetch({
            method: "GET",
            path: route`/v1/comma/public/im-guest/claims/${token}`,
            headers: [["accept", "application/json"]],
            body: null,
            anonymous: true,
          })
          .pipe(
            Effect.timeoutOrElse({
              duration: PREVIEW_TIMEOUT_MS,
              orElse: () =>
                Effect.fail(new CoreError("timeout", "Claim preview timed out")),
            }),
            Effect.map((response): ImGuestClaimPreviewResult => {
              if (response.status === 404) {
                return { status: "invalid" };
              }
              if (response.status < 200 || response.status >= 300) {
                return { status: "unavailable" };
              }
              const parsed = previewResponseSchema.safeParse(
                parseJsonBody(response.body)
              );
              if (!parsed.success) {
                return { status: "unavailable" };
              }
              return {
                status: "valid",
                provider: parsed.data.provider,
                peerHint: parsed.data.peer_hint,
                expiresAt: parsed.data.expires_at,
              };
            }),
            Effect.orElseSucceed(
              (): ImGuestClaimPreviewResult => ({ status: "unavailable" })
            )
          );
      },
    },

    "imGuest.claim.redeem": {
      doing: true,
      run: (raw): Effect.Effect<ImGuestClaimRedeemResult, CoreError> => {
        const token = parseToken(raw);
        const workspaceId = parseOptionalWorkspaceId(raw);
        const replaceExisting =
          (raw as { replaceExisting?: unknown } | null)?.replaceExisting === true;

        return Effect.suspend(() => {
          if (redeemInFlight) {
            return Effect.fail(
              new CoreError("busy", "Another claim redemption is already in progress.")
            );
          }
          redeemInFlight = true;
          const startAccountKey = ctx.session.accountKey();
          const body: Record<string, unknown> = { token };
          if (workspaceId !== undefined) body.workspace_id = workspaceId;
          if (replaceExisting) body.replace_existing = true;

          const runLoop = Effect.gen(function* () {
            for (let attempt = 0; attempt <= RETRY_DELAYS_MS.length; attempt++) {
              if (ctx.session.accountKey() !== startAccountKey) {
                return yield* Effect.fail(
                  new CoreError(
                    "signed_out",
                    "The session changed during claim redemption."
                  )
                );
              }
              const account = yield* ctx.session.account();
              const outcome = yield* ctx.api
                .request(
                  account,
                  "POST",
                  "/v1/comma/integrations/im-guest/claim",
                  redeemResponseSchema,
                  body
                )
                .pipe(
                  Effect.map((data) => ({ ok: true as const, data })),
                  Effect.catch((error: CoreError) =>
                    Effect.succeed({ ok: false as const, error })
                  )
                );

              if (outcome.ok) {
                return {
                  status: "connected",
                  provider: outcome.data.provider,
                  workspaceId: outcome.data.workspace_id ?? null,
                  alreadyRedeemed: outcome.data.already_redeemed === true,
                  importStatus: outcome.data.import?.status ?? null,
                  returnUrl: sanitizeReturnUrl(
                    outcome.data.provider,
                    outcome.data.return_url
                  ),
                } satisfies ImGuestClaimRedeemResult;
              }

              const { error } = outcome;
              if (error.code === "signed_out") {
                return yield* Effect.fail(error);
              }
              if (error.status === 409 && RETRYABLE_CONFLICT_CODES.has(error.code)) {
                const delay = RETRY_DELAYS_MS[attempt];
                if (delay !== undefined) {
                  yield* Effect.sleep(delay);
                  continue;
                }
                return { status: "busy" } satisfies ImGuestClaimRedeemResult;
              }
              if (error.status === 409 && error.code === "channel_already_linked") {
                return {
                  status: "channel_already_linked",
                  provider: parseProviderFromDetail(error.detail),
                } satisfies ImGuestClaimRedeemResult;
              }
              if (
                error.status === 404 ||
                error.code === "im_guest_claim_invalid" ||
                error.code === "not_found"
              ) {
                return { status: "invalid" } satisfies ImGuestClaimRedeemResult;
              }
              if (error.code === "guest_forbidden") {
                return { status: "guest_forbidden" } satisfies ImGuestClaimRedeemResult;
              }
              if (error.code === "forbidden" || error.status === 403) {
                return { status: "forbidden" } satisfies ImGuestClaimRedeemResult;
              }
              return { status: "unavailable" } satisfies ImGuestClaimRedeemResult;
            }
            return { status: "busy" } satisfies ImGuestClaimRedeemResult;
          });

          return Effect.ensuring(
            runLoop,
            Effect.sync(() => {
              redeemInFlight = false;
            })
          );
        });
      },
    },
  });
}
