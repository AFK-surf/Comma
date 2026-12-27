import {
  createContext,
  forwardRef,
  Fragment,
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ForwardedRef,
  type ReactNode,
  type RefObject,
} from "react";
import { mergeRefs, useInteractOutside } from "react-aria";
import type {
  MenuItemProps as AriaMenuItemProps,
  MenuProps as AriaMenuProps,
  MenuTriggerProps as AriaMenuTriggerProps,
  SubmenuTriggerProps as AriaSubmenuTriggerProps,
  PopoverProps as AriaPopoverProps,
  SeparatorProps as AriaSeparatorProps,
} from "react-aria-components";
import {
  Menu as AriaMenu,
  MenuItem as AriaMenuItem,
  MenuTrigger as AriaMenuTrigger,
  OverlayTriggerStateContext,
  PopoverContext,
  useSlottedContext,
  RootMenuTriggerStateContext,
  SubmenuTrigger as AriaSubmenuTrigger,
  Popover as AriaPopover,
  Separator as AriaSeparator,
  Text as AriaText,
} from "react-aria-components";
import { uiClock, type CancelUiTimer } from "../../clock";
import { borderWidth, motionDuration, spacing, typeScale } from "../../tokens";
import { CheckboxBase } from "../checkbox/CheckboxBase";
import { CheckLargeIcon } from "../icons";
import {
  SelectionAlignedRevealIndicator,
  useSelectionAlignedPopover,
} from "../dropdown/select-primitives";
import { ScrollArea, type ScrollAreaMetrics } from "../scroll-area";
import {
  clearContextSelectionHighlight,
  paintContextSelectionHighlight,
} from "./preserveTextSelection";
import {
  SUBMENU_SAFE_AREA_MANAGED,
  createMenuSafeAreaController,
  type MenuSafeAreaController,
} from "./submenuSafeArea";
import { themeScopedProps, useThemeScopeAttributes } from "../theme-scope";
import { cx, definedProps } from "../utils";
import {
  menuClasses,
  menuEmbeddedClasses,
  menuItemClasses,
  menuPopoverClasses,
  menuPopoverEnteringClasses,
  menuPopoverExitingClasses,
  menuPopoverFadeClasses,
  menuPopoverFadeEnteringClasses,
  menuPopoverFadeExitingClasses,
  menuPopoverInPlaceExitingClasses,
  menuPopoverStaticClasses,
  menuPopoverStaticExitingClasses,
  menuSeparatorClasses,
  menuSurfaceClasses,
} from "./styles";

export interface MenuProps<T extends object = object> extends Omit<
  AriaMenuProps<T>,
  "className"
> {
  className?: string;
  variant?: "embedded" | "surface";
}

export type MenuItemTone = "default" | "destructive";
export type MenuItemAppearance = "default" | "sidebar";

export interface MenuItemProps<T extends object = object> extends Omit<
  AriaMenuItemProps<T>,
  "children" | "className"
> {
  activeClassName?: string;
  appearance?: MenuItemAppearance;
  children?: ReactNode;
  contentClassName?: string;
  icon?: ReactNode;
  gutter?: "default" | "none";
  layout?: "row" | "tile";
  /**
   * A short note after the label on the same line, such as "Offline" or the
   * account that serves a model. Assistive tech reads it as the row's
   * description, not as part of its name.
   */
  note?: ReactNode;
  /** Marks a non-selectable row (such as a submenu trigger whose chosen value lives inside it) as checked. */
  selected?: boolean;
  /**
   * How a selectable row shows its state: a checkbox for multi-select filters,
   * or a plain checkmark (Central checkmark-1) for single-select pickers, where
   * exactly one row is ever marked and the others keep the slot empty.
   */
  selectionIndicator?: "checkbox" | "check";
  shortcut?: ReactNode;
  tone?: MenuItemTone;
  className?: string;
}

/** Standard height of one row-layout menu item, in px. */
export const menuSelectionRowHeight = typeScale.textSm.lineHeight + spacing.sm * 2;

export interface MenuPopoverSelectionAlignment {
  /** Rows the menu renders, in order, mirroring their `separatorBefore` flags. */
  items: ReadonlyArray<{ separatorBefore?: boolean }>;
  /** Height of one menu row in px; defaults to `menuSelectionRowHeight`. */
  rowHeight?: number;
  /** Index of the checked row that opens over the trigger. */
  selectedIndex: number;
  size?: "xs" | "sm" | "md";
  /** The trigger element the checked row's center aligns over. */
  triggerRef: RefObject<HTMLElement | null>;
}

export interface MenuPopoverProps extends Omit<AriaPopoverProps, "className"> {
  /** Root menus move from their anchor. Submenus fade. In-place surfaces fade only on exit. */
  animation?: "anchor" | "auto" | "fade" | "in-place" | "none";
  className?: string;
  closeSubmenusOnPointerLeave?: boolean;
  /** Preserve outside-pointer dismissal for a controlled root non-modal popover. */
  dismissControlledNonModalOnInteractOutside?: boolean;
  /**
   * macOS-pop-up positioning for single-selection menus: the checked row opens
   * over the trigger and the position follows the selection on every open.
   * Near the viewport bottom the menu clamps and reveals clipped rows when the
   * pointer reaches the bottom chevron. Pass plain-node children (typically a
   * `<Menu variant="embedded">`); the popover renders the menu surface itself.
   */
  selectionAlign?: MenuPopoverSelectionAlignment;
}

export interface MenuSeparatorProps extends Omit<AriaSeparatorProps, "className"> {
  className?: string;
}

export type MenuTriggerProps = AriaMenuTriggerProps;
export type SubmenuTriggerProps = AriaSubmenuTriggerProps;

