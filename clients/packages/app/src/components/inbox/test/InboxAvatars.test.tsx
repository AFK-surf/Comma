import { render } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { InboxOriginAvatar } from "../InboxAvatars";

describe("InboxOriginAvatar", () => {
  it("renders the glossy circular iMessage logo instead of a flat green disc", () => {
    const { container } = render(<InboxOriginAvatar origin="imessage" />);
    const disc = container.firstElementChild as HTMLElement;
    expect(disc.style.backgroundColor).toBe("");
    const svg = container.querySelector('svg[data-provider-logo="imessage"]');
    expect(svg).not.toBeNull();
    expect(svg?.querySelector("linearGradient")).not.toBeNull();
  });
});
