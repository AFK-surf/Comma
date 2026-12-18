import { useCommaMessages } from "@comma/i18n/react";
import type { CSSProperties, ReactNode } from "react";
import { commaSidebarRailWidth } from "../shellGeometry";

/**
 * The fixed icon rail beside the content panel.
 */
export function CommaSidebarPanel({ children }: { children: ReactNode }) {
  const messages = useCommaMessages();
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
        className="comma-sidebar flex h-full min-h-0 min-w-0 flex-col bg-window"
        data-testid="comma-sidebar"
      >
        {children}
      </aside>
    </div>
  );
}
