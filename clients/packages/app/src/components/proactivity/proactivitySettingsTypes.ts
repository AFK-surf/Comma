import type {
  LocalCliAccountSource,
  LocalCliRuntime,
} from "@comma/ui/components/proactivity";

/**
 * Settings › Proactive suggestions: what the person chose. Main saves it and
 * the sensor and the file card follow it.
 */
export interface ProactivitySettingsValue {
  /** The desktop sensor watches the message box being typed in. */
  sensorEnabled: boolean;
  /** Finds the file from the typing on this Mac alone (T0). */
  fileLocalMatchEnabled: boolean;
  /** Asks Comma to pick among several fitting files (T1). */
  fileCloudRankEnabled: boolean;
  /** Apps whose message boxes the sensor never reads. */
  blockedAppBundleIds: string[];
  authorizedDocRoots: string[];
  /** Text in window titles, matched by containment, whose windows the sensor never reads. */
  blockedWindowPatterns: string[];
}

/** What the sensor on this Mac reports now. */
export interface ProactivityRuntimeSnapshot {
  sensorStatus:
    | "off"
    | "starting"
    | "running"
    | "permission_required"
    | "paused_screen_share"
    | "error";
  /** Comma Computer Use's Accessibility grant, which the sensor shares. */
  accessibilityGranted: boolean;
  /** Only the Comma app (Electron Main) watches Downloads and the screenshot folder. */
  filesAndFoldersScope: "electron_main";
  /** Suggestions never ask for Screen Recording. */
  screenRecordingRequested: false;
  /** Apps muted after three dismissals in a row, until `mutedUntilMs`. */
  mutedApps: Array<{ bundleId: string; appName: string; mutedUntilMs: number }>;
  /** Apps where Attach adds the file to the unsent message; `verified` once checked. */
  allowlistedPasteApps: Array<{ bundleId: string; appName: string; verified: boolean }>;
  todayStats: {
    shownCount: number;
    dailyShowLimit: number;
    t1Calls: number;
    dailyT1Limit: number;
  };
  authEpoch: number;
  /** The person paused suggestions; nothing is read or offered until they resume. */
  pausedByUser?: boolean;
}

/** Everything off and empty: suggestions stay silent until the person turns them on. */
export const defaultProactivitySettings: ProactivitySettingsValue = {
  sensorEnabled: false,
  fileLocalMatchEnabled: false,
  fileCloudRankEnabled: false,
  blockedAppBundleIds: [],
  authorizedDocRoots: [],
  blockedWindowPatterns: [],
};

export type { LocalCliAccountSource, LocalCliRuntime };

/**
 * Whether a coding tool may be picked in the confirmation shown before a Task runs on
 * this Mac (REQ-GOV-05). The server keeps it per account, workspace, Mac and tool; a tool
 * without one is off. Turning it on never starts it.
 */
export interface LocalCliPreference {
  runtime: LocalCliRuntime;
  enabled: boolean;
  /**
   * False: this Mac cannot run it now (the tool is not installed, or no account here runs
   * it), so it is greyed and cannot be picked. Absent: not reported, taken as able.
   */
  available?: boolean | undefined;
  /** Whose account it runs on here, as the Mac's station reports it; absent when it cannot run or the station does not say. */
  accountSource?: LocalCliAccountSource | undefined;
  updatedAtMs?: number | undefined;
}

/**
 * Settings › Proactive suggestions › Coding tools on this Mac, as Main's local run snapshot
 * shows it (`proactivity.localRun`), with this page's passing notes about what it sent.
 */
export interface LocalCliSettings {
  /** This Mac, as Settings › Devices names it. */
  deviceName?: string | undefined;
  /** Undefined while they are read: every switch waits. */
  preferences: readonly LocalCliPreference[] | undefined;
  /** They could not be read: the switches wait and the first says so. */
  failure?: "load" | undefined;
  /** Switches pressed here and not answered yet: drawn as pressed, and each waits. */
  wanted?: Partial<Record<LocalCliRuntime, boolean>> | undefined;
  /** The switch whose save did not go through: it is drawn as Main has it, with why. */
  failed?: LocalCliRuntime | undefined;
  /** Turns one tool on or off for this account on this Mac. Turning it on starts nothing. */
  onChange: (runtime: LocalCliRuntime, enabled: boolean) => void;
  /** The remembered tool and folder. Null: the first run asks. Undefined: not known yet. */
  choice?: LocalCliChoice | null | undefined;
  /** Opens the local confirmation dialog with `runtime` preselected. */
  onChooseTool?: ((runtime: LocalCliRuntime) => void) | undefined;
  /** Opens the local confirmation dialog to change the remembered folder/tool. */
  onChangeChoice?: (() => void) | undefined;
  /** Forgets them, so the next run asks again. */
  onClearChoice?: (() => void) | undefined;
  /** Forget did not go through. */
  forgetFailed?: boolean | undefined;
}

/** A tool and the folder it runs in. */
export interface LocalCliChoice {
  runtime: LocalCliRuntime;
  targetDir: string;
}

/** A draft made in the background and still in memory, which its row may have left (`proactivity.listDrafts`). */
export interface ReadyDraft {
  draftId: string;
  draftRev: number;
  title: string;
  expiresAtMs: number;
}

/** Whether `runtime` can be picked for a run here: turned on, and not reported unable to run on this Mac. */
export function localCliOffered(
  preferences: readonly LocalCliPreference[] | undefined,
  runtime: LocalCliRuntime
) {
  return (
    preferences?.some(
      (preference) =>
        preference.runtime === runtime &&
        preference.enabled &&
        preference.available !== false
    ) ?? false
  );
}

/** Whether `runtime` is turned on; a tool the server does not list is off. */
export function localCliEnabled(
  preferences: readonly LocalCliPreference[] | undefined,
  runtime: LocalCliRuntime
) {
  return (
    preferences?.some(
      (preference) => preference.runtime === runtime && preference.enabled
    ) ?? false
  );
}
