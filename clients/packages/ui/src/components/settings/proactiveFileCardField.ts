/**
 * The field behind the desktop suggestion, as ProactiveFileCardHost draws it
 * (FieldMetrics in FeatherField.swift), for the Settings preview: the same
 * geometry and curves, one CSS pixel a point. The suggestion sits above the
 * message box, so the field reaches 36pt past its content to the sides and
 * above, and 8pt toward the box, where it ends 2pt short of it.
 */
export const FIELD = {
  /** The blur's radius at full strength. */
  blurRadius: 12,
  apron: 36,
  nearApron: 8,
  /** Toward the box the blur starts to fade this far inside the content. */
  coreInset: 12,
  /** And the halo, from the words' baseline. */
  haloInset: 8,
  /** How far the halo around the words reaches, within the field. */
  haloReach: 28,
  contentHeight: 44,
} as const;

/** The integral of smoothstep, x³ - x⁴/2: how the ramp's slope rises. */
const rise = (x: number) => x * x * x - (x * x * x * x) / 2;

/**
 * 0 → 1 on a C² curve with a straight middle: its slope eases in and out
 * smoothly (zero at both ends) and never exceeds 4/3.
 */
export const ramp = (t: number) => {
  const a = 0.25;
  const peak = 1 / (1 - a);
  // The slope rises as a smoothstep over the first `a`, holds, and falls the
  // same way.
  if (t <= 0) return 0;
  if (t >= 1) return 1;
  if (t < a) return peak * a * rise(t / a);
  if (t > 1 - a) return 1 - peak * a * rise((1 - t) / a);
  return peak * (a / 2 + (t - a));
};

export type FieldMask = "blur" | "edge" | "halo" | "tint";

/**
 * A mask's strength at a point of the field, in pixels from the field's
 * top-left corner, for content `width` wide whose words start at `textX`.
 * `blur` is how much of the full radius blurs there, `edge` the blur's own
 * alpha (1 but for the outermost band), `halo` where the words' lift shows,
 * `tint` how much of the grey mist shows.
 */
export const fieldStrength = (
  mask: FieldMask,
  x: number,
  y: number,
  width: number,
  textX: number
) => {
  const { apron, nearApron, contentHeight: height } = FIELD;
  const left = apron;
  const top = apron;
  // Toward the box: a fade from inside the content to the field's edge.
  const inset = mask === "halo" ? FIELD.haloInset : FIELD.coreInset;
  const towardBox = y - (top + height - inset);
  const boxSide = towardBox > 0 ? 1 - ramp(towardBox / (inset + nearApron)) : 1;
  if (mask === "halo") {
    // A rounded box around the words, the action and the ×.
    const core = {
      x: left + textX - 2,
      y: top + 5,
      width: width - textX + 4,
      height: height - 10,
    };
    const corner = 10;
    const dx = Math.max(core.x + corner - x, x - (core.x + core.width - corner), 0);
    const dy = Math.max(core.y + corner - y, y - (core.y + core.height - corner), 0);
    const d = Math.max(Math.hypot(dx, dy) - corner, 0);
    return (1 - ramp(d / FIELD.haloReach)) * boxSide;
  }
  // Distance from the content's capsule: its spine runs along the middle, a
  // half height in from each end, so every line of equal strength is rounded.
  const radius = height / 2;
  const spineX = Math.min(Math.max(x, left + radius), left + width - radius);
  const d = Math.max(Math.hypot(x - spineX, y - (top + radius)) - radius, 0);
  if (mask === "edge") {
    return (1 - ramp(Math.max(0, (d / apron - 0.8) / 0.2))) * boxSide;
  }
  // The mist: the same curve unsquared, so it holds the blur's outer band.
  if (mask === "tint") return (1 - ramp(d / apron)) * boxSide;
  // Squared: the blur sets in slowly at its outer edge.
  const fade = 1 - ramp(d / apron);
  return fade * fade * boxSide;
};

/**
 * CSS cannot vary a blur's radius across an element, so the preview stacks
 * blurs: each layer blurs what the ones below it show, so their radii add up
 * as √Σr² to these steps, and each shows where the field's radius has passed
 * the step below its own.
 */
const BLUR_STEPS = [1.5, 3, 6, FIELD.blurRadius] as const;

export interface FieldMasks {
  /** The stacked blurs, bottom first: each one's own radius and where it shows (a data URL). */
  blur: Array<{ radius: number; mask: string }>;
  /** Where the words' lift shows (a data URL). */
  halo: string;
  /** How much of the grey mist shows (a data URL). */
  tint: string;
}

/**
 * The field's masks for content `width` wide whose words start at `textX`,
 * one pixel a point; undefined where nothing can draw them (no canvas).
 */
export const fieldMasks = (width: number, textX: number): FieldMasks | undefined => {
  const columns = Math.ceil(width + FIELD.apron * 2);
  const rows = FIELD.apron + FIELD.contentHeight + FIELD.nearApron;
  const canvas = document.createElement("canvas");
  canvas.width = columns;
  canvas.height = rows;
  const context = canvas.getContext?.("2d");
  if (!context) return undefined;
  const layers = BLUR_STEPS.map((step, index) => {
    const below = BLUR_STEPS[index - 1] ?? 0;
    return {
      step,
      below,
      radius: Math.sqrt(step ** 2 - below ** 2),
      image: context.createImageData(columns, rows),
    };
  });
  const halo = context.createImageData(columns, rows);
  const tint = context.createImageData(columns, rows);
  for (let row = 0; row < rows; row += 1) {
    for (let column = 0; column < columns; column += 1) {
      const x = column + 0.5;
      const y = row + 0.5;
      const offset = (row * columns + column) * 4 + 3;
      const radius = FIELD.blurRadius * fieldStrength("blur", x, y, width, textX);
      const edge = fieldStrength("edge", x, y, width, textX);
      for (const layer of layers) {
        const share = Math.min(
          Math.max((radius - layer.below) / (layer.step - layer.below), 0),
          1
        );
        layer.image.data[offset] = Math.round(share * edge * 255);
      }
      halo.data[offset] = Math.round(fieldStrength("halo", x, y, width, textX) * 255);
      tint.data[offset] = Math.round(fieldStrength("tint", x, y, width, textX) * 255);
    }
  }
  const url = (image: ImageData) => {
    context.putImageData(image, 0, 0);
    return canvas.toDataURL();
  };
  return {
    blur: layers.map((layer) => ({ radius: layer.radius, mask: url(layer.image) })),
    halo: url(halo),
    tint: url(tint),
  };
};
