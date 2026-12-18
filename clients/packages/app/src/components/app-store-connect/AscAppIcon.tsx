import { AppStoreConnectProviderLogo } from "@comma/ui/components/provider-brand-logos";
import { cx } from "@comma/ui/components/utils";
import { useEffect, useState } from "react";

const iconShape =
  "shrink-0 rounded-[22.5%] outline outline-[0.5px] -outline-offset-[0.5px] outline-[color:var(--color-border-primary)]";

/**
 * An app's icon as the App Store lists it, in the store's rounded square with a hairline so a white icon keeps its
 * edge on a white page. An app the store shows no icon for (or whose icon does not load) gets its initial in that
 * square, so it is not taken for App Store Connect itself; with no app named, the App Store Connect mark.
 */
export function AscAppIcon({
  src,
  name,
  className,
}: {
  src: string | null | undefined;
  name?: string | null | undefined;
  className: string;
}) {
  const [failed, setFailed] = useState(false);
  if (src && !failed)
    return (
      <img
        alt=""
        className={cx(iconShape, "object-cover", className)}
        draggable={false}
        onError={() => setFailed(true)}
        src={src}
      />
    );
  const initial = name?.trim().charAt(0).toLocaleUpperCase();
  if (initial)
    return (
      <span
        aria-hidden
        className={cx(
          iconShape,
          "inline-flex items-center justify-center bg-tertiary text-[0.625em] font-medium leading-none text-secondary",
          className
        )}
      >
        {initial}
      </span>
    );
  return (
    <AppStoreConnectProviderLogo aria-hidden className={cx("shrink-0", className)} />
  );
}

/**
 * Fetches what the views draw before they draw it, so their first frame has it: the app's icon, and the monospace
 * face links are set in.
 */
export function useAscPreload(iconUrl: string | null | undefined) {
  useEffect(() => {
    if (!iconUrl) return;
    const image = new Image();
    image.decoding = "async";
    image.src = iconUrl;
  }, [iconUrl]);
  useEffect(() => {
    const family = getComputedStyle(document.documentElement)
      .getPropertyValue("--font-mono")
      .trim();
    if (family) void document.fonts?.load(`400 14px ${family}`).catch(() => undefined);
  }, []);
}
