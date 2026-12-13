/**
 * Pure, Effect-free dictation protocol, segment merging, PCM16 resampling, and
 * caret-preserving text insertion shared across desktop clients.
 */

export const DICTATION_TARGET_SAMPLE_RATE = 16_000;
/** 2048 samples = 4096 bytes per binary frame (128 ms at 16 kHz), within DictationSocket's 16 KiB frame cap. */
export const DICTATION_STREAM_CHUNK_SAMPLES = 2048;
/** Matches CommaWeb.DictationSocket's 3-minute audio cap. */
export const DICTATION_LIVE_MAX_DURATION_MS = 180_000;
/** Matches iOS/Android DictationModel's 60-second clip cap for batch fallback. */
export const DICTATION_BATCH_MAX_DURATION_MS = 60_000;
/** 60 s at 16 kHz mono s16le (960,000 samples = 1.92 MiB) for PCM->M4A fallback. */
export const DICTATION_BATCH_MAX_SAMPLES =
  (DICTATION_BATCH_MAX_DURATION_MS / 1_000) * DICTATION_TARGET_SAMPLE_RATE;
/** Maximum time to wait for a single-use live dictation ticket after capture starts before falling back to batch. */
export const DICTATION_TICKET_TIMEOUT_MS = 2_000;
/** Maximum time to wait for DictationSocket to open once a ticket arrives before falling back to batch. */
export const DICTATION_LIVE_CONNECT_TIMEOUT_MS = 3_000;
/** Matches QuickChatHost LiveDictation's 64-frame (~8.2 s) pre-connect PCM backlog bound. */
export const DICTATION_LIVE_BACKLOG_MAX_FRAMES = 64;
export const DICTATION_LIVE_BACKLOG_MAX_SAMPLES =
  DICTATION_LIVE_BACKLOG_MAX_FRAMES * DICTATION_STREAM_CHUNK_SAMPLES;
/** Matches CommaWeb.DictationSocket's @end_ms finalization timeout. */
export const DICTATION_LIVE_FINALIZE_TIMEOUT_MS = 15_000;
/** -50 dBFS speech floor, aligned with iOS DictationModel & macOS QuickChatHost. */
export const DICTATION_LEVEL_DB_FLOOR = -50;
/** Batch /v1/comma/recordings/transcribe requires audio/mp4 (.m4a). */
export const DICTATION_MP4_MIME_CANDIDATES = [
  "audio/mp4;codecs=mp4a.40.2",
  "audio/mp4",
] as const;

export interface DictationCaretRange {
  start: number;
  end: number;
}

export type DictationSocketFrame =
  | { type: "partial" | "final"; segment: number; text: string }
  | { type: "done" }
  | { type: "error"; message?: string };

const ASCII_WORD_END = /[A-Za-z0-9]$/;
const ASCII_WORD_START = /^[A-Za-z0-9]/;

export function buildDictationSocketUrl(url: string, ticket: string): string {
  const separator = url.includes("?") ? "&" : "?";
  return `${url}${separator}ticket=${encodeURIComponent(ticket)}`;
}

/** Parses a JSON text frame from CommaWeb.DictationSocket, returning null for unknown/malformed frames. */
export function parseDictationSocketFrame(raw: string): DictationSocketFrame | null {
  let payload: unknown;
  try {
    payload = JSON.parse(raw);
  } catch {
    return null;
  }
  if (!payload || typeof payload !== "object") return null;
  const record = payload as Record<string, unknown>;
  if (
    (record.type === "partial" || record.type === "final") &&
    typeof record.segment === "number" &&
    typeof record.text === "string"
  ) {
    return {
      segment: record.segment,
      text: record.text,
      type: record.type,
    };
  }
  if (record.type === "done") {
    return { type: "done" };
  }
  if (record.type === "error") {
    return typeof record.message === "string"
      ? { message: record.message, type: "error" }
      : { type: "error" };
  }
  return null;
}

/**
 * Inserts recognized speech into `draft` at `range` (defaulting to the end),
 * adding a single space between adjacent Latin/ASCII words while keeping CJK
 * text, mention tokens, and existing whitespace natural.
 */
