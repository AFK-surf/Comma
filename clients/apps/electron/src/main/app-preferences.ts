import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import {
  appPreferencesSchema,
  commaClientSettingsSchema,
  defaultAppPreferences,
  defaultCommaClientSettings,
  mergeProactivitySettings,
  defaultOpenCommaShortcut,
  retiredCommaClientSettings,
  withoutRetiredAppPreferences,
  type AppPreferences,
  type AppPreferencesPatch,
  type CommaClientSettings,
  type KeepAwakeWhenLidClosedStatus,
  type GlobalShortcutBinding,
  type SystemNotificationsStatus,
  type SystemPermissionStatus,
} from "@comma/native-bridge";
import { realMainClock, type MainClock } from "./clock";
import type { LaunchAtLoginReadback } from "./launch-at-login";
import {
  systemPermissionStatus,
  type SystemPermissionAuthorizer,
} from "./system-permission-authorization";

/**
 * Reading the login item is a synchronous query to macOS on Main's thread
 * (6-18 ms), and every window open and preference update reads the state. So
 * an ordinary read reuses a readback younger than this. Settings reads it
 * fresh when it opens or regains focus, and a launch-at-login change reads it
 * before it applies.
 */
const LAUNCH_AT_LOGIN_READBACK_MAX_AGE_MS = 30_000;

export interface AppPreferencesPlatform {
  setOpenCommaShortcut?(shortcut: GlobalShortcutBinding): void;
  setPointToAskShortcut?(
    shortcut: GlobalShortcutBinding,
    options?: { allowUnavailable?: boolean }
  ): AppPreferences["pointToAskShortcutStatus"] | void;
  restorePointToAskShortcut?(
    shortcut: GlobalShortcutBinding,
    status: AppPreferences["pointToAskShortcutStatus"]
  ): void;
  setQuickControlComputerShortcut?(
    shortcut: GlobalShortcutBinding,
    options?: { allowUnavailable?: boolean }
  ): AppPreferences["quickControlComputerShortcutStatus"] | void;
  restoreQuickControlComputerShortcut?(
    shortcut: GlobalShortcutBinding,
    status: AppPreferences["quickControlComputerShortcutStatus"]
  ): void;
  /**
   * Holds the global shortcut that opens Quick Chat, or none; throws when the
   * OS refuses it. A double tap is the helper's and holds nothing here.
   */
  setQuickChatShortcut?(shortcut: GlobalShortcutBinding): void;
  /** macOS: whether the sleep guard daemon may run, as Login Items shows it. */
  getKeepAwakeWhenLidClosedStatus?(): KeepAwakeWhenLidClosedStatus;
  /**
   * Holds or releases the Mac's lid-closed wakefulness and resolves the
   * daemon's status. Turning on holds only an approved daemon; otherwise it
   * resolves the status that still needs the user.
   */
  setKeepAwakeWhenLidClosed?(
    enabled: boolean,
    options?: { atLaunch?: boolean }
  ): Promise<KeepAwakeWhenLidClosedStatus | void> | KeepAwakeWhenLidClosedStatus | void;
  /** macOS: opens Login Items, where the user allows the sleep guard daemon. */
  openLoginItemsSettings?(): { opened: boolean };
  /** Quits through the app's ordinary shutdown and starts it again. */
  relaunch?(): void;
  /**
   * Asks the OS to let Comma notify and resolves once it has answered. macOS
   * prompts only while it has not asked the user about Comma yet.
   */
  authorizeSystemNotifications(): Promise<boolean> | boolean;
  /** macOS: Comma's location authorization (`system-permission-authorization.ts`). */
  locationAuthorization?: SystemPermissionAuthorizer;
  /** macOS: Comma's microphone authorization, read and asked the same way. */
  microphoneAuthorization?: SystemPermissionAuthorizer;
  getLaunchAtLogin(): LaunchAtLoginReadback;
  getSystemNotificationsStatus():
    | Promise<SystemNotificationsStatus>
    | SystemNotificationsStatus;
  setLaunchAtLogin(
    enabled: boolean
  ): Promise<LaunchAtLoginReadback> | LaunchAtLoginReadback;
  setShowInDock(enabled: boolean): Promise<void> | void;
  setShowInMenuBar(enabled: boolean): Promise<void> | void;
}

export class AppPreferencesService {
  readonly #clock: MainClock;
  readonly #filePath: string;
  readonly #onStateChanged: (preferences: AppPreferences) => void;
  readonly #platform: AppPreferencesPlatform;
  #closed = false;
  /** When Main last asked the OS for the login item. */
  #launchAtLoginReadAt: number;
  #mutationInFlight = false;
  #preferences: AppPreferences;
  #pickedFolder: { path: string; at: number } | undefined;

  confirmDocFolder(path: string) {
    this.#pickedFolder = { path, at: this.#clock.now() };
  }
  #updateTail: Promise<void> = Promise.resolve();

