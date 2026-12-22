import { createHash } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { ensureCompiled, viteIsServer } from "../../scripts/compiled-catalogs.mjs";

/** A checkout with one catalog, and a compiler that writes what it was asked for. */
function checkout() {
  const root = mkdtempSync(join(tmpdir(), "comma-i18n-"));
  const directory = join(root, "clients/packages/i18n");
  const messagesDirectory = join(root, "clients/shared/i18n/messages");
  mkdirSync(messagesDirectory, { recursive: true });
  mkdirSync(join(directory, "project.inlang"), { recursive: true });
  writeFileSync(join(root, "pnpm-lock.yaml"), "lockfileVersion: 1");
  writeFileSync(join(messagesDirectory, "en.json"), '{"greeting":"Hello"}');
  writeFileSync(join(directory, "project.inlang/settings.json"), "{}");
  const output = join(directory, "src/paraglide");
  const compilations: string[] = [];
  const compile = async (job: { outdir: string; isServer?: string }) => {
    const catalog = readFileSync(join(messagesDirectory, "en.json"), "utf8");
    compilations.push(catalog);
    rmSync(job.outdir, { recursive: true, force: true });
    mkdirSync(join(job.outdir, "messages"), { recursive: true });
    writeFileSync(join(job.outdir, "messages/en.js"), catalog);
    writeFileSync(join(job.outdir, "runtime.js"), `isServer = ${job.isServer}`);
  };
  return {
    root,
    directory,
    messagesDirectory,
    output,
    compilations,
    ensure: (given: { isServer?: string; cache?: string; backfill?: string } = {}) =>
      ensureCompiled({ directory, compile, ...given }),
  };
}

