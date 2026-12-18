import type { ReactNode } from "react";
import type { ButtonHierarchy } from "../Button";
import type { InputFieldProps } from "../input";

export type DialogShortcut = "esc" | "enter" | "mod+enter";

/** Keycap palette — `onPrimary` is the white overlay used on brand-filled buttons; `disabled` reads on disabled fills. */
export type DialogShortcutTone = "default" | "onPrimary" | "disabled";

export interface DialogAction {
  label: string;
  onPress?: () => void;
  hierarchy?: ButtonHierarchy;
  /** Renders the button disabled and takes it out of the Enter shortcut. */
  disabled?: boolean;
  /** On its way: the button spins where its icon is and takes no press or shortcut until it is not. */
  pending?: boolean;
  /** Footer shortcut badge rendered as a trailing icon. Defaults: secondary-gray → esc, primary/destructive → enter. */
  shortcut?: DialogShortcut | false;
  /** `false` keeps the shortcut working and shows no keycap for it (a quiet confirmation in a side panel). */
  keycap?: boolean;
  /** Sits at the footer's leading edge, apart from the actions that end the dialog (a way to get help). */
  leading?: boolean;
}

export type DialogInputProps = Pick<
  InputFieldProps,
  | "label"
  | "aria-label"
  | "placeholder"
  | "hint"
  | "leadingText"
  | "errorMessage"
  | "destructive"
  | "value"
  | "defaultValue"
  | "onChange"
  | "name"
  | "type"
  | "required"
  | "autoFocus"
  | "disabled"
  | "maxLength"
>;

export interface DialogPanelProps {
  /** Accessible label for the dialog when `title` is a custom non-text control bar. */
  "aria-label"?: string;
  /** Text; compose's may be a menu that switches what the window makes. */
  title: ReactNode;
  /** Plain text, or marked-up text when part of it must not wrap (a path). */
  description?: ReactNode;
  /** Show the top-right close button. Defaults to false. */
  showCloseButton?: boolean;
  /**
   * `compose` makes something new, as Linear's New issue: a breadcrumb title row
   * (`titleLeading` › title) over a body that brings its own fields and footer.
   * `composer` uses the two-tier chrome header + nested inner composer card layout.
   */
  variant?: "default" | "input" | "compose" | "composer";
  /** composer: active tab key driving the sliding pill indicator across the header track. */
  activeTabKey?: string | undefined;
  /** compose: where the new item goes (a chip), before the title. */
  titleLeading?: ReactNode;
  /** compose: subtle trailing metadata aligned to the right of the title row. */
  titleTrailing?: ReactNode;
  input?: DialogInputProps;
  onClose?: () => void;
  actions?: DialogAction[];
  children?: ReactNode;
}

export interface DialogProps extends DialogPanelProps {
  /** Controlled open state. */
  isOpen?: boolean;
  /** Uncontrolled initial open state. */
  defaultOpen?: boolean;
  /** Called when the dialog opens or closes. */
  onOpenChange?: (isOpen: boolean) => void;
  /** Optional trigger rendered before the overlay (uses DialogTrigger internally). */
  trigger?: ReactNode;
  /** Close when clicking the backdrop or pressing Escape. Defaults to true. */
  isDismissable?: boolean;
  className?: string;
}
