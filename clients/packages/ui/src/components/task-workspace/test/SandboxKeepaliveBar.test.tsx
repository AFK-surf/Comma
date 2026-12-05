import userEvent from "@testing-library/user-event";
import { render, screen } from "@comma/test-utils/render";
import { describe, expect, it, vi } from "vitest";
import { SandboxKeepaliveBar, keepaliveDate } from "../SandboxKeepaliveBar";

describe("SandboxKeepaliveBar", () => {
  it("says until when the sandbox is billed and stops on press", async () => {
    const user = userEvent.setup();
    const onStop = vi.fn();
    const until = "2026-12-31T08:00:00Z";
    render(<SandboxKeepaliveBar onStop={onStop} until={until} />);
    expect(screen.getByTestId("sandbox-keepalive-bar")).toHaveTextContent(
      keepaliveDate(until, "en") ?? ""
    );
    await user.click(screen.getByRole("button", { name: "Stop keepalive" }));
    expect(onStop).toHaveBeenCalledTimes(1);
  });

  it("shows nothing for an expiry that is no date", () => {
    expect(keepaliveDate("soon", "en")).toBeNull();
    render(<SandboxKeepaliveBar onStop={vi.fn()} until="soon" />);
    expect(screen.queryByTestId("sandbox-keepalive-bar")).toBeNull();
  });

  it("renders Renew button when onRenew is provided and calls it on press", async () => {
    const user = userEvent.setup();
    const onRenew = vi.fn();
    render(
      <SandboxKeepaliveBar
        onRenew={onRenew}
        onStop={vi.fn()}
        until="2026-12-31T08:00:00Z"
      />
    );
    await user.click(screen.getByRole("button", { name: "Renew" }));
    expect(onRenew).toHaveBeenCalledTimes(1);
  });
});
