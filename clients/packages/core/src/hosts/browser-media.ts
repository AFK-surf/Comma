/**
 * Reads a browser-owned media or preview URL (such as a `blob:`, `data:`, or
 * displayed `<img>`/`<video>` source) into a `Blob`. Kept in `@comma/core`'s
 * host layer so renderer packages make no direct `fetch()` calls.
 */
export async function readBrowserMediaBlob(
  source: string,
  options?: {
    signal?: AbortSignal | null | undefined;
    timeoutMs?: number | undefined;
    errorMessage?: string | ((status: number) => string) | undefined;
  }
): Promise<Blob> {
  const timeoutSignal =
    options?.timeoutMs !== undefined
      ? AbortSignal.timeout(options.timeoutMs)
      : undefined;
  const signal =
    options?.signal && timeoutSignal
      ? AbortSignal.any([options.signal, timeoutSignal])
      : (options?.signal ?? timeoutSignal ?? null);
  const response = signal ? await fetch(source, { signal }) : await fetch(source);
  if (!response.ok) {
    const message =
      typeof options?.errorMessage === "function"
        ? options.errorMessage(response.status)
        : (options?.errorMessage ??
          `Media request failed with status ${response.status}.`);
    throw new Error(message);
  }
  return response.blob();
}
