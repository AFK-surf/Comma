import { useId } from "react";
import type { ProviderBrandLogoProps } from "./ProviderBrandLogos";

/**
 * A rounded blue tile with a plain white "A" for App Store Connect.
 * Bundled locally without an SVG mask so phone artwork exports render cleanly.
 */
export function AppStoreConnectProviderLogo(props: ProviderBrandLogoProps) {
  const gradientId = `app-store-connect-bg-${useId().replaceAll(":", "")}`;

  return (
    <svg
      height="24"
      width="24"
      {...props}
      aria-hidden="true"
      data-provider-logo="app-store-connect"
      fill="none"
      focusable="false"
      viewBox="0 0 24 24"
      xmlns="http://www.w3.org/2000/svg"
    >
      <defs>
        <linearGradient
          gradientUnits="userSpaceOnUse"
          id={gradientId}
          x1="12"
          x2="12"
          y1="2"
          y2="22"
        >
          <stop offset="0" stopColor="#1FA2FF" />
          <stop offset="1" stopColor="#0A66FF" />
        </linearGradient>
      </defs>
      <rect fill={`url(#${gradientId})`} height="20" rx="4.5" width="20" x="2" y="2" />
      <path
        d="M7.3 17.1L12 6.6L16.7 17.1M9.15 13.1H14.85"
        stroke="#FFFFFF"
        strokeLinecap="round"
        strokeLinejoin="round"
        strokeWidth="1.9"
      />
    </svg>
  );
}
