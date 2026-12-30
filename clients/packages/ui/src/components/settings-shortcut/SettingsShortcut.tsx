import { useCommaMessages } from "@comma/i18n/react";
import { keycapSymbol } from "./SettingsShortcutKeycaps";
import { appKeyModifierKeycaps, detectAppKeybindingPlatform } from "./appKeybinding";
import {
  useEffect,
  useRef,
  useState,
  type FocusEvent,
  type KeyboardEvent,
} from "react";
import { CircleMinusIcon } from "../icons";
import { cx } from "../utils";

export type SettingsShortcutKey =
  | "space"
  | "comma"
  | "a"
  | "b"
  | "c"
  | "d"
  | "e"
  | "f"
  | "g"
  | "h"
  | "i"
  | "j"
  | "k"
  | "l"
  | "m"
  | "n"
  | "o"
  | "p"
  | "q"
  | "r"
  | "s"
  | "t"
  | "u"
  | "v"
  | "w"
  | "x"
  | "y"
  | "z"
  | "0"
  | "1"
  | "2"
  | "3"
  | "4"
  | "5"
  | "6"
  | "7"
  | "8"
  | "9";

export interface SettingsShortcutValue {
  key: SettingsShortcutKey;
  modifiers: {
    alt: boolean;
    control: boolean;
    meta: boolean;
    shift: boolean;
  };
}

/** One modifier tapped on its own, which a double tap of it stands for. */
export interface SettingsModifierTapValue {
  tap: keyof SettingsShortcutValue["modifiers"];
}

export type SettingsShortcutBinding = SettingsShortcutValue | SettingsModifierTapValue;

export interface SettingsShortcutProps {
  ariaLabel: string;
  className?: string;
  clearLabel?: string;
  disabled?: boolean;
  emptyLabel?: string;
  errorMessage?: string;
  onChange?: (shortcut: SettingsShortcutValue) => Promise<void> | void;
  onClear?: () => Promise<void> | void;
  /**
   * The modifiers that may be recorded alone: pressed and released with no
   * other key, one becomes the value as a tap of it.
   */
  modifierTaps?: readonly SettingsModifierTapValue["tap"][];
  onModifierTap?: (tap: SettingsModifierTapValue) => Promise<void> | void;
  recordingLabel?: string;
  value: SettingsShortcutBinding | null;
}

const physicalShortcutKey = (code: string): SettingsShortcutKey | undefined => {
  if (code === "Space") return "space";
  if (code === "Comma") return "comma";
  const letter = /^Key([A-Z])$/.exec(code)?.[1];
  if (letter) return letter.toLocaleLowerCase() as SettingsShortcutKey;

  const digit = /^Digit([0-9])$/.exec(code)?.[1];
  return digit as SettingsShortcutKey | undefined;
};

const keyText = (key: SettingsShortcutKey) =>
  key === "space" ? "Space" : key === "comma" ? "," : key.toLocaleUpperCase();

const noModifiers = { alt: false, control: false, meta: false, shift: false };

const tapModifiers = ({ tap }: SettingsModifierTapValue) => ({
  ...noModifiers,
  [tap]: true,
});

const modifierParts = (modifiers: SettingsShortcutValue["modifiers"]) => [
  ...(modifiers.control ? ["Ctrl"] : []),
  ...(modifiers.alt ? ["Alt"] : []),
  ...(modifiers.shift ? ["Shift"] : []),
  ...(modifiers.meta
    ? [{ macos: "Cmd", windows: "Win", linux: "Super" }[detectAppKeybindingPlatform()]]
    : []),
];

const shortcutParts = ({ key, modifiers }: SettingsShortcutValue) => [
  ...modifierParts(modifiers),
  keyText(key),
];

interface ShortcutKeycap {
  id: string;
  text: string;
}

type ShortcutCaptureState =
  | { kind: "idle" }
  | { keycaps?: ShortcutKeycap[]; kind: "editing" }
  | {
      code: string;
      keycaps: ShortcutKeycap[];
      kind: "preview";
      shortcut: SettingsShortcutValue;
    };

// As this machine names them: ⌃⌥⇧⌘ on macOS, Ctrl Alt Shift Win elsewhere.
const modifierKeycaps = (
  modifiers: SettingsShortcutValue["modifiers"]
): ShortcutKeycap[] => {
  const ids = (["control", "alt", "shift", "meta"] as const).filter(
    (id) => modifiers[id]
  );
  const texts = appKeyModifierKeycaps(modifiers);
  return ids.map((id, index) => ({ id, text: texts[index]! }));
};

const shortcutKeycaps = ({ key, modifiers }: SettingsShortcutValue) => [
  ...modifierKeycaps(modifiers),
  { id: `key-${key}`, text: keyText(key) },
];

