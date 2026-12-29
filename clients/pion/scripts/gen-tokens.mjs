// Writes packages/comma_tokens/src/tokens_made.pion: Comma's design tokens for Pion, read from the neutral SSOT
// (clients/shared/tokens, which clients/packages/ui also re-exports and generates theme.css from). No number in
// the Pion packages is typed by hand: a value Comma's tokens lack is added there first.
//
//   node clients/pion/scripts/gen-tokens.mjs [--check]
//
// Colours are what a browser shows for theme.css at Comma's default theme: a neutral token (a grey of the light or
// dark palette, and the four surface backgrounds) is drawn through `oklch(from <hex> L' C' H)` (colors/oklch.ts), so
// its value here is that retint, worked out as CSS Color 4 does (oklch.mjs). `colors_for` remakes them for any theme
// sample (Theme Studio), from each token's own hex and OKLCH lightness.
import { dbl, emit, ident, importClient, snake, str } from "./lib.mjs";
import { parseHex, retint, rgbToOklch } from "./oklch.mjs";

const T = "shared/tokens";
const colors = await importClient(`${T}/colors/index.ts`);
const type = await importClient(`${T}/typography.ts`);
const space = await importClient(`${T}/spacing.ts`);
const round = await importClient(`${T}/radius.ts`);
const borders = await importClient(`${T}/borders.ts`);
const effects = await importClient(`${T}/effects.ts`);
const motion = await importClient(`${T}/motion.ts`);
const icons = await importClient(`${T}/icons.ts`);
const layout = await importClient(`${T}/layout/index.ts`);

// ---- the theme sample (generate-css.ts: the light grey 500's hue and chroma gain, identity lightness)
const bounds = {
  min: colors.commaThemeLightnessMin,
  max: colors.commaThemeLightnessMax,
  neutral: colors.commaThemeLightnessNeutral,
};
const seed = colors.hexToOklch(colors.grayLightMode[500] ?? colors.grayLightMode[900]);
const signalHue = colors.hexToOklch("#0c55ff").h;
const theme = {
  h: seed.c < 1e-7 ? signalHue : seed.h,
  c: colors.oklchChromaGainFromSample(seed.c, seed.l),
  l: colors.commaThemeLightnessNeutral,
};

const neutral = new Set(
  [...Object.values(colors.grayLightMode), ...Object.values(colors.grayDarkMode)].map((h) => h.toLowerCase()),
);
const surfaces = new Set(["primary", "popupPrimary", "popupSecondary", "window"]);

const hex8 = ([r, g, b, a]) =>
  `0x${[r, g, b, a].map((n) => n.toString(16).padStart(2, "0")).join("").toUpperCase()}L`;

/** A token's colour as theme.css draws it: { value (default theme), hex (its own), l0 (its OKLCH L) or null }. */
const color = (hex, forced) => {
  const rgba = parseHex(hex);
  if (!(forced || neutral.has(hex.toLowerCase()))) return { value: hex8(rgba), hex: hex8(rgba), l0: null };
  const l0 = rgbToOklch(rgba).l;
  return { value: hex8([...retint(l0, theme, bounds), rgba[3]]), hex: hex8(rgba), l0 };
};

/** One appearance's colours, flattened: semantic groups by short names, components by theirs. */
const flat = (semantic, components) => {
  const out = new Map();
  const short = { text: "text", border: "border", foreground: "fg", background: "bg" };
  for (const [g, o] of Object.entries(semantic)) {
    for (const [k, v] of Object.entries(o)) out.set(ident([short[g] ?? g, k]), color(v, g === "background" && surfaces.has(k)));
  }
  const walk = (o, path) => {
    for (const [k, v] of Object.entries(o)) {
      if (typeof v === "string") out.set(ident([...path, k]), color(v, false));
      else if (v && typeof v === "object") walk(v, [...path, k]);
    }
  };
  walk(components, []);
  return out;
};
const light = flat(colors.semantic, colors.components);
const dark = flat(colors.semanticDark, colors.componentsDark);
const keys = [...new Set([...light.keys(), ...dark.keys()])];
// (said in one appearance only: Comma's CSS keeps the other appearance's value there, as theme.css's :root does)
for (const k of keys) {
  if (!light.has(k)) light.set(k, dark.get(k));
  if (!dark.has(k)) dark.set(k, light.get(k));
}

