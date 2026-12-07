import {
  placeCaretAfter,
  placeCaretAtStart,
  placeCaretBefore,
  placeCaretInText,
} from "./caret";

function isTokenElement(node: Node | null): node is HTMLElement {
  return node instanceof HTMLElement && Boolean(node.dataset.aiInputToken);
}

function isTokenSpacer(node: Node | null): node is HTMLElement {
  return node instanceof HTMLElement && node.dataset.aiInputTokenSpacer !== undefined;
}

function isEmptyTextNode(node: Node | null): boolean {
  return node?.nodeType === Node.TEXT_NODE && (node.textContent ?? "") === "";
}

export function consumeLeadingBoundarySpace(range: Range) {
  const container = range.startContainer;
  const offset = range.startOffset;
  if (
    container.nodeType !== Node.TEXT_NODE ||
    offset === 0 ||
    (container as Text).data[offset - 1] !== " "
  ) {
    return false;
  }

  (container as Text).deleteData(offset - 1, 1);
  range.setStart(container, offset - 1);
  range.collapse(true);
  return true;
}

export function insertTextAtSelection(text: string) {
  const selection = window.getSelection();
  if (!selection?.rangeCount) return;
  const range = selection.getRangeAt(0);
  range.deleteContents();
  const textNode = document.createTextNode(text);
  range.insertNode(textNode);
  const previous =
    textNode.previousSibling?.nodeType === Node.TEXT_NODE
      ? (textNode.previousSibling as Text)
      : null;
  const next =
    textNode.nextSibling?.nodeType === Node.TEXT_NODE
      ? (textNode.nextSibling as Text)
      : null;
  const insertionOffset = previous?.data.length ?? 0;
  const caretOffset = insertionOffset + text.length;
  const mergedText = previous ?? textNode;

  if (previous) {
    previous.appendData(textNode.data);
    textNode.remove();
  }
  if (next) {
    mergedText.appendData(next.data);
    next.remove();
  }
  placeCaretInText(mergedText, caretOffset);
}

export function deleteSelectedContents(editor: HTMLElement) {
  const selection = window.getSelection();
  if (!selection || selection.isCollapsed || selection.rangeCount === 0) return;
  const range = selection.getRangeAt(0);
  if (!editor.contains(range.startContainer) || !editor.contains(range.endContainer)) {
    return;
  }
  range.deleteContents();
  selection.removeAllRanges();
  selection.addRange(range);
}

export function deleteAdjacentToken(key: "Backspace" | "Delete") {
  const selection = window.getSelection();
  if (!selection?.isCollapsed || !selection.anchorNode) return false;
  const anchor = selection.anchorNode;
  const step = (node: Node | null) =>
    key === "Backspace" ? (node?.previousSibling ?? null) : (node?.nextSibling ?? null);
  let candidate: Node | null = null;

  const anchorElement = anchor instanceof Element ? anchor : anchor.parentElement;
  const insideSpacer = anchorElement?.closest<HTMLElement>(
    "[data-ai-input-token-spacer]"
  );

  if (insideSpacer) {
    candidate = step(insideSpacer);
  } else if (anchor.nodeType === Node.TEXT_NODE) {
    const length = anchor.textContent?.length ?? 0;
    if (key === "Backspace" && selection.anchorOffset === 0) {
      candidate = anchor.previousSibling;
    } else if (key === "Delete" && selection.anchorOffset === length) {
      candidate = anchor.nextSibling;
    }
  } else if (anchor instanceof HTMLElement) {
    const index = selection.anchorOffset + (key === "Backspace" ? -1 : 0);
    candidate = anchor.childNodes[index] ?? null;
  }

  while (isEmptyTextNode(candidate)) {
    candidate = step(candidate);
  }

  if (isTokenSpacer(candidate)) {
    candidate = step(candidate);
    while (isEmptyTextNode(candidate)) {
      candidate = step(candidate);
    }
  }

  if (!isTokenElement(candidate)) {
    return false;
  }
  removeTokenAndCollapseWhitespace(candidate);
  return true;
}

export function removeTokenAndCollapseWhitespace(tokenElement: HTMLElement) {
  const parent = tokenElement.parentNode;
  parent?.normalize();
  const rawPrevious = tokenElement.previousSibling;
  const leadingSpacer =
    isTokenSpacer(rawPrevious) && !isTokenElement(rawPrevious.previousSibling)
      ? rawPrevious
      : null;
  const previous = leadingSpacer ? leadingSpacer.previousSibling : rawPrevious;

  const rawNext = tokenElement.nextSibling;
  const trailingSpacer = isTokenSpacer(rawNext) ? rawNext : null;
  const next = trailingSpacer ? trailingSpacer.nextSibling : rawNext;

  const previousText =
    previous?.nodeType === Node.TEXT_NODE ? (previous as Text) : null;
  const nextText = next?.nodeType === Node.TEXT_NODE ? (next as Text) : null;

  tokenElement.remove();
  leadingSpacer?.remove();
  trailingSpacer?.remove();

  if (previousText && nextText) {
    if (leadingSpacer) {
      nextText.data = nextText.data.replace(/^ +/u, "");
      if (!previousText.data.endsWith(" ") && !/^[,.;:!?)]/u.test(nextText.data)) {
        previousText.appendData(" ");
      }
    } else if (previousText.data.endsWith(" ") && nextText.data.startsWith(" ")) {
      nextText.data = nextText.data.replace(/^ +/u, "");
    } else if (previousText.data.endsWith(" ") && /^[,.;:!?)]/u.test(nextText.data)) {
      previousText.data = previousText.data.replace(/ +$/u, "");
    }
    const caretOffset = previousText.data.length;
    previousText.appendData(nextText.data);
    nextText.remove();
    placeCaretInText(previousText, caretOffset);
    return;
  }

  let fallbackPrevious = previous;
  let fallbackNext = next;

  if (nextText) {
    nextText.data = nextText.data.replace(/^ +/u, "");
    if (nextText.data.length > 0) {
      placeCaretInText(nextText, 0);
      return;
    }
    fallbackNext = nextText.nextSibling;
    nextText.remove();
  }

  if (previousText) {
    if (leadingSpacer) {
      if (!previousText.data.endsWith(" ")) {
        previousText.appendData(" ");
      }
      placeCaretInText(previousText, previousText.data.length);
      return;
    }
    previousText.data = previousText.data.replace(/ +$/u, "");
    if (previousText.data.length > 0) {
      placeCaretInText(previousText, previousText.data.length);
      return;
    }
    fallbackPrevious = previousText.previousSibling;
    previousText.remove();
  }

  if (fallbackNext && fallbackNext.parentNode === parent) {
    placeCaretBefore(fallbackNext);
    return;
  }
  if (fallbackPrevious && fallbackPrevious.parentNode === parent) {
    placeCaretAfter(fallbackPrevious);
    return;
  }
  if (parent) {
    placeCaretAtStart(parent);
  }
}