export function insertDictationText(
  draft: string,
  insertion: string,
  range?: DictationCaretRange
): { nextDraft: string; caretOffset: number } {
  const clean = insertion.trim();
  if (!clean) {
    const caret = range ? Math.min(draft.length, Math.max(0, range.end)) : draft.length;
    return { nextDraft: draft, caretOffset: caret };
  }
  const start = range ? Math.min(draft.length, Math.max(0, range.start)) : draft.length;
  const end = range ? Math.min(draft.length, Math.max(start, range.end)) : draft.length;
  const before = draft.slice(0, start);
  const after = draft.slice(end);
  const needsLeadingSpace =
    before.length > 0 && ASCII_WORD_END.test(before) && ASCII_WORD_START.test(clean);
  const needsTrailingSpace =
    after.length > 0 && ASCII_WORD_END.test(clean) && ASCII_WORD_START.test(after);
  const prefix = needsLeadingSpace ? " " : "";
  const suffix = needsTrailingSpace ? " " : "";
  const nextDraft = `${before}${prefix}${clean}${suffix}${after}`;
  const caretOffset = before.length + prefix.length + clean.length;
  return { nextDraft, caretOffset };
}

/** Merges ordered DictationSocket segments (`partial`/`final`) into one clean string. */
export function mergeDictationSegments(segments: ReadonlyMap<number, string>): string {
  const ordered = [...segments.entries()]
    .toSorted(([a], [b]) => a - b)
    .map(([, text]) => text.trim())
    .filter((text) => text.length > 0);
  let combined = "";
  for (const part of ordered) {
    if (!combined) {
      combined = part;
      continue;
    }
    const separator =
      ASCII_WORD_END.test(combined) && ASCII_WORD_START.test(part) ? " " : "";
    combined = `${combined}${separator}${part}`;
  }
  return combined;
}

/**
 * Converts a mono Float32 frame at `inputSampleRate` into 16 kHz mono s16le
 * PCM samples and returns a 0..1 visual meter level using the shared -50 dBFS
 * speech floor.
 */
export function resampleTo16kPcm16(
  samples: Float32Array,
  inputSampleRate: number
): { pcm: Int16Array; level: number } {
  let sumSq = 0;
  for (let i = 0; i < samples.length; i += 1) {
    const sample = samples[i] ?? 0;
    sumSq += sample * sample;
  }
  const rms = samples.length > 0 ? Math.sqrt(sumSq / samples.length) : 0;
  const db = rms > 1e-6 ? 20 * Math.log10(rms) : -160;
  const level =
    db <= DICTATION_LEVEL_DB_FLOOR
      ? 0
      : Math.min(1, (db - DICTATION_LEVEL_DB_FLOOR) / -DICTATION_LEVEL_DB_FLOOR);

  if (samples.length === 0) {
    return { pcm: new Int16Array(0), level };
  }
  const ratio = inputSampleRate / DICTATION_TARGET_SAMPLE_RATE;
  const outputLength =
    Math.abs(ratio - 1) < 1e-3
      ? samples.length
      : Math.max(1, Math.round(samples.length / ratio));
  const pcm = new Int16Array(outputLength);
  for (let i = 0; i < outputLength; i += 1) {
    const raw =
      Math.abs(ratio - 1) < 1e-3 ? (samples[i] ?? 0) : linearSample(samples, i * ratio);
    const clamped = Math.max(-1, Math.min(1, raw));
    pcm[i] = clamped < 0 ? Math.round(clamped * 0x8000) : Math.round(clamped * 0x7fff);
  }
  return { pcm, level };
}

function linearSample(samples: Float32Array, position: number): number {
  const index = Math.floor(position);
  const next = Math.min(samples.length - 1, index + 1);
  const frac = position - index;
  const a = samples[index] ?? 0;
  const b = samples[next] ?? a;
  return a + (b - a) * frac;
}

const IDENTITY_MATRIX = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000] as const;

