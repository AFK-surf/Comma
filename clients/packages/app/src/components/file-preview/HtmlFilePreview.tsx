/* eslint-disable unicorn/require-post-message-target-origin -- MessagePort messages take no origin. */
import {
  htmlPreviewFrameSandbox,
  htmlPreviewMaxBytes,
  htmlPreviewRuntimeUrl,
  htmlPreviewWebRuntimePath,
} from "@comma/chat-contract/html-preview-runtime";
import { useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge } from "@comma/native-bridge";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useEffect, useRef, useState, type ReactNode } from "react";
import { PreviewMessage, PreviewNotice } from "./FilePreviewChrome";
import { FilePreviewLoading } from "./FilePreviewLoading";
import type { RangedFile } from "./PdfFilePreview";
import { wholeFileOf } from "./wholeFile";

/** The HTML preview runtime URL on this platform: Main's `comma-preview` scheme on desktop, the static route on web. */
export function htmlPreviewRuntimeSrc(): string {
  return getNativeBridge().platform === "electron"
    ? htmlPreviewRuntimeUrl
    : new URL(htmlPreviewWebRuntimePath, window.location.origin).href;
}

const isOfflineUri = (value: string) => {
  const trimmed = value.trim();
  return !trimmed || /^data:/i.test(trimmed) || /^blob:/i.test(trimmed);
};

/**
 * Inertly inspects HTML bytes to detect external `<script src>`, `<link rel="stylesheet">`,
 * or CSS `@import` rules that the offline sandbox will block, so the preview can surface a
 * quiet notice without mutating the document.
 */
