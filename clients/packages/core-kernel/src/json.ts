// JSON as the cores compare and send it: objects' keys sorted (as serde_json without preserve_order keeps them), so
// the same value is the same text on every host, and equality by keys whatever their order.

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export function utf8(text: string): Uint8Array {
  return encoder.encode(text);
}

export function fromUtf8(bytes: Uint8Array): string {
  return decoder.decode(bytes);
}

/// A JSON value.
export type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
export type JsonObject = { [key: string]: Json };

export function isObject(v: unknown): v is JsonObject {
  return v !== null && typeof v === "object" && !Array.isArray(v);
}

/// Equality of JSON values: objects by their keys whatever the order, numbers by value.
export function equal(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object")
    return false;
  if (Array.isArray(a)) {
    if (!Array.isArray(b) || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) if (!equal(a[i], b[i])) return false;
    return true;
  }
  if (Array.isArray(b)) return false;
  const ak = Object.keys(a);
  const bk = Object.keys(b);
  if (ak.length !== bk.length) return false;
  for (const k of ak) {
    if (!Object.prototype.hasOwnProperty.call(b, k)) return false;
    if (!equal((a as Record<string, unknown>)[k], (b as Record<string, unknown>)[k]))
      return false;
  }
  return true;
}

/// Keys sorted at every level.
export function sorted(v: unknown): unknown {
  if (Array.isArray(v)) return v.map(sorted);
  if (isObject(v)) {
    const out: Record<string, unknown> = {};
    for (const k of Object.keys(v).toSorted(compareKeys)) out[k] = sorted(v[k]);
    return out;
  }
  return v;
}

/// Strings by their code points (UTF-8 byte order), not UTF-16 units.
export function compareKeys(a: string, b: string): number {
  if (a === b) return 0;
  const la = a.length;
  const lb = b.length;
  const min = la < lb ? la : lb;
  for (let i = 0; i < min; i++) {
    const ca = a.charCodeAt(i);
    const cb = b.charCodeAt(i);
    if (ca === cb) {
      if (ca < 0xd800 || ca > 0xdbff) continue;
      const pa = a.codePointAt(i)!;
      const pb = b.codePointAt(i)!;
      if (pa !== pb) return pa < pb ? -1 : 1;
      if (pa > 0xffff) i++;
      continue;
    }
    if ((ca < 0xd800 && cb < 0xd800) || (ca >= 0xe000 && cb >= 0xe000)) {
      return ca < cb ? -1 : 1;
    }
    const pa = a.codePointAt(i)!;
    const pb = b.codePointAt(i)!;
    return pa < pb ? -1 : 1;
  }
  return la < lb ? -1 : la > lb ? 1 : 0;
}

/// JSON text with keys sorted.
export function toJson(v: unknown): string {
  return JSON.stringify(sorted(v));
}

export function toJsonBytes(v: unknown): Uint8Array {
  return utf8(toJson(v));
}

/// JSON from bytes or text; undefined when it is not JSON.
export function parseJson(
  bytes: Uint8Array | string | null | undefined
): Json | undefined {
  if (bytes === null || bytes === undefined) return undefined;
  try {
    return JSON.parse(typeof bytes === "string" ? bytes : fromUtf8(bytes)) as Json;
  } catch {
    return undefined;
  }
}

/// The UTF-8 bytes of `v` as JSON text, counted only as far as `limit`: a number above it once it has more (so
/// weighing a few ops against a long value costs what the ops cost, not what the value does).
export function jsonBytes(v: unknown, limit = Infinity): number {
  const out = { n: 0 };
  bytesOf(v, limit, out);
  return out.n;
}

function jsonStringBytes(text: string): number {
  let n = 2;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c < 0x20) {
      // \b, \f, \n, \r, \t are 2 bytes; other control chars are \uXXXX (6 bytes).
      n += c === 0x08 || c === 0x09 || c === 0x0a || c === 0x0c || c === 0x0d ? 2 : 6;
    } else if (c === 0x22 || c === 0x5c) {
      n += 2;
    } else if (c < 0x80) {
      n += 1;
    } else if (c < 0x800) {
      n += 2;
    } else if (c >= 0xd800 && c <= 0xdbff) {
      if (i + 1 < text.length) {
        const next = text.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          n += 4;
          i++;
          continue;
        }
      }
      // Lone surrogate serialized as \uXXXX
      n += 6;
    } else if (c >= 0xdc00 && c <= 0xdfff) {
      n += 6;
    } else {
      n += 3;
    }
  }
  return n;
}

function bytesOf(v: unknown, limit: number, out: { n: number }): void {
  if (out.n > limit) return;
  if (typeof v === "string") {
    // Each UTF-16 unit is at least a byte, and the quotes two more: a long string is over the limit untold.
    if (out.n + v.length + 2 > limit) {
      out.n += v.length + 2;
      return;
    }
    out.n += jsonStringBytes(v);
    return;
  }
  if (v === null || typeof v !== "object") {
    if (v === null) out.n += 4;
    else if (v === true) out.n += 4;
    else if (v === false) out.n += 5;
    else if (typeof v === "number") out.n += Number.isFinite(v) ? String(v).length : 4;
    else out.n += (JSON.stringify(v) ?? "null").length;
    return;
  }
  if (Array.isArray(v)) {
    out.n += 1 + Math.max(0, v.length - 1) + 1;
    for (let i = 0; i < v.length; i++) {
      const item = v[i];
      bytesOf(item === undefined ? null : item, limit, out);
      if (out.n > limit) return;
    }
    return;
  }
  if (typeof (v as { toJSON?: unknown }).toJSON === "function") {
    out.n += utf8Length(JSON.stringify(v));
    return;
  }
  let fields = 0;
  out.n += 2;
  const obj = v as Record<string, unknown>;
  for (const key in obj) {
    if (!Object.prototype.hasOwnProperty.call(obj, key)) continue;
    const item = obj[key];
    if (item === undefined || typeof item === "function") continue;
    out.n += (fields++ > 0 ? 1 : 0) + jsonStringBytes(key) + 1;
    bytesOf(item, limit, out);
    if (out.n > limit) return;
  }
}

function utf8Length(text: string): number {
  let n = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c < 0x80) n += 1;
    else if (c < 0x800) n += 2;
    else if (c >= 0xd800 && c <= 0xdbff && i + 1 < text.length) {
      n += 4;
      i++;
    } else n += 3;
  }
  return n;
}
