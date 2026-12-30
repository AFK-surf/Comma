import { initializeCommaI18n } from "@comma/i18n";
import userEvent from "@testing-library/user-event";
import { fireEvent, render, screen, waitFor, within } from "@comma/test-utils/render";
import { stubProperty } from "@comma/test-utils/stub-property";
import { describe, expect, it, onTestFinished, vi } from "vitest";
import { ChatPanelImageGroup, stackSlotForDistance } from "../ChatPanelImageGroup";
import type { ChatPanelMediaDownloadCapability } from "../ChatPanelMediaDownload";

const svgSource = (hue: number) =>
  `data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='30' height='40'%3E%3Crect width='30' height='40' fill='hsl(${hue} 60%25 60%25)'/%3E%3C/svg%3E`;

const sampleImages = (count: number) =>
  Array.from({ length: count }, (_, index) => ({
    alt: `Photo ${index + 1}`,
    src: svgSource(index * 40),
  }));

const downloadableSampleImages = (
  count: number,
  execute: ChatPanelMediaDownloadCapability["execute"]
) =>
  sampleImages(count).map((image, index) => ({
    ...image,
    download: {
      capability: { execute },
      fileName: `photo-${index + 1}.svg`,
    },
  }));

const stackCards = (container: HTMLElement) => [
  ...container.querySelectorAll<HTMLButtonElement>(".chat-panel-image-group-card"),
];

describe("stackSlotForDistance", () => {
  it("wraps cyclically past the last image in both directions", () => {
    expect([0, 1, 2, 3, 4].map((index) => stackSlotForDistance(index, 3, 5))).toEqual([
      "r2",
      "hidden-right",
      "hidden-right",
      "0",
      "r1",
    ]);
    expect(stackSlotForDistance(0, 4, 5)).toBe("r1");
    expect(stackSlotForDistance(2, 6, 8)).toBe("hidden-right");
    expect(stackSlotForDistance(5, 6, 8, 7)).toBe("l1");
  });
});

