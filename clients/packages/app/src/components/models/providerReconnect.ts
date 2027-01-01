import { openFundingSettings } from "../billing/outOfCredits";

/** Whose sign-in to renew, in which workspace: a profile by its id, else the first lapsed one of a catalog source. */
export type ProviderReconnect = {
  workspace: string;
  profile?: string | undefined;
  source?: string | undefined;
};

// Asked once and taken by Settings › Model & API when it has read the profiles again, or shows another workspace. Kept out of the address, so a reload
// or a step back does not start a sign-in again.
let requested: ProviderReconnect | undefined;
const listeners = new Set<() => void>();

function publish(next: ProviderReconnect | undefined) {
  requested = next;
  for (const listener of listeners) listener();
}

export function subscribeProviderReconnect(listener: () => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export const requestedProviderReconnect = () => requested;

export function takeProviderReconnect() {
  publish(undefined);
}

/** Opens Settings › Model & API and signs the plan in again there. */
export function openProviderReconnect(target: ProviderReconnect) {
  publish(target);
  openFundingSettings("models");
}
