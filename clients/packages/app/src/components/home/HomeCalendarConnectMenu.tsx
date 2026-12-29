import { useCommaMessages } from "@comma/i18n/react";
import { CalendarIcon } from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
} from "@comma/ui/components/menu";
import {
  GoogleCalendarProviderLogo,
  OutlookProviderLogo,
} from "@comma/ui/components/provider-brand-logos";
import { type ReactNode, useRef, useState } from "react";
import { Button as AriaButton } from "react-aria-components";
import { openNativePlatformExternalUrl } from "../../nativePlatformActions";
import { usePluginInstall } from "../plugins/pluginInstall";

/** Where a person asks for a mail or calendar service Comma does not connect yet. */
const SUPPORT_EMAIL = "support@cue.surf";

/**
 * Home's "Connect calendar": a menu at the button of the calendars today's meetings
 * are read from (server `CommaWeb.UpcomingMeetings`: Google Calendar, Outlook), since
 * the Plugins catalog does not say which plugin carries one. Picking one starts that
 * plugin's install (its authorization opens in the browser), as Plugins' Add does.
 * Someone whose mailbox is neither writes to support from their mail app, the
 * message started from a template.
 */
export function HomeCalendarConnectMenu({
  children,
  className = "comma-fp-daily-inline-connect",
  icon = <CalendarIcon aria-hidden className="size-3.5" />,
  workspaceId,
}: {
  children?: ReactNode;
  className?: string;
  icon?: ReactNode;
  workspaceId: string;
}) {
  const messages = useCommaMessages();
  const { install } = usePluginInstall();
  const [open, setOpen] = useState(false);
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const openOnDownRef = useRef(false);
  const label = messages.home_daily_meetings_connect();

  const onAction = (key: string | number) => {
    if (key === "google" || key === "outlook") {
      void install({ pluginId: key, workspaceId });
    } else if (key === "other") {
      const subject = encodeURIComponent(messages.home_daily_calendar_other_subject());
      const body = encodeURIComponent(messages.home_daily_calendar_other_body());
      void openNativePlatformExternalUrl(
        `mailto:${SUPPORT_EMAIL}?subject=${subject}&body=${body}`
      );
    }
  };

  const controlledMenuProps = children
    ? {
        autoFocus: "first" as const,
        onClose: () => setOpen(false),
      }
    : {};

  const menuContent = (
    <Menu aria-label={label} onAction={onAction} {...controlledMenuProps}>
      <MenuItem
        icon={<GoogleCalendarProviderLogo />}
        id="google"
        textValue={messages.home_daily_calendar_google()}
      >
        {messages.home_daily_calendar_google()}
      </MenuItem>
      <MenuItem
        icon={<OutlookProviderLogo />}
        id="outlook"
        textValue={messages.home_daily_calendar_outlook()}
      >
        {messages.home_daily_calendar_outlook()}
      </MenuItem>
      <MenuSeparator />
      <MenuItem id="other" textValue={messages.home_daily_calendar_other()}>
        {messages.home_daily_calendar_other()}
      </MenuItem>
    </Menu>
  );

  // Whole-card mode (inside HomeWidgetGrid): use a controlled native button on click
  // rather than MenuTrigger's pointerdown press handler so dragging a card >= 4px
  // reorders it without popping the menu open on release.
  if (children) {
    return (
      <>
        <button
          aria-expanded={open}
          aria-haspopup="menu"
          aria-label={label}
          className={className}
          data-open={open ? "true" : undefined}
          data-testid="fp-daily-connect-calendar"
          onClick={(event) => {
            if (event.detail > 0 && openOnDownRef.current) {
              openOnDownRef.current = false;
              setOpen(false);
              return;
            }
            openOnDownRef.current = false;
            setOpen((current) => !current);
          }}
          onPointerDown={() => {
            openOnDownRef.current = open;
          }}
          ref={triggerRef}
          type="button"
        >
          {children}
        </button>
        <MenuPopover
          dismissControlledNonModalOnInteractOutside
          isNonModal
          isOpen={open}
          onOpenChange={setOpen}
          placement="bottom start"
          triggerRef={triggerRef}
        >
          {menuContent}
        </MenuPopover>
      </>
    );
  }

  return (
    <MenuTrigger>
      <AriaButton className={className} data-testid="fp-daily-connect-calendar">
        {icon}
        <span>{label}</span>
      </AriaButton>
      <MenuPopover placement="bottom start">{menuContent}</MenuPopover>
    </MenuTrigger>
  );
}