describe("compiled message catalogs", () => {
  it("tries a whole host copy before CI restores the Actions cache", async () => {
    const first = checkout();
    const cache = join(first.root, "cache");
    const { directory, output } = checkout();
    const probe = () =>
      ensureCompiled({ directory, cache, isServer: viteIsServer, restoreOnly: true });
    expect(await probe()).toBe("missing");
    expect(existsSync(output)).toBe(false);
    await first.ensure({ cache, isServer: viteIsServer });
    expect(await probe()).toBe("restored");
    expect(await probe()).toBe("current");
    rmSync(output, { recursive: true });
    rmSync(join(cache, readdirSync(cache)[0]!, "runtime.js"));
    expect(await probe()).toBe("missing");
    expect(existsSync(output)).toBe(false);
  });

  it("fills a cold host from a checked Actions copy or a new compilation", async () => {
    const first = checkout();
    const cache = join(first.root, "actions");
    await first.ensure({ cache });
    const second = checkout();
    const host = join(second.root, "host");
    expect(await second.ensure({ cache, backfill: host })).toBe("restored");
    expect(await checkout().ensure({ cache: host })).toBe("restored");

    // A damaged Actions entry must never become the next guest's input.
    const otherHost = join(second.root, "other-host");
    writeFileSync(join(cache, readdirSync(cache)[0]!, "runtime.js"), "damaged");
    expect(await checkout().ensure({ cache, backfill: otherHost })).toBe("compiled");
    const next = checkout();
    expect(await next.ensure({ cache: otherHost })).toBe("restored");
    expect(readFileSync(join(next.output, "runtime.js"), "utf8")).toBe(
      "isServer = undefined"
    );
  });

  it("compiles once for the same catalogs and again when one changes", async () => {
    const { messagesDirectory, output, compilations, ensure } = checkout();

    expect(await ensure()).toBe("compiled");
    expect(await ensure()).toBe("current");
    expect(compilations).toHaveLength(1);

    writeFileSync(join(messagesDirectory, "en.json"), '{"greeting":"Hi"}');
    expect(await ensure()).toBe("compiled");
    expect(readFileSync(join(output, "messages/en.js"), "utf8")).toBe(
      '{"greeting":"Hi"}'
    );

    writeFileSync(join(messagesDirectory, "zh-CN.json"), '{"greeting":"你好"}');
    expect(await ensure()).toBe("compiled");
    expect(compilations).toHaveLength(3);
  });

  it("compiles again when the lockfile or the runtime's server expression changes", async () => {
    const { root, output, ensure } = checkout();

    expect(await ensure()).toBe("compiled");
    expect(await ensure({ isServer: viteIsServer })).toBe("compiled");
    expect(readFileSync(join(output, "runtime.js"), "utf8")).toBe(
      `isServer = ${viteIsServer}`
    );
    expect(await ensure({ isServer: viteIsServer })).toBe("current");

    writeFileSync(join(root, "pnpm-lock.yaml"), "lockfileVersion: 2");
    expect(await ensure({ isServer: viteIsServer })).toBe("compiled");
  });

  it("compiles again when the output is not the one it compiled", async () => {
    const { output, compilations, ensure } = checkout();
    await ensure();

    // Another compiler wrote the directory.
    writeFileSync(join(output, "runtime.js"), "isServer = somethingElse");
    expect(await ensure()).toBe("compiled");

    rmSync(join(output, "messages/en.js"));
    expect(await ensure()).toBe("compiled");
    expect(compilations).toHaveLength(3);
  });

  it("does not take a failed compilation for an output", async () => {
    const { directory, messagesDirectory, compilations, ensure } = checkout();
    await ensure();
    writeFileSync(join(messagesDirectory, "en.json"), '{"greeting":"Hi"}');

    const failing = ensureCompiled({
      directory,
      compile: async () => {
        throw new Error("invalid catalog");
      },
    });
    await expect(failing).rejects.toThrow("invalid catalog");
    expect(readdirSync(directory).toSorted()).toEqual(["project.inlang", "src"]);

    expect(await ensure()).toBe("compiled");
    expect(compilations).toHaveLength(2);
  });

  it("leaves the output whole for its readers while it compiles or restores another", async () => {
    const cache = join(mkdtempSync(join(tmpdir(), "comma-i18n-cache-")), "comma-i18n");
    const first = checkout();
    await first.ensure({ cache, isServer: viteIsServer });

    const second = checkout();
    await second.ensure({ cache });
    const seen: string[] = [];
    // Another process of the job reads the output while this one compiles.
    const reading = ensureCompiled({
      directory: second.directory,
      cache,
      isServer: "typeof document === 'undefined'",
      compile: async (job: { outdir: string; isServer?: string }) => {
        // Paraglide empties the directory it compiles into.
        rmSync(job.outdir, { recursive: true, force: true });
        seen.push(readFileSync(join(second.output, "messages/en.js"), "utf8"));
        mkdirSync(join(job.outdir, "messages"), { recursive: true });
        writeFileSync(join(job.outdir, "messages/en.js"), "compiled");
        writeFileSync(join(job.outdir, "runtime.js"), `isServer = ${job.isServer}`);
      },
    });
    expect(await reading).toBe("compiled");
    expect(seen).toEqual(['{"greeting":"Hello"}']);
    expect(readFileSync(join(second.output, "messages/en.js"), "utf8")).toBe(
      "compiled"
    );

    expect(await second.ensure({ cache, isServer: viteIsServer })).toBe("restored");
    expect(readFileSync(join(second.output, "runtime.js"), "utf8")).toBe(
      `isServer = ${viteIsServer}`
    );
    // Nothing is left beside the output.
    expect(readdirSync(second.directory).toSorted()).toEqual(["project.inlang", "src"]);
  });

  it("gives a host's next checkout the output from the cache, each variant its own", async () => {
    const cache = join(mkdtempSync(join(tmpdir(), "comma-i18n-cache-")), "comma-i18n");
    const first = checkout();
    expect(await first.ensure({ cache })).toBe("compiled");
    expect(await first.ensure({ cache, isServer: viteIsServer })).toBe("compiled");

    const second = checkout();
    expect(await second.ensure({ cache })).toBe("restored");
    expect(readFileSync(join(second.output, "runtime.js"), "utf8")).toBe(
      "isServer = undefined"
    );
    expect(await second.ensure({ cache, isServer: viteIsServer })).toBe("restored");
    expect(readFileSync(join(second.output, "runtime.js"), "utf8")).toBe(
      `isServer = ${viteIsServer}`
    );
    expect(await second.ensure({ cache, isServer: viteIsServer })).toBe("current");
    expect(second.compilations).toHaveLength(0);
  });

  it("restores into the output directory a build reads, file by file", async () => {
    const cache = join(mkdtempSync(join(tmpdir(), "comma-i18n-cache-")), "comma-i18n");
    const first = checkout();
    await first.ensure({ cache, isServer: viteIsServer });

    // Forge runs its Vite builds at once: one restores the variant they all
    // read while another already reads it. The directory stays, with every
    // file; what an earlier output left goes.
    const second = checkout();
    await second.ensure({ cache });
    writeFileSync(join(second.output, "stale.js"), "");
    const directory = statSync(second.output).ino;
    expect(await second.ensure({ cache, isServer: viteIsServer })).toBe("restored");
    expect(statSync(second.output).ino).toBe(directory);
    expect(readFileSync(join(second.output, "runtime.js"), "utf8")).toBe(
      `isServer = ${viteIsServer}`
    );
    expect(existsSync(join(second.output, "stale.js"))).toBe(false);
    expect(
      readdirSync(second.output).filter((name) => name.startsWith(".partial"))
    ).toEqual([]);
    expect(await second.ensure({ cache, isServer: viteIsServer })).toBe("current");
  });

  it("compiles over a cache entry that is not whole and replaces it", async () => {
    const cache = mkdtempSync(join(tmpdir(), "comma-i18n-cache-"));
    const first = checkout();
    await first.ensure({ cache });
    const [entry] = readdirSync(cache);
    rmSync(join(cache, entry!, "messages/en.js"));

    const second = checkout();
    expect(await second.ensure({ cache })).toBe("compiled");
    expect(existsSync(join(cache, entry!, "messages/en.js"))).toBe(true);

    const third = checkout();
    expect(await third.ensure({ cache })).toBe("restored");
  });
});

