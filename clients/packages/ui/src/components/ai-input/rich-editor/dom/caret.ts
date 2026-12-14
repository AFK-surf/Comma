import type { AiInputRichTokenSegment } from "../../richText";
import { readRichValue } from "./readEditor";
import { TRAILING_LINE_BREAK_SELECTOR } from "./writeEditor";

function isTokenElement(node: Node | null): node is HTMLElement {
  return node instanceof HTMLElement && Boolean(node.dataset.aiInputToken);
}

function isTokenSpacer(node: Node | null): node is HTMLElement {
  return node instanceof HTMLElement && node.dataset.aiInputTokenSpacer !== undefined;
}

function isEmptyTextNode(node: Node | null): boolean {
  return node?.nodeType === Node.TEXT_NODE && (node.textContent ?? "") === "";
}

function previousNonEmptySibling(node: Node | null): Node | null {
  let current = node?.previousSibling ?? null;
  while (isEmptyTextNode(current)) {
    current = current?.previousSibling ?? null;
  }
  return current;
}

function nextNonEmptySibling(node: Node | null): Node | null {
  let current = node?.nextSibling ?? null;
  while (isEmptyTextNode(current)) {
    current = current?.nextSibling ?? null;
  }
  return current;
}

export function trailingTokenSpacer(tokenElement: HTMLElement): HTMLElement | null {
  const next = nextNonEmptySibling(tokenElement);
  return isTokenSpacer(next) ? next : null;
}

function collapsedCaretSiblings(editor: HTMLElement): {
  insideSpacer: HTMLElement | null;
  next: Node | null;
  prev: Node | null;
} | null {
  const selection = editor.ownerDocument.getSelection();
  if (!selection || !selection.isCollapsed || selection.rangeCount === 0) return null;
  const { anchorNode, anchorOffset } = selection;
  if (!anchorNode || !editor.contains(anchorNode)) return null;

  const anchorElement =
    anchorNode instanceof Element ? anchorNode : anchorNode.parentElement;
  const insideSpacer = anchorElement?.closest<HTMLElement>(
    "[data-ai-input-token-spacer]"
  );
  if (insideSpacer && editor.contains(insideSpacer)) {
    return {
      insideSpacer,
      prev: previousNonEmptySibling(insideSpacer),
      next: nextNonEmptySibling(insideSpacer),
    };
  }

  if (anchorNode.nodeType === Node.TEXT_NODE) {
    const length = (anchorNode.textContent ?? "").length;
    if (length === 0) {
      return {
        insideSpacer: null,
        prev: previousNonEmptySibling(anchorNode),
        next: nextNonEmptySibling(anchorNode),
      };
    }
    if (anchorOffset === 0) {
      return {
        insideSpacer: null,
        prev: previousNonEmptySibling(anchorNode),
        next: anchorNode,
      };
    }
    if (anchorOffset === length) {
      return {
        insideSpacer: null,
        prev: anchorNode,
        next: nextNonEmptySibling(anchorNode),
      };
    }
    return null;
  }

  if (!(anchorNode instanceof Element)) return null;
  let prev: Node | null =
    anchorOffset > 0 ? (anchorNode.childNodes[anchorOffset - 1] ?? null) : null;
  while (isEmptyTextNode(prev)) {
    prev = prev?.previousSibling ?? null;
  }
  let next: Node | null = anchorNode.childNodes[anchorOffset] ?? null;
  while (isEmptyTextNode(next)) {
    next = next?.nextSibling ?? null;
  }
  return { insideSpacer: null, prev, next };
}

/**
 * Keeps a collapsed caret from sitting between a token pill and its 0-width
 * trailing spacer, where typing would insert text before the spacer and push
 * the mention's space to the end of the draft.
 */
export function snapCaretPastTrailingTokenSpacer(editor: HTMLElement): boolean {
  const boundary = collapsedCaretSiblings(editor);
  if (!boundary) return false;
  if (boundary.insideSpacer && isTokenElement(boundary.prev)) {
    placeCaretAfter(boundary.insideSpacer);
    return true;
  }
  if (isTokenElement(boundary.prev) && isTokenSpacer(boundary.next)) {
    placeCaretAfter(boundary.next);
    return true;
  }
  return false;
}

