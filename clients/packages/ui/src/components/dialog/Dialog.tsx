/* oxlint-disable jsx-a11y/no-noninteractive-element-interactions, jsx-a11y/prefer-tag-over-role -- React Aria requires a custom Dialog renderer to return a section; this handler implements the dialog's advertised Enter shortcut. */
import {
  useCallback,
  useContext,
  useId,
  useLayoutEffect,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
} from "react";
import {
  Dialog as RacDialog,
  DialogTrigger,
  Modal,
  ModalOverlay,
  OverlayTriggerStateContext,
  type ModalOverlayProps,
} from "react-aria-components";
import { NativeSurfaceSuppressor } from "../native-surface/NativeSurfaceSuppressor";
import { ThemeScopeAttributesProvider } from "../theme-scope";
import { cx, definedProps, isImeKeyEvent } from "../utils";
import { resolveShortcut } from "./DialogActions";
import { DialogPanel, dialogPanelShellClass } from "./DialogPanel";
import {
  dialogComposeShell,
  dialogComposerShell,
  dialogModal,
  dialogOverlay,
  dialogShell,
} from "./styles";
import type { DialogPanelProps, DialogProps } from "./types";

const dialogOverlayMotion = {
  enter:
    "duration-[var(--motion-duration-dialog-enter)] ease-[var(--motion-easing-surface-smooth-out)] animate-in fade-in",
  exit: "duration-[var(--motion-duration-dialog-exit)] ease-[var(--motion-easing-surface-smooth-out)] animate-out fade-out",
} as const;

const dialogModalMotion = {
  enter:
    "duration-[var(--motion-duration-dialog-enter)] ease-[var(--motion-easing-surface-smooth-out)] animate-in fade-in zoom-in-[0.97]",
  exit: "duration-[var(--motion-duration-dialog-exit)] ease-[var(--motion-easing-surface-smooth-out)] animate-out fade-out zoom-out-[0.97]",
} as const;

const dialogEnterOwnerSelector = [
  "a[href]",
  "button",
  "select",
  "summary",
  "textarea",
  "[contenteditable]:not([contenteditable='false'])",
  "[role='button']",
  "[role='checkbox']",
  "[role='combobox']",
  "[role='gridcell']",
  "[role='listbox']",
  "[role='menuitem']",
  "[role='option']",
  "[role='radio']",
  "[role='slider']",
  "[role='spinbutton']",
  "[role='switch']",
  "[role='textbox']",
  "[role='treeitem']",
].join(", ");

const dialogEnterTextInputTypes = new Set([
  "email",
  "number",
  "password",
  "search",
  "tel",
  "text",
  "url",
]);

const ownsDialogEnter = (target: EventTarget | null) => {
  if (!(target instanceof Element)) return false;
  if (target.closest(dialogEnterOwnerSelector)) return true;

  const input = target.closest("input");
  return input !== null && !dialogEnterTextInputTypes.has(input.type);
};

/** Enter runs the action wearing the ↵ keycap unless the focused control owns it; ⌘↵ / Ctrl+↵ runs a `mod+enter` action. */
const useDialogEnterShortcut = (
  actions: DialogPanelProps["actions"],
  close: () => void
) => {
  return useCallback(
    (event: ReactKeyboardEvent<HTMLElement>) => {
      if (event.key !== "Enter" || event.defaultPrevented) return;
      if (isImeKeyEvent(event.nativeEvent)) return;
      if (event.altKey || event.shiftKey) return;

      const isModEnter = event.metaKey || event.ctrlKey;
      if (isModEnter) {
        const action = actions?.find(
          (candidate) => resolveShortcut(candidate) === "mod+enter"
        );
        if (!action || action.disabled || action.pending) return;
        event.preventDefault();
        if (action.onPress) action.onPress();
        else close();
        return;
      }

      if (ownsDialogEnter(event.target)) return;

      const action = actions?.find(
        (candidate) => resolveShortcut(candidate) === "enter"
      );
      if (!action || action.disabled || action.pending) return;

      event.preventDefault();
      if (action.onPress) action.onPress();
      else close();
    },
    [actions, close]
  );
};

/**
 * Returns focus to the element that opened the dialog when React Aria's own
 * return misses it.
 *
 * React Aria focuses the opener one frame after the dialog unmounts, but it
 * lifts the background `inert` in a passive-effect cleanup. When that frame
 * comes first (a busy main thread), focusing the still-inert opener does
 * nothing and focus stays on <body>. A dialog closed over Settings then loses
 * its place. This waits until the opener is no longer inert. It does nothing
 * if focus has moved anywhere in the meantime.
 */