  private constructor({
    clock,
    filePath,
    onStateChanged,
    platform,
    preferences,
  }: {
    clock: MainClock;
    filePath: string;
    onStateChanged: (preferences: AppPreferences) => void;
    platform: AppPreferencesPlatform;
    preferences: AppPreferences;
  }) {
    this.#clock = clock;
    this.#filePath = filePath;
    this.#onStateChanged = onStateChanged;
    this.#platform = platform;
    this.#preferences = preferences;
    this.#launchAtLoginReadAt = clock.now();
  }

  static async open({
    clock = realMainClock,
    filePath,
    onStateChanged = () => undefined,
    platform,
  }: {
    /** Main's clock: how old the login-item readback is. */
    clock?: MainClock;
    filePath: string;
    onStateChanged?: (preferences: AppPreferences) => void;
    platform: AppPreferencesPlatform;
  }) {
    const {
      defaultsRevision,
      found,
      preferences: stored,
    } = await readStoredPreferences(filePath);
    const persisted =
      defaultsRevision < currentDefaultsRevision
        ? withCurrentDefaults(stored, defaultsRevision)
        : stored;
    if (defaultsRevision < currentDefaultsRevision || !found) {
      // Saved now, so a shortcut the user sets later is never moved again, and
      // a later launch reads this install's defaults rather than guessing. A
      // failed write repeats this on the next launch, to the same value.
      await writePreferences(filePath, persisted).catch(() => undefined);
    }
    const preferences: AppPreferences = {
      ...withSystemPermissionsReadback(
        withKeepAwakeWhenLidClosedStatusReadback(
          withSystemNotificationsStatusReadback(
            withLaunchAtLoginReadback(persisted, platform.getLaunchAtLogin()),
            await platform.getSystemNotificationsStatus()
          ),
          platform.getKeepAwakeWhenLidClosedStatus?.()
        ),
        await readSystemPermissions(platform)
      ),
      // What this process starts with; Settings compares the saved choice to it.
      ...(persisted.clientSettings
        ? { computerMeshAtLaunch: persisted.clientSettings.computerMesh }
        : {}),
    };
    const service = new AppPreferencesService({
      clock,
      filePath,
      onStateChanged,
      platform,
      preferences,
    });

    await Promise.all([
      platform.setShowInDock(preferences.showInDock),
      platform.setShowInMenuBar(preferences.showInMenuBar),
    ]);
    if (preferences.keepAwakeWhenLidClosed && platform.setKeepAwakeWhenLidClosed) {
      try {
        // A revoked approval keeps the choice: the status readback shows
        // the approval it waits for, and a later approval resumes it.
        service.#preferences = withKeepAwakeWhenLidClosedStatusReadback(
          service.#preferences,
          (await platform.setKeepAwakeWhenLidClosed(true, { atLaunch: true })) ??
            undefined
        );
      } catch {
        // A daemon that refuses must not prevent Comma from starting; the
        // setting shows off until the user turns it on again.
        service.#preferences.keepAwakeWhenLidClosed = false;
      }
    }
    if (platform.setOpenCommaShortcut) {
      try {
        const shortcut = (preferences.clientSettings ?? defaultCommaClientSettings)
          .openCommaShortcut;
        platform.setOpenCommaShortcut(shortcut);
        service.#preferences.openCommaShortcutStatus =
          shortcut === null ? "unset" : "registered";
      } catch {
        // An OS shortcut conflict must not prevent Comma from starting.
        service.#preferences.openCommaShortcutStatus = "unavailable";
      }
    }
    return service;
  }

  state() {
    if (!this.#mutationInFlight && this.#refreshLaunchAtLogin()) {
      this.#onStateChanged(clonePreferences(this.#preferences));
    }
    return clonePreferences(this.#preferences);
  }

  async close() {
    this.#closed = true;
    await this.#updateTail;
  }

  async update(patch: AppPreferencesPatch) {
    const queuedPatch = structuredClone(patch);
    // A launch-at-login change applies against the current OS truth.
    return this.#enqueue(() => this.#update(queuedPatch), {
      freshLaunchAtLogin: queuedPatch.launchAtLogin !== undefined,
    });
  }

  /**
   * Reads the login item from the OS now and publishes a change. Settings
   * shows the login item, so it asks for this when it opens: a change made in
   * System Settings shows there even inside the readback's 30 s.
   */
  async refreshLaunchAtLogin() {
    return this.#enqueue(async () => this.state(), { freshLaunchAtLogin: true });
  }

  /**
   * Reads whether the operating system lets Comma post notifications and
   * publishes the answer. Like the login item this is externally owned truth
   * read back on demand, never persisted, and it only advances the revision
   * when it actually moves.
   */
  async refreshSystemNotificationsStatus() {
    return this.#enqueue(async () =>
      this.#applySystemNotificationsStatus(
        await this.#platform.getSystemNotificationsStatus()
      )
    );
  }

  /**
   * Reads whether macOS lets Comma use location and the microphone and
   * publishes a change. Like notifications, these are granted in System
   * Settings, outside Comma: a renderer state read (window focus) re-reads
   * them. Never persisted.
   */
  async refreshSystemPermissions() {
    return this.#enqueue(async () => {
      const previous = this.#preferences;
      const next = withSystemPermissionsReadback(
        previous,
        await readSystemPermissions(this.#platform)
      );
      if (samePreferenceValues(next, previous)) return this.state();
      this.#preferences = withNextRevision(next, previous);
      const snapshot = this.state();
      this.#onStateChanged(snapshot);
      return snapshot;
    });
  }

  /**
   * Reads whether macOS lets the sleep guard daemon run and publishes the
   * answer. The user allows the daemon in Login Items, outside Comma, so this
   * is where a choice that waited for approval takes effect, and where a
   * revoked approval releases the hold. Like the other readbacks the status
   * is never persisted.
   */
  async refreshKeepAwakeWhenLidClosedStatus() {
    const platform = this.#platform;
    if (!platform.getKeepAwakeWhenLidClosedStatus) return this.state();
    return this.#enqueue(async () => {
      const previous = this.#preferences;
      const status = platform.getKeepAwakeWhenLidClosedStatus!();
      let next = withKeepAwakeWhenLidClosedStatusReadback(previous, status);
      const wasAvailable = previous.keepAwakeWhenLidClosedStatus === "available";
      if (previous.keepAwakeWhenLidClosed && platform.setKeepAwakeWhenLidClosed) {
        if (status === "available" && !wasAvailable) {
          try {
            await platform.setKeepAwakeWhenLidClosed(true, { atLaunch: true });
          } catch {
            // Shows off, as after a refused start; the user can turn it on again.
            next = { ...next, keepAwakeWhenLidClosed: false };
          }
        } else if (status !== "available" && wasAvailable) {
          // launchd stopped the daemon, which restored sleep. Drop the hold
          // so that a later reconnect cannot take it back without approval.
          try {
            await platform.setKeepAwakeWhenLidClosed(false);
          } catch {
            // Nothing is held: the daemon is gone.
          }
        }
      }
      if (samePreferenceValues(next, previous)) return this.state();
      this.#preferences = withNextRevision(next, previous);
      const snapshot = this.state();
      this.#onStateChanged(snapshot);
      return snapshot;
    });
  }

  async setPointToAskShortcutStatus(
    status: AppPreferences["pointToAskShortcutStatus"]
  ) {
    return this.#enqueue(async () => {
      const previous = this.#preferences;
      const next = appPreferencesSchema.parse({
        ...previous,
        pointToAskShortcutStatus: status,
      });
      if (samePreferenceValues(next, previous)) return this.state();
      this.#preferences = withNextRevision(next, previous);
      const snapshot = this.state();
      this.#onStateChanged(snapshot);
      return snapshot;
    });
  }

  async setQuickControlComputerShortcutStatus(
    status: AppPreferences["quickControlComputerShortcutStatus"]
  ) {
    return this.#enqueue(async () => {
      const previous = this.#preferences;
      const next = appPreferencesSchema.parse({
        ...previous,
        quickControlComputerShortcutStatus: status,
      });
      if (samePreferenceValues(next, previous)) return this.state();
      this.#preferences = withNextRevision(next, previous);
      const snapshot = this.state();
      this.#onStateChanged(snapshot);
      return snapshot;
    });
  }

  /**
   * Publishes whether this Mac can run Quick Chat, which Settings offers with
   * its switch and shortcut. Like the readbacks it is never saved.
   */
  async setQuickChatSupported(supported: boolean) {
    return this.#enqueue(async () => {
      const previous = this.#preferences;
      const next = this.#withQuickChatShortcut(
        previous,
        appPreferencesSchema.parse({ ...previous, quickChatSupported: supported })
      );
      if (samePreferenceValues(next, previous)) return this.state();
      this.#preferences = withNextRevision(next, previous);
      const snapshot = this.state();
      this.#onStateChanged(snapshot);
      return snapshot;
    });
  }

  /**
   * Asks the OS to let Comma notify, then reads the answer back and publishes
   * it like any other readback change. A prompt waits on the user, so the
   * question stays outside the mutation queue; only the re-read joins it.
   */
  async requestSystemNotificationsAuthorization() {
    await this.#platform.authorizeSystemNotifications();
    return this.#enqueue(async () => {
      const status = await this.#platform.getSystemNotificationsStatus();
      this.#applySystemNotificationsStatus(status);
      return status;
    });
  }

  async initializeClientSettings(settings: CommaClientSettings) {
    const initialSettings = commaClientSettingsSchema.parse(settings);
    return this.#enqueue(async () =>
      this.#preferences.clientSettings
        ? this.state()
        : await this.#update(
            { clientSettings: initialSettings },
            { initializing: true }
          )
    );
  }

  /**
   * `next` with Quick Chat's global shortcut held when it uses one, runs and
   * is on, and released otherwise. A shortcut the OS refuses shows as
   * unavailable; one the reader just chose throws, so Settings says so.
   */
  #withQuickChatShortcut(
    previous: AppPreferences,
    next: AppPreferences,
    { force = false, chosen = false } = {}
  ): AppPreferences {
    if (!this.#platform.setQuickChatShortcut) return next;
    if (!force && sameQuickChatChord(previous, next)) return next;
    const chord = quickChatChord(next);
    try {
      this.#platform.setQuickChatShortcut(chord);
    } catch (error) {
      if (chosen) throw error;
      return { ...next, quickChatShortcutStatus: "unavailable" };
    }
    return {
      ...next,
      quickChatShortcutStatus: chord === null ? "unset" : "registered",
    };
  }

  #enqueue<Result>(
    task: () => Promise<Result>,
    { freshLaunchAtLogin = false } = {}
  ): Promise<Result> {
    if (this.#closed) {
      return Promise.reject(new Error("Application preferences are closing."));
    }
    const queued = this.#updateTail.then(async () => {
      this.#mutationInFlight = true;
      try {
        if (this.#refreshLaunchAtLogin({ fresh: freshLaunchAtLogin })) {
          this.#onStateChanged(clonePreferences(this.#preferences));
        }
        return await task();
      } finally {
        this.#mutationInFlight = false;
      }
    });
    this.#updateTail = queued.then(
      () => undefined,
      () => undefined
    );
    return queued;
  }

  #applySystemNotificationsStatus(status: SystemNotificationsStatus) {
    const refreshed = withSystemNotificationsStatusReadback(this.#preferences, status);
    if (samePreferenceValues(refreshed, this.#preferences)) return this.state();
    this.#preferences = withNextRevision(refreshed, this.#preferences);
    const snapshot = this.state();
    this.#onStateChanged(snapshot);
    return snapshot;
  }

  /**
   * Re-reads the login item when asked for a fresh read or when the last
   * readback is 30 s old. A login item that waits for approval is read every
   * time: the user approves it in System Settings, and coming back to Comma
   * must show the approval.
   */
  #refreshLaunchAtLogin({ fresh = false } = {}) {
    if (
      !fresh &&
      this.#preferences.launchAtLoginStatus !== "requires-approval" &&
      this.#clock.now() - this.#launchAtLoginReadAt <
        LAUNCH_AT_LOGIN_READBACK_MAX_AGE_MS
    ) {
      return false;
    }
    const readback = this.#platform.getLaunchAtLogin();
    this.#launchAtLoginReadAt = this.#clock.now();
    const refreshed = withLaunchAtLoginReadback(this.#preferences, readback);
    if (samePreferenceValues(refreshed, this.#preferences)) return false;
    this.#preferences = withNextRevision(refreshed, this.#preferences);
    return true;
  }

  async #update(patch: AppPreferencesPatch, { initializing = false } = {}) {
    const previous = this.#preferences;
    const {
      clientSettings: clientSettingsPatch,
      launchAtLogin: requestedLaunchAtLogin,
      ...shellPatch
    } = patch;
    let next = appPreferencesSchema.parse({
      ...previous,
      ...shellPatch,
      ...(clientSettingsPatch
        ? {
            clientSettings: mergeClientSettings(
              previous.clientSettings,
              clientSettingsPatch
            ),
          }
        : {}),
    });
    // A settings update can revoke access, but only the native picker can grant it.
    const roots = clientSettingsPatch?.proactivity?.authorizedDocRoots;
    if (roots) {
      const existing = previous.clientSettings?.proactivity.authorizedDocRoots ?? [];
      const pick = this.#pickedFolder;
      this.#pickedFolder = undefined;
      const confirmed =
        pick && this.#clock.now() - pick.at < 30_000 ? pick.path : undefined;
      if (
        new Set(roots).size !== roots.length ||
        roots.some((root) => root !== confirmed && !existing.includes(root))
      )
        throw new Error("Select draft folders in Settings.");
    }
    const shouldApplyLaunchAtLogin =
      requestedLaunchAtLogin !== undefined &&
      requestedLaunchAtLogin !== launchAtLoginIntent(previous);
    // Turning keep-awake on again while it waits for approval asks the
    // daemon again: that registers one that is not registered yet.
    const shouldApplyKeepAwake =
      patch.keepAwakeWhenLidClosed !== undefined &&
      (patch.keepAwakeWhenLidClosed !== previous.keepAwakeWhenLidClosed ||
        (patch.keepAwakeWhenLidClosed && keepAwakeWhenLidClosedWaiting(previous)));
    if (
      samePreferenceValues(previous, next) &&
      !shouldApplyLaunchAtLogin &&
      !shouldApplyKeepAwake &&
      !(
        clientSettingsPatch?.openCommaShortcut !== undefined &&
        previous.openCommaShortcutStatus === "unavailable"
      ) &&
      !(
        clientSettingsPatch?.pointToAskShortcut !== undefined &&
        previous.pointToAskShortcutStatus === "unavailable"
      ) &&
      !(
        clientSettingsPatch?.quickControlComputerShortcut !== undefined &&
        previous.quickControlComputerShortcutStatus === "unavailable"
      ) &&
      !(
        clientSettingsPatch?.quickChatShortcut !== undefined &&
        previous.quickChatShortcutStatus === "unavailable"
      )
    ) {
      return this.state();
    }

    const applied: Array<() => Promise<void>> = [];
    try {
      if (
        clientSettingsPatch?.openCommaShortcut !== undefined &&
        this.#platform.setOpenCommaShortcut
      ) {
        const oldShortcut = (previous.clientSettings ?? defaultCommaClientSettings)
          .openCommaShortcut;
        const newShortcut = (next.clientSettings ?? defaultCommaClientSettings)
          .openCommaShortcut;
        try {
          this.#platform.setOpenCommaShortcut(newShortcut);
          next.openCommaShortcutStatus = newShortcut === null ? "unset" : "registered";
        } catch (error) {
          if (!initializing) throw error;
          next.openCommaShortcutStatus = "unavailable";
        }
        applied.push(async () =>
          this.#platform.setOpenCommaShortcut!(
            previous.openCommaShortcutStatus === "registered" ? oldShortcut : null
          )
        );
      }
      if (
        clientSettingsPatch?.pointToAskShortcut !== undefined &&
        this.#platform.setPointToAskShortcut
      ) {
        const oldShortcut = (previous.clientSettings ?? defaultCommaClientSettings)
          .pointToAskShortcut;
        const newShortcut = (next.clientSettings ?? defaultCommaClientSettings)
          .pointToAskShortcut;
        let status: AppPreferences["pointToAskShortcutStatus"];
        try {
          status =
            this.#platform.setPointToAskShortcut(newShortcut, {
              allowUnavailable: initializing,
            }) ?? undefined;
        } catch (error) {
          if (!initializing) throw error;
          status = "unavailable";
        }
        applied.push(async () => {
          if (this.#platform.restorePointToAskShortcut)
            this.#platform.restorePointToAskShortcut(
              oldShortcut,
              previous.pointToAskShortcutStatus
            );
          else
            this.#platform.setPointToAskShortcut!(
              previous.pointToAskShortcutStatus === "registered" ? oldShortcut : null
            );
        });
        next.pointToAskShortcutStatus = status;
      }
      if (
        clientSettingsPatch?.quickControlComputerShortcut !== undefined &&
        this.#platform.setQuickControlComputerShortcut
      ) {
        const oldShortcut = (previous.clientSettings ?? defaultCommaClientSettings)
          .quickControlComputerShortcut;
        const newShortcut = (next.clientSettings ?? defaultCommaClientSettings)
          .quickControlComputerShortcut;
        let status: AppPreferences["quickControlComputerShortcutStatus"];
        try {
          status =
            this.#platform.setQuickControlComputerShortcut(newShortcut, {
              allowUnavailable: initializing,
            }) ?? undefined;
        } catch (error) {
          if (!initializing) throw error;
          status = "unavailable";
        }
        applied.push(async () => {
          if (this.#platform.restoreQuickControlComputerShortcut)
            this.#platform.restoreQuickControlComputerShortcut(
              oldShortcut,
              previous.quickControlComputerShortcutStatus
            );
          else
            this.#platform.setQuickControlComputerShortcut!(
              previous.quickControlComputerShortcutStatus === "registered"
                ? oldShortcut
                : null
            );
        });
        next.quickControlComputerShortcutStatus = status;
      }
      if (
        this.#platform.setQuickChatShortcut &&
        (!sameQuickChatChord(previous, next) ||
          (clientSettingsPatch?.quickChatShortcut !== undefined &&
            previous.quickChatShortcutStatus === "unavailable"))
      ) {
        const chosen =
          !initializing && clientSettingsPatch?.quickChatShortcut !== undefined;
        next = this.#withQuickChatShortcut(previous, next, { force: true, chosen });
        applied.push(async () => {
          this.#platform.setQuickChatShortcut!(
            previous.quickChatShortcutStatus === "registered"
              ? quickChatChord(previous)
              : null
          );
        });
      }
      if (shouldApplyLaunchAtLogin) {
        const requested = requestedLaunchAtLogin;
        const readback = await this.#platform.setLaunchAtLogin(requested);
        next = withLaunchAtLoginReadback(next, readback);
        if (!sameLaunchAtLoginState(previous, readback)) {
          applied.push(async () => {
            const restored = await this.#platform.setLaunchAtLogin(
              launchAtLoginIntent(previous)
            );
            if (!restoredLaunchAtLogin(previous, restored)) {
              throw new Error(
                "Launch-at-login state could not be restored during native rollback."
              );
            }
          });
        }
      }
      if (next.showInMenuBar !== previous.showInMenuBar) {
        await this.#platform.setShowInMenuBar(next.showInMenuBar);
        applied.push(async () =>
          this.#platform.setShowInMenuBar(previous.showInMenuBar)
        );
      }
      if (next.showInDock !== previous.showInDock) {
        await this.#platform.setShowInDock(next.showInDock);
        applied.push(async () => this.#platform.setShowInDock(previous.showInDock));
      }
      if (shouldApplyKeepAwake && this.#platform.setKeepAwakeWhenLidClosed) {
        next = withKeepAwakeWhenLidClosedStatusReadback(
          next,
          (await this.#platform.setKeepAwakeWhenLidClosed(
            next.keepAwakeWhenLidClosed
          )) ?? undefined
        );
        if (next.keepAwakeWhenLidClosed !== previous.keepAwakeWhenLidClosed) {
          applied.push(async () => {
            await this.#platform.setKeepAwakeWhenLidClosed!(
              previous.keepAwakeWhenLidClosed,
              { atLaunch: true }
            );
          });
        }
      }
      if (samePreferenceValues(previous, next)) return this.state();
      next = withNextRevision(next, previous);
      await writePreferences(this.#filePath, next);
    } catch (error) {
      const rollbackErrors = await rollbackApplied(applied);
      // A rollback may leave the login item where the OS put it: read it back.
      if (this.#refreshLaunchAtLogin({ fresh: true })) {
        this.#onStateChanged({ ...this.#preferences });
      }
      if (rollbackErrors.length > 0) {
        const rollbackFailure = new Error(
          `App preference update failed (${errorMessage(error)}) and native rollback did not fully restore the previous state.`,
          { cause: error }
        );
        Object.defineProperty(rollbackFailure, "rollbackErrors", {
          value: rollbackErrors,
        });
        throw rollbackFailure;
      }
      throw error;
    }

    this.#preferences = next;
    const snapshot = this.state();
    this.#onStateChanged(snapshot);
    return snapshot;
  }
}

