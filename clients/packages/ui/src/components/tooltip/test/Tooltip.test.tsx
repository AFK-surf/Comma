import { initializeCommaI18n } from "@comma/i18n";
import { describe, expect, it, onTestFinished, vi } from "vitest";
import { render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";

import { Button } from "../../Button";
import { Tooltip } from "../Tooltip";
import { TooltipBubble } from "../TooltipBubble";

describe("Tooltip", () => {
  it("opens immediately without motion on keyboard focus", async () => {
    const user = userEvent.setup();
    render(
      <Tooltip content="Keyboard tip" delay={300}>
        <Button>Focus target</Button>
      </Tooltip>
    );

    await user.tab();

    expect(
      await screen.findByRole("tooltip", { name: "Keyboard tip" })
    ).toHaveAttribute("data-instant", "true");
  });

  it("supports controlled visibility without blocking a later reopen", async () => {
    const user = userEvent.setup();
    const onOpenChange = vi.fn();
    const { rerender } = render(
      <Tooltip
        content="Controlled tip"
        delay={0}
        isOpen={false}
        onOpenChange={onOpenChange}
      >
        <Button>Controlled trigger</Button>
      </Tooltip>
    );
    const trigger = screen.getByRole("button", { name: "Controlled trigger" });

    setInteractionModality("pointer");
    await user.hover(trigger);
    expect(onOpenChange).toHaveBeenLastCalledWith(true);
    expect(screen.queryByRole("tooltip")).toBeNull();

    rerender(
      <Tooltip content="Controlled tip" delay={0} isOpen onOpenChange={onOpenChange}>
        <Button>Controlled trigger</Button>
      </Tooltip>
    );
    expect(screen.getByRole("tooltip")).toHaveTextContent("Controlled tip");

    rerender(
      <Tooltip
        content="Controlled tip"
        delay={0}
        isOpen={false}
        onOpenChange={onOpenChange}
      >
        <Button>Controlled trigger</Button>
      </Tooltip>
    );
    expect(screen.queryByRole("tooltip")).toBeNull();

    await user.unhover(trigger);
    await user.hover(trigger);
    expect(onOpenChange).toHaveBeenLastCalledWith(true);
  });
});

it.each([
  ["en", "Keyboard shortcut: Shift Enter"],
  ["zh-CN", "快捷键：Shift Enter"],
] as const)("labels shortcut symbols in %s", (locale, expected) => {
  initializeCommaI18n([locale]);
  onTestFinished(() => {
    initializeCommaI18n(["en"]);
  });
  render(
    <TooltipBubble
      content="Send"
      rows={[{ label: "Send", shortcut: ["⇧", "↩"], shortcutLabel: "Shift Enter" }]}
    />
  );
  expect(screen.getByLabelText(expected)).toHaveTextContent("⇧↩");
});
