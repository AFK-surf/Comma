/**
 * @vitest-environment jsdom
 */
import { describe, expect, it } from "vitest";
import { parseSystemFileLink } from "../../../../links/useLinkPreview";
import {
  resolveHttpLinkFromEventTarget,
  resolveSystemFileLinkFromEventTarget,
} from "../linkActions";

describe("linkActions", () => {
  it("resolves http(s) anchors inside the root", () => {
    const root = document.createElement("div");
    const anchor = document.createElement("a");
    anchor.href = "https://example.com/docs";
    const span = document.createElement("span");
    span.textContent = "Open";
    anchor.appendChild(span);
    root.appendChild(anchor);
    document.body.appendChild(root);

    expect(resolveHttpLinkFromEventTarget(span, root)).toBe(anchor.href);
    expect(resolveHttpLinkFromEventTarget(root, root)).toBeNull();

    document.body.removeChild(root);
  });

  it("ignores non-http protocols", () => {
    const root = document.createElement("div");
    const anchor = document.createElement("a");
    anchor.href = "mailto:hello@example.com";
    root.appendChild(anchor);
    document.body.appendChild(root);

    expect(resolveHttpLinkFromEventTarget(anchor, root)).toBeNull();
    document.body.removeChild(root);
  });

  it("resolves safe comma:system-file anchors and rejects traversal", () => {
    expect(parseSystemFileLink("comma:system-file/Comma/Notebook.md")).toEqual({
      path: "Comma/Notebook.md",
      name: "Notebook.md",
      driveFileId: "system:Comma/Notebook.md",
    });
    expect(parseSystemFileLink("comma:system-file/../secret.md")).toBeNull();
    expect(parseSystemFileLink("comma:system-file/Comma/../../etc/passwd")).toBeNull();
    expect(parseSystemFileLink("javascript:alert(1)")).toBeNull();

    const root = document.createElement("div");
    const anchor = document.createElement("a");
    anchor.setAttribute("href", "comma:system-file/Comma/Notebook.md");
    const span = document.createElement("span");
    span.textContent = "Notebook.md";
    anchor.appendChild(span);
    root.appendChild(anchor);
    document.body.appendChild(root);

    expect(resolveSystemFileLinkFromEventTarget(span, root)).toBe(
      "comma:system-file/Comma/Notebook.md"
    );
    expect(resolveHttpLinkFromEventTarget(span, root)).toBeNull();

    document.body.removeChild(root);
  });
});
