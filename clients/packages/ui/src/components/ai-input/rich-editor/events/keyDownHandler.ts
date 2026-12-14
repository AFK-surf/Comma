import type { KeyboardEvent, KeyboardEventHandler } from "react";
import { consumeWebKitImeConfirmation, isImeKeyEvent } from "../../../utils";
import { getOrderedListNewlineEdit } from "../../orderedList";
import {
  deletePlainRange,
  isSelectionAtToken,
  placeCaretAfterToken,
  placeCaretBefore,
  readRichSelectionRange,
  snapCaretPastTrailingTokenSpacer,
  stepArrowAcrossTokenSpacer,
} from "../dom/caret";
import {
  deleteAdjacentToken,
  insertTextAtSelection,
  removeTokenAndCollapseWhitespace,
} from "../dom/editing";
import { readEditorSnapshot } from "../dom/readEditor";
import { closestTokenElement, findTokenElement } from "../tokens/tokenElement";
import type { EditorEventContext } from "./editorEventContext";
import { handleMenuKeyDown } from "./menuKeyDown";

function isModifierOnlyKey(key: string) {
  return (
    key === "Shift" ||
    key === "Control" ||
    key === "Alt" ||
    key === "Meta" ||
    key === "CapsLock" ||
    key === "Fn" ||
    key === "NumLock" ||
    key === "ScrollLock"
  );
}

/**
 * The editor's keys, in precedence order: the edit menu shortcut, keys held
 * back while an IME composes, the selected token, the open menu, then Enter
 * to submit (Shift+Enter for a line break).
 */
