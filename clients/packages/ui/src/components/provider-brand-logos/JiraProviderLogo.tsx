import type { ProviderBrandLogoProps } from "./ProviderBrandLogos";

/** Atlassian Jira's published brand mark. */
export function JiraProviderLogo(props: ProviderBrandLogoProps) {
  return (
    <svg
      width="24"
      height="24"
      {...props}
      aria-hidden="true"
      focusable="false"
      data-provider-logo="jira"
      viewBox="0 0 24 24"
      fill="none"
      xmlns="http://www.w3.org/2000/svg"
    >
      <path
        fill="#2684FF"
        d="M20.2393 3H11.3289C11.3289 5.24157 13.1219 6.77241 15.6211 6.77241H17.2783V8.41261C17.2783 10.9275 18.7724 12.7318 21 12.7318V3.7654C21 3.32802 20.7012 3 20.2393 3Z"
      />
      <path
        fill="#0052CC"
        d="M15.8113 7.45582H6.90088C6.90088 9.69743 8.69381 11.2009 11.1931 11.2009H12.8502V12.8684C12.8502 15.3834 14.3715 17.1876 16.5991 17.1876V8.22125C16.5991 7.75654 16.2731 7.45582 15.8113 7.45582Z"
      />
      <path
        fill="#2684FF"
        d="M11.4104 11.8843H2.5C2.5 14.1259 4.29294 15.6568 6.79222 15.6568H8.44932V17.3243C8.44932 19.8392 9.94346 21.6434 12.1711 21.6434V12.6771C12.1711 12.2124 11.8723 11.8843 11.4104 11.8843Z"
      />
    </svg>
  );
}
