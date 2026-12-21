import userEvent from "@testing-library/user-event";
import { fireEvent, render, screen, within } from "@comma/test-utils/render";
import { stubProperty } from "@comma/test-utils/stub-property";
import { describe, expect, it, vi } from "vitest";
import {
  ChatPanelImageCompare,
  ChatPanelImageComparisons,
} from "../ChatPanelImageCompare";

const svgSource = (fill: string) =>
  `data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='80' height='60'%3E%3Crect width='80' height='60' fill='${fill}'/%3E%3C/svg%3E`;

const pair = {
  after: { alt: "checkout.png", fileSize: 42_900, src: svgSource("blue") },
  before: { alt: "checkout-before.png", fileSize: 40_600, src: svgSource("gray") },
};

/** jsdom decodes no image: the natural size a browser would report on load. */
const loadImage = (image: HTMLElement, width: number, height: number) => {
  stubProperty(image, "naturalWidth", { value: width });
  stubProperty(image, "naturalHeight", { value: height });
  fireEvent.load(image);
};

/** The viewer with the named comparison of two in it, at the given place among them. */
const shown = async (name: string, position: string) => {
  const dialog = await screen.findByRole("dialog", { name: `${name}.png` });
  expect(within(dialog).getByAltText(`${name}-before.png`)).toBeTruthy();
  expect(within(dialog).getByRole("status").textContent).toBe(
    `Comparison ${position} of 2: ${name}.png`
  );
  return within(dialog);
};