/**
 * Steps plain ArrowLeft / ArrowRight cleanly across a token and its 0-width
 * trailing spacer so keyboard navigation never lands between them.
 */
export function stepArrowAcrossTokenSpacer(
  editor: HTMLElement,
  key: "ArrowLeft" | "ArrowRight"
): boolean {
  const boundary = collapsedCaretSiblings(editor);
  if (!boundary) return false;

  if (key === "ArrowRight") {
    if (boundary.insideSpacer && isTokenElement(boundary.prev)) {
      placeCaretAfter(boundary.insideSpacer);
      return true;
    }
    if (isTokenElement(boundary.prev) && isTokenSpacer(boundary.next)) {
      placeCaretAfter(boundary.next);
      return true;
    }
    if (isTokenElement(boundary.next)) {
      const spacer = trailingTokenSpacer(boundary.next);
      if (spacer) {
        placeCaretAfter(spacer);
        return true;
      }
    }
    return false;
  }

  if (boundary.insideSpacer && isTokenElement(boundary.prev)) {
    placeCaretBefore(boundary.prev);
    return true;
  }
  if (isTokenElement(boundary.prev) && isTokenSpacer(boundary.next)) {
    placeCaretBefore(boundary.prev);
    return true;
  }
  if (isTokenSpacer(boundary.prev)) {
    const beforeSpacer = previousNonEmptySibling(boundary.prev);
    if (isTokenElement(beforeSpacer)) {
      placeCaretBefore(beforeSpacer);
      return true;
    }
  }
  return false;
}

export function selectAllEditorContents(editor: HTMLElement) {
  const selection = window.getSelection();
  if (!selection) return;
  const range = document.createRange();
  const trailingBreak =
    editor.lastChild instanceof HTMLElement &&
    editor.lastChild.dataset.aiInputTrailingBreak !== undefined
      ? editor.lastChild
      : null;
  if (trailingBreak) {
    range.setStart(editor, 0);
    range.setEndBefore(trailingBreak);
  } else {
    range.selectNodeContents(editor);
  }
  selection.removeAllRanges();
  selection.addRange(range);
}

export function placeSelectionAtPoint(editor: HTMLElement, x: number, y: number) {
  const caretDocument = document as Document & {
    caretPositionFromPoint?: (
      x: number,
      y: number
    ) => { offsetNode: Node; offset: number } | null;
    caretRangeFromPoint?: (x: number, y: number) => Range | null;
  };
  const position = caretDocument.caretPositionFromPoint?.(x, y);
  let range: Range | null = null;

  if (position) {
    range = document.createRange();
    range.setStart(position.offsetNode, position.offset);
    range.collapse(true);
  } else {
    range = caretDocument.caretRangeFromPoint?.(x, y) ?? null;
  }

  if (!range || !editor.contains(range.startContainer)) {
    const selection = window.getSelection();
    const currentRange = selection?.rangeCount ? selection.getRangeAt(0) : null;
    if (
      !currentRange ||
      !editor.contains(currentRange.startContainer) ||
      !editor.contains(currentRange.endContainer)
    ) {
      placeCaretAtEnd(editor);
    }
    return;
  }

  const startElement =
    range.startContainer instanceof Element
      ? range.startContainer
      : range.startContainer.parentElement;
  const token = startElement?.closest<HTMLElement>("[data-ai-input-token]");
  if (token && editor.contains(token)) {
    const bounds = token.getBoundingClientRect();
    const tokenBoundary = document.createRange();
    if (x < bounds.left + bounds.width / 2) tokenBoundary.setStartBefore(token);
    else tokenBoundary.setStartAfter(trailingTokenSpacer(token) ?? token);
    tokenBoundary.collapse(true);
    range = tokenBoundary;
  }

  const selection = window.getSelection();
  if (!selection) return;
  selection.removeAllRanges();
  selection.addRange(range);
  snapCaretPastTrailingTokenSpacer(editor);
}

export function placeCaretBefore(node: Node) {
  const selection = window.getSelection();
  if (!selection) return;
  const range = document.createRange();
  range.setStartBefore(node);
  range.collapse(true);
  selection.removeAllRanges();
  selection.addRange(range);
}