// ---- CSS values
const rgbaCss = (s) => {
  const m = /rgba\(\s*(\d+),\s*(\d+),\s*(\d+),\s*([\d.]+)\s*\)/.exec(s);
  if (!m) throw new Error(`not an rgba(): ${s}`);
  return hex8([Number(m[1]), Number(m[2]), Number(m[3]), Math.round(Number(m[4]) * 255)]);
};
const px = (s) => Number(String(s).replace(/px$/, ""));
/** Every layer of a CSS box-shadow, in order (the first on top). */
const layers = (s) =>
  s
    .split(/,(?![^(]*\))/)
    .map((l) => l.trim())
    .map((l) => {
      const m = /^(-?[\d.]+(?:px)?)\s+(-?[\d.]+(?:px)?)\s+(-?[\d.]+(?:px)?)\s+(-?[\d.]+(?:px)?)\s+(rgba\(.*\))$/.exec(l);
      if (!m) throw new Error(`not a shadow layer: ${l}`);
      return { x: px(m[1]), y: px(m[2]), blur: px(m[3]), spread: px(m[4]), color: rgbaCss(m[5]) };
    });
const bezier = (s) => {
  const named = {
    ease: [0.25, 0.1, 0.25, 1],
    "ease-in": [0.42, 0, 1, 1],
    "ease-out": [0, 0, 0.58, 1],
    "ease-in-out": [0.42, 0, 0.58, 1],
    linear: [0, 0, 1, 1],
  };
  const m = /^cubic-bezier\(([^)]*)\)$/.exec(s);
  const v = m ? m[1].split(",").map(Number) : named[s];
  if (!v || v.length !== 4 || v.some(Number.isNaN)) throw new Error(`not an easing: ${s}`);
  return `Bezier::{ x1: ${dbl(v[0])}, y1: ${dbl(v[1])}, x2: ${dbl(v[2])}, y2: ${dbl(v[3])} }`;
};
const ems = (s) => {
  const m = /^(-?[\d.]+)em$/.exec(s);
  if (!m) throw new Error(`not ems: ${s}`);
  return dbl(Number(m[1]));
};

// ---- the file
const out = [];
const say = (s = "") => out.push(s);
const doc = (s) => {
  say();
  say("///|");
  if (s) say(`/// ${s}`);
};
let count = 0;
const scalars = (prefix, obj, what, typ = "Double", fmt = dbl) => {
  for (const [k, v] of Object.entries(obj)) {
    if (typeof v !== "number") continue;
    doc(`${what} \`${k}\`.`);
    say(`pub let ${ident([prefix, k])} : ${typ} = ${fmt(v)}`);
    count++;
  }
};

say("// GENERATED by clients/pion/scripts/gen-tokens.mjs from clients/shared/tokens. Do not edit:");
say("// change the tokens there and run the script again (CI runs it with --check).");

// colours
doc("Comma's colours in one appearance: semantic `text_`, `border_`, `fg_`, `bg_` and the components' by name, each");
say("/// 0xRRGGBBAA as theme.css draws it at the default theme sample (`light`, `dark`; `colors_for` any other).");
say("pub struct Colors {");
for (const k of keys) say(`  ${k} : Int64`);
say("}");
for (const [name, m] of [["light", light], ["dark", dark]]) {
  doc(`Comma's colours, ${name} mode, at the default theme sample.`);
  say(`pub let ${name} : Colors = Colors::{`);
  for (const k of keys) say(`  ${k}: ${m.get(k).value},`);
  say("}");
}
doc("Comma's colours in one appearance (`dark_mode`) for the theme sample `t`: each neutral token retinted from its");
say("/// own hex and OKLCH lightness (theme.pion `retint`), the rest as said.");
say("pub fn colors_for(dark_mode : Bool, t : Theme) -> Colors {");
say("  if dark_mode {");
for (const [m, close] of [[dark, "  } else {"], [light, "  }"]]) {
  say("    Colors::{");
  for (const k of keys) {
    const c = m.get(k);
    say(`      ${k}: ${c.l0 === null ? c.value : `retint(t, ${c.hex}, ${dbl(Number(c.l0.toFixed(12)))})`},`);
  }
  say("    }");
  say(close);
}
say("}");

