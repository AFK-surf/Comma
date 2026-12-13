import { PROACTIVITY_MAX_AUTHORIZED_DOC_ROOTS } from "@comma/native-bridge";
import type {
  ProactivityRuntimeSnapshot,
  ProactivitySettingsValue,
} from "./proactivitySettingsTypes";

/**
 * `value` with suggestions on or off. Turning suggestions on enables both local
 * matching and cloud ranking by default so recommendations work out of the box;
 * the person can still toggle cloud ranking off at any time for local-only mode.
 */
export function withSensor(value: ProactivitySettingsValue, enabled: boolean) {
  const findsFiles = value.fileLocalMatchEnabled || value.fileCloudRankEnabled;
  return {
    ...value,
    sensorEnabled: enabled,
    ...(enabled && (!value.sensorEnabled || !findsFiles)
      ? { fileLocalMatchEnabled: true, fileCloudRankEnabled: true }
      : {}),
  };
}

/** `value` with the app excluded; the same value when it already is. */
export function withExcludedApp(value: ProactivitySettingsValue, bundleId: string) {
  return value.blockedAppBundleIds.includes(bundleId)
    ? value
    : { ...value, blockedAppBundleIds: [...value.blockedAppBundleIds, bundleId] };
}

export function withoutExcludedApp(value: ProactivitySettingsValue, bundleId: string) {
  return {
    ...value,
    blockedAppBundleIds: value.blockedAppBundleIds.filter((id) => id !== bundleId),
  };
}

/**
 * `value` with the window pattern excluded, trimmed. The same value when the
 * pattern is empty or already listed: the sensor matches by containment
 * without regard to case, so `Bank` and `bank` exclude the same windows.
 */
export function withExcludedWindow(value: ProactivitySettingsValue, pattern: string) {
  const trimmed = pattern.trim();
  const key = trimmed.toLocaleLowerCase();
  if (
    !trimmed ||
    value.blockedWindowPatterns.some((listed) => listed.toLocaleLowerCase() === key)
  ) {
    return value;
  }
  return { ...value, blockedWindowPatterns: [...value.blockedWindowPatterns, trimmed] };
}

export function withoutExcludedWindow(
  value: ProactivitySettingsValue,
  pattern: string
) {
  return {
    ...value,
    blockedWindowPatterns: value.blockedWindowPatterns.filter(
      (listed) => listed !== pattern
    ),
  };
}

/** Muted apps, the soonest to come back first. */
export function mutedAppsByReturn(runtime: ProactivityRuntimeSnapshot | undefined) {
  return (runtime?.mutedApps ?? []).toSorted(
    (left, right) => left.mutedUntilMs - right.mutedUntilMs
  );
}

/** The apps where Apply has been checked to keep the file as an unsent draft. */
export function verifiedPasteApps(runtime: ProactivityRuntimeSnapshot | undefined) {
  return [
    ...new Set(
      (runtime?.allowlistedPasteApps ?? [])
        .filter((app) => app.verified)
        .map((app) => app.appName)
    ),
  ];
}

export function withDocFolder(value: ProactivitySettingsValue, path: string) {
  const roots = value.authorizedDocRoots;
  return !path ||
    roots.includes(path) ||
    roots.length >= PROACTIVITY_MAX_AUTHORIZED_DOC_ROOTS
    ? value
    : { ...value, authorizedDocRoots: [...roots, path] };
}
