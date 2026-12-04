// Writes packages/comma_icons/src/icons_made.pion: every Central Icons glyph Comma's clients use (each
// `@central-icons-react/<package>/<Icon>` that clients/ imports, and every entry of
// clients/packages/ui/src/components/icons/iconRegistry.ts) as Pion path data, and Comma's product mark
// (clients/packages/config `commaProductMarkPathData`).
//
//   node clients/pion/scripts/gen-icons.mjs [--central <node_modules dir>] [--check]
//
// Central's glyphs are React components in licensed npm packages (round radius 2, stroke 2 / 1.5, filled). They are
// rendered here as Comma renders them (createCentralIcon: `mode="raw"`, the glyph's own paths, no mask) by a
// stand-in React that records the elements, so neither react nor react-dom is needed: only the packages, from
// clients' node_modules or `--central` (scripts/fetch-central.sh fetches them without running their install scripts).
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { clientsDir, dbl, emit, flag, importClient, snake, str } from "./lib.mjs";

const scope = "@central-icons-react";
const roots = [flag("central"), resolve(clientsDir, "node_modules"), resolve(clientsDir, "../node_modules")].filter(Boolean);
const packageDir = (pkg) => {
  for (const r of roots) {
    const d = resolve(r, scope, pkg);
    try {
      if (statSync(d).isDirectory()) return d;
    } catch {}
  }
  throw new Error(`gen-icons: ${scope}/${pkg} is not installed (try scripts/fetch-central.sh and --central)`);
};

// ---- which glyphs: every import of a Central glyph in clients/, and the registry
const files = [];
const walk = (d) => {
  for (const e of readdirSync(d, { withFileTypes: true })) {
    if (e.name === "node_modules" || e.name === "pion" || e.name.startsWith(".") && e.name !== ".storybook") continue;
    const p = join(d, e.name);
    if (e.isDirectory()) walk(p);
    else if (/\.(tsx?|mjs)$/.test(e.name)) files.push(p);
  }
};
walk(clientsDir);
const used = new Map(); // "pkg/Glyph" -> Set of files
for (const f of files) {
  for (const m of readFileSync(f, "utf8").matchAll(/@central-icons-react\/([a-z0-9.-]+)\/(Icon[A-Za-z0-9]+)/g)) {
    const k = `${m[1]}/${m[2]}`;
    if (!used.has(k)) used.set(k, new Set());
    used.get(k).add(relative(clientsDir, f));
  }
}
const { iconRegistry } = await importClient("packages/ui/src/components/icons/iconRegistry.ts");
const { centralIconPackage } = await importClient("packages/ui/src/components/icons/centralIconVariants.ts");
const registry = iconRegistry.map((e) => ({ name: e.exportName, pkg: centralIconPackage(e.variant).split("/")[1], glyph: e.centralName }));
for (const e of registry) {
  const k = `${e.pkg}/${e.glyph}`;
  if (!used.has(k)) used.set(k, new Set());
  used.get(k).add("iconRegistry.ts");
}

// ---- a stand-in React: createElement records, components are called
const Fragment = Symbol("Fragment");
const ReactStub = {
  createElement: (type, props, ...children) => ({ type, props: props ?? {}, children }),
  Fragment,
  memo: (c) => c,
  forwardRef: (render) => ({ forwardRender: render }),
  useId: () => "id",
  Component: class {},
};
globalThis.__centralReact = ReactStub;
const stubUrl = "data:text/javascript," + encodeURIComponent("export default globalThis.__centralReact;");
const render = (el, out) => {
  if (el === null || el === undefined || el === false || typeof el === "string" || typeof el === "number") return;
  if (Array.isArray(el)) return el.forEach((c) => render(c, out));
  const props = { ...el.props, children: el.children.length ? el.children : el.props.children };
  if (typeof el.type === "function") return render(el.type(props), out);
  if (el.type && el.type.forwardRender) return render(el.type.forwardRender(props, null), out);
  if (el.type === Fragment) return render(props.children, out);
  const node = { tag: el.type, props: el.props, kids: [] };
  out.push(node);
  render(props.children, node.kids);
};
const glyph = async (pkg, name) => {
  const file = resolve(packageDir(pkg), name, "index.mjs");
  const src = readFileSync(file, "utf8").replace(/from\s*"react"/g, `from"${stubUrl}"`);
  const mod = await import("data:text/javascript," + encodeURIComponent(src));
  const Icon = mod[name] ?? mod.default;
  const tree = [];
  render(ReactStub.createElement(Icon, { mode: "raw", ariaHidden: true, size: 24 }), tree);
  return tree;
};

