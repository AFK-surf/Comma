import { useCommaMessages } from "@comma/i18n/react";
import { Button as AriaButton } from "react-aria-components";
import { XIcon } from "../icons";
import { cx, definedProps } from "../utils";
import {
  toastActionsRow,
  toastCloseButton,
  toastSecondaryAction,
  toastTertiaryAction,
} from "./styles";
import type { ToastAction } from "./types";

export const ToastCloseButton = ({ onPress }: { onPress?: () => void }) => (
  <AriaButton
    type="button"
    {...definedProps({ onPress })}
    aria-label={useCommaMessages().ui_dismiss_notification()}
    className={toastCloseButton}
  >
    <XIcon className="size-4 shrink-0" />
  </AriaButton>
);

export const ToastActions = ({ actions }: { actions?: ToastAction[] }) => {
  if (!actions?.length) return null;

  return (
    <div className={toastActionsRow}>
      {actions.map((action) => (
        <AriaButton
          key={action.label}
          type="button"
          {...definedProps({ onPress: action.onPress })}
          className={cx(
            action.hierarchy === "tertiary-gray"
              ? toastTertiaryAction
              : toastSecondaryAction
          )}
        >
          {action.label}
        </AriaButton>
      ))}
    </div>
  );
};