// the theme sample
doc("The default theme sample (generate-css.ts): the light grey 500's hue and chroma gain, identity lightness.");
say(`pub let default_theme : Theme = Theme::{ h: ${dbl(Number(theme.h.toFixed(12)))}, c: ${dbl(Number(theme.c.toFixed(12)))}, l: ${dbl(theme.l)} }`);
scalars("theme", {
  chromaGainMax: colors.commaThemeChromaGainMax,
  lightnessNeutral: colors.commaThemeLightnessNeutral,
  lightnessMin: colors.commaThemeLightnessMin,
  lightnessMax: colors.commaThemeLightnessMax,
}, "oklch.ts");

// palettes
for (const [family, steps] of Object.entries(colors.palettes)) {
  for (const [step, hex] of Object.entries(steps)) {
    if (typeof hex !== "string") continue;
    doc(`Palette ${family} ${step} (as theme.css draws it: a neutral grey retinted).`);
    say(`pub let ${ident(["palette", family, step])} : Int64 = ${color(hex, false).value}`);
    count++;
  }
}

// type
doc("A role of type: size and line height in px, letter spacing in ems.");
say("pub struct TypeRole {");
say("  size : Double");
say("  line : Double");
say("  tracking : Double");
say("}");
for (const [set, prefix] of [[type.compactTypeScale, "type"], [type.typeScale, "type_scale"]]) {
  for (const [k, v] of Object.entries(set)) {
    doc(`typography.ts ${prefix === "type" ? "compactTypeScale" : "typeScale"}.${k}.`);
    say(`pub let ${ident([prefix, k])} : TypeRole = TypeRole::{ size: ${dbl(v.fontSize)}, line: ${dbl(v.lineHeight)}, tracking: ${ems(v.letterSpacing)} }`);
    count++;
  }
}
scalars("weight", type.fontWeight, "fontWeight", "Int", (n) => String(n));
for (const [k, v] of Object.entries(type.fontFamily)) {
  doc(`fontFamily.${k} (CSS font stack).`);
  say(`pub let ${ident(["font_family", k])} : String = ${str(v)}`);
  count++;
}

// space, sizes, corners, borders
scalars("space", space.spacing, "spacing");
scalars("width", space.width, "width");
scalars("container", space.container, "container");
scalars("radius", round.radius, "radius");
scalars("border_width", borders.borderWidth, "borderWidth");
scalars("backdrop_blur", effects.backdropBlur, "backdropBlur");
scalars("opacity", effects.opacity, "opacity");
scalars("z_index", effects.zIndex, "zIndex", "Int", (n) => String(n));
scalars("icon", { strokeWidth: icons.iconStrokeWidth }, "iconStrokeWidth");
for (const [name, set] of Object.entries(layout)) {
  if (!name.endsWith("Layout")) continue;
  scalars(name.replace(/Layout$/, ""), set, name);
}
scalars("shell_ink", layout.shellInk, "shellInk (%)");

// effects
doc("One layer of a CSS box-shadow (px; `color` 0xRRGGBBAA). `blur` is CSS's blur radius (a Gaussian of σ = blur/2).");
say("pub struct ShadowLayer {");
for (const f of ["x", "y", "blur", "spread"]) say(`  ${f} : Double`);
say("  color : Int64");
say("}");
const shadowArr = (s) =>
  `[${layers(s).map((l) => `ShadowLayer::{ x: ${dbl(l.x)}, y: ${dbl(l.y)}, blur: ${dbl(l.blur)}, spread: ${dbl(l.spread)}, color: ${l.color} }`).join(", ")}]`;
for (const [prefix, set] of [["shadow", effects.shadow], ["shadow_dark", effects.shadowDark], ["focus_ring", effects.focusRing], ["focus_ring_dark", effects.focusRingDark]]) {
  for (const [k, v] of Object.entries(set)) {
    doc(`effects.ts ${prefix} ${k}: every layer, the first on top.`);
    say(`pub fn ${ident([prefix, k])}() -> Array[ShadowLayer] { ${shadowArr(v)} }`);
    count++;
  }
}

