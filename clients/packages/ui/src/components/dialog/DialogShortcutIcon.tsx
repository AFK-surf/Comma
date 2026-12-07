import {
  detectAppKeybindingPlatform,
  type AppKeybindingPlatform,
} from "../settings-shortcut";
import { cx } from "../utils";
import { DialogEnterIcon } from "./DialogShortcutIcons";
import {
  dialogShortcutComboGroup,
  dialogShortcutComboKey,
  dialogShortcutKey,
  dialogShortcutKeyTone,
} from "./styles";
import type { DialogShortcut, DialogShortcutTone } from "./types";

type DialogShortcutIconProps = {
  shortcut: DialogShortcut;
  /** Chip palette. `onPrimary` is the white overlay used on brand-filled buttons; `disabled` reads on disabled fills. */
  tone?: DialogShortcutTone;
  /** Override platform detection for modifier symbols (`⌘` on macOS, `Ctrl` elsewhere). */
  platform?: AppKeybindingPlatform;
  className?: string;
};

/** Figma dialog footer shortcuts — keycaps rendered inside the action buttons. */
export const DialogShortcutIcon = ({
  shortcut,
  tone = "default",
  platform,
  className,
}: DialogShortcutIconProps) => {
  if (shortcut === "mod+enter") {
    const resolvedPlatform = platform ?? detectAppKeybindingPlatform();
    const modifier = resolvedPlatform === "macos" ? "⌘" : "Ctrl";
    const keycapClass = cx(dialogShortcutComboKey, dialogShortcutKeyTone[tone]);
    return (
      <span
        aria-hidden
        className={cx(dialogShortcutComboGroup, className)}
        data-slot="dialog-shortcut"
      >
        <kbd className={cx(keycapClass, modifier.length > 1 ? "px-xs" : "px-xxs")}>
          {modifier}
        </kbd>
        <kbd className={cx(keycapClass, "px-xxs")}>
          <DialogEnterIcon className="size-3.5 translate-y-px" />
        </kbd>
      </span>
    );
  }

  return (
    <span
      aria-hidden
      className={cx(dialogShortcutKey, dialogShortcutKeyTone[tone], className)}
      data-slot="dialog-shortcut"
    >
      {shortcut === "esc" ? (
        "ESC"
      ) : (
        <DialogEnterIcon className="size-full translate-y-px" />
      )}
    </span>
  );
};
