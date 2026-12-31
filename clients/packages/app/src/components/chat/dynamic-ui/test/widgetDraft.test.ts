import { expect, it } from "vitest";
import { withWidgetDraft } from "../widgetDraft";

const first = "Scope: listed";

it("puts another answer of one control in place of its last", () => {
  expect(withWidgetDraft("Hi\n\nScope: listed\n\nThanks", "Cost: $& 5", first)).toBe(
    "Hi\n\nCost: $& 5\n\nThanks"
  );
});

it("keeps the reader's words and another control's answer", () => {
  expect(withWidgetDraft("", first)).toBe("Scope: listed");
  expect(withWidgetDraft("Scope: listed", "B")).toBe("Scope: listed\n\nB");
  expect(withWidgetDraft("My own", "B", first)).toBe("My own\n\nB");
});
