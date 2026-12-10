import { useId } from "react";
import { cx } from "../utils";
import { fileNameExtension } from "./fileType";

/**
 * The paper icon of the desktop file suggestion card (macOS ProactiveFileCardHost
 * `PaperIcon`): a sheet with its top-right corner folded over, a quiet glyph of
 * what the file holds, and its type under it. The geometry is the native
 * drawing's, in points of the card's 28 × 36 sheet, so both draw the same icon.
 */
export type FilePaperGlyph =
  | "audio"
  | "document"
  | "table"
  | "slides"
  | "archive"
  | "video"
  | "image"
  | "design"
  | "code"
  | "font"
  | "blank";

const glyphByExtension = new Map<string, FilePaperGlyph>(
  (
    [
      ["audio", "m4a mp3 wav aac aiff aif flac ogg opus mid midi caf amr wma"],
      ["document", "pdf md markdown txt rtf doc docx pages odt epub tex log"],
      ["table", "xls xlsx csv tsv numbers ods"],
      ["slides", "key ppt pptx odp"],
      ["archive", "zip tar gz tgz bz2 xz 7z rar zst"],
      ["video", "mp4 mov m4v mkv avi webm wmv flv mpg mpeg 3gp"],
      ["image", "png jpg jpeg heic heif gif webp tif tiff bmp avif raw svg ico"],
      ["design", "fig sketch psd ai eps indd aep xd"],
      [
        "code",
        "js mjs cjs ts tsx jsx py rb go rs swift java kt kts c h cpp hpp cc cs php sh zsh json yaml yml toml xml html htm css scss less sql vue dart lua ipynb ex exs",
      ],
      ["font", "ttf otf woff woff2"],
    ] as const
  ).flatMap(([glyph, list]) => list.split(" ").map((type) => [type, glyph] as const))
);

/** The glyph a file type draws; a type it does not know keeps the paper blank. */
export const filePaperGlyph = (type: string): FilePaperGlyph =>
  glyphByExtension.get(type.replace(/[^\p{L}\p{N}]/gu, "").toLowerCase()) ?? "blank";

const W = 28;
const H = 36;
const BLEED = 4;
const corner = W * 0.11;
const fold = W * 0.34;
const tipRadius = W * 0.07;
const glyphSize = W * 0.46;
const stroke = Math.max(1, glyphSize * 0.085);

type Point = readonly [number, number];

const n = (value: number) => Number(value.toFixed(3));

/**
 * A closed polygon whose corners are rounded by tangent arcs, as Core
 * Graphics' `addArc(tangent1End:tangent2End:radius:)` rounds them.
 */
function roundedPolygon(points: readonly Point[], radii: readonly number[]) {
  const count = points.length;
  const corners = points.map((vertex, index) => {
    const previous = points[(index + count - 1) % count]!;
    const next = points[(index + 1) % count]!;
    const toPrevious = [previous[0] - vertex[0], previous[1] - vertex[1]] as const;
    const toNext = [next[0] - vertex[0], next[1] - vertex[1]] as const;
    const lengthPrevious = Math.hypot(...toPrevious);
    const lengthNext = Math.hypot(...toNext);
    const cos =
      (toPrevious[0] * toNext[0] + toPrevious[1] * toNext[1]) /
      (lengthPrevious * lengthNext);
    const radius = radii[index]!;
    const distance = radius / Math.tan(Math.acos(Math.min(1, Math.max(-1, cos))) / 2);
    const turn =
      (vertex[0] - previous[0]) * (next[1] - vertex[1]) -
      (vertex[1] - previous[1]) * (next[0] - vertex[0]);
    return {
      start: [
        vertex[0] + (toPrevious[0] / lengthPrevious) * distance,
        vertex[1] + (toPrevious[1] / lengthPrevious) * distance,
      ] as const,
      end: [
        vertex[0] + (toNext[0] / lengthNext) * distance,
        vertex[1] + (toNext[1] / lengthNext) * distance,
      ] as const,
      radius,
      sweep: turn > 0 ? 1 : 0,
    };
  });
  const last = corners[count - 1]!;
  return [
    `M${n(last.end[0])} ${n(last.end[1])}`,
    ...corners.map(
      ({ start, end, radius, sweep }) =>
        `L${n(start[0])} ${n(start[1])}A${n(radius)} ${n(radius)} 0 0 ${sweep} ${n(end[0])} ${n(end[1])}`
    ),
    "Z",
  ].join("");
}

