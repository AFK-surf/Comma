import { after, cancel, type ChatEnv } from "../env";
import {
  chatSurfaceProjectionLimit,
  type ChatCommandReceipt,
  type ChatLeasedTarget,
  type ChatReleaseInput,
  type ChatRetainInput,
  type ChatThreadScope,
} from "@comma/chat-contract";
import type { ChatEntries } from "./entries/ChatEntries";
import {
  chatKey,
  type ChatEntry,
  type SurfaceProjectionState,
} from "./entries/chatEntry";
import type { ChatPublisher } from "./entries/ChatPublisher";
import { isSameLiveBoundary } from "./entries/sessionBoundary";
import type { ChatCoordinatorOptions } from "./hostContract";

const DEFAULT_RELEASE_DELAY_MS = 30_000;

/**
 * Each surface's hold on an entry: the lease that keeps it retained until a
 * delay after the last release, and the surface's presentation projection.
 */
export class SurfaceLeases {
  readonly #entries: ChatEntries;
  readonly #publisher: ChatPublisher;
  readonly #releaseDelayMs: number;
  readonly #env: ChatEnv;
  readonly #activeWorkspaceId: (() => string | null | undefined) | undefined;
  #surfaceProjectionUseSequence = 0;

  constructor(
    entries: ChatEntries,
    {
      activeWorkspaceId,
      env,
      releaseDelayMs = DEFAULT_RELEASE_DELAY_MS,
    }: Pick<ChatCoordinatorOptions, "activeWorkspaceId" | "env" | "releaseDelayMs">
  ) {
    this.#entries = entries;
    this.#publisher = entries.publisher;
    this.#releaseDelayMs = releaseDelayMs;
    this.#env = env;
    this.#activeWorkspaceId = activeWorkspaceId;
  }

  retain(input: ChatRetainInput): ChatCommandReceipt {
    const entry = this.#entries.ensure(input, input.scope);
    entry.boundary.assertCurrent();
    if (entry.releaseTimer) {
      cancel(this.#env, entry.releaseTimer);
      entry.releaseTimer = undefined;
    }
    entry.subscribers.set(input.subscriberId, input.leaseId);
    entry.subscriberScopes.set(input.subscriberId, input.scope);
    this.#syncMessageScope(entry);

    const surfaceProjection = entry.surfaceProjections.get(input.subscriberId);
    if (surfaceProjection) {
      surfaceProjection.lastUsed = ++this.#surfaceProjectionUseSequence;
    }
    entry.channel.start();
    this.#entries.touch(entry);
    entry.boundary.assertCurrent();
    // The retain receipt carries the entry's draft epoch: every admitted
    // sender observes an epoch before it can possibly send, which is what
    // lets the send fence be unconditional.
    return this.#publisher.receipt(entry);
  }

  release(input: ChatReleaseInput): ChatCommandReceipt {
    const boundary = this.#entries.openBoundary();
    boundary.assertCurrent();
    const key = chatKey(input);
    const entry = this.#entries.get(key);
    if (!entry) {
      boundary.assertCurrent();
      return this.#publisher.receipt();
    }

    if (!isSameLiveBoundary(entry.boundary, boundary)) {
      this.#entries.quarantine(key, entry);
      boundary.assertCurrent();
      return this.#publisher.receipt();
    }
    if (entry.subscribers.get(input.subscriberId) !== input.leaseId) {
      entry.boundary.assertCurrent();
      return this.#publisher.receipt();
    }

    entry.subscribers.delete(input.subscriberId);
    entry.subscriberScopes.delete(input.subscriberId);
    this.#syncMessageScope(entry);
    const sendIntent = entry.activeSendIntent;
    if (
      sendIntent?.leaseId === input.leaseId &&
      sendIntent.subscriberId === input.subscriberId
    ) {
      entry.activeSendIntent = undefined;
    }
    this.#entries.touch(entry);
    if (entry.subscribers.size === 0 && !entry.releaseTimer) {
      const activeWs = this.#activeWorkspaceId?.();
      if (activeWs !== undefined && entry.workspaceId !== activeWs) {
        this.#entries.dispose(key, entry);
        this.#publisher.publish();
      } else {
        entry.releaseTimer = after(this.#env, this.#releaseDelayMs, () => {
          const current = this.#entries.get(key);
          if (!current || current.subscribers.size > 0) {
            return;
          }
          if (!current.boundary.isCurrent()) {
            this.#entries.quarantine(key, current);
            return;
          }
          this.#entries.dispose(key, current);
          this.#publisher.publish();
        });
      }
    }
    entry.boundary.assertCurrent();
    return this.#publisher.receipt();
  }

  /** Immediately disposes idle (zero-subscriber) entries belonging to `workspaceId` instead of waiting 30s. */
  disposeWorkspaceIdle(workspaceId: string): void {
    const toDispose: Array<{ key: string; entry: ReturnType<ChatEntries["get"]> }> = [];
    for (const entry of this.#entries.values()) {
      if (entry.workspaceId !== workspaceId || entry.subscribers.size > 0) continue;
      toDispose.push({ key: entry.key, entry });
    }
    if (toDispose.length === 0) return;
    for (const { key, entry } of toDispose) {
      if (!entry) continue;
      if (entry.releaseTimer) {
        cancel(this.#env, entry.releaseTimer);
        entry.releaseTimer = undefined;
      }
      this.#entries.dispose(key, entry);
    }
    this.#publisher.publish();
  }

  clearPresentation(input: ChatLeasedTarget): ChatCommandReceipt {
    const entry = this.#entries.required(input);
    const current = entry.surfaceProjections.get(input.subscriberId);
    if (!current && entry.surfaceProjections.size >= chatSurfaceProjectionLimit) {
      const oldest = [...entry.surfaceProjections.entries()].reduce<
        [string, SurfaceProjectionState] | undefined
      >((candidate, item) => {
        if (entry.subscribers.has(item[0])) {
          return candidate;
        }
        if (!candidate || item[1].lastUsed < candidate[1].lastUsed) {
          return item;
        }
        return candidate;
      }, undefined);
      if (!oldest) {
        throw new Error(
          `Chat surface projection limit (${chatSurfaceProjectionLimit}) reached.`
        );
      }
      entry.surfaceProjections.delete(oldest[0]);
    }

    const observation = entry.channel.getObservationState();
    entry.surfaceProjections.set(input.subscriberId, {
      generation: (current?.generation ?? 0) + 1,
      lastUsed: ++this.#surfaceProjectionUseSequence,
      minVisibleObservationSequence: observation.currentObservationSequence + 1,
    });
    this.#entries.touch(entry);
    entry.boundary.assertCurrent();
    return this.#publisher.receipt();
  }

  #syncMessageScope(entry: ChatEntry): void {
    if (entry.subscribers.size === 0) return;
    let hasExplicitAll = false;
    let hasExplicitMain = false;
    for (const subscriberId of entry.subscribers.keys()) {
      const scope = entry.subscriberScopes.get(subscriberId);
      if (scope === "all") hasExplicitAll = true;
      else if (scope === "main") hasExplicitMain = true;
    }
    const nextScope: ChatThreadScope | undefined = hasExplicitAll
      ? "all"
      : hasExplicitMain
        ? "main"
        : undefined;
    entry.channel.setMessageScope(nextScope);
  }
}
