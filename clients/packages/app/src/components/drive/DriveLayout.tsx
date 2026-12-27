import { useCommaMessages } from "@comma/i18n/react";
import {
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
  type RefObject,
} from "react";
import { RailResizeHandle, useRailWidth } from "../railResize";
import { RouteSplit } from "../shell/RouteSplit";
import { commaDriveSpaceRailWidth } from "../shellGeometry";

interface DriveLayoutProps {
  /** The file pane. */
  children: ReactNode;
  /** While files are selected their actions float over the list, on one line: the spaces give way where it needs room. */
  hasSelection: boolean;
  /** The row over the file pane. */
  header: ReactNode;
  routeRef: RefObject<HTMLElement | null>;
  /** The spaces. */
  spaces: ReactNode;
}

const selectionBar = (route: HTMLElement | null) =>
  route?.querySelector<HTMLElement>('[data-slot="selection-bar"]');

/** One card: the toolbar over the space rail and the file list. */
export function DriveRailLayout({
  children,
  hasSelection,
  header,
  routeRef,
  spaces,
}: DriveLayoutProps) {
  const messages = useCommaMessages();
  // The reader may widen the space rail up to half the window; its divider resets it.
  const railRef = useRef<HTMLDivElement | null>(null);
  const { width, setWidth } = useRailWidth(
    "comma.driveSpaceRailWidth",
    commaDriveSpaceRailWidth
  );
  const [collapsed, setCollapsed] = useState(false);
  useLayoutEffect(() => {
    if (!hasSelection) return;
    const route = routeRef.current;
    const bar = selectionBar(route);
    if (!route || !bar) return;
    const measure = () => {
      // Compare against the pane WITH the rail, even while it is hidden. Using
      // the expanded pane here would toggle the rail on every resize delivery.
      setCollapsed(bar.offsetWidth > route.clientWidth - width);
    };
    measure();
    // Two fixed elements per mounted Drive route; no per-file observation.
    const observer = new ResizeObserver(measure);
    observer.observe(route);
    observer.observe(bar);
    return () => observer.disconnect();
  }, [hasSelection, routeRef, width]);

  return (
    <div className="flex min-w-0 flex-1 flex-col">
      {header}
      {/* The space rail runs the full body height beside the list. */}
      <div className="flex min-h-0 min-w-0 flex-1">
        <div
          className="comma-drive-space-rail-slot"
          data-folded={hasSelection && collapsed ? "true" : "false"}
          inert={hasSelection && collapsed}
          ref={railRef}
          style={{ "--comma-drive-space-rail-width": `${width}px` } as CSSProperties}
        >
          <RailResizeHandle
            edge="inside"
            hint={messages.rail_resize_hint()}
            label={messages.drive_space_rail_resize()}
            minWidth={commaDriveSpaceRailWidth}
            onWidthChange={setWidth}
            rail={railRef}
            testId="drive-space-rail-resize"
            variable="--comma-drive-space-rail-width"
            width={width}
          />
          {spaces}
        </div>
        {children}
      </div>
    </div>
  );
}

/** The Home Spaces shell's: the spaces in the page's sidebar, the files on the canvas. */
export function DriveSplitLayout({
  canvasPage,
  children,
  hasSelection,
  header,
  routeRef,
  spaces,
}: DriveLayoutProps & { canvasPage: string | null }) {
  const messages = useCommaMessages();
  const [barWidth, setBarWidth] = useState<number>();
  useLayoutEffect(() => {
    const bar = hasSelection ? selectionBar(routeRef.current) : undefined;
    if (!bar) {
      setBarWidth(undefined);
      return;
    }
    const measure = () => setBarWidth(bar.offsetWidth);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(bar);
    return () => observer.disconnect();
  }, [hasSelection, routeRef]);

  return (
    <RouteSplit
      canvasPage={canvasPage}
      canvasWants={barWidth}
      label={messages.drive_region()}
      page="drive"
      sidebar={spaces}
    >
      <div className="flex min-w-0 flex-1 flex-col">
        {header}
        {children}
      </div>
    </RouteSplit>
  );
}