export const Menu = <T extends object = object>({
  className,
  variant = "surface",
  ...props
}: MenuProps<T>) => (
  <AriaMenu<T>
    {...props}
    className={cx(
      variant === "embedded"
        ? menuEmbeddedClasses
        : cx("comma-menu-surface", menuClasses),
      className
    )}
    data-slot="menu"
    data-variant={variant}
  />
);

export const MenuItem = <T extends object = object>({
  activeClassName,
  appearance = "default",
  children,
  className,
  contentClassName,
  gutter = "default",
  icon,
  layout = "row",
  note,
  selected,
  selectionIndicator,
  shortcut,
  textValue,
  tone = "default",
  ...props
}: MenuItemProps<T>) => {
  const resolvedTextValue =
    textValue ?? (typeof children === "string" ? children : undefined);

  return (
    <AriaMenuItem<T>
      {...props}
      {...definedProps({ textValue: resolvedTextValue })}
      className={(state) =>
        cx(
          menuItemClasses.root,
          gutter === "default" && menuItemClasses.gutter,
          className,
          // A row with a note says why it is unavailable ("Offline"): that note stays readable
          // while the rest of the row dims.
          state.isDisabled &&
            (layout === "row" && note ? "cursor-not-allowed" : menuItemClasses.disabled)
        )
      }
      data-checked={selected ? "true" : undefined}
      data-slot="menu-item"
      data-appearance={appearance}
      data-tone={tone}
    >
      {(state) => {
        const isSelected = selected ?? state.isSelected;
        const isActive =
          !state.isDisabled &&
          (state.isPressed ||
            state.isOpen ||
            (state.isFocused && (state.isHovered || state.isFocusVisible)));

        return (
          <div
            className={cx(
              menuItemClasses.content,
              layout === "row" ? menuItemClasses.row : menuItemClasses.tile,
              appearance === "sidebar" && menuItemClasses.sidebar,
              contentClassName,
              tone === "destructive" && menuItemClasses.destructive,
              state.isDisabled ? "cursor-not-allowed" : menuItemClasses.interactive,
              isActive &&
                (layout === "row" || !state.isSelected) &&
                (tone === "destructive"
                  ? menuItemClasses.activeDestructive
                  : (activeClassName ??
                    (appearance === "sidebar"
                      ? menuItemClasses.activeSidebar
                      : menuItemClasses.active))),
              layout === "tile" && state.isSelected && menuItemClasses.tileSelected,
              state.isFocusVisible &&
                (layout === "row"
                  ? menuItemClasses.focused
                  : menuItemClasses.tileFocused)
            )}
            data-slot="menu-item-content"
          >
            <span
              className={cx(
                layout === "row"
                  ? menuItemClasses.leading
                  : menuItemClasses.leadingTile,
                state.isDisabled && layout === "row" && !!note && menuItemClasses.dimmed
              )}
              data-slot="menu-item-leading"
            >
              {selectionIndicator === "checkbox" ? (
                <span aria-hidden data-slot="menu-item-selection-indicator">
                  <CheckboxBase
                    className={cx(
                      !state.isSelected &&
                        !state.isHovered &&
                        !state.isFocusVisible &&
                        "opacity-0"
                    )}
                    isSelected={state.isSelected}
                    size="sm"
                  />
                </span>
              ) : null}
              {selectionIndicator === "check" ? (
                <span
                  aria-hidden
                  className={cx(menuItemClasses.icon, !isSelected && "invisible")}
                  data-slot="menu-item-selection-indicator"
                >
                  <CheckLargeIcon />
                </span>
              ) : null}
              {icon && (
                <span
                  aria-hidden
                  className={cx(
                    layout === "row" ? menuItemClasses.icon : menuItemClasses.iconTile,
                    appearance === "sidebar"
                      ? menuItemClasses.iconSidebar
                      : tone !== "destructive" &&
                          state.isHovered &&
                          layout === "row" &&
                          menuItemClasses.iconHovered
                  )}
                  data-slot="menu-item-icon"
                >
                  {icon}
                </span>
              )}
              {note ? (
                // With a note, the label alone names the row.
                <AriaText
                  className={
                    layout === "row" ? menuItemClasses.label : menuItemClasses.labelTile
                  }
                  data-slot="menu-item-label"
                  slot="label"
                >
                  {children}
                </AriaText>
              ) : (
                <span
                  className={cx(
                    layout === "row" ? menuItemClasses.label : menuItemClasses.labelTile
                  )}
                  data-slot="menu-item-label"
                >
                  {children}
                </span>
              )}
            </span>
            {note ? (
              <AriaText
                className={menuItemClasses.shortcut}
                data-slot="menu-item-note"
                slot="description"
              >
                {note}
              </AriaText>
            ) : null}
            {shortcut && (
              <span
                aria-hidden
                className={cx(
                  menuItemClasses.shortcut,
                  state.isDisabled &&
                    layout === "row" &&
                    !!note &&
                    menuItemClasses.dimmed
                )}
                data-slot="menu-item-shortcut"
              >
                {shortcut}
              </span>
            )}
          </div>
        );
      }}
    </AriaMenuItem>
  );
};

export const MenuSeparator = ({ className, ...props }: MenuSeparatorProps) => (
  <AriaSeparator
    {...props}
    className={cx(menuSeparatorClasses, className)}
    data-slot="menu-separator"
  />
);

export const MenuTrigger = AriaMenuTrigger;
export const SubmenuTrigger = AriaSubmenuTrigger;

interface MenuPopoverGroup {
  popovers: Set<HTMLElement>;
  rootPopover: HTMLElement | null;
  safeAreaControllers: Set<MenuSafeAreaController>;
  onSafeAreaReleaseOutside: ((point: { x: number; y: number }) => void) | null;
}