// motion
doc("A CSS cubic-bezier easing.");
say("pub struct Bezier {");
for (const f of ["x1", "y1", "x2", "y2"]) say(`  ${f} : Double`);
say("}");
scalars("ms", motion.motionDuration, "motionDuration (ms)");
for (const [k, v] of Object.entries(motion.motionEasing)) {
  doc(`motionEasing.${k} (${v}).`);
  say(`pub let ${ident(["ease", k])} : Bezier = ${bezier(v)}`);
  count++;
}
scalars("motion_scale", motion.motionScale, "motionScale");
scalars("motion_distance", motion.motionDistance, "motionDistance (px)");
scalars("motion_rotate", motion.motionRotate, "motionRotate (deg)");
scalars("motion_blur", motion.motionBlur, "motionBlur (px)");
scalars("motion_loop_rate", { hz: motion.motionLoopRate }, "motionLoopRate");
for (const name of ["motionLoginCodeError", "motionMascotElastic", "motionRailFold", "motionNotchResize"]) {
  scalars(snake(name), motion[name], name);
}
for (const [part, v] of Object.entries(motion.motionMessageSend)) {
  scalars(ident(["motion_message_send", part]), v, `motionMessageSend.${part}`);
}
// (a widget being made: its numbers, and by the card's size its columns and its scenes, each pen (path, to, bars))
scalars("motion_widget_grid", motion.motionWidgetGrid, "motionWidgetGrid");
scalars("motion_widget_cast", motion.motionWidgetCast, "motionWidgetCast");
for (const size of ["regular", "large"]) {
  const { columns, scenes } = motion.motionWidgetGrid[size];
  const tuple = (v) => `(${v.map(dbl).join(", ")})`;
  scalars(`motion_widget_grid_${size}`, { columns }, `motionWidgetGrid.${size}`);
  doc(`motionWidgetGrid.${size} \`scenes\`: each its pens, a pen (path, to, bars).`);
  say(`pub let motion_widget_grid_${size}_scenes : Array[Array[(Array[(Double, Double)], (Double, Double), Array[(Double, Double, Double)])]] = [`);
  for (const pens of scenes) say(`  [${pens.map(({ path, to, bars }) => `([${path.map(tuple).join(", ")}], ${tuple(to)}, [${bars.map(tuple).join(", ")}])`).join(", ")}],`);
  say("]");
  count++;
}
// (the cleared deck's burst: its numbers, and its ranges as (least, most))
scalars("motion_routine_cleared", motion.motionRoutineCleared, "motionRoutineCleared");
for (const [k, v] of Object.entries(motion.motionRoutineCleared)) {
  if (!Array.isArray(v)) continue;
  doc(`motionRoutineCleared \`${k}\` (least, most).`);
  say(`pub let ${ident(["motion_routine_cleared", k])} : (Double, Double) = (${dbl(v[0])}, ${dbl(v[1])})`);
  count++;
}


