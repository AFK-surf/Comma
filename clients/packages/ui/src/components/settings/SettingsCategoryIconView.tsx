import type { ReactElement } from "react";
import {
  ApiConnectionIcon,
  ArchiveIcon,
  BellIcon,
  BugIcon,
  CallIcon,
  ChainLink3Icon,
  ChainLinkIcon,
  CircleInfoIcon,
  CmdIcon,
  CreditCard2Icon,
  DevicesIcon,
  FileSparkleIcon,
  GaugeIcon,
  GlobeIcon,
  NoteTextIcon,
  LockIcon,
  PaintBrushIcon,
  PeopleCircleIcon,
  PeopleGroupIcon,
  PuzzleIcon,
  SettingsIcon,
  SettingsSliderHorizontalIcon,
  ShapesPlusXSquareCircleIcon,
  ShieldCheckIcon,
  SignInKeyIcon,
  SquareGridCircleIcon,
  TagLabelIcon,
  VideoIcon,
  type IconProps,
} from "../icons";
import { TailscaleProviderLogo } from "../provider-brand-logos/TailscaleProviderLogo";
import type { SettingsCategoryIcon } from "./settingsRegistry";

export interface SettingsCategoryIconViewProps {
  className?: string;
  icon: SettingsCategoryIcon;
}

/** Central Icons has no Tailscale glyph; its brand mark sits in the glyph slot. */
const TailscaleIcon = ({ className }: IconProps) => (
  <TailscaleProviderLogo
    data-comma-icon=""
    {...(className !== undefined ? { className } : {})}
  />
);

const iconComponents = {
  general: SettingsIcon,
  privacy: LockIcon,
  notifications: BellIcon,
  "archived-tasks": ArchiveIcon,
  "shared-tasks": GlobeIcon,
  "task-requests": NoteTextIcon,
  apps: SquareGridCircleIcon,
  labels: TagLabelIcon,
  recommendations: ShapesPlusXSquareCircleIcon,
  proactivity: FileSparkleIcon,
  channels: ChainLink3Icon,
  "inbound-api": ChainLinkIcon,
  voice: CallIcon,
  profile: PeopleCircleIcon,
  appearance: PaintBrushIcon,
  meeting: VideoIcon,
  browser: GlobeIcon,
  "keyboard-shortcuts": CmdIcon,
  "usage-billing": CreditCard2Icon,
  devices: DevicesIcon,
  tailscale: TailscaleIcon,
  permissions: ShieldCheckIcon,
  "models-api-keys": ApiConnectionIcon,
  debug: BugIcon,
  about: CircleInfoIcon,
  "team-general": SettingsSliderHorizontalIcon,
  "team-members": PeopleGroupIcon,
  "team-permissions": SignInKeyIcon,
  "team-security": ShieldCheckIcon,
  "team-plugins": PuzzleIcon,
  "team-mcp": ApiConnectionIcon,
  "team-usage": GaugeIcon,
} satisfies Record<SettingsCategoryIcon, (props: IconProps) => ReactElement>;

export const SettingsCategoryIconView = ({
  className,
  icon,
}: SettingsCategoryIconViewProps) => {
  const Icon = iconComponents[icon];
  return <Icon aria-hidden {...(className !== undefined ? { className } : {})} />;
};