export function placeCaretAfter(node: Node) {
  const selection = window.getSelection();
  if (!selection) return;
  const range = document.createRange();
  range.setStartAfter(node);
  range.collapse(true);
  selection.removeAllRanges();
  selection.addRange(range);
}

export function placeCaretAfterToken(tokenElement: HTMLElement) {
  placeCaretAfter(trailingTokenSpacer(tokenElement) ?? tokenElement);
}

export function isSelectionAtToken(
  editor: HTMLElement,
  tokenElement: HTMLElement
): boolean {
  if (editor.ownerDocument.activeElement === tokenElement) return true;
  const selection = editor.ownerDocument.getSelection();
  if (!selection || selection.rangeCount === 0 || !selection.isCollapsed) {
    return false;
  }
  const { anchorNode, anchorOffset } = selection;
  if (!anchorNode || !editor.contains(anchorNode)) return false;

  const boundary = editor.ownerDocument.createRange();
  boundary.setStartAfter(trailingTokenSpacer(tokenElement) ?? tokenElement);
  boundary.collapse(true);
  return (
    boundary.startContainer === anchorNode && boundary.startOffset === anchorOffset
  );
}

export function placeCaretAtStart(node: Node) {
  const selection = node.ownerDocument?.getSelection() ?? window.getSelection();
  if (!selection) return;
  const range = (node.ownerDocument ?? document).createRange();
  range.setStart(node, 0);
  range.collapse(true);
  selection.removeAllRanges();
  selection.addRange(range);
}

export function placeCaretAtEnd(editor: HTMLElement) {
  const selection = window.getSelection();
  if (!selection) return;
  const range = document.createRange();
  const trailingBreak =
    editor.lastChild instanceof HTMLElement &&
    editor.lastChild.dataset.aiInputTrailingBreak !== undefined
      ? editor.lastChild
      : null;
  if (trailingBreak) {
    range.setStartBefore(trailingBreak);
    range.collapse(true);
  } else {
    range.selectNodeContents(editor);
    range.collapse(false);
  }
  selection.removeAllRanges();
  selection.addRange(range);
}

export function revealTrailingCaret(
  editor: HTMLElement,
  tokenMap: Map<string, AiInputRichTokenSegment>
) {
  const trailingBreak = editor.querySelector<HTMLElement>(TRAILING_LINE_BREAK_SELECTOR);
  const selection = window.getSelection();
  if (
    !trailingBreak ||
    !selection?.isCollapsed ||
    selection.rangeCount === 0 ||
    !editor.contains(selection.anchorNode)
  ) {
    return;
  }

  const activeRange = selection.getRangeAt(0);
  const trailingBreakBoundary = document.createRange();
  trailingBreakBoundary.setStartBefore(trailingBreak);
  trailingBreakBoundary.collapse(true);
  if (
    activeRange.compareBoundaryPoints(Range.START_TO_START, trailingBreakBoundary) > 0
  ) {
    return;
  }

  const remainingRange = document.createRange();
  remainingRange.setStart(activeRange.endContainer, activeRange.endOffset);
  remainingRange.setEndBefore(trailingBreak);
  const remainingValue = readRichValue(remainingRange.cloneContents(), tokenMap);
  if (remainingValue.plainText.length > 0 || remainingValue.tokens.length > 0) return;

  editor.scrollTop = editor.scrollHeight;
}

export function placeCaretInText(text: Text, offset: number) {
  const selection = window.getSelection();
  if (!selection) return;
  const range = document.createRange();
  range.setStart(text, offset);
  range.collapse(true);
  selection.removeAllRanges();
  selection.addRange(range);
}

function nodePlainTextLength(
  node: Node,
  tokenMap: Map<string, AiInputRichTokenSegment>
): number {
  if (node.nodeType === Node.TEXT_NODE) {
    return (node.textContent ?? "").length;
  }
  if (!(node instanceof HTMLElement)) return 0;
  const tokenId = node.dataset.aiInputToken;
  if (tokenId) {
    return tokenMap.get(tokenId)?.plainText.length ?? 0;
  }
  if (node.dataset.aiInputTokenSpacer !== undefined) return 1;
  if (node.dataset.aiInputTrailingBreak !== undefined) return 0;
  if (node.tagName === "BR") return 1;
  let total =
    node !== node.parentElement?.firstChild && /^(DIV|P)$/u.test(node.tagName) ? 1 : 0;
  node.childNodes.forEach((child) => {
    total += nodePlainTextLength(child, tokenMap);
  });
  return total;
}

