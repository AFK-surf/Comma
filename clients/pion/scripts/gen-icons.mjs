// Writes packages/comma_icons/src/icons_made.pion: every entry of
// clients/packages/ui/src/components/icons/iconRegistry.ts as an SVG document, and Comma's product mark
// (clients/packages/config `commaProductMarkPathData`). An interface icon is its Invar drawing
// (clients/packages/ui invarGlyphs.ts, which that package's generate:invar-glyphs makes); its constant keeps the name
// of the Figma glyph it stands for (`outlined_box_2` is the Inbox's tray), or is Invar's own name where Figma has none.
// A brand's mark is its Central Icons glyph: each `@central-icons-react/<package>/<Icon>` that clients/ imports, too.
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
const roots = [
  flag("central"),
  resolve(clientsDir, "node_modules"),
  resolve(clientsDir, "../node_modules"),
].filter(Boolean);
const packageDir = (pkg) => {
  for (const r of roots) {
    const d = resolve(r, scope, pkg);
    try {
      if (statSync(d).isDirectory()) return d;
    } catch {}
  }
  throw new Error(
    `gen-icons: ${scope}/${pkg} is not installed (try scripts/fetch-central.sh and --central)`
  );
};

// ---- which glyphs: every import of a Central glyph in clients/, and the registry
const files = [];
const walk = (d) => {
  for (const e of readdirSync(d, { withFileTypes: true })) {
    if (e.name === "node_modules" || e.name === "pion" || e.name.startsWith("."))
      continue;
    const p = join(d, e.name);
    if (e.isDirectory()) walk(p);
    else if (/\.(tsx?|mjs)$/.test(e.name)) files.push(p);
  }
};
walk(clientsDir);
const used = new Map(); // "pkg/Glyph" -> Set of files
for (const f of files) {
  for (const m of readFileSync(f, "utf8").matchAll(
    /@central-icons-react\/([a-z0-9.-]+)\/(Icon[A-Za-z0-9]+)/g
  )) {
    const k = `${m[1]}/${m[2]}`;
    if (!used.has(k)) used.set(k, new Set());
    used.get(k).add(relative(clientsDir, f));
  }
}
const { iconRegistry } = await importClient(
  "packages/ui/src/components/icons/iconRegistry.ts"
);
const { centralIconPackage } = await importClient(
  "packages/ui/src/components/icons/centralIconVariants.ts"
);
const { invarGlyphName, invarGlyphSvg } = await importClient(
  "packages/ui/src/components/icons/invarGlyph.ts"
);
const invarGlyphs = await importClient(
  "packages/ui/src/components/icons/invarGlyphs.ts"
);
const registry = iconRegistry.map((e) => ({
  name: e.exportName,
  pkg: e.variant && centralIconPackage(e.variant).split("/")[1],
  glyph: e.centralName,
  invar: e.invar,
}));
for (const e of registry) {
  if (e.invar) continue;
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
const stubUrl =
  "data:text/javascript," +
  encodeURIComponent("export default globalThis.__centralReact;");
const render = (el, out) => {
  if (
    el === null ||
    el === undefined ||
    el === false ||
    typeof el === "string" ||
    typeof el === "number"
  )
    return;
  if (Array.isArray(el)) return el.forEach((c) => render(c, out));
  const props = {
    ...el.props,
    children: el.children.length ? el.children : el.props.children,
  };
  if (typeof el.type === "function") return render(el.type(props), out);
  if (el.type && el.type.forwardRender)
    return render(el.type.forwardRender(props, null), out);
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
  render(
    ReactStub.createElement(Icon, { mode: "raw", ariaHidden: true, size: 24 }),
    tree
  );
  return tree;
};

// ---- a rendered glyph as one SVG document, element for element (React's camelCase props as SVG attributes; the
// React-only props, the svg's size and its accessibility props left out: comma_ui sizes and names the node). Every
// colour must be currentColor (or the clip path's white), so the glyph draws as an alpha mask in the icon's ink.
const attrName = (k) =>
  k === "viewBox"
    ? k
    : k === "clipPath"
      ? "clip-path"
      : k.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);
const skipped = new Set([
  "ref",
  "style",
  "role",
  "aria-hidden",
  "aria-label",
  "xmlns",
  "children",
  "key",
]);
const xmlEscape = (v) =>
  String(v).replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;");