describe("ChatPanelImageGroup", () => {
  it("stacks more than three images behind an expand pill", () => {
    const { container } = render(<ChatPanelImageGroup images={sampleImages(5)} />);

    const toggle = screen.getByRole("button", { name: "5 Images" });
    expect(toggle).toHaveAttribute("aria-expanded", "false");

    const cards = stackCards(container);
    expect(cards).toHaveLength(5);
    const frontCards = cards.filter((card) => card.dataset.stackPos === "0");
    expect(frontCards).toHaveLength(1);
    expect(frontCards[0]?.querySelector("img")).toHaveAttribute("alt", "Photo 1");
    const interactiveCards = cards.filter((card) => !card.hasAttribute("inert"));
    expect(interactiveCards).toEqual(frontCards);
    expect(
      cards.filter((card) => card.dataset.stackPos === "hidden-right")
    ).toHaveLength(2);
    for (const card of cards) {
      if (card.dataset.stackPos === "hidden-right") {
        expect(card.querySelector("img")).toBeNull();
      }
    }
  });

  it("expands into a row and collapses back into the stack", async () => {
    const user = userEvent.setup();
    const onExpandedChange = vi.fn();
    const { container } = render(
      <ChatPanelImageGroup
        images={sampleImages(4)}
        onExpandedChange={onExpandedChange}
      />
    );

    await user.click(screen.getByRole("button", { name: "4 Images" }));
    const hideToggle = screen.getByRole("button", { name: "Hide" });
    expect(hideToggle).toHaveAttribute("aria-expanded", "true");
    expect(onExpandedChange).toHaveBeenLastCalledWith(true);
    expect(container.querySelector("[data-stack-pos]")).toBeNull();
    for (const card of stackCards(container)) {
      expect(card).not.toHaveAttribute("inert");
      expect(card.querySelector("img")).not.toBeNull();
    }

    await user.click(hideToggle);
    expect(screen.getByRole("button", { name: "4 Images" })).toHaveAttribute(
      "aria-expanded",
      "false"
    );
    expect(onExpandedChange).toHaveBeenLastCalledWith(false);
    expect(container.querySelectorAll('[data-stack-pos="0"]')).toHaveLength(1);
  });

  it("rotates infinitely and wraps back to the first image", async () => {
    const user = userEvent.setup();
    const { container } = render(<ChatPanelImageGroup images={sampleImages(5)} />);

    const nextButton = screen.getByRole("button", { name: "Show next image" });
    const frontAlt = () =>
      container
        .querySelector('[data-stack-pos="0"]')
        ?.querySelector("img")
        ?.getAttribute("alt");

    await user.click(nextButton);
    expect(frontAlt()).toBe("Photo 2");
    expect(screen.getByText("Image 2 of 5: Photo 2")).toBeInTheDocument();

    for (let step = 0; step < 4; step += 1) {
      await user.click(nextButton);
    }
    expect(frontAlt()).toBe("Photo 1");
    expect(screen.getByText("Image 1 of 5: Photo 1")).toBeInTheDocument();
  });

  it("removes the visible indicator and dismisses from preview whitespace", async () => {
    const user = userEvent.setup();
    const { container } = render(<ChatPanelImageGroup images={sampleImages(5)} />);
    const frontCard =
      container.querySelector<HTMLButtonElement>('[data-stack-pos="0"]');
    await user.click(frontCard!);

    const dialog = await screen.findByRole("dialog", { name: "Preview image" });
    expect(dialog.querySelector(".chat-panel-image-filmstrip-counter")).toBeNull();

    fireEvent.click(within(dialog).getByRole("img", { name: "Photo 1" }));
    expect(dialog).toBeInTheDocument();

    const previewBackdrop = document.querySelector(".chat-panel-media-preview-modal");
    expect(previewBackdrop).not.toBeNull();
    fireEvent.click(previewBackdrop!);
    await waitFor(() => expect(dialog).not.toBeInTheDocument());
    expect(frontCard).toHaveFocus();
  });

  it("downloads whichever preview image is currently active", async () => {
    const user = userEvent.setup();
    const execute = vi.fn().mockResolvedValue({ status: "success" });
    const images = downloadableSampleImages(3, execute);
    const { container } = render(<ChatPanelImageGroup images={images} />);
    await user.click(stackCards(container)[0]!);

    const dialog = await screen.findByRole("dialog", { name: "Preview image" });
    const preview = within(dialog);
    await user.click(preview.getByRole("button", { name: "Download image" }));
    await waitFor(() =>
      expect(execute).toHaveBeenNthCalledWith(1, {
        fileName: "photo-1.svg",
        kind: "image",
        source: images[0]!.src,
      })
    );

    await user.click(preview.getByRole("button", { name: "Show next image" }));
    await waitFor(() =>
      expect(preview.getByRole("button", { name: "Download image" })).toBeEnabled()
    );
    await user.click(preview.getByRole("button", { name: "Download image" }));
    await waitFor(() =>
      expect(execute).toHaveBeenNthCalledWith(2, {
        fileName: "photo-2.svg",
        kind: "image",
        source: images[1]!.src,
      })
    );
  });

  it("navigates the preview in both directions and keeps the stack front aligned", async () => {
    const user = userEvent.setup();
    const { container } = render(<ChatPanelImageGroup images={sampleImages(5)} />);

    const frontCard =
      container.querySelector<HTMLButtonElement>('[data-stack-pos="0"]');
    expect(frontCard).not.toBeNull();
    await user.click(frontCard!);

    const dialog = await screen.findByRole("dialog", { name: "Preview image" });
    const preview = within(dialog);
    // aria-disabled, not the native attribute: the control has to stay
    // focusable so reaching an end never drops focus out of the dialog.
    expect(
      preview.getByRole("button", { name: "Show previous image" })
    ).toHaveAttribute("aria-disabled", "true");

    await user.click(preview.getByRole("button", { name: "Show next image" }));
    await user.click(preview.getByRole("button", { name: "Show next image" }));

    expect(preview.getByRole("img", { name: "Photo 3" })).toBeInTheDocument();
    expect(preview.getByRole("status")).toHaveTextContent("Image 3 of 5: Photo 3");
    expect(
      container.querySelector('[data-stack-pos="0"]')?.querySelector("img")
    ).toHaveAttribute("alt", "Photo 3");
    expect(container.querySelectorAll('[data-flying="true"]')).toHaveLength(0);

    await user.click(preview.getByRole("button", { name: "Show previous image" }));
    expect(preview.getByRole("img", { name: "Photo 2" })).toBeInTheDocument();
    expect(
      container.querySelector('[data-stack-pos="0"]')?.querySelector("img")
    ).toHaveAttribute("alt", "Photo 2");
  });

  it("exposes single-image hover copy toolbar and preview copy action when onCopy is provided", async () => {
    const user = userEvent.setup();
    const onCopy = vi.fn().mockResolvedValue(undefined);
    const images = sampleImages(1).map((image) => ({ ...image, onCopy }));
    const { container } = render(<ChatPanelImageGroup align="start" images={images} />);

    const figure = container.querySelector(".chat-panel-image-group");
    expect(figure).toHaveAttribute("data-single", "true");
    await user.click(screen.getByRole("button", { name: "Copy image" }));
    await waitFor(() => expect(onCopy).toHaveBeenCalledTimes(1));
    await waitFor(() =>
      expect(screen.getByRole("button", { name: "Image copied" })).toBeInTheDocument()
    );

    await user.click(stackCards(container)[0]!);
    const dialog = await screen.findByRole("dialog", { name: "Preview image" });
    await user.click(
      within(dialog).getByRole("button", { name: /copy image|image copied/i })
    );
    await waitFor(() => expect(onCopy).toHaveBeenCalledTimes(2));
  });

  it("keeps thumbnail src on cards, upgrades filmstrip img via loadFullImage, and revokes on close", async () => {
    const user = userEvent.setup();
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:full-resolution-photo-1");
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const fullBlob = new Blob([new Uint8Array([1, 2, 3, 4])], { type: "image/png" });
    const loadFullImage = vi.fn(async () => fullBlob);
    const thumbSrc = svgSource(0);
    try {
      const { container } = render(
        <ChatPanelImageGroup
          images={[{ alt: "Photo 1", loadFullImage, src: thumbSrc }]}
        />
      );

      const cardImg = container.querySelector("img");
      expect(cardImg).toHaveAttribute("src", thumbSrc);
      expect(loadFullImage).not.toHaveBeenCalled();

      await user.click(stackCards(container)[0]!);
      const dialog = await screen.findByRole("dialog", { name: "Preview image" });
      await waitFor(() => expect(loadFullImage).toHaveBeenCalledTimes(1));
      await waitFor(() =>
        expect(within(dialog).getByRole("img", { name: "Photo 1" })).toHaveAttribute(
          "src",
          "blob:full-resolution-photo-1"
        )
      );
      expect(cardImg).toHaveAttribute("src", thumbSrc);

      const previewBackdrop = document.querySelector(".chat-panel-media-preview-modal");
      fireEvent.click(previewBackdrop!);
      await waitFor(() => expect(dialog).not.toBeInTheDocument());
      expect(revokeObjectURL).toHaveBeenCalledWith("blob:full-resolution-photo-1");
    } finally {
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
    }
  });

  it("renders loading slots as non-interactive placeholders and skips them in preview navigation", async () => {
    const user = userEvent.setup();
    const { container } = render(
      <ChatPanelImageGroup
        images={[
          { alt: "Photo 1", src: svgSource(0) },
          { alt: "Photo 2", loading: true, src: "" },
          { alt: "Photo 3", src: svgSource(80) },
        ]}
      />
    );

    const allSlots = container.querySelectorAll(".chat-panel-image-group-card");
    expect(allSlots).toHaveLength(3);
    expect(allSlots[1]?.tagName).toBe("DIV");
    expect(allSlots[1]?.querySelector("img")).toBeNull();
    expect(allSlots[0]?.tagName).toBe("BUTTON");
    expect(allSlots[2]?.tagName).toBe("BUTTON");

    await user.click(allSlots[0]!);
    const dialog = await screen.findByRole("dialog", { name: "Preview image" });
    const preview = within(dialog);
    expect(preview.getByRole("img", { name: "Photo 1" })).toBeInTheDocument();
    expect(preview.getByRole("status")).toHaveTextContent("Image 1 of 2: Photo 1");

    await user.click(preview.getByRole("button", { name: "Show next image" }));
    expect(preview.getByRole("img", { name: "Photo 3" })).toBeInTheDocument();
    expect(preview.getByRole("status")).toHaveTextContent("Image 2 of 2: Photo 3");
  });

  it("brings the first ready image to the front in a collapsed 5-image stack and skips loading slots on deck rotation", async () => {
    const user = userEvent.setup();
    const { container, rerender } = render(
      <ChatPanelImageGroup
        images={[
          { alt: "Photo 1", id: "m:0", loading: true, src: "" },
          { alt: "Photo 2", id: "m:1", loading: true, src: "" },
          { alt: "Photo 3", id: "m:2", loading: true, src: "" },
          { alt: "Photo 4", id: "m:3", loading: true, src: "" },
          { alt: "Photo 5", id: "m:4", src: svgSource(160) },
        ]}
      />
    );

    const frontCard =
      container.querySelector<HTMLButtonElement>('[data-stack-pos="0"]');
    expect(frontCard?.tagName).toBe("BUTTON");
    expect(frontCard?.querySelector("img")).toHaveAttribute("alt", "Photo 5");

    // Once Photo 2 also becomes ready, rotating the deck moves between Photo 5 and Photo 2, skipping loading slots.
    rerender(
      <ChatPanelImageGroup
        images={[
          { alt: "Photo 1", id: "m:0", loading: true, src: "" },
          { alt: "Photo 2", id: "m:1", src: svgSource(40) },
          { alt: "Photo 3", id: "m:2", loading: true, src: "" },
          { alt: "Photo 4", id: "m:3", loading: true, src: "" },
          { alt: "Photo 5", id: "m:4", src: svgSource(160) },
        ]}
      />
    );
    await user.click(screen.getByRole("button", { name: "Show next image" }));
    expect(
      container.querySelector('[data-stack-pos="0"]')?.querySelector("img")
    ).toHaveAttribute("alt", "Photo 5");

    await user.click(screen.getByRole("button", { name: "Show previous image" }));
    expect(
      container.querySelector('[data-stack-pos="0"]')?.querySelector("img")
    ).toHaveAttribute("alt", "Photo 2");
  });

  it("anchors the open viewer and copy target by stable id when an earlier loading slot is removed", async () => {
    const user = userEvent.setup();
    const copyB = vi.fn().mockResolvedValue(undefined);
    const copyC = vi.fn().mockResolvedValue(undefined);
    const imageB = { alt: "Photo B", id: "m:1", onCopy: copyB, src: svgSource(40) };
    const imageC = { alt: "Photo C", id: "m:2", onCopy: copyC, src: svgSource(80) };

    const { container, rerender } = render(
      <ChatPanelImageGroup
        images={[{ alt: "Photo A", id: "m:0", loading: true, src: "" }, imageB, imageC]}
      />
    );

    const buttons = container.querySelectorAll<HTMLButtonElement>(
      "button.chat-panel-image-group-card"
    );
    await user.click(buttons[0]!);
    const dialog = await screen.findByRole("dialog", { name: "Preview image" });
    expect(within(dialog).getByRole("img", { name: "Photo B" })).toBeInTheDocument();

    // Earlier loading slot A times out and is removed.
    rerender(<ChatPanelImageGroup images={[imageB, imageC]} />);

    expect(within(dialog).getByRole("img", { name: "Photo B" })).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Copy image" }));
    await waitFor(() => expect(copyB).toHaveBeenCalledTimes(1));
    expect(copyC).not.toHaveBeenCalled();
  });

  it("does not restart loadFullImage on callback identity change and falls back to thumbnail on decode error", async () => {
    const user = userEvent.setup();
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:corrupt-full-image");
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const thumbSrc = svgSource(0);
    let resolveFull!: (blob: Blob) => void;
    const fullPromise = new Promise<Blob>((resolve) => {
      resolveFull = resolve;
    });
    const load1 = vi.fn(() => fullPromise);
    const load2 = vi.fn(() => fullPromise);

    try {
      const { container, rerender } = render(
        <ChatPanelImageGroup
          images={[{ alt: "Photo 1", id: "m:0", loadFullImage: load1, src: thumbSrc }]}
        />
      );

      await user.click(stackCards(container)[0]!);
      const dialog = await screen.findByRole("dialog", { name: "Preview image" });
      await waitFor(() => expect(load1).toHaveBeenCalledTimes(1));

      // Parent rerenders with a new callback reference for the same image src.
      rerender(
        <ChatPanelImageGroup
          images={[{ alt: "Photo 1", id: "m:0", loadFullImage: load2, src: thumbSrc }]}
        />
      );
      expect(load2).not.toHaveBeenCalled();

      resolveFull(new Blob([new Uint8Array([0, 1, 2])], { type: "image/png" }));
      const viewerImg = within(dialog).getByRole("img", { name: "Photo 1" });
      await waitFor(() =>
        expect(viewerImg).toHaveAttribute("src", "blob:corrupt-full-image")
      );

      // Simulate decode failure of the full image -> revokes object URL and falls back to thumbnail.
      fireEvent.error(viewerImg);
      await waitFor(() => expect(viewerImg).toHaveAttribute("src", thumbSrc));
      expect(revokeObjectURL).toHaveBeenCalledWith("blob:corrupt-full-image");
    } finally {
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
    }
  });

  it("restores filmstrip data-ready after resize during full-image upgrade on both load and error fallback", async () => {
    const user = userEvent.setup();
    let seq = 0;
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockImplementation(() => `blob:resize-upgrade-${++seq}`);
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const thumbSrc = svgSource(0);
    let resolveLoad!: (blob: Blob) => void;
    const loadFull1 = vi.fn(
      () =>
        new Promise<Blob>((resolve) => {
          resolveLoad = resolve;
        })
    );

    try {
      // Case 1: resize during full-image load -> load event restores data-ready="true" without another resize.
      const first = render(
        <ChatPanelImageGroup
          images={[
            { alt: "Photo 1", id: "m:0", loadFullImage: loadFull1, src: thumbSrc },
          ]}
        />
      );
      await user.click(stackCards(first.container)[0]!);
      const dialog = await screen.findByRole("dialog", { name: "Preview image" });
      const stage = dialog.querySelector<HTMLElement>(".chat-panel-image-filmstrip")!;
      const bounds = dialog.querySelector<HTMLElement>(
        ".chat-panel-image-filmstrip-bounds"
      )!;
      const viewerImg = within(dialog).getByRole("img", { name: "Photo 1" });

      stubProperty(stage, "clientWidth", { value: 800 });
      stubProperty(stage, "clientHeight", { value: 600 });
      stubProperty(bounds, "clientWidth", { value: 720 });
      stubProperty(viewerImg, "naturalWidth", { value: 800 });
      stubProperty(viewerImg, "naturalHeight", { value: 600 });
      stubProperty(viewerImg, "complete", { value: true });

      fireEvent(window, new Event("resize"));
      expect(stage).toHaveAttribute("data-ready", "true");

      resolveLoad(new Blob([new Uint8Array([1, 2, 3])], { type: "image/png" }));
      await waitFor(() =>
        expect(viewerImg).toHaveAttribute("src", "blob:resize-upgrade-1")
      );

      // Resize fires while upgraded src is still loading (complete=false).
      stubProperty(viewerImg, "complete", { value: false });
      fireEvent(window, new Event("resize"));
      expect(stage).toHaveAttribute("data-ready", "false");

      // Full image finishes loading -> data-ready recovers to "true" without another resize.
      stubProperty(viewerImg, "complete", { value: true });
      fireEvent.load(viewerImg);
      expect(stage).toHaveAttribute("data-ready", "true");
      first.unmount();

      // Case 2: resize during full-image load -> error fallback to thumbnail also restores data-ready="true".
      let resolveFail!: (blob: Blob) => void;
      const loadFull2 = vi.fn(
        () =>
          new Promise<Blob>((resolve) => {
            resolveFail = resolve;
          })
      );
      const second = render(
        <ChatPanelImageGroup
          images={[
            { alt: "Photo 2", id: "m:1", loadFullImage: loadFull2, src: thumbSrc },
          ]}
        />
      );
      await user.click(stackCards(second.container)[0]!);
      const dialog2 = await screen.findByRole("dialog", { name: "Preview image" });
      const stage2 = dialog2.querySelector<HTMLElement>(".chat-panel-image-filmstrip")!;
      const bounds2 = dialog2.querySelector<HTMLElement>(
        ".chat-panel-image-filmstrip-bounds"
      )!;
      const viewerImg2 = within(dialog2).getByRole("img", { name: "Photo 2" });

      stubProperty(stage2, "clientWidth", { value: 800 });
      stubProperty(stage2, "clientHeight", { value: 600 });
      stubProperty(bounds2, "clientWidth", { value: 720 });
      stubProperty(viewerImg2, "naturalWidth", { value: 800 });
      stubProperty(viewerImg2, "naturalHeight", { value: 600 });
      stubProperty(viewerImg2, "complete", { value: true });

      fireEvent(window, new Event("resize"));
      expect(stage2).toHaveAttribute("data-ready", "true");

      resolveFail(new Blob([new Uint8Array([0, 0, 0])], { type: "image/png" }));
      await waitFor(() =>
        expect(viewerImg2).toHaveAttribute("src", "blob:resize-upgrade-2")
      );

      stubProperty(viewerImg2, "complete", { value: false });
      fireEvent(window, new Event("resize"));
      expect(stage2).toHaveAttribute("data-ready", "false");

      // Full image fails to decode and reverts to already-loaded thumbnail.
      stubProperty(viewerImg2, "complete", { value: true });
      fireEvent.error(viewerImg2);
      await waitFor(() => expect(viewerImg2).toHaveAttribute("src", thumbSrc));
      expect(stage2).toHaveAttribute("data-ready", "true");
    } finally {
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
    }
  });

  it("renders unified copy + whiteboard entry cluster on single image with label", () => {
    const onCopy = vi.fn().mockResolvedValue(undefined);
    const onOpenWhiteboard = vi.fn();
    const { container } = render(
      <ChatPanelImageGroup
        align="start"
        images={[{ alt: "Generated 1", src: svgSource(10), onCopy, onOpenWhiteboard }]}
      />
    );

    const cluster = container.querySelector(".chat-panel-image-toolbar-cluster");
    expect(cluster).toHaveClass("has-whiteboard-entry");
    expect(cluster?.querySelector(".chat-panel-image-toolbar")).not.toBeNull();
    const wbEntry = screen.getByTestId("chat-media-whiteboard-entry");
    expect(wbEntry).toHaveAttribute("data-surface", "image");
    expect(wbEntry.querySelector(".chat-panel-whiteboard-entry-label")).toBeTruthy();
  });

  it("marks multi-image grid and stacked whiteboard entries data-shared-hidden during shared-element flight", async () => {
    const onOpenWhiteboard = vi.fn();
    const rectSpy = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockReturnValue({
        bottom: 220,
        height: 160,
        left: 40,
        right: 200,
        top: 60,
        width: 160,
        x: 40,
        y: 60,
        toJSON: () => ({}),
      } as DOMRect);
    stubProperty(HTMLElement.prototype, "animate", {
      value: vi.fn(
        () =>
          ({
            addEventListener: vi.fn(),
            cancel: vi.fn(),
            finished: new Promise(() => {}),
          }) as unknown as Animation
      ),
    });

    try {
      // 1. Multi-image expanded grid (2 images)
      const grid = render(
        <ChatPanelImageGroup
          align="start"
          images={[
            { alt: "Grid 1", src: svgSource(10), onOpenWhiteboard },
            { alt: "Grid 2", src: svgSource(50), onOpenWhiteboard },
          ]}
        />
      );
      const gridCards = stackCards(grid.container);

      fireEvent.click(gridCards[1]!, { detail: 1 });
      await waitFor(() => {
        const entries = within(grid.container).getAllByTestId(
          "chat-media-whiteboard-entry"
        );
        expect(entries[0]).not.toHaveAttribute("data-shared-hidden", "true");
        expect(entries[1]).toHaveAttribute("data-shared-hidden", "true");
      });
      grid.unmount();

      // 2. Collapsed 4-image stack front card
      const stacked = render(
        <ChatPanelImageGroup
          align="start"
          images={sampleImages(4).map((image) => ({ ...image, onOpenWhiteboard }))}
        />
      );
      const frontCard =
        stacked.container.querySelector<HTMLButtonElement>('[data-stack-pos="0"]')!;

      fireEvent.click(frontCard, { detail: 1 });
      await waitFor(() => {
        const stackedEntry = within(stacked.container).getByTestId(
          "chat-media-whiteboard-entry"
        );
        expect(stackedEntry).toHaveAttribute("data-shared-hidden", "true");
      });
    } finally {
      rectSpy.mockRestore();
    }
  });
});

it.each(["en", "zh-CN"] as const)(
  "announces copy success and failure in %s",
  async (locale) => {
    initializeCommaI18n([locale]);
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    const zh = locale === "zh-CN";
    const user = userEvent.setup();
    const onCopy = vi.fn().mockResolvedValueOnce(true).mockResolvedValueOnce(false);
    render(
      <ChatPanelImageGroup
        align="start"
        images={sampleImages(1).map((image) => ({ ...image, onCopy }))}
      />
    );
    const button = screen.getByRole("button", { name: zh ? "复制图片" : "Copy image" });
    await user.click(button);
    expect(
      await screen.findByText(zh ? "图片已复制。" : "Image copied.")
    ).toBeInTheDocument();
    expect(button).toHaveAttribute("title", zh ? "已复制" : "Copied");
    await user.click(button);
    expect(
      await screen.findByText(zh ? "无法复制图片。" : "Could not copy the image.")
    ).toBeInTheDocument();
    expect(button).toHaveAccessibleName(
      zh ? "复制图片失败，请重试" : "Copy image failed. Try again"
    );
  }
);
