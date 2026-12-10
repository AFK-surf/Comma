import { render, screen } from "@comma/test-utils/render";
import { expect, it } from "vitest";
import { DriveFileEditor } from "../DriveFileEditor";

// A file with no text yet (a Router without its own instructions) opens to a field that says so, not a blank panel.
it("says an empty file is empty and can be typed into", () => {
  render(
    <DriveFileEditor
      fileName="Instructions.md"
      initialText=""
      onCancel={() => {}}
      onSave={async () => {}}
      panelId="instructions"
    />
  );
  const text = screen.getByTestId("drive-file-editor-text");
  expect(text).toHaveValue("");
  expect(text).toHaveAttribute(
    "placeholder",
    "This file is empty. Type here to add to it."
  );
});
