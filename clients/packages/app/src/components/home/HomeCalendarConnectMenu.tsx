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
export function HomeCalendarConnectMenu({ workspaceId }: { workspaceId: string }) {
  const messages = useCommaMessages();
  const { install } = usePluginInstall();
  const label = messages.home_daily_meetings_connect();
  return (
    <MenuTrigger>
      <AriaButton
        className="comma-fp-daily-inline-connect"
        data-testid="fp-daily-connect-calendar"
      >
        <CalendarIcon aria-hidden className="size-3.5" />
        <span>{label}</span>
      </AriaButton>
      <MenuPopover placement="bottom start">
        <Menu
          aria-label={label}
          onAction={(key) => {
            if (key === "google" || key === "outlook") {
              void install({ pluginId: key, workspaceId });
            } else if (key === "other") {
              const subject = encodeURIComponent(
                messages.home_daily_calendar_other_subject()
              );
              const body = encodeURIComponent(
                messages.home_daily_calendar_other_body()
              );
              void openNativePlatformExternalUrl(
                `mailto:${SUPPORT_EMAIL}?subject=${subject}&body=${body}`
              );
            }
          }}
        >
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
      </MenuPopover>
    </MenuTrigger>
  );
}
