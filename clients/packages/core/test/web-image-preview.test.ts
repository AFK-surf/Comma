import { afterEach, describe, expect, it, vi } from "vitest";
import { chatImagePreviewMaxBytes } from "@comma/chat-contract";
import { renderWebChatImagePreview } from "../src/hosts/web-image-preview.ts";

function stubCanvasAndBitmap(
  width: number,
  height: number,
  pngForSize: (w: number, h: number) => Uint8Array
) {
  const close = vi.fn();
  const renderedSizes: Array<{ width: number; height: number }> = [];
  vi.stubGlobal(
    "createImageBitmap",
    vi.fn(async () => ({ width, height, close }))
  );
  vi.stubGlobal(
    "OffscreenCanvas",
    class {
      readonly width: number;
      readonly height: number;
      constructor(w: number, h: number) {
        this.width = w;
        this.height = h;
        renderedSizes.push({ width: w, height: h });
      }
      getContext() {
        return { drawImage: vi.fn() };
      }
      async convertToBlob() {
        const bytes = pngForSize(this.width, this.height);
        return new Blob([bytes as Uint8Array<ArrayBuffer>], { type: "image/png" });
      }
    }
  );
  return { close, renderedSizes };
}

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("renderWebChatImagePreview", () => {
  it("ships a fitting image as-is without re-encoding", async () => {
    const source = new Uint8Array([0xff, 0xd8, 0xff, 0xd9]);
    const { close, renderedSizes } = stubCanvasAndBitmap(1_600, 1_200, () => {
      throw new Error("should not re-encode");
    });

    const out = await renderWebChatImagePreview({
      bytes: source,
      mediaType: "image/jpeg",
    });

    expect(out).toBe(source);
    expect(renderedSizes).toEqual([]);
    expect(close).toHaveBeenCalledOnce();
  });

  it("downscales a 24 MP phone photo to fit rendered preview bounds", async () => {
    const source = new Uint8Array([0xff, 0xd8, 0xff, 0xd9]);
    const smallPng = new Uint8Array([137, 80, 78, 71]);
    const { close, renderedSizes } = stubCanvasAndBitmap(5_712, 4_284, () => smallPng);

    const out = await renderWebChatImagePreview({
      bytes: source,
      mediaType: "image/jpeg",
    });

    // 1x (5712x4284) and 0.75x (4284x3213) exceed 4096px; 0.5x (2856x2142) fits.
    expect(renderedSizes).toEqual([{ width: 2_856, height: 2_142 }]);
    expect(out).toEqual(smallPng);
    expect(close).toHaveBeenCalledOnce();
  });

  it("steps down to 0.2x when a 48 MP photo overflows the PNG byte bound at higher rungs", async () => {
    const source = new Uint8Array([0xff, 0xd8, 0xff, 0xd9]);
    const smallPng = new Uint8Array([137, 80, 78, 71]);
    const { renderedSizes } = stubCanvasAndBitmap(8_064, 6_048, (w) =>
      w > 1_700 ? new Uint8Array(chatImagePreviewMaxBytes + 1) : smallPng
    );

    const out = await renderWebChatImagePreview({
      bytes: source,
      mediaType: "image/jpeg",
    });

    expect(renderedSizes).toEqual([
      { width: 4_032, height: 3_024 },
      { width: 2_822, height: 2_117 },
      { width: 2_016, height: 1_512 },
      { width: 1_613, height: 1_210 },
    ]);
    expect(out).toEqual(smallPng);
  });

  it("rejects images beyond the 48 MP decode bound", async () => {
    stubCanvasAndBitmap(8_193, 100, () => new Uint8Array([1]));
    await expect(
      renderWebChatImagePreview({
        bytes: new Uint8Array([1]),
        mediaType: "image/jpeg",
      })
    ).rejects.toThrow("Workspace image exceeds preview dimensions.");

    stubCanvasAndBitmap(8_192, 8_192, () => new Uint8Array([1]));
    await expect(
      renderWebChatImagePreview({
        bytes: new Uint8Array([1]),
        mediaType: "image/jpeg",
      })
    ).rejects.toThrow("Workspace image exceeds preview dimensions.");
  });
});
