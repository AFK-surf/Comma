import {
  cloneElement,
  useEffect,
  useRef,
  useState,
  type MouseEvent,
  type PointerEvent,
  type ReactElement,
  type Ref,
} from "react";
import { uiClock, type CancelUiTimer } from "../../../clock";
import { Tooltip } from "../../tooltip";

/** The Tooltip's own hover delay. */
const OPEN_DELAY_MS = 300;

type Row = ReactElement<{
  onPointerEnter?: (event: PointerEvent<HTMLButtonElement>) => void;
  onPointerLeave?: (event: PointerEvent<HTMLButtonElement>) => void;
  onMouseDown?: (event: MouseEvent<HTMLButtonElement>) => void;
  ref?: Ref<HTMLButtonElement>;
}>;

/**
 * A menu row's explanation, beside the row while a mouse rests on it. The menu opens from typing, so React Aria's hover (which waits
 * for a pointer interaction first) would not open it: the row's own pointer
 * opens it.
 */
export const AiInputMenuItemTooltip = ({
  children,
  tooltip,
}: {
  children: Row;
  tooltip: string | undefined;
}) => (tooltip ? <RowTooltip tooltip={tooltip}>{children}</RowTooltip> : children);

const RowTooltip = ({ children, tooltip }: { children: Row; tooltip: string }) => {
  const rowRef = useRef<HTMLButtonElement>(null);
  const pending = useRef<CancelUiTimer | null>(null);
  const [isOpen, setIsOpen] = useState(false);
  const cancel = () => {
    pending.current?.();
    pending.current = null;
  };
  useEffect(() => cancel, []);

  const close = () => {
    cancel();
    setIsOpen(false);
  };
  const { onMouseDown, onPointerEnter, onPointerLeave } = children.props;
  const row = cloneElement(children, {
    ref: rowRef,
    onPointerEnter: (event) => {
      onPointerEnter?.(event);
      if (event.pointerType !== "mouse") return;
      cancel();
      pending.current = uiClock.after(OPEN_DELAY_MS, () => {
        pending.current = null;
        setIsOpen(true);
      });
    },
    onPointerLeave: (event) => {
      onPointerLeave?.(event);
      close();
    },
    onMouseDown: (event) => {
      close();
      onMouseDown?.(event);
    },
  });

  return (
    <Tooltip content={tooltip} isOpen={isOpen} placement="right" triggerRef={rowRef}>
      {row}
    </Tooltip>
  );
};
