import { fireEvent, render, screen } from "@comma/test-utils/render";
import { expect, it } from "vitest";
import { FilePreviewContent } from "../FilePreviewContent";

it.each([
  ["audio", "theme.mp3", "audio/mpeg"],
  ["video", "clip.mp4", "video/mp4"],
])("says when a %s cannot be shown, and tries its renewed URL", (kind, name, type) => {
  const preview = (mediaUrl: string) => (
    <FilePreviewContent
      fileName={name}
      mediaKey="file"
      mediaUrl={mediaUrl}
      mimeType={type}
      onOpenBrowser={() => {}}
    />
  );
  const { container, rerender } = render(preview("https://media.example.test/1"));
  fireEvent.error(container.querySelector(kind)!);
  expect(screen.getByRole("alert")).toBeVisible();
  expect(container.querySelector(kind)).toBeNull();

  rerender(preview("https://media.example.test/2"));
  expect(screen.queryByRole("alert")).toBeNull();
  expect(screen.getByRole("button", { name: `Play ${kind}` })).toBeEnabled();
});
