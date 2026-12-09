import { useId, type ComponentType } from "react";
import type { ProviderBrandLogoProps } from "./ProviderBrandLogos";

/*
 * Meeting platforms' marks, for the meetings Comma detects or joins: the
 * platforms' own artwork (Wikimedia Commons: "Google Meet icon (2020)",
 * "FaceTime (macOS)", "Microsoft Office Teams (2025–present)"), each centred
 * in a square view box. FaceTime's is its own app tile; the others are bare
 * marks, which `meetingAppTile` sets on one. Desktop-only: the phones show no meeting platform, so
 * these stay out of the provider table that phone artwork mirrors.
 */

const logoId = (name: string, id: string) => `${name}-${id.replaceAll(":", "")}`;

export function GoogleMeetProviderLogo(props: ProviderBrandLogoProps) {
  return (
    <svg
      height="24"
      width="24"
      {...props}
      aria-hidden="true"
      data-provider-logo="google-meet"
      fill="none"
      focusable="false"
      viewBox="0 -7.75 87.5 87.5"
      xmlns="http://www.w3.org/2000/svg"
    >
      <path
        fill="#00832d"
        d="M49.5 36l8.53 9.75 11.47 7.33 2-17.02-2-16.64-11.69 6.44z"
      />
      <path
        fill="#0066da"
        d="M0 51.5V66c0 3.315 2.685 6 6 6h14.5l3-10.96-3-9.54-9.95-3z"
      />
      <path fill="#e94235" d="M20.5 0L0 20.5l10.55 3 9.95-3 2.95-9.41z" />
      <path fill="#2684fc" d="M20.5 20.5H0v31h20.5z" />
      <path
        fill="#00ac47"
        d="M82.6 8.68L69.5 19.42v33.66l13.16 10.79c1.97 1.54 4.85.135 4.85-2.37V11c0-2.535-2.945-3.925-4.91-2.32zM49.5 36v15.5h-29V72h43c3.315 0 6-2.685 6-6V53.08z"
      />
      <path fill="#ffba00" d="M63.5 0h-43v20.5h29V36l20-16.57V6c0-3.315-2.685-6-6-6z" />
    </svg>
  );
}

export function FaceTimeProviderLogo(props: ProviderBrandLogoProps) {
  const id = logoId("facetime", useId());
  return (
    <svg
      height="24"
      width="24"
      {...props}
      aria-hidden="true"
      data-provider-logo="facetime"
      fill="none"
      focusable="false"
      viewBox="0 0 600 600"
      xmlns="http://www.w3.org/2000/svg"
    >
      <defs>
        <linearGradient
          id={id}
          x1="-137.5424"
          x2="-133.9618"
          y1="785.878"
          y2="197.7213"
          gradientTransform="matrix(1 0 0 -1 435.7924 798.4074)"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset="0" stopColor="#5df777" />
          <stop offset="1" stopColor="#0abc28" />
        </linearGradient>
      </defs>
      <path
        fill={`url(#${id})`}
        d="M137.7 0h324.6C538.6 0 600 61.4 600 137.7v324.6c0 76.3-61.4 137.7-137.7 137.7H137.7C61.4 600 0 538.6 0 462.3V137.7C0 61.4 61.4 0 137.7 0z"
      />
      <path
        fill="#fff"
        d="M91.5 227.3v146.1c0 31.9 25.9 57.7 57.7 57.7H325c31.9 0 57.7-25.9 57.7-57.7V227.3c0-31.9-25.9-57.7-57.7-57.7H149.3c-31.9-.1-57.8 25.8-57.8 57.7zm379.3-39.1-66.2 54.6c-5.9 4.9-9.3 12.1-9.3 19.7v75.6c0 7.6 3.3 14.7 9.1 19.6l66.2 55.6c15.1 12.6 38 1.9 38-17.7V206c.1-19.5-22.7-30.3-37.8-17.8z"
      />
    </svg>
  );
}