async function rollbackApplied(applied: Array<() => Promise<void>>) {
  const errors: unknown[] = [];
  for (let index = applied.length - 1; index >= 0; index -= 1) {
    try {
      await applied[index]!();
    } catch (error) {
      errors.push(error);
    }
  }
  return errors;
}

/** The stored app language, read before Main builds its first surfaces. */
export async function readStoredLocalePreference(filePath: string) {
  return (await readPreferences(filePath)).clientSettings?.localePreference;
}

/**
 * The shipped defaults the preferences file has been carried onto, kept in the
 * file beside the preferences and never published. Main moves an older file
 * forward once as it opens it; a new install starts at the current one.
 * - 1: Open Comma moved from Option-Space to Option-Comma.
 * - 2: Computers over the mesh (`computerMesh`) went from off to on, so screen cards and views work by default.
 * - 3: Quick Control Computer switched from Live Control to Skydive.
 *
 * A build from before a revision writes its own, lower revision on its next
 * save, so after a downgrade and an upgrade again the file is carried forward
 * again. Revision 2 can turn the mesh back on and revision 3 can replace a
 * chosen Live Control engine with Skydive. No other mark can
 * prevent it: an older build parses client settings strictly and reads a file
 * with a field it does not know as all defaults.
 */
const currentDefaultsRevision = 3;