const emptyShortcutKeycaps: ShortcutKeycap[] = [
  { id: "empty-0", text: "-" },
  { id: "empty-1", text: "-" },
];

const valueKeycaps = (value: SettingsShortcutBinding | null) =>
  value === null
    ? emptyShortcutKeycaps
    : "tap" in value
      ? modifierKeycaps(tapModifiers(value))
      : shortcutKeycaps(value);

const shortcutModifiers = (event: KeyboardEvent<HTMLButtonElement>) => ({
  alt: event.altKey,
  control: event.ctrlKey,
  meta: event.metaKey,
  shift: event.shiftKey,
});

const hasPrimaryModifier = (modifiers: SettingsShortcutValue["modifiers"]) =>
  modifiers.alt || modifiers.control || modifiers.meta;

const isModifierKey = (event: KeyboardEvent<HTMLButtonElement>) =>
  event.key === "Alt" ||
  event.key === "Control" ||
  event.key === "Meta" ||
  event.key === "Shift";

const modifierKeys: Partial<Record<string, SettingsModifierTapValue["tap"]>> = {
  Alt: "alt",
  Control: "control",
  Meta: "meta",
  Shift: "shift",
};

const modifierOfKey = (key: string) => modifierKeys[key];

export const formatSettingsShortcut = (shortcut: SettingsShortcutBinding) =>
  "tap" in shortcut
    ? modifierParts(tapModifiers(shortcut)).join(" + ")
    : shortcutParts(shortcut).join(" + ");

