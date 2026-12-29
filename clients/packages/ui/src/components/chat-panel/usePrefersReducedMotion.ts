import { useSyncExternalStore } from "react";
import { isReducedMotionEnabled, subscribeToReducedMotion } from "../../tokens";

const onServer = () => false;

export const usePrefersReducedMotion = () =>
  useSyncExternalStore(subscribeToReducedMotion, isReducedMotionEnabled, onServer);
