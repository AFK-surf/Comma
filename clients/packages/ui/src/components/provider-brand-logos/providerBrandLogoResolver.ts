import { WeChatProviderLogo } from "./WeChatProviderLogo";
import { WeComProviderLogo } from "./WeComProviderLogo";
import { createElement, type ComponentType } from "react";
import { LarkProviderLogo } from "./LarkProviderLogo";
import { FeishuProviderLogo } from "./FeishuProviderLogo";
import { FastmailProviderLogo } from "./FastmailProviderLogo";
import { BlenderProviderLogo } from "./BlenderProviderLogo";
import { CanvaProviderLogo } from "./CanvaProviderLogo";
import { DropboxProviderLogo } from "./DropboxProviderLogo";
import { HubSpotProviderLogo } from "./HubSpotProviderLogo";
import { PostHogProviderLogo } from "./PostHogProviderLogo";
import { StillfailProviderLogo } from "./StillfailProviderLogo";
import { StripeProviderLogo } from "./StripeProviderLogo";
import { TelegramProviderLogo } from "./TelegramProviderLogo";
import { SignalProviderLogo } from "./SignalProviderLogo";
import {
  FaceTimeProviderLogo,
  GoogleMeetAppTileLogo,
  meetingAppTile,
  MicrosoftTeamsAppTileLogo,
  ZoomAppTileLogo,
} from "./MeetingPlatformLogos";
import { XBrandIcon } from "../icons";
import {
  AmapProviderLogo,
  BaiduMapsProviderLogo,
  DidiProviderLogo,
  FeishuProjectProviderLogo,
  FlomoProviderLogo,
  GiteeProviderLogo,
  LuckinProviderLogo,
  MeegleProviderLogo,
  PixsoProviderLogo,
  QccProviderLogo,
  TencentDocsProviderLogo,
  TencentMapsProviderLogo,
  ZhipuProviderLogo,
} from "./ChinaServiceProviderLogos";
import {
  AppStoreConnectProviderLogo,
  GithubProviderLogo,
  GmailProviderLogo,
  GoogleCalendarProviderLogo,
  GoogleColabProviderLogo,
  GoogleDriveProviderLogo,
  GoogleProviderLogo,
  LinearProviderLogo,
  NotionProviderLogo,
  OutlookProviderLogo,
  SlackProviderLogo,
  type ProviderBrandLogoProps,
} from "./ProviderBrandLogos";

type ProviderBrandLogoComponent = ComponentType<ProviderBrandLogoProps>;

const providerBrandLogos: Record<string, ProviderBrandLogoComponent> = {
  amap: AmapProviderLogo,
  appstoreconnect: AppStoreConnectProviderLogo,
  baidumaps: BaiduMapsProviderLogo,
  blender: BlenderProviderLogo,
  canva: CanvaProviderLogo,
  colab: GoogleColabProviderLogo,
  didi: DidiProviderLogo,
  dropbox: DropboxProviderLogo,
  fastmail: FastmailProviderLogo,
  feishu: FeishuProviderLogo,
  feishuproject: FeishuProjectProviderLogo,
  flomo: FlomoProviderLogo,
  lark: LarkProviderLogo,
  gmail: GmailProviderLogo,
  gitee: GiteeProviderLogo,
  github: GithubProviderLogo,
  google: GoogleProviderLogo,
  googlecalendar: GoogleCalendarProviderLogo,
  googlecolab: GoogleColabProviderLogo,
  googledrive: GoogleDriveProviderLogo,
  googleworkspace: GoogleProviderLogo,
  hubspot: HubSpotProviderLogo,
  linear: LinearProviderLogo,
  luckin: LuckinProviderLogo,
  meegle: MeegleProviderLogo,
  monoid: StillfailProviderLogo,
  notion: NotionProviderLogo,
  outlook: OutlookProviderLogo,
  pixso: PixsoProviderLogo,
  posthog: PostHogProviderLogo,
  qcc: QccProviderLogo,
  signal: SignalProviderLogo,
  slack: SlackProviderLogo,
  stillfail: StillfailProviderLogo,
  stripe: StripeProviderLogo,
  telegram: TelegramProviderLogo,
  tencentdocs: TencentDocsProviderLogo,
  tencentmaps: TencentMapsProviderLogo,
  wechat: WeChatProviderLogo,
  wecom: WeComProviderLogo,
  x: ({ className }) =>
    createElement(XBrandIcon, className === undefined ? {} : { className }),
  zhipusearch: ZhipuProviderLogo,
};

/** Every brand key with a logo, normalized as `normalizeProviderBrandName` returns it. */
export const providerBrandLogoNames = Object.keys(providerBrandLogos);

export function normalizeProviderBrandName(value: string | null | undefined) {
  return value
    ?.trim()
    .toLowerCase()
    .replaceAll(/[^a-z0-9]/g, "");
}

const own = <T>(map: Record<string, T>, key: string) =>
  Object.hasOwn(map, key) ? map[key] : undefined;

export function resolveProviderBrandLogo(value: string | null | undefined) {
  const normalizedName = normalizeProviderBrandName(value);
  return normalizedName ? own(providerBrandLogos, normalizedName) : undefined;
}

const meetingPlatformLogos: Record<string, ProviderBrandLogoComponent> = {
  facetime: FaceTimeProviderLogo,
  googlemeet: GoogleMeetAppTileLogo,
  microsoftteams: MicrosoftTeamsAppTileLogo,
  teams: MicrosoftTeamsAppTileLogo,
  zoom: ZoomAppTileLogo,
};

// Meeting apps that are also providers (Slack, Feishu, Lark): their bare
// 24-unit logos, which carry their own margin, on an app tile, made once.
const providerAppTiles = new Map<string, ProviderBrandLogoComponent>();

/**
 * A meeting app's mark, on an app tile like the native app icons it stands in
 * for, by the name meeting detection gives it ("Google Meet", "Microsoft
 * Teams"); else the provider logo of that name (Slack, Feishu) on one.
 */
export function resolveMeetingPlatformLogo(value: string | null | undefined) {
  const normalizedName = normalizeProviderBrandName(value);
  if (!normalizedName) return undefined;
  const platform = own(meetingPlatformLogos, normalizedName);
  if (platform) return platform;
  const provider = own(providerBrandLogos, normalizedName);
  if (!provider) return undefined;
  let tile = providerAppTiles.get(normalizedName);
  if (!tile) {
    tile = meetingAppTile(provider, normalizedName, 2.5);
    providerAppTiles.set(normalizedName, tile);
  }
  return tile;
}