export function detectBlockedExternalResources(bytes: Uint8Array): boolean {
  if (typeof DOMParser === "undefined") return false;
  const html = new TextDecoder("utf-8").decode(bytes);
  const parsed = new DOMParser().parseFromString(html, "text/html");
  for (const script of parsed.querySelectorAll("script[src]")) {
    if (!isOfflineUri(script.getAttribute("src") ?? "")) return true;
  }
  for (const link of parsed.querySelectorAll("link[href]")) {
    const rel = (link.getAttribute("rel") ?? "").toLowerCase().split(/\s+/);
    if (rel.includes("stylesheet") && !isOfflineUri(link.getAttribute("href") ?? "")) {
      return true;
    }
  }
  for (const style of parsed.querySelectorAll("style")) {
    if (
      /@import\s+(?:url\()?['"]?(?:https?:|\/\/|\.{0,2}\/)/i.test(
        style.textContent ?? ""
      )
    ) {
      return true;
    }
  }
  return false;
}

type ReadState =
  | { status: "loading" }
  | { status: "too_large" }
  | { status: "failed" }
  | {
      status: "ready";
      bytes: Uint8Array<ArrayBuffer>;
      hasExternalResources: boolean;
      version: number;
    };

let nextFrameVersion = 0;

/**
 * Renders a standalone HTML file in an offline opaque sandboxed iframe (`sandbox="allow-scripts"`,
 * no `allow-same-origin`, zero network egress). Reads the whole file up to `htmlPreviewMaxBytes`
 * (10 MB) so single-file HTML with inline styles, SVG, and scripts renders completely.
 */
export function HtmlFilePreview({
  blob,
  ranged,
  children,
}: {
  blob?: Blob | undefined;
  ranged?: RangedFile | undefined;
  /** Content after the preview (Drive metadata and versions), in the same scroll. */
  children?: ReactNode;
}) {
  const messages = useCommaMessages();
  const [state, setState] = useState<ReadState>({ status: "loading" });

  useEffect(() => {
    if (!blob && !ranged) return undefined;
    const controller = new AbortController();
    const { signal } = controller;
    setState({ status: "loading" });
    void (async () => {
      try {
        const result = await wholeFileOf({ blob, ranged }, signal, htmlPreviewMaxBytes);
        if (signal.aborted) return;
        if ("error" in result) {
          setState({ status: result.error });
          return;
        }
        setState({
          status: "ready",
          bytes: result.bytes,
          hasExternalResources: detectBlockedExternalResources(result.bytes),
          version: ++nextFrameVersion,
        });
      } catch {
        if (!signal.aborted) setState({ status: "failed" });
      }
    })();
    return () => controller.abort();
  }, [blob, ranged]);

  if (state.status === "loading") return <FilePreviewLoading />;

  if (state.status === "too_large" || state.status === "failed") {
    const message =
      state.status === "too_large" ? (
        <PreviewMessage testId="file-preview-html-too-large">
          {messages.file_preview_too_large()}
        </PreviewMessage>
      ) : (
        <PreviewMessage alert>{messages.file_preview_failed()}</PreviewMessage>
      );
    if (!children) return message;
    return (
      <ScrollArea
        className="min-h-0 flex-1"
        viewportClassName="h-full"
        contentClassName="flex min-h-full flex-col"
        edgeEffect="none"
      >
        <div className="flex min-h-full flex-1 flex-col">
          {message}
          {children}
        </div>
      </ScrollArea>
    );
  }

  return (
    <SandboxedHtmlFrame
      key={state.version}
      bytes={state.bytes}
      notice={
        state.hasExternalResources ? (
          <PreviewNotice testId="file-preview-html-offline-notice">
            {messages.file_preview_html_external_blocked()}
          </PreviewNotice>
        ) : undefined
      }
      onError={() => setState({ status: "failed" })}
      title={messages.file_preview_html_title()}
    >
      {children}
    </SandboxedHtmlFrame>
  );
}

export function SandboxedHtmlFrame({
  bytes,
  title,
  notice,
  onError,
  children,
}: {
  bytes: Uint8Array<ArrayBuffer>;
  title: string;
  notice?: ReactNode;
  onError: () => void;
  children?: ReactNode;
}) {
  const frameRef = useRef<HTMLIFrameElement>(null);
  const onErrorRef = useRef(onError);
  onErrorRef.current = onError;

  useEffect(() => {
    let stopped = false;
    let initialized = false;
    let channel: MessageChannel | undefined;

    const onPortMessage = (event: MessageEvent) => {
      if (stopped) return;
      const message = event.data as { type?: unknown } | null;
      if (message?.type === "error") onErrorRef.current();
    };

    const onWindowMessage = (event: MessageEvent) => {
      if (
        stopped ||
        initialized ||
        !frameRef.current ||
        event.source !== frameRef.current.contentWindow ||
        (event.data as { type?: unknown } | null)?.type !== "comma-preview:ready"
      )
        return;
      initialized = true;
      channel = new MessageChannel();
      channel.port1.addEventListener("message", onPortMessage);
      channel.port1.start();
      frameRef.current.contentWindow!.postMessage({ type: "comma-preview:init" }, "*", [
        channel.port2,
      ]);
      // Copy before transfer so StrictMode effect replay never sees a detached buffer.
      const copy = bytes.slice().buffer;
      channel.port1.postMessage({ type: "render", bytes: copy }, [copy]);
    };

    window.addEventListener("message", onWindowMessage);
    frameRef.current?.contentWindow?.postMessage({ type: "comma-preview:hello" }, "*");

    return () => {
      stopped = true;
      window.removeEventListener("message", onWindowMessage);
      channel?.port1.removeEventListener("message", onPortMessage);
      channel?.port1.close();
    };
  }, [bytes]);

  const iframe = (
    <iframe
      ref={frameRef}
      className={
        children
          ? "block min-h-[480px] w-full flex-1 border-0 bg-white"
          : "block min-h-0 w-full flex-1 border-0 bg-white"
      }
      data-testid="file-preview-html"
      onError={() => onErrorRef.current()}
      onLoad={() =>
        frameRef.current?.contentWindow?.postMessage(
          { type: "comma-preview:hello" },
          "*"
        )
      }
      referrerPolicy="no-referrer"
      sandbox={htmlPreviewFrameSandbox}
      src={htmlPreviewRuntimeSrc()}
      title={title}
    />
  );

  if (!children) {
    return (
      <div className="flex min-h-0 min-w-0 flex-1 flex-col">
        {notice}
        {iframe}
      </div>
    );
  }

  return (
    <div className="flex min-h-0 min-w-0 flex-1 flex-col">
      {notice}
      <ScrollArea
        className="min-h-0 flex-1"
        viewportClassName="h-full"
        contentClassName="flex min-h-full flex-col"
        edgeEffect="none"
      >
        <div className="flex min-h-full flex-1 flex-col">
          {iframe}
          {children}
        </div>
      </ScrollArea>
    </div>
  );
}
