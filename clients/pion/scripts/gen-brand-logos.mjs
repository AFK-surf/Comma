// Writes packages/comma_icons/src/brand_logos_made.pion: the provider brand logos (clients/packages/ui
// provider-brand-logos/*.tsx: Telegram, WeChat, Signal, iMessage, LINE, Linear, Tailscale, the plugins' marks…) as
// SVG documents in their own colours, each by its React export name.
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
  const visit = (n) => {
    if (n.tag === "title") return;
    if (typeof n.tag !== "string") throw new Error(`gen-brand-logos: ${where}: not an element`);
    const attrs = [];
    if (n.tag === "svg") attrs.push(`xmlns="http://www.w3.org/2000/svg"`);
    for (const [k, v] of Object.entries(n.props)) {
      if (skipped.has(k) || k.startsWith("data-") || v === undefined || v === null || v === false) continue;
      if (n.tag === "svg" && (k === "width" || k === "height")) continue;
      attrs.push(`${attrName(k)}="${xmlEscape(v)}"`);
    }
    out += `<${n.tag}${attrs.length ? " " + attrs.join(" ") : ""}`;
    if (n.kids.length === 0) {
      out += "/>";
      return;
    }
    out += ">";
    for (const k of n.kids) visit(k);
    out += `</${n.tag}>`;
  };
  if (tree.length !== 1 || tree[0].tag !== "svg") throw new Error(`gen-brand-logos: ${where}: not one svg`);
  visit(tree[0]);
  return out;
};

const lines = [];
const say = (s = "") => lines.push(s);
say("// GENERATED by clients/pion/scripts/gen-brand-logos.mjs from clients/packages/ui's provider-brand-logos. Do not");
say("// edit: run the script again.");
say();
say("///|");
say("/// The provider brand logos (provider-brand-logos/*.tsx) as SVG documents in their own colours, by export name.");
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
say("  ]");
say("}");
say();
say("///|");
say("/// The logo `name` (its React export, e.g. \"TelegramProviderLogo\") as an SVG document, if there is one.");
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
