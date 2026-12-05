// An Organization's sandboxes on its page (CommaWeb.AdminOrganizationCommands): the always-on seats of its quota
// tenant, the sandboxes holding one, and its live sandbox limit. Admin sets the platform limits and can release a
// sandbox's leases in an emergency; it never reads Task content, and never starts or renews a lease.
//
// Each write is an audited command with the exact phrase the server expects. The always-on seats are written only at
// the revision the page read: when another operator changed them first, the page reads them again.
import { Effect, FiberHandle, SubscriptionRef } from "effect";
import {
  AdminApi,
  AdminApiError,
  createIdempotencyKey,
  type AdminOrganizationSandboxes,
  type AdminRequestError,
} from "./adminApi";
import { makeConfirmation, makeFailures, type Confirmation } from "./adminModel";
import { formatIso } from "./adminUi";
import {
  formatCount,
  formatCreditsUsd,
  organizationErrorMessage,
  retriesWithSameKey,
} from "./OrganizationsModel";
import { messages } from "@comma/i18n";

export type OrganizationSandboxesView =
  | { readonly status: "loading" }
  | { readonly status: "error"; readonly message: string }
  | { readonly status: "ready"; readonly sandboxes: AdminOrganizationSandboxes };

/** The limit being edited, as typed. */
export type SandboxLimitDraft =
  | { readonly kind: "always_on"; readonly value: string }
  /** Empty puts the deployment default back. */
  | { readonly kind: "max_sandboxes"; readonly value: string };

export interface OrganizationSandboxesState {
  readonly draft: SandboxLimitDraft | undefined;
  readonly notice:
    | { readonly message: string; readonly tone: "error" | "success" }
    | undefined;
  readonly view: OrganizationSandboxesView;
}

export interface OrganizationSandboxesModel {
  readonly state: SubscriptionRef.SubscriptionRef<OrganizationSandboxesState>;
  readonly confirmation: Confirmation;
  readonly reload: Effect.Effect<void>;
  readonly dismissNotice: Effect.Effect<void>;
  readonly editAlwaysOn: Effect.Effect<void>;
  readonly editMaxSandboxes: Effect.Effect<void>;
  readonly setDraft: (value: string) => Effect.Effect<void>;
  readonly cancelEdit: Effect.Effect<void>;
  readonly review: Effect.Effect<void>;
  /** Reviews releasing the leases of sandbox `workloadId`. */
  readonly reviewRelease: (workloadId: string) => Effect.Effect<void>;
}

export const alwaysOnConfirmation = (orgId: string, limit: number) =>
  `ALWAYS-ON ${orgId} ${limit}`;
export const maxSandboxesConfirmation = (orgId: string, limit: number | null) =>
  `MAX-SANDBOXES ${orgId} ${limit ?? "default"}`;
export const releaseConfirmation = (workloadId: string) => `RELEASE ${workloadId}`;

/** The most the Organization could be charged a month if every seat ran all month, in credits. */
export const monthlyExposure = (seats: number, sandboxes: AdminOrganizationSandboxes) =>
  seats * sandboxes.estimated_monthly_credits_per_seat;

/**
 * The edited limit as the form reads it: `limit` is the number to send (null for the deployment default), undefined
 * while the text is not one the server accepts.
 */
export function sandboxLimitForm(
  draft: SandboxLimitDraft,
  sandboxes: AdminOrganizationSandboxes
) {
  const text = draft.value.trim();
  if (draft.kind === "always_on") {
    const value = /^\d+$/.test(text) ? Number(text) : Number.NaN;
    const valid = Number.isInteger(value) && value <= sandboxes.always_on_max;
    return {
      changed: valid && value !== sandboxes.always_on_limit,
      limit: valid ? value : undefined,
      max: sandboxes.always_on_max,
      min: 0,
      valid,
    };
  }
  const value = text === "" ? null : /^\d+$/.test(text) ? Number(text) : Number.NaN;
  const valid =
    value === null || (value >= 1 && value <= sandboxes.max_sandboxes_ceiling);
  return {
    changed: valid && value !== (sandboxes.max_sandboxes_override ?? null),
    limit: valid ? value : undefined,
    max: sandboxes.max_sandboxes_ceiling,
    min: 1,
    valid,
  };
}

