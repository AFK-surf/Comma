import { useId } from "react";
import {
  SegmentedIndicator,
  useSegmentedIndicator,
} from "../Button/SegmentedIndicator";
import { ChevronRightSmallIcon } from "../icons";
import { InputField } from "../input";
import { cx, definedProps } from "../utils";
import { DialogActions, DialogCloseButton } from "./DialogActions";
import {
  dialogComposeHeader,
  dialogComposerHeader,
  dialogComposerTitle,
  dialogComposeTitle,
  dialogContentGroup,
  dialogDescription,
  dialogHeader,
  dialogTitle,
} from "./styles";
import type { DialogPanelProps } from "./types";

interface DialogPanelInternalProps extends DialogPanelProps {
  titleId?: string;
  descriptionId?: string;
}

export const DialogPanel = ({
  title,
  description,
  titleId,
  descriptionId,
  showCloseButton = false,
  variant = "default",
  activeTabKey,
  titleLeading,
  titleTrailing,
  input,
  onClose,
  actions,
  children,
}: DialogPanelInternalProps) => {
  const instanceId = useId();
  const resolvedTitleId = titleId ?? `${instanceId}-title`;
  const resolvedDescriptionId = description
    ? (descriptionId ?? `${instanceId}-description`)
    : undefined;
  const {
    containerRef: composerTrackRef,
    indicatorRef: composerIndicatorRef,
    ready: composerIndicatorReady,
  } = useSegmentedIndicator<HTMLDivElement>(activeTabKey, {
    enabled: variant === "composer" && activeTabKey !== undefined,
  });

  if (variant === "composer")
    return (
      <>
        <div
          className={cx(dialogComposerHeader, "comma-segmented-track")}
          data-segmented-ready={composerIndicatorReady ? "true" : "false"}
          ref={composerTrackRef}
        >
          {activeTabKey !== undefined ? (
            <SegmentedIndicator
              className="rounded-full border-[0.5px] border-primary bg-fg-button shadow-xs"
              indicatorRef={composerIndicatorRef}
            />
          ) : null}
          {title ? (
            <h2
              id={resolvedTitleId}
              className={cx(
                dialogComposerTitle,
                typeof title === "string" && "truncate"
              )}
            >
              {title}
            </h2>
          ) : null}
          {titleLeading ? (
            <>
              {title ? (
                <span
                  aria-hidden="true"
                  className="relative z-[1] mx-xxs h-3.5 w-px shrink-0 bg-border-primary"
                />
              ) : null}
              <div className="flex min-w-0 shrink items-center gap-xs">
                {titleLeading}
              </div>
            </>
          ) : null}
          {titleTrailing ? (
            <div className="ml-auto flex shrink-0 items-center text-xs text-secondary">
              {titleTrailing}
            </div>
          ) : null}
          {showCloseButton ? (
            <DialogCloseButton
              className={cx(!titleTrailing && "ml-auto", "static")}
              compact
              {...definedProps({ onPress: onClose })}
            />
          ) : null}
        </div>
        {children}
        <DialogActions {...definedProps({ actions })} />
      </>
    );

  if (variant === "compose")
    return (
      <>
        {showCloseButton ? (
          <DialogCloseButton compact {...definedProps({ onPress: onClose })} />
        ) : null}
        <div className={cx(dialogComposeHeader, showCloseButton && "pr-4xl")}>
          {titleLeading ? (
            <>
              {titleLeading}
              <ChevronRightSmallIcon
                aria-hidden="true"
                className="size-4 shrink-0 text-quaternary"
              />
            </>
          ) : null}
          <h2
            id={resolvedTitleId}
            // A chip as title keeps its focus ring: only words are cut short.
            className={cx(dialogComposeTitle, typeof title === "string" && "truncate")}
          >
            {title}
          </h2>
          {titleTrailing ? (
            <div className="ml-auto flex shrink-0 items-center text-xs text-secondary">
              {titleTrailing}
            </div>
          ) : null}
        </div>
        {children}
        <DialogActions {...definedProps({ actions })} />
      </>
    );

  const body =
    variant === "input" && input ? (
      <InputField {...input} suppressFocusRing className="w-full" />
    ) : (
      children
    );

  return (
    <>
      {showCloseButton ? (
        <DialogCloseButton {...definedProps({ onPress: onClose })} />
      ) : null}
      <div className={dialogContentGroup}>
        <div className={cx(dialogHeader, showCloseButton && "pr-4xl")}>
          <h2 id={resolvedTitleId} className={dialogTitle}>
            {title}
          </h2>
          {description && (
            <p id={resolvedDescriptionId} className={dialogDescription}>
              {description}
            </p>
          )}
        </div>
        {body}
      </div>
      <DialogActions {...definedProps({ actions })} />
    </>
  );
};

export const dialogPanelShellClass = "relative w-dialog-default max-w-full";
