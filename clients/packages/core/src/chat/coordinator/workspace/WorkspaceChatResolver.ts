import type { ChatWorkspaceResolution } from "@comma/chat-contract";
import { Effect, type Exit, Fiber } from "effect";
import { CommaApiError, WorkspaceProvisioningError } from "../../api";
import type { ChatEnv } from "../../env";
import {
  StaleChatSessionError,
  type ChatSessionBoundary,
} from "../entries/sessionBoundary";

/**
 * Resolves the workspace's group chat once per session boundary, sharing a
 * resolution under way between callers. A reset cancels every resolution.
 */
export class WorkspaceChatResolver {
  readonly #openBoundary: () => ChatSessionBoundary;
  readonly #env: ChatEnv;
  readonly #activeWorkspaceId: (() => string | null | undefined) | undefined;
  #sessionEpoch = 0;
  #resolved: { key: string; value: ChatWorkspaceResolution } | undefined;
  #resolving:
    | {
        key: string;
        fiber: Fiber.Fiber<Exit.Exit<ChatWorkspaceResolution, Error>>;
        workspaceId?: string;
      }
    | undefined;

  constructor(
    openBoundary: () => ChatSessionBoundary,
    env: ChatEnv,
    activeWorkspaceId?: () => string | null | undefined
  ) {
    this.#openBoundary = openBoundary;
    this.#env = env;
    this.#activeWorkspaceId = activeWorkspaceId;
  }

  /** The default workspace's chat, or with `workspaceId` that workspace's (hidden when this account has no such). */
  resolve(workspaceId?: string): Effect.Effect<ChatWorkspaceResolution, Error> {
    return Effect.suspend(() => {
      const opened = this.#openBoundary();
      opened.assertCurrent();
      const active = workspaceId ? undefined : this.#activeWorkspaceId?.();
      // A previously selected workspace disappeared and the workspace list is now empty:
      // never fall back to bootstrapping a personal workspace.
      if (!workspaceId && active === null) {
        return Effect.succeed({ status: "hidden" } as const);
      }
      const effectiveWorkspaceId = workspaceId || active || undefined;
      const explicit = Boolean(workspaceId);
      const boundary = {
        ...opened,
        key: `${opened.key}\u0000${effectiveWorkspaceId ? `ws:${effectiveWorkspaceId}` : "auto"}`,
      };
      if (
        this.#resolved?.key === boundary.key &&
        this.#resolved.value.status === "ready" &&
        (!effectiveWorkspaceId ||
          this.#resolved.value.workspaceId === effectiveWorkspaceId)
      ) {
        boundary.assertCurrent();
        return Effect.succeed(this.#resolved.value);
      }
      if (this.#resolving?.key === boundary.key) {
        if (!explicit && !effectiveWorkspaceId) {
          return this.#reconcileAuto(opened, this.#resolving, false, undefined);
        }
        return Fiber.join(this.#resolving.fiber).pipe(Effect.flatten);
      }
      if (
        !explicit &&
        effectiveWorkspaceId &&
        this.#resolving?.key === `${opened.key}\u0000auto`
      ) {
        return this.#reconcileAuto(
          opened,
          this.#resolving,
          explicit,
          effectiveWorkspaceId
        );
      }
      if (!explicit && !effectiveWorkspaceId) {
        const autoResolving = this.#forkResolve(boundary, undefined, false);
        return this.#reconcileAuto(opened, autoResolving, false, undefined);
      }
      return this.#startResolve(boundary, effectiveWorkspaceId, explicit);
    });
  }

  #forkResolve(
    boundary: ChatSessionBoundary,
    effectiveWorkspaceId: string | undefined,
    explicit: boolean
  ) {
    // One resolution for every caller: it runs on its own, and is let go once it ends. Its failure (offline, a
    // session that changed) is its callers' answer, not a bug of the core's.
    const resolving: {
      key: string;
      fiber: Fiber.Fiber<Exit.Exit<ChatWorkspaceResolution, Error>>;
      workspaceId?: string;
    } = {
      key: boundary.key,
      fiber: null as unknown as Fiber.Fiber<Exit.Exit<ChatWorkspaceResolution, Error>>,
    };
    resolving.fiber = this.#env.runner.fork(
      Effect.exit(
        this.#resolve(
          this.#sessionEpoch,
          boundary,
          effectiveWorkspaceId,
          explicit,
          resolving
        )
      ).pipe(
        Effect.ensuring(
          Effect.sync(() => {
            if (this.#resolving === resolving) this.#resolving = undefined;
          })
        )
      )
    );
    this.#resolving = resolving;
    return resolving;
  }