const svgOf = (tree, where) => {
  let out = "";
  let drawn = 0;
  const visit = (n, inClip) => {
    if (n.tag === "title") return;
    if (!["svg", "g", "path", "circle", "rect", "defs", "clipPath"].includes(n.tag))
      throw new Error(`gen-icons: ${where}: unknown element ${n.tag}`);
    const attrs = [];
    if (n.tag === "svg") attrs.push(`xmlns="http://www.w3.org/2000/svg"`);
    for (const [k, v] of Object.entries(n.props)) {
      if (skipped.has(k) || v === undefined || v === null || v === false) continue;
      if (n.tag === "svg" && (k === "width" || k === "height")) continue;
      if (
        (k === "fill" || k === "stroke") &&
        v !== "none" &&
        v !== "currentColor" &&
        !(inClip && v === "white")
      ) {
        throw new Error(`gen-icons: ${where}: colour ${v}`);
      }
      attrs.push(`${attrName(k)}="${xmlEscape(v)}"`);
    }
    if (
      !inClip &&
      n.tag !== "svg" &&
      n.tag !== "g" &&
      n.tag !== "defs" &&
      n.tag !== "clipPath"
    )
      drawn++;
    out += `<${n.tag}${attrs.length ? " " + attrs.join(" ") : ""}`;
    if (n.kids.length === 0) {
      out += "/>";
      return;
    }
    out += ">";
    for (const k of n.kids) visit(k, inClip || n.tag === "clipPath");
    out += `</${n.tag}>`;
  };
  if (tree.length !== 1 || tree[0].tag !== "svg")
    throw new Error(`gen-icons: ${where}: not one svg`);
  if (tree[0].props.viewBox !== "0 0 24 24")
    throw new Error(`gen-icons: ${where}: view box ${tree[0].props.viewBox}`);
  visit(tree[0], false);
  return { svg: out, drawn };
};
// (a filled path of Comma's own marks in a `side` view box, as an SVG document)
const filledSvg = (side, d) =>
  `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${side} ${side}" fill="none"><path d="${xmlEscape(d)}" fill="currentColor"/></svg>`;

const variantName = (pkg) =>
  ({
    "round-outlined-radius-2-stroke-2": "outlined",
    "round-filled-radius-2-stroke-2": "filled",
    "round-outlined-radius-2-stroke-1.5": "stroke15",
  })[pkg] ?? snake(pkg);
const identOf = (pkg, g) =>
  `${variantName(pkg)}_${snake(g.replace(/^Icon/, "")).replace(/([a-z])(\d)/g, "$1_$2")}`;

const identOfEntry = (e) =>
  e.glyph
    ? identOf(e.pkg, e.glyph)
    : `${e.invar.filled ? "filled" : "outlined"}_${snake(e.invar.name)}`;
// The Invar drawings, by constant: the names of one Figma glyph all draw one Invar icon.
const drawings = new Map();
for (const e of registry) {
  if (!e.invar) continue;
  const id = identOfEntry(e);
  const key = invarGlyphName(e.invar);
  if (!invarGlyphs[key])
    throw new Error(
      `gen-icons: ${e.name}: invarGlyphs.ts has no ${key} (run @comma/ui generate:invar-glyphs)`
    );
  const of = drawings.get(id) ?? { key, names: [] };
  if (of.key !== key)
    throw new Error(
      `gen-icons: ${id} is both ${of.key} and ${key} (${[...of.names, e.name].join(", ")})`
    );
  of.names.push(e.name);
  drawings.set(id, of);
}

const lines = [];
const say = (s = "") => lines.push(s);
say(
  "// GENERATED by clients/pion/scripts/gen-icons.mjs from clients/packages/ui's iconRegistry.ts"
);
say(
  "// (Invar's icons, and Central Icons for brands' marks), clients/packages/config's product mark and the chat"
);
say("// bubble's tail. Do not edit: run the script again.");
for (const [id, { key, names }] of [...drawings].sort(([a], [b]) => (a < b ? -1 : 1))) {
  say();
  say("///|");
  say(`/// Invar's ${key} (${names.join(", ")}).`);
  say(
    `pub let ${id} : Icon = Icon::{ view: 24.0, svg: ${str(invarGlyphSvg(invarGlyphs[key]))} }`
  );
}
const keys = [...used.keys()].sort();
const versions = new Set();
let drawnCount = 0;
for (const k of keys) {
  const [pkg, g] = k.split("/");
  versions.add(
    `${pkg}@${JSON.parse(readFileSync(resolve(packageDir(pkg), "package.json"), "utf8")).version}`
  );
  const { svg, drawn } = svgOf(await glyph(pkg, g), k);
  if (drawn === 0) throw new Error(`gen-icons: ${k} draws nothing`);
  drawnCount += drawn;
  say();
  say("///|");
  say(
    `/// ${scope}/${k} (used by ${[...used.get(k)].sort().slice(0, 3).join(", ")}${used.get(k).size > 3 ? ", …" : ""}).`
  );
  say(`pub let ${identOf(pkg, g)} : Icon = Icon::{ view: 24.0, svg: ${str(svg)} }`);
}
const { commaProductMarkPathData } = await importClient("packages/config/src/index.ts");
say();
say("///|");
say(
  "/// Comma's product mark (clients/packages/config commaProductMarkPathData, a 20 × 20 view), filled."
);
say(
  `pub let comma_product_mark : Icon = Icon::{ view: 20.0, svg: ${str(filledSvg(20, commaProductMarkPathData))} }`
);
// (the chat bubble's tail: packages/app's message-tail.svg, one filled path in its own view box, drawn by
// chat-messages.css as a mask `16px 10px` under the bubble's corner)
const tailSvg = readFileSync(
  resolve(clientsDir, "packages/app/src/components/chat/assets/message-tail.svg"),
  "utf8"
);
const tailBox = /viewBox="0 0 ([0-9.]+) ([0-9.]+)"/.exec(tailSvg);
const tailPaths = [...tailSvg.matchAll(/<path[^>]*\sd="([^"]+)"/g)].map((m) => m[1]);
if (!tailBox || tailPaths.length !== 1)
  throw new Error("gen-icons: message-tail.svg is no longer one path in a view box");