describe("ChatPanelImageCompare", () => {
  it("has nothing to move on the card: a press on its picture opens the viewer", async () => {
    const user = userEvent.setup();
    render(<ChatPanelImageCompare {...pair} title="checkout.png" />);
    expect(screen.queryByRole("slider")).toBeNull();

    await user.click(screen.getByAltText("checkout.png"));
    expect(await screen.findByRole("dialog", { name: "checkout.png" })).toBeTruthy();
  });

  it("opens the pair in a viewer where the reader picks how to compare and at what zoom", async () => {
    const user = userEvent.setup();
    render(<ChatPanelImageCompare {...pair} title="checkout.png" />);
    const trigger = screen.getByRole("button", {
      name: "Compare before and after: checkout.png",
    });

    await user.click(trigger);
    const viewer = within(await screen.findByRole("dialog", { name: "checkout.png" }));
    const pressed = (label: string) =>
      [
        ...within(viewer.getByRole("group", { name: label })).getAllByRole("button"),
      ].flatMap((button) =>
        button.getAttribute("aria-pressed") === "true" ? [button.textContent] : []
      );
    expect(pressed("Comparison mode")).toEqual(["Side by side"]);
    expect(pressed("Zoom")).toEqual(["Fit"]);
    expect(viewer.queryByRole("slider")).toBeNull();
    // One comparison has no other to go to.
    expect(viewer.queryByRole("button", { name: "Show next comparison" })).toBeNull();

    await user.click(viewer.getByRole("button", { name: "Swipe" }));
    const handle = viewer.getByRole("slider", {
      name: "Divider between before and after",
    });
    expect(handle.getAttribute("aria-valuenow")).toBe("50");
    handle.focus();
    await user.keyboard("{ArrowRight}{Shift>}{ArrowRight}{/Shift}");
    expect(handle.getAttribute("aria-valuenow")).toBe("62");
    await user.keyboard("{Home}");
    expect(handle.getAttribute("aria-valuenow")).toBe("0");

    await user.click(viewer.getByRole("button", { name: "Onion skin" }));
    expect(
      viewer.getByRole("slider", { name: "Opacity of the after image" })
    ).toBeTruthy();

    await user.click(viewer.getByRole("button", { name: "200%" }));
    expect(pressed("Zoom")).toEqual(["200%"]);

    // The viewer keeps the reader's choices while the message stays.
    await user.keyboard("{Escape}");
    await user.click(trigger);
    const reopened = within(
      await screen.findByRole("dialog", { name: "checkout.png" })
    );
    expect(
      reopened.getByRole("button", { name: "Onion skin" }).getAttribute("aria-pressed")
    ).toBe("true");
  });

  it("draws the images at the chosen zoom of their natural size", async () => {
    const user = userEvent.setup();
    render(<ChatPanelImageCompare {...pair} />);
    loadImage(screen.getByAltText("checkout-before.png"), 80, 60);
    loadImage(screen.getByAltText("checkout.png"), 80, 60);
    await user.click(
      screen.getByRole("button", {
        name: "Compare before and after: checkout-before.png, checkout.png",
      })
    );
    const viewer = within(await screen.findByRole("dialog"));

    // The frame holds the pictures; they fill their share of it.
    const frame = viewer.getByAltText("checkout.png").parentElement!.parentElement!;
    await user.click(viewer.getByRole("button", { name: "200%" }));
    expect([frame.style.width, frame.style.height]).toEqual(["160px", "120px"]);
    await user.click(viewer.getByRole("button", { name: "100%" }));
    expect([frame.style.width, frame.style.height]).toEqual(["80px", "60px"]);
  });

  it("scrolls the two side by side pictures together", async () => {
    const user = userEvent.setup();
    render(<ChatPanelImageCompare {...pair} />);
    await user.click(
      screen.getByRole("button", {
        name: "Compare before and after: checkout-before.png, checkout.png",
      })
    );
    const viewer = within(await screen.findByRole("dialog"));
    const [before, after] = (["checkout-before.png", "checkout.png"] as const).map(
      (alt) =>
        viewer
          .getByAltText(alt)
          .closest<HTMLElement>('[data-slot="scroll-area-viewport"]')!
    ) as [HTMLElement, HTMLElement];

    after.scrollLeft = 120;
    after.scrollTop = 80;
    fireEvent.scroll(after);
    expect([before.scrollLeft, before.scrollTop]).toEqual([120, 80]);

    before.scrollTop = 20;
    fireEvent.scroll(before);
    expect([after.scrollLeft, after.scrollTop]).toEqual([120, 20]);
  });

  it("goes from one comparison of the message to the next in the viewer, with the reader's choices kept", async () => {
    const user = userEvent.setup();
    const comparison = (name: string) => ({
      after: { alt: `${name}.png`, src: svgSource("blue") },
      before: { alt: `${name}-before.png`, src: svgSource("gray") },
      id: name,
      title: `${name}.png`,
    });
    render(
      <ChatPanelImageComparisons
        comparisons={[comparison("login"), comparison("settings")]}
      />
    );
    await user.click(
      screen.getByRole("button", { name: "Compare before and after: settings.png" })
    );
    const viewer = await shown("settings", "2");
    await user.click(viewer.getByRole("button", { name: "Swipe" }));

    // After the last comes the first.
    await user.click(viewer.getByRole("button", { name: "Show next comparison" }));
    const first = await shown("login", "1");
    expect(first.queryByAltText("settings-before.png")).toBeNull();
    expect(
      first.getByRole("button", { name: "Swipe" }).getAttribute("aria-pressed")
    ).toBe("true");

    // The arrow keys go between the comparisons, and on the divider they move the divider.
    await user.keyboard("{ArrowRight}");
    const second = await shown("settings", "2");
    const handle = second.getByRole("slider");
    handle.focus();
    await user.keyboard("{ArrowLeft}");
    expect(handle.getAttribute("aria-valuenow")).toBe("48");
    await shown("settings", "2");

    second.getByRole("button", { name: "Show previous comparison" }).focus();
    await user.keyboard("{ArrowLeft}");
    await shown("login", "1");
  });

  it("upgrades before and after images via read when the compare modal opens and revokes on close", async () => {
    const user = userEvent.setup();
    let seq = 0;
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockImplementation(() => `blob:compare-full-${++seq}`);
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const readBefore = vi.fn(
      async () => new Blob([new Uint8Array([1, 2])], { type: "image/png" })
    );
    const readAfter = vi.fn(
      async () => new Blob([new Uint8Array([3, 4])], { type: "image/png" })
    );
    try {
      render(
        <ChatPanelImageCompare
          after={{ ...pair.after, read: readAfter }}
          before={{ ...pair.before, read: readBefore }}
          title="checkout.png"
        />
      );
      expect(readBefore).not.toHaveBeenCalled();
      expect(readAfter).not.toHaveBeenCalled();

      await user.click(
        screen.getByRole("button", {
          name: "Compare before and after: checkout.png",
        })
      );
      const viewer = within(
        await screen.findByRole("dialog", { name: "checkout.png" })
      );
      await vi.waitFor(() => {
        expect(viewer.getByAltText("checkout-before.png")).toHaveAttribute(
          "src",
          "blob:compare-full-1"
        );
        expect(viewer.getByAltText("checkout.png")).toHaveAttribute(
          "src",
          "blob:compare-full-2"
        );
      });

      await user.keyboard("{Escape}");
      await vi.waitFor(() => {
        expect(revokeObjectURL).toHaveBeenCalledWith("blob:compare-full-1");
        expect(revokeObjectURL).toHaveBeenCalledWith("blob:compare-full-2");
      });
    } finally {
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
    }
  });

  it("shares the full-image read between compare modal display and Difference mode", async () => {
    const user = userEvent.setup();
    let seq = 0;
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockImplementation(() => `blob:shared-compare-${++seq}`);
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const readBefore = vi.fn(
      async () => new Blob([new Uint8Array([1, 2])], { type: "image/png" })
    );
    const readAfter = vi.fn(
      async () => new Blob([new Uint8Array([3, 4])], { type: "image/png" })
    );
    try {
      render(
        <ChatPanelImageCompare
          after={{ ...pair.after, read: readAfter }}
          before={{ ...pair.before, read: readBefore }}
          title="checkout.png"
        />
      );
      await user.click(
        screen.getByRole("button", {
          name: "Compare before and after: checkout.png",
        })
      );
      const viewer = within(
        await screen.findByRole("dialog", { name: "checkout.png" })
      );
      await vi.waitFor(() => {
        expect(readBefore).toHaveBeenCalledTimes(1);
        expect(readAfter).toHaveBeenCalledTimes(1);
      });

      await user.click(viewer.getByRole("button", { name: "Difference" }));
      await vi.waitFor(() =>
        expect(viewer.getByRole("button", { name: "Difference" })).toHaveAttribute(
          "aria-pressed",
          "true"
        )
      );
      await Promise.resolve();
      await Promise.resolve();
      expect(readBefore).toHaveBeenCalledTimes(1);
      expect(readAfter).toHaveBeenCalledTimes(1);
    } finally {
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
    }
  });
});
