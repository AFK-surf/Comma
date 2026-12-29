import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  LayersTwoIcon,
  PlusSmallIcon,
  SquareGridCircleIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover } from "@comma/ui/components/menu";
import { Tooltip } from "@comma/ui/components/tooltip";
import {
  useLayoutEffect,
  useRef,
  useState,
  type PointerEvent,
  type RefObject,
} from "react";
import { Button as AriaButton, Focusable } from "react-aria-components";
import { useAfterMenu } from "./afterMenu";
import type { HomeSpaceRecord } from "./homeLayoutModel";
import { SpaceIcon } from "./spaceIcons";
import type { SpaceTravel } from "./spaceTravel";

/** As many show their icon; past it the far ones are dots. */
const iconsShown = 7;
/** How many beside the one shown keep their icon then. */
const iconsBeside = 2;
const slack = 4;

/**
 * The foot of the left side: the Spaces in the middle, and one button that adds.
 * A Space being made stands last, already lit.
 */
export function HomeSpaceBar({
  dotsRef,
  draft,
  nearest,
  editing,
  locked,
  onClose,
  onDone,
  onMenu,
  onMove,
  onNewSpace,
  onNewWidget,
  onSelect,
  open,
  spaces,
  travel,
}: {
  dotsRef: RefObject<HTMLDivElement | null>;
  draft: HomeSpaceRecord | undefined;
  nearest: string;
  /** The cards show their sizes: the button ends that instead. */
  editing: boolean;
  /** Whose Home it is is not known yet: there is nothing to add to. */
  locked: boolean;
  onClose: () => void;
  onDone: () => void;
  onMenu: (spaceId: string, trigger: HTMLElement, at: { x: number; y: number }) => void;
  onMove: (spaceId: string, index: number) => void;
  onNewSpace: () => void;
  onNewWidget: (() => void) | undefined;
  onSelect: (spaceId: string) => void;
  /** Something opened by the button stands open: it closes it now. */
  open: boolean;
  spaces: readonly HomeSpaceRecord[];
  travel: SpaceTravel;
}) {
  const messages = useCommaMessages();
  const [menuOpen, setMenuOpen] = useState(false);
  const afterMenu = useAfterMenu(menuOpen);
  const plus = useRef<HTMLButtonElement>(null);
  const shown = draft ? [...spaces, draft] : spaces;
  const lit = draft?.id ?? nearest;
  const middle = shown.findIndex((space) => space.id === lit);
  const only = shown.length < 2;

  useLayoutEffect(
    () =>
      travel.follow(() => {
        for (const icon of dotsRef.current?.children ?? []) {
          const { spaceId } = (icon as HTMLElement).dataset;
          if (spaceId)
            (icon as HTMLElement).style.setProperty(
              "--comma-space-share",
              travel.share(spaceId).toFixed(3)
            );
        }
      }),
    [dotsRef, spaces, travel]
  );

  const reorder = useReorder(dotsRef, onMove);

  return (
    <div className="comma-space-bar" data-testid="home-space-bar">
      {/* oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- one listener for the buttons in it, which have their own keys. */}
      <div
        aria-label={messages.home_space_region()}
        className="comma-space-dots"
        data-draft={draft ? "" : undefined}
        onContextMenu={(event) => {
          const icon = iconAt(event.target);
          if (!icon) return;
          event.preventDefault();
          event.stopPropagation();
          onMenu(icon.dataset.spaceId!, icon, { x: event.clientX, y: event.clientY });
        }}
        onPointerDown={(event) => {
          const icon = iconAt(event.target);
          if (icon) reorder(event, icon, spaces.length);
        }}
        ref={dotsRef}
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- buttons named together, not fields of a form.
        role="group"
      >
        {shown.map((space, index) => {
          const name = space.name || messages.nav_home();
          const icon =
            shown.length <= iconsShown || Math.abs(index - middle) <= iconsBeside;
          return (
            <Tooltip content={name} isDisabled={only} key={space.id} placement="top">
              <Focusable>
                <button
                  aria-current={space.id === lit ? "page" : undefined}
                  aria-label={name}
                  className="comma-space-dot"
                  data-draft-space={space === draft ? "" : undefined}
                  data-kind={only || !icon ? "dot" : "icon"}
                  data-space-id={space === draft ? undefined : space.id}
                  data-testid="home-space-dot"
                  onClick={() => {
                    if (space !== draft) onSelect(space.id);
                  }}
                  type="button"
                >
                  {only || !icon ? (
                    <span aria-hidden className="comma-space-point" />
                  ) : (
                    <SpaceIcon icon={space.icon} isDefault={space.isDefault} />
                  )}
                </button>
              </Focusable>
            </Tooltip>
          );
        })}
      </div>
      {editing ? (
        <AriaButton
          className="comma-space-done"
          data-testid="home-space-edit-done"
          onPress={onDone}
        >
          {messages.home_space_done()}
        </AriaButton>
      ) : (
        <AriaButton
          aria-expanded={menuOpen || open}
          {...(open ? {} : { "aria-haspopup": "menu" as const })}
          aria-label={
            open || menuOpen ? messages.common_close() : messages.home_space_add()
          }
          className="comma-space-add"
          data-open={menuOpen || open || undefined}
          data-testid="home-space-add"
          isDisabled={locked && !open}
          onPress={() => {
            if (open) onClose();
            else setMenuOpen((value) => !value);
          }}
          ref={plus}
        >
          <PlusSmallIcon />
        </AriaButton>
      )}
      <MenuPopover
        isOpen={menuOpen}
        onOpenChange={setMenuOpen}
        placement="top end"
        triggerRef={plus}
      >
        <Menu
          aria-label={messages.home_space_add()}
          onAction={(key) =>
            afterMenu(() => (key === "space" ? onNewSpace() : onNewWidget?.()))
          }
          onClose={() => setMenuOpen(false)}
        >
          <MenuItem icon={<LayersTwoIcon />} id="space">
            {messages.home_space_new()}
          </MenuItem>
          {onNewWidget ? (
            <MenuItem icon={<SquareGridCircleIcon />} id="widget">
              {messages.home_widget_new()}
            </MenuItem>
          ) : null}
        </Menu>
      </MenuPopover>
    </div>
  );
}

