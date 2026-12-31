/**
 * Where a Space's widgets stand. Two columns: a row holds one Large widget, or
 * one or two Regular ones, and at most one Regular stands by itself. The rows
 * are all that is kept; every place follows from them, the grid's width and how
 * high each Large widget's content stands, in one pass with no DOM read.
 *
 * A move touches two rows at most: a Regular dropped on a Regular trades places
 * with it, and any other drop trades the two rows.
 */

/** Apple HIG widget sizes: Small (1x1), Medium (2x1), Large (2x2). */
export type HomeWidgetSize = "small" | "medium" | "large";
export const homeWidgetSizes: readonly HomeWidgetSize[] = ["small", "medium", "large"];

export interface WidgetPlace {
  readonly id: string;
  readonly size: HomeWidgetSize;
  /** Beside the Regular widget before it, not on a row of its own. */
  readonly beside?: boolean | undefined;
}

export type WidgetRow = readonly WidgetPlace[];

const rowOpen = (row: WidgetRow | undefined): row is WidgetRow =>
  row?.length === 1 && row[0]!.size === "small";

/**
 * Two Regular widgets each on a row of their own share one: the second joins the
 * first, or the row `stay` is in.
 */
function pairLone(rows: readonly WidgetRow[], stay?: string): readonly WidgetRow[] {
  const lone = rows.filter(rowOpen);
  if (lone.length < 2) return rows;
  const out: WidgetRow[] = [];
  const kept = lone.find((row) => row[0]!.id === stay) ?? lone[0]!;
  const rest = lone.filter((row) => row !== kept).map((row) => row[0]!);
  // More than one waiting only in a layout written elsewhere: they pair in order.
  const joined = rest.shift()!;
  for (const row of rows) {
    if (row === kept) out.push([row[0]!, joined]);
    else if (rowOpen(row)) {
      const index = rest.indexOf(row[0]!);
      if (index < 0) continue;
      const [first, second] = rest.splice(index, 2);
      out.push(second ? [first!, second] : [first!]);
    } else out.push(row);
  }
  return out;
}

/** The rows a stored order stands in. */
export function widgetRows(places: readonly WidgetPlace[]): readonly WidgetRow[] {
  const rows: WidgetPlace[][] = [];
  for (const place of places) {
    const last = rows.at(-1);
    if (place.beside && place.size === "small" && rowOpen(last)) last.push(place);
    else rows.push([place]);
  }
  return pairLone(rows);
}

/** The rows as they are stored. */
export function widgetPlaces(rows: readonly WidgetRow[]): WidgetPlace[] {
  return rows.flatMap((row) =>
    row.map(({ id, size }, index) =>
      index > 0 ? { id, size, beside: true } : { id, size }
    )
  );
}

function find(rows: readonly WidgetRow[], id: string) {
  for (const [row, places] of rows.entries()) {
    const col = places.findIndex((place) => place.id === id);
    if (col >= 0) return { row, col, place: places[col]! };
  }
  return undefined;
}

/** `id` dropped on `onto`. The same rows when that changes nothing. */
export function moveWidget(
  rows: readonly WidgetRow[],
  id: string,
  onto: string
): readonly WidgetRow[] {
  const from = find(rows, id);
  const to = find(rows, onto);
  if (!from || !to || id === onto) return rows;
  if (from.place.size === "small" && to.place.size === "small") {
    return rows.map((row) =>
      row.some((place) => place === from.place || place === to.place)
        ? row.map((place) =>
            place === from.place ? to.place : place === to.place ? from.place : place
          )
        : row
    );
  }
  return rows.with(from.row, rows[to.row]!).with(to.row, rows[from.row]!);
}

export function resizeWidget(
  rows: readonly WidgetRow[],
  id: string,
  size: HomeWidgetSize
): readonly WidgetRow[] {
  const at = find(rows, id);
  if (!at || at.place.size === size) return rows;
  const resized = { id, size };
  const others = rows[at.row]!.filter((place) => place !== at.place);
  const split = [[resized], ...(others.length ? [others] : [])];
  return pairLone(rows.toSpliced(at.row, 1, ...split), id);
}

/** A widget come to the grid: on top, where the reader looks first. */
export function insertWidget(
  rows: readonly WidgetRow[],
  { id, size }: WidgetPlace
): readonly WidgetRow[] {
  return pairLone([[{ id, size }], ...rows], id);
}

