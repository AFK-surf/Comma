import { useCommaMessages } from "@comma/i18n/react";
import { useContext } from "react";
import { Button, CloseButton } from "../Button";
import { OverlayTriggerStateContext } from "react-aria-components";
import { LoadingCircleIcon } from "../icons";
import { cx, definedProps } from "../utils";
import { DialogShortcutIcon } from "./DialogShortcutIcon";
import {
  dialogActionButton,
  dialogActionsRow,
  dialogActionsLeadingGroup,
  dialogActionsRowSplit,
  dialogActionsTrailingGroup,
  dialogCloseButton,
  dialogCloseButtonStyle,
  dialogComposeCloseButton,
} from "./styles";
import type { DialogAction, DialogShortcut, DialogShortcutTone } from "./types";

export const resolveShortcut = (action: DialogAction): DialogShortcut | undefined => {
  if (action.shortcut === false) return undefined;
  if (action.shortcut) return action.shortcut;

  if (action.hierarchy === "secondary-gray") return "esc";
  if (
    action.hierarchy === "primary" ||
    action.hierarchy === "primary-gray" ||
    action.hierarchy === "destructive"
  )
    return "enter";
  return undefined;
};

/** Brand-filled buttons carry the white keycap; disabled primary buttons switch to the muted tone. */
const resolveShortcutTone = (action: DialogAction): DialogShortcutTone => {
  if (
    action.disabled &&
    (action.hierarchy === "primary" || action.hierarchy === "primary-gray")
  )
    return "disabled";
  return action.hierarchy === "primary" ||
    action.hierarchy === "primary-gray" ||
    action.hierarchy === "destructive"
    ? "onPrimary"
    : "default";
};

/** An action on its way, as every pending button shows it: a spinner for its icon, and no press. */
const pending = {
  iconLeading: <LoadingCircleIcon className="motion-safe:animate-spin" />,
  isPending: true,
} as const;

const DialogActionButton = ({ action }: { action: DialogAction }) => {
  const overlayState = useContext(OverlayTriggerStateContext);
  const shortcut = resolveShortcut(action);

  const handlePress = () => {
    if (action.onPress) {
      action.onPress();
      return;
    }

    overlayState?.close();
  };

  return (
    <Button
      type="button"
      className={dialogActionButton}
      hierarchy={action.hierarchy ?? "secondary-gray"}
      size="normal"
      {...(action.pending ? pending : {})}
      {...definedProps({
        disabled: action.disabled,
        onPress: handlePress,
        adornmentTrailing:
          shortcut && action.keycap !== false ? (
            <DialogShortcutIcon
              shortcut={shortcut}
              tone={resolveShortcutTone(action)}
            />
          ) : undefined,
      })}
    >
      {action.label}
    </Button>
  );
};

export const DialogCloseButton = ({
  className,
  compact = false,
  onPress,
}: {
  className?: string;
  /** Kept for compatibility; default and compose dialogs share the 28px lg close tier. */
  compact?: boolean;
  onPress?: () => void;
}) => (
  <CloseButton
    {...definedProps({ onPress })}
    aria-label={useCommaMessages().ui_close_dialog()}
    className={cx(compact ? dialogComposeCloseButton : dialogCloseButton, className)}
    size="lg"
    style={dialogCloseButtonStyle}
  />
);

export const DialogActions = ({ actions }: { actions?: DialogAction[] }) => {
  if (!actions?.length) return null;

  const leadingActions = actions.filter((action) => action.leading);
  if (leadingActions.length) {
    return (
      <div className={dialogActionsRowSplit}>
        <div className={dialogActionsLeadingGroup}>
          {leadingActions.map((action) => (
            <DialogActionButton key={action.label} action={action} />
          ))}
        </div>
        <div className={dialogActionsTrailingGroup}>
          {actions
            .filter((action) => !action.leading)
            .map((action) => (
              <DialogActionButton key={action.label} action={action} />
            ))}
        </div>
      </div>
    );
  }

  if (actions.length >= 3) {
    const leading = actions[0];
    const trailing = actions.slice(1);

    if (!leading) return null;

    return (
      <div className={dialogActionsRowSplit}>
        <DialogActionButton action={leading} />
        <div className={dialogActionsTrailingGroup}>
          {trailing.map((action) => (
            <DialogActionButton key={action.label} action={action} />
          ))}
        </div>
      </div>
    );
  }

  return (
    <div className={dialogActionsRow}>
      {actions.map((action) => (
        <DialogActionButton key={action.label} action={action} />
      ))}
    </div>
  );
};
