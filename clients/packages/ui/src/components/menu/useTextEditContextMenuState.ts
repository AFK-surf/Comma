import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { uiClock } from "../../clock";
import { suspendHoverCards } from "../hover-card/HoverCard";
import { getMenuPointerOffsets, type MenuPointerOffsets } from "./pointerPosition";
import {
  clearContextSelectionHighlight,
  paintContextSelectionHighlight,
  snapshotLiveTextSelection,
} from "./preserveTextSelection";

const inMenuPopover = (target: EventTarget | null) =>
  target instanceof Element && target.closest('[data-slot="menu-popover"]') !== null;

export interface UseTextEditContextMenuStateOptions {
  isEnabled: boolean;
  onOpenChange?: (open: boolean) => void;
  preserveTextSelection?: boolean;
}

export const useTextEditContextMenuState = ({
  isEnabled,
  onOpenChange,
  preserveTextSelection = false,
}: UseTextEditContextMenuStateOptions) => {
  const isOpenRef = useRef(false);
  const selectionHighlightRef = useRef<Highlight | null>(null);
  const [isOpen, setIsOpen] = useState(false);
  const [shouldRestoreFocus, setShouldRestoreFocus] = useState(false);
  const [pointerOffsets, setPointerOffsets] = useState<MenuPointerOffsets | null>(null);
  const contextPointerTargetRef = useRef<Element | null>(null);
  const contextPointerUpAtRef = useRef<number | null>(null);
  const rightPress = useRef<number | null>(null);
  const openingScroll = useRef<Event | null>(null);

  const captureLiveSelection = useCallback(() => {
    clearContextSelectionHighlight(selectionHighlightRef.current);
    selectionHighlightRef.current = preserveTextSelection
      ? paintContextSelectionHighlight(snapshotLiveTextSelection())
      : null;
  }, [preserveTextSelection]);

  const clearSelectionHighlight = useCallback(() => {
    clearContextSelectionHighlight(selectionHighlightRef.current);
    selectionHighlightRef.current = null;
  }, []);

  const handleOpenChange = useCallback(
    (open: boolean) => {
      if (isOpenRef.current === open) return false;

      if (!open) {
        const pointerUpAt = contextPointerUpAtRef.current;
        // React Aria closes a non-modal popover synchronously on ancestor
        // scroll. Ignore only that dispatch during the opening right press.
        if (openingScroll.current && openingScroll.current.eventPhase !== Event.NONE) {
          return false;
        }
        if (pointerUpAt !== null && uiClock.now() - pointerUpAt < 100) {
          return false;
        }
      }

      isOpenRef.current = open;
      if (!open) {
        setShouldRestoreFocus(true);
        clearSelectionHighlight();
      }
      setIsOpen(open);
      onOpenChange?.(open);
      return true;
    },
    [clearSelectionHighlight, onOpenChange]
  );

  useEffect(() => {
    if (isOpen && !isEnabled) {
      handleOpenChange(false);
    }
  }, [handleOpenChange, isEnabled, isOpen]);

  useEffect(() => clearSelectionHighlight, [clearSelectionHighlight]);

  useEffect(() => {
    if (!isOpen) return;
    return suspendHoverCards();
  }, [isOpen]);

  // React Aria's interact-outside dismissal ignores non-primary presses, so a
  // right click elsewhere would stack a second menu over this one. Capture
  // contextmenu at the document: with this menu open, a right click outside
  // every menu popover closes it — and the same event then travels on to open
  // whatever menu its target owns, so one gesture retargets. The click that
  // OPENS this menu can never self-dismiss here: this capture listener runs
  // before any React handler has called openAtPointer, while isOpen is still
  // false.
  useEffect(() => {
    const handleDocumentContextMenu = (event: MouseEvent) => {
      if (!isOpenRef.current) return;
      if (inMenuPopover(event.target)) return;
      handleOpenChange(false);
    };
    document.addEventListener("contextmenu", handleDocumentContextMenu, true);
    return () =>
      document.removeEventListener("contextmenu", handleDocumentContextMenu, true);
  }, [handleOpenChange]);

  useEffect(() => {
    const reset = () => {
      rightPress.current = null;
      openingScroll.current = null;
      contextPointerUpAtRef.current = null;
    };
    const handlePointerDown = (event: PointerEvent) => {
      reset();
      // A context click on another trigger can retarget this same menu.
      const contextPress = event.button === 2 || (event.button === 0 && event.ctrlKey);
      if (contextPress && !inMenuPopover(event.target)) {
        rightPress.current = event.pointerId;
      }
    };
    const handlePointerUp = (event: PointerEvent) => {
      if (event.pointerId !== rightPress.current) return;
      reset();
      const trigger = contextPointerTargetRef.current;
      if (
        isOpenRef.current &&
        event.target instanceof Node &&
        trigger?.contains(event.target)
      ) {
        contextPointerUpAtRef.current = uiClock.now();
      }
    };
    const handleBlur = () => {
      reset();
      handleOpenChange(false);
    };

    document.addEventListener("pointerdown", handlePointerDown, true);
    document.addEventListener("pointerup", handlePointerUp, true);
    document.addEventListener("pointercancel", reset, true);
    document.addEventListener("keydown", reset, true);
    window.addEventListener("wheel", reset, true);
    window.addEventListener("blur", handleBlur);
    return () => {
      document.removeEventListener("pointerdown", handlePointerDown, true);
      document.removeEventListener("pointerup", handlePointerUp, true);
      document.removeEventListener("pointercancel", reset, true);
      document.removeEventListener("keydown", reset, true);
      window.removeEventListener("wheel", reset, true);
      window.removeEventListener("blur", handleBlur);
    };
  }, [handleOpenChange]);

  // Register before React Aria installs its scroll listener in a passive
  // effect. Only the open menu needs to observe scrolling.
  useLayoutEffect(() => {
    if (!isOpen) return;
    const handleScroll = (event: Event) => {
      if (rightPress.current !== null) openingScroll.current = event;
    };
    window.addEventListener("scroll", handleScroll, true);
    return () => window.removeEventListener("scroll", handleScroll, true);
  }, [isOpen]);

  const openAtPointer = useCallback(
    (
      trigger: Element,
      clientX: number,
      clientY: number,
      pointerTarget: Element = trigger
    ) => {
      if (!isEnabled) return;
      captureLiveSelection();
      setPointerOffsets(getMenuPointerOffsets(trigger, clientX, clientY));
      contextPointerTargetRef.current = pointerTarget;
      contextPointerUpAtRef.current = null;
      openingScroll.current = null;
      handleOpenChange(true);
    },
    [captureLiveSelection, handleOpenChange, isEnabled]
  );

  const openFromKeyboard = useCallback(() => {
    if (!isEnabled) return;
    captureLiveSelection();
    setPointerOffsets(null);
    handleOpenChange(true);
  }, [captureLiveSelection, handleOpenChange, isEnabled]);

  return {
    isOpen,
    pointerOffsets,
    shouldRestoreFocus,
    setShouldRestoreFocus,
    handleOpenChange,
    openAtPointer,
    openFromKeyboard,
  };
};