/** Open Comma's default before revision 1. */
const optionSpace = {
  key: "space",
  modifiers: { alt: true, control: false, meta: false, shift: false },
} as const;

/**
 * Carries preferences onto the shipped defaults their file predates (see
 * `currentDefaultsRevision`). The first launch saved every client setting,
 * defaults included. The file cannot distinguish a saved default from an
 * explicit choice of the same value. Migrate both once per revision and
 * keep any later choice unless a downgrade resets the revision (above).
 */
function withCurrentDefaults(
  preferences: AppPreferences,
  fromRevision: number
): AppPreferences {
  const settings = preferences.clientSettings;
  if (!settings) return preferences;
  const openComma = settings.openCommaShortcut;
  const untouched =
    fromRevision < 1 &&
    openComma?.key === optionSpace.key &&
    (
      Object.keys(optionSpace.modifiers) as (keyof typeof optionSpace.modifiers)[]
    ).every(
      (modifier) => openComma.modifiers[modifier] === optionSpace.modifiers[modifier]
    );
  // (off was the default, and Settings › Debug the only place that changed it)
  const meshOff = fromRevision < 2 && settings.computerMesh === "off";
  const liveControl =
    fromRevision < 3 && settings.quickControlComputerEngine === "live_control";
  return untouched || meshOff || liveControl
    ? {
        ...preferences,
        clientSettings: {
          ...settings,
          ...(untouched ? { openCommaShortcut: defaultOpenCommaShortcut } : {}),
          ...(liveControl
            ? {
                quickControlComputerEngine:
                  defaultCommaClientSettings.quickControlComputerEngine,
              }
            : {}),
          ...(meshOff ? { computerMesh: defaultCommaClientSettings.computerMesh } : {}),
        },
      }
    : preferences;
}

