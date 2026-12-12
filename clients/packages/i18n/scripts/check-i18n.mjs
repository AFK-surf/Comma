import { access, readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import { selectorShape } from "./catalog-shape.mjs";
import { ensureCompiled, hostCache, viteIsServer } from "./compiled-catalogs.mjs";

const require = createRequire(import.meta.url);
const sharedLocales = JSON.parse(
  await readFile(new URL("../../../shared/i18n/locales.json", import.meta.url), "utf8")
);
const inlangSettings = JSON.parse(
  await readFile(new URL("../project.inlang/settings.json", import.meta.url), "utf8")
);
if (
  sharedLocales.baseLocale !== inlangSettings.baseLocale ||
  JSON.stringify(sharedLocales.locales) !== JSON.stringify(inlangSettings.locales)
) {
  throw new Error(
    `clients/shared/i18n/locales.json (${JSON.stringify(sharedLocales)}) differs from ` +
      `clients/packages/i18n/project.inlang/settings.json (baseLocale=${JSON.stringify(inlangSettings.baseLocale)}, locales=${JSON.stringify(inlangSettings.locales)}).`
  );
}
const locales = sharedLocales.locales;
const pluginUrls = [
  pathToFileURL(require.resolve("@inlang/plugin-message-format")),
  pathToFileURL(require.resolve("@inlang/plugin-m-function-matcher")),
];
await Promise.all(pluginUrls.map((url) => access(url)));
const catalogs = await Promise.all(
  locales.map(async (locale) =>
    JSON.parse(
      await readFile(
        new URL(`../../../shared/i18n/messages/${locale}.json`, import.meta.url),
        "utf8"
      )
    )
  )
);

function entries(catalog) {
  if (!catalog || typeof catalog !== "object" || Array.isArray(catalog)) {
    throw new Error("Each i18n catalog must be an object.");
  }
  return new Map(Object.entries(catalog).filter(([key]) => key !== "$schema"));
}

function strings(value) {
  if (typeof value === "string") return [value];
  if (Array.isArray(value)) return value.flatMap(strings);
  if (value && typeof value === "object") return Object.values(value).flatMap(strings);
  return [];
}

function parameters(value) {
  return [
    ...new Set(
      strings(value).flatMap((text) =>
        [...text.matchAll(/\{\s*([\w]+)\s*\}/g)].map((match) => match[1])
      )
    ),
  ].toSorted();
}

const source = entries(catalogs[0]);
const sourceKeys = [...source.keys()].toSorted();

for (const [index, locale] of locales.entries()) {
  const target = entries(catalogs[index]);
  const targetKeys = [...target.keys()].toSorted();
  if (JSON.stringify(sourceKeys) !== JSON.stringify(targetKeys)) {
    const missing = sourceKeys.filter((key) => !target.has(key));
    const extra = targetKeys.filter((key) => !source.has(key));
    throw new Error(
      `${locale} message keys differ from en (missing: ${missing.join(", ") || "none"}; extra: ${extra.join(", ") || "none"}).`
    );
  }
  for (const key of sourceKeys) {
    const value = target.get(key);
    const values = strings(value);
    if (values.length === 0 || values.some((text) => !text.trim())) {
      throw new Error(`${locale}.${key} is empty.`);
    }
    if (
      JSON.stringify(parameters(source.get(key))) !== JSON.stringify(parameters(value))
    ) {
      throw new Error(`${locale}.${key} parameters differ from en.`);
    }
    if (
      JSON.stringify(selectorShape(source.get(key))) !==
      JSON.stringify(selectorShape(value))
    ) {
      throw new Error(`${locale}.${key} selector shape differs from en.`);
    }
  }
}

// As compile.mjs and a Vite build compile it, so none of them rewrites it.
console.log(
  `Message catalogs: ${await ensureCompiled({ isServer: viteIsServer, cache: hostCache() })}.`
);

const generated = await import(
  new URL(`../src/paraglide/messages.js?catalog-check=${Date.now()}`, import.meta.url)
    .href
);
const missingGenerated = sourceKeys.filter(
  (key) => typeof generated[key] !== "function"
);
if (missingGenerated.length > 0) {
  throw new Error(
    `Paraglide output is missing catalog messages: ${missingGenerated.join(", ")}.`
  );
}

console.log(
  `Validated and compiled ${sourceKeys.length} messages in ${locales.join(", ")}.`
);