// ---- component constants of styles.css: the `:root` custom properties of its `@layer components` (durations,
// curves, sizes the components' CSS reads) and their dark overrides, as `css_<name>`; colours as `fn(dark)`.
{
  const { readFileSync } = await import("node:fs");
  const { resolve } = await import("node:path");
  const { clientsDir } = await import("./lib.mjs");
  const { kebab } = await importClient(`${T}/naming.ts`);
  const css = readFileSync(resolve(clientsDir, "shared/tokens/component-vars.css"), "utf8").replace(/\/\*[\s\S]*?\*\//g, "");
  const block = (start) => {
    const i = css.indexOf(start);
    if (i < 0) throw new Error(`gen-tokens: styles.css has no ${start}`);
    let depth = 0;
    for (let j = css.indexOf("{", i); j < css.length; j++) {
      if (css[j] === "{") depth++;
      else if (css[j] === "}" && --depth === 0) return css.slice(css.indexOf("{", i) + 1, j);
    }
    throw new Error("gen-tokens: unbalanced styles.css");
  };
  const decls = (text) => {
    const out = new Map();
    for (const m of text.matchAll(/--([a-z0-9-]+)\s*:\s*([^;]+);/g)) out.set(m[1], m[2].replace(/\s+/g, " ").replace(/\(\s+/g, "(").replace(/\s+\)/g, ")").trim());
    return out;
  };
  const layer = block("@layer components {");
  const rootDecls = decls(block.call(null, "@layer components {").slice(0, layer.indexOf("}") + 1));
  const darkStart = layer.indexOf('[data-theme="Dark mode"] {');
  const darkText = layer.slice(darkStart, layer.indexOf("}", darkStart));
  const darkDecls = decls(darkText);
  // (the colour variables theme.css defines, by name, at the default theme sample)
  const cssColors = (semantic, components, mode) => {
    const m = new Map();
    const g = { foreground: "fg", background: "bg" };
    for (const [grp, o] of Object.entries(semantic)) for (const k of Object.keys(o)) m.set(`color-${g[grp] ?? grp}-${kebab(k)}`, mode.get(ident([g[grp] ?? grp, k])).value);
    const walk = (o, path, idp) => {
      for (const [k, v] of Object.entries(o)) {
        if (typeof v === "string") m.set(`color-${[...path, kebab(k)].join("-")}`, mode.get(ident([...idp, k])).value);
        else walk(v, [...path, kebab(k)], [...idp, k]);
      }
    };
    walk(components, [], []);
    for (const [family, steps] of Object.entries(colors.palettes)) {
      for (const [step, hex] of Object.entries(steps)) if (typeof hex === "string") m.set(`color-${kebab(family)}-${kebab(step)}`, color(hex, false).value);
    }
    return m;
  };
  const cssLight = cssColors(colors.semantic, colors.components, light);
  const cssDark = cssColors(colors.semanticDark, colors.componentsDark, dark);
  const unhex = (v) => { const n = BigInt(v.replace(/L$/, "")); return [24n, 16n, 8n, 0n].map((s) => Number((n >> s) & 255n)); };
  const colorOf = (v, vars, own) => {
    v = v.trim();
    if (v === "transparent") return [0, 0, 0, 0];
    if (/^#[0-9a-f]{6}([0-9a-f]{2})?$/i.test(v)) return parseHex(v);
    let m = /^var\(--([a-z0-9-]+)\)$/.exec(v);
    if (m) {
      if (vars.has(m[1])) return unhex(vars.get(m[1]));
      if (own.has(m[1])) return colorOf(own.get(m[1]), vars, own);
      return null;
    }
    m = /^color-mix\(in srgb, (.+?) ([\d.]+)%, (.+)\)$/.exec(v);
    if (m) {
      const a = colorOf(m[1], vars, own), b = colorOf(m[3], vars, own);
      if (!a || !b) return null;
      const p = Number(m[2]) / 100;
      const aa = a[3] / 255, ba = b[3] / 255;
      const op = aa * p + ba * (1 - p);
      if (op <= 0) return [0, 0, 0, 0];
      const ch = (i) => Math.max(0, Math.min(255, Math.round((a[i] * aa * p + b[i] * ba * (1 - p)) / op)));
      return [ch(0), ch(1), ch(2), Math.round(op * 255)];
    }
    return null;
  };
  // (the scalar variables theme.css defines that a component variable may name)
  const scalarVars = new Map();
  for (const [k, v] of Object.entries(motion.motionDuration)) if (typeof v === "number") scalarVars.set(`motion-duration-${kebab(k)}`, `${v}ms`);
  for (const [k, v] of Object.entries(motion.motionEasing)) scalarVars.set(`motion-easing-${kebab(k)}`, v);
  for (const [k, v] of Object.entries(motion.motionScale)) scalarVars.set(`motion-scale-${kebab(k)}`, String(v));
  for (const [k, v] of Object.entries(space.spacing)) scalarVars.set(`spacing-${k}`, `${v}px`);
  const skipped = [];
  for (let [name, v] of rootDecls) {
    const ref = /^var\(--([a-z0-9-]+)\)$/.exec(v);
    if (ref && scalarVars.has(ref[1])) v = scalarVars.get(ref[1]);
    const id = ident(["css", name]);
    let m;
    if ((m = /^(-?[\d.]+)(px|ms|deg)?$/.exec(v))) {
      doc(`styles.css --${name}: ${v}.`);
      say(`pub let ${id} : Double = ${dbl(Number(m[1]))}`);
      count++;
    } else if (/^cubic-bezier\(/.test(v)) {
      doc(`styles.css --${name}: ${v}.`);
      say(`pub let ${id} : Bezier = ${bezier(v)}`);
      count++;
    } else {
      const lc = colorOf(v, cssLight, rootDecls);
      const dv = darkDecls.get(name) ?? v;
      const dc = colorOf(dv, cssDark, new Map([...rootDecls, ...darkDecls]));
      if (lc && dc) {
        doc(`styles.css --${name}: ${v}${darkDecls.has(name) ? `; dark ${dv}` : ""} (at the default theme sample).`);
        say(`pub fn ${id}(dark_mode : Bool) -> Int64 { if dark_mode { ${hex8(dc)} } else { ${hex8(lc)} } }`);
        count++;
      } else skipped.push(name);
    }
  }
  if (skipped.length) console.error(`gen-tokens: styles.css values left to the CSS (not constants): ${skipped.join(", ")}`);
}

say();
emit("packages/comma_tokens/src/tokens_made.pion", out.join("\n").trimEnd() + "\n", `${keys.length} colours x2, ${count} more tokens`);
