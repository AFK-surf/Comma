import { describe, expect, it } from "vitest";
import {
  htmlPreviewFrameSandbox,
  htmlPreviewMaxBytes,
  htmlPreviewRuntimeCsp,
  htmlPreviewRuntimeDocument,
  htmlPreviewRuntimeUrl,
  htmlPreviewWebRuntimePath,
} from "../src/html-preview/runtime";

describe("HTML preview offline sandbox runtime", () => {
  it("enforces an opaque, network-isolated CSP with frame-src restricted to blob:", () => {
    expect(htmlPreviewRuntimeUrl).toBe("comma-preview://runtime/");
    expect(htmlPreviewWebRuntimePath).toBe("/html-preview-runtime/");
    expect(htmlPreviewFrameSandbox).toBe("allow-scripts");
    expect(htmlPreviewMaxBytes).toBe(10 * 1024 * 1024);

    const directives = htmlPreviewRuntimeCsp.split("; ");
    expect(directives).toEqual(
      expect.arrayContaining([
        "sandbox allow-scripts",
        "default-src 'none'",
        "script-src 'unsafe-inline' 'wasm-unsafe-eval' blob:",
        "style-src 'unsafe-inline' blob:",
        "img-src blob: data:",
        "font-src blob: data:",
        "media-src blob: data:",
        "worker-src blob:",
        "connect-src 'none'",
        "frame-src blob:",
        "object-src 'none'",
        "base-uri 'none'",
        "form-action 'none'",
      ])
    );
    expect(htmlPreviewRuntimeCsp).not.toContain("allow-same-origin");
    expect(htmlPreviewRuntimeCsp).not.toContain("https:");
    expect(htmlPreviewRuntimeCsp).not.toContain("http:");
    expect(htmlPreviewRuntimeCsp).not.toContain("'unsafe-eval'");
  });

  it("emits a self-contained runtime shell that mounts user HTML inside a nested blob frame", () => {
    const doc = htmlPreviewRuntimeDocument();
    expect(doc).toMatch(/^<!doctype html><html\b/);
    expect(doc).toContain("comma-preview:ready");
    expect(doc).toContain("comma-preview:init");
    expect(doc).toContain("file-preview-html-document");
    expect(doc.match(/<\/script>/g)).toHaveLength(1);
  });
});