async function readPreferences(filePath: string): Promise<AppPreferences> {
  return (await readStoredPreferences(filePath)).preferences;
}

/** The file's preferences, and the defaults revision it was written at. */
async function readStoredPreferences(filePath: string) {
  let stored: unknown;
  try {
    stored = JSON.parse(await readFile(filePath, "utf8"));
  } catch {
    // No file yet: on the current defaults.
    return {
      defaultsRevision: currentDefaultsRevision,
      found: false,
      preferences: { ...defaultAppPreferences },
    };
  }
  const { defaultsRevision, ...rest } =
    typeof stored === "object" && stored !== null
      ? (stored as { defaultsRevision?: unknown })
      : {};
  try {
    return {
      defaultsRevision: typeof defaultsRevision === "number" ? defaultsRevision : 0,
      found: true,
      preferences: appPreferencesSchema.parse(withoutRetiredAppPreferences(rest)),
    };
  } catch {
    return {
      defaultsRevision: currentDefaultsRevision,
      found: true,
      preferences: { ...defaultAppPreferences },
    };
  }
}

async function writePreferences(filePath: string, preferences: AppPreferences) {
  await mkdir(dirname(filePath), { recursive: true });
  const temporaryPath = `${filePath}.tmp`;
  const persisted = {
    // Builds with Side Chat parse this file strictly and need its settings;
    // Side Chat stays off if one of them is run again.
    ...(preferences.clientSettings
      ? {
          clientSettings: {
            ...preferences.clientSettings,
            ...retiredCommaClientSettings,
          },
        }
      : {}),
    airDropName: preferences.airDropName,
    defaultsRevision: currentDefaultsRevision,
    keepAwakeWhenLidClosed: preferences.keepAwakeWhenLidClosed,
    launchAtLogin: preferences.launchAtLogin,
    notchSideWidth: preferences.notchSideWidth,
    notificationSound: preferences.notificationSound,
    notifyRouterMessages: preferences.notifyRouterMessages,
    quickChatEnabled: preferences.quickChatEnabled,
    showInAirDrop: preferences.showInAirDrop,
    showInDock: preferences.showInDock,
    showInMenuBar: preferences.showInMenuBar,
    showInNotch: preferences.showInNotch,
    sideChatEnabled: false,
    systemNotifications: preferences.systemNotifications,
  };
  await writeFile(temporaryPath, `${JSON.stringify(persisted, null, 2)}\n`, {
    mode: 0o600,
  });
  await rename(temporaryPath, filePath);
}

