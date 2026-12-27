import { expect, it } from "vitest";

import vectors from "../../../../../../../shared/space-theme-dot-vectors.json";

import { litSpaceDots } from "../spaceThemeDots";

it("lights the dots as the Pion client does", () => {
  for (const { handles, intensity, lift, dark, dots } of vectors.cases) {
    const lit = litSpaceDots(
      handles.map(({ x, y, color }) => ({
        x: 144 + (x - 0.5) * 192,
        y: 116 + (y - 0.5) * 192,
        color,
        size: 1,
      })),
      { intensity, lift, isDark: dark }
    );
    expect(lit).toHaveLength(121);
    for (const [index, wanted] of Object.entries(dots)) {
      const dot = lit[Number(index)]!;
      expect([dot.x, dot.y]).toEqual([wanted.x, wanted.y]);
      expect(Math.abs(dot.radius - wanted.r)).toBeLessThan(0.001);
      expect(Math.abs(dot.share - wanted.share)).toBeLessThan(0.001);
      expect(dot.tint === null).toBe(wanted.tint === null);
      dot.tint?.forEach((channel, at) => {
        const byte = Number.parseInt(wanted.tint!.slice(1 + at * 2, 3 + at * 2), 16);
        expect(Math.abs(channel * 255 - byte)).toBeLessThanOrEqual(1);
      });
    }
  }
});
