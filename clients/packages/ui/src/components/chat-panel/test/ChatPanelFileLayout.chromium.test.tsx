import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { FileTypeIcon } from "../../file-type-icon";
import {
  ChatPanelFile,
  ChatPanelPreviewCard,
  type ChatPanelFileOpenInAction,
} from "../index";

afterEach(cleanup);

const openInAction: ChatPanelFileOpenInAction = {
  listApplications: async () => [{ id: "finder", name: "Finder", isDefault: true }],
  openApplication: async () => {},
};

describe("ChatPanelFile and ChatPanelPreviewCard narrow layout", () => {
  it.each([150, 240])(
    "wraps actions inside the card without clipping or hiding the filename at %ipx width",
    async (width) => {
      await page.viewport(640, 640);
      const onPreview = vi.fn();
      const onOpen = vi.fn();
      render(
        <div
          style={{
            width: `${width}px`,
            display: "flex",
            flexDirection: "column",
            gap: "8px",
          }}
        >
          <ChatPanelFile
            fileName="war-game-artifacts-bundle.zip"
            onPreview={onPreview}
            openIn={openInAction}
            testId="narrow-file-card"
          />
          <ChatPanelPreviewCard
            icon={
              <FileTypeIcon
                className="size-3xl"
                fileName="interactive-strategy-report.html"
              />
            }
            onOpen={onOpen}
            openIn={openInAction}
            subtitle="HTML"
            testId="narrow-preview-card"
            title="interactive-strategy-report.html"
          >
            <div style={{ width: "100%", height: "100%", background: "#f2f4f7" }} />
          </ChatPanelPreviewCard>
        </div>
      );

      const fileCard = page.getByTestId("narrow-file-card").element();
      const fileName = page.getByText("war-game-artifacts-bundle.zip").element();
      const fileOpenIn = page
        .getByRole("button", { name: "Open in" })
        .first()
        .element();

      const fileCardRect = fileCard.getBoundingClientRect();
      const fileNameRect = fileName.getBoundingClientRect();
      const fileOpenInRect = fileOpenIn.getBoundingClientRect();

      expect(fileNameRect.width).toBeGreaterThan(40);
      expect(fileNameRect.height).toBeGreaterThan(0);
      expect(fileNameRect.right).toBeLessThanOrEqual(fileCardRect.right + 0.5);
      expect(fileOpenInRect.width).toBeGreaterThan(40);
      expect(fileOpenInRect.left).toBeGreaterThanOrEqual(fileCardRect.left - 0.5);
      expect(fileOpenInRect.right).toBeLessThanOrEqual(fileCardRect.right + 0.5);
      expect(fileOpenInRect.top).toBeGreaterThanOrEqual(fileNameRect.bottom - 1);

      await userEvent.click(
        page.getByRole("button", { name: "Preview war-game-artifacts-bundle.zip" }),
        { position: { x: 16, y: 16 } }
      );
      expect(onPreview).toHaveBeenCalledTimes(1);

      const previewCard = page.getByTestId("narrow-preview-card").element();
      const previewTitle = page.getByText("interactive-strategy-report.html").element();
      const openButton = page
        .getByRole("button", { name: "Open interactive-strategy-report.html" })
        .element();
      const chevronButton = page
        .getByRole("button", { name: "Open in" })
        .nth(1)
        .element();

      const previewCardRect = previewCard.getBoundingClientRect();
      const previewTitleRect = previewTitle.getBoundingClientRect();
      const openRect = openButton.getBoundingClientRect();
      const chevronRect = chevronButton.getBoundingClientRect();

      expect(previewTitleRect.width).toBeGreaterThan(40);
      expect(previewTitleRect.right).toBeLessThanOrEqual(previewCardRect.right + 0.5);
      expect(openRect.left).toBeGreaterThanOrEqual(previewCardRect.left - 0.5);
      expect(openRect.right).toBeLessThanOrEqual(previewCardRect.right + 0.5);
      expect(chevronRect.width).toBeGreaterThanOrEqual(20);
      expect(chevronRect.right).toBeLessThanOrEqual(previewCardRect.right + 0.5);
      expect(openRect.top).toBeGreaterThanOrEqual(previewTitleRect.bottom - 1);
    }
  );

  it("keeps controls and error feedback inside the card even at extreme 110px width", async () => {
    await page.viewport(640, 640);
    const failingOpenIn: ChatPanelFileOpenInAction = {
      listApplications: async () => [{ id: "finder", name: "Finder", isDefault: true }],
      openApplication: async () => {
        throw new Error("failed");
      },
    };
    render(
      <div
        style={{
          width: "110px",
          display: "flex",
          flexDirection: "column",
          gap: "8px",
        }}
      >
        <ChatPanelFile
          fileName="extremely-narrow-column-file.zip"
          onPreview={() => {}}
          openIn={failingOpenIn}
          testId="tiny-file-card"
        />
        <ChatPanelPreviewCard
          icon={<FileTypeIcon className="size-3xl" fileName="notes.html" />}
          onOpen={() => {}}
          subtitle="HTML"
          testId="tiny-preview-card"
          title="notes.html"
        >
          <div style={{ width: "100%", height: "100%", background: "#f2f4f7" }} />
        </ChatPanelPreviewCard>
        <ChatPanelPreviewCard
          icon={<FileTypeIcon className="size-3xl" fileName="split.html" />}
          onOpen={() => {}}
          openIn={openInAction}
          subtitle="HTML"
          testId="tiny-split-preview-card"
          title="split.html"
        >
          <div style={{ width: "100%", height: "100%", background: "#f2f4f7" }} />
        </ChatPanelPreviewCard>
      </div>
    );

    const fileCard = page.getByTestId("tiny-file-card").element();
    const fileOpenIn = page.getByRole("button", { name: "Open in" }).first().element();
    expect(fileOpenIn.getBoundingClientRect().left).toBeGreaterThanOrEqual(
      fileCard.getBoundingClientRect().left - 0.5
    );
    expect(fileOpenIn.getBoundingClientRect().right).toBeLessThanOrEqual(
      fileCard.getBoundingClientRect().right + 0.5
    );

    await userEvent.click(page.getByRole("button", { name: "Open in" }).first());
    await userEvent.click(page.getByRole("menuitem", { name: /Finder/ }));
    const feedback = page.getByRole("status").first();
    await expect.element(feedback).toBeVisible();
    expect(feedback.element().getBoundingClientRect().left).toBeGreaterThanOrEqual(
      fileCard.getBoundingClientRect().left - 0.5
    );
    expect(feedback.element().getBoundingClientRect().right).toBeLessThanOrEqual(
      fileCard.getBoundingClientRect().right + 0.5
    );

    const previewCard = page.getByTestId("tiny-preview-card").element();
    const openButton = page.getByRole("button", { name: "Open notes.html" }).element();
    expect(openButton.getBoundingClientRect().left).toBeGreaterThanOrEqual(
      previewCard.getBoundingClientRect().left - 0.5
    );
    expect(openButton.getBoundingClientRect().right).toBeLessThanOrEqual(
      previewCard.getBoundingClientRect().right + 0.5
    );

    const splitCard = page.getByTestId("tiny-split-preview-card").element();
    const splitOpen = page.getByRole("button", { name: "Open split.html" }).element();
    const splitChevron = page.getByRole("button", { name: "Open in" }).nth(1).element();
    expect(splitOpen.getBoundingClientRect().left).toBeGreaterThanOrEqual(
      splitCard.getBoundingClientRect().left - 0.5
    );
    expect(splitChevron.getBoundingClientRect().width).toBeGreaterThanOrEqual(20);
    expect(splitChevron.getBoundingClientRect().right).toBeLessThanOrEqual(
      splitCard.getBoundingClientRect().right + 0.5
    );
  });

  it("keeps single-row alignment on wide cards", async () => {
    await page.viewport(640, 640);
    render(
      <div
        style={{
          width: "480px",
          display: "flex",
          flexDirection: "column",
          gap: "8px",
        }}
      >
        <ChatPanelFile
          fileName="war-game-artifacts-bundle.zip"
          onPreview={() => {}}
          openIn={openInAction}
          testId="wide-file-card"
        />
        <ChatPanelPreviewCard
          icon={
            <FileTypeIcon
              className="size-3xl"
              fileName="interactive-strategy-report.html"
            />
          }
          onOpen={() => {}}
          openIn={openInAction}
          subtitle="HTML"
          testId="wide-preview-card"
          title="interactive-strategy-report.html"
        >
          <div style={{ width: "100%", height: "100%", background: "#f2f4f7" }} />
        </ChatPanelPreviewCard>
      </div>
    );

    const fileCard = page.getByTestId("wide-file-card").element();
    const fileName = page.getByText("war-game-artifacts-bundle.zip").element();
    const fileOpenIn = page.getByRole("button", { name: "Open in" }).first().element();
    expect(fileOpenIn.getBoundingClientRect().left).toBeGreaterThanOrEqual(
      fileName.getBoundingClientRect().right - 1
    );
    expect(fileOpenIn.getBoundingClientRect().right).toBeLessThanOrEqual(
      fileCard.getBoundingClientRect().right + 0.5
    );

    const previewCard = page.getByTestId("wide-preview-card").element();
    const previewTitle = page.getByText("interactive-strategy-report.html").element();
    const openButton = page
      .getByRole("button", { name: "Open interactive-strategy-report.html" })
      .element();
    const chevronButton = page
      .getByRole("button", { name: "Open in" })
      .nth(1)
      .element();
    expect(openButton.getBoundingClientRect().left).toBeGreaterThanOrEqual(
      previewTitle.getBoundingClientRect().right - 1
    );
    expect(chevronButton.getBoundingClientRect().right).toBeLessThanOrEqual(
      previewCard.getBoundingClientRect().right + 0.5
    );
  });
});