export const SettingsShortcut = ({
  ariaLabel,
  className,
  clearLabel: clearLabelProp,
  disabled = false,
  emptyLabel: emptyLabelProp,
  errorMessage,
  onChange,
  onClear,
  modifierTaps = [],
  onModifierTap,
  recordingLabel: recordingLabelProp,
  value,
}: SettingsShortcutProps) => {
  const messages = useCommaMessages();
  const clearLabel: string = clearLabelProp ?? messages.settings_clear_shortcut();
  const emptyLabel: string = emptyLabelProp ?? messages.settings_shortcut_empty();
  const recordingLabel: string =
    recordingLabelProp ?? messages.settings_press_shortcut();
  const [capture, setCapture] = useState<ShortcutCaptureState>({ kind: "idle" });
  const [optimisticValue, setOptimisticValue] = useState<
    { value: SettingsShortcutBinding | null } | undefined
  >();
  const commitOperationRef = useRef(0);
  // The one modifier held so far with nothing else, which a release records as a tap.
  const loneModifierRef = useRef<SettingsModifierTapValue["tap"] | undefined>(
    undefined
  );
  const controlRef = useRef<HTMLButtonElement>(null);
  const pending = optimisticValue !== undefined;
  const controlDisabled = disabled || pending;
  const nativeDisabled = disabled && !pending;
  const recording = capture.kind !== "idle" && !controlDisabled;
  const displayedValue = optimisticValue === undefined ? value : optimisticValue.value;
  const keycaps = !recording
    ? valueKeycaps(displayedValue)
    : (capture.keycaps ?? valueKeycaps(displayedValue));
  const visualState =
    recording && capture.kind === "editing"
      ? "editing"
      : recording && capture.kind === "preview"
        ? "recording"
        : errorMessage
          ? "error"
          : controlDisabled
            ? "disabled"
            : "idle";
  const showClear =
    recording &&
    capture.kind === "editing" &&
    displayedValue !== null &&
    onClear !== undefined;

  useEffect(() => {
    if (!disabled) return;

    setCapture((current) => (current.kind === "idle" ? current : { kind: "idle" }));
  }, [disabled]);

  const trackOptimisticValue = (
    nextValue: SettingsShortcutBinding | null,
    changeResult: Promise<void> | void
  ) => {
    const operation = ++commitOperationRef.current;
    if (changeResult !== undefined) {
      setOptimisticValue({ value: nextValue });
      const finishCommit = () => {
        if (commitOperationRef.current === operation) {
          setOptimisticValue(undefined);
        }
      };
      void changeResult.then(finishCommit, finishCommit);
    } else {
      setOptimisticValue(undefined);
    }
  };

  const clearShortcut = () => {
    if (controlDisabled || !onClear || displayedValue === null) return;

    trackOptimisticValue(null, onClear());
    setCapture({ kind: "idle" });
    controlRef.current?.focus();
  };

  const handleKeyDown = (event: KeyboardEvent<HTMLButtonElement>) => {
    if (controlDisabled || !recording) return;
    if (event.key === "Tab") return;

    event.preventDefault();
    event.stopPropagation();
    if (event.key === "Escape") {
      setCapture({ kind: "idle" });
      return;
    }

    if (
      (event.key === "Backspace" || event.key === "Delete") &&
      !event.altKey &&
      !event.ctrlKey &&
      !event.metaKey &&
      !event.shiftKey
    ) {
      clearShortcut();
      return;
    }

    const modifiers = shortcutModifiers(event);
    const pressed = modifierOfKey(event.key);
    loneModifierRef.current =
      pressed !== undefined &&
      Object.values(modifiers).filter(Boolean).length === 1 &&
      modifiers[pressed]
        ? pressed
        : undefined;
    if (isModifierKey(event)) {
      const modifierPreviewKeycaps = modifierKeycaps(modifiers);
      if (capture.kind === "preview" && modifierPreviewKeycaps.length > 0) return;

      setCapture({
        kind: "editing",
        ...(modifierPreviewKeycaps.length > 0
          ? { keycaps: modifierPreviewKeycaps }
          : {}),
      });
      return;
    }

    const key = physicalShortcutKey(event.code);
    if (!hasPrimaryModifier(modifiers)) {
      setCapture({ kind: "editing" });
      return;
    }
    if (!key) return;

    const shortcut = { key, modifiers };
    setCapture({
      code: event.code,
      keycaps: shortcutKeycaps(shortcut),
      kind: "preview",
      shortcut,
    });
  };

  const handleKeyUp = (event: KeyboardEvent<HTMLButtonElement>) => {
    if (controlDisabled || !recording) return;

    event.preventDefault();
    event.stopPropagation();

    const lone = loneModifierRef.current;
    loneModifierRef.current = undefined;
    if (
      lone !== undefined &&
      lone === modifierOfKey(event.key) &&
      modifierTaps.includes(lone) &&
      !Object.values(shortcutModifiers(event)).some(Boolean)
    ) {
      const tap = { tap: lone };
      trackOptimisticValue(tap, onModifierTap?.(tap));
      setCapture({ kind: "idle" });
      return;
    }

    if (isModifierKey(event)) {
      const modifierPreviewKeycaps = modifierKeycaps(shortcutModifiers(event));
      if (capture.kind === "preview" && modifierPreviewKeycaps.length > 0) return;

      setCapture({
        kind: "editing",
        ...(modifierPreviewKeycaps.length > 0
          ? { keycaps: modifierPreviewKeycaps }
          : {}),
      });
      return;
    }
    if (capture.kind !== "preview" || capture.code !== event.code) return;

    trackOptimisticValue(capture.shortcut, onChange?.(capture.shortcut));
    setCapture({ kind: "idle" });
  };

  const handleControlBlur = (event: FocusEvent<HTMLDivElement>) => {
    if (event.currentTarget.contains(event.relatedTarget as Node | null)) return;
    setCapture({ kind: "idle" });
  };

  return (
    <div className="settings-shortcut-field">
      <div className="settings-shortcut__control" onBlur={handleControlBlur}>
        <button
          aria-busy={pending || undefined}
          aria-disabled={controlDisabled || undefined}
          aria-label={`${ariaLabel}: ${
            recording
              ? recordingLabel
              : displayedValue === null
                ? emptyLabel
                : formatSettingsShortcut(displayedValue)
          }`}
          aria-pressed={recording}
          className={cx("settings-shortcut", className)}
          data-no-press-feedback
          data-pending={pending ? "true" : undefined}
          data-slot="settings-shortcut"
          data-state={visualState}
          disabled={nativeDisabled}
          onClick={() => {
            if (controlDisabled) return;
            loneModifierRef.current = undefined;
            setCapture((current) =>
              current.kind === "idle" ? { kind: "editing" } : current
            );
          }}
          onKeyDown={handleKeyDown}
          onKeyUp={handleKeyUp}
          ref={controlRef}
          type="button"
        >
          <span aria-hidden="true" className="settings-shortcut__keycaps">
            {keycaps.map((keycap) => (
              <span className="settings-shortcut__keycap-shell" key={keycap.id}>
                <kbd className="settings-shortcut__keycap">
                  {keycapSymbol(keycap.text)}
                </kbd>
              </span>
            ))}
          </span>
        </button>
        {showClear ? (
          <button
            aria-label={clearLabel}
            className="settings-shortcut__clear"
            data-no-press-feedback
            data-slot="settings-shortcut-clear"
            onClick={clearShortcut}
            title={clearLabel}
            type="button"
          >
            <CircleMinusIcon className="settings-shortcut__clear-icon" />
          </button>
        ) : null}
      </div>
      {errorMessage && !recording ? (
        <p className="settings-shortcut__error" role="alert">
          {errorMessage}
        </p>
      ) : null}
    </div>
  );
};
