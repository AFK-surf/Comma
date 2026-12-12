import { PROACTIVITY_MAX_AUTHORIZED_DOC_ROOTS } from "@comma/native-bridge";
import type {
  ProactivityRuntimeSnapshot,
  ProactivitySettingsValue,
} from "./proactivitySettingsTypes";

/**
 * `value` with suggestions on or off. Suggestions with no way to find a file
 * would never show one, so turning them on with both off starts matching on
 * this Mac, which sends nothing; ranking with Comma stays the person's choice.
 */
export function withSensor(value: ProactivitySettingsValue, enabled: boolean) {
  const findsFiles = value.fileLocalMatchEnabled || value.fileCloudRankEnabled;
  return {
    ...value,
    sensorEnabled: enabled,
    ...(enabled && !findsFiles ? { fileLocalMatchEnabled: true } : {}),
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

/** The apps where Attach has been checked to keep the file as an unsent draft. */
export function verifiedPasteApps(runtime: ProactivityRuntimeSnapshot | undefined) {
  return (runtime?.allowlistedPasteApps ?? [])
    .filter((app) => app.verified)
    .map((app) => app.appName);
}

export function withDocFolder(value: ProactivitySettingsValue, path: string) {
  const roots = value.authorizedDocRoots;
  return !path ||
    roots.includes(path) ||
    roots.length >= PROACTIVITY_MAX_AUTHORIZED_DOC_ROOTS
    ? value
    : { ...value, authorizedDocRoots: [...roots, path] };
}
