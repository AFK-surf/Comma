import { parse } from "postcss";
import { describe, expect, it } from "vitest";
import commaTailwind from "../../vite/comma-tailwind";

const { filter, handler } = commaTailwind().transform;

function rewrite(code: string, id = "/app/styles.css"): string | undefined {
  return handler(code, id)?.code;
}

const css = `@property --spin { syntax: "<angle>"; inherits: false; initial-value: 0deg; }
.plain:hover { color: red; }
.group-hover\\:flex:is(:where(.group):hover *) { display: flex; --tw-gap: 2px; }
.group-hover\\:flex:is(:where(.group):hover *) { animation: spin 1s linear; }
@media (hover: hover) {
  .group-hover\\/row\\:block:is(:where(.group\\/row):hover *) { display: block; }
  .card { & .group-focus\\:ring:is(:where(.group):focus *) { outline: 1px solid; } }
}
.pair:is(:where(.group) > *) { color: blue; }
@keyframes spin { to { transform: rotate(var(--spin)); } }
`;

describe("comma:local-group-selectors", () => {
  it("lets only CSS modules with group selectors into the handler", () => {
    expect(filter.id.test("/app/styles.css")).toBe(true);
    expect(filter.id.test("/app/styles.css?inline")).toBe(true);
    expect(filter.id.test("/app/main.ts")).toBe(false);
    expect(filter.id.test("/app/styles.css.ts")).toBe(false);
    expect(".a:is(:where(.group):hover *) {}".includes(filter.code)).toBe(true);
    expect(".a:hover {}".includes(filter.code)).toBe(false);
    expect(rewrite(".a:is(:where(.group):hover *) {}", "/app/main.ts")).toBeUndefined();
  });

  it("puts the utility class at the end of each group selector and keeps the rest", () => {
    const out = rewrite(css)!;
    const selectors: string[] = [];
    parse(out).walkRules((rule) => {
      selectors.push(rule.selector);
    });
    expect(selectors).toEqual([
      ".plain:hover",
      ":where(.group):hover .group-hover\\:flex",
      ":where(.group):hover .group-hover\\:flex",
      ":where(.group\\/row):hover .group-hover\\/row\\:block",
      ".card",
      // A nested rule's own combinator keeps it as written.
      "& .group-focus\\:ring:is(:where(.group):focus *)",
      // A child combinator is not a local group subject.
      ".pair:is(:where(.group) > *)",
      "to",
    ]);
    // Only selectors change: putting the old ones back gives the input byte for byte.
    const root = parse(out);
    const original: string[] = [];
    parse(css).walkRules((rule) => {
      original.push(rule.selector);
    });
    let i = 0;
    root.walkRules((rule) => {
      rule.selector = original[i++]!;
    });
    expect(root.toString()).toBe(css);
  });

  it("rewrites every rule as it would alone", () => {
    const alone: string[] = [];
    parse(css).walkRules((rule) => {
      const single = rewrite(`${rule.selector} { color: red; }`);
      alone.push(
        single === undefined
          ? rule.selector
          : parse(single).first!.toString().split(" {")[0]!
      );
    });
    const together: string[] = [];
    parse(rewrite(css)!).walkRules((rule) => {
      together.push(rule.selector);
    });
    expect(together).toEqual(alone);
  });

  it("leaves CSS without a rewritable group rule to the next plugin", () => {
    expect(rewrite(".plain { color: red; }")).toBeUndefined();
    expect(rewrite(".a:where(.group) { color: red; }")).toBeUndefined();
  });
});
