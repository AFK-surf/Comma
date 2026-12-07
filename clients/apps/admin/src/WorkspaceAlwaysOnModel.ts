// A personal (`standard`) Workspace's always-on sandboxes (CommaWeb.AdminWorkspaceSandboxCommands):
// the always-on seats on its own quota tenant (default 0 until an admin grants seats) and any
// active sandboxes holding a seat with emergency release.
import { Effect, FiberHandle, SubscriptionRef } from "effect";
import {
  AdminApi,
  AdminApiError,
  createIdempotencyKey,
  type AdminRequestError,
  type AdminWorkspaceAlwaysOn,
} from "./adminApi";
import { makeConfirmation, makeFailures, type Confirmation } from "./adminModel";
import { formatIso } from "./adminUi";
import {
  formatCount,
  formatCreditsUsd,
  retriesWithSameKey,
} from "./OrganizationsModel";
import { messages } from "@comma/i18n";

export interface WorkspaceAlwaysOnState {
  readonly editing: boolean;
  readonly limit: string;
  readonly loadError: string | undefined;
  readonly notice:
    | { readonly message: string; readonly tone: "error" | "success" }
    | undefined;
  readonly view: AdminWorkspaceAlwaysOn | undefined;
}

export interface WorkspaceAlwaysOnModel {
  readonly state: SubscriptionRef.SubscriptionRef<WorkspaceAlwaysOnState>;
  readonly confirmation: Confirmation;
  readonly reload: Effect.Effect<void>;
  readonly edit: Effect.Effect<void>;
  readonly setLimit: (value: string) => Effect.Effect<void>;
  readonly cancelEdit: Effect.Effect<void>;
  readonly dismissNotice: Effect.Effect<void>;
  readonly review: Effect.Effect<void>;
  readonly reviewRelease: (workloadId: string) => Effect.Effect<void>;
}

export const workspaceAlwaysOnConfirmation = (userId: string, limit: number) =>
  `WORKSPACE-ALWAYS-ON ${userId} ${limit}`;

export const workspaceReleaseConfirmation = (workloadId: string) =>
  `RELEASE ${workloadId}`;

export const workspaceMonthlyExposure = (seats: number, view: AdminWorkspaceAlwaysOn) =>
  seats * view.estimated_monthly_credits_per_seat;

export function workspaceAlwaysOnForm(state: WorkspaceAlwaysOnState, busy: boolean) {
  const max = state.view?.always_on_max ?? 1000;
  const text = state.limit.trim();
  const value = /^\d+$/.test(text) ? Number(text) : Number.NaN;
  const valid = Number.isInteger(value) && value >= 0 && value <= max;
  const saved = state.view?.always_on_limit ?? 0;
  return {
    canReview: !busy && valid && value !== saved,
    limit: valid ? value : undefined,
    max,
    saved,
    valid,
  };
}

const errorMessages: Record<string, () => string> = {
  invalid_expected_revision: messages.admin_org_sandboxes_error_revision,
  invalid_limit: messages.admin_org_sandboxes_error_limit,
  revision_conflict: messages.admin_org_sandboxes_error_revision,
  sandboxes_unavailable: messages.admin_org_sandboxes_error_unavailable,
};

const namedError = (error: unknown) =>
  error instanceof AdminApiError && error.code
    ? errorMessages[error.code]?.()
    : undefined;

const releaseNamedError = (error: unknown) =>
  error instanceof AdminApiError && error.code === "not_found"
    ? messages.admin_org_sandboxes_error_not_found()
    : namedError(error);

const isRevisionConflict = (error: unknown) =>
  error instanceof AdminApiError && error.code === "revision_conflict";