export function createKeyDownHandler(
  context: EditorEventContext,
  onKeyDownProp: KeyboardEventHandler<HTMLDivElement> | undefined
) {
  const {
    commitEditor,
    disabled,
    editMenu: { openEditContextMenu },
    effectiveMaxLength,
    immutable,
    onSubmitRequest,
    readOnly,
    state: {
      activeMenu,
      activeTokenId,
      composingRef,
      lastCompositionEndAtRef,
      setActiveTokenId,
      suppressedKeyUpRef,
      tokenMapRef,
      triggerRangeRef,
    },
    tooltip: { hideTokenTooltip },
  } = context;

  return (event: KeyboardEvent<HTMLDivElement>) => {
    onKeyDownProp?.(event);
    if (event.defaultPrevented) return;

    if (
      !immutable &&
      (event.key === "ContextMenu" || (event.shiftKey && event.key === "F10"))
    ) {
      event.preventDefault();
      suppressedKeyUpRef.current = event.key;
      openEditContextMenu(null);
      return;
    }

    const editor = event.currentTarget;
    const isComposing = composingRef.current || isImeKeyEvent(event.nativeEvent);

    if (isComposing) {
      if (
        !immutable &&
        activeTokenId &&
        editor.ownerDocument.activeElement !== editor
      ) {
        const tokenElement = findTokenElement(editor, activeTokenId);
        setActiveTokenId(null);
        editor.focus({ preventScroll: true });
        if (tokenElement) placeCaretAfterToken(tokenElement);
      }
      if (event.key === "Enter") {
        event.preventDefault();
        suppressedKeyUpRef.current = event.key;
      }
      return;
    }

    if (disabled) {
      if (
        event.key === "Enter" ||
        event.key === " " ||
        event.key === "Delete" ||
        event.key === "Backspace"
      ) {
        event.preventDefault();
      }
      return;
    }

    if (readOnly) {
      if (event.key === "Enter") {
        event.preventDefault();
        suppressedKeyUpRef.current = event.key;
        if (!event.shiftKey) onSubmitRequest();
      } else if (
        event.key === " " ||
        event.key === "Delete" ||
        event.key === "Backspace"
      ) {
        event.preventDefault();
      }
      return;
    }

    if (activeTokenId && !isModifierOnlyKey(event.key)) {
      const tokenElement = findTokenElement(editor, activeTokenId);
      const onTokenButton =
        closestTokenElement(event.target) === tokenElement ||
        editor.ownerDocument.activeElement === tokenElement;
      if (
        !tokenElement ||
        (!onTokenButton && !isSelectionAtToken(editor, tokenElement))
      ) {
        setActiveTokenId(null);
      } else if (event.key === "Delete" || event.key === "Backspace") {
        event.preventDefault();
        suppressedKeyUpRef.current = event.key;
        editor.focus({ preventScroll: true });
        removeTokenAndCollapseWhitespace(tokenElement);
        setActiveTokenId(null);
        hideTokenTooltip(false);
        commitEditor();
        return;
      } else if (event.key === "Escape") {
        event.preventDefault();
        suppressedKeyUpRef.current = event.key;
        setActiveTokenId(null);
        hideTokenTooltip(false);
        editor.focus({ preventScroll: true });
        placeCaretAfterToken(tokenElement);
        return;
      } else if (
        (event.key === "ArrowLeft" || event.key === "ArrowRight") &&
        !event.shiftKey &&
        !event.altKey &&
        !event.metaKey &&
        !event.ctrlKey
      ) {
        event.preventDefault();
        suppressedKeyUpRef.current = event.key;
        setActiveTokenId(null);
        editor.focus({ preventScroll: true });
        if (event.key === "ArrowLeft") placeCaretBefore(tokenElement);
        else placeCaretAfterToken(tokenElement);
        context.menu.refreshMenu();
        return;
      } else if (event.key === "Tab") {
        setActiveTokenId(null);
      } else {
        setActiveTokenId(null);
        if (editor.ownerDocument.activeElement !== editor) {
          editor.focus({ preventScroll: true });
          placeCaretAfterToken(tokenElement);
        }
      }
    }

    if (
      activeMenu &&
      triggerRangeRef.current &&
      handleMenuKeyDown(event, activeMenu, context)
    ) {
      return;
    }

    if (
      (event.key === "ArrowLeft" || event.key === "ArrowRight") &&
      !event.shiftKey &&
      !event.altKey &&
      !event.metaKey &&
      !event.ctrlKey &&
      stepArrowAcrossTokenSpacer(editor, event.key)
    ) {
      event.preventDefault();
      suppressedKeyUpRef.current = event.key;
      context.menu.refreshMenu();
      return;
    }

    if (
      (event.key === "Backspace" || event.key === "Delete") &&
      deleteAdjacentToken(event.key)
    ) {
      event.preventDefault();
      suppressedKeyUpRef.current = event.key;
      hideTokenTooltip(false);
      commitEditor();
      return;
    }

    if (event.key !== "Enter") return;
    if (event.shiftKey) {
      event.preventDefault();
      suppressedKeyUpRef.current = event.key;
      snapCaretPastTrailingTokenSpacer(editor);
      const snapshot = readEditorSnapshot(editor, tokenMapRef.current);
      const selection = readRichSelectionRange(editor, tokenMapRef.current);
      const edit = selection
        ? getOrderedListNewlineEdit(
            snapshot.richValue.plainText,
            selection.start,
            selection.end
          )
        : null;
      if (edit?.kind === "continue") {
        const nextLength =
          snapshot.richValue.plainText.length -
          (selection!.end - selection!.start) +
          edit.insertText.length;
        if (effectiveMaxLength === undefined || nextLength <= effectiveMaxLength) {
          insertTextAtSelection(edit.insertText);
        } else {
          insertTextAtSelection("\n");
        }
        commitEditor();
      } else if (edit?.kind === "exit") {
        deletePlainRange(editor, tokenMapRef.current, edit.deleteStart, edit.deleteEnd);
        commitEditor(false);
      } else {
        insertTextAtSelection("\n");
        commitEditor();
      }
      return;
    }
    if (consumeWebKitImeConfirmation(lastCompositionEndAtRef)) {
      event.preventDefault();
      suppressedKeyUpRef.current = event.key;
      return;
    }

    event.preventDefault();
    suppressedKeyUpRef.current = event.key;
    onSubmitRequest();
  };
}
