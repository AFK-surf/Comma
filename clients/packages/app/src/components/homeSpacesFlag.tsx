import { type ReactNode } from "react";

/**
 * Home Spaces & Widgets is generally available for every window.
 * Kept as a thin always-on export so existing call sites and tests stay concise
 * while legacy disabled-state branches are retired.
 */
export const useHomeSpacesEnabled = () => true;

export const useHomeSpacesShown = () => true;

export function HomeSpacesProvider({ children }: { children: ReactNode }) {
  return <>{children}</>;
}

export function HomeSpacesScope({
  children,
}: {
  children: ReactNode;
  enabled?: boolean;
}) {
  return <>{children}</>;
}
