// Writes packages/comma_icons/src/brand_logos_made.pion (clients/packages/ui provider-brand-logos/*.tsx) and
// packages/comma_icons/src/model_icons_made.pion (clients/packages/ui model-icons/{ModelVendorIcon,ModelIcon}.tsx and
// assets/*.svg, plus core's STATION_RUNTIME_VENDORS and knownPresets brand aliases). The brand logos also hold the
// marks of the chat's activity bubble (clients/packages/app chat/assets/*-activity.svg), each by its file's name.
//
//   node clients/pion/scripts/gen-brand-logos.mjs --central <dir> [--check]
//
// The logos are React components in TSX. TypeScript (the version clients/ pin, fetched beside Central's packages by
// scripts/fetch-central.sh) turns each file into JavaScript; a stand-in React records the elements it makes, so no
// react or react-dom is needed. A per-instance `useId` is a fixed id: each logo is its own document.
import { readdirSync, readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { clientsDir, emit, flag, str } from "./lib.mjs";

const central = flag("central");
if (!central) throw new Error("gen-brand-logos: --central <dir> (scripts/fetch-central.sh) holds TypeScript");
const ts = createRequire(import.meta.url)(resolve(central, "typescript/lib/typescript.js"));
const dir = resolve(clientsDir, "packages/ui/src/components/provider-brand-logos");

// ---- a stand-in React: createElement records, components are called
const Fragment = Symbol("Fragment");
const ReactStub = {
  createElement: (type, props, ...children) => ({ type, props: props ?? {}, children }),
  Fragment,
  memo: (c) => c,
  forwardRef: (render) => ({ forwardRender: render }),
  useId: () => ":logo:",
  useMemo: (f) => f(),
  Component: class {},
};
globalThis.__brandReact = ReactStub;
const stub = "data:text/javascript," + encodeURIComponent("const R = globalThis.__brandReact; export default R; export const createElement = R.createElement, Fragment = R.Fragment, useId = R.useId, useMemo = R.useMemo, memo = R.memo, forwardRef = R.forwardRef;");
const render = (el, out) => {
  if (el === null || el === undefined || el === false || el === true || typeof el === "string" || typeof el === "number") return;
  if (Array.isArray(el)) return el.forEach((c) => render(c, out));
  const props = { ...el.props, children: el.children.length ? el.children : el.props.children };
  if (typeof el.type === "function") return render(el.type(props), out);
  if (el.type && el.type.forwardRender) return render(el.type.forwardRender(props, null), out);
  if (el.type === Fragment) return render(props.children, out);
  const node = { tag: el.type, props: el.props, kids: [] };
  out.push(node);
  render(props.children, node.kids);
};

// ---- each file as a module: its relative imports the other files' modules, React the stand-in, the icons' module
// (a glyph of Central's set some logos reuse) left out
const modules = new Map();
const moduleOf = async (name) => {
  if (modules.has(name)) return modules.get(name);
  const src = readFileSync(resolve(dir, `${name}.tsx`), "utf8");
  let js = ts.transpileModule(src, { compilerOptions: { jsx: ts.JsxEmit.React, jsxFactory: "__R.createElement", jsxFragmentFactory: "__R.Fragment", module: ts.ModuleKind.ESNext, target: ts.ScriptTarget.ES2022 } }).outputText;
  const deps = [...js.matchAll(/from\s*"\.\/([A-Za-z]+)"/g)].map((m) => m[1]);
  for (const d of deps) {
    const url = (await moduleOf(d)).url;
    js = js.replaceAll(`"./${d}"`, JSON.stringify(url));
  }
  js = "const __R = globalThis.__brandReact;\n" + js.replace(/from\s*"react"/g, `from ${JSON.stringify(stub)}`).replace(/import\s*\{[^}]*\}\s*from\s*"\.\.\/icons";?/g, "");
  if (/from\s*"(?!data:)/.test(js)) throw new Error(`gen-brand-logos: ${name} imports what it cannot have: ${/from\s*"([^"]+)"/.exec(js)[1]}`);
  const url = "data:text/javascript," + encodeURIComponent(js);
  const mod = { url, exports: await import(url) };
  modules.set(name, mod);
  return mod;
};

// ---- a rendered logo as one SVG document (React's camelCase props as SVG attributes; SVG's own camelCase
// attributes kept; the size, the accessibility props and data-* left out: comma_ui sizes and names the node)
const camelKept = new Set(["viewBox", "gradientUnits", "gradientTransform", "stdDeviation", "filterUnits", "primitiveUnits", "preserveAspectRatio", "patternUnits", "patternTransform", "maskUnits", "maskContentUnits", "clipPathUnits", "spreadMethod"]);
const attrName = (k) => (camelKept.has(k) ? k : k === "xlinkHref" ? "xlink:href" : k.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`));
const skipped = new Set(["ref", "style", "role", "aria-hidden", "aria-label", "focusable", "xmlns", "children", "key", "className"]);
const xmlEscape = (v) => String(v).replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;");
const svgOf = (tree, where) => {
  let out = "";
  const visit = (n, isRoot) => {
    if (n.tag === "title") return;
    if (typeof n.tag !== "string") throw new Error(`gen-brand-logos: ${where}: not an element`);
    const attrs = [];
    if (n.tag === "svg") attrs.push(`xmlns="http://www.w3.org/2000/svg"`);
    for (const [k, v] of Object.entries(n.props)) {
      if (skipped.has(k) || k.startsWith("data-") || v === undefined || v === null || v === false) continue;
      // Only strip width/height on the root <svg>; keep them on nested <svg> (e.g. AppTileLogos) so inner viewport scales cleanly.
      if (isRoot && n.tag === "svg" && (k === "width" || k === "height")) continue;
      const val = String(v).replaceAll("var(--color-border-primary)", "@border_primary");
      attrs.push(`${attrName(k)}="${xmlEscape(val)}"`);
    }
    out += `<${n.tag}${attrs.length ? " " + attrs.join(" ") : ""}`;
    if (n.kids.length === 0) {
      out += "/>";
      return;
    }
    out += ">";
    for (const k of n.kids) visit(k, false);
    out += `</${n.tag}>`;
  };
  if (tree.length !== 1 || tree[0].tag !== "svg") throw new Error(`gen-brand-logos: ${where}: not one svg`);
  visit(tree[0], true);
  return out;
};

const lines = [];
const say = (s = "") => lines.push(s);
say("// GENERATED by clients/pion/scripts/gen-brand-logos.mjs from clients/packages/ui's provider-brand-logos and");
say("// clients/packages/app's chat activity marks. Do not edit: run the script again.");
say();
say("///|");
say("/// The provider brand logos (provider-brand-logos/*.tsx) as SVG documents in their own colours, by export name,");
say("/// then the marks of the chat's activity bubble (chat/assets), by file name.");
say("pub fn brand_logos() -> Array[(String, String)] {");
say("  [");
const files = readdirSync(dir)
  .filter((f) => f.endsWith(".tsx") && !f.includes(".stories") && !f.includes(".test"))
  .map((f) => f.replace(/\.tsx$/, ""))
  .sort();
let count = 0;
const seen = new Set();
for (const f of files) {
  const { exports } = await moduleOf(f);
  for (const [name, value] of Object.entries(exports).sort(([a], [b]) => a.localeCompare(b))) {
    // (a logo a file re-exports from another is listed once)
    if (typeof value !== "function" || !/(Logo|Mark)$/.test(name) || seen.has(name)) continue;
    seen.add(name);
    const tree = [];
    render(ReactStub.createElement(value, {}), tree);
    if (tree.length !== 1 || tree[0].tag !== "svg") continue;
    say(`    (${str(name)}, ${str(svgOf(tree, `${f}/${name}`))}),`);
    count++;
  }
}
const chatAssets = resolve(clientsDir, "packages/app/src/components/chat/assets");
for (const f of readdirSync(chatAssets).filter((f) => f.endsWith("-activity.svg")).sort()) {
  // (as the TSX logos: the root's size and style left out, a gradient's ids the document's own)
  const svg = readFileSync(resolve(chatAssets, f), "utf8")
    .replace(/>\s+</g, "><")
    .trim()
    .replace(/^<svg\b([^>]*)>/, (_all, attrs) => `<svg${attrs.replace(/\s+(?:width|height|style|overflow|preserveAspectRatio)="[^"]*"/g, "")}>`);
  if (!/^<svg [^>]*viewBox="[^"]+"/.test(svg) || !svg.endsWith("</svg>")) throw new Error(`gen-brand-logos: ${f}: malformed svg`);
  say(`    (${str(f.replace(/\.svg$/, ""))}, ${str(svg)}),`);
  count++;
}
say("  ]");
say("}");
say();
say("///|");
say("/// The logo `name` (its React export, e.g. \"TelegramProviderLogo\", or its file, \"telegram-activity\") as an SVG document, if there is one.");
say("pub fn brand_logo(name : String) -> Option[String] {");
say("  for e in brand_logos() {");
say("    if e.0 == name {");
say("      return Some(e.1)");
say("    }");
say("  }");
say("  None");
say("}");
// (providerBrandLogoResolver.ts: the providers' keys, normalized, to their logos)
const resolverSrc = readFileSync(resolve(dir, "providerBrandLogoResolver.ts"), "utf8");
const table = /const providerBrandLogos[^=]*=\s*\{([\s\S]*?)\n\};/.exec(resolverSrc);
if (!table) throw new Error("gen-brand-logos: providerBrandLogoResolver.ts has no providerBrandLogos table");
const keyed = [...table[1].matchAll(/^\s*([a-z0-9]+):\s*([A-Za-z]+),\s*$/gm)].filter((m) => seen.has(m[2]));
say();
say("///|");
say("/// The logo a provider's name resolves to (providerBrandLogoResolver.ts `resolveProviderBrandLogo`: the name");
say("/// lowercased, all but letters and digits dropped), if there is one.");
say("pub fn brand_logo_for(provider : String) -> Option[String] {");
say("  let sb = StringBuilder::new()");
say("  for i in 0..<provider.length() {");
say("    let c = provider.code_unit_at(i)");
say("    if c >= 0x41 && c <= 0x5A {");
say("      sb.write_byte((c + 32).to_byte())");
say("    } else if (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) {");
say("      sb.write_byte(c.to_byte())");
say("    }");
say("  }");
say("  let k = sb.to_string()");
say("  let name = match k {");
for (const m of keyed) say(`    ${str(m[1])} => ${str(m[2])}`);
say("    _ => \"\"");
say("  }");
say("  if name == \"\" { None } else { brand_logo(name) }");
say("}");
emit("packages/comma_icons/src/brand_logos_made.pion", lines.join("\n") + "\n", `${count} logos from ${files.length} files, ${keyed.length} provider names, TypeScript ${ts.version}`);

// ---- model vendor artwork & icon routing (ModelVendorIcon.tsx, ModelIcon.tsx, taskRunOptions.ts, model-view.ts)
const modelIconsDir = resolve(clientsDir, "packages/ui/src/components/model-icons");
const vendorIconSrc = readFileSync(resolve(modelIconsDir, "ModelVendorIcon.tsx"), "utf8");
const vendorBlock = /const logos[^=]*=\s*\{([\s\S]*?)\n\};/.exec(vendorIconSrc);
if (!vendorBlock) throw new Error("gen-brand-logos: ModelVendorIcon.tsx has no logos table");
const vendorAssets = [...vendorBlock[1].matchAll(/^\s*(?:"([^"]+)"|([a-z0-9-]+)):\s*new URL\("\.\/assets\/([^"]+)",\s*import\.meta\.url\)\.href,\s*$/gm)].map(
  (m) => ({ vendor: m[1] ?? m[2], file: m[3] }),
);
if (vendorAssets.length === 0) throw new Error("gen-brand-logos: ModelVendorIcon.tsx logos table is empty");

const normalizeModelAssetSvg = (raw, where) => {
  let s = raw.replace(/\r\n/g, "\n").replace(/<title>[\s\S]*?<\/title>/g, "").replace(/>\s+</g, "><").trim();
  // Strip root <svg> width/height/style so comma_ui sizes the node cleanly.
  s = s.replace(/^<svg\b([^>]*)>/, (_all, attrs) => {
    const cleaned = attrs
      .replace(/\s+(?:width|height|style)="[^"]*"/g, "")
      .replace(/\s+/g, " ")
      .trim();
    return `<svg ${cleaned}>`;
  });
  if (!s.startsWith("<svg ") || !s.endsWith("</svg>")) throw new Error(`gen-brand-logos: ${where}: malformed svg`);
  if (!/viewBox="[^"]+"/.test(s)) throw new Error(`gen-brand-logos: ${where}: missing viewBox`);
  // Inspect drawn content outside <defs>...</defs> to determine pure-monochrome vs dark:invert B&W (e.g. kimi.svg).
  const withoutDefs = s.replace(/<defs>[\s\S]*?<\/defs>/g, "");
  const hasBlack = /\bfill="(?:black|#000(?:000)?)"/i.test(withoutDefs);
  const hasWhite = /\bfill="(?:white|#fff(?:fff)?)"/i.test(withoutDefs);
  const hasCurrent = withoutDefs.includes("currentColor");
  if (hasBlack && hasWhite) {
    return { svg: s, invertBw: true };
  }
  if (hasBlack && !hasWhite) {
    // Replace fill="black" only outside <defs> so <clipPath> rects stay intact; allows GPU alpha-mask tinting.
    const parts = s.split(/(<defs>[\s\S]*?<\/defs>)/g);
    const mono = parts
      .map((part) => (part.startsWith("<defs>") ? part : part.replace(/\bfill="(?:black|#000(?:000)?)"/gi, 'fill="currentColor"')))
      .join("");
    return { svg: mono, invertBw: false };
  }
  if (!hasCurrent) throw new Error(`gen-brand-logos: ${where}: unexpected colour model in asset svg`);
  return { svg: s, invertBw: false };
};

const modelIconSrc = readFileSync(resolve(modelIconsDir, "ModelIcon.tsx"), "utf8");
const iconBlock = /const icons\s*=\s*\{([\s\S]*?)\n\};/.exec(modelIconSrc);
if (!iconBlock) throw new Error("gen-brand-logos: ModelIcon.tsx has no icons table");
const modelIcons = [...iconBlock[1].matchAll(/^\s*(?:"([^"]+)"|([a-z0-9-]+)):\s*([A-Za-z0-9]+),\s*$/gm)].map(
  (m) => ({ brand: m[1] ?? m[2], component: m[3] }),
);
if (modelIcons.length === 0) throw new Error("gen-brand-logos: ModelIcon.tsx icons table is empty");

const taskRunSrc = readFileSync(resolve(clientsDir, "packages/core/src/chat/model/taskRunOptions.ts"), "utf8");
const runtimeBlock = /export const STATION_RUNTIME_VENDORS\s*=\s*\{([\s\S]*?)\n\}\s*as const/.exec(taskRunSrc);
if (!runtimeBlock) throw new Error("gen-brand-logos: taskRunOptions.ts has no STATION_RUNTIME_VENDORS");
const runtimeVendors = [...runtimeBlock[1].matchAll(/^\s*(?:"([^"]+)"|([a-z0-9-]+)):\s*"([^"]+)",\s*$/gm)].map(
  (m) => ({ runtime: m[1] ?? m[2], vendor: m[3] }),
);

const modelViewSrc = readFileSync(resolve(clientsDir, "packages/core/src/model-view.ts"), "utf8");
const presetsBlock = /const knownPresets[^=]*=\s*\[([\s\S]*?)\n\];/.exec(modelViewSrc);
if (!presetsBlock) throw new Error("gen-brand-logos: model-view.ts has no knownPresets");
const aliasMap = new Map();
for (const m of presetsBlock[1].matchAll(/preset\(\s*"[^"]+"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"(?:\s*,\s*\{([\s\S]*?)\})?\s*\)/g)) {
  const id = m[1];
  const brand = m[2];
  if (id !== brand && brand !== "custom" && brand !== "ant-ling") aliasMap.set(id, brand);
  const sub = m[3] ? /subscriptionSource:\s*"([^"]+)"/.exec(m[3]) : null;
  if (sub && sub[1] !== brand) aliasMap.set(sub[1], brand);
}
// Common canonical aliases for vendor/source ids that appear across providers and runtimes.
for (const [k, v] of [
  ["moonshot", "kimi"],
  ["zhipu", "glm"],
  ["gemini", "google"],
  ["copilot", "github-copilot"],
  ["agy", "google"],
  ["dsh", "deepseek"],
]) {
  if (!aliasMap.has(k)) aliasMap.set(k, v);
}
// Never alias a key that already has its own explicit ModelVendorIcon asset or ModelIcon entry.
const directKeys = new Set([...vendorAssets.map((a) => a.vendor), ...modelIcons.map((i) => i.brand)]);
for (const k of [...aliasMap.keys()]) {
  if (directKeys.has(k)) aliasMap.delete(k);
}

