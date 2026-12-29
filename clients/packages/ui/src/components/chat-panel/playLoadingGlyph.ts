/**
 * The play triangle that opens into the loading ring, as one shape: the
 * triangle's outline rounds into a circle while a hole opens in its middle, and
 * the ring that is left is cut and draws back, leaving its three dots behind.
 * Backwards, the ring closes into the triangle.
 *
 * A pure function of how far it is and of the ring's turn, so it goes back from
 * anywhere without a jump. The triangle never turns, only the cut does.
 * Pion draws the same shape (`comma_ui` `play_loading.pion`); both are held to
 * the numbers in their tests.
 */

/** How long the triangle takes to open into the ring, or the ring to close. */
export const PLAY_LOADING_MS = 360;
/** One turn of the ring. */
export const LOADING_TURN_MS = 1000;

const TURN = Math.PI * 2;
/** Directions an outline is told in, clockwise from the top. */
const STEPS = 120;
const MIDDLE = 12;

// The `playFilled` glyph to 0.06 of its 24 units: what a string around three circles encloses, told from `TRIANGLE_X`.
const TRIANGLE_X = 9;
const CORNERS = [
  { x: 6.441, y: 5.642, r: 3.408 },
  { x: 17.4, y: 12, r: 3.627 },
  { x: 6.441, y: 18.358, r: 3.408 },
];

// The `progressRingOutlined` glyph: its line at the width icons have on the screen (1.5 of 20 pixels), and its dots.
const RING_RADIUS = 9.49;
const RING_HALF = 0.9;
const RING_CUT = TURN / 3;
const DOT_RADIUS = 1.128;
const DOTS_AT = 9.37;
const DOTS = [9 / 12, 10 / 12, 11 / 12];

let triangleReach: readonly number[] | undefined;

/** How far the triangle reaches from its middle in each direction. */
function triangle(): readonly number[] {
  triangleReach ??= Array.from({ length: STEPS }, (_, step) => {
    const angle = (step / STEPS) * TURN;
    let reach = Infinity;
    // The nearest of the lines that touch it, one for each side they can touch it from.
    for (let side = -88; side <= 88; side += 1) {
      const normal = angle + (side / 360) * TURN;
      const away = Math.max(
        ...CORNERS.map(
          ({ x, y, r }) =>
            (x - TRIANGLE_X) * Math.sin(normal) - (y - MIDDLE) * Math.cos(normal) + r
        )
      );
      reach = Math.min(reach, away / Math.cos(normal - angle));
    }
    return reach;
  });
  return triangleReach;
}

function ease(from: number, to: number, at: number): number {
  const part = Math.min(1, Math.max(0, (at - from) / (to - from)));
  return part * part * (3 - 2 * part);
}

const mix = (from: number, to: number, part: number) => from + (to - from) * part;

/**
 * The shape as SVG path data in a 24 by 24 box, filled `nonzero`. `open`: 0 the
 * triangle, 1 the ring. `turn`: how far round the ring is, in turns.
 */
export function playLoadingPath(open: number, turn: number): string {
  const round = ease(0, 0.7, open);
  const hole = ease(0.06, 0.7, open);
  const cut = ease(0.42, 1, open) * RING_CUT;
  const reach = triangle();
  const centerX = mix(TRIANGLE_X, MIDDLE, round);
  const start = turn * TURN;
  const outer = (angle: number) => {
    const at = (((angle / TURN) % 1) + 1) % 1;
    const step = Math.floor(at * STEPS);
    const near = mix(
      reach[step % STEPS]!,
      reach[(step + 1) % STEPS]!,
      at * STEPS - step
    );
    return mix(near, RING_RADIUS + RING_HALF, round);
  };
  const inner = (angle: number) => hole * (outer(angle) - 2 * RING_HALF);
  let path = "";
  const contour = (count: number, point: (index: number) => [number, number]) => {
    for (let index = 0; index < count; index += 1) {
      const [x, y] = point(index);
      path += `${index === 0 ? "M" : "L"}${x.toFixed(3)} ${y.toFixed(3)}`;
    }
    path += "Z";
  };
  const at = (angle: number, radius: number): [number, number] => [
    centerX + Math.sin(angle) * radius,
    MIDDLE - Math.cos(angle) * radius,
  ];

  if (cut <= 0) {
    contour(STEPS, (index) => {
      const angle = (index / STEPS) * TURN;
      return at(angle, outer(angle));
    });
    // The other way round, so that it is a hole.
    if (hole > 0) {
      contour(STEPS, (index) => {
        const angle = (-index / STEPS) * TURN;
        return at(angle, inner(angle));
      });
    }
    return path;
  }

  const end = start + TURN - cut;
  const line: [number, number][] = [];
  // A round end, flatter while the cut is too narrow for two whole ones.
  const roundEnd = (angle: number, way: 1 | -1) => {
    const middle = (outer(angle) + inner(angle)) / 2;
    const half = (outer(angle) - inner(angle)) / 2;
    const long = Math.min(half, (cut * middle) / 2);
    for (let index = 1; index < 12; index += 1) {
      const part = (index / 12) * Math.PI;
      line.push(
        at(
          angle + (way * long * Math.sin(part)) / middle,
          middle + way * half * Math.cos(part)
        )
      );
    }
  };
  for (let index = 0; index <= STEPS; index += 1) {
    const angle = mix(start, end, index / STEPS);
    line.push(at(angle, outer(angle)));
  }
  roundEnd(end, 1);
  for (let index = STEPS; index >= 0; index -= 1) {
    const angle = mix(start, end, index / STEPS);
    line.push(at(angle, inner(angle)));
  }
  roundEnd(start, -1);
  contour(line.length, (index) => line[index]!);

  // Each dot comes out of the line as its end passes.
  for (const dot of DOTS) {
    const radius = DOT_RADIUS * ease(TURN - cut, TURN - cut + TURN / 12, dot * TURN);
    if (radius <= 0) continue;
    const [x, y] = at(start + dot * TURN, DOTS_AT);
    contour(24, (index) => {
      const angle = (index / 24) * TURN;
      return [x + Math.sin(angle) * radius, y - Math.cos(angle) * radius];
    });
  }
  return path;
}