/**
 * Where the fold meets the top and right edges, the page and the flap share
 * both points exactly, unrounded, so the flap's corners land on the page's
 * edges with no step between them.
 */
const pagePath = roundedPolygon(
  [
    [0, 0],
    [W - fold, 0],
    [W, fold],
    [W, H],
    [0, H],
  ],
  [corner, 0, 0, corner, corner]
);

/** The corner beyond the fold, turned over onto the page, its rounded tip toward the middle. */
const flapPath = roundedPolygon(
  [
    [W - fold, 0],
    [W, fold],
    [W - fold, fold],
  ],
  [0, 0, tipRadius]
);

/** The flap's two inner edges, round its tip: its long side is the page's own edge. */
const flapCrease = (() => {
  const distance = tipRadius / Math.tan(Math.PI / 4);
  const tip: Point = [W - fold, fold];
  return `M${n(tip[0])} 0V${n(tip[1] - distance)}A${n(tipRadius)} ${n(tipRadius)} 0 0 0 ${n(tip[0] + distance)} ${n(tip[1])}H${n(W)}`;
})();

const roundedRect = (
  x: number,
  y: number,
  width: number,
  height: number,
  radius: number
) =>
  roundedPolygon(
    [
      [x, y],
      [x + width, y],
      [x + width, y + height],
      [x, y + height],
    ],
    [radius, radius, radius, radius]
  );

