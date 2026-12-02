import { globSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { parse } from "postcss";
import ts from "typescript";

const namedBreakpoint = /^(?:(?:min|max)-)?(?:sm|md|lg|xl|2xl)$/;
const arbitraryBreakpoint = /^(?:min|max)-(?:\[.+\]|\(--[^)]+\))$/;
const widthFeature =
  /(?:\(\s*|[<>]=?\s*)(?:(?:min|max)-)?(?:device-)?width(?=\s*[:)<>=])/i;

function usesViewportWidth(variant: string): boolean {
  return (
    namedBreakpoint.test(variant) ||
    arbitraryBreakpoint.test(variant) ||
    (variant.startsWith("[@media") && widthFeature.test(variant.replaceAll("_", " ")))
  );
}

function viewportUtilities(classes: string): RegExpExecArray[] {
  return [...classes.matchAll(/\S+/g)].filter(([candidate]) => {
    // Colons inside arbitrary selectors, values and media queries are part of
    // the variant or utility. Only top-level colons separate variants.
    let depth = 0;
    let start = 0;
    let viewport = false;
    for (const { 0: character, index } of candidate.matchAll(/\\.|[[\]():]/g)) {
      if (character === "[" || character === "(") depth++;
      if (character === "]" || character === ")") depth--;
      if (character === ":" && depth === 0) {
        viewport ||= usesViewportWidth(candidate.slice(start, index));
        start = index + 1;
      }
    }
    return (
      viewport &&
      depth === 0 &&
      /^!?(?:-?[a-z][\w/-]*(?:\[.+\]|\(.+\))?|\[.+\])!?$/.test(candidate.slice(start))
    );
  });
}

export function findWindowBreakpoints(
  file: string,
  source: string
): { line: number; syntax: string }[] {
  const violations: { line: number; syntax: string }[] = [];
  if (file.endsWith(".css")) {
    parse(source, { from: file }).walkAtRules((rule) => {
      const line = rule.source?.start?.line ?? 1;
      const name = rule.name.toLowerCase();
      if (name === "media" && widthFeature.test(rule.params)) {
        violations.push({ line, syntax: `@media ${rule.params.replace(/\s+/g, " ")}` });
      }
      if (name === "apply") {
        for (const [syntax] of viewportUtilities(rule.params)) {
          violations.push({ line, syntax });
        }
      }
      if (name === "variant" && usesViewportWidth(rule.params)) {
        violations.push({ line, syntax: `@variant ${rule.params}` });
      }
    });
    return violations;
  }

  const tree = ts.createSourceFile(file, source, ts.ScriptTarget.Latest, true);
  function visit(node: ts.Node) {
    if (ts.isStringLiteralLike(node) || ts.isTemplateLiteralToken(node)) {
      if (
        !ts.isJsxAttribute(node.parent) ||
        node.parent.name.getText(tree) === "className"
      ) {
        for (const { 0: syntax, index } of viewportUtilities(node.text)) {
          const { line } = tree.getLineAndCharacterOfPosition(
            node.getStart(tree) + 1 + index
          );
          violations.push({ line: line + 1, syntax });
        }
      }
    }
    ts.forEachChild(node, visit);
  }
  visit(tree);
  return violations;
}

if (import.meta.main) {
  const clients = resolve(import.meta.dirname, "..");
  const app = "packages/app/src";
  // Baseline: zero viewport width exceptions in these paths. Keep it at zero.
  // Full-viewport hosts (such as auth and the native app shells) live outside
  // the window component scope.
  const files = globSync(
    [
      `${app}/components/**/*.{css,js,jsx,ts,tsx}`,
      `${app}/*.css`,
      `${app}/styles/**/*.css`,
    ],
    { cwd: clients, exclude: ["**/*.{test,spec}.{js,jsx,ts,tsx}", "**/*.d.ts"] }
  ).toSorted();
  let violations = 0;
  for (const file of files) {
    for (const { line, syntax } of findWindowBreakpoints(
      file,
      readFileSync(resolve(clients, file), "utf8")
    )) {
      console.error(
        `${file}:${line}: ${syntax}. Use a container query for comma-window or the component's own container.`
      );
      violations++;
    }
  }
  if (violations) process.exitCode = 1;
  else
    console.log(
      `Window breakpoints: ${files.length} files checked, 0 viewport width exceptions.`
    );
}