export const makeWorkspaceAlwaysOnModel = (userId: string) =>
  Effect.gen(function* () {
    const api = yield* AdminApi;
    const failures = yield* makeFailures;
    const confirmation = yield* makeConfirmation;
    const loading = yield* FiberHandle.make();
    const state = yield* SubscriptionRef.make<WorkspaceAlwaysOnState>({
      editing: false,
      limit: "0",
      loadError: undefined,
      notice: undefined,
      view: undefined,
    });
    const update = (
      change: (current: WorkspaceAlwaysOnState) => WorkspaceAlwaysOnState
    ) => SubscriptionRef.update(state, change);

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

    const load = Effect.suspend(() =>
      api.getUserWorkspaceAlwaysOn(userId).pipe(
        Effect.matchEffect({
          onFailure: (error) =>
            // Hide silently if the server reports 404 (e.g. user/workspace not found).
            error instanceof AdminApiError && error.status === 404
              ? update((current) => ({
                  ...current,
                  loadError: undefined,
                  view: undefined,
                }))
              : failures
                  .read(error, messages.admin_org_sandboxes_load_failed())
                  .pipe(
                    Effect.flatMap((message) =>
                      message
                        ? update((current) => ({ ...current, loadError: message }))
                        : Effect.void
                    )
                  ),
          onSuccess: (loaded) =>
            update((current) => ({
              ...current,
              limit: current.editing ? current.limit : String(loaded.always_on_limit),
              loadError: undefined,
              view: loaded,
            })),
        })
      )
    );
    const reload = FiberHandle.run(loading, load).pipe(Effect.asVoid);
    yield* reload;

    const refused =
      (
        command: string,
        prefix: string,
        named: (error: unknown) => string | undefined = namedError
      ) =>
      (error: AdminRequestError) =>
        Effect.gen(function* () {
          if (!retriesWithSameKey(error))
            yield* confirmation.rekey(yield* rotate(command, prefix));
          const message = yield* failures.command(error);
          return yield* Effect.fail(named(error) ?? message);
        });

    const stale = (command: string) =>
      Effect.gen(function* () {
        keys.delete(command);
        yield* update((current) => ({
          ...current,
          editing: false,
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
          editing: false,
          notice: { message, tone: "success" },
        }));
        yield* reload;
      });

    const model: WorkspaceAlwaysOnModel = {
      state,
      confirmation,
      reload,
      edit: update((current) => ({
        ...current,
        editing: true,
        limit: current.view ? String(current.view.always_on_limit) : current.limit,
      })),
      setLimit: (limit) => update((current) => ({ ...current, limit })),
      cancelEdit: update((current) => ({
        ...current,
        editing: false,
        limit: current.view ? String(current.view.always_on_limit) : "0",
      })),
      dismissNotice: update((current) => ({ ...current, notice: undefined })),
      review: Effect.gen(function* () {
        const current = yield* SubscriptionRef.get(state);
        const busy = (yield* SubscriptionRef.get(confirmation.state))?.busy ?? false;
        const { canReview, limit } = workspaceAlwaysOnForm(current, busy);
        const view = current.view;
        if (!view || !current.editing || !canReview || limit === undefined) return;

        const command = `always-on:${limit}:${view.always_on_revision}`;
        const prefix = "set-workspace-always-on-limit";
        const expected = workspaceAlwaysOnConfirmation(userId, limit);

        yield* confirmation.open({
          changes: [
            {
              label: messages.admin_org_sandboxes_seats(),
              before: formatCount(view.always_on_limit),
              after: formatCount(limit),
            },
            {
              label: messages.admin_org_sandboxes_exposure(),
              before: formatCreditsUsd(
                workspaceMonthlyExposure(view.always_on_limit, view)
              ),
              after: formatCreditsUsd(workspaceMonthlyExposure(limit, view)),
            },
          ],
          key: yield* keyFor(command, prefix),
          keyPrefix: prefix,
          run: (key, reason) =>
            api
              .setUserWorkspaceAlwaysOnLimit(userId, {
                confirmation: expected,
                expectedRevision: view.always_on_revision,
                idempotencyKey: key,
                limit,
                reason,
              })
              .pipe(
                Effect.flatMap((applied) =>
                  done(
                    command,
                    messages.admin_org_sandboxes_seats_set({
                      limit: formatCount(applied.always_on_limit),
                    })
                  )
                ),
                Effect.catch((error) =>
                  isRevisionConflict(error)
                    ? stale(command)
                    : refused(command, prefix)(error)
                )
              ),
          title: messages.admin_org_sandboxes_seats_title(),
        });
      }),
      reviewRelease: (workloadId) =>
        Effect.gen(function* () {
          const current = yield* SubscriptionRef.get(state);
          const view = current.view;
          const sandbox = view?.workloads.find((w) => w.workload_id === workloadId);
          if (!view || !sandbox) return;

          const command = `release:${workloadId}`;
          const prefix = "release-workspace-always-on";
          const expected = workspaceReleaseConfirmation(workloadId);

          yield* confirmation.open({
            changes: [
              {
                label: messages.admin_org_sandboxes_release_change(),
                before: formatIso(sandbox.keepalive_until),
                after: messages.admin_org_sandboxes_release_after(),
              },
            ],
            destructive: true,
            explanation: messages.admin_org_sandboxes_release_explanation(),
            key: yield* keyFor(command, prefix),
            keyPrefix: prefix,
            run: (key, reason) =>
              api
                .releaseUserWorkspaceAlwaysOn(userId, workloadId, {
                  confirmation: expected,
                  idempotencyKey: key,
                  reason,
                })
                .pipe(
                  Effect.flatMap((applied) =>
                    done(
                      command,
                      applied.released === 0
                        ? messages.admin_org_sandboxes_released_none()
                        : messages.admin_org_sandboxes_released({
                            count: applied.released,
                          })
                    )
                  ),
                  Effect.catch(refused(command, prefix, releaseNamedError))
                ),
            title: messages.admin_org_sandboxes_release_title(),
          });
        }),
    };

    return model;
  });