const OpenerFocusReturn = () => {
  // Read during render, as React Aria does, before focus moves into the dialog.
  const [opener] = useState(() =>
    typeof document === "undefined" ? null : document.activeElement
  );
  useLayoutEffect(() => {
    if (!(opener instanceof HTMLElement)) return undefined;
    return () => {
      if (!opener.closest("[inert]")) return;
      const ownerDocument = opener.ownerDocument;
      const observer = new MutationObserver(() => {
        if (!opener.isConnected) {
          stop();
          return;
        }
        if (opener.closest("[inert]")) return;
        stop();
        const active = ownerDocument.activeElement;
        if (active === null || active === ownerDocument.body)
          opener.focus({ preventScroll: true });
      });
      function stop() {
        observer.disconnect();
        ownerDocument.removeEventListener("focusin", stop, true);
      }
      observer.observe(ownerDocument.documentElement, {
        attributeFilter: ["inert"],
        subtree: true,
      });
      ownerDocument.addEventListener("focusin", stop, true);
    };
  }, [opener]);
  return null;
};

const DialogSurface = ({
  className,
  panelProps,
  titleId,
  descriptionId,
}: {
  className?: string;
  panelProps: DialogPanelProps;
  titleId: string;
  descriptionId?: string;
}) => {
  const overlayState = useContext(OverlayTriggerStateContext);
  const close = useCallback(() => overlayState?.close(), [overlayState]);
  const handleEnterShortcut = useDialogEnterShortcut(panelProps.actions, close);

  const ariaLabel = panelProps["aria-label"];

  return (
    <RacDialog
      {...definedProps({
        "aria-describedby": descriptionId,
        "aria-label": ariaLabel,
        "aria-labelledby": ariaLabel ? undefined : titleId,
      })}
      className={cx(
        panelProps.variant === "composer"
          ? dialogComposerShell
          : panelProps.variant === "compose"
            ? dialogComposeShell
            : cx(dialogShell, dialogPanelShellClass),
        className
      )}
      render={(domProps) => (
        <section
          {...domProps}
          onKeyDown={(event) => {
            domProps.onKeyDown?.(event);
            handleEnterShortcut(event);
          }}
          role="dialog"
        />
      )}
    >
      {(renderProps) => (
        <DialogPanel
          {...panelProps}
          {...definedProps({ descriptionId })}
          onClose={() => renderProps.close()}
          titleId={titleId}
        />
      )}
    </RacDialog>
  );
};

const DialogOverlay = ({
  isDismissable,
  className,
  panelProps,
  overlayProps,
  titleId,
  descriptionId,
}: {
  isDismissable: boolean;
  className?: string;
  panelProps: DialogPanelProps;
  overlayProps?: Pick<ModalOverlayProps, "isOpen" | "defaultOpen" | "onOpenChange">;
  titleId: string;
  descriptionId?: string;
}) => (
  <ModalOverlay
    isDismissable={isDismissable}
    {...overlayProps}
    className={(state) =>
      cx(
        dialogOverlay,
        panelProps.variant === "composer" && "pb-[20vh]",
        "comma-native-surface-overlay",
        state.isEntering && dialogOverlayMotion.enter,
        state.isExiting && dialogOverlayMotion.exit
      )
    }
  >
    <Modal
      className={(state) =>
        cx(
          dialogModal,
          "comma-native-surface-modal",
          state.isEntering && dialogModalMotion.enter,
          state.isExiting && dialogModalMotion.exit
        )
      }
    >
      <NativeSurfaceSuppressor />
      <OpenerFocusReturn />
      {/* A dialog stands over the whole window in the app's own scheme, and so
          does what opens from it, whatever region its trigger is in. */}
      <ThemeScopeAttributesProvider value={null}>
        <DialogSurface
          {...definedProps({ className })}
          {...definedProps({ descriptionId })}
          panelProps={panelProps}
          titleId={titleId}
        />
      </ThemeScopeAttributesProvider>
    </Modal>
  </ModalOverlay>
);

export const Dialog = ({
  isOpen,
  defaultOpen,
  onOpenChange,
  trigger,
  isDismissable = true,
  onClose,
  className,
  ...panelProps
}: DialogProps) => {
  const instanceId = useId();
  const titleId = `${instanceId}-title`;
  const descriptionId = panelProps.description
    ? `${instanceId}-description`
    : undefined;

  const handleOpenChange = (open: boolean) => {
    onOpenChange?.(open);
    if (!open) onClose?.();
  };

  if (trigger != null) {
    return (
      <DialogTrigger
        {...definedProps({ isOpen, defaultOpen, onOpenChange: handleOpenChange })}
      >
        {trigger}
        <DialogOverlay
          isDismissable={isDismissable}
          {...definedProps({ className })}
          {...definedProps({ descriptionId })}
          panelProps={panelProps}
          titleId={titleId}
        />
      </DialogTrigger>
    );
  }

  return (
    <DialogOverlay
      isDismissable={isDismissable}
      {...definedProps({ className })}
      {...definedProps({ descriptionId })}
      panelProps={panelProps}
      titleId={titleId}
      overlayProps={definedProps({
        isOpen,
        defaultOpen,
        onOpenChange: handleOpenChange,
      })}
    />
  );
};