// This service and its renderer consumer keep these invariants: serialized
// mutation, monotonic revision, rollback, replay ordering, and shutdown drain.
function samePreferenceValues(left: AppPreferences, right: AppPreferences) {
  return (
    sameClientSettings(left.clientSettings, right.clientSettings) &&
    left.openCommaShortcutStatus === right.openCommaShortcutStatus &&
    left.quickControlComputerShortcutStatus ===
      right.quickControlComputerShortcutStatus &&
    left.pointToAskShortcutStatus === right.pointToAskShortcutStatus &&
    left.quickChatShortcutStatus === right.quickChatShortcutStatus &&
    left.quickChatSupported === right.quickChatSupported &&
    left.airDropName === right.airDropName &&
    left.keepAwakeWhenLidClosed === right.keepAwakeWhenLidClosed &&
    left.keepAwakeWhenLidClosedStatus === right.keepAwakeWhenLidClosedStatus &&
    left.launchAtLogin === right.launchAtLogin &&
    left.launchAtLoginStatus === right.launchAtLoginStatus &&
    left.notchSideWidth === right.notchSideWidth &&
    left.notificationSound === right.notificationSound &&
    left.notifyRouterMessages === right.notifyRouterMessages &&
    left.quickChatEnabled === right.quickChatEnabled &&
    left.showInAirDrop === right.showInAirDrop &&
    left.showInDock === right.showInDock &&
    left.showInMenuBar === right.showInMenuBar &&
    left.showInNotch === right.showInNotch &&
    left.systemNotifications === right.systemNotifications &&
    left.systemNotificationsStatus === right.systemNotificationsStatus &&
    left.systemLocationStatus === right.systemLocationStatus &&
    left.systemMicrophoneStatus === right.systemMicrophoneStatus
  );
}