const MenuPopoverGroupContext = createContext<MenuPopoverGroup | null>(null);
const ParentMenuSafeAreaContext = createContext<MenuSafeAreaController | null>(null);

function findExpandedSubmenuTrigger(popover: HTMLElement) {
  const labelledBy = popover.getAttribute("aria-labelledby");
  if (!labelledBy) return null;

  for (const id of labelledBy.split(/\s+/)) {
    const candidate = popover.ownerDocument.getElementById(id);
    if (
      candidate instanceof HTMLElement &&
      candidate.isConnected &&
      candidate.getAttribute("role") === "menuitem" &&
      candidate.getAttribute("aria-expanded") === "true"
    ) {
      return candidate;
    }
  }

  return null;
}

function preserveSubmenuTriggerFocus(
  popover: HTMLElement,
  key: string,
  group: MenuPopoverGroup | null
) {
  const ownerWindow = popover.ownerDocument.defaultView;
  const rootPopover = group?.rootPopover;
  if (!group || !ownerWindow || !rootPopover?.isConnected) return;

  const direction = ownerWindow.getComputedStyle(popover).direction;
  const directionalCloseKey = direction === "rtl" ? "ArrowRight" : "ArrowLeft";
  if (key !== "Escape" && key !== directionalCloseKey) return;

  const trigger = findExpandedSubmenuTrigger(popover);
  const triggerBelongsToGroup =
    trigger &&
    [...group.popovers].some((groupPopover) => groupPopover.contains(trigger));
  if (!trigger || !triggerBelongsToGroup) return;

  // An animation-free overlay can unmount after React Aria's synchronous focus
  // return and leave the document body focused. Reassert only that lost-focus case.
  uiClock.frame(() => {
    const activeElement = popover.ownerDocument.activeElement;
    const focusWasLost =
      activeElement == null ||
      activeElement === popover.ownerDocument.body ||
      !activeElement.isConnected;

    if (
      rootPopover.isConnected &&
      trigger.isConnected &&
      trigger.getAttribute("aria-expanded") !== "true" &&
      focusWasLost
    ) {
      trigger.focus({ preventScroll: true });
    }
  }, ownerWindow);
}

function useMenuPopoverRef(
  group: MenuPopoverGroup | null,
  forwardedRef: ForwardedRef<HTMLDivElement>,
  isGroupRoot: boolean,
  onKeyDownCapture: (event: KeyboardEvent) => void
) {
  const registeredPopoverRef = useRef<HTMLDivElement | null>(null);
  const registerPopover = useCallback(
    (popover: HTMLDivElement | null) => {
      const previousPopover = registeredPopoverRef.current;
      if (previousPopover) {
        previousPopover.removeEventListener("keydown", onKeyDownCapture, true);
        group?.popovers.delete(previousPopover);
        if (group?.rootPopover === previousPopover) {
          group.rootPopover = null;
        }
      }

      registeredPopoverRef.current = popover;
      if (popover) {
        popover.addEventListener("keydown", onKeyDownCapture, true);
        group?.popovers.add(popover);
        if (group && isGroupRoot) {
          group.rootPopover = popover;
        }
      }
    },
    [group, isGroupRoot, onKeyDownCapture]
  );

  return useMemo(
    () => mergeRefs(forwardedRef, registerPopover),
    [forwardedRef, registerPopover]
  );
}

function useCloseSubmenusOnPointerLeave(isEnabled: boolean, group: MenuPopoverGroup) {
  const rootMenuState = useContext(RootMenuTriggerStateContext);
  const rootMenuStateRef = useRef(rootMenuState);
  const isRootMenuOpen = rootMenuState?.isOpen ?? false;
  rootMenuStateRef.current = rootMenuState;

  useEffect(() => {
    if (!isEnabled || !isRootMenuOpen) {
      return;
    }

    let closeTimeout: CancelUiTimer | undefined;
    let pointerPosition: { x: number; y: number } | undefined;

    const cancelClose = () => {
      if (closeTimeout) {
        closeTimeout();
        closeTimeout = undefined;
      }
    };
    const isInsideGroup = (target: EventTarget | null) => {
      if (!(target instanceof Node)) {
        return false;
      }

      for (const popover of group.popovers) {
        if (popover.contains(target)) {
          return true;
        }
      }

      return false;
    };
    const closeOpenSubmenu = () => {
      closeTimeout = undefined;

      if (pointerPosition && typeof document.elementFromPoint === "function") {
        const pointerTarget = document.elementFromPoint(
          pointerPosition.x,
          pointerPosition.y
        );
        if (isInsideGroup(pointerTarget)) {
          return;
        }
      }

      const state = rootMenuStateRef.current;
      const openSubmenuKey = state?.expandedKeysStack[0];
      if (state && openSubmenuKey != null) {
        const activeElement = document.activeElement;
        const openSubmenuTrigger = group.rootPopover?.querySelector<HTMLElement>(
          '[role="menuitem"][aria-expanded="true"]'
        );
        const shouldRestoreFocus =
          activeElement instanceof HTMLElement &&
          isInsideGroup(activeElement) &&
          !group.rootPopover?.contains(activeElement);

        state.closeSubmenu(openSubmenuKey, 0);
        if (shouldRestoreFocus) {
          openSubmenuTrigger?.focus({ preventScroll: true });
        }
      }
    };
    const scheduleCloseAt = (point: { x: number; y: number }) => {
      pointerPosition = point;
      cancelClose();
      closeTimeout = uiClock.after(motionDuration.submenuCloseDelay, closeOpenSubmenu);
    };
    const handlePointerOver = (event: PointerEvent) => {
      if (event.pointerType === "mouse" && isInsideGroup(event.target)) {
        cancelClose();
      }
    };
    const handlePointerOut = (event: PointerEvent) => {
      if (
        event.pointerType !== "mouse" ||
        !isInsideGroup(event.target) ||
        isInsideGroup(event.relatedTarget)
      ) {
        return;
      }

      const point = { x: event.clientX, y: event.clientY };
      for (const controller of group.safeAreaControllers) {
        if (controller.holdAcrossGap(point)) {
          cancelClose();
          return;
        }
      }

      scheduleCloseAt(point);
    };

    group.onSafeAreaReleaseOutside = scheduleCloseAt;
    document.addEventListener("pointerover", handlePointerOver, true);
    document.addEventListener("pointerout", handlePointerOut, true);

    return () => {
      if (group.onSafeAreaReleaseOutside === scheduleCloseAt) {
        group.onSafeAreaReleaseOutside = null;
      }
      cancelClose();
      document.removeEventListener("pointerover", handlePointerOver, true);
      document.removeEventListener("pointerout", handlePointerOut, true);
    };
  }, [group, isEnabled, isRootMenuOpen]);
}

