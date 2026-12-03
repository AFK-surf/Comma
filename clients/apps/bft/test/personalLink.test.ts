import { describe, expect, it } from "vitest";
import { personalLinkReturn } from "../src/PersonalLinkPage";

describe("return to personal Comma", () => {
  const state = "a".repeat(32);

  it("returns the grant and state in a fragment of the server's trusted origin", () => {
    const url = new URL(
      personalLinkReturn("https://app.comma.surf", "test=grant", state)!
    );
    expect(url.origin).toBe("https://app.comma.surf");
    expect(url.search).toBe("");
    expect(new URLSearchParams(url.hash.slice(1)).get("grant")).toBe("test=grant");
  });

  it("rejects a path, user info, unsupported scheme and invalid state", () => {
    for (const origin of [
      "//evil.test",
      "https://app.comma.surf/other",
      "https://app.comma.surf@evil.test",
      "ftp://localhost",
    ]) {
      expect(personalLinkReturn(origin, "test-grant", state)).toBeUndefined();
    }
    expect(
      personalLinkReturn("https://app.comma.surf", "test-grant", "invalid")
    ).toBeUndefined();
  });
});
