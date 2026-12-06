import { describe, expect, it } from "vitest";
import { imageDifference, type ImagePixels } from "../imageDifference";

type Rect = { color: number; height: number; width: number; x: number; y: number };

/** A grey image with rectangles of other greys painted on it. */
const image = (width: number, height: number, rects: Rect[] = []): ImagePixels => {
  const data = new Uint8ClampedArray(width * height * 4).fill(200);
  for (const rect of rects)
    for (let y = rect.y; y < rect.y + rect.height; y += 1)
      for (let x = rect.x; x < rect.x + rect.width; x += 1)
        data.fill(rect.color, (y * width + x) * 4, (y * width + x) * 4 + 3);
  return { data, height, width };
};

describe("imageDifference", () => {
  it("counts the changed pixels and boxes each place that changed", () => {
    const button = { color: 40, height: 20, width: 60, x: 100, y: 150 };
    const badge = { color: 90, height: 10, width: 10, x: 5, y: 5 };
    const difference = imageDifference(
      image(200, 200),
      image(200, 200, [button, badge])
    );

    expect(difference).toMatchObject({ height: 200, totalPixels: 40_000, width: 200 });
    expect(difference.changedPixels).toBe(60 * 20 + 10 * 10);
    expect(difference.regions).toEqual([
      { height: 10, width: 10, x: 5, y: 5 },
      { height: 20, width: 60, x: 100, y: 150 },
    ]);
    const alphaAt = (x: number, y: number) => difference.mask[(y * 200 + x) * 4 + 3];
    expect([
      alphaAt(100, 150),
      alphaAt(159, 169),
      alphaAt(99, 150),
      alphaAt(50, 50),
    ]).toEqual([255, 255, 0, 0]);
  });

  it("finds nothing between an image and its slightly noisy copy", () => {
    const noisy = image(64, 64, [{ color: 204, height: 64, width: 64, x: 0, y: 0 }]);
    expect(imageDifference(image(64, 64), noisy)).toMatchObject({
      changedPixels: 0,
      regions: [],
    });
  });

  it("counts the area only one image covers as changed", () => {
    const difference = imageDifference(image(100, 50), image(100, 80));
    expect(difference).toMatchObject({ height: 80, totalPixels: 8000, width: 100 });
    expect(difference.changedPixels).toBe(100 * 30);
    expect(difference.regions).toEqual([{ height: 30, width: 100, x: 0, y: 50 }]);
  });

  it("gives one box when changes are scattered all over", () => {
    const dots = Array.from({ length: 16 }, (_, index) => ({
      color: 0,
      height: 2,
      width: 2,
      x: 10 + (index % 4) * 100,
      y: 10 + Math.floor(index / 4) * 100,
    }));
    expect(imageDifference(image(400, 400), image(400, 400, dots)).regions).toEqual([
      { height: 302, width: 302, x: 10, y: 10 },
    ]);
  });
});