/**
 * A modal menu makes the rest of the page inert while it is open, and Chromium is slow with a text selection, even a
 * caret, inside inert content: every focus change, as the pointer moves from row to row, takes time in proportion to
 * the inert content around the selection (measured 9 ms per row with a 1,300-line diff in the Changes tab, 27 ms with
 * 5,000; nothing without the selection). So the menu holds the page's selection aside while it is open: a range stays
 * painted as a highlight, and the selection comes back once the menu has closed, unless another was made meanwhile.
 * It is taken in a layout effect, before the popover's effects make the page inert and move focus into the menu, and
 * given back in an effect's cleanup, which React runs after the popover's own have lifted `inert`.
 */
function useSelectionAsideWhileOpen(
  isOpen: boolean,
  isNonModal: boolean | undefined,
  popoverRef: RefObject<HTMLElement | null>
) {
  const aside = useRef<{ ranges: Range[]; highlight: Highlight | null } | null>(null);
  useLayoutEffect(() => {
    if (!isOpen || isNonModal) return;
    const selection = window.getSelection();
    if (!selection || selection.rangeCount === 0) return;
    const popover = popoverRef.current;
    const ranges: Range[] = [];
    for (let index = 0; index < selection.rangeCount; index += 1) {
      const range = selection.getRangeAt(index);
      if (!popover?.contains(range.commonAncestorContainer)) {
        ranges.push(range.cloneRange());
      }
    }
    if (ranges.length === 0) return;
    aside.current = {
      ranges,
      highlight: paintContextSelectionHighlight(
        ranges.filter((range) => !range.collapsed)
      ),
    };
    selection.removeAllRanges();
  }, [isNonModal, isOpen, popoverRef]);
  useEffect(() => {
    if (!isOpen) return;
    return () => {
      const held = aside.current;
      aside.current = null;
      if (!held) return;
      clearContextSelectionHighlight(held.highlight);
      const selection = window.getSelection();
      if (!selection || selection.rangeCount > 0) return;
      for (const range of held.ranges) {
        if (range.startContainer.isConnected && range.endContainer.isConnected) {
          selection.addRange(range);
        }
      }
    };
  }, [isOpen]);
}

/**
 * A MenuTrigger opens its menu as the mouse button goes down, and React Aria
 * chooses the row the button is released over, so one press can drag to a
 * choice. A menu that lies over its trigger (a selection-aligned one, or one
 * too tall for the room around it) is under the pointer when a plain click
 * releases, and the click would choose that row and close the menu. Released
 * over the trigger, the press that opened the menu only opens it, as a macOS
 * pop-up button's does; dragged off the trigger onto a row, it chooses that row.
 *
 * This relies on how react-aria's `useMenuItem` chooses on release: its
 * `onPressUp` calls `click()` on a row that a mouse button is released over
 * when the press did not start on that row, and the row's `onClick` performs
 * the action and closes the menu. That synthetic click is what is stopped
 * here. The "a click opens a menu over its button" browser test in
 * `menu-interactions.chromium.test.tsx` fails if a React Aria upgrade changes it.
 */
function useOpeningClickKeepsMenuOpen(
  isOpen: boolean,
  popoverRef: RefObject<HTMLElement | null>,
  triggerRef: RefObject<Element | null> | null | undefined
) {
  useEffect(() => {
    const popover = popoverRef.current;
    const trigger = triggerRef?.current;
    if (!isOpen || !popover || !trigger) return;
    const document = popover.ownerDocument;
    const window = document.defaultView;
    // The first release after the menu opens ends the press that opened it,
    // unless another press starts first (the menu opened from the keyboard).
    let opening = true;
    let releasingOverTrigger = false;
    const press = () => {
      opening = false;
      releasingOverTrigger = false;
    };
    const release = (event: PointerEvent) => {
      if (!opening) return;
      opening = false;
      const rect = trigger.getBoundingClientRect();
      releasingOverTrigger =
        event.button === 0 &&
        event.clientX >= rect.left &&
        event.clientX <= rect.right &&
        event.clientY >= rect.top &&
        event.clientY <= rect.bottom;
    };
    // React Aria clicks the row under the pointer while the release dispatches.
    const keepOpen = (event: MouseEvent) => {
      if (
        releasingOverTrigger &&
        event.target instanceof Node &&
        popover.contains(event.target)
      ) {
        releasingOverTrigger = false;
        event.stopPropagation();
      }
    };
    const released = () => {
      releasingOverTrigger = false;
    };
    document.addEventListener("pointerdown", press, true);
    document.addEventListener("pointerup", release, true);
    document.addEventListener("click", keepOpen, true);
    window?.addEventListener("pointerup", released);
    return () => {
      document.removeEventListener("pointerdown", press, true);
      document.removeEventListener("pointerup", release, true);
      document.removeEventListener("click", keepOpen, true);
      window?.removeEventListener("pointerup", released);
    };
  }, [isOpen, popoverRef, triggerRef]);
}