// ---- the drawn layers of a rendered glyph (inside clip paths and groups; defs and titles left out)
const circlePath = (cx, cy, r) => `M${cx - r} ${cy}A${r} ${r} 0 1 0 ${cx + r} ${cy}A${r} ${r} 0 1 0 ${cx - r} ${cy}Z`;
const layersOf = (tree, where) => {
  const out = [];
  const visit = (n, inherited) => {
    if (n.tag === "defs" || n.tag === "title" || n.tag === "mask" || n.tag === "clipPath") return;
    const p = { ...inherited, ...n.props };
    let d = null;
    if (n.tag === "path") d = n.props.d;
    else if (n.tag === "circle") d = circlePath(Number(n.props.cx), Number(n.props.cy), Number(n.props.r));
    else if (n.tag === "rect" && n.props.fill !== "#000") {
      const x = Number(n.props.x ?? 0), y = Number(n.props.y ?? 0), w = Number(n.props.width), h = Number(n.props.height);
      const rx = Math.min(Number(n.props.rx ?? n.props.ry ?? 0), w / 2);
      const ry = Math.min(Number(n.props.ry ?? n.props.rx ?? 0), h / 2);
      d = rx > 0 && ry > 0
        ? `M${x + rx} ${y}H${x + w - rx}A${rx} ${ry} 0 0 1 ${x + w} ${y + ry}V${y + h - ry}A${rx} ${ry} 0 0 1 ${x + w - rx} ${y + h}` +
          `H${x + rx}A${rx} ${ry} 0 0 1 ${x} ${y + h - ry}V${y + ry}A${rx} ${ry} 0 0 1 ${x + rx} ${y}Z`
        : `M${x} ${y}H${x + w}V${y + h}H${x}Z`;
    } else if (n.tag !== "svg" && n.tag !== "g") throw new Error(`gen-icons: ${where}: unknown element ${n.tag}`);
    if (d !== null) {
      for (const c of [p.fill, p.stroke]) {
        if (c && c !== "none" && c !== "currentColor") throw new Error(`gen-icons: ${where}: colour ${c}`);
      }
      const stroked = p.stroke === "currentColor";
      const filled = p.fill === "currentColor";
      const opacity = Number(p.opacity ?? 1);
      if (filled) out.push({ d, fill: true, width: 0, square: false, evenOdd: p.fillRule === "evenodd", opacity });
      if (stroked) {
        out.push({ d, fill: false, width: Number(p.strokeWidth ?? 1), square: p.strokeLinecap === "square", evenOdd: false, opacity });
      }
    }
    const pass = { fill: p.fill, stroke: p.stroke, strokeWidth: p.strokeWidth, strokeLinecap: p.strokeLinecap, fillRule: p.fillRule, opacity: p.opacity };
    if (n.tag === "svg") pass.fill = undefined; // (the svg's fill="none" is the default, not a layer's say)
    for (const k of n.kids) visit(k, pass);
  };
  for (const n of tree) visit(n, {});
  return out;
};

const variantName = (pkg) =>
  ({
    "round-outlined-radius-2-stroke-2": "outlined",
    "round-filled-radius-2-stroke-2": "filled",
    "round-outlined-radius-2-stroke-1.5": "stroke15",
  })[pkg] ?? snake(pkg);
const identOf = (pkg, g) => `${variantName(pkg)}_${snake(g.replace(/^Icon/, "")).replace(/([a-z])(\d)/g, "$1_$2")}`;

