/**
 * 4-tier ImageBitmap LOD cache (256 / 1024 / 2048 / Full) with a 256 MiB LRU
 * video-memory cap and asynchronous decoding.
 */

export type LodTier = 256 | 1024 | 2048 | 0; // 0 = Full resolution

export const LOD_TIERS: readonly LodTier[] = [256, 1024, 2048, 0] as const;
export const DEFAULT_LOD_MAX_BYTES = 256 * 1024 * 1024; // 256 MiB
export const DEFAULT_SOURCE_BLOB_MAX_BYTES = 64 * 1024 * 1024; // 64 MiB

/**
 * Distinct LOD cache key for an in-memory video poster before its remote
 * `poster_path` upload finishes, so it never collides with the video's own
 * `asset.file_path` blob entry.
 */
export function localVideoPosterKey(filePath: string): string {
  return `local-poster:${filePath}`;
}

export type DecodedImageSource = ImageBitmap | HTMLImageElement | HTMLCanvasElement;

export interface LodEntry {
  key: string;
  assetKey: string;
  tier: LodTier;
  image: DecodedImageSource;
  width: number;
  height: number;
  bytes: number;
  lastUsedSeq: number;
}

export function selectLodTier(
  screenWidthPx: number,
  screenHeightPx: number,
  dpr = 1
): LodTier {
  const maxDim = Math.max(screenWidthPx, screenHeightPx) * Math.max(1, dpr);
  if (maxDim <= 256) return 256;
  if (maxDim <= 1024) return 1024;
  if (maxDim <= 2048) return 2048;
  return 0;
}

function entryKey(assetKey: string, tier: LodTier): string {
  return `${assetKey}@@${tier}`;
}

function closeBitmapIfNeeded(image: DecodedImageSource): void {
  if (typeof ImageBitmap !== "undefined" && image instanceof ImageBitmap) {
    try {
      image.close();
    } catch {
      /* Ignore already-closed bitmaps. */
    }
  }
}

export class LodImageCache {
  private readonly maxBytes: number;
  private readonly maxSourceBlobBytes: number;
  private readonly entries = new Map<string, LodEntry>();
  private readonly inflight = new Set<string>();
  private readonly sourceBlobs = new Map<string, Blob>();
  private totalBytes = 0;
  private sourceBlobBytes = 0;
  private accessSeq = 0;

  constructor(
    maxBytes = DEFAULT_LOD_MAX_BYTES,
    maxSourceBlobBytes = DEFAULT_SOURCE_BLOB_MAX_BYTES
  ) {
    this.maxBytes = Math.max(1024 * 1024, maxBytes);
    this.maxSourceBlobBytes = Math.max(
      64 * 1024,
      Math.min(maxSourceBlobBytes, this.maxBytes)
    );
  }

  get byteSize(): number {
    return this.totalBytes;
  }

  get sourceBlobByteSize(): number {
    return this.sourceBlobBytes;
  }

  get entryCount(): number {
    return this.entries.size;
  }

  registerBlob(assetKey: string, blob: Blob): void {
    if (!assetKey) return;
    // LodImageCache only caches still images and lightweight posters, never video streams.
    if (blob.type.toLowerCase().startsWith("video/")) return;
    const prev = this.sourceBlobs.get(assetKey);
    if (prev) {
      this.sourceBlobBytes = Math.max(0, this.sourceBlobBytes - prev.size);
      this.sourceBlobs.delete(assetKey);
    }
    this.sourceBlobs.set(assetKey, blob);
    this.sourceBlobBytes += blob.size;
    this.evictSourceBlobsIfNeeded(assetKey);
  }

  getBlob(assetKey: string): Blob | undefined {
    const hit = this.sourceBlobs.get(assetKey);
    if (!hit) return undefined;
    // Refresh LRU recency
    this.sourceBlobs.delete(assetKey);
    this.sourceBlobs.set(assetKey, hit);
    return hit;
  }