const menuAnimationClasses = (
  animation: "anchor" | "fade" | "in-place" | "none",
  state: { isEntering: boolean; isExiting: boolean }
) =>
  cx(
    animation === "none" || animation === "in-place"
      ? menuPopoverStaticClasses
      : animation === "fade"
        ? menuPopoverFadeClasses
        : menuPopoverClasses,
    state.isEntering &&
      (animation === "none" || animation === "in-place"
        ? undefined
        : animation === "fade"
          ? menuPopoverFadeEnteringClasses
          : menuPopoverEnteringClasses),
    state.isExiting &&
      (animation === "none"
        ? menuPopoverStaticExitingClasses
        : animation === "in-place"
          ? menuPopoverInPlaceExitingClasses
          : animation === "fade"
            ? menuPopoverFadeExitingClasses
            : menuPopoverExitingClasses)
  );

const SelectionAlignedMenuPopover = forwardRef<
  HTMLDivElement,
  MenuPopoverProps & { selectionAlign: MenuPopoverSelectionAlignment }
>(function SelectionAlignedMenuPopover(
  {
    animation = "auto",
    children,
    className,
    closeSubmenusOnPointerLeave = false,
    offset,
    placement = "bottom start",
    selectionAlign,
    ...props
  },
  ref
) {
  const rootMenuState = useContext(RootMenuTriggerStateContext);
  // Menus open from MenuTrigger; a DialogTrigger (or a controlled popover)
  // reports through the overlay state instead, so the alignment math runs for
  // both hosts.
  const overlayState = useContext(OverlayTriggerStateContext);
  const isOpen = props.isOpen ?? rootMenuState?.isOpen ?? overlayState?.isOpen ?? false;
  const inheritedGroup = useContext(MenuPopoverGroupContext);
  const ownedGroup = useRef<MenuPopoverGroup>({
    popovers: new Set(),
    rootPopover: null,
    safeAreaControllers: new Set(),
    onSafeAreaReleaseOutside: null,
  }).current;
  const [safeAreaController] = useState(() => createMenuSafeAreaController());
  const group = closeSubmenusOnPointerLeave ? ownedGroup : inheritedGroup;
  const handleKeyDownCapture = useCallback(
    (event: KeyboardEvent) => {
      if (!event.defaultPrevented && event.currentTarget instanceof HTMLElement) {
        preserveSubmenuTriggerFocus(event.currentTarget, event.key, group);
      }
    },
    [group]
  );
  const attachSafeAreaParent = useCallback(
    (popover: HTMLDivElement | null) => {
      safeAreaController.attachParent(popover);
    },
    [safeAreaController]
  );
  const popoverElementRef = useRef<HTMLDivElement | null>(null);
  const combinedRef = useMemo(
    () => mergeRefs(ref, popoverElementRef, attachSafeAreaParent),
    [attachSafeAreaParent, ref]
  );
  const popoverRef = useMenuPopoverRef(
    group,
    combinedRef,
    closeSubmenusOnPointerLeave,
    handleKeyDownCapture
  );
  const themeScope = useThemeScopeAttributes();
  const resolvedAnimation = animation === "auto" ? "anchor" : animation;
  const size = selectionAlign.size ?? "sm";
  const aligned = useSelectionAlignedPopover({
    // A menu row's check and icon lie before its text, so the menu moves
    // sideways to open the checked row's text over the trigger's.
    checkedLabelSelector:
      '[data-slot="menu-item"]:is([aria-checked="true"], [data-checked="true"]) [data-slot="menu-item-label"]',
    chromeBorderWidth: borderWidth["0-5"],
    isOpen,
    items: selectionAlign.items,
    offset: typeof offset === "number" ? offset : undefined,
    popoverRef: popoverElementRef,
    rowHeight: selectionAlign.rowHeight ?? menuSelectionRowHeight,
    selectedIndex: selectionAlign.selectedIndex,
    size,
    triggerRef: selectionAlign.triggerRef,
  });
  useOpeningClickKeepsMenuOpen(isOpen, popoverElementRef, selectionAlign.triggerRef);
  useSelectionAsideWhileOpen(isOpen, props.isNonModal, popoverElementRef);
  useCloseSubmenusOnPointerLeave(closeSubmenusOnPointerLeave, ownedGroup);

  useEffect(() => {
    if (!group) return;
    group.safeAreaControllers.add(safeAreaController);
    safeAreaController.setOnReleaseOutsideGroup((point) => {
      group.onSafeAreaReleaseOutside?.(point);
    });
    return () => {
      group.safeAreaControllers.delete(safeAreaController);
      safeAreaController.setOnReleaseOutsideGroup(null);
    };
  }, [group, safeAreaController]);

  useEffect(() => () => safeAreaController.destroy(), [safeAreaController]);

  useEffect(() => {
    if (!isOpen) return;
    // Land keyboard focus on the checked row that sits over the trigger, the
    // way macOS highlights the row the pointer is already resting on.
    const frame = uiClock.frame(() => {
      const checked = popoverElementRef.current?.querySelector<HTMLElement>(
        '[data-slot="menu-item"]:is([aria-checked="true"], [data-checked="true"])'
      );
      checked?.focus({ preventScroll: true });
    });
    return () => frame();
  }, [isOpen]);

  const popover = (
    <AriaPopover
      {...props}
      {...themeScopedProps(themeScope, props.style)}
      ref={popoverRef}
      {...aligned.popoverDataProps}
      containerPadding={aligned.popoverPositionProps.containerPadding}
      crossOffset={aligned.popoverPositionProps.crossOffset}
      {...definedProps({ maxHeight: aligned.popoverPositionProps.maxHeight })}
      offset={aligned.popoverPositionProps.offset}
      placement={placement}
      shouldFlip={false}
      className={(state) =>
        cx(
          "z-50 w-max min-w-[var(--trigger-width)] max-w-[calc(100vw-(var(--spacing-lg)*2))] overflow-hidden",
          menuSurfaceClasses,
          aligned.maxHeightClassName,
          menuAnimationClasses(resolvedAnimation, state),
          className
        )
      }
      data-animation={resolvedAnimation}
      data-slot="menu-popover"
      data-submenu-safe-area={SUBMENU_SAFE_AREA_MANAGED}
    >
      <ScrollArea
        ref={aligned.scrollViewportRef}
        className="max-h-[inherit]"
        contentClassName="min-w-full"
        contentStyle={{
          paddingBottom: `${aligned.contentPaddingBottom}px`,
          paddingTop: `${aligned.contentPaddingTop}px`,
        }}
        edgeBlur={{ endSize: spacing["3xl"], startSize: spacing["3xl"] }}
        edgeEffect={aligned.contentRevealMode === "full" ? "none" : "blur"}
        scrollbar={false}
        viewportClassName="max-h-[inherit]"
        viewportProps={{ onPointerMove: aligned.revealFromPointer, tabIndex: -1 }}
      >
        {typeof children === "function" ? null : children}
      </ScrollArea>
      <SelectionAlignedRevealIndicator onReveal={aligned.revealAllContent} />
    </AriaPopover>
  );

  const providedPopover = (
    <ParentMenuSafeAreaContext.Provider value={safeAreaController}>
      {popover}
    </ParentMenuSafeAreaContext.Provider>
  );

  return closeSubmenusOnPointerLeave ? (
    <MenuPopoverGroupContext.Provider value={ownedGroup}>
      {providedPopover}
    </MenuPopoverGroupContext.Provider>
  ) : (
    providedPopover
  );
});

