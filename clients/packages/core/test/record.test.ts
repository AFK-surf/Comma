import { describe, expect, it } from "vitest";
import { base64, fromBase64 } from "../src/record.ts";

function runWithoutNodeBuffer<T>(fn: () => T): T {
  const original = globalThis.Buffer;
  Object.defineProperty(globalThis, "Buffer", {
    value: undefined,
    configurable: true,
    writable: true,
  });
  try {
    return fn();
  } finally {
    Object.defineProperty(globalThis, "Buffer", {
      value: original,
      configurable: true,
      writable: true,
    });
  }
}

describe("record base64 codec", () => {
  for (const runtime of ["node-buffer", "browser-fallback"] as const) {
    const run = <T>(fn: () => T): T =>
      runtime === "node-buffer" ? fn() : runWithoutNodeBuffer(fn);

    it(`round-trips empty, sliced, and >32 KiB payloads with standalone buffers (${runtime})`, () => {
      run(() => {
        expect(base64(new Uint8Array(0))).toBe("");
        expect(fromBase64("")).toEqual(new Uint8Array(0));

        // Non-zero byteOffset subarray view across 1, 2, and 3-byte padding boundaries.
        const backing = new Uint8Array([0, 1, 2, 0x61, 0x62, 0x63, 0xff, 9]);
        for (const [start, end] of [
          [3, 4],
          [3, 5],
          [3, 6],
          [3, 7],
        ] as const) {
          const slice = backing.subarray(start, end);
          const encoded = base64(slice);
          const decoded = fromBase64(encoded);
          expect(decoded).toEqual(slice);
          expect(decoded.byteOffset).toBe(0);
          expect(decoded.buffer.byteLength).toBe(decoded.byteLength);
        }

        // Payload larger than the 32 KiB browser chunk size.
        const large = new Uint8Array(70_000);
        for (let i = 0; i < large.length; i += 1) large[i] = (i * 31 + 7) & 0xff;
        const encodedLarge = base64(large);
        const decodedLarge = fromBase64(encodedLarge);
        expect(decodedLarge).toEqual(large);
        expect(decodedLarge.buffer.byteLength).toBe(large.byteLength);

        // WHATWG forgiving-base64: unpadded 2/3-char groups and ASCII whitespace.
        expect(fromBase64("YWI")).toEqual(new Uint8Array([0x61, 0x62]));
        expect(fromBase64("YQ")).toEqual(new Uint8Array([0x61]));
        expect(fromBase64(" \tYW\r\nJj\f ")).toEqual(
          new Uint8Array([0x61, 0x62, 0x63])
        );
      });
    });

    it(`rejects invalid base64 inputs with InvalidCharacterError (${runtime})`, () => {
      run(() => {
        const invalidInputs = [
          "a",
          "abcde",
          "=",
          "a=",
          "ab=",
          "====",
          "ab=c",
          "abcd=",
          "ab-d",
          "ab_d",
          "ab$d",
          "YWJj\u00a0",
        ];
        for (const bad of invalidInputs) {
          let thrown: unknown;
          try {
            fromBase64(bad);
          } catch (error) {
            thrown = error;
          }
          expect(thrown, `expected ${JSON.stringify(bad)} to throw`).toBeInstanceOf(
            DOMException
          );
          expect((thrown as DOMException).name).toBe("InvalidCharacterError");
        }
      });
    });
  }
});
