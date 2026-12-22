import { createHash } from "node:crypto";
import fs from "node:fs";
import { join } from "node:path";

// Each template starts with the SHA-256 of its JS, followed by Paraglide's
// native declaration. Update both together from an emitTsDeclarations build.
const fixed = ["runtime", "registry", "server", "messages"];
const template = (name) => `scripts/declarations/${name}.d.ts.txt`;

export function declarationInputs(directory) {
  return ["scripts/declarations.mjs", ...fixed.map(template)].flatMap((file) => {
    const path = join(directory, file);
    return [file, fs.existsSync(path) ? fs.readFileSync(path) : ""];
  });
}

const options = '{ locale?: "en" | "zh-CN" }';
const printedOptions = '{\n    locale?: "en" | "zh-CN";\n}';
const literal = /`(?:\\[\s\S]|\$\{i\?\.\w+\}|[^`\\$]|\$(?!\{))*`/g;

// Check the whole initializer. In particular, another binding on the same
// const statement must not disappear from the declaration. Ignore translated
// text, including newlines, escaped backticks and the word "export".
function initializer(locale, name, optional, source) {
  if (!locale) {
    return (
      source ===
      `((inputs${optional ? " = {}" : ""}, options = {}) => {
\tconst locale = experimentalStaticLocale ?? options.locale ?? getLocale()
\tif (locale === "en") return __en.${name}(inputs)
\treturn __zh_cn2.${name}(inputs)
});`
    );
  }
  const literals = [];
  const text = source.replace(literal, (matched) => {
    literals.push(matched);
    return "TEXT";
  });
  const result = "return /** @type {LocalizedString} */ (TEXT)";
  if (text === `(${optional ? "" : "i"}) => {\n\t${result}\n};`) {
    return { kind: "plain", hasInput: !optional, expr: literals[0] };
  }
  if (
    !optional &&
    text ===
      `(i) => {const countPlural = registry.plural("${locale}", i?.count, {});
\tif (countPlural === "one") ${result};
\tif (countPlural === "other") ${result};
\treturn /** @type {LocalizedString} */ ("${name}");
};`
  ) {
    return { kind: "plural", hasInput: true, one: literals[0], other: literals[1] };
  }
  return undefined;
}

// Collapse the validated three-module output (messages/_index.js + en.js +
// zh-CN.js) into one compact static-ESM module with identical semantics and
// zero JSDoc/typedef/wrapper bloat.
function compactMessages(names, en, zh) {
  const lines = [
    "/* eslint-disable */",
    'import { getLocale, experimentalStaticLocale } from "../runtime.js";',
    'import * as registry from "../registry.js";',
    "const L=(o)=>experimentalStaticLocale??o?.locale??getLocale();",
  ];
  for (const name of names) {
    const e = en.get(name);
    const z = zh.get(name);
    if (!e || !z) return undefined;
    if (e.kind === "plain" && z.kind === "plain") {
      const sig = e.hasInput || z.hasInput ? "(i,o)" : "(_,o)";
      lines.push(`export const ${name}=${sig}=>L(o)==="en"?${e.expr}:${z.expr};`);
    } else if (e.kind === "plural" && z.kind === "plural") {
      lines.push(
        `export const ${name}=(i,o)=>{const l=L(o);if(l==="en"){const c=registry.plural("en",i?.count,{});return c==="one"?${e.one}:c==="other"?${e.other}:"${name}";}const c=registry.plural("zh-CN",i?.count,{});return c==="one"?${z.one}:c==="other"?${z.other}:"${name}";};`
      );
    } else {
      return undefined;
    }
  }
  return lines.join("\n") + "\n";
}

// Consume the whole module in order. Each input type must have exactly one
// annotated export. Other formats use Paraglide's declaration emitter.
function messages(source, locale) {
  const prefix =
    "/* eslint-disable */\n" +
    (locale
      ? ""
      : 'import { getLocale, experimentalStaticLocale } from "../runtime.js"\n\n') +
    "/** @typedef {import('../runtime.js').LocalizedString} LocalizedString */\n";
  if (!source.startsWith(prefix)) return;
  let at = prefix.length;
  const inputs = new Map();
  const typedef = /\/\*\* @typedef \{\{(.*?)\}\} ([a-zA-Z_]\w*Inputs) \*\/\n/y;
  typedef.lastIndex = at;
  for (let match; (match = typedef.exec(source)); ) {
    const [, fields, input] = match;
    if (
      inputs.has(input) ||
      (fields &&
        !/^ [a-zA-Z_]\w*: NonNullable<unknown>(, [a-zA-Z_]\w*: NonNullable<unknown>)* $/.test(
          fields
        ))
    )
      return;
    inputs.set(input, fields);
    at = typedef.lastIndex;
  }
  const imports = locale
    ? 'import * as registry from "../registry.js"\n\n\n'
    : 'import * as __en from "./en.js"\nimport * as __zh_cn2 from "./zh-CN.js"\n';
  if (!inputs.size || !source.startsWith(imports, at)) return;
  at += imports.length;
  const types = [
    'export type LocalizedString = import("../runtime.js").LocalizedString;\n',
  ];
  const signatures = [];
  const names = new Set();
  const entries = new Map();
  const annotation = /export const ([a-zA-Z_]\w*) = \/\*\* @type \{(.+?)\} \*\/ /y;
  for (const [input, fields] of inputs) {
    const body = fields
      ? "\n    " + fields.trim().split(", ").join(";\n    ") + ";\n"
      : "";
    types.push(`export type ${input} = {${body}};\n`);
    let doc = "";
    if (!locale) {
      const end = source.indexOf("*/\n", at);
      if (end < at) return;
      doc = source.slice(at, end + 3);
      if (
        !/^\/\*\*\n(?:\*[^\n]*\n)+\*\/\n$/.test(doc) ||
        doc.indexOf("*/") !== doc.length - 3
      )
        return;
      at += doc.length;
    }
    annotation.lastIndex = at;
    const match = annotation.exec(source);
    if (!match || names.has(match[1])) return;
    const [, name, type] = match;
    names.add(name);
    const expected = locale
      ? `(inputs: ${input}) => LocalizedString`
      : `((inputs${fields ? "" : "?"}: ${input}, options?: ${options}) => LocalizedString) & import('../runtime.js').MessageMetadata<${input}, ${options}, {}>`;
    if (type !== expected) return;
    const signature = type
      .replaceAll(options, printedOptions)
      .replace("'../runtime.js'", '"../runtime.js"');
    signatures.push(`${doc}export const ${name}: ${signature};\n`);
    const end = locale ? "\n};" : "\n});";
    const stop = source.indexOf(end, annotation.lastIndex);
    if (stop < 0) return;
    at = stop + end.length;
    const entry = initializer(
      locale,
      name,
      !fields,
      source.slice(annotation.lastIndex, at)
    );
    if (!entry) return;
    if (locale) entries.set(name, entry);
    if (names.size < inputs.size) {
      const separator = locale ? "\n\n" : "\n";
      if (!source.startsWith(separator, at)) return;
      at += separator.length;
    }
  }
  if (at !== source.length) return;
  return { names, entries, text: signatures.join("") + types.join("") };
}

export function writeDeclarations(directory, outdir, files) {
  const output = new Map();
  const read = (file) => fs.readFileSync(join(outdir, file), "utf8");
  const locales = ["", "en", "zh-CN"];
  const scripts = files.filter((file) => file.endsWith(".js"));
  if (scripts.length !== fixed.length + locales.length) return false;
  for (const name of fixed) {
    const path = join(directory, template(name));
    if (!scripts.includes(name + ".js") || !fs.existsSync(path)) return false;
    const text = fs.readFileSync(path, "utf8");
    const hash = createHash("sha256")
      .update(read(name + ".js"))
      .digest("hex");
    if (!text.startsWith("// " + hash + "\n")) return false;
    output.set(name, text.slice(text.indexOf("\n") + 1));
  }
  let keys;
  const parsed = new Map();
  for (const locale of locales) {
    const name = "messages/" + (locale || "_index");
    if (!scripts.includes(name + ".js")) return false;
    const result = messages(read(name + ".js"), locale);
    if (
      !result ||
      (keys &&
        (keys.size !== result.names.size ||
          [...keys].some((key) => !result.names.has(key))))
    )
      return false;
    keys = result.names;
    parsed.set(locale, result.entries);
    output.set(name, result.text);
  }
  const compact = compactMessages(keys, parsed.get("en"), parsed.get("zh-CN"));
  for (const [name, text] of output)
    fs.writeFileSync(join(outdir, name + ".d.ts"), text);
  if (compact) {
    fs.writeFileSync(join(outdir, "messages/_index.js"), compact);
    fs.rmSync(join(outdir, "messages/en.js"), { force: true });
    fs.rmSync(join(outdir, "messages/zh-CN.js"), { force: true });
  }
  return true;
}
