import { fireEvent, render, screen, within } from "@comma/test-utils/render";
import { flush } from "@comma/test-utils/fake-clock";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import type {
  AscStatusValue,
  AscSummaryValue,
  PluginsValue,
} from "@comma/core/contract";
import { describe, expect, it, vi } from "vitest";
import { AscHandOffContext } from "../AscKit";
import { AscNewTabSection } from "../AscNewTabSection";

const WS = "ws-1";
const status: AscStatusValue = {
  status: "ready",
  data: {
    plugin_enabled: true,
    connected: true,
    needs_reauthorization: false,
    has_vendor_number: true,
    default_app_id: "app-1",
    default_app_name: "Comma",
    default_bundle_id: "surf.comma.ios",
    apps: [{ id: "app-1", name: "Comma", bundle_id: "surf.comma.ios" }],
  },
};
const summary: AscSummaryValue = {
  status: "ready",
  reading: false,
  data: {
    app_id: "app-1",
    cached: false,
    items: [
      { view: "xcode-cloud", text: "Latest build failed", tone: "attention" },
      { view: "testflight", text: "Latest #23, 3 active", tone: "neutral" },
      { view: "app-review", text: "1.0.5 waiting for review", tone: "progress" },
      { view: "aso", text: "2 low-rating reviews need reply", tone: "attention" },
    ],
  },
};

function setup(summaryValue: AscSummaryValue | undefined) {
  const subscribed: Record<string, unknown>[] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "plugins"
        ? ({
            status: "ready",
            workspace: WS,
            installed: ["app-store-connect"],
            plugins: [],
            categories: [],
          } satisfies PluginsValue)
        : topic.topic === "ascStatus"
          ? status
          : topic.topic === "ascSummary"
            ? summaryValue
            : undefined,
    onSubscribe: (topic) => subscribed.push(topic),
  });
  const handOff = vi.fn(async (_text: string) => undefined);
  const onOpen = vi.fn();
  render(
    core.wrap(
      <AscHandOffContext.Provider value={handOff}>
        <AscNewTabSection
          installedIn={WS}
          onOpen={onOpen}
          onOpenTask={() => undefined}
        />
      </AscHandOffContext.Provider>
    )
  );
  return { handOff, onOpen, subscribed };
}

describe("the App Store Connect overview launch readiness", () => {
  it("says what needs the person, queues it to open, and hands all of it to Comma in one place", async () => {
    const { handOff, onOpen, subscribed } = setup(summary);
    await flush();
    expect(subscribed).toContainEqual({
      topic: "ascSummary",
      workspace: WS,
      locale: "en",
    });

    const figure = screen.getByRole("region", { name: "Launch readiness" });
    within(figure).getByRole("heading", { name: "2 items need you" });
    within(figure).getByText("1 of 4 on track");
    // The queue holds only what needs the person, in the order of the work; each line opens its view.
    const queue = within(figure)
      .getAllByRole("button")
      .map((node) => node.getAttribute("aria-label"))
      .filter(Boolean);
    expect(queue).toEqual([
      "Hand everything that needs you to Comma",
      "Xcode Cloud: Latest build failed",
      "ASO: 2 low-rating reviews need reply",
    ]);
    fireEvent.click(
      within(figure).getByRole("button", { name: "Xcode Cloud: Latest build failed" })
    );
    expect(onOpen).toHaveBeenCalledWith("xcode-cloud", WS);

    fireEvent.click(
      screen.getByRole("button", { name: "Hand everything that needs you to Comma" })
    );
    await flush();
    expect(handOff).toHaveBeenCalledOnce();
    const prompt = handOff.mock.calls[0]![0];
    for (const part of [
      "Comma",
      "Xcode Cloud",
      "Latest build failed",
      "ASO",
      "2 low-rating reviews need reply",
    ])
      expect(prompt).toContain(part);
    // Handing over sends nothing and opens nothing more.
    expect(onOpen).toHaveBeenCalledOnce();

    // Each stage lists its views; a line that is fine offers no hand-off of its own and still opens its view.
    expect(screen.getAllByRole("button", { name: /Comma$/ })).toHaveLength(1);
    fireEvent.click(
      screen.getByRole("button", { name: "TestFlight: Latest #23, 3 active" })
    );
    expect(onOpen).toHaveBeenLastCalledWith("testflight", WS);
  });

  it("holds the card's room while the summary is first read, with no hand-off yet", async () => {
    setup({ status: "loading" });
    await flush();
    const figure = screen.getByRole("region", { name: "Launch readiness" });
    expect(figure.getAttribute("aria-busy")).toBe("true");
    expect(screen.queryByRole("button", { name: /Comma$/ })).toBeNull();
  });
});