  #reconcileAuto(
    opened: ChatSessionBoundary,
    autoResolving: {
      key: string;
      fiber: Fiber.Fiber<Exit.Exit<ChatWorkspaceResolution, Error>>;
      workspaceId?: string;
    },
    explicit: boolean,
    requestedWorkspaceId: string | undefined
  ): Effect.Effect<ChatWorkspaceResolution, Error> {
    const fallbackTarget = (): string | null | undefined => {
      if (explicit) return requestedWorkspaceId;
      const current = this.#activeWorkspaceId?.();
      if (current === null) return null;
      return current ?? requestedWorkspaceId;
    };
    const resolveTarget = (target: string) =>
      this.#startResolve(
        { ...opened, key: `${opened.key}\u0000ws:${target}` },
        target,
        explicit
      );
    return Fiber.join(autoResolving.fiber).pipe(
      Effect.flatten,
      Effect.matchEffect({
        onSuccess: (joined) => {
          const target = fallbackTarget();
          if (target === null) return Effect.succeed({ status: "hidden" } as const);
          if (!target) return Effect.succeed(joined);
          if (joined.status === "unauthorized") return Effect.succeed(joined);
          if (
            (joined.status === "ready" || joined.status === "provisioning") &&
            joined.workspaceId === target
          ) {
            return Effect.succeed(joined);
          }
          if (joined.status === "hidden" && autoResolving.workspaceId === target) {
            return Effect.succeed(joined);
          }
          return resolveTarget(target);
        },
        onFailure: (error) => {
          if (error instanceof StaleChatSessionError || !opened.isCurrent()) {
            return Effect.fail(error);
          }
          const target = fallbackTarget();
          if (target === null) return Effect.succeed({ status: "hidden" } as const);
          if (target && autoResolving.workspaceId !== target) {
            return resolveTarget(target);
          }
          return Effect.fail(error);
        },
      })
    );
  }

  #startResolve(
    boundary: ChatSessionBoundary,
    effectiveWorkspaceId: string | undefined,
    explicit: boolean
  ): Effect.Effect<ChatWorkspaceResolution, Error> {
    return Effect.suspend(() => {
      boundary.assertCurrent();
      if (this.#resolving?.key === boundary.key) {
        return Fiber.join(this.#resolving.fiber).pipe(Effect.flatten);
      }
      const resolving = this.#forkResolve(boundary, effectiveWorkspaceId, explicit);
      return Fiber.join(resolving.fiber).pipe(Effect.flatten);
    });
  }

  reset() {
    this.#sessionEpoch += 1;
    this.#resolved = undefined;
    this.#resolving = undefined;
  }

  #resolve(
    sessionEpoch: number,
    boundary: ChatSessionBoundary,
    workspaceId: string | undefined,
    _explicit: boolean,
    resolving: { workspaceId?: string }
  ): Effect.Effect<ChatWorkspaceResolution, Error> {
    return Effect.gen({ self: this }, function* () {
      boundary.assertCurrent();
      const api = boundary.api;
      if (workspaceId) {
        resolving.workspaceId = workspaceId;
        const workspace = (yield* api.listWorkspaces).find(
          (candidate) => candidate.id === workspaceId
        );
        this.#assertCurrentSession(sessionEpoch, boundary);
        // Never fall back to bootstrapping a personal workspace when a target workspaceId was requested or selected.
        if (!workspace) return { status: "hidden" } as const;
        return yield* this.#ready(sessionEpoch, boundary, workspace, workspaceId);
      }
      const bootstrap = yield* api.bootstrapWorkspace;
      this.#assertCurrentSession(sessionEpoch, boundary);
      resolving.workspaceId = bootstrap.workspace.id;

      if (bootstrap.status === "provisioning") {
        const result: ChatWorkspaceResolution = {
          groupId: bootstrap.workspace.group_id,
          retryAfterSeconds: bootstrap.retry_after_seconds,
          status: "provisioning",
          workspaceId: bootstrap.workspace.id,
        };
        boundary.assertCurrent();
        return result;
      }

      return yield* this.#ready(sessionEpoch, boundary, bootstrap.workspace, undefined);
    }).pipe(
      Effect.catch((error: Error) =>
        Effect.suspend((): Effect.Effect<ChatWorkspaceResolution, Error> => {
          this.#assertCurrentSession(sessionEpoch, boundary);
          if (error instanceof CommaApiError && error.status === 401)
            return Effect.succeed({ status: "unauthorized" });
          if (
            error instanceof CommaApiError &&
            (error.status === 403 || error.status === 404)
          )
            return Effect.succeed({ status: "hidden" });
          return Effect.fail(error);
        })
      )
    );
  }

  /** The workspace's group chat, made when there is none yet. */
  #ready(
    sessionEpoch: number,
    boundary: ChatSessionBoundary,
    workspace: { id: string; group_id: string },
    expectedWorkspaceId: string | undefined
  ): Effect.Effect<ChatWorkspaceResolution, Error> {
    return boundary.api.ensureGroupChat(workspace.group_id).pipe(
      Effect.map((conversation) => {
        this.#assertCurrentSession(sessionEpoch, boundary);
        const resolution: ChatWorkspaceResolution = {
          conversationId: conversation.id,
          ...(conversation.created_at === undefined
            ? {}
            : { createdAt: conversation.created_at }),
          groupId: workspace.group_id,
          status: "ready",
          ...(conversation.updated_at === undefined
            ? {}
            : { updatedAt: conversation.updated_at }),
          workspaceId: workspace.id,
        };
        if (!expectedWorkspaceId || resolution.workspaceId === expectedWorkspaceId) {
          this.#resolved = { key: boundary.key, value: resolution };
        }
        boundary.assertCurrent();
        return resolution;
      }),
      // A workspace still being set up (a new team workspace) has no chat yet: wait and ask again.
      Effect.catchIf(
        (error): error is WorkspaceProvisioningError =>
          error instanceof WorkspaceProvisioningError,
        (error) =>
          Effect.sync((): ChatWorkspaceResolution => {
            this.#assertCurrentSession(sessionEpoch, boundary);
            return {
              groupId: workspace.group_id,
              retryAfterSeconds: error.retryAfterSeconds,
              status: "provisioning",
              workspaceId: workspace.id,
            };
          })
      )
    );
  }

  #assertCurrentSession(sessionEpoch: number, boundary: ChatSessionBoundary) {
    boundary.assertCurrent();
    if (sessionEpoch !== this.#sessionEpoch) {
      throw new StaleChatSessionError();
    }
  }
}