const be32 = (...vs: number[]): number[] =>
  vs.flatMap((v) => [(v >>> 24) & 0xff, (v >>> 16) & 0xff, (v >>> 8) & 0xff, v & 0xff]);
const be16 = (...vs: number[]): number[] =>
  vs.flatMap((v) => [(v >>> 8) & 0xff, v & 0xff]);
const ascii = (s: string): number[] => [...s].map((c) => c.charCodeAt(0) & 0xff);
const zeros = (n: number): number[] => Array.from({ length: n }, () => 0);
const mp4Box = (tag: string, ...parts: number[][]): number[] => {
  const body = parts.flat();
  return [...be32(8 + body.length), ...ascii(tag), ...body];
};

/**
 * Wraps mono s16le PCM samples in an ISO/IEC 14496-12 M4A container (`ftyp` M4A +
 * `moov` with QuickTime `sowt` sound sample entry + `mdat`). Returns an empty
 * buffer for empty input or sample rates outside the MP4 16.16 fixed-point range.
 */
export function encodePcm16ToM4a(
  samples: Int16Array,
  sampleRate = DICTATION_TARGET_SAMPLE_RATE
): Uint8Array {
  const frames = samples.length;
  if (
    frames === 0 ||
    !Number.isInteger(sampleRate) ||
    sampleRate <= 0 ||
    sampleRate >= 65_536
  ) {
    return new Uint8Array(0);
  }
  const ftyp = mp4Box("ftyp", ascii("M4A "), be32(0), ascii("M4A mp42isom"));
  const mvhd = mp4Box(
    "mvhd",
    be32(0, 0, 0, sampleRate, frames, 0x10000),
    be16(0x100),
    zeros(10),
    be32(...IDENTITY_MATRIX),
    zeros(24),
    be32(2)
  );
  const tkhd = mp4Box(
    "tkhd",
    be32(3, 0, 0, 1, 0, frames),
    zeros(8),
    be16(0, 0, 0x100, 0),
    be32(...IDENTITY_MATRIX, 0, 0)
  );
  const mdhd = mp4Box("mdhd", be32(0, 0, 0, sampleRate, frames), be16(0x55c4, 0));
  const hdlr = mp4Box(
    "hdlr",
    be32(0, 0),
    ascii("soun"),
    zeros(12),
    ascii("SoundHandler\0")
  );
  const dinf = mp4Box("dinf", mp4Box("dref", be32(0, 1), mp4Box("url ", be32(1))));
  const sowt = mp4Box(
    "sowt",
    zeros(6),
    be16(1),
    zeros(8),
    be16(1, 16, 0, 0, sampleRate, 0)
  );
  const stbl = mp4Box(
    "stbl",
    mp4Box("stsd", be32(0, 1), sowt),
    mp4Box("stts", be32(0, 1, frames, 1)),
    mp4Box("stsc", be32(0, 1, 1, frames, 1)),
    mp4Box("stsz", be32(0, 2, frames)),
    mp4Box("stco", be32(0, 1, 0))
  );
  const minf = mp4Box("minf", mp4Box("smhd", be32(0, 0)), dinf, stbl);
  const moov = mp4Box(
    "moov",
    mvhd,
    mp4Box("trak", tkhd, mp4Box("mdia", mdhd, hdlr, minf))
  );
  const mdatStart = ftyp.length + moov.length;
  const dataOffset = mdatStart + 8;
  const dataBytes = frames * 2;
  const out = new Uint8Array(dataOffset + dataBytes);
  out.set(ftyp, 0);
  out.set(moov, ftyp.length);
  const view = new DataView(out.buffer, out.byteOffset, out.byteLength);
  // stco is the final box in moov, so its 32-bit chunk offset sits at mdatStart - 4.
  view.setUint32(mdatStart - 4, dataOffset, false);
  view.setUint32(mdatStart, 8 + dataBytes, false);
  out.set(ascii("mdat"), mdatStart + 4);
  for (let i = 0; i < frames; i += 1) {
    view.setInt16(dataOffset + i * 2, samples[i]!, true);
  }
  return out;
}