function boundaryPlainOffset(
  editor: HTMLElement,
  container: Node,
  offset: number,
  tokenMap: Map<string, AiInputRichTokenSegment>,
  snapTokenEnd: boolean
): number {
  const startElement =
    container instanceof Element ? container : container.parentElement;
  const insideToken = startElement?.closest<HTMLElement>(
    "[data-ai-input-token], [data-ai-input-token-spacer]"
  );
  let targetContainer = container;
  let targetOffset = offset;
  if (insideToken && editor.contains(insideToken) && insideToken.parentNode) {
    const siblings = Array.from(insideToken.parentNode.childNodes);
    const index = siblings.indexOf(insideToken);
    targetContainer = insideToken.parentNode;
    targetOffset = snapTokenEnd ? index + 1 : index;
  }

  let total = 0;
  let found = false;

  const walk = (node: Node) => {
    if (found) return;
    if (node === targetContainer) {
      if (node.nodeType === Node.TEXT_NODE) {
        total += Math.min(targetOffset, (node.textContent ?? "").length);
        found = true;
        return;
      }
      if (
        node instanceof HTMLElement &&
        node !== editor &&
        node !== node.parentElement?.firstChild &&
        /^(DIV|P)$/u.test(node.tagName)
      ) {
        total += 1;
      }
      const limit = Math.min(targetOffset, node.childNodes.length);
      for (let i = 0; i < limit; i += 1) {
        total += nodePlainTextLength(node.childNodes[i]!, tokenMap);
      }
      found = true;
      return;
    }

    if (node.nodeType === Node.TEXT_NODE) {
      total += (node.textContent ?? "").length;
      return;
    }
    if (!(node instanceof HTMLElement)) return;
    const tokenId = node.dataset.aiInputToken;
    if (tokenId) {
      total += tokenMap.get(tokenId)?.plainText.length ?? 0;
      return;
    }
    if (node.dataset.aiInputTokenSpacer !== undefined) {
      total += 1;
      return;
    }
    if (node.dataset.aiInputTrailingBreak !== undefined) return;
    if (node.tagName === "BR") {
      total += 1;
      return;
    }
    if (
      node !== editor &&
      node !== node.parentElement?.firstChild &&
      /^(DIV|P)$/u.test(node.tagName)
    ) {
      total += 1;
    }
    for (let i = 0; i < node.childNodes.length; i += 1) {
      walk(node.childNodes[i]!);
      if (found) return;
    }
  };

  walk(editor);
  return total;
}

/**
 * Reads the current selection inside `editor` as offsets in `richValue.plainText`.
 * Any boundary inside a token pill snaps cleanly to the token boundary so edits
 * never split a mention or skill token's raw markdown.
 */
export function readRichSelectionRange(
  editor: HTMLElement,
  tokenMap: Map<string, AiInputRichTokenSegment>
): { start: number; end: number } | null {
  const selection = editor.ownerDocument.getSelection();
  if (!selection || selection.rangeCount === 0) return null;
  const range = selection.getRangeAt(0);
  if (!editor.contains(range.startContainer) || !editor.contains(range.endContainer)) {
    return null;
  }
  const start = boundaryPlainOffset(
    editor,
    range.startContainer,
    range.startOffset,
    tokenMap,
    false
  );
  const end = range.collapsed
    ? start
    : boundaryPlainOffset(editor, range.endContainer, range.endOffset, tokenMap, true);
  return { start: Math.min(start, end), end: Math.max(start, end) };
}

/**
 * Resolves `targetOffset` in `richValue.plainText` coordinates to a collapsed DOM
 * boundary inside `editor`, stepping cleanly past token pills and token spacers.
 */
