import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { fireEvent, screen } from "@comma/test-utils/render";
import { expect, it, vi } from "vitest";
import { BrowserImportDialog } from "../components/chat/BrowserImportDialog";
import { renderWithLocale } from "./renderWithLocale";

it("keeps a manual profile choice without listing profiles again", async () => {
  const listImportProfiles = vi.fn(async () => ({
    profiles: [
      {
        source: "chrome" as const,
        appName: "Chrome",
        profileDirectory: "Default",
        profileName: "Work",
        status: "ready" as const,
      },
    ],
  }));
  installNativeBridgeMock({
    platform: "electron",
    os: "macos",
    browserSidebar: { listImportProfiles },
  });
  const { switchLocale } = renderWithLocale(<BrowserImportDialog onClose={() => {}} />);
  const choice = await screen.findByRole("checkbox");
  expect(choice).toBeChecked();
  fireEvent.click(choice);
  expect(choice).not.toBeChecked();
  switchLocale("zh-CN");
  expect(screen.getByRole("checkbox")).toBe(choice);
  expect(choice).not.toBeChecked();
  expect(listImportProfiles).toHaveBeenCalledOnce();
});
