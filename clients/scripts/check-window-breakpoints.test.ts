import { expect, it } from "vitest";
import { findWindowBreakpoints } from "./check-window-breakpoints.ts";

it("rejects viewport width media queries in CSS", () => {
  expect(
    findWindowBreakpoints(
      "component.css",
      `@media (max-width: 640px) {}
       @supports (display: grid) {
         @MEDIA screen and
           (400px < width <= 800px) {}
       }
       @media (min-device-width: 320px) {}`
    )
  ).toEqual([
    { line: 1, syntax: "@media (max-width: 640px)" },
    { line: 3, syntax: "@media screen and (400px < width <= 800px)" },
    { line: 6, syntax: "@media (min-device-width: 320px)" },
  ]);
});

it("rejects viewport width variants in class lists and CSS directives", () => {
  expect(
    findWindowBreakpoints(
      "component.tsx",
      'const base = "max-sm:hidden sm:grid";\n' +
        'const view = <div className={cn(base, active && "hover:md:!block", ' +
        '"min-[900px]:flex [@media(width>=700px)]:grid")} />;'
    ).map(({ syntax }) => syntax)
  ).toEqual([
    "max-sm:hidden",
    "sm:grid",
    "hover:md:!block",
    "min-[900px]:flex",
    "[@media(width>=700px)]:grid",
  ]);
  expect(
    findWindowBreakpoints(
      "component.css",
      ".view { @apply md:grid; @variant max-xl { display: block; } }"
    ).map(({ syntax }) => syntax)
  ).toEqual(["md:grid", "@variant max-xl"]);
});

it("allows container queries, unrelated media features and text", () => {
  expect(
    findWindowBreakpoints(
      "component.css",
      `/* @media (max-width: 640px) {} */
       @container comma-window (width <= 640px) {}
       @media (hover: none), (prefers-reduced-motion: reduce) {}
       @media (max-height: 640px) {}
       .view { width: 100%; @apply @sm:block; }`
    )
  ).toEqual([]);
  expect(
    findWindowBreakpoints(
      "component.tsx",
      `// Use max-sm:hidden in this example.
       const sizes = { sm: "small" };
       const view = <div title="sm:block" className="text-sm @md:block @max-[640px]/comma-window:hidden before:content-['sm:flex'] [@media(hover:none)]:block" />;`
    )
  ).toEqual([]);
});
