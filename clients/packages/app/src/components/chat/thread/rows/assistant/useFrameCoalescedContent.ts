import { useLayoutEffect, useRef, useState } from "react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";

export function useFrameCoalescedContent(content: string, activelyStreaming: boolean) {
  return useFrameCoalescedDraft(content, undefined, activelyStreaming).content;
}

/**
 * Coalesces bursts of streaming draft updates (`content` and its core-parsed
 * `markdown` tree together) to at most one Markdown render per animation frame,
 * keeping text and AST strictly in lockstep.
 */
export function useFrameCoalescedDraft<TTree>(
  content: string,
  tree: TTree,
  activelyStreaming: boolean
): { content: string; tree: TTree } {
  const [rendered, setRendered] = useState(() => ({ content, tree }));
  const renderedRef = useRef(rendered);
  const latestRef = useRef({ content, tree });
  const frameRef = useRef<CancelUiTimer | undefined>(undefined);
  const renderImmediately =
    !activelyStreaming ||
    renderedRef.current.content.length === 0 ||
    content.length <= renderedRef.current.content.length ||
    typeof document === "undefined" ||
    document.visibilityState !== "visible";

  useLayoutEffect(() => {
    latestRef.current = { content, tree };
    if (content === renderedRef.current.content && tree === renderedRef.current.tree) {
      return;
    }

    if (renderImmediately) {
      if (frameRef.current !== undefined) {
        frameRef.current();
        frameRef.current = undefined;
      }
      const next = { content, tree };
      renderedRef.current = next;
      setRendered((current) =>
        current.content === next.content && current.tree === next.tree ? current : next
      );
      return;
    }

    // This is scheduled only by an accepted stream update. It coalesces a
    // burst into one Markdown render per frame; it is not a polling loop.
    if (frameRef.current !== undefined) return;
    frameRef.current = uiClock.frame(() => {
      frameRef.current = undefined;
      const next = latestRef.current;
      renderedRef.current = next;
      setRendered((current) =>
        current.content === next.content && current.tree === next.tree ? current : next
      );
    });
  }, [content, tree, renderImmediately]);

  useLayoutEffect(
    () => () => {
      if (frameRef.current !== undefined) {
        frameRef.current();
        frameRef.current = undefined;
      }
    },
    []
  );

  return renderImmediately ? { content, tree } : rendered;
}