const mLines = [];
const mSay = (s = "") => mLines.push(s);
mSay("// GENERATED by clients/pion/scripts/gen-brand-logos.mjs from clients/packages/ui's model-icons");
mSay("// (ModelVendorIcon.tsx, assets/*.svg, ModelIcon.tsx) and clients/packages/core's runtime/preset vendor tables.");
mSay("// Do not edit: run the script again.");
mSay();
mSay("///|");
mSay("/// A model vendor's artwork source (ModelVendorIcon.tsx + ModelIcon.tsx).");
mSay("/// - AssetMono: single-color SVG from model-icons/assets/*.svg normalized to currentColor (GPU-tinted to ink).");
mSay("/// - AssetInvertBw: two-tone black/white SVG (e.g. kimi.svg) that inverts black<->white in dark mode (dark:invert).");
mSay("/// - BrandIcon: a Central Icons glyph or CommaMark from comma_icons.");
mSay("/// - BrandLogo: a provider-brand-logos SVG export name (e.g. CursorProviderLogo).");
mSay("pub enum ModelVendorMark {");
mSay("  AssetMono(String)");
mSay("  AssetInvertBw(String)");
mSay("  BrandIcon(Icon)");
mSay("  BrandLogo(String)");
mSay("}");
mSay();
mSay("///|");
mSay("/// All 17 ModelVendorIcon.tsx artwork assets as (vendor, svg, invert_bw) tuples.");
mSay("pub fn model_vendor_assets() -> Array[(String, String, Bool)] {");
mSay("  [");
for (const a of vendorAssets) {
  const raw = readFileSync(resolve(modelIconsDir, "assets", a.file), "utf8");
  const { svg, invertBw } = normalizeModelAssetSvg(raw, `model-icons/assets/${a.file}`);
  mSay(`    (${str(a.vendor)}, ${str(svg)}, ${invertBw ? "true" : "false"}),`);
}
mSay("  ]");
mSay("}");
mSay();
mSay("///|");
mSay("/// Whether `vendor` has dedicated artwork in ModelVendorIcon.tsx (`hasModelVendorLogo`).");
mSay("pub fn has_model_vendor_logo(vendor : String) -> Bool {");
mSay("  match vendor_key_lower(vendor) {");
mSay(`    ${vendorAssets.map((a) => str(a.vendor)).join(" | ")} => true`);
mSay("    _ => false");
mSay("  }");
mSay("}");
mSay();
mSay("///|");
mSay("/// All distinct direct vendor/brand keys supported by ModelVendorIcon.tsx and ModelIcon.tsx.");
const allDirect = [...directKeys].sort();
mSay(`pub let model_vendor_keys : Array[String] = [${allDirect.map(str).join(", ")}]`);
mSay();
mSay("fn vendor_key_lower(s : String) -> String {");
mSay("  let sb = StringBuilder::new()");
mSay("  let trimmed = s.trim(\" \\t\\r\\n\").to_string()");
mSay("  for i in 0..<trimmed.length() {");
mSay("    let c = trimmed.code_unit_at(i)");
mSay("    if c >= 0x41 && c <= 0x5A {");
mSay("      sb.write_byte((c + 32).to_byte())");
mSay("    } else {");
mSay("      sb.write_byte(c.to_byte())");
mSay("    }");
mSay("  }");
mSay("  sb.to_string()");
mSay("}");
mSay();
mSay("///|");
mSay("/// Normalize a provider/preset/source id to its canonical vendor key.");
mSay("pub fn model_vendor_canonical(vendor : String) -> String {");
mSay("  let k = vendor_key_lower(vendor)");
mSay("  match k {");
for (const [k, v] of [...aliasMap.entries()].sort(([a], [b]) => a.localeCompare(b))) {
  mSay(`    ${str(k)} => ${str(v)}`);
}
mSay("    _ => k");
mSay("  }");
mSay("}");
mSay();
mSay("///|");
mSay("/// Map a coding/station runtime id to its maker vendor (STATION_RUNTIME_VENDORS).");
mSay("pub fn runtime_vendor(runtime : String) -> String {");
mSay("  let k = vendor_key_lower(runtime)");
mSay("  match k {");
for (const r of runtimeVendors) {
  mSay(`    ${str(r.runtime)} => ${str(r.vendor)}`);
}
mSay('    "gemini" => "google"');
mSay("    _ => model_vendor_canonical(k)");
mSay("  }");
mSay("}");
mSay();
mSay("///|");
mSay("/// Resolve `vendor` to its ModelVendorMark, matching Electron ModelVendorIcon -> ModelIcon precedence.");
mSay("pub fn model_vendor_mark(vendor : String) -> Option[ModelVendorMark] {");
mSay("  let k = model_vendor_canonical(vendor)");
mSay("  for a in model_vendor_assets() {");
mSay("    if a.0 == k {");
mSay("      return Some(if a.2 { ModelVendorMark::AssetInvertBw(a.1) } else { ModelVendorMark::AssetMono(a.1) })");
mSay("    }");
mSay("  }");
mSay("  match k {");
for (const entry of modelIcons) {
  if (vendorAssets.some((a) => a.vendor === entry.brand)) continue;
  if (entry.component === "CommaMark") {
    mSay(`    ${str(entry.brand)} => Some(ModelVendorMark::BrandIcon(brand_comma_mark))`);
  } else if (seen.has(entry.component)) {
    mSay(`    ${str(entry.brand)} => Some(ModelVendorMark::BrandLogo(${str(entry.component)}))`);
  } else {
    mSay(`    ${str(entry.brand)} => match icon_named(${str(entry.component)}) { Some(ic) => Some(ModelVendorMark::BrandIcon(ic)); None => None }`);
  }
}
mSay("    _ => None");
mSay("  }");
mSay("}");
mSay();
mSay("///|");
mSay("/// Whether `vendor` resolves to a dedicated vendor mark (rather than fallback SparklesIcon).");
mSay("pub fn has_model_vendor_mark(vendor : String) -> Bool {");
mSay("  model_vendor_mark(vendor) is Some(_)");
mSay("}");
emit(
  "packages/comma_icons/src/model_icons_made.pion",
  mLines.join("\n") + "\n",
  `${vendorAssets.length} model-icons assets, ${modelIcons.length} ModelIcon brands, ${runtimeVendors.length} runtime mappings, ${aliasMap.size} aliases`,
);
