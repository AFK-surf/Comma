import { useTopic, type FileSource } from "@comma/core-client";
import type { InlineMediaType } from "./inlineMedia";

/**
 * Where a media element reads a chat file: `ready` with the URL it reads in ranges, at any size; `unsupported` where
 * this host cannot stream that file (the caller reads it another way, or shows it as a file); `failed`; `idle` while
 * no file is asked for.
 */
export type FileStream =
  | { status: "idle" | "opening" | "failed" | "unsupported" }
  | { status: "ready"; url: string };

/**
 * The stream of `source` as `type` (the core's `fileStream`), held while a caller shows it: a message's attachment, or
 * a file uploaded to the Group, such as one staged in the composer. The same file and type are one stream however
 * many surfaces show it, so a staged file that is sent keeps playing from the URL its draft tile opened. The core
 * closes the stream once no surface has shown it for the subscription's linger.
 */
export function useFileStream(
  source: FileSource | undefined,
  type: InlineMediaType
): FileStream {
  const { value } = useTopic(
    source ? { topic: "fileStream", source: JSON.stringify(source), type } : null
  );
  if (!source) return { status: "idle" };
  if (!value) return { status: "opening" };
  if (value.status === "ready")
    return value.url ? { status: "ready", url: value.url } : { status: "opening" };
  return { status: value.status };
}