const lines = [];
const say = (s = "") => lines.push(s);
say("// GENERATED by clients/pion/scripts/gen-icons.mjs from the Central Icons Comma's clients import (and");
say("// iconRegistry.ts), clients/packages/config's product mark and the chat bubble's tail. Do not edit: run the");
say("// script again.");
const keys = [...used.keys()].sort();
const versions = new Set();
let layerCount = 0;
for (const k of keys) {
  const [pkg, g] = k.split("/");
  versions.add(`${pkg}@${JSON.parse(readFileSync(resolve(packageDir(pkg), "package.json"), "utf8")).version}`);
  const ls = layersOf(await glyph(pkg, g), k);
  if (ls.length === 0) throw new Error(`gen-icons: ${k} draws nothing`);
  layerCount += ls.length;
  say();
  say("///|");
  say(`/// ${scope}/${k} (used by ${[...used.get(k)].sort().slice(0, 3).join(", ")}${used.get(k).size > 3 ? ", …" : ""}).`);
  say(`pub let ${identOf(pkg, g)} : Icon = Icon::{ view: 24.0, layers: [`);
  for (const l of ls) {
    say(`  IconLayer::{ d: ${str(l.d)}, fill: ${l.fill}, width: ${dbl(l.width)}, square: ${l.square}, even_odd: ${l.evenOdd}, opacity: ${dbl(l.opacity)} },`);
  }
  say("] }");
}
const { commaProductMarkPathData } = await importClient("packages/config/src/index.ts");
say();
say("///|");
say("/// Comma's product mark (clients/packages/config commaProductMarkPathData, a 20 × 20 view), filled.");
say(`pub let comma_product_mark : Icon = Icon::{ view: 20.0, layers: [IconLayer::{ d: ${str(commaProductMarkPathData)}, fill: true, width: 0.0, square: false, even_odd: false, opacity: 1.0 }] }`);
// (the chat bubble's tail: packages/app's message-tail.svg, one filled path in its own view box, drawn by
// chat-messages.css as a mask `16px 10px` under the bubble's corner)
const tailSvg = readFileSync(resolve(clientsDir, "packages/app/src/components/chat/assets/message-tail.svg"), "utf8");
const tailBox = /viewBox="0 0 ([0-9.]+) ([0-9.]+)"/.exec(tailSvg);
const tailPaths = [...tailSvg.matchAll(/<path[^>]*\sd="([^"]+)"/g)].map((m) => m[1]);
if (!tailBox || tailPaths.length !== 1) throw new Error("gen-icons: message-tail.svg is no longer one path in a view box");
say();
say("///|");
say(`/// The chat bubble's tail (packages/app/src/components/chat/assets/message-tail.svg, a ${tailBox[1]} × ${tailBox[2]} view), filled.`);
say(`pub let chat_message_tail : (Double, Double, String) = (${dbl(Number(tailBox[1]))}, ${dbl(Number(tailBox[2]))}, ${str(tailPaths[0])})`);
// (the login's brand marks: packages/ui login/BrandMarks.tsx, CommaMark one path in a 48 view drawn in currentColor,
// GoogleBrandMark four coloured paths each moved by its group's translate in a 24 view)
const brandSrc = readFileSync(resolve(clientsDir, "packages/ui/src/components/login/BrandMarks.tsx"), "utf8");
const brandBlock = (name) => {
  const at = brandSrc.indexOf(`export const ${name} =`);
  if (at < 0) throw new Error(`gen-icons: BrandMarks.tsx has no ${name}`);
  const end = brandSrc.indexOf("\nexport const", at + 1);
  return brandSrc.slice(at, end < 0 ? brandSrc.length : end);
};
const commaMark = brandBlock("CommaMark");
const commaMarkD = /\sd="([^"]+)"/.exec(commaMark)[1];
const commaMarkView = Number(/viewBox="0 0 ([0-9.]+) /.exec(commaMark)[1]);
say();
say("///|");
say(`/// The login's Comma mark (packages/ui login/BrandMarks.tsx CommaMark, a ${commaMarkView} × ${commaMarkView} view), filled.`);
say(`pub let brand_comma_mark : Icon = Icon::{ view: ${dbl(commaMarkView)}, layers: [IconLayer::{ d: ${str(commaMarkD)}, fill: true, width: 0.0, square: false, even_odd: false, opacity: 1.0 }] }`);
const google = [...brandBlock("GoogleBrandMark").matchAll(/<g transform="translate\(([0-9.]+)(?: ([0-9.]+))?\)">\s*<path\s+d="([^"]+)"\s+fill="#([0-9A-Fa-f]{6})"/g)];
if (google.length !== 4) throw new Error(`gen-icons: GoogleBrandMark is no longer four translated paths (${google.length})`);
say();
say("///|");
say("/// The Google mark (packages/ui login/BrandMarks.tsx GoogleBrandMark, a 24 × 24 view): each path's offset, its data and");
say("/// its colour (RRGGBBAA).");
say("pub let brand_google : Array[(Double, Double, String, Int64)] = [");
for (const m of google) say(`  (${dbl(Number(m[1]))}, ${dbl(Number(m[2] ?? 0))}, ${str(m[3])}, 0x${m[4].toUpperCase()}FFL),`);
say("]");
say();
say("///|");
say("/// iconRegistry.ts: each export name of Comma's icon set and the glyph it draws.");
say("pub fn registry() -> Array[(String, Icon)] {");
say("  [");
for (const e of registry) say(`    (${str(e.name)}, ${identOf(e.pkg, e.glyph)}),`);
say("  ]");
say("}");
say();
say("///|");
say("/// Central packages the glyphs came from.");
say(`pub let central_versions : Array[String] = [${[...versions].sort().map(str).join(", ")}]`);
say();
emit("packages/comma_icons/src/icons_made.pion", lines.join("\n").trimEnd() + "\n", `${keys.length} Central glyphs (${layerCount} layers), ${registry.length} registry names, product mark, message tail, brand marks`);