/** The press that ended a drag is not one on what lies under it. */
const swallow = (click: Event) => click.stopPropagation();

const iconAt = (target: EventTarget) =>
  (target as Element).closest<HTMLElement>("[data-space-id]");

/** Carries an icon along the row; those it passes step aside, by transform alone. */
function useReorder(
  dotsRef: RefObject<HTMLDivElement | null>,
  onMove: (spaceId: string, index: number) => void
) {
  return (event: PointerEvent, node: HTMLElement, count: number) => {
    const dots = dotsRef.current;
    if (event.button !== 0 || event.pointerType === "touch" || !dots || count < 2)
      return;
    const view = dots.ownerDocument.defaultView!;
    const icons = [...dots.children].slice(0, count) as HTMLElement[];
    const from = icons.indexOf(node);
    const places = icons.map((icon) => icon.offsetLeft + icon.offsetWidth / 2);
    const { clientX: startX, pointerId } = event;
    let to = from;
    let carried = false;
    const move = (next: globalThis.PointerEvent) => {
      if (next.pointerId !== pointerId) return;
      const by = next.clientX - startX;
      if (!carried && Math.abs(by) < slack) return;
      if (!carried) dots.setAttribute("data-moving", "");
      carried = true;
      node.setAttribute("data-carried", "");
      const at = Math.max(places[0]!, Math.min(places.at(-1)!, places[from]! + by));
      node.style.transform = `translate3d(${at - places[from]!}px, 0, 0)`;
      to = places.reduce(
        (best, place, index) =>
          Math.abs(place - at) < Math.abs(places[best]! - at) ? index : best,
        from
      );
      for (const [index, icon] of icons.entries()) {
        if (icon === node) continue;
        const step =
          from < index && index <= to ? -1 : to <= index && index < from ? 1 : 0;
        icon.style.transform = step
          ? `translate3d(${places[index + step]! - places[index]!}px, 0, 0)`
          : "";
      }
    };
    const end = (last?: Event) => {
      view.removeEventListener("pointermove", move);
      view.removeEventListener("pointerup", end);
      view.removeEventListener("pointercancel", cancel);
      view.removeEventListener("blur", cancel);
      if (!carried) return;
      dots.removeAttribute("data-moving");
      node.removeAttribute("data-carried");
      for (const icon of icons) icon.style.transform = "";
      // The press that carried it does not open its Space.
      view.addEventListener("click", swallow, true);
      uiClock.after(0, () => view.removeEventListener("click", swallow, true));
      if (last && to !== from) onMove(node.dataset.spaceId!, to);
    };
    const cancel = () => end();
    view.addEventListener("pointermove", move);
    view.addEventListener("pointerup", end);
    view.addEventListener("pointercancel", cancel);
    view.addEventListener("blur", cancel);
  };
}