export function removeWidget(
  rows: readonly WidgetRow[],
  id: string
): readonly WidgetRow[] {
  const at = find(rows, id);
  if (!at) return rows;
  const others = rows[at.row]!.filter((place) => place !== at.place);
  return pairLone(rows.toSpliced(at.row, 1, ...(others.length ? [others] : [])));
}

const sameRows = (left: readonly WidgetRow[], right: readonly WidgetRow[]) =>
  JSON.stringify(widgetPlaces(left)) === JSON.stringify(widgetPlaces(right));

/**
 * `id` put back into the rows as they are now, after it was taken out of
 * `before`: where it stood if nothing moved since, else after what it followed.
 */
export function restoreWidget(
  rows: readonly WidgetRow[],
  before: readonly WidgetRow[],
  id: string
): readonly WidgetRow[] {
  const at = find(before, id);
  if (!at || find(rows, id)) return rows;
  const left = widgetPlaces(before).filter((place) => place.id !== id);
  if (sameRows(rows, widgetRows(left))) return before;
  const { col, place } = at;
  const beside = before[at.row]!.find((other) => other !== place);
  const half = beside ? find(rows, beside.id) : undefined;
  if (half && rowOpen(rows[half.row]))
    return rows.with(half.row, col === 0 ? [place, half.place] : [half.place, place]);
  const above = before
    .slice(0, at.row)
    .flat()
    .map((other) => find(rows, other.id)?.row)
    .findLast((row) => row !== undefined);
  return pairLone(rows.toSpliced(above === undefined ? 0 : above + 1, 0, [place]), id);
}

export type WidgetStep = "left" | "right" | "up" | "down";

/** `id` moved one step by key; the same rows where there is nothing that way. */
export function stepWidget(
  rows: readonly WidgetRow[],
  id: string,
  step: WidgetStep
): readonly WidgetRow[] {
  const at = find(rows, id);
  if (!at) return rows;
  const target =
    step === "left"
      ? rows[at.row]![at.col - 1]
      : step === "right"
        ? rows[at.row]![at.col + 1]
        : (() => {
            const row = rows[at.row + (step === "up" ? -1 : 1)];
            return row && (row[at.col] ?? row[0]);
          })();
  return target ? moveWidget(rows, id, target.id) : rows;
}

export const widgetGap = 12;

/** Minimum height for full-width responsive widgets (`medium` and `large`). */
export const widgetMinFullHeight = 104;

const clamp = (lo: number, value: number, hi: number) =>
  Math.min(hi, Math.max(lo, value));

export interface WidgetRect {
  readonly x: number;
  readonly y: number;
  readonly width: number;
  readonly height: number;
}

/** The side of one cell. */
export const widgetCell = (width: number) => Math.max(0, (width - widgetGap) / 2);

/**
 * Maximum height for a widget of `size` in a grid `width` wide:
 * - `small` (1x1): `clamp(140, cell, 176)`
 * - `medium` (full-width compact): `clamp(154, cell, 188)`
 * - `large` (full-width rich): `clamp(280, width, 380)`
 */
export function widgetMaxHeight(size: HomeWidgetSize, width: number): number {
  const cell = widgetCell(width);
  if (size === "small") return clamp(140, cell, 176);
  if (size === "medium") return clamp(154, cell, 188);
  return clamp(280, width, 380);
}

/**
 * Bounded hybrid responsive widget geometry (1:1 with `comma_app_state/src/home_grid.pion`):
 * - `small`: fixed 1x1 cell capped at `[140, 176]`
 * - `medium`: `[104, maxMedium(width)]` (unmeasured defaults to `maxMedium`)
 * - `large`: `[104, maxLarge(width)]` (cold unmeasured defaults to `maxMedium`, never full `width`)
 */
export function widgetSizeIn(size: HomeWidgetSize, width: number, content = 0) {
  const cell = widgetCell(width);
  if (size === "small") return { width: cell, height: widgetMaxHeight("small", width) };
  if (size === "medium") {
    const maxM = widgetMaxHeight("medium", width);
    return {
      width,
      height: content > 0 ? clamp(widgetMinFullHeight, content, maxM) : maxM,
    };
  }
  const maxL = widgetMaxHeight("large", width);
  return {
    width,
    height:
      content > 0
        ? clamp(widgetMinFullHeight, content, maxL)
        : widgetMaxHeight("medium", width),
  };
}

