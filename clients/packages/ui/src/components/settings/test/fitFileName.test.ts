import { expect, it } from "vitest";
import { fitFileName } from "../ProactiveFileCardPreview";

// The Settings preview shortens a long name as the desktop suggestion does
// (MiddleTruncation in ProactiveFileCardHost). Every character is 6 wide here.
const fit = (name: string, characters: number) =>
  fitFileName(name, characters * 6, (text) => [...text].length * 6);

it("leaves a name that fits whole", () => {
  expect(fit("Q4 Review.pdf", 40)).toBe("Q4 Review.pdf");
});

it("cuts a long name between words, keeping its type, with no lone letter by the …", () => {
  const shown = fit("Screenshot 2026-12-10 at 14.32.png", 22);
  expect([...shown].length).toBeLessThanOrEqual(22);
  expect(shown.startsWith("Screenshot")).toBe(true);
  expect(shown.endsWith(".png")).toBe(true);
  const tail = shown.split("…")[1]!;
  expect("Screenshot 2026-12-10 at 14.32.png".endsWith(tail)).toBe(true);
  expect(tail.startsWith("t ")).toBe(false);
});

it("cuts between letters only when no break fits", () => {
  const shown = fit("abcdefghijklmnopqrstuvwxyz.pdf", 15);
  expect([...shown].length).toBeLessThanOrEqual(15);
  expect(shown).toMatch(/^a.*….*z\.pdf$/);
});

it("cuts between letters with no lone letter by the … where it can", () => {
  const shown = fit("Screenshot 2026-12-10 at 14.32.png", 13);
  expect([...shown].length).toBeLessThanOrEqual(13);
  const [head, tail] = shown.split("…");
  expect([...(head ?? "")].length).toBeGreaterThan(1);
  expect(tail?.startsWith("t ")).toBe(false);
  expect("Screenshot 2026-12-10 at 14.32.png".endsWith(tail ?? "-")).toBe(true);
});
