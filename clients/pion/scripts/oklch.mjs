// OKLCH as CSS Color 4 computes it (its sample conversions: sRGB → XYZ D65 → OKLab and back), shared by the token
// generator and mirrored in Pion by packages/comma_tokens/src/theme.pion: the retint a browser applies to Comma's
// neutral tokens (`oklch(from <hex> L' C' var(--comma-theme-h))`, clients/packages/ui/src/tokens/colors/oklch.ts).

const mul = (m, v) => m.map((r) => r[0] * v[0] + r[1] * v[1] + r[2] * v[2]);

export const LIN_SRGB_TO_XYZ = [
  [506752 / 1228815, 87881 / 245763, 12673 / 70218],
  [87098 / 409605, 175762 / 245763, 12673 / 175545],
  [7918 / 409605, 87881 / 737289, 1001167 / 1053270],
];
export const XYZ_TO_LIN_SRGB = [
  [12831 / 3959, -329 / 214, -1974 / 3959],
  [-851781 / 878810, 1648619 / 878810, 36519 / 878810],
  [705 / 12673, -2585 / 12673, 705 / 667],
];
export const XYZ_TO_LMS = [
  [0.819022437996703, 0.3619062600528904, -0.1288737815209879],
  [0.0329836539323885, 0.9292868615863434, 0.0361446663506424],
  [0.0481771893596242, 0.2642395317527308, 0.6335478284694309],
];
export const LMS_TO_OKLAB = [
  [0.210454268309314, 0.7936177747023054, -0.0040720430116193],
  [1.9779985324311684, -2.42859224204858, 0.450593709617411],
  [0.0259040424655478, 0.7827717124575296, -0.8086757549230774],
];
export const LMS_TO_XYZ = [
  [1.2268798758459243, -0.5578149944602171, 0.2813910456659647],
  [-0.0405757452148008, 1.112286803280317, -0.0717110580655164],
  [-0.0763729366746601, -0.4214933324022432, 1.5869240198367816],
];
export const OKLAB_TO_LMS = [
  [1.0, 0.3963377773761749, 0.2158037573099136],
  [1.0, -0.1055613458156586, -0.0638541728258133],
  [1.0, -0.0894841775298119, -1.2914855480194092],
];

const toLinear = (c) => {
  const a = Math.abs(c);
  return a <= 0.04045 ? c / 12.92 : Math.sign(c) * Math.pow((a + 0.055) / 1.055, 2.4);
};
const toGamma = (c) => {
  const a = Math.abs(c);
  return a > 0.0031308 ? Math.sign(c) * (1.055 * Math.pow(a, 1 / 2.4) - 0.055) : 12.92 * c;
};

/** #rrggbb[aa] as [r, g, b, a] in 0..255. */
export const parseHex = (hex) => {
  const m = /^#([0-9a-f]{6})([0-9a-f]{2})?$/i.exec(hex.trim());
  if (!m) throw new Error(`not a colour: ${hex}`);
  const n = Number.parseInt(m[1], 16);
  return [(n >> 16) & 255, (n >> 8) & 255, n & 255, m[2] ? Number.parseInt(m[2], 16) : 255];
};

/** sRGB 0..255 → OKLCH { l, c, h }. */
export const rgbToOklch = ([r, g, b]) => {
  const lin = [r, g, b].map((v) => toLinear(v / 255));
  const lms = mul(XYZ_TO_LMS, mul(LIN_SRGB_TO_XYZ, lin)).map(Math.cbrt);
  const [L, a, bb] = mul(LMS_TO_OKLAB, lms);
  const h = ((Math.atan2(bb, a) * 180) / Math.PI + 360) % 360;
  return { l: L, c: Math.sqrt(a * a + bb * bb), h };
};

/** OKLCH → sRGB 0..255, each channel clipped and rounded. */
export const oklchToRgb = (l, c, h) => {
  const rad = (h * Math.PI) / 180;
  const lms = mul(OKLAB_TO_LMS, [l, c * Math.cos(rad), c * Math.sin(rad)]).map((v) => v * v * v);
  const lin = mul(XYZ_TO_LIN_SRGB, mul(LMS_TO_XYZ, lms));
  return lin.map((v) => Math.round(Math.min(1, Math.max(0, toGamma(v))) * 255));
};

/** Comma's theme sample (oklch.ts): the retint of a token whose own OKLCH lightness is `l0`. */
export const retint = (l0, theme, bounds) => {
  const env = 4 * l0 * (1 - l0);
  const tl = Math.min(bounds.max, Math.max(bounds.min, theme.l));
  const l = Math.min(1, Math.max(0, l0 + (tl - bounds.neutral) * env));
  return oklchToRgb(l, theme.c * env, theme.h);
};
