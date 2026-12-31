import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { fireEvent, screen, waitFor } from "@comma/test-utils/render";
import { toast } from "@comma/ui/components/toast";
import { expect, it, onTestFinished, vi } from "vitest";
import { renderWithLocale } from "../../../test/renderWithLocale";
import { FilePreviewPanel } from "../FilePreviewPanel";

it.each([
  ["note.md", "file-preview-open"],
  ["note.txt", "file-preview-download"],
] as const)(
  "reports one open failure for %s across language changes",
  async (fileName, button) => {
    installNativeBridgeMock({ platform: "electron", os: "macos" });
    const notify = vi.spyOn(toast, "error").mockReturnValue("open-error");
    onTestFinished(() => {
      notify.mockRestore();
    });
    const { switchLocale } = renderWithLocale(
      <FilePreviewPanel
        fileName={fileName}
        panelId="preview"
        testId="preview"
        onOpenBrowser={() => {}}
        download={{
          fileName,
          capability: { execute: async () => ({ status: "success" }) },
        }}
        openIn={{
          listApplications: async () => [{ id: "preview", name: "Preview" }],
          openApplication: async () => {
            throw new Error("Unavailable");
          },
        }}
      />
    );
    fireEvent.click(screen.getByTestId(button));
    fireEvent.click(await screen.findByRole("menuitem", { name: "Preview" }));
    await waitFor(() =>
      expect(notify).toHaveBeenCalledWith("Could not open the file.")
    );
    switchLocale("zh-CN");
    switchLocale("en");
    expect(notify).toHaveBeenCalledOnce();
  }
);
