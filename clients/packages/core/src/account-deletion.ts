// Settings › Account › Delete account: the signed-in person deletes their own account. A code goes to the account's
// email (`accountDeletion.requestCode`), and the deletion is sent with it (`accountDeletion.delete`). The server
// refuses both with `subscription_active` while a subscription still renews; the UI then offers the billing portal.
// It refuses both with `sole_owner_must_transfer` while the account is the only owner of an organization; the core
// passes the organizations' names on as `detail.orgs` (the server sends them as `orgs` or `org_names`, as strings or
// `{ name }`, or not at all), and the UI asks the person to transfer ownership first.
// Confirming revokes all the account's sessions, this one too: once the server answered, this session ends here as
// one the server refused, so every surface goes to sign-in. The server deletes the account seven days later unless the
// person signs in again before then.
//
// Bounds: each call is one request; at most `MAX_ORGS` names of at most `MAX_ORG_NAME` characters pass on.
import { lazySchema } from "@comma/chat-contract";
import { CoreError } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import type { Ctx } from "./ctx.ts";

const codeSchema = lazySchema(() =>
  z.object({ challenge_id: z.string().min(1).max(256) })
);
const deletedSchema = lazySchema(() => z.object({ deleted: z.literal(true) }));

const MAX_ORGS = 20;
const MAX_ORG_NAME = 200;

/** What the server said about the organizations the account alone owns, as names (none when it did not say). */
function soleOwnerOrgs(body: unknown): string[] {
  const record = (body ?? {}) as { orgs?: unknown; org_names?: unknown };
  const listed = Array.isArray(record.orgs)
    ? record.orgs
    : Array.isArray(record.org_names)
      ? record.org_names
      : [];
  const names: string[] = [];
  for (const entry of listed) {
    const name =
      typeof entry === "string" ? entry : (entry as { name?: unknown } | null)?.name;
    if (typeof name !== "string") continue;
    const trimmed = name.trim().slice(0, MAX_ORG_NAME);
    if (trimmed !== "" && !names.includes(trimmed)) names.push(trimmed);
    if (names.length === MAX_ORGS) break;
  }
  return names;
}

/** `sole_owner_must_transfer` with `detail: { orgs }`; every other refusal as the server said it. */
function soleOwnerRefusal(error: CoreError): CoreError {
  if (error.code !== "sole_owner_must_transfer") return error;
  return new CoreError(error.code, error.message, error.status, {
    orgs: soleOwnerOrgs(error.detail),
  });
}

export function registerAccountDeletion(ctx: Ctx): void {
  ctx.kernel.calls({
    "accountDeletion.requestCode": {
      doing: true,
      run: () =>
        ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "POST",
              "/v1/comma/me/account-deletion/code",
              codeSchema,
              {}
            )
          ),
          Effect.map((answer) => ({ challengeId: answer.challenge_id })),
          Effect.mapError(soleOwnerRefusal)
        ),
    },
    "accountDeletion.delete": {
      doing: true,
      run: (p) => {
        const { challengeId, code } = (p ?? {}) as {
          challengeId?: unknown;
          code?: unknown;
        };
        if (
          typeof challengeId !== "string" ||
          challengeId === "" ||
          challengeId.length > 256
        )
          throw CoreError.invalid("challengeId is required");
        if (typeof code !== "string" || !/^\d{6}$/.test(code))
          throw CoreError.invalid("code must be six digits");
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api
              .request(
                account,
                "POST",
                "/v1/comma/me/account-deletion",
                deletedSchema,
                {
                  challenge_id: challengeId,
                  code,
                }
              )
              .pipe(
                Effect.tap(() =>
                  Effect.sync(() => ctx.session.rejected(account.lease, 401))
                )
              )
          ),
          Effect.mapError(soleOwnerRefusal),
          Effect.as(null)
        );
      },
    },
  });
}
