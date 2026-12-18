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

/** `xs` is the 32px step: a row action inside a panel, not a page action. */
export type ButtonSize = "xs" | "sm" | "md" | "lg";
