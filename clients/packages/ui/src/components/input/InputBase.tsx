import {
  createContext,
  useContext,
  useMemo,
  useRef,
  type ReactNode,
  type Ref,
} from "react";
import { mergeRefs } from "react-aria";
import type { GroupProps, InputProps as AriaInputProps } from "react-aria-components";
import { Group as AriaGroup, Input as AriaInput } from "react-aria-components";
import { cx, definedProps, sortCx } from "../utils";

export type InputBaseSize = "sm" | "md";

type TextFieldContextValue = {
  size?: InputBaseSize;
  wrapperClassName?: string;
  inputClassName?: string;
  iconClassName?: string;
};

export const TextFieldContext = createContext<TextFieldContextValue>({});

type InputBaseProps = Omit<AriaInputProps, "size"> &
  Pick<GroupProps, "isInvalid" | "isDisabled"> & {
    ref?: Ref<HTMLInputElement>;
    size?: InputBaseSize;
    leadingIcon?: ReactNode;
    /** Fixed text the value continues (`comma.surf/`), in the field before it; a press on it puts the caret in the field. */
    leadingText?: ReactNode;
    trailingIcon?: ReactNode;
    suppressFocusRing?: boolean;
    wrapperClassName?: string;
    inputClassName?: string;
    iconClassName?: string;
  };

export const InputBase = ({
  size = "md",
  isInvalid,
  isDisabled,
  leadingIcon,
  leadingText,
  trailingIcon,
  suppressFocusRing = false,
  placeholder,
  wrapperClassName,
  inputClassName,
  iconClassName,
  ref,
  ...inputProps
}: InputBaseProps) => {
  const context = useContext(TextFieldContext);
  // The leading text puts the caret in this input, wherever the input sits in the field.
  const inputRef = useRef<HTMLInputElement>(null);
  const mergedRef = useMemo(() => (ref ? mergeRefs(inputRef, ref) : inputRef), [ref]);
  const inputSize = context.size ?? size;
  const hasLeadingIcon = Boolean(leadingIcon);
  const hasTrailingIcon = Boolean(trailingIcon);

  const sizes = sortCx({
    sm: {
      text: "text-sm",
      root: cx(
        "px-3 py-2 text-sm",
        hasLeadingIcon && "pl-9",
        hasTrailingIcon && "pr-9"
      ),
      iconLeading: "left-3",
      iconTrailing: "right-3",
      leadingText: "pl-3",
      height: "min-h-9",
    },
    md: {
      text: "text-sm",
      root: cx(
        "px-3.5 py-2 text-sm",
        hasLeadingIcon && "pl-10",
        hasTrailingIcon && "pr-10"
      ),
      iconLeading: "left-3.5",
      iconTrailing: "right-3.5",
      leadingText: "pl-3.5",
      height: "min-h-10",
    },
  });

  return (
    <AriaGroup
      {...definedProps({
        isDisabled,
        isInvalid,
      })}
      className={({ isFocusWithin, isDisabled: disabled, isInvalid: invalid }) =>
        cx(
          "group/input relative flex w-full min-w-0 items-center rounded-md bg-primary shadow-xs ring-1 ring-primary ring-inset transition-shadow",
          sizes[inputSize].height,
          isFocusWithin &&
            !disabled &&
            !suppressFocusRing &&
            "ring-2 ring-border-brand shadow-focus-brand-shadow-xs",
          disabled && "cursor-not-allowed bg-disabled opacity-60",
          invalid && "ring-error",
          invalid &&
            isFocusWithin &&
            !suppressFocusRing &&
            "ring-2 ring-error-solid shadow-focus-error-shadow-xs",
          context.wrapperClassName,
          wrapperClassName
        )
      }
    >
      {leadingIcon && (
        <span
          className={cx(
            "comma-icon-slot pointer-events-none absolute inline-flex size-4 items-center justify-center text-quaternary [&>svg]:size-full",
            sizes[inputSize].iconLeading,
            context.iconClassName,
            iconClassName
          )}
        >
          {leadingIcon}
        </span>
      )}
      {leadingText != null && (
        // oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer shortcut only: the text is part of the field's look, the input keeps focus and keyboard.
        <span
          aria-hidden="true"
          className={cx(
            "shrink-0 cursor-text select-none whitespace-nowrap text-tertiary",
            sizes[inputSize].text,
            sizes[inputSize].leadingText
          )}
          onMouseDown={(event) => {
            event.preventDefault();
            inputRef.current?.focus();
          }}
        >
          {leadingText}
        </span>
      )}
      <AriaInput
        {...inputProps}
        ref={mergedRef}
        {...definedProps({ placeholder })}
        className={cx(
          "w-full min-w-0 bg-transparent text-primary outline-none placeholder:text-placeholder disabled:cursor-not-allowed disabled:text-disabled",
          sizes[inputSize].root,
          leadingText != null && "pl-0",
          context.inputClassName,
          inputClassName
        )}
      />
      {trailingIcon && (
        <span
          className={cx(
            "pointer-events-none absolute text-quaternary",
            sizes[inputSize].iconTrailing
          )}
        >
          {trailingIcon}
        </span>
      )}
    </AriaGroup>
  );
};
