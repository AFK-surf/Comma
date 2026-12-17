import { render, screen } from "@comma/test-utils/render";
import { expect, it } from "vitest";
import { DriveSyncFoldersDialog } from "../DriveSyncFoldersDialog";
import { formatDriveFileSize, type DriveSpace } from "../driveStore";

// The sync picker's words on free space: the figure the system read on the sync root's disk, or none at all.

const spaces: DriveSpace[] = [{ id: "space-a", name: "Folder A", writable: true }];
const estimate = 2 * 1024 ** 2;

const open = (localFreeBytes?: number) =>
  render(
    <DriveSyncFoldersDialog
      {...(localFreeBytes === undefined ? {} : { localFreeBytes })}
      onClose={() => {}}
      onConfirm={() => {}}
      sizeOf={() => estimate}
      spaces={spaces}
    />
  );

it("says the free space the system read on the sync root's disk", async () => {
  open(5 * 1024 ** 3 + 7);
  expect(
    await screen.findByText(
      `Estimated: ${formatDriveFileSize(estimate)} · Free on this device: ${formatDriveFileSize(5 * 1024 ** 3 + 7)}`
    )
  ).toBeTruthy();
});

it("says a full disk's 0 B as the free space, not as none read", async () => {
  open(0);
  expect(
    await screen.findByText(
      `Estimated: ${formatDriveFileSize(estimate)} · Free on this device: ${formatDriveFileSize(0)}`
    )
  ).toBeTruthy();
});

it("says only the estimate where no free space was read, never a made-up figure", async () => {
  open();
  expect(
    await screen.findByText(`Estimated: ${formatDriveFileSize(estimate)}`)
  ).toBeTruthy();
  expect(screen.queryByText(/Free on this device/)).toBeNull();
});
