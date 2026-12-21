import type { ComponentPropsWithoutRef } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "../Button";
import { WindowCursorIcon } from "../icons";
import { cx } from "../utils";

export type RightSidebarAgentControlToolbarProps = Omit<
  ComponentPropsWithoutRef<"div">,
  "children"
> & {
  /** Whether an agent is actively driving this surface or the user has taken over. */
  agentControl: "agent" | "human";
  disabled?: boolean | undefined;
  onReturnControl?: (() => void) | undefined;
  onTakeControl?: (() => void) | undefined;
  variant?: "inline" | "floating" | undefined;
};

export type RightSidebarBrowserControlToolbarProps =
  RightSidebarAgentControlToolbarProps;

/**
 * Control strip for browser or remote-screen surfaces while an agent is
 * operating or the user has explicitly taken control. Supports a full-width
 * inline strip (`"inline"`, default) and a compact bottom-floating pill
 * (`"floating"`). Disappears completely when idle.
 */
export const RightSidebarAgentControlToolbar = ({
  agentControl,
  className,
  disabled = false,
  onReturnControl,
  onTakeControl,
  variant = "inline",
  ...divProps
}: RightSidebarAgentControlToolbarProps) => {
  const messages = useCommaMessages();
  const isAgent = agentControl === "agent";
  const isFloating = variant === "floating";
  const statusLabel = isAgent
    ? messages.chat_browser_status_agent()
    : messages.chat_browser_status_human();
  const action =
    isAgent && onTakeControl
      ? {
          hierarchy: "secondary-gray" as const,
          label: messages.chat_browser_take_control(),
          onPress: onTakeControl,
        }
      : !isAgent && onReturnControl
        ? {
            hierarchy: "secondary-color" as const,
            label: messages.chat_browser_return_control(),
            onPress: onReturnControl,
          }
        : undefined;

  return (
    <div
      {...divProps}
      aria-label={divProps["aria-label"] ?? statusLabel}
      className={cx(
        "comma-right-sidebar-browser-control-toolbar",
        isFloating
          ? "inline-flex h-10 w-fit max-w-full shrink-0 items-center gap-lg rounded-full bg-popup-primary pl-xl pr-sm shadow-[0_0_0_var(--border-width-0-5)_var(--color-border-primary),var(--shadow-lg)]"
          : "flex h-10 shrink-0 items-center justify-between gap-md bg-secondary px-lg shadow-[inset_0_-0.5px_0_0_var(--color-border-primary)]",
        className
      )}
      data-agent-control={agentControl}
      data-slot="right-sidebar-browser-control-toolbar"
      data-variant={variant}
      role="toolbar"
    >
      <div className="flex min-w-0 items-center gap-sm text-xs font-medium text-secondary">
        {!isAgent ? (
          <WindowCursorIcon className="size-3.5 shrink-0 text-utility-brand-400" />
        ) : null}
        <output
          className={cx(
            "min-w-0 truncate",
            isAgent ? "comma-shiny-text" : "text-primary"
          )}
        >
          {statusLabel}
        </output>
      </div>

      {action ? (
        <Button
          className={
            isFloating
              ? "h-7 shrink-0 rounded-full px-lg text-xs"
              : "h-7 shrink-0 rounded-sm px-md text-xs"
          }
          hierarchy={action.hierarchy}
          isDisabled={disabled}
          onPress={action.onPress}
          size="small"
        >
          {action.label}
        </Button>
      ) : null}
    </div>
  );
};

export const RightSidebarBrowserControlToolbar = RightSidebarAgentControlToolbar;