/**
 * React Aria revives a popover that opens again during its exit animation
 * instead of mounting it anew, so the menu's `autoFocus` never runs. Keys then
 * reach whatever the opening press focused, and Escape cannot close the menu.
 * A revived popover gets fresh contents, exactly like any other open.
 */
function RevivedPopoverContents({
  children,
  isExiting,
}: {
  children: ReactNode;
  isExiting: boolean;
}) {
  const [revivals, setRevivals] = useState(0);
  const [wasExiting, setWasExiting] = useState(isExiting);
  if (isExiting !== wasExiting) {
    setWasExiting(isExiting);
    if (!isExiting) setRevivals((count) => count + 1);
  }
  return <Fragment key={revivals}>{children}</Fragment>;
}

/**
 * An anchored menu scrolls within the popover's viewport-derived max-height.
 * Surface chrome for a `<Menu variant="surface">` child lives on the popover
 * itself so shadow and rounded corners never clip on overflow; custom surfaces
 * that fit without scrolling still keep `overflow-visible` so their own shadow
 * stays intact.
 */
const anchorMenuScrollClasses =
  "flex min-h-0 flex-initial flex-col not-data-[has-overflow-y=true]:overflow-visible";
const anchorMenuViewportClasses =
  "min-h-0 flex-initial [.comma-scroll-area:not([data-has-overflow-y=true])>&]:overflow-visible";

/**
 * Suppresses synthetic pointerover/mouseover hover churn while a scrollable
 * menu viewport scrolls beneath a stationary pointer. Without this, every row
 * that slides past the cursor during a wheel or trackpad gesture calls React
 * Aria's `setFocusedKey`, synchronously re-rendering the menu and moving DOM
 * focus on every row. The first 1px of real pointer movement or any click or
 * key press immediately restores normal hover and highlights the row under the
 * pointer.
 */