say();
say("///|");
say(
  `/// The chat bubble's tail (packages/app/src/components/chat/assets/message-tail.svg, a ${tailBox[1]} × ${tailBox[2]} view), filled.`
);
say(
  `pub let chat_message_tail : (Double, Double, String) = (${dbl(Number(tailBox[1]))}, ${dbl(Number(tailBox[2]))}, ${str(tailPaths[0])})`
);
// (the login's brand marks: packages/ui login/BrandMarks.tsx, CommaMark one path in a 48 view drawn in currentColor,
// GoogleBrandMark four coloured paths each moved by its group's translate in a 24 view)
const brandSrc = readFileSync(
  resolve(clientsDir, "packages/ui/src/components/login/BrandMarks.tsx"),
  "utf8"
);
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
say(
  `/// The login's Comma mark (packages/ui login/BrandMarks.tsx CommaMark, a ${commaMarkView} × ${commaMarkView} view), filled.`
);
say(
  `pub let brand_comma_mark : Icon = Icon::{ view: ${dbl(commaMarkView)}, svg: ${str(filledSvg(commaMarkView, commaMarkD))} }`
);
const google = [
  ...brandBlock("GoogleBrandMark").matchAll(
    /<g transform="translate\(([0-9.]+)(?: ([0-9.]+))?\)">\s*<path\s+d="([^"]+)"\s+fill="#([0-9A-Fa-f]{6})"/g
  ),
];
if (google.length !== 4)
  throw new Error(
    `gen-icons: GoogleBrandMark is no longer four translated paths (${google.length})`
  );
say();
say("///|");
say(
  "/// The Google mark (packages/ui login/BrandMarks.tsx GoogleBrandMark, a 24 × 24 view): each path's offset, its data and"
);
say("/// its colour (RRGGBBAA).");
say("pub let brand_google : Array[(Double, Double, String, Int64)] = [");
for (const m of google)
  say(
    `  (${dbl(Number(m[1]))}, ${dbl(Number(m[2] ?? 0))}, ${str(m[3])}, 0x${m[4].toUpperCase()}FFL),`
  );
say("]");
say();
say("///|");
say(
  "/// iconRegistry.ts: each export name of Comma's icon set and the glyph it draws."
);
say("pub fn registry() -> Array[(String, Icon)] {");
say("  [");
for (const e of registry) say(`    (${str(e.name)}, ${identOfEntry(e)}),`);
say("  ]");
say("}");
say();
say("///|");
say("/// Central packages the brands' marks came from.");
say(
  `pub let central_versions : Array[String] = [${[...versions].sort().map(str).join(", ")}]`
);
say();
emit(
  "packages/comma_icons/src/icons_made.pion",
  lines.join("\n").trimEnd() + "\n",
  `${drawings.size} Invar icons, ${keys.length} Central glyphs (${drawnCount} drawn elements), ${registry.length} registry names, product mark, message tail, brand marks`
);

// ---- Home Space curated icon & emoji catalog (clients/shared/home-spaces/space-icon-catalog.json)
const spaceCatalog = JSON.parse(
  readFileSync(
    resolve(clientsDir, "shared/home-spaces/space-icon-catalog.json"),
    "utf8"
  )
);
const registryExports = new Set(registry.map((e) => e.name));
for (const entry of spaceCatalog.icons) {
  if (!registryExports.has(entry.exportName)) {
    throw new Error(
      `gen-icons: space icon ${entry.key} references unregistered export ${entry.exportName}`
    );
  }
}
const spaceLines = [];
const saySpace = (s = "") => spaceLines.push(s);
saySpace(
  "// GENERATED by clients/pion/scripts/gen-icons.mjs from clients/shared/home-spaces/space-icon-catalog.json."
);
saySpace("// Do not edit: run the script again.");
saySpace();
saySpace("///|");
saySpace(
  '/// Curated Home Space icons: (key, iconRegistry export name, search keywords, the filled drawing\'s export name or "").'
);
saySpace("pub let space_icons : Array[(String, String, String, String)] = [");
for (const entry of spaceCatalog.icons) {
  saySpace(
    `  (${str(entry.key)}, ${str(entry.exportName)}, ${str(entry.keywords)}, ${str(entry.filledExportName ?? "")}),`
  );
}
saySpace("]");
saySpace();
saySpace("///|");
saySpace("/// Curated Home Space emojis: (emoji, search keywords).");
saySpace("pub let space_emojis : Array[(String, String)] = [");
for (const entry of spaceCatalog.emojis) {
  saySpace(`  (${str(entry.emoji)}, ${str(entry.keywords)}),`);
}
saySpace("]");
saySpace();
emit(
  "packages/comma_icons/src/space_icons_made.pion",
  spaceLines.join("\n").trimEnd() + "\n",
  `${spaceCatalog.icons.length} space icons, ${spaceCatalog.emojis.length} space emojis`
);