/** Past the smallest and the largest a widget gives way less. */
const stiffness = 0.2;
const stretched = (value: number, least: number, most: number) =>
  value < least
    ? least - (least - value) * stiffness
    : value > most
      ? most + (value - most) * stiffness
      : value;
/** Content this little higher than a cell says nothing of a pull up or down. */
const leastRise = 32;

/**
 * A widget pulled to `width` by `height`: how large it is drawn, the size it
 * takes if let go there (`small`, `medium`, or `large`), and how far that is
 * from a size it rests at (`soft`, 1 midway).
 */
export function sizeWidget(
  gridWidth: number,
  from: HomeWidgetSize,
  content: number,
  width: number,
  height: number
): { width: number; height: number; size: HomeWidgetSize; soft: number } {
  const cell = widgetCell(gridWidth);
  const hSmall = widgetMaxHeight("small", gridWidth);
  const hMedium = widgetMaxHeight("medium", gridWidth);
  const hLarge = widgetMaxHeight("large", gridWidth);
  const fromH = widgetSizeIn(from, gridWidth, content).height;
  const minH = Math.min(hSmall, fromH);
  const maxH = Math.max(hLarge, fromH);
  const across = stretched(width, cell, gridWidth);
  const down = stretched(height, minH, maxH);
  const shortH = from === "medium" ? fromH : hMedium;
  const tallH = from === "large" ? fromH : hLarge;
  const canRise = tallH - shortH >= leastRise;
  const u = clamp(0, (across - cell) / Math.max(1, gridWidth - cell), 1);
  const v = canRise
    ? clamp(0, (down - shortH) / Math.max(1, tallH - shortH), 1)
    : from === "large"
      ? 1
      : 0;
  let size: HomeWidgetSize;
  if (u > 0.5) size = v > 0.5 ? "large" : "medium";
  else if (v > 0.5) size = from === "large" ? "small" : "large";
  else size = "small";
  const softU = 1 - Math.abs(u - 0.5) * 2;
  const softV = canRise ? 1 - Math.abs(v - 0.5) * 2 : 0;
  return {
    width: across,
    height: down,
    size,
    soft: Math.max(softU, softV),
  };
}

export interface WidgetLayout {
  readonly rects: ReadonlyMap<string, WidgetRect>;
  readonly height: number;
}

export function layoutWidgets(
  rows: readonly WidgetRow[],
  width: number,
  contents: ReadonlyMap<string, number> = new Map()
): WidgetLayout {
  const rects = new Map<string, WidgetRect>();
  let y = 0;
  for (const row of rows) {
    let x = 0;
    let height = 0;
    for (const place of row) {
      const box = widgetSizeIn(
        place.size,
        width,
        place.size !== "small" ? contents.get(place.id) : 0
      );
      rects.set(place.id, { x, y, ...box });
      x += box.width + widgetGap;
      height = box.height;
    }
    y += height + widgetGap;
  }
  return { rects, height: Math.max(0, y - widgetGap) };
}

/**
 * The trailing 1x1 slot where the pure view-layer "New widget" card sits.
 * Never part of `rows`, `layout.rects`, or drag hit-testing.
 * O(1): inspects only the last row and `layout.height`.
 */
export function trailingWidgetSlot(
  rows: readonly WidgetRow[],
  layout: WidgetLayout,
  width: number
): { readonly rect: WidgetRect; readonly height: number } {
  const side = widgetCell(width);
  const h = widgetMaxHeight("small", width);
  const last = rows.at(-1);
  if (last && rowOpen(last)) {
    const lone = layout.rects.get(last[0]!.id);
    if (lone) {
      return {
        rect: {
          x: lone.x + lone.width + widgetGap,
          y: lone.y,
          width: lone.width,
          height: lone.height,
        },
        height: Math.max(layout.height, lone.y + lone.height),
      };
    }
  }
  const y = layout.height > 0 ? layout.height + widgetGap : 0;
  return {
    rect: { x: 0, y, width: side, height: h },
    height: y + h,
  };
}

/** The part of a widget the dragged one's middle has to be over. */
const hitPart = 0.6;

/** The widget a dragged one is over, by where its middle is. */
export function widgetUnder(
  layout: WidgetLayout,
  dragged: string,
  middle: { readonly x: number; readonly y: number }
): string | undefined {
  for (const [id, rect] of layout.rects) {
    if (id === dragged) continue;
    if (
      Math.abs(middle.x - rect.x - rect.width / 2) <= (rect.width * hitPart) / 2 &&
      Math.abs(middle.y - rect.y - rect.height / 2) <= (rect.height * hitPart) / 2
    )
      return id;
  }
  return undefined;
}

