import { describe, expect, it } from "vitest";
import {
  DICTATION_BATCH_MAX_SAMPLES,
  DICTATION_TARGET_SAMPLE_RATE,
  encodePcm16ToM4a,
} from "../dictation";

function readAscii(bytes: Uint8Array, offset: number, length: number): string {
  return String.fromCharCode(...bytes.subarray(offset, offset + length));
}

function findAscii(bytes: Uint8Array, needle: string): number {
  for (let i = 0; i <= bytes.length - needle.length; i += 1) {
    if (readAscii(bytes, i, needle.length) === needle) return i;
  }
  return -1;
}

describe("encodePcm16ToM4a", () => {
  it("returns empty bytes for empty samples or out-of-range sample rates", () => {
    const one = new Int16Array([1024]);
    expect(encodePcm16ToM4a(new Int16Array(0))).toHaveLength(0);
    expect(encodePcm16ToM4a(one, 0)).toHaveLength(0);
    expect(encodePcm16ToM4a(one, -16_000)).toHaveLength(0);
    expect(encodePcm16ToM4a(one, 65_536)).toHaveLength(0);
    expect(encodePcm16ToM4a(one, 16_000.5)).toHaveLength(0);
    expect(encodePcm16ToM4a(one, Number.NaN)).toHaveLength(0);
  });

  it("wraps mono s16le PCM in valid ftyp/moov(sowt)/mdat boxes", () => {
    const samples = new Int16Array([-32_768, -1, 0, 1234, 32_767]);
    const out = encodePcm16ToM4a(samples, DICTATION_TARGET_SAMPLE_RATE);
    const view = new DataView(out.buffer, out.byteOffset, out.byteLength);

    // Top-level ftyp -> moov -> mdat walk
    const ftypSize = view.getUint32(0, false);
    expect(readAscii(out, 4, 4)).toBe("ftyp");
    expect(readAscii(out, 8, 4)).toBe("M4A ");

    const moovSize = view.getUint32(ftypSize, false);
    expect(readAscii(out, ftypSize + 4, 4)).toBe("moov");

    const mdatOffset = ftypSize + moovSize;
    const mdatSize = view.getUint32(mdatOffset, false);
    expect(readAscii(out, mdatOffset + 4, 4)).toBe("mdat");
    expect(mdatSize).toBe(8 + samples.length * 2);
    expect(mdatOffset + mdatSize).toBe(out.byteLength);

    // Verify sowt box and stco chunk offset pointing to mdat payload
    const sowtTag = findAscii(out, "sowt");
    expect(sowtTag).toBeGreaterThan(ftypSize);
    expect(sowtTag).toBeLessThan(mdatOffset);
    expect(view.getUint16(sowtTag + 20, false)).toBe(1); // channels
    expect(view.getUint16(sowtTag + 22, false)).toBe(16); // sample size bits
    expect(view.getUint16(sowtTag + 28, false)).toBe(DICTATION_TARGET_SAMPLE_RATE);

    const stcoTag = findAscii(out, "stco");
    expect(stcoTag).toBeGreaterThan(sowtTag);
    expect(view.getUint32(stcoTag + 12, false)).toBe(mdatOffset + 8);

    // Verify little-endian PCM payload
    const dataStart = mdatOffset + 8;
    for (let i = 0; i < samples.length; i += 1) {
      expect(view.getInt16(dataStart + i * 2, true)).toBe(samples[i]);
    }
  });

  it("handles odd and 60-second max sample counts with exact byte lengths", () => {
    const odd = encodePcm16ToM4a(new Int16Array([1, -2, 3]));
    const full = encodePcm16ToM4a(new Int16Array(DICTATION_BATCH_MAX_SAMPLES));
    expect(full.byteLength - odd.byteLength).toBe(
      (DICTATION_BATCH_MAX_SAMPLES - 3) * 2
    );
  });
});