const sandboxMessages: Record<string, () => string> = {
  invalid_expected_revision: messages.admin_org_sandboxes_error_revision,
  invalid_limit: messages.admin_org_sandboxes_error_limit,
  org_has_no_salix_tenant: messages.admin_org_sandboxes_error_no_tenant,
  revision_conflict: messages.admin_org_sandboxes_error_revision,
  sandboxes_unavailable: messages.admin_org_sandboxes_error_unavailable,
};

const sandboxErrorMessage = (error: unknown) =>
  error instanceof AdminApiError && error.code
    ? (sandboxMessages[error.code]?.() ?? organizationErrorMessage(error))
    : undefined;

/** A release names the sandbox: its `not_found` is the sandbox, not the Organization. */
const releaseErrorMessage = (error: unknown) =>
  error instanceof AdminApiError && error.code === "not_found"
    ? messages.admin_org_sandboxes_error_not_found()
    : sandboxErrorMessage(error);

const isRevisionConflict = (error: unknown) =>
  error instanceof AdminApiError && error.code === "revision_conflict";

const shownLimit = (value: number | null | undefined) =>
  value == null ? messages.admin_sandbox_limit_default() : formatCount(value);

export const makeOrganizationSandboxesModel = (
  orgId: string,
  options: {
    /** The pool credits left this month, as the page last read them; nothing when unknown. */
    readonly poolRemaining: Effect.Effect<number | undefined>;
    /** A command changed the Organization: its Activity reads again. */
    readonly onChanged: Effect.Effect<void>;
  }
) =>
  Effect.gen(function* () {
    const api = yield* AdminApi;
    const failures = yield* makeFailures;
    const confirmation = yield* makeConfirmation;
    const loading = yield* FiberHandle.make();
    const state = yield* SubscriptionRef.make<OrganizationSandboxesState>({
      draft: undefined,
      notice: undefined,
      view: { status: "loading" },
    });
    const update = (
      change: (current: OrganizationSandboxesState) => OrganizationSandboxesState
    ) => SubscriptionRef.update(state, change);

    // One key per command: every try of the same command sends it, so a retry after a lost answer replays its
    // receipt; a refusal the server decided, or an edit, makes the next try a new command.
    const keys = new Map<string, string>();
    const keyFor = (command: string, prefix: string) =>
      Effect.sync(() => {
        const key = keys.get(command) ?? createIdempotencyKey(prefix);
        keys.set(command, key);
        return key;
      });
    const rotate = (command: string, prefix: string) =>
      Effect.sync(() => {
        const key = createIdempotencyKey(prefix);
        keys.set(command, key);
        return key;
      });

    const load = Effect.gen(function* () {
      yield* update((current) =>
        current.view.status === "ready"
          ? current
          : { ...current, view: { status: "loading" } }
      );
      yield* api.getOrganizationSandboxes(orgId).pipe(
        Effect.matchEffect({
          onFailure: (error) =>
            (sandboxErrorMessage(error) &&
            !(error instanceof AdminApiError && error.status === 403)
              ? Effect.succeed<string | undefined>(sandboxErrorMessage(error))
              : failures.read(error, messages.admin_org_sandboxes_load_failed())
            ).pipe(
              Effect.flatMap((message) =>
                message
                  ? update((current) => ({
                      ...current,
                      view: { status: "error", message },
                    }))
                  : Effect.void
              )
            ),
          onSuccess: (sandboxes) =>
            update((current) => ({ ...current, view: { status: "ready", sandboxes } })),
        })
      );
    });
    const reload = FiberHandle.run(loading, load).pipe(Effect.asVoid);
    yield* reload;

    const ready = Effect.map(SubscriptionRef.get(state), (current) =>
      current.view.status === "ready" ? current.view.sandboxes : undefined
    );

    /**
     * A refused command: fails with the message its review shows. A refusal the server decided finishes the key, so
     * the next try is a new command.
     */
    const refused =
      (
        command: string,
        prefix: string,
        named: (error: unknown) => string | undefined = sandboxErrorMessage
      ) =>
      (error: AdminRequestError) =>
        Effect.gen(function* () {
          if (!retriesWithSameKey(error))
            yield* confirmation.rekey(yield* rotate(command, prefix));
          const message = yield* failures.command(error);
          return yield* Effect.fail(named(error) ?? message);
        });

    /**
     * Another operator changed the seats after the page read them: the review closes, and the page reads them again
     * and says so. The next review is a new command at the new revision.
     */
    const stale = (command: string) =>
      Effect.gen(function* () {
        keys.delete(command);
        yield* update((current) => ({
          ...current,
          notice: {
            message: messages.admin_org_sandboxes_error_revision(),
            tone: "error",
          },
        }));
        yield* reload;
      });

    const done = (command: string, message: string) =>
      Effect.gen(function* () {
        keys.delete(command);
        yield* update((current) => ({
          ...current,
          draft: undefined,
          notice: { message, tone: "success" },
        }));
        yield* reload;
        yield* options.onChanged;
      });

    const reviewAlwaysOn = (sandboxes: AdminOrganizationSandboxes, limit: number) =>
      Effect.gen(function* () {
        const command = `always-on:${limit}:${sandboxes.always_on_revision}`;
        const prefix = "set-org-always-on-limit";
        const expected = alwaysOnConfirmation(sandboxes.org_id, limit);
        const remaining = yield* options.poolRemaining;
        yield* confirmation.open({
          changes: [
            {
              after: formatCount(limit),
              before: formatCount(sandboxes.always_on_limit),
              label: messages.admin_org_sandboxes_seats(),
            },
            {
              after: formatCreditsUsd(monthlyExposure(limit, sandboxes)),
              before: formatCreditsUsd(
                monthlyExposure(sandboxes.always_on_limit, sandboxes)
              ),
              label: messages.admin_org_sandboxes_exposure(),
            },
          ],
          explanation: messages.admin_org_sandboxes_seats_explanation({
            perSeat: formatCreditsUsd(sandboxes.estimated_monthly_credits_per_seat),
            remaining: formatCreditsUsd(remaining),
          }),
          key: yield* keyFor(command, prefix),
          keyPrefix: prefix,
          run: (key, reason) =>
            api
              .setOrganizationAlwaysOnLimit(orgId, {
                confirmation: expected,
                expectedRevision: sandboxes.always_on_revision,
                idempotencyKey: key,
                limit,
                reason,
              })
              .pipe(
                Effect.matchEffect({
                  onFailure: (error) =>
                    isRevisionConflict(error)
                      ? stale(command)
                      : refused(command, prefix)(error),
                  onSuccess: (applied) =>
                    done(
                      command,
                      messages.admin_org_sandboxes_seats_set({
                        limit: formatCount(applied.always_on_limit),
                      })
                    ),
                })
              ),
          title: messages.admin_org_sandboxes_seats_title(),
          typed: expected,
        });
      });

    const reviewMaxSandboxes = (
      sandboxes: AdminOrganizationSandboxes,
      limit: number | null
    ) =>
      Effect.gen(function* () {
        const command = `max-sandboxes:${limit ?? "default"}`;
        const prefix = "set-org-max-sandboxes";
        const expected = maxSandboxesConfirmation(sandboxes.org_id, limit);
        yield* confirmation.open({
          changes: [
            {
              after: shownLimit(limit),
              before: shownLimit(sandboxes.max_sandboxes_override),
              label: messages.admin_org_sandboxes_live_limit(),
            },
          ],
          explanation: messages.admin_org_sandboxes_live_limit_explanation({
            fallback: shownLimit(sandboxes.max_sandboxes_default),
          }),
          key: yield* keyFor(command, prefix),
          keyPrefix: prefix,
          run: (key, reason) =>
            Effect.gen(function* () {
              const applied = yield* api
                .setOrganizationMaxSandboxes(orgId, {
                  confirmation: expected,
                  idempotencyKey: key,
                  limit,
                  reason,
                })
                .pipe(Effect.catch(refused(command, prefix)));
              yield* done(
                command,
                applied.max_sandboxes_override == null
                  ? messages.admin_org_sandboxes_live_limit_default_set()
                  : messages.admin_org_sandboxes_live_limit_set({
                      limit: formatCount(applied.max_sandboxes_override),
                    })
              );
            }),
          title: messages.admin_org_sandboxes_live_limit_title(),
          typed: expected,
        });
      });

    const model: OrganizationSandboxesModel = {
      state,
      confirmation,
      reload,
      dismissNotice: update((current) => ({ ...current, notice: undefined })),
      editAlwaysOn: Effect.gen(function* () {
        const sandboxes = yield* ready;
        if (!sandboxes) return;
        yield* update((current) => ({
          ...current,
          draft: { kind: "always_on", value: String(sandboxes.always_on_limit) },
        }));
      }),
      editMaxSandboxes: Effect.gen(function* () {
        const sandboxes = yield* ready;
        if (!sandboxes) return;
        yield* update((current) => ({
          ...current,
          draft: {
            kind: "max_sandboxes",
            value:
              sandboxes.max_sandboxes_override == null
                ? ""
                : String(sandboxes.max_sandboxes_override),
          },
        }));
      }),
      setDraft: (value) =>
        update((current) =>
          current.draft ? { ...current, draft: { ...current.draft, value } } : current
        ),
      cancelEdit: Effect.gen(function* () {
        const review = yield* SubscriptionRef.get(confirmation.state);
        if (review?.busy) return;
        yield* update((current) => ({ ...current, draft: undefined }));
      }),
      review: Effect.gen(function* () {
        const { draft } = yield* SubscriptionRef.get(state);
        const sandboxes = yield* ready;
        if (!draft || !sandboxes) return;
        const form = sandboxLimitForm(draft, sandboxes);
        if (!form.changed || form.limit === undefined) return;
        if (draft.kind === "always_on" && form.limit !== null)
          yield* reviewAlwaysOn(sandboxes, form.limit);
        if (draft.kind === "max_sandboxes")
          yield* reviewMaxSandboxes(sandboxes, form.limit);
      }),
      reviewRelease: (workloadId) =>
        Effect.gen(function* () {
          const sandboxes = yield* ready;
          const sandbox = sandboxes?.workloads.find(
            (candidate) => candidate.workload_id === workloadId
          );
          if (!sandbox) return;
          const command = `release:${workloadId}`;
          const prefix = "release-org-always-on-sandbox";
          const expected = releaseConfirmation(workloadId);
          yield* confirmation.open({
            changes: [
              {
                after: messages.admin_org_sandboxes_release_after(),
                before: formatIso(sandbox.keepalive_until),
                label: messages.admin_org_sandboxes_release_change(),
              },
            ],
            destructive: true,
            explanation: messages.admin_org_sandboxes_release_explanation(),
            key: yield* keyFor(command, prefix),
            keyPrefix: prefix,
            run: (key, reason) =>
              Effect.gen(function* () {
                const released = yield* api
                  .releaseOrganizationAlwaysOnSandbox(orgId, workloadId, {
                    confirmation: expected,
                    idempotencyKey: key,
                    reason,
                  })
                  .pipe(Effect.catch(refused(command, prefix, releaseErrorMessage)));
                yield* done(
                  command,
                  released.released === 0
                    ? messages.admin_org_sandboxes_released_none()
                    : messages.admin_org_sandboxes_released({
                        count: released.released,
                      })
                );
              }),
            title: messages.admin_org_sandboxes_release_title(),
            typed: expected,
          });
        }),
    };
    return model;
  });