function mergeClientSettings(
  current: CommaClientSettings | undefined,
  patch: NonNullable<AppPreferencesPatch["clientSettings"]>
) {
  const base = current ?? defaultCommaClientSettings;
  return commaClientSettingsSchema.parse({
    ...base,
    ...patch,
    appearance: {
      ...base.appearance,
      ...patch.appearance,
    },
    // A proactivity patch names only the fields it changes.
    proactivity: mergeProactivitySettings(base.proactivity, patch.proactivity),
  });
}

/** The global shortcut Quick Chat holds: a chord it is set to, while it runs and is on. */
function quickChatChord(preferences: AppPreferences): GlobalShortcutBinding {
  const shortcut = preferences.clientSettings?.quickChatShortcut;
  return preferences.quickChatSupported &&
    preferences.quickChatEnabled &&
    shortcut &&
    !("tap" in shortcut)
    ? shortcut
    : null;
}

function sameQuickChatChord(left: AppPreferences, right: AppPreferences) {
  return JSON.stringify(quickChatChord(left)) === JSON.stringify(quickChatChord(right));
}

function sameClientSettings(
  left: CommaClientSettings | undefined,
  right: CommaClientSettings | undefined
) {
  if (!left || !right) return left === right;
  return JSON.stringify(left) === JSON.stringify(right);
}

