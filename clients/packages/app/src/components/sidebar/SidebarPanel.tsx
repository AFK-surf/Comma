import { useCommaMessages } from "@comma/i18n/react";
import { cx } from "@comma/ui/components/utils";
import type { CSSProperties, ReactNode } from "react";
import { useHomeSpacesEnabled } from "../homeSpacesFlag";
import { SpaceChrome } from "../shell/SpaceChrome";
import { commaSidebarRailWidth } from "../shellGeometry";

/**
 * The fixed icon rail beside the content panel.
 */
export function CommaSidebarPanel({ children }: { children: ReactNode }) {
  const messages = useCommaMessages();
  const homeSpaces = useHomeSpacesEnabled();
  const sidebarStyle = {
    "--comma-sidebar-rail-width": `${commaSidebarRailWidth}px`,
  } as CSSProperties;

  return (
    <div
      className="comma-sidebar-slot relative min-h-0 shrink-0"
      data-testid="comma-sidebar-slot"
      style={sidebarStyle}
    >
      <aside
        aria-label={messages.shell_app_sidebar()}
        className={cx(
          "comma-sidebar flex h-full min-h-0 min-w-0 flex-col",
          !homeSpaces && "bg-window"
        )}
        data-testid="comma-sidebar"
      >
        {homeSpaces ? (
          <SpaceChrome className="flex min-h-0 flex-1 flex-col">{children}</SpaceChrome>
        ) : (
          children
        )}
      </aside>
    </div>
  );
}
