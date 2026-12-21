export type ButtonHierarchy =
  | "primary"
  /** The primary action in neutral ink (dark on light, light on dark), where brand colour would shout. */
  | "primary-gray"
  | "secondary-color"
  | "secondary-gray"
  | "tertiary-color"
  | "tertiary-gray"
  | "link-color"
  | "link-gray"
  | "destructive";

/** `small` (24px), `medium` (28px), `normal` (32px, default), `large` (36px). */
export type ButtonSize = "small" | "medium" | "normal" | "large";
