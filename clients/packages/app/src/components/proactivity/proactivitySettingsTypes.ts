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
  blockedWindowPatterns: [],
};
