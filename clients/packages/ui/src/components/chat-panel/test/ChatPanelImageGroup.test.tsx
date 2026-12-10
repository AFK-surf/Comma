import userEvent from "@testing-library/user-event";
import { fireEvent, render, screen, waitFor, within } from "@comma/test-utils/render";
import { describe, expect, it, vi } from "vitest";
import { ChatPanel } from "../ChatPanel";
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
  it("lays out three or fewer images as a plain row without controls", () => {
    const { container } = render(<ChatPanelImageGroup images={sampleImages(3)} />);

    expect(screen.getAllByRole("img")).toHaveLength(3);
    expect(screen.queryByRole("button", { name: /expand/i })).not.toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: "Show next image" })
    ).not.toBeInTheDocument();
    expect(container.querySelector("[data-stack-pos]")).toBeNull();
    for (const card of stackCards(container)) {
      expect(card).not.toHaveAttribute("inert");
    }
  });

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

  it("renders inside the chat panel via message images, files as pills", () => {
    render(
      <ChatPanel
        messages={[
          {
            attachments: [{ id: "file-1", label: "Openai.pdf" }],
            content: "Mixed message",
            id: "user",
            images: sampleImages(5),
            kind: "user",
          },
        ]}
      />
    );

    expect(screen.getByRole("button", { name: "5 Images" })).toBeInTheDocument();
    expect(screen.getByText("Openai.pdf")).toBeInTheDocument();
    expect(screen.getByText("Mixed message")).toBeInTheDocument();
  });
});