function useSuppressHoverWhileScrolling(
  isOpen: boolean,
  viewport: HTMLDivElement | null
) {
  useEffect(() => {
    if (!isOpen || !viewport) return;
    const ownerWindow = viewport.ownerDocument.defaultView ?? viewport.ownerDocument;
    let lastPoint: { x: number; y: number } | null = null;
    let suppressedAt: { x: number; y: number } | null = null;

    const movedBeyond = (a: { x: number; y: number }, b: { x: number; y: number }) =>
      Math.abs(a.x - b.x) > 1 || Math.abs(a.y - b.y) > 1;

    const handleWheel = (event: WheelEvent) => {
      const point = { x: event.clientX, y: event.clientY };
      lastPoint = point;
      suppressedAt = point;
    };
    const handleScroll = () => {
      if (lastPoint) suppressedAt = lastPoint;
    };
    const handlePointerMove = (event: Event) => {
      const pointer = event as PointerEvent;
      if (pointer.pointerType !== "mouse") return;
      const next = { x: pointer.clientX, y: pointer.clientY };
      lastPoint = next;
      if (suppressedAt && movedBeyond(next, suppressedAt)) {
        suppressedAt = null;
        if (pointer.target instanceof Element && viewport.contains(pointer.target)) {
          pointer.target.dispatchEvent(
            new PointerEvent("pointerover", {
              bubbles: true,
              clientX: next.x,
              clientY: next.y,
              pointerType: pointer.pointerType,
            })
          );
        }
      }
    };
    const shouldSuppressPointerCrossing = (event: Event) => {
      const mouse = event as MouseEvent;
      if ("pointerType" in event && (event as PointerEvent).pointerType !== "mouse") {
        return false;
      }
      if (!(mouse.target instanceof Node) || !viewport.contains(mouse.target)) {
        return false;
      }
      if (
        suppressedAt &&
        !movedBeyond({ x: mouse.clientX, y: mouse.clientY }, suppressedAt)
      ) {
        event.stopPropagation();
        return true;
      }
      if (event.type === "pointerover") {
        lastPoint = { x: mouse.clientX, y: mouse.clientY };
      }
      return false;
    };
    const clearSuppression = () => {
      suppressedAt = null;
    };

    viewport.addEventListener("wheel", handleWheel, { passive: true });
    viewport.addEventListener("scroll", handleScroll, { passive: true });
    // Capture on window so synthetic scroll-hover is stopped before React's
    // root event delegation synthesizes onPointerEnter from pointerout/pointerover.
    ownerWindow.addEventListener("pointermove", handlePointerMove, {
      capture: true,
      passive: true,
    });
    ownerWindow.addEventListener("pointerover", shouldSuppressPointerCrossing, true);
    ownerWindow.addEventListener("pointerout", shouldSuppressPointerCrossing, true);
    ownerWindow.addEventListener("mouseover", shouldSuppressPointerCrossing, true);
    ownerWindow.addEventListener("mouseout", shouldSuppressPointerCrossing, true);
    ownerWindow.addEventListener("pointerdown", clearSuppression, {
      capture: true,
      passive: true,
    });
    ownerWindow.addEventListener("keydown", clearSuppression, {
      capture: true,
      passive: true,
    });
    return () => {
      viewport.removeEventListener("wheel", handleWheel);
      viewport.removeEventListener("scroll", handleScroll);
      ownerWindow.removeEventListener("pointermove", handlePointerMove, true);
      ownerWindow.removeEventListener(
        "pointerover",
        shouldSuppressPointerCrossing,
        true
      );
      ownerWindow.removeEventListener(
        "pointerout",
        shouldSuppressPointerCrossing,
        true
      );
      ownerWindow.removeEventListener("mouseover", shouldSuppressPointerCrossing, true);
      ownerWindow.removeEventListener("mouseout", shouldSuppressPointerCrossing, true);
      ownerWindow.removeEventListener("pointerdown", clearSuppression, true);
      ownerWindow.removeEventListener("keydown", clearSuppression, true);
    };
  }, [isOpen, viewport]);
}

