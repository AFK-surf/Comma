import { describe, expect, it } from "vitest";
import { LAUNCHER_COMPOSE_MAX_CHARS, launcherLinkRoute } from "../launcher-link";

const parse = (url: string) => launcherLinkRoute(url, "comma-staging");

describe("launcher link", () => {
  it("opens Home, a Task, or Home with words in its draft", () => {
    expect(parse("comma-staging://home")).toBe("/");
    expect(parse("comma-staging://task/wsp_1/grp_1/cnv_1")).toBe(
      "/inbox/wsp_1/grp_1/cnv_1"
    );
    expect(
      parse("comma-staging://home/compose?text=Book%20a%20table%20%26%20taxi")
    ).toBe(`/?draft=${encodeURIComponent('"Book a table & taxi"')}`);
    expect(parse("comma-staging://home/compose?text=42")).toBe(
      `/?draft=${encodeURIComponent('"42"')}`
    );
  });

  it("is nothing for another scheme, another shape, or more than it may carry", () => {
    for (const url of [
      "comma://home",
      "https://home/compose?text=hi",
      "comma-staging://home/compose",
      "comma-staging://home/compose?text=%20",
      "comma-staging://home/compose?text=hi&entry=raycast",
      "comma-staging://home/compose?text=hi&send=1",
      "comma-staging://home/compose?text=hi&text=again",
      `comma-staging://home/compose?text=${"a".repeat(LAUNCHER_COMPOSE_MAX_CHARS + 1)}`,
      "comma-staging://home/settings",
      "comma-staging://user@home",
      "comma-staging://task/wsp_1/grp_1",
      "comma-staging://task/wsp_1/grp_1/cnv%2F1",
      "not a url",
    ]) {
      expect(parse(url)).toBeUndefined();
    }
  });
});
