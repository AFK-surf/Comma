import type { ComponentType } from "react";
import { DropboxProviderLogo } from "./DropboxProviderLogo";
import { FeishuProviderLogo } from "./FeishuProviderLogo";
import { FigmaProviderLogo } from "./FigmaProviderLogo";
import { HubSpotProviderLogo } from "./HubSpotProviderLogo";
import { JiraProviderLogo } from "./JiraProviderLogo";
import {
  GoogleMeetProviderLogo,
  MicrosoftTeamsProviderLogo,
  ZoomProviderLogo,
} from "./MeetingPlatformLogos";
import {
  GithubProviderLogo,
  GmailProviderLogo,
  GoogleCalendarProviderLogo,
  GoogleDriveProviderLogo,
  GoogleProviderLogo,
  LinearProviderLogo,
  NotionProviderLogo,
  OutlookProviderLogo,
  SlackProviderLogo,
  type ProviderBrandLogoProps,
} from "./ProviderBrandLogos";
import { StillfailProviderLogo } from "./StillfailProviderLogo";
import { StripeProviderLogo } from "./StripeProviderLogo";
import { TelegramProviderLogo } from "./TelegramProviderLogo";
import { WeChatProviderLogo } from "./WeChatProviderLogo";

/**
 * The logos a generated view can name as an `icon`, by the names it gives them
 * (chat-contract viewTree.ts `VIEW_BRANDS`). The phones' frame carries the same
 * ones as markup: run `export:view-logos` after a change. Pion: `duv_brand`.
 */
export const viewBrandLogos = {
  github: GithubProviderLogo,
  linear: LinearProviderLogo,
  slack: SlackProviderLogo,
  notion: NotionProviderLogo,
  figma: FigmaProviderLogo,
  stripe: StripeProviderLogo,
  google: GoogleProviderLogo,
  gmail: GmailProviderLogo,
  "google-calendar": GoogleCalendarProviderLogo,
  "google-drive": GoogleDriveProviderLogo,
  "google-meet": GoogleMeetProviderLogo,
  zoom: ZoomProviderLogo,
  "microsoft-teams": MicrosoftTeamsProviderLogo,
  outlook: OutlookProviderLogo,
  telegram: TelegramProviderLogo,
  wechat: WeChatProviderLogo,
  feishu: FeishuProviderLogo,
  dropbox: DropboxProviderLogo,
  hubspot: HubSpotProviderLogo,
  jira: JiraProviderLogo,
  monoid: StillfailProviderLogo,
} satisfies Record<string, ComponentType<ProviderBrandLogoProps>>;
