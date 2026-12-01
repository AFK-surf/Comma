import { getWorkspaceCapabilities } from "./workspace-capabilities.ts";
// Location sharing: whether this device sends its position with each message the person sends, so the Agent knows
// where they are without asking. Kept per workspace in the account database on this device (`location:share:<id>`),
// so Personal and Team workspaces decide independently (Team workspaces default to off and never inherit the legacy
// account-wide `location:share` flag).
//
// - The phone reads its position while the app is in front and sharing is on, and gives each reading to the core
//   (`locationSharing.report`). It gives `null` when the app leaves the front, so a position never outlives the time
//   the phone could follow the person.
// - The core keeps only the newest reading, in memory. Each message sent while one is held carries it as
//   `client_location` only when the target workspace has sharing on; turning sharing off, switching to a workspace
//   with sharing off, or switching accounts forgets it at once.
import { CoreError, type Value } from "@comma/core-kernel";
import { DateTime, Effect } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
import type { Workspace } from "./comma/schemas.ts";
import type { LocationSharingValue } from "./contract.ts";
import type { Ctx } from "./ctx.ts";
import { ACTIVE_WORKSPACE_META, type Workspaces } from "./workspaces.ts";

const LEGACY_SHARE = "location:share";
const shareKey = (workspaceId: string) => `location:share:${workspaceId}`;

/** A position as a message carries it to the server. */
export interface ClientLocation {
  latitude: number;
  longitude: number;
  /** Metres, as the phone reported it. */
  accuracy_m?: number;
  /** When the phone read it, ISO 8601. */
  read_at: string;
}

const reportSchema = z.object({
  position: z
    .object({
      latitude: z.number().min(-90).max(90),
      longitude: z.number().min(-180).max(180),
      accuracy: z.number().nonnegative().finite().nullish(),
      /** Epoch ms. */
      readAt: z.number().int().positive(),
    })
    .nullable(),
});

export class LocationSharing {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #listeners = new Set<() => void>();
  #position: ClientLocation | null = null;
  #accountKey: string | null = null;
  #activeWorkspaceId: string | null = null;

