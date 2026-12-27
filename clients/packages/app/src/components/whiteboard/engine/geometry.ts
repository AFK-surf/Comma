/**
 * Pure geometry and chrome state helpers for whiteboard cards and overlays.
 */

export const FAILED_CARD_LABEL_MIN_WIDTH = 56;
export const FAILED_CARD_LABEL_MIN_HEIGHT = 28;

export interface FailedCardLabelLayout {
  visible: boolean;
  textZoneH: number;
}

/**
 * Computes whether a failed card's centered error label fits within its screen
 * bounding box `(sw, sh)`. With action controls moved to the bottom toast, the
 * centered label uses the full card height.
 */
export function computeFailedCardLabelLayout(
  sw: number,
  sh: number
): FailedCardLabelLayout {
  const visible =
    sw >= FAILED_CARD_LABEL_MIN_WIDTH && sh >= FAILED_CARD_LABEL_MIN_HEIGHT;
  return {
    visible,
    textZoneH: sh,
  };
}

/**
 * Resolves which failed card IDs should be surfaced by the whiteboard's bottom
 * failed-generation toast.
 *
 * 1. Read-only mode or active crop mode suppresses the toast so it never
 *    collides with `whiteboard-crop-bar` or offers mutating actions.
 * 2. Selected failed cards take priority unless that exact selection was
 *    dismissed by the user.
 * 3. Newly failed live cards surface immediately even when unselected or
 *    zoomed out / panned away.
 * 4. Cold-loaded historical failed cards stay silent until clicked.
 */
export function resolveFailedToastTargets(input: {
  readOnly: boolean;
  cropActive: boolean;
  selectedFailedIds: readonly string[];
  liveFailedIds: readonly string[];
  dismissedSelectionKey: string;
}): string[] {
  if (input.readOnly || input.cropActive) return [];
  if (input.selectedFailedIds.length > 0) {
    const selKey = input.selectedFailedIds.join(",");
    return selKey === input.dismissedSelectionKey ? [] : [...input.selectedFailedIds];
  }
  if (input.liveFailedIds.length > 0) {
    return [...input.liveFailedIds];
  }
  return [];
}