function Glyph({
  glyph,
  cx: x,
  cy: y,
}: {
  glyph: FilePaperGlyph;
  cx: number;
  cy: number;
}) {
  const size = glyphSize;
  const left = x - size / 2;
  const line = {
    fill: "none",
    stroke: "var(--file-paper-glyph)",
    strokeWidth: n(stroke),
    strokeLinecap: "round",
    strokeLinejoin: "round",
  } as const;
  const ink = { fill: "var(--file-paper-glyph)" } as const;
  const inset = stroke / 2;
  switch (glyph) {
    case "audio": {
      const heights = [0.32, 0.58, 0.84, 1, 0.76, 0.54, 0.3];
      const bar = size * 0.078;
      const gap = (size * 1.02 - bar * heights.length) / (heights.length - 1);
      const total = bar * heights.length + gap * (heights.length - 1);
      return (
        <g {...ink}>
          {heights.map((share, index) => (
            <rect
              height={n(size * share)}
              key={index}
              rx={n(bar / 2)}
              width={n(bar)}
              x={n(x - total / 2 + index * (bar + gap))}
              y={n(y - (size * share) / 2)}
            />
          ))}
        </g>
      );
    }
    case "document": {
      // Lines of text, the last one short, clear of the folded corner.
      const widths = [0.84, 0.84, 0.84, 0.5];
      const step = size * 0.25;
      const top = y - (step * (widths.length - 1)) / 2;
      const start = x - size * 0.42 + inset;
      return (
        <path
          {...line}
          d={widths
            .map(
              (share, index) =>
                `M${n(start)} ${n(top + index * step)}H${n(start + (size - stroke) * share)}`
            )
            .join("")}
        />
      );
    }
    case "table": {
      const frame = {
        x: left + inset,
        y: y - size * 0.4 + inset,
        w: size - stroke,
        h: size * 0.8 - stroke,
      };
      const column = frame.x + frame.w * 0.38;
      return (
        <path
          {...line}
          d={`${roundedRect(frame.x, frame.y, frame.w, frame.h, size * 0.12)}M${n(frame.x)} ${n(frame.y + frame.h / 3)}H${n(frame.x + frame.w)}M${n(frame.x)} ${n(frame.y + (frame.h * 2) / 3)}H${n(frame.x + frame.w)}M${n(column)} ${n(frame.y)}V${n(frame.y + frame.h)}`}
        />
      );
    }
    case "slides": {
      const screen = {
        x: left + inset,
        y: y - size * 0.44 + inset,
        w: size - stroke,
        h: size * 0.64 - stroke,
      };
      return (
        <path
          {...line}
          d={`${roundedRect(screen.x, screen.y, screen.w, screen.h, size * 0.1)}M${n(x)} ${n(screen.y + screen.h)}V${n(y + size * 0.4)}M${n(x - size * 0.2)} ${n(y + size * 0.4)}H${n(x + size * 0.2)}`}
        />
      );
    }
    case "archive": {
      const tooth = { w: size * 0.2, h: size * 0.11 };
      const top = y - size * 0.52;
      const pullTop = top + 5 * size * 0.14 + size * 0.02;
      const pull = {
        x: x - size * 0.17 + inset,
        y: pullTop + inset,
        w: size * 0.34 - stroke,
        h: size * 0.36 - stroke,
      };
      return (
        <g>
          <g {...ink}>
            {[0, 1, 2, 3, 4].map((row) => (
              <rect
                height={n(tooth.h)}
                key={row}
                rx={n(tooth.h * 0.3)}
                width={n(tooth.w)}
                x={n(row % 2 === 0 ? x - tooth.w : x)}
                y={n(top + row * size * 0.14)}
              />
            ))}
          </g>
          <path
            {...line}
            d={`${roundedRect(pull.x, pull.y, pull.w, pull.h, size * 0.08)}M${n(x)} ${n(pull.y + pull.h * 0.42)}V${n(pull.y + pull.h * 0.76)}`}
          />
        </g>
      );
    }
    case "video": {
      const height = size * 0.4;
      return (
        <g>
          <circle {...line} cx={n(x)} cy={n(y)} r={n(size / 2 - inset)} />
          <path
            {...ink}
            d={roundedPolygon(
              [
                [x - height * 0.36, y - height / 2],
                [x + height * 0.5, y],
                [x - height * 0.36, y + height / 2],
              ],
              [size * 0.05, size * 0.05, size * 0.05]
            )}
          />
        </g>
      );
    }
    case "image": {
      const frame = {
        x: left + inset,
        y: y - size * 0.4 + inset,
        w: size - stroke,
        h: size * 0.8 - stroke,
      };
      const hills: Point[] = [
        [0.12, 0.84],
        [0.4, 0.5],
        [0.58, 0.7],
        [0.7, 0.58],
        [0.88, 0.84],
      ];
      return (
        <g>
          <path
            {...line}
            d={roundedRect(frame.x, frame.y, frame.w, frame.h, size * 0.13)}
          />
          <path
            {...line}
            d={hills
              .map(
                ([px, py], index) =>
                  `${index === 0 ? "M" : "L"}${n(frame.x + frame.w * px)} ${n(frame.y + frame.h * py)}`
              )
              .join("")}
          />
          <circle
            {...ink}
            cx={n(frame.x + frame.w * 0.7)}
            cy={n(frame.y + frame.h * 0.3)}
            r={n(size * 0.085)}
          />
        </g>
      );
    }
    case "design": {
      const side = size * 0.6;
      return (
        <g {...line}>
          <circle
            cx={n(left + side / 2)}
            cy={n(y - size / 2 + size * 0.04 + side / 2)}
            r={n(side / 2 - inset)}
          />
          <path
            d={roundedRect(
              left + size - side + inset,
              y + size / 2 - side - size * 0.04 + inset,
              side - stroke,
              side - stroke,
              side * 0.18
            )}
          />
        </g>
      );
    }
    case "code":
      return (
        <path
          {...line}
          d={`M${n(x - size * 0.2)} ${n(y - size * 0.27)}L${n(x - size * 0.47)} ${n(y)}L${n(x - size * 0.2)} ${n(y + size * 0.27)}M${n(x + size * 0.2)} ${n(y - size * 0.27)}L${n(x + size * 0.47)} ${n(y)}L${n(x + size * 0.2)} ${n(y + size * 0.27)}M${n(x + size * 0.08)} ${n(y - size * 0.36)}L${n(x - size * 0.08)} ${n(y + size * 0.36)}`}
        />
      );
    case "font":
      return (
        <text
          dominantBaseline="central"
          fill="var(--file-paper-glyph)"
          fontSize={n(size * 0.78)}
          fontWeight={600}
          textAnchor="middle"
          x={n(x)}
          y={n(y)}
        >
          Aa
        </text>
      );
    case "blank":
      return null;
  }
}

const shortNames: Readonly<Record<string, string>> = {
  JPEG: "JPG",
  TIFF: "TIF",
  MARKDOWN: "MD",
  MPEG: "MPG",
  YAML: "YML",
  TEXT: "TXT",
};