  /**
   * Re-keys already-decoded LOD tiers and source blob from `fromKey` to `toKey`
   * without re-decoding or flashing blank (e.g. when a local video poster
   * transitions to its uploaded `poster_path`).
   */
  moveAsset(fromKey: string, toKey: string): void {
    if (!fromKey || !toKey || fromKey === toKey) return;
    const blob = this.sourceBlobs.get(fromKey);
    if (blob) {
      this.sourceBlobs.delete(fromKey);
      this.sourceBlobBytes = Math.max(0, this.sourceBlobBytes - blob.size);
      if (!this.sourceBlobs.has(toKey)) {
        this.sourceBlobs.set(toKey, blob);
        this.sourceBlobBytes += blob.size;
        this.evictSourceBlobsIfNeeded(toKey);
      }
    }
    for (const tier of LOD_TIERS) {
      const oldKey = entryKey(fromKey, tier);
      const entry = this.entries.get(oldKey);
      if (!entry) continue;
      this.entries.delete(oldKey);
      const nextKey = entryKey(toKey, tier);
      if (this.entries.has(nextKey)) {
        this.totalBytes -= entry.bytes;
        closeBitmapIfNeeded(entry.image);
        continue;
      }
      this.entries.set(nextKey, {
        ...entry,
        key: nextKey,
        assetKey: toKey,
      });
    }
  }

  /**
   * Registers an already-decoded image source (useful for tests or direct
   * canvas/image injection).
   */
  put(
    assetKey: string,
    tier: LodTier,
    image: DecodedImageSource,
    width: number,
    height: number
  ): void {
    const key = entryKey(assetKey, tier);
    const existing = this.entries.get(key);
    if (existing) {
      this.totalBytes -= existing.bytes;
      if (existing.image !== image) closeBitmapIfNeeded(existing.image);
      this.entries.delete(key);
    }

    const bytes = Math.max(4, Math.round(width) * Math.round(height) * 4);
    this.accessSeq += 1;
    this.entries.set(key, {
      key,
      assetKey,
      tier,
      image,
      width,
      height,
      bytes,
      lastUsedSeq: this.accessSeq,
    });
    this.totalBytes += bytes;
    this.evictIfNeeded(key);
  }

  /**
   * Synchronous lookup for the 240Hz render loop. Returns exact tier if ready,
   * otherwise the closest higher-res (or highest available) decoded tier so
   * tiles never flash blank while refining.
   */
  getBest(assetKey: string, desiredTier: LodTier): LodEntry | null {
    const exact = this.entries.get(entryKey(assetKey, desiredTier));
    if (exact) {
      this.accessSeq += 1;
      exact.lastUsedSeq = this.accessSeq;
      return exact;
    }

    // Search other tiers: prefer smallest tier >= desired, else largest available.
    const candidates: LodEntry[] = [];
    for (const tier of LOD_TIERS) {
      const hit = this.entries.get(entryKey(assetKey, tier));
      if (hit) candidates.push(hit);
    }
    if (candidates.length === 0) return null;

    const desiredRank = desiredTier === 0 ? Infinity : desiredTier;
    let bestHigher: LodEntry | null = null;
    let bestLower: LodEntry | null = null;
    for (const c of candidates) {
      const rank = c.tier === 0 ? Infinity : c.tier;
      if (rank >= desiredRank) {
        if (
          !bestHigher ||
          rank < (bestHigher.tier === 0 ? Infinity : bestHigher.tier)
        ) {
          bestHigher = c;
        }
      } else if (
        !bestLower ||
        rank > (bestLower.tier === 0 ? Infinity : bestLower.tier)
      ) {
        bestLower = c;
      }
    }
    const chosen = bestHigher ?? bestLower!;
    this.accessSeq += 1;
    chosen.lastUsedSeq = this.accessSeq;
    return chosen;
  }

  hasTier(assetKey: string, tier: LodTier): boolean {
    return this.entries.has(entryKey(assetKey, tier));
  }

