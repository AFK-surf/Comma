import { constants } from "node:fs";
import { describe, expect, it, vi } from "vitest";
import { syncDirectory } from "../sync-directory";

describe("syncDirectory", () => {
  it("skips directory fsync on Windows", async () => {
    const openDirectory = vi.fn();

    await expect(
      syncDirectory("C:\\Users\\test\\objects", {
        openDirectory,
        platform: "win32",
      })
    ).resolves.toBeUndefined();
    expect(openDirectory).not.toHaveBeenCalled();
  });

  it("opens read-only, flushes, and closes on POSIX", async () => {
    const close = vi.fn(async () => undefined);
    const sync = vi.fn(async () => undefined);
    const openDirectory = vi.fn(async () => ({ close, sync }));

    await syncDirectory("/tmp/objects", { openDirectory, platform: "darwin" });

    expect(openDirectory).toHaveBeenCalledWith("/tmp/objects", constants.O_RDONLY);
    expect(sync).toHaveBeenCalledTimes(1);
    expect(close).toHaveBeenCalledTimes(1);
  });

  it.each(["EBADF", "EINVAL", "EISDIR", "ENOTSUP", "EPERM"])(
    "ignores unsupported directory sync error %s and still closes handle",
    async (code) => {
      const close = vi.fn(async () => undefined);
      const sync = vi.fn(async () => {
        throw Object.assign(new Error(`${code}: unsupported`), { code });
      });
      const openDirectory = vi.fn(async () => ({ close, sync }));

      await expect(
        syncDirectory("/tmp/objects", { openDirectory, platform: "linux" })
      ).resolves.toBeUndefined();
      expect(close).toHaveBeenCalledTimes(1);
    }
  );

  it("ignores EISDIR when opening a directory for sync", async () => {
    const openDirectory = vi.fn(async () => {
      throw Object.assign(new Error("EISDIR: illegal operation on a directory"), {
        code: "EISDIR",
      });
    });

    await expect(
      syncDirectory("/tmp/objects", { openDirectory, platform: "linux" })
    ).resolves.toBeUndefined();
  });

  it("propagates real I/O errors while closing the handle", async () => {
    const close = vi.fn(async () => undefined);
    const ioError = Object.assign(new Error("EIO: i/o error"), { code: "EIO" });
    const sync = vi.fn(async () => {
      throw ioError;
    });
    const openDirectory = vi.fn(async () => ({ close, sync }));

    await expect(
      syncDirectory("/tmp/objects", { openDirectory, platform: "linux" })
    ).rejects.toBe(ioError);
    expect(close).toHaveBeenCalledTimes(1);
  });
});