/**
 * The type as written under the glyph: four capitals at most. A longer type
 * is written by its usual short name (`MARKDOWN` as `MD`), or not at all: a
 * cut-off name (`MARKDO`) reads as a fault. As the desktop card writes it.
 */
export const filePaperLabel = (type: string) => {
  const upper = type.replace(/[^\p{L}\p{N}]/gu, "").toUpperCase();
  const label = shortNames[upper] ?? upper;
  return label.length <= 4 ? label : "";
};

export interface FilePaperIconProps {
  /** The file's type is read from its name; `type` names it when the name has none. */
  fileName: string;
  type?: string;
  className?: string;
}

/** A document as a sheet of paper, drawn the way the desktop suggestion card draws it. */
export const FilePaperIcon = ({ fileName, type, className }: FilePaperIconProps) => {
  const id = useId();
  const full = (type ?? fileNameExtension(fileName) ?? "")
    .replace(/[^\p{L}\p{N}]/gu, "")
    .toUpperCase();
  const glyph = filePaperGlyph(full);
  const label = filePaperLabel(full);
  const ids = {
    page: `${id}-page`,
    flap: `${id}-flap`,
    clip: `${id}-clip`,
    blur: `${id}-blur`,
    shadow: `${id}-shadow`,
  };
  return (
    <svg
      aria-hidden
      className={cx("comma-file-paper-icon", className)}
      data-file-glyph={glyph}
      fill="none"
      viewBox={`${-BLEED} ${-BLEED} ${W + BLEED * 2} ${H + BLEED * 2}`}
    >
      <defs>
        <linearGradient
          gradientUnits="userSpaceOnUse"
          id={ids.page}
          x1={0}
          x2={0}
          y1={0}
          y2={H}
        >
          <stop offset="0" style={{ stopColor: "var(--file-paper-top)" }} />
          <stop offset="1" style={{ stopColor: "var(--file-paper-bottom)" }} />
        </linearGradient>
        <linearGradient
          gradientUnits="userSpaceOnUse"
          id={ids.flap}
          x1={n(W - fold / 2)}
          x2={n(W - fold)}
          y1={n(fold / 2)}
          y2={n(fold)}
        >
          <stop offset="0" style={{ stopColor: "var(--file-paper-flap-fold)" }} />
          <stop offset="1" style={{ stopColor: "var(--file-paper-flap-tip)" }} />
        </linearGradient>
        <clipPath id={ids.clip}>
          <path d={pagePath} />
        </clipPath>
        <filter
          colorInterpolationFilters="sRGB"
          height="140%"
          id={ids.shadow}
          width="140%"
          x="-20%"
          y="-20%"
        >
          <feDropShadow
            dx="0"
            dy="0.75"
            stdDeviation="0.75"
            style={{ floodColor: "var(--file-paper-shadow)" }}
          />
          <feDropShadow
            dx="0"
            dy="0.25"
            stdDeviation="0.2"
            style={{ floodColor: "var(--file-paper-contact)" }}
          />
        </filter>
        <filter height="200%" id={ids.blur} width="200%" x="-50%" y="-50%">
          <feGaussianBlur stdDeviation={n(W * 0.025)} />
        </filter>
      </defs>
      <path d={pagePath} fill={`url(#${ids.page})`} filter={`url(#${ids.shadow})`} />
      <Glyph cx={W / 2} cy={H * (label ? 0.48 : 0.5)} glyph={glyph} />
      {label ? (
        <text
          dominantBaseline="central"
          fill="var(--file-paper-label)"
          fontSize={5.5}
          fontWeight={600}
          letterSpacing={0.11}
          textAnchor="middle"
          x={W / 2}
          y={n(H * 0.835)}
        >
          {label}
        </text>
      ) : null}
      <g clipPath={`url(#${ids.clip})`}>
        <path
          d={flapPath}
          fill="var(--file-paper-flap-shadow)"
          filter={`url(#${ids.blur})`}
          transform={`translate(${n(-W * 0.02)} ${n(W * 0.04)})`}
        />
      </g>
      <path d={flapPath} fill={`url(#${ids.flap})`} />
      <path d={pagePath} stroke="var(--file-paper-edge)" strokeWidth={0.5} />
      <path d={flapCrease} stroke="var(--file-paper-flap-edge)" strokeWidth={0.5} />
    </svg>
  );
};