  /**
   * Requests asynchronous decoding for `(assetKey, tier)` from a Blob or loader.
   */
  requestTier(
    assetKey: string,
    tier: LodTier,
    loadBlob: () => Promise<Blob | null>,
    onReady?: () => void
  ): void {
    const key = entryKey(assetKey, tier);
    if (this.entries.has(key) || this.inflight.has(key)) return;
    this.inflight.add(key);

    void (async () => {
      try {
        let blob = this.getBlob(assetKey) ?? null;
        if (!blob) {
          blob = await loadBlob();
          if (blob) this.registerBlob(assetKey, blob);
        }
        if (!blob) return;

        const decoded = await decodeBlobForTier(blob, tier);
        if (!decoded) return;
        this.put(assetKey, tier, decoded.image, decoded.width, decoded.height);
        onReady?.();
      } catch {
        /* Swallow decode failures; renderer falls back to placeholder/lower LOD. */
      } finally {
        this.inflight.delete(key);
      }
    })();
  }

  private evictIfNeeded(protectedKey: string): void {
    if (this.totalBytes <= this.maxBytes) return;
    const sorted = [...this.entries.values()].toSorted(
      (a, b) => a.lastUsedSeq - b.lastUsedSeq
    );
    for (const entry of sorted) {
      if (this.totalBytes <= this.maxBytes) break;
      if (entry.key === protectedKey) continue;
      this.entries.delete(entry.key);
      this.totalBytes -= entry.bytes;
      closeBitmapIfNeeded(entry.image);
    }
  }

  private evictSourceBlobsIfNeeded(protectedKey: string): void {
    if (this.sourceBlobBytes <= this.maxSourceBlobBytes) return;
    for (const [key, blob] of this.sourceBlobs) {
      if (this.sourceBlobBytes <= this.maxSourceBlobBytes) break;
      if (key === protectedKey) continue;
      this.sourceBlobs.delete(key);
      this.sourceBlobBytes = Math.max(0, this.sourceBlobBytes - blob.size);
    }
  }

  dispose(): void {
    for (const entry of this.entries.values()) {
      closeBitmapIfNeeded(entry.image);
    }
    this.entries.clear();
    this.inflight.clear();
    this.sourceBlobs.clear();
    this.totalBytes = 0;
    this.sourceBlobBytes = 0;
  }
}

async function decodeBlobForTier(
  blob: Blob,
  tier: LodTier
): Promise<{ image: DecodedImageSource; width: number; height: number } | null> {
  if (typeof createImageBitmap === "function") {
    const full = await createImageBitmap(blob);
    if (tier === 0 || (full.width <= tier && full.height <= tier)) {
      return { image: full, width: full.width, height: full.height };
    }
    const scale = tier / Math.max(full.width, full.height);
    const resizeWidth = Math.max(1, Math.round(full.width * scale));
    const resizeHeight = Math.max(1, Math.round(full.height * scale));
    try {
      const resized = await createImageBitmap(full, {
        resizeWidth,
        resizeHeight,
        resizeQuality: "high",
      });
      full.close();
      return { image: resized, width: resized.width, height: resized.height };
    } catch {
      return { image: full, width: full.width, height: full.height };
    }
  }

  // Fallback for environments without createImageBitmap
  if (
    typeof Image !== "undefined" &&
    typeof URL !== "undefined" &&
    typeof URL.createObjectURL === "function"
  ) {
    const url = URL.createObjectURL(blob);
    try {
      const img = await new Promise<HTMLImageElement>((resolve, reject) => {
        const el = new Image();
        el.addEventListener("load", () => resolve(el), { once: true });
        el.addEventListener("error", () => reject(new Error("Image decode failed")), {
          once: true,
        });
        el.src = url;
      });
      return {
        image: img,
        width: img.naturalWidth || 1,
        height: img.naturalHeight || 1,
      };
    } finally {
      URL.revokeObjectURL(url);
    }
  }
  return null;
}
