import { act, fireEvent, render, screen, waitFor } from "@comma/test-utils/render";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { FilePreviewPanel } from "../components/chat-sidebar/FilePreviewPanel";
import { textPreviewLimit } from "../components/file-preview/FilePreviewContent";
import type { ConversationFileSource } from "../runtime-files/fileSources";

const registry = vi.hoisted(() => ({ beginAttempt: vi.fn() }));
vi.mock("../components/chat/ChatProvider", () => ({ useChatRegistry: () => registry }));

const file: ConversationFileSource = {
  groupId: "group",
  conversationId: "worker-conversation",
  messageId: "message",
  attachmentIndex: 2,
  fileName: "report.txt",
  mimeType: "text/plain",
};
const deferred = <T,>() => {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => {
    resolve = done;
  });
  return { promise, resolve };
};
type FileBytes = { bytes: Uint8Array; type: string };
const text = (value: string, type = "text/plain"): FileBytes => ({
  bytes: new TextEncoder().encode(value),
  type,
});
/**
 * A core whose reads answer what `read` gives for each call: the head a text preview asks for (`files.readRange`, the
 * whole file being that head), or a whole file. It cannot stream (`fileStream` unsupported), so an image is read whole.
 */
const coreWith = (read: (params: unknown) => Promise<FileBytes> | FileBytes) =>
  createScriptedCore({
    values: (topic) =>
      topic.topic === "fileStream" ? { status: "unsupported" } : undefined,
    calls: (name, params) =>
      name === "files.readRange"
        ? Promise.resolve(read(params)).then((span) => ({
            ...span,
            size: span.bytes.byteLength,
          }))
        : name === "files.read"
          ? read(params)
          : null,
  });
const onOpenBrowser = vi.fn();
const panel = (core: ReturnType<typeof coreWith>, source = file) =>
  core.wrap(
    <FilePreviewPanel
      source={source}
      panelId="file-panel"
      onOpenBrowser={onOpenBrowser}
    />
  );
const attemptFor = (signal: AbortSignal) => () => ({
  signal,
  isCurrent: () => !signal.aborted,
  release: vi.fn(),
});
let session: AbortController;

beforeEach(() => {
  session = new AbortController();
  registry.beginAttempt = vi.fn(attemptFor(session.signal));
  installNativeBridgeMock({ platform: "web", os: "macos" });
});
afterEach(() => {
  vi.restoreAllMocks();
});

