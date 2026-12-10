import { expect, it } from "vitest";
import { FIELD, fieldStrength } from "../proactiveFileCardField";

// The Settings preview draws the desktop suggestion's field with the same
// numbers (FieldMetrics in ProactiveFileCardHost). Points are pixels here,
// from the field's top-left; the content is 240 wide, its words start at 38.
const width = 240;
const textX = 38;
const top = FIELD.apron;
const left = FIELD.apron;
const boxSide = top + FIELD.contentHeight + FIELD.nearApron;

it("blurs fully under the content and never at the message box", () => {
  expect(fieldStrength("blur", left + width / 2, top + 22, width, textX)).toBe(1);
  for (let x = 0; x <= width + FIELD.apron * 2; x += 8) {
    // The field's last row, 2pt above the box.
    expect(fieldStrength("blur", x, boxSide, width, textX)).toBe(0);
    expect(fieldStrength("edge", x, boxSide, width, textX)).toBe(0);
    expect(fieldStrength("halo", x, boxSide, width, textX)).toBe(0);
    expect(fieldStrength("tint", x, boxSide, width, textX)).toBe(0);
  }
});

it("lays the mist on the blur's curve, holding its outer band", () => {
  expect(fieldStrength("tint", left + width / 2, top + 22, width, textX)).toBe(1);
  for (let step = 1; step < FIELD.apron; step += 1) {
    const x = left + width + step;
    expect(fieldStrength("tint", x, top + 22, width, textX)).toBeGreaterThanOrEqual(
      fieldStrength("blur", x, top + 22, width, textX)
    );
  }
  expect(
    fieldStrength("tint", left + width + FIELD.apron, top + 22, width, textX)
  ).toBe(0);
});

it("fades the blur out evenly around the content's rounded ends", () => {
  // As far from the capsule above the content as past its end: as strong.
  const radius = FIELD.contentHeight / 2;
  const above = fieldStrength("blur", left + width / 2, top - 20, width, textX);
  const pastEnd = fieldStrength("blur", left + width + 20, top + radius, width, textX);
  const diagonal = fieldStrength(
    "blur",
    left + width - radius + (radius + 20) * Math.SQRT1_2,
    top + radius - (radius + 20) * Math.SQRT1_2,
    width,
    textX
  );
  expect(above).toBeGreaterThan(0);
  expect(above).toBeLessThan(1);
  expect(pastEnd).toBeCloseTo(above, 6);
  expect(diagonal).toBeCloseTo(above, 6);
  expect(fieldStrength("blur", left + width / 2, 0, width, textX)).toBe(0);
});

it("lifts the words and fades out within its reach", () => {
  expect(fieldStrength("halo", left + textX + 20, top + 22, width, textX)).toBe(1);
  expect(
    fieldStrength("halo", left - FIELD.haloReach + textX - 3, top + 22, width, textX)
  ).toBe(0);
});