export function MicrosoftTeamsProviderLogo(props: ProviderBrandLogoProps) {
  const id = logoId("microsoft-teams", useId());
  return (
    <svg
      height="24"
      width="24"
      {...props}
      aria-hidden="true"
      data-provider-logo="microsoft-teams"
      fill="none"
      focusable="false"
      viewBox="3 4 38 38"
      xmlns="http://www.w3.org/2000/svg"
    >
      <path
        fill={`url(#${id}-a)`}
        d="M21.9999 20h12c3.3137 0 6 2.6863 6 6v10c0 3.3137-2.6863 6-6 6s-6-2.6863-6-6V26c0-3.3137-2.6863-6-6-6"
      />
      <path
        fill={`url(#${id}-b)`}
        d="M7.99988 24c0-3.3137 2.68632-6 6.00002-6h8c3.3137 0 6 2.6863 6 6v12c0 3.3137 2.6863 6 6 6l-16.0001-.0001c-5.5228 0-9.99992-4.4771-9.99992-10z"
      />
      <path
        fill={`url(#${id}-c)`}
        fillOpacity=".7"
        d="M7.99988 24c0-3.3137 2.68632-6 6.00002-6h8c3.3137 0 6 2.6863 6 6v12c0 3.3137 2.6863 6 6 6l-16.0001-.0001c-5.5228 0-9.99992-4.4771-9.99992-10z"
      />
      <path
        fill={`url(#${id}-d)`}
        fillOpacity=".7"
        d="M7.99988 24c0-3.3137 2.68632-6 6.00002-6h8c3.3137 0 6 2.6863 6 6v12c0 3.3137 2.6863 6 6 6l-16.0001-.0001c-5.5228 0-9.99992-4.4771-9.99992-10z"
      />
      <path
        fill={`url(#${id}-e)`}
        d="M32.9999 18c2.7614 0 5-2.2386 5-5s-2.2386-5-5-5-5 2.2386-5 5 2.2386 5 5 5"
      />
      <path
        fill={`url(#${id}-f)`}
        fillOpacity=".46"
        d="M32.9999 18c2.7614 0 5-2.2386 5-5s-2.2386-5-5-5-5 2.2386-5 5 2.2386 5 5 5"
      />
      <path
        fill={`url(#${id}-g)`}
        fillOpacity=".4"
        d="M32.9999 18c2.7614 0 5-2.2386 5-5s-2.2386-5-5-5-5 2.2386-5 5 2.2386 5 5 5"
      />
      <path
        fill={`url(#${id}-h)`}
        d="M17.9999 16c3.3137 0 6-2.6863 6-6 0-3.31371-2.6863-6-6-6s-6 2.68629-6 6c0 3.3137 2.6863 6 6 6"
      />
      <path
        fill={`url(#${id}-i)`}
        fillOpacity=".6"
        d="M17.9999 16c3.3137 0 6-2.6863 6-6 0-3.31371-2.6863-6-6-6s-6 2.68629-6 6c0 3.3137 2.6863 6 6 6"
      />
      <path
        fill={`url(#${id}-j)`}
        fillOpacity=".5"
        d="M17.9999 16c3.3137 0 6-2.6863 6-6 0-3.31371-2.6863-6-6-6s-6 2.68629-6 6c0 3.3137 2.6863 6 6 6"
      />
      <rect width="16" height="16" x="4" y="23" fill={`url(#${id}-k)`} rx="3.25" />
      <rect
        width="16"
        height="16"
        x="4"
        y="23"
        fill={`url(#${id}-l)`}
        fillOpacity=".7"
        rx="3.25"
      />
      <path
        fill="#fff"
        d="M15.4792 28.1054h-2.4471v7.466h-2.0648v-7.466H8.52014v-1.6768h6.95906z"
      />
      <defs>
        <radialGradient
          id={`${id}-a`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="matrix(13.4784 0 0 33.2694 39.7967 22.1739)"
          gradientUnits="userSpaceOnUse"
        >
          <stop stopColor="#a98aff" />
          <stop offset=".14" stopColor="#8c75ff" />
          <stop offset=".565" stopColor="#5f50e2" />
          <stop offset=".9" stopColor="#3c2cb8" />
        </radialGradient>
        <radialGradient
          id={`${id}-b`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="rotate(68.1539 -7.71566095 14.71355834)scale(32.752 33.1231)"
          gradientUnits="userSpaceOnUse"
        >
          <stop stopColor="#85c2ff" />
          <stop offset=".69" stopColor="#7588ff" />
          <stop offset="1" stopColor="#6459fe" />
        </radialGradient>
        <radialGradient
          id={`${id}-d`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="rotate(113.326 8.09285255 17.64474501)scale(19.2186 15.4273)"
          gradientUnits="userSpaceOnUse"
        >
          <stop stopColor="#bd96ff" />
          <stop offset=".686685" stopColor="#bd96ff" stopOpacity="0" />
        </radialGradient>
        <radialGradient
          id={`${id}-e`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="matrix(0 -10 12.6216 0 32.9999 11.5714)"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset=".268201" stopColor="#6868f7" />
          <stop offset="1" stopColor="#3923b1" />
        </radialGradient>
        <radialGradient
          id={`${id}-f`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="rotate(40.0516 -.03068196 44.8729095)scale(7.14629 10.3363)"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset=".270711" stopColor="#a1d3ff" />
          <stop offset=".813393" stopColor="#a1d3ff" stopOpacity="0" />
        </radialGradient>
        <radialGradient
          id={`${id}-g`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="rotate(-41.6581 32.11799918 -43.41948423)scale(8.51275 20.8824)"
          gradientUnits="userSpaceOnUse"
        >
          <stop stopColor="#e3acfd" />
          <stop offset=".816041" stopColor="#9fa2ff" stopOpacity="0" />
        </radialGradient>
        <radialGradient
          id={`${id}-h`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="matrix(0 -12 15.146 0 17.9999 8.28571)"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset=".268201" stopColor="#8282ff" />
          <stop offset="1" stopColor="#3923b1" />
        </radialGradient>
        <radialGradient
          id={`${id}-i`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="rotate(40.0516 -3.15465147 21.41641466)scale(8.57554 12.4035)"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset=".270711" stopColor="#a1d3ff" />
          <stop offset=".813393" stopColor="#a1d3ff" stopOpacity="0" />
        </radialGradient>
        <radialGradient
          id={`${id}-j`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="rotate(-41.6581 20.38180375 -26.51566158)scale(10.2153 25.0589)"
          gradientUnits="userSpaceOnUse"
        >
          <stop stopColor="#e3acfd" />
          <stop offset=".816041" stopColor="#9fa2ff" stopOpacity="0" />
        </radialGradient>
        <radialGradient
          id={`${id}-k`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="rotate(45 -25.76345597 16.32842712)scale(22.6274)"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset=".046875" stopColor="#688eff" />
          <stop offset=".946875" stopColor="#230f94" />
        </radialGradient>
        <radialGradient
          id={`${id}-l`}
          cx="0"
          cy="0"
          r="1"
          gradientTransform="matrix(0 11.2 -13.0702 0 12 32.6)"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset=".570647" stopColor="#6965f6" stopOpacity="0" />
          <stop offset="1" stopColor="#8f8fff" />
        </radialGradient>
        <linearGradient
          id={`${id}-c`}
          x1="20.5936"
          x2="20.5936"
          y1="18"
          y2="42"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset=".801159" stopColor="#6864f6" stopOpacity="0" />
          <stop offset="1" stopColor="#5149de" />
        </linearGradient>
      </defs>
    </svg>
  );
}

/**
 * A bare mark on the rounded app tile a desktop gives every app, so a
 * platform's mark sits with the native app icons the recorder shows: a white
 * tile with a hairline edge (the theme's border), the mark `inset` view-box
 * units in from each side of 24.
 */
export function meetingAppTile(
  Mark: ComponentType<ProviderBrandLogoProps>,
  platform: string,
  inset = 4
) {
  const size = 24 - inset * 2;
  function MeetingAppTileLogo(props: ProviderBrandLogoProps) {
    return (
      <svg
        height="24"
        width="24"
        {...props}
        aria-hidden="true"
        data-provider-logo={platform}
        data-app-tile=""
        fill="none"
        focusable="false"
        viewBox="0 0 24 24"
        xmlns="http://www.w3.org/2000/svg"
      >
        <rect
          x=".5"
          y=".5"
          width="23"
          height="23"
          rx="5.5"
          fill="#fff"
          stroke="var(--color-border-primary)"
        />
        <Mark x={inset} y={inset} width={size} height={size} />
      </svg>
    );
  }
  return MeetingAppTileLogo;
}

/** Google Meet's mark on an app tile. */
export const GoogleMeetAppTileLogo = meetingAppTile(
  GoogleMeetProviderLogo,
  "google-meet"
);
/** Microsoft Teams' mark on an app tile. */
export const MicrosoftTeamsAppTileLogo = meetingAppTile(
  MicrosoftTeamsProviderLogo,
  "microsoft-teams"
);

/** Zoom's bare camera mark. */
export function ZoomProviderLogo(props: ProviderBrandLogoProps) {
  return (
    <svg
      height="24"
      width="24"
      {...props}
      aria-hidden="true"
      data-provider-logo="zoom"
      fill="none"
      focusable="false"
      viewBox="0 0 24 24"
      xmlns="http://www.w3.org/2000/svg"
    >
      <path
        fill="#2D8CFF"
        d="M4.2 7.5h8.2c1.66 0 3 1.34 3 3v4.8c0 .66-.54 1.2-1.2 1.2H6c-1.66 0-3-1.34-3-3V8.7c0-.66.54-1.2 1.2-1.2zm12.3 2.55 3.65-2.55c.5-.35 1.15.01 1.15.62v7.76c0 .61-.65.97-1.15.62l-3.65-2.55v-3.9z"
      />
    </svg>
  );
}

/** Zoom's rounded app tile, matching desktop meeting platform tiles. */
export function ZoomAppTileLogo(props: ProviderBrandLogoProps) {
  return (
    <svg
      height="24"
      width="24"
      {...props}
      aria-hidden="true"
      data-provider-logo="zoom"
      data-app-tile=""
      fill="none"
      focusable="false"
      viewBox="0 0 24 24"
      xmlns="http://www.w3.org/2000/svg"
    >
      <rect x="0.5" y="0.5" width="23" height="23" rx="5.5" fill="#2D8CFF" />
      <path
        fill="#ffffff"
        d="M5.4 8.5h6.9c1.38 0 2.5 1.12 2.5 2.5v3.9c0 .55-.45 1-1 1H6.9c-1.38 0-2.5-1.12-2.5-2.5V9.5c0-.55.45-1 1-1zm10.45 2.05 2.95-2.08c.41-.29.95.01.95.51v6.04c0 .5-.54.8-.95.51l-2.95-2.08v-2.9z"
      />
    </svg>
  );
}