  constructor(ctx: Ctx, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    const { kernel } = ctx;
    kernel.source("locationSharing", {
      // Nothing to follow: the value changes only by this device's own calls or workspace switches.
      start: () => undefined,
      stop: () => undefined,
      compute: (topic): Value => {
        const prefer = typeof topic.workspace === "string" ? topic.workspace : "";
        return {
          ok: { enabled: this.#enabled(prefer) } satisfies LocationSharingValue,
        };
      },
    });
    // Another account starts with nothing of this one's.
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#activeWorkspaceId = null;
      this.#position = null;
      this.#invalidate();
    });
    // Switching workspaces or updating the workspace list re-evaluates sharing per workspace.
    workspaces.onChange(() => {
      const account = ctx.session.current();
      const nextWorkspaceId = account
        ? (this.#workspaces.resolveForAccount(account, "")?.id ?? null)
        : null;
      if (nextWorkspaceId !== this.#activeWorkspaceId) {
        this.#activeWorkspaceId = nextWorkspaceId;
        if (!this.#enabled()) this.#position = null;
      } else if (!this.#enabled()) {
        this.#position = null;
      }
      this.#invalidate();
    });
    kernel.calls({
      "locationSharing.set": {
        doing: true,
        run: (p) =>
          Effect.suspend(() => {
            const raw = p as { enabled?: unknown; workspace?: unknown } | null;
            const enabled = raw?.enabled;
            if (typeof enabled !== "boolean")
              return Effect.fail(CoreError.invalid("enabled is a boolean"));
            const requestedWorkspace = raw?.workspace;
            if (
              requestedWorkspace !== undefined &&
              (typeof requestedWorkspace !== "string" ||
                requestedWorkspace === "" ||
                requestedWorkspace.length > 256)
            )
              return Effect.fail(CoreError.invalid("workspace is a string"));
            const account = ctx.session.current();
            if (!account)
              return Effect.fail(CoreError.invalid("no account is signed in"));
            const target = this.#workspaces.resolveForAccount(
              account,
              requestedWorkspace ?? ""
            );
            if (requestedWorkspace) {
              account.setMeta(shareKey(target?.id ?? requestedWorkspace), enabled);
            } else if (target) {
              account.setMeta(shareKey(target.id), enabled);
            } else {
              const savedId = account.meta<string>(ACTIVE_WORKSPACE_META);
              if (savedId) account.setMeta(shareKey(savedId), enabled);
              else account.setMeta(LEGACY_SHARE, enabled);
            }
            if (!this.#enabled()) this.#position = null;
            this.#invalidate();
            return Effect.succeed(null);
          }),
      },
      "locationSharing.report": {
        run: (p) =>
          Effect.suspend(() => {
            const input = reportSchema.safeParse(p);
            if (!input.success)
              return Effect.fail(CoreError.invalid("position is not a position"));
            const position = input.data.position;
            this.#position =
              position && this.#enabled()
                ? {
                    latitude: position.latitude,
                    longitude: position.longitude,
                    ...(position.accuracy != null
                      ? { accuracy_m: position.accuracy }
                      : {}),
                    read_at: DateTime.formatIso(DateTime.makeUnsafe(position.readAt)),
                  }
                : null;
            return Effect.succeed(null);
          }),
      },
    });
  }

  onChange(listener: () => void): void {
    this.#listeners.add(listener);
  }

  /**
   * Whether location sharing is enabled for the workspace owning `groupId`.
   * Fail-closed when the workspace list is loaded and `groupId` belongs to a
   * workspace whose sharing is off (including Team workspaces by default).
   */
  isEnabledForGroup(groupId: string): boolean {
    const account = this.#ctx.session.current();
    if (!account) return false;
    const list = this.#workspaces.list(account);
    if (list) {
      const ws = list.find((w) => w.group_id === groupId);
      if (ws) return this.#enabledFor(account, ws);
      return false;
    }
    return this.#enabled();
  }

  /**
   * The position a message sent to `groupId` carries, if sharing is enabled for that
   * workspace and the device gave a reading. Fail-closed for unknown or team workspaces
   * that have not explicitly enabled location sharing.
   */
  current(groupId?: string): ClientLocation | undefined {
    const account = this.#ctx.session.current();
    if (!account) return undefined;
    if (groupId) {
      return this.isEnabledForGroup(groupId)
        ? (this.#position ?? undefined)
        : undefined;
    }
    return this.#enabled() ? (this.#position ?? undefined) : undefined;
  }

  #enabledFor(account: Account, workspace: Workspace): boolean {
    const explicit = account.meta<boolean>(shareKey(workspace.id));
    if (typeof explicit === "boolean") return explicit;
    // Team and guest workspaces default to off and never inherit the legacy account-wide switch.
    if (!getWorkspaceCapabilities(workspace).has("inheritLocationSharing"))
      return false;
    return account.meta<boolean>(LEGACY_SHARE) === true;
  }

  #enabled(prefer = ""): boolean {
    const account = this.#ctx.session.current();
    if (!account) return false;
    const workspace = this.#workspaces.resolveForAccount(account, prefer);
    if (workspace) return this.#enabledFor(account, workspace);
    if (prefer) return account.meta<boolean>(shareKey(prefer)) === true;
    const savedId = account.meta<string>(ACTIVE_WORKSPACE_META);
    if (savedId) {
      const explicit = account.meta<boolean>(shareKey(savedId));
      if (typeof explicit === "boolean") return explicit;
    }
    return account.meta<boolean>(LEGACY_SHARE) === true;
  }

  #invalidate(): void {
    const { store } = this.#ctx.kernel;
    for (const topic of store.liveTopics())
      if (topic.topic === "locationSharing") store.invalidate(topic);
    for (const listener of this.#listeners) listener();
  }
}