const AnchorMenuPopover = forwardRef<HTMLDivElement, MenuPopoverProps>(
  function AnchorMenuPopover(
    {
      animation = "auto",
      children,
      className,
      closeSubmenusOnPointerLeave = false,
      dismissControlledNonModalOnInteractOutside = false,
      maxHeight,
      offset = spacing.xs,
      placement,
      selectionAlign: _selectionAlign,
      ...props
    },
    ref
  ) {
    const themeScope = useThemeScopeAttributes();
    const inheritedGroup = useContext(MenuPopoverGroupContext);
    const parentSafeArea = useContext(ParentMenuSafeAreaContext);
    const popoverContext = useSlottedContext(PopoverContext, props.slot);
    const isSubmenuPopover =
      (props.trigger ?? popoverContext?.trigger) === "SubmenuTrigger";
    const resolvedAnimation =
      animation === "auto" ? (isSubmenuPopover ? "fade" : "anchor") : animation;
    const ownedGroup = useRef<MenuPopoverGroup>({
      popovers: new Set(),
      rootPopover: null,
      safeAreaControllers: new Set(),
      onSafeAreaReleaseOutside: null,
    }).current;
    const [safeAreaController] = useState(() => createMenuSafeAreaController());
    const interactionRef = useRef<HTMLDivElement | null>(null);
    const [scrollViewport, setScrollViewport] = useState<HTMLDivElement | null>(null);
    const group = closeSubmenusOnPointerLeave ? ownedGroup : inheritedGroup;
    const handleKeyDownCapture = useCallback(
      (event: KeyboardEvent) => {
        if (!event.defaultPrevented && event.currentTarget instanceof HTMLElement) {
          preserveSubmenuTriggerFocus(event.currentTarget, event.key, group);
        }
      },
      [group]
    );
    const attachSafeAreaParent = useCallback(
      (popover: HTMLDivElement | null) => {
        safeAreaController.attachParent(popover);
      },
      [safeAreaController]
    );
    const combinedRef = useMemo(
      () => mergeRefs(ref, interactionRef, attachSafeAreaParent),
      [attachSafeAreaParent, ref]
    );
    const popoverRef = useMenuPopoverRef(
      group,
      combinedRef,
      closeSubmenusOnPointerLeave,
      handleKeyDownCapture
    );
    useInteractOutside({
      isDisabled: !dismissControlledNonModalOnInteractOutside || props.isOpen !== true,
      onInteractOutside: () => props.onOpenChange?.(false),
      ref: interactionRef,
    });
    const overlayState = useContext(OverlayTriggerStateContext);
    const isOpen = props.isOpen ?? overlayState?.isOpen ?? false;
    const activeTriggerRef = props.triggerRef ?? popoverContext?.triggerRef;
    useOpeningClickKeepsMenuOpen(isOpen, interactionRef, activeTriggerRef);
    useSelectionAsideWhileOpen(isOpen, props.isNonModal, interactionRef);
    useSuppressHoverWhileScrolling(isOpen, scrollViewport);
    useCloseSubmenusOnPointerLeave(closeSubmenusOnPointerLeave, ownedGroup);

    useEffect(() => {
      if (!group) return;
      group.safeAreaControllers.add(safeAreaController);
      safeAreaController.setOnReleaseOutsideGroup((point) => {
        group.onSafeAreaReleaseOutside?.(point);
      });
      return () => {
        group.safeAreaControllers.delete(safeAreaController);
        safeAreaController.setOnReleaseOutsideGroup(null);
      };
    }, [group, safeAreaController]);

    useEffect(() => () => safeAreaController.destroy(), [safeAreaController]);

    useLayoutEffect(() => {
      if (!parentSafeArea || !isSubmenuPopover || !isOpen) return;
      return parentSafeArea.registerSubmenu({
        getSubmenuElement: () => interactionRef.current,
        getTriggerElement: () =>
          activeTriggerRef?.current instanceof HTMLElement
            ? activeTriggerRef.current
            : null,
        containsTarget: (target) => safeAreaController.containsDescendant(target),
      });
    }, [
      activeTriggerRef,
      isOpen,
      isSubmenuPopover,
      parentSafeArea,
      safeAreaController,
    ]);

    // React Aria's useOverlayPosition skips resetting overlay.style.maxHeight
    // before re-measuring when a maxHeight prop is given, which traps menus
    // whose items load asynchronously at the smaller side's max-height instead
    // of flipping. Enforcing maxHeight on the inner ScrollArea viewport lets
    // React Aria keep owning the viewport cap and flip cleanly when content
    // grows, while subtracting the popover's own vertical chrome keeps the
    // outer surface within the requested maxHeight.
    const [chromeBlockSize, setChromeBlockSize] = useState(0);
    const lastOverflowScrollHeightRef = useRef<number | null>(null);
    const repositionFrameRef = useRef<CancelUiTimer | null>(null);
    useLayoutEffect(() => {
      if (!isOpen) {
        lastOverflowScrollHeightRef.current = null;
        repositionFrameRef.current?.();
        repositionFrameRef.current = null;
        return;
      }
      const popover = interactionRef.current;
      if (!popover || maxHeight === undefined) return;
      const style = window.getComputedStyle(popover);
      const next =
        (Number.parseFloat(style.borderTopWidth) || 0) +
        (Number.parseFloat(style.borderBottomWidth) || 0) +
        (Number.parseFloat(style.paddingTop) || 0) +
        (Number.parseFloat(style.paddingBottom) || 0);
      setChromeBlockSize((prev) => (prev === next ? prev : next));
    }, [className, isOpen, maxHeight]);

    useEffect(
      () => () => {
        repositionFrameRef.current?.();
        repositionFrameRef.current = null;
      },
      []
    );

    const contentMaxHeight =
      maxHeight !== undefined ? Math.max(0, maxHeight - chromeBlockSize) : undefined;
    const handleScrollMetricsChange = useCallback(
      (metrics: ScrollAreaMetrics) => {
        const popover = interactionRef.current;
        if (!isOpen || !popover) return;
        const previousScrollHeight = lastOverflowScrollHeightRef.current;
        const limit = contentMaxHeight ?? Number.POSITIVE_INFINITY;
        const isViewportClamped =
          metrics.scrollHeight > metrics.clientHeight + 1 &&
          metrics.clientHeight < limit - 1;
        if (
          previousScrollHeight !== null &&
          isViewportClamped &&
          metrics.scrollHeight > previousScrollHeight
        ) {
          lastOverflowScrollHeightRef.current = metrics.scrollHeight;
          // If the initial content already filled the smaller side's cap,
          // growing inside ScrollArea does not change the popover's own height
          // so React Aria's overlay ResizeObserver does not fire. Schedule a
          // max-height release outside ScrollArea's read phase so React Aria
          // re-measures and flips without triggering a ResizeObserver loop.
          repositionFrameRef.current?.();
          repositionFrameRef.current = uiClock.frame(() => {
            repositionFrameRef.current = null;
            if (interactionRef.current === popover && popover.isConnected) {
              popover.style.maxHeight = "";
            }
          }, popover.ownerDocument.defaultView ?? undefined);
        } else if (previousScrollHeight === null || !isViewportClamped) {
          lastOverflowScrollHeightRef.current = metrics.scrollHeight;
        }
      },
      [contentMaxHeight, isOpen]
    );

    const popover = (
      <AriaPopover
        {...props}
        {...themeScopedProps(themeScope, props.style)}
        ref={popoverRef}
        offset={offset}
        placement={placement ?? popoverContext?.placement ?? "bottom start"}
        className={(state) =>
          cx(
            "comma-anchor-menu-popover flex flex-col",
            menuAnimationClasses(resolvedAnimation, state),
            className
          )
        }
        data-animation={resolvedAnimation}
        data-slot="menu-popover"
        data-submenu-safe-area={SUBMENU_SAFE_AREA_MANAGED}
      >
        {(values) => (
          <ScrollArea
            ref={setScrollViewport}
            className={anchorMenuScrollClasses}
            onMetricsChange={handleScrollMetricsChange}
            viewportClassName={anchorMenuViewportClasses}
            viewportProps={{
              style:
                contentMaxHeight !== undefined
                  ? { maxHeight: contentMaxHeight }
                  : undefined,
              tabIndex: -1,
            }}
          >
            <RevivedPopoverContents isExiting={values.isExiting}>
              {typeof children === "function" ? children(values) : children}
            </RevivedPopoverContents>
          </ScrollArea>
        )}
      </AriaPopover>
    );

    const providedPopover = (
      <ParentMenuSafeAreaContext.Provider value={safeAreaController}>
        {popover}
      </ParentMenuSafeAreaContext.Provider>
    );

    return closeSubmenusOnPointerLeave ? (
      <MenuPopoverGroupContext.Provider value={ownedGroup}>
        {providedPopover}
      </MenuPopoverGroupContext.Provider>
    ) : (
      providedPopover
    );
  }
);

export const MenuPopover = forwardRef<HTMLDivElement, MenuPopoverProps>(
  function MenuPopover(props, ref) {
    return props.selectionAlign ? (
      <SelectionAlignedMenuPopover
        {...props}
        ref={ref}
        selectionAlign={props.selectionAlign}
      />
    ) : (
      <AnchorMenuPopover {...props} ref={ref} />
    );
  }
);
