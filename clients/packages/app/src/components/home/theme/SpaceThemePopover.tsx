import { useCommaMessages } from "@comma/i18n/react";
import { MenuPopover } from "@comma/ui/components/menu";
import { useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { Dialog as AriaDialog } from "react-aria-components";

import { SpaceThemePicker, type SpaceThemePickerProps } from "./SpaceThemePicker";
import { placeSpaceThemePanel, spaceThemePanelMargin } from "./spaceThemeMath";

export interface SpaceThemePopoverProps extends Omit<
  SpaceThemePickerProps,
  "isClosing"
> {
  /**
   * Where it was asked for, in the window: a context menu's pointer (`clientX`,
   * `clientY`), or the middle of the control pressed. `null` is shut.
   */
  anchor: { readonly x: number; readonly y: number } | null;
  /** The sidebar the panel opens beside. */
  sidebar: Element | null;
  onClose: () => void;
}

/** The theme picker, opened from a Space's context menu or from Choose a Theme. */
export function SpaceThemePopover({
  anchor,
  sidebar,
  onClose,
  ...picker
}: SpaceThemePopoverProps) {
  const m = useCommaMessages();
  // React Aria keeps a popover against its trigger: here, a box from the window's
  // corner to the panel's place, so that the panel starts at the box's far corner.
  const triggerRef = useRef<HTMLSpanElement>(null);
  const [place, setPlace] = useState({ x: 0, y: 0, from: "0px 0px" });
  useLayoutEffect(() => {
    if (!anchor) return;
    const view = sidebar?.ownerDocument.defaultView ?? window;
    const settle = () => {
      const { x, y } = placeSpaceThemePanel(
        anchor,
        sidebar?.getBoundingClientRect().right ?? anchor.x,
        { width: view.innerWidth, height: view.innerHeight }
      );
      // It grows out of the point it was asked for at.
      setPlace({ x, y, from: `${anchor.x - x}px ${anchor.y - y}px` });
    };
    settle();
    view.addEventListener("resize", settle);
    return () => view.removeEventListener("resize", settle);
  }, [anchor, sidebar]);
  return (
    <>
      <span
        aria-hidden="true"
        className="comma-space-theme-popover-trigger"
        ref={triggerRef}
        style={{ width: place.x, height: place.y }}
      />
      <MenuPopover
        className="comma-space-theme-popover"
        containerPadding={spaceThemePanelMargin}
        crossOffset={place.y}
        dismissControlledNonModalOnInteractOutside
        isNonModal
        isOpen={anchor !== null}
        onOpenChange={(open) => {
          if (!open) onClose();
        }}
        offset={0}
        placement="right top"
        shouldFlip={false}
        style={{ "--trigger-anchor-point": place.from } as CSSProperties}
        triggerRef={triggerRef}
      >
        <AriaDialog
          aria-label={m.space_theme_picker()}
          className="comma-space-theme-popover__dialog"
        >
          {/* It keeps the focus as it fades, and a key would still change the theme. */}
          <div inert={anchor === null}>
            <SpaceThemePicker {...picker} isClosing={anchor === null} />
          </div>
        </AriaDialog>
      </MenuPopover>
    </>
  );
}
