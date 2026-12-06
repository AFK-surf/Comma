/** An image's pixels as a canvas gives them: RGBA, row by row. */
export interface ImagePixels {
  data: Uint8ClampedArray;
  height: number;
  width: number;
}

/** A rectangle of the compared area, in its pixels. */
export interface ImageDifferenceRegion {
  height: number;
  width: number;
  x: number;
  y: number;
}

export interface ImageDifference {
  changedPixels: number;
  /** The compared area: wide and tall enough to hold both images from their top left corner. */
  height: number;
  /** RGBA for the compared area: opaque where the two images differ, clear elsewhere. */
  mask: Uint8ClampedArray<ArrayBuffer>;
  /** Where the changes are, a rectangle for each group of changes that lie together. */
  regions: ImageDifferenceRegion[];
  totalPixels: number;
  width: number;
}

/**
 * A channel has to move by more than this (of 255) for its pixel to count as
 * changed, so re-encoding noise in an unchanged area does not light it up.
 */
const channelTolerance = 8;
/** Changes nearer than one cell of this many cells per side belong to one region. */
const cellsPerSide = 48;
const minCellSize = 8;
/** Beyond this many separate regions the picture is changed all over: one rectangle says so. */
const maxRegions = 8;

/**
 * Compares two images pixel by pixel from their top left corner. Where only
 * one of them has a pixel (they differ in size), that pixel is changed.
 */
export function imageDifference(
  before: ImagePixels,
  after: ImagePixels
): ImageDifference {
  const width = Math.max(before.width, after.width);
  const height = Math.max(before.height, after.height);
  const mask = new Uint8ClampedArray(width * height * 4);
  const cellSize = Math.max(
    minCellSize,
    Math.ceil(Math.max(width, height) / cellsPerSide)
  );
  const columns = Math.ceil(width / cellSize);
  const rows = Math.ceil(height / cellSize);
  // Each cell's changed pixels as a box, so a region hugs what changed and not the grid.
  const bounds = Array.from(
    { length: columns * rows },
    (): Box | undefined => undefined
  );
  let changedPixels = 0;

  for (let y = 0; y < height; y += 1) {
    const inBeforeRow = y < before.height;
    const inAfterRow = y < after.height;
    for (let x = 0; x < width; x += 1) {
      const inBefore = inBeforeRow && x < before.width;
      const inAfter = inAfterRow && x < after.width;
      if (
        inBefore &&
        inAfter &&
        !pixelsDiffer(
          before.data,
          (y * before.width + x) * 4,
          after.data,
          (y * after.width + x) * 4
        )
      )
        continue;
      changedPixels += 1;
      mask[(y * width + x) * 4 + 3] = 255;
      const cell = Math.floor(y / cellSize) * columns + Math.floor(x / cellSize);
      const box = bounds[cell];
      if (box) {
        if (x < box.left) box.left = x;
        if (x > box.right) box.right = x;
        box.bottom = y;
      } else bounds[cell] = { bottom: y, left: x, right: x, top: y };
    }
  }

  return {
    changedPixels,
    height,
    mask,
    regions: regionsOf(bounds, columns, rows),
    totalPixels: width * height,
    width,
  };
}

type Box = { bottom: number; left: number; right: number; top: number };

function pixelsDiffer(
  a: Uint8ClampedArray,
  ai: number,
  b: Uint8ClampedArray,
  bi: number
) {
  for (let channel = 0; channel < 4; channel += 1)
    if (
      Math.abs((a[ai + channel] as number) - (b[bi + channel] as number)) >
      channelTolerance
    )
      return true;
  return false;
}

/** Joins changed cells that touch (corners included) and gives each group's box. */
function regionsOf(
  bounds: (Box | undefined)[],
  columns: number,
  rows: number
): ImageDifferenceRegion[] {
  const seen = new Uint8Array(bounds.length);
  const groups: Box[] = [];
  for (let start = 0; start < bounds.length; start += 1) {
    if (!bounds[start] || seen[start]) continue;
    const group: Box = { ...(bounds[start] as Box) };
    const pending = [start];
    seen[start] = 1;
    while (pending.length > 0) {
      const cell = pending.pop() as number;
      const box = bounds[cell] as Box;
      group.left = Math.min(group.left, box.left);
      group.right = Math.max(group.right, box.right);
      group.top = Math.min(group.top, box.top);
      group.bottom = Math.max(group.bottom, box.bottom);
      const column = cell % columns;
      const row = (cell - column) / columns;
      for (let dy = -1; dy <= 1; dy += 1)
        for (let dx = -1; dx <= 1; dx += 1) {
          const nextColumn = column + dx;
          const nextRow = row + dy;
          if (nextColumn < 0 || nextColumn >= columns || nextRow < 0 || nextRow >= rows)
            continue;
          const next = nextRow * columns + nextColumn;
          if (!bounds[next] || seen[next]) continue;
          seen[next] = 1;
          pending.push(next);
        }
    }
    groups.push(group);
  }
  const shown =
    groups.length > maxRegions
      ? [
          groups.reduce((all, group) => ({
            bottom: Math.max(all.bottom, group.bottom),
            left: Math.min(all.left, group.left),
            right: Math.max(all.right, group.right),
            top: Math.min(all.top, group.top),
          })),
        ]
      : groups;
  return shown.map(({ bottom, left, right, top }) => ({
    height: bottom - top + 1,
    width: right - left + 1,
    x: left,
    y: top,
  }));
}