/**
 * Hysteresis margin for a drag step across a cell or row span (`span` = neighbor size + gap):
 * large enough to prevent bounce-back jitter, small enough to feel responsive on every card size.
 */
function dragHysteresis(span: number): number {
  if (!(span > 0)) return 0;
  const clamped = Math.min(24, Math.max(8, span * 0.08));
  return Math.min(clamped, span * 0.25);
}

/**
 * Pure drag-reorder solver: given the current `rows`, grid `width`, Large content heights
 * `contents`, the dragged widget `id`, and the dragged card's top-left `(px, py)` in grid
 * coordinates, returns the updated rows after all crossed thresholds.
 *
 * Mirrors `drag_widget_rows` in `comma_app_state/src/home_grid.pion` 1:1.
 */
export function dragWidgetRows(
  rows: readonly WidgetRow[],
  width: number,
  contents: ReadonlyMap<string, number>,
  id: string,
  px: number,
  py: number
): readonly WidgetRow[] {
  const start = find(rows, id);
  if (!start || !(width > 0)) return rows;
  let ra = start.row;
  let ca = start.col;
  const me = start.place;
  const side = widgetCell(width);
  const spanX = side + widgetGap;
  const midX = spanX / 2;
  const hysX = dragHysteresis(spanX);

  let cur = rows;
  const rowH: number[] = [];
  const rowY: number[] = [];
  let accY = 0;
  for (const row of cur) {
    const first = row[0]!;
    const h = widgetSizeIn(
      first.size,
      width,
      first.size !== "small" ? contents.get(first.id) : 0
    ).height;
    rowH.push(h);
    rowY.push(accY);
    accY += h + widgetGap;
  }

  const targetCol = (targetRow: WidgetRow, curCol: number): number => {
    if (targetRow.length <= 1) return 0;
    if (px > midX + hysX) return 1;
    if (px < midX - hysX) return 0;
    return curCol < targetRow.length ? curCol : 0;
  };

  let movedUp = false;
  while (ra > 0) {
    const above = ra - 1;
    const span = rowH[above]! + widgetGap;
    const threshold = rowY[above]! + span / 2 - dragHysteresis(span);
    if (py < threshold) {
      const targetRow = cur[above]!;
      const onto =
        me.size !== "small" || targetRow[0]!.size !== "small"
          ? targetRow[0]!.id
          : targetRow[targetCol(targetRow, ca)]!.id;
      const next = moveWidget(cur, id, onto);
      if (next === cur) break;
      cur = next;
      const hAbove = rowH[above]!;
      const hRa = rowH[ra]!;
      rowH[above] = hRa;
      rowH[ra] = hAbove;
      rowY[ra] = rowY[above]! + hRa + widgetGap;
      ra = above;
      ca = cur[ra]!.findIndex((place) => place.id === id);
      movedUp = true;
    } else {
      break;
    }
  }

  if (!movedUp) {
    while (ra + 1 < cur.length) {
      const below = ra + 1;
      const span = rowH[below]! + widgetGap;
      const threshold = rowY[ra]! + span / 2 + dragHysteresis(span);
      if (py > threshold) {
        const targetRow = cur[below]!;
        const onto =
          me.size !== "small" || targetRow[0]!.size !== "small"
            ? targetRow[0]!.id
            : targetRow[targetCol(targetRow, ca)]!.id;
        const next = moveWidget(cur, id, onto);
        if (next === cur) break;
        cur = next;
        const hRa = rowH[ra]!;
        const hBelow = rowH[below]!;
        rowH[ra] = hBelow;
        rowH[below] = hRa;
        rowY[below] = rowY[ra]! + hBelow + widgetGap;
        ra = below;
        ca = cur[ra]!.findIndex((place) => place.id === id);
      } else {
        break;
      }
    }
  }

  if (me.size === "small" && cur[ra]!.length === 2) {
    if (ca === 0 && px > midX + hysX) cur = moveWidget(cur, id, cur[ra]![1]!.id);
    else if (ca === 1 && px < midX - hysX) cur = moveWidget(cur, id, cur[ra]![0]!.id);
  }

  return cur;
}