function declarations(change?: (files: Record<string, string>) => void) {
  const { directory, output } = checkout();
  const scripts = join(directory, "scripts");
  mkdirSync(join(scripts, "declarations"), { recursive: true });
  const generator = join(scripts, "declarations.mjs");
  writeFileSync(generator, "first");
  const files: Record<string, string> = {};
  for (const name of ["runtime", "registry", "server", "messages"]) {
    const source = `export const id = "${name}"`;
    files[name + ".js"] = source;
    const hash = createHash("sha256").update(source).digest("hex");
    writeFileSync(
      join(scripts, "declarations", name + ".d.ts.txt"),
      `// ${hash}\nexport const id: "${name}";\n`
    );
  }

  const header = "/* eslint-disable */\n";
  const types = `/** @typedef {import('../runtime.js').LocalizedString} LocalizedString */
/** @typedef {{}} HelloInputs */
/** @typedef {{ name: NonNullable<unknown> }} GreetingInputs */
/** @typedef {{ count: NonNullable<unknown>, label: NonNullable<unknown> }} ItemsInputs */
`;
  const options = '{ locale?: "en" | "zh-CN" }';
  const index = (name: string, input: string, optional: boolean) => `/**
* | output |
* | --- |
* | "export" |
*/
export const ${name} = /** @type {((inputs${optional ? "?" : ""}: ${input}, options?: ${options}) => LocalizedString) & import('../runtime.js').MessageMetadata<${input}, ${options}, {}>} */ ((inputs${optional ? " = {}" : ""}, options = {}) => {
\tconst locale = experimentalStaticLocale ?? options.locale ?? getLocale()
\tif (locale === "en") return __en.${name}(inputs)
\treturn __zh_cn2.${name}(inputs)
});`;
  files["messages/_index.js"] =
    `${header}import { getLocale, experimentalStaticLocale } from "../runtime.js"

${types}import * as __en from "./en.js"
import * as __zh_cn2 from "./zh-CN.js"
${index("hello", "HelloInputs", true)}
${index("greeting", "GreetingInputs", false)}
${index("items", "ItemsInputs", false)}`;
  for (const locale of ["en", "zh-CN"]) {
    files[`messages/${locale}.js`] =
      `${header}${types}import * as registry from "../registry.js"


export const hello = /** @type {(inputs: HelloInputs) => LocalizedString} */ () => {
\treturn /** @type {LocalizedString} */ (\`export\`)
};

export const greeting = /** @type {(inputs: GreetingInputs) => LocalizedString} */ (i) => {
\treturn /** @type {LocalizedString} */ (\`Hello, \${i?.name}\`)
};

export const items = /** @type {(inputs: ItemsInputs) => LocalizedString} */ (i) => {const countPlural = registry.plural("${locale}", i?.count, {});
\tif (countPlural === "one") return /** @type {LocalizedString} */ (\`\${i?.label} item\`);
\tif (countPlural === "other") return /** @type {LocalizedString} */ (\`\${i?.label} items\`);
\treturn /** @type {LocalizedString} */ ("items");
};`;
  }
  change?.(files);
  const calls: boolean[] = [];
  const ensure = () =>
    ensureCompiled({
      directory,
      compile: async ({ outdir, emitTsDeclarations }) => {
        calls.push(emitTsDeclarations);
        mkdirSync(join(outdir, "messages"), { recursive: true });
        for (const [file, source] of Object.entries(files)) {
          writeFileSync(join(outdir, file), source);
          if (emitTsDeclarations)
            writeFileSync(join(outdir, file.replace(/\.js$/, ".d.ts")), "native");
        }
      },
    });
  return {
    calls,
    ensure,
    generator,
    output,
    read: (file: string) => readFileSync(join(output, file + ".d.ts"), "utf8"),
  };
}