function clonePreferences(preferences: AppPreferences): AppPreferences {
  return structuredClone(preferences);
}

function withNextRevision(
  preferences: AppPreferences,
  previous: AppPreferences
): AppPreferences {
  return { ...preferences, revision: previous.revision + 1 };
}

function withSystemNotificationsStatusReadback(
  preferences: AppPreferences,
  status: SystemNotificationsStatus
) {
  return appPreferencesSchema.parse({
    ...preferences,
    systemNotificationsStatus: status,
  });
}

interface SystemPermissionsReadback {
  systemLocationStatus?: SystemPermissionStatus;
  systemMicrophoneStatus?: SystemPermissionStatus;
}

async function readSystemPermissionStatus(
  authorizer: SystemPermissionAuthorizer | undefined
) {
  return authorizer
    ? systemPermissionStatus(await authorizer.status().catch(() => undefined))
    : undefined;
}

/** A resource with no authorizer on this platform has no status at all. */
async function readSystemPermissions(
  platform: AppPreferencesPlatform
): Promise<SystemPermissionsReadback> {
  const [location, microphone] = await Promise.all([
    readSystemPermissionStatus(platform.locationAuthorization),
    readSystemPermissionStatus(platform.microphoneAuthorization),
  ]);
  return {
    ...(location ? { systemLocationStatus: location } : {}),
    ...(microphone ? { systemMicrophoneStatus: microphone } : {}),
  };
}

function withSystemPermissionsReadback(
  preferences: AppPreferences,
  readback: SystemPermissionsReadback
) {
  return appPreferencesSchema.parse({ ...preferences, ...readback });
}

/** An unknown status (no readback on this platform) leaves the last one. */
function withKeepAwakeWhenLidClosedStatusReadback(
  preferences: AppPreferences,
  status: KeepAwakeWhenLidClosedStatus | undefined
) {
  if (status === undefined) return preferences;
  return appPreferencesSchema.parse({
    ...preferences,
    keepAwakeWhenLidClosedStatus: status,
  });
}

/** The daemon still needs the user before keep-awake can take effect. */
function keepAwakeWhenLidClosedWaiting(preferences: AppPreferences) {
  return (
    preferences.keepAwakeWhenLidClosedStatus === "not-registered" ||
    preferences.keepAwakeWhenLidClosedStatus === "requires-approval"
  );
}

function withLaunchAtLoginReadback(
  preferences: AppPreferences,
  readback: LaunchAtLoginReadback
) {
  const { launchAtLoginStatus: _status, ...mutablePreferences } = preferences;
  return appPreferencesSchema.parse({
    ...mutablePreferences,
    launchAtLogin: readback.enabled,
    ...(readback.status ? { launchAtLoginStatus: readback.status } : {}),
  });
}

function sameLaunchAtLoginState(
  preferences: AppPreferences,
  readback: LaunchAtLoginReadback
) {
  return (
    preferences.launchAtLogin === readback.enabled &&
    preferences.launchAtLoginStatus === readback.status
  );
}

function restoredLaunchAtLogin(
  previous: AppPreferences,
  readback: LaunchAtLoginReadback
) {
  return sameLaunchAtLoginState(previous, readback);
}

function launchAtLoginIntent(preferences: AppPreferences) {
  return (
    preferences.launchAtLogin || preferences.launchAtLoginStatus === "requires-approval"
  );
}

function errorMessage(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}
