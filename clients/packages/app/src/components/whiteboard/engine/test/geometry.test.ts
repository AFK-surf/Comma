import { describe, expect, it } from "vitest";
import {
  computeFailedCardLabelLayout,
  FAILED_CARD_LABEL_MIN_HEIGHT,
  FAILED_CARD_LABEL_MIN_WIDTH,
  resolveFailedToastTargets,
} from "../geometry";

describe("resolveFailedToastTargets", () => {
  it("hides toast in read-only mode or while crop mode is active", () => {
    expect(
      resolveFailedToastTargets({
        readOnly: true,
        cropActive: false,
        selectedFailedIds: ["n1"],
        liveFailedIds: ["n2"],
        dismissedSelectionKey: "",
      })
    ).toEqual([]);

    expect(
      resolveFailedToastTargets({
        readOnly: false,
        cropActive: true,
        selectedFailedIds: ["n1"],
        liveFailedIds: ["n2"],
        dismissedSelectionKey: "",
      })
    ).toEqual([]);
  });

  it("stays silent on cold load when nothing is selected and no live failure occurred", () => {
    expect(
      resolveFailedToastTargets({
        readOnly: false,
        cropActive: false,
        selectedFailedIds: [],
        liveFailedIds: [],
        dismissedSelectionKey: "",
      })
    ).toEqual([]);
  });

  it("surfaces single and multi-selected failed cards and prioritizes selection over live failures", () => {
    expect(
      resolveFailedToastTargets({
        readOnly: false,
        cropActive: false,
        selectedFailedIds: ["n_sel_1"],
        liveFailedIds: ["n_live_1"],
        dismissedSelectionKey: "",
      })
    ).toEqual(["n_sel_1"]);

    expect(
      resolveFailedToastTargets({
        readOnly: false,
        cropActive: false,
        selectedFailedIds: ["n_sel_1", "n_sel_2"],
        liveFailedIds: [],
        dismissedSelectionKey: "",
      })
    ).toEqual(["n_sel_1", "n_sel_2"]);
  });

  it("keeps a dismissed selection hidden until the selected failed set changes", () => {
    expect(
      resolveFailedToastTargets({
        readOnly: false,
        cropActive: false,
        selectedFailedIds: ["n_sel_1"],
        liveFailedIds: ["n_live_1"],
        dismissedSelectionKey: "n_sel_1",
      })
    ).toEqual([]);

    expect(
      resolveFailedToastTargets({
        readOnly: false,
        cropActive: false,
        selectedFailedIds: ["n_sel_1", "n_sel_2"],
        liveFailedIds: [],
        dismissedSelectionKey: "n_sel_1",
      })
    ).toEqual(["n_sel_1", "n_sel_2"]);
  });

  it("auto-surfaces live failed cards when no failed card is selected", () => {
    expect(
      resolveFailedToastTargets({
        readOnly: false,
        cropActive: false,
        selectedFailedIds: [],
        liveFailedIds: ["n_live_1", "n_live_2"],
        dismissedSelectionKey: "",
      })
    ).toEqual(["n_live_1", "n_live_2"]);
  });
});

describe("computeFailedCardLabelLayout", () => {
  it("uses the full card height and respects the 56x28 minimum visibility threshold", () => {
    const fits = computeFailedCardLabelLayout(
      FAILED_CARD_LABEL_MIN_WIDTH,
      FAILED_CARD_LABEL_MIN_HEIGHT
    );
    expect(fits).toEqual({
      visible: true,
      textZoneH: FAILED_CARD_LABEL_MIN_HEIGHT,
    });

    const large = computeFailedCardLabelLayout(180, 64);
    expect(large).toEqual({
      visible: true,
      textZoneH: 64,
    });

    expect(
      computeFailedCardLabelLayout(
        FAILED_CARD_LABEL_MIN_WIDTH - 1,
        FAILED_CARD_LABEL_MIN_HEIGHT
      ).visible
    ).toBe(false);

    expect(
      computeFailedCardLabelLayout(
        FAILED_CARD_LABEL_MIN_WIDTH,
        FAILED_CARD_LABEL_MIN_HEIGHT - 1
      ).visible
    ).toBe(false);
  });
});