describe("catalog declarations", () => {
  it("preserves optional inputs, required plural inputs and message metadata in both locales", async () => {
    const { calls, ensure, read } = declarations();
    await ensure();
    expect(calls).toEqual([false]);
    expect(read("runtime")).toBe('export const id: "runtime";\n');
    const index = read("messages/_index");
    expect(index).toContain("export const hello: ((inputs?: HelloInputs, options?: {");
    expect(index).toContain("export const greeting: ((inputs: GreetingInputs,");
    expect(index).toContain("export const items: ((inputs: ItemsInputs, options?: {");
    expect(index).toContain('locale?: "en" | "zh-CN";');
    expect(index).toContain('import("../runtime.js").MessageMetadata<ItemsInputs, {');
    for (const name of ["messages/en", "messages/zh-CN"]) {
      expect(read(name)).toContain(
        "export const items: (inputs: ItemsInputs) => LocalizedString;"
      );
      expect(read(name)).toContain(
        "export type ItemsInputs = {\n    count: NonNullable<unknown>;\n    label: NonNullable<unknown>;\n};"
      );
    }
  });

  it.each([
    "runtime.js",
    "registry.js",
    "server.js",
    "messages.js",
    "messages/en.js",
    "messages/zh-CN.js",
    "messages/_index.js",
  ])("uses native declarations for an unexpected export in %s", async (file) => {
    const { calls, ensure, read } = declarations((files) => {
      files[file] += "\nexport {extra} from './extra.js';";
    });
    expect(await ensure()).toBe("compiled");
    expect(calls).toEqual([false, true]);
    expect(read("messages/_index")).toBe("native");
    expect(await ensure()).toBe("current");
  });

  it("compacts validated message modules into one static ESM file with full parity", async () => {
    const runtimeJs = [
      "export let experimentalStaticLocale = undefined;",
      "let current = 'en';",
      "export const setLocale = (l) => { current = l; };",
      "export const setStatic = (l) => { experimentalStaticLocale = l; };",
      "export const getLocale = () => current;",
    ].join("\n");
    const registryJs =
      "export const plural = (locale, count) => (locale === 'en' && count === 1 ? 'one' : Number.isFinite(count) && count >= 0 ? 'other' : 'zero');";
    const { ensure, generator, output } = declarations((files) => {
      files["runtime.js"] = runtimeJs;
      files["registry.js"] = registryJs;
      files["messages/en.js"] = files["messages/en.js"]!.replace(
        "`Hello, ${i?.name}`",
        () => "`~$${i?.name} \\`quoted\\`\\nline`"
      );
      files["messages/zh-CN.js"] = files["messages/zh-CN.js"]!.replace(
        "`Hello, ${i?.name}`",
        () => "`约$${i?.name} \\`引用\\`\\n行`"
      );
    });
    const scripts = join(output, "../../scripts");
    writeFileSync(
      generator,
      readFileSync(join(import.meta.dirname, "../../scripts/declarations.mjs"), "utf8")
    );
    for (const [name, src] of [
      ["runtime", runtimeJs],
      ["registry", registryJs],
    ] as const) {
      writeFileSync(
        join(scripts, "declarations", `${name}.d.ts.txt`),
        `// ${createHash("sha256").update(src).digest("hex")}\nexport {};\n`
      );
    }
    expect(await ensure()).toBe("compiled");
    expect(existsSync(join(output, "messages/en.js"))).toBe(false);
    expect(existsSync(join(output, "messages/zh-CN.js"))).toBe(false);
    expect(existsSync(join(output, "messages/_index.js"))).toBe(true);
    expect(existsSync(join(output, "messages/_index.d.ts"))).toBe(true);
    expect(existsSync(join(output, "messages/en.d.ts"))).toBe(true);
    expect(existsSync(join(output, "messages/zh-CN.d.ts"))).toBe(true);
    const compacted = readFileSync(join(output, "messages/_index.js"), "utf8");
    expect(compacted).not.toContain("@typedef");
    expect(compacted).not.toContain("__zh_cn2");
    expect(compacted).toContain(
      'import { getLocale, experimentalStaticLocale } from "../runtime.js";'
    );
    expect(compacted).toContain('import * as registry from "../registry.js";');
    // Evaluate in-process so tests remain compatible with in-memory tmpdir().
    let currentLocale = "en";
    let staticLocale: string | undefined;
    const registry = {
      plural: (locale: string, count: unknown) =>
        locale === "en" && count === 1
          ? "one"
          : typeof count === "number" && Number.isFinite(count) && count >= 0
            ? "other"
            : "zero",
    };
    const body = compacted
      .replace(/^\/\* eslint-disable \*\/\n/, "")
      .replace(
        'import { getLocale, experimentalStaticLocale } from "../runtime.js";\n',
        ""
      )
      .replace('import * as registry from "../registry.js";\n', "")
      .replaceAll(/^export const /gm, "const ");
    const m = new Function(
      "getLocale",
      "experimentalStaticLocale",
      "registry",
      `${body}\nreturn { hello, greeting, items };`
    )(() => currentLocale, staticLocale, registry);
    expect(m.hello()).toBe("export");
    expect(m.hello(undefined, { locale: "zh-CN" })).toBe("export");
    expect(m.greeting({ name: "42" })).toBe("~$42 `quoted`\nline");
    expect(m.greeting({ name: "42" }, { locale: "zh-CN" })).toBe("约$42 `引用`\n行");
    expect(m.greeting({ name: "42" }, { locale: "fr" })).toBe("约$42 `引用`\n行");
    expect(m.items({ count: 1, label: "One" })).toBe("One item");
    expect(m.items({ count: 2, label: "Two" })).toBe("Two items");
    expect(m.items({ count: -1, label: "Bad" })).toBe("items");
    expect(m.items({ count: 1, label: "一" }, { locale: "zh-CN" })).toBe("一 items");
    currentLocale = "zh-CN";
    expect(m.greeting({ name: "7" })).toBe("约$7 `引用`\n行");
    staticLocale = "en";
    const mStatic = new Function(
      "getLocale",
      "experimentalStaticLocale",
      "registry",
      `${body}\nreturn { greeting };`
    )(() => currentLocale, staticLocale, registry);
    expect(mStatic.greeting({ name: "7" }, { locale: "zh-CN" })).toBe(
      "~$7 `quoted`\nline"
    );
  });

  it("keeps native message modules when locales disagree on plain vs plural shape", async () => {
    const { calls, ensure, generator, output } = declarations((files) => {
      files["messages/zh-CN.js"] = files["messages/zh-CN.js"]!.replace(
        `export const items = /** @type {(inputs: ItemsInputs) => LocalizedString} */ (i) => {const countPlural = registry.plural("zh-CN", i?.count, {});
\tif (countPlural === "one") return /** @type {LocalizedString} */ (\`\${i?.label} item\`);
\tif (countPlural === "other") return /** @type {LocalizedString} */ (\`\${i?.label} items\`);
\treturn /** @type {LocalizedString} */ ("items");
};`,
        () => `export const items = /** @type {(inputs: ItemsInputs) => LocalizedString} */ (i) => {
\treturn /** @type {LocalizedString} */ (\`\${i?.label} items\`)
};`
      );
    });
    writeFileSync(
      generator,
      readFileSync(join(import.meta.dirname, "../../scripts/declarations.mjs"), "utf8")
    );
    expect(await ensure()).toBe("compiled");
    expect(calls).toEqual([false]);
    expect(existsSync(join(output, "messages/en.js"))).toBe(true);
    expect(existsSync(join(output, "messages/zh-CN.js"))).toBe(true);
    expect(readFileSync(join(output, "messages/_index.js"), "utf8")).toContain(
      "__zh_cn2"
    );
  });

  it("invalidates declarations when the generator changes", async () => {
    const { calls, ensure, generator } = declarations();
    await ensure();
    expect(await ensure()).toBe("current");
    writeFileSync(generator, "second");
    expect(await ensure()).toBe("compiled");
    expect(calls).toEqual([false, false]);
  });
});
