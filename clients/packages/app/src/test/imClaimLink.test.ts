import { describe, expect, it, vi } from "vitest";
import {
  adoptImClaimLinkLocation,
  imClaimLinkRoute,
  imClaimTokenFromLocation,
} from "../imClaimLink";

describe("imClaimLink", () => {
  it("extracts claim tokens from both path and hash locations", () => {
    const token = "cimc_abc12345_XYZ";
    expect(imClaimTokenFromLocation({ pathname: `/im-claim/${token}`, hash: "" })).toBe(
      token
    );
    expect(
      imClaimTokenFromLocation({ pathname: `/im-claim/${token}/`, hash: "" })
    ).toBe(token);
    expect(
      imClaimTokenFromLocation({ pathname: "/", hash: `#/im-claim/${token}?ref=tg` })
    ).toBe(token);
    expect(
      imClaimTokenFromLocation({ pathname: "/im-claim/short", hash: "" })
    ).toBeUndefined();
    expect(
      imClaimTokenFromLocation({ pathname: "/settings", hash: "#/inbox" })
    ).toBeUndefined();
  });

  it("rewrites /im-claim/<token> into the canonical hash route", () => {
    const replaceState = vi.fn();
    const token = "cimc_abc12345_XYZ";
    adoptImClaimLinkLocation(
      { pathname: `/im-claim/${token}`, hash: "" },
      { replaceState }
    );
    expect(replaceState).toHaveBeenCalledWith(null, "", `/#${imClaimLinkRoute(token)}`);
  });

  it("leaves non-claim locations untouched", () => {
    const replaceState = vi.fn();
    adoptImClaimLinkLocation({ pathname: "/", hash: "#/inbox" }, { replaceState });
    expect(replaceState).not.toHaveBeenCalled();
  });
});