export function resolvePlainOffsetToBoundary(
  editor: HTMLElement,
  tokenMap: Map<string, AiInputRichTokenSegment>,
  targetOffset: number
): Range {
  const doc = editor.ownerDocument;
  let remaining = Math.max(0, targetOffset);
  let resolved: Range | null = null;

  const setBoundary = (container: Node, offset: number) => {
    const range = doc.createRange();
    range.setStart(container, offset);
    range.collapse(true);
    resolved = range;
  };

  const setAfter = (node: Node) => {
    const range = doc.createRange();
    range.setStartAfter(node);
    range.collapse(true);
    resolved = range;
  };

  const setBefore = (node: Node) => {
    const range = doc.createRange();
    range.setStartBefore(node);
    range.collapse(true);
    resolved = range;
  };

  const walk = (node: Node) => {
    if (resolved) return;
    if (node.nodeType === Node.TEXT_NODE) {
      const length = (node.textContent ?? "").length;
      if (remaining <= length) {
        setBoundary(node, remaining);
        return;
      }
      remaining -= length;
      return;
    }
    if (!(node instanceof HTMLElement)) return;
    const tokenId = node.dataset.aiInputToken;
    if (tokenId) {
      const length = tokenMap.get(tokenId)?.plainText.length ?? 0;
      if (remaining === 0) {
        setBefore(node);
        return;
      }
      if (remaining <= length) {
        setAfter(trailingTokenSpacer(node) ?? node);
        return;
      }
      remaining -= length;
      return;
    }
    if (node.dataset.aiInputTokenSpacer !== undefined) {
      if (remaining === 0) {
        setBefore(node);
        return;
      }
      if (remaining <= 1) {
        setAfter(node);
        return;
      }
      remaining -= 1;
      return;
    }
    if (node.dataset.aiInputTrailingBreak !== undefined) return;
    if (node.tagName === "BR") {
      if (remaining === 0) {
        setBefore(node);
        return;
      }
      remaining -= 1;
      if (remaining === 0) {
        setAfter(node);
      }
      return;
    }
    if (
      node !== editor &&
      node !== node.parentElement?.firstChild &&
      /^(DIV|P)$/u.test(node.tagName)
    ) {
      if (remaining === 0) {
        setBefore(node);
        return;
      }
      remaining -= 1;
    }
    for (let i = 0; i < node.childNodes.length; i += 1) {
      walk(node.childNodes[i]!);
      if (resolved) return;
    }
  };

  walk(editor);
  if (resolved) return resolved;

  const fallback = doc.createRange();
  const trailingBreak =
    editor.lastChild instanceof HTMLElement &&
    editor.lastChild.dataset.aiInputTrailingBreak !== undefined
      ? editor.lastChild
      : null;
  if (trailingBreak) {
    fallback.setStartBefore(trailingBreak);
    fallback.collapse(true);
  } else {
    fallback.selectNodeContents(editor);
    fallback.collapse(false);
  }
  return fallback;
}

/**
 * Places the DOM caret at `targetOffset` in `richValue.plainText` coordinates,
 * stepping cleanly past token pills and token spacers.
 */
export function placeRichCaretAtPlainOffset(
  editor: HTMLElement,
  tokenMap: Map<string, AiInputRichTokenSegment>,
  targetOffset: number
) {
  const selection = editor.ownerDocument.getSelection();
  if (!selection) return;
  const range = resolvePlainOffsetToBoundary(editor, tokenMap, targetOffset);
  selection.removeAllRanges();
  selection.addRange(range);
}

/**
 * Deletes the `[start, end)` plain-text range from `editor` and collapses the
 * selection to `start`.
 */
export function deletePlainRange(
  editor: HTMLElement,
  tokenMap: Map<string, AiInputRichTokenSegment>,
  start: number,
  end: number
) {
  const selection = editor.ownerDocument.getSelection();
  if (!selection) return;
  const from = Math.max(0, Math.min(start, end));
  const to = Math.max(from, end);
  const startBoundary = resolvePlainOffsetToBoundary(editor, tokenMap, from);
  const endBoundary =
    to === from ? startBoundary : resolvePlainOffsetToBoundary(editor, tokenMap, to);
  const range = editor.ownerDocument.createRange();
  range.setStart(startBoundary.startContainer, startBoundary.startOffset);
  range.setEnd(endBoundary.startContainer, endBoundary.startOffset);
  range.deleteContents();
  range.collapse(true);
  selection.removeAllRanges();
  selection.addRange(range);
}
