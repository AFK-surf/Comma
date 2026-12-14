import { parse, type Rule } from "postcss";
import { transform, type Selector } from "lightningcss";

/**
 * Keep Tailwind's rule order and specificity, but put the utility class at
 * the end of group selectors. A universal subject inside :is() makes Blink
 * invalidate unrelated descendants when the group state changes.
 */
function localGroupSubject(selector: Selector): Selector | undefined {
  if (
    selector.some((part) => part.type === "combinator") ||
    !selector.some((part) => part.type === "class" || part.type === "nesting")
  ) {
    return undefined;
  }
  const index = selector.findIndex(
    (part) =>
      part.type === "pseudo-class" && part.kind === "is" && part.selectors.length === 1
  );
  const part = selector[index];
  if (part?.type !== "pseudo-class" || part.kind !== "is") return undefined;
  const inner = part.selectors[0]!;
  const group = inner[0];
  const combinator = inner.at(-2);
  if (
    group?.type !== "pseudo-class" ||
    group.kind !== "where" ||
    group.selectors.length !== 1 ||
    group.selectors[0]?.length !== 1 ||
    group.selectors[0][0]?.type !== "class" ||
    !/^group(?:\/|$)/.test(group.selectors[0][0].name) ||
    combinator?.type !== "combinator" ||
    combinator.value !== "descendant" ||
    inner.at(-1)?.type !== "universal" ||
    inner.slice(0, -2).some((item) => item.type === "combinator")
  ) {
    return undefined;
  }
  return [
    ...inner.slice(0, -1),
    ...selector.slice(0, index),
    ...selector.slice(index + 1),
  ];
}

/** Apply the same CSS to production, Storybook and browser fixtures. */
export default function commaTailwind() {
  return {
    name: "comma:local-group-selectors",
    enforce: "pre" as const,
    transform: {
      // Rolldown skips other modules without a call into JavaScript.
      filter: {
        id: /\.css(?:$|\?)/,
        code: ":where(.group",
      },
      handler(code: string, id: string) {
        if (!id.split("?")[0]?.endsWith(".css") || !code.includes(":where(.group")) {
          return undefined;
        }
        // Preserve declarations: recompiling them can change custom property
        // registration and animation behavior.
        const root = parse(code, { from: id });
        const targets: Rule[] = [];
        root.walkRules((rule) => {
          if (rule.selector.includes(":is(:where(.group")) targets.push(rule);
        });
        if (targets.length === 0) return undefined;
        // One Lightning CSS pass for all selectors. Each rule carries its own
        // property, so merged, dropped or split rules cannot shift the others.
        const result = transform({
          filename: "group-selector.css",
          code: Buffer.from(
            targets
              .map((rule, i) => `${rule.selector} { --comma-selector-${i}: 0; }`)
              .join("\n")
          ),
          visitor: { Selector: localGroupSubject },
        });
        parse(result.code.toString()).walkDecls(/^--comma-selector-\d+$/, (decl) => {
          const target = targets[Number(decl.prop.slice("--comma-selector-".length))];
          if (target && decl.parent?.type === "rule")
            target.selector = (decl.parent as Rule).selector;
        });
        const output = root.toResult({
          to: id,
          map: { inline: false, annotation: false },
        });
        return { code: output.css, map: output.map?.toString() };
      },
    },
  };
}