describe("selected file preview ownership", () => {
  it("centers the shared Greeting shimmer until the selected document is readable", async () => {
    const read = deferred<FileBytes>();
    const decoded = deferred<string>();
    vi.spyOn(Blob.prototype, "text").mockReturnValue(decoded.promise);
    render(panel(coreWith(() => read.promise)));

    const loading = await screen.findByTestId("file-preview-loading");
    expect(loading).toHaveRole("status");
    expect(screen.getByRole("status", { name: "Loading preview…" })).toHaveAttribute(
      "aria-busy",
      "true"
    );

    await act(async () => read.resolve(text("Readable document")));
    expect(screen.getByTestId("file-preview-loading")).toBeVisible();
    expect(screen.queryByText("Readable document")).not.toBeInTheDocument();
    await act(async () => decoded.resolve("Readable document"));
    expect(await screen.findByText("Readable document")).toBeVisible();
    expect(screen.queryByTestId("file-preview-loading")).not.toBeInTheDocument();
  });

  it("reads the head of a text file it shows, addressed to the original worker attachment, and drops late data when selection changes", async () => {
    const first = deferred<FileBytes>();
    const second = deferred<FileBytes>();
    const read = vi
      .fn()
      .mockReturnValueOnce(first.promise)
      .mockReturnValueOnce(second.promise);
    const core = coreWith(read);
    const { rerender } = render(panel(core));
    await waitFor(() => expect(read).toHaveBeenCalledTimes(1));
    expect(read).toHaveBeenNthCalledWith(1, {
      source: {
        source: "attachment",
        group: "group",
        conversation: "worker-conversation",
        message: "message",
        index: 2,
      },
      offset: 0,
      length: textPreviewLimit + 1,
    });
    rerender(
      panel(core, {
        ...file,
        messageId: "second-message",
        attachmentIndex: 0,
        fileName: "second.txt",
      })
    );
    await waitFor(() =>
      expect(core.cancelledTo("files.readRange")).toEqual([read.mock.calls[0]![0]])
    );
    await act(async () => second.resolve(text("Second file content")));
    expect(await screen.findByText("Second file content")).toBeVisible();
    await act(async () => first.resolve(text("Old file content")));
    expect(screen.queryByText("Old file content")).not.toBeInTheDocument();
    expect(screen.getByText("Second file content")).toBeVisible();
  });

  it("hides the previous Session's content while a same-address file is loading", async () => {
    const next = deferred<FileBytes>();
    const read = vi
      .fn()
      .mockResolvedValueOnce(text("Previous account content"))
      .mockReturnValueOnce(next.promise);
    const core = coreWith(read);
    const { rerender } = render(panel(core));
    expect(await screen.findByText("Previous account content")).toBeVisible();
    // Another Session: its registry begins its own attempts.
    registry.beginAttempt = vi.fn(attemptFor(new AbortController().signal));
    rerender(panel(core));
    expect(screen.queryByText("Previous account content")).not.toBeInTheDocument();
    await act(async () => next.resolve(text("Current account content")));
    expect(await screen.findByText("Current account content")).toBeVisible();
  });

  it("lets a closed preview's read go and never publishes its late response", async () => {
    const result = deferred<FileBytes>();
    const read = vi.fn().mockReturnValue(result.promise);
    const core = coreWith(read);
    const { unmount } = render(panel(core));
    await waitFor(() => expect(read).toHaveBeenCalledOnce());
    unmount();
    await waitFor(() => expect(core.cancelledTo("files.readRange")).toHaveLength(1));
    await act(async () => result.resolve(text("Closed content")));
    expect(screen.queryByTestId("file-preview-panel")).not.toBeInTheDocument();
  });

  it("says an image the host cannot stream is too large to read whole", async () => {
    render(
      panel(
        coreWith(() =>
          Promise.reject({
            code: "too_large",
            message: "The file is larger than 10 MB.",
          })
        ),
        { ...file, fileName: "poster.png", mimeType: "image/png" }
      )
    );
    expect(
      await screen.findByText("This file exceeds the 10 MB preview limit.")
    ).toBeVisible();
  });

  it("shows a source code file as numbered source, whatever type it was stored as", async () => {
    const core = coreWith(() => text("import bpy", "application/octet-stream"));
    render(
      panel(core, {
        ...file,
        fileName: "eva_body2.py",
        mimeType: "application/octet-stream",
      })
    );
    // Colors split a line into tokens, so the line is read as a whole.
    const line = await screen.findByRole("listitem");
    expect(line.querySelector('[data-line="1"]')).toBeInTheDocument();
    expect(line).toHaveTextContent(/^import bpy$/);
  });

  it("shows TypeScript stored as an MPEG transport stream as source, not video", async () => {
    const core = coreWith(() => text("export {};", "video/mp2t"));
    render(panel(core, { ...file, fileName: "index.ts", mimeType: "video/mp2t" }));
    const line = await screen.findByRole("listitem");
    expect(line).toHaveTextContent(/^export \{\};$/);
  });

  it("shows a text file with no ending as plain text, not numbered source", async () => {
    const core = coreWith(() => text("Read me first."));
    const view = render(
      panel(core, { ...file, fileName: "README", mimeType: "text/plain" })
    );
    expect(await screen.findByText("Read me first.")).toBeVisible();
    expect(
      view.container.querySelector('[data-slot="skill-file-source"]')
    ).not.toBeInTheDocument();
  });

  it("does not take a binary file with no ending for source named like a language", async () => {
    const read = vi.fn(() => text("never read"));
    const core = coreWith(read);
    render(
      panel(core, { ...file, fileName: "go", mimeType: "application/octet-stream" })
    );
    expect(
      await screen.findByText("A preview is not available for this file type.")
    ).toBeVisible();
    expect(read).not.toHaveBeenCalled();
  });

  it("reads nothing of a file whose type it cannot show", async () => {
    const read = vi.fn(() => text("never read"));
    const core = coreWith(read);
    render(
      panel(core, {
        ...file,
        fileName: "installer.dmg",
        mimeType: "application/octet-stream",
      })
    );
    expect(
      await screen.findByText("A preview is not available for this file type.")
    ).toBeVisible();
    expect(read).not.toHaveBeenCalled();
  });

  it("renders CSV attachments as a structured table with headers and clickable links", async () => {
    const core = coreWith(() =>
      text(
        'identifier,title,url\nBRI-1523,"首句延迟, 排查",https://linear.app/surf-cue/issue/BRI-1523\n',
        "text/csv"
      )
    );
    render(
      panel(core, {
        ...file,
        fileName: "issues.csv",
        mimeType: "text/csv",
      })
    );
    const preview = await screen.findByTestId("file-preview-csv");
    expect(preview.querySelector("thead")?.textContent).toContain("identifier");
    expect(preview.querySelector("tbody")?.textContent).toContain("首句延迟, 排查");
    const link = preview.querySelector("a");
    expect(link).toHaveAttribute("href", "https://linear.app/surf-cue/issue/BRI-1523");
  });

  it("renders .csv attachments tagged as application/vnd.ms-excel (Windows Excel) as CSV", async () => {
    const core = coreWith(() =>
      text("region,revenue\nAPAC,1200\n", "application/vnd.ms-excel")
    );
    render(
      panel(core, {
        ...file,
        fileName: "sales.csv",
        mimeType: "application/vnd.ms-excel",
      })
    );
    const preview = await screen.findByTestId("file-preview-csv");
    expect(preview.querySelector("thead")?.textContent).toContain("region");
    expect(preview.querySelector("tbody")?.textContent).toContain("APAC");
  });

  it("retires a displayed object URL when the Session is revoked", async () => {
    const createUrl = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:preview-owned");
    const revokeUrl = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => undefined);
    render(
      panel(
        coreWith(() => text("image", "image/png")),
        { ...file, fileName: "picture.png", mimeType: "image/png" }
      )
    );
    expect(await screen.findByRole("img", { name: "picture.png" })).toHaveAttribute(
      "src",
      "blob:preview-owned"
    );
    expect(createUrl).toHaveBeenCalledOnce();
    await act(async () => session.abort());
    expect(screen.queryByRole("img", { name: "picture.png" })).not.toBeInTheDocument();
    expect(revokeUrl).toHaveBeenCalledWith("blob:preview-owned");
  });

  it("shows a preview error instead of a broken image when a streamed image fails to load", async () => {
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "fileStream"
          ? { status: "ready", url: "comma-file://stream/broken-image" }
          : undefined,
    });
    render(
      panel(core, {
        ...file,
        fileName: "phone-24mp.jpg",
        mimeType: "image/jpeg",
      })
    );
    const img = await screen.findByRole("img", { name: "phone-24mp.jpg" });
    expect(img).toHaveAttribute("src", "comma-file://stream/broken-image");
    fireEvent.error(img);
    expect(await screen.findByRole("alert")).toBeVisible();
    expect(
      screen.queryByRole("img", { name: "phone-24mp.jpg" })
    ).not.toBeInTheDocument();
  });

  it("reads full HTML attachments via ranged spans into the offline sandbox runtime", async () => {
    const html = "<!doctype html><html><body><h1>Full HTML</h1></body></html>";
    const read = vi.fn(() => text(html, "text/html"));
    render(
      panel(coreWith(read), {
        ...file,
        fileName: "index.html",
        mimeType: "text/html",
      })
    );

    const frame = await screen.findByTestId("file-preview-html");
    expect(frame).toHaveAttribute("sandbox", "allow-scripts");
    expect(new URL(frame.getAttribute("src")!).pathname).toBe("/html-preview-runtime/");
    expect(read).toHaveBeenCalledWith(
      expect.objectContaining({
        offset: 0,
        length: 8 * 1024 * 1024,
      })
    );
  });

  it("reports HTML attachments larger than 10 MB as too large without rendering a frame", async () => {
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "fileStream" ? { status: "unsupported" } : undefined,
      calls: (name) =>
        name === "files.readRange"
          ? {
              bytes: new Uint8Array(16),
              type: "text/html",
              size: 11 * 1024 * 1024,
            }
          : null,
    });
    render(
      panel(core, {
        ...file,
        fileName: "huge.html",
        mimeType: "text/html",
      })
    );

    expect(
      await screen.findByText("This file exceeds the 10 MB preview limit.")
    ).toBeVisible();
    expect(screen.queryByTestId("file-preview-html")).not.toBeInTheDocument();
  });
});
