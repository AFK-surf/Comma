export type FeatureSurfaceKind = "window";

export interface FeatureSurfaceManifestEntry {
  id: string;
  kind: FeatureSurfaceKind;
  optionFactory:
    | "createSitePermissionMenuWindowOptions"
    | "createMeetingRecorderWindowOptions"
    | "createMainWindowOptions"
    | "createOnboardingWindowOptions"
    | "createProactivePreviewWindowOptions";
}

export const FEATURE_SURFACES = [
  {
    id: "site-permission-menu",
    kind: "window",
    optionFactory: "createSitePermissionMenuWindowOptions",
  },
  {
    id: "meeting-recorder-window",
    kind: "window",
    optionFactory: "createMeetingRecorderWindowOptions",
  },
  {
    id: "main-window",
    kind: "window",
    optionFactory: "createMainWindowOptions",
  },
  {
    id: "onboarding-window",
    kind: "window",
    optionFactory: "createOnboardingWindowOptions",
  },
  {
    id: "proactive-preview-window",
    kind: "window",
    optionFactory: "createProactivePreviewWindowOptions",
  },
] as const satisfies readonly FeatureSurfaceManifestEntry[];
