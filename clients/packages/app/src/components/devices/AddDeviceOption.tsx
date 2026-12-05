import type { ReactNode } from "react";

/**
 * One of Add device's other ways in, as a row of its folded list: what it is,
 * one line on what it does, and the button that starts it. What it then shows
 * (a command to run) opens under the row.
 */
export function AddDeviceOption({
  title,
  description,
  action,
  slot = "add-device-option",
  children,
}: {
  title: string;
  description?: ReactNode;
  action?: ReactNode;
  /** The row's own name for the page and its tests (a Shell's: add-shell). */
  slot?: string;
  children?: ReactNode;
}) {
  return (
    <div
      className="flex flex-col gap-md px-lg py-md"
      data-add-device-option=""
      data-slot={slot}
    >
      <div className="flex items-center gap-lg">
        <div className="flex min-w-0 flex-1 flex-col gap-xxs">
          <p className="m-0 text-sm font-medium text-primary">{title}</p>
          {description ? (
            <div className="m-0 text-pretty text-xs text-tertiary">{description}</div>
          ) : null}
        </div>
        {action ? <div className="flex shrink-0">{action}</div> : null}
      </div>
      {children}
    </div>
  );
}

/** The folded list's card: its rows parted by hairlines. */
export function AddDeviceOptions({ children }: { children: ReactNode }) {
  return (
    <div className="flex flex-col overflow-hidden rounded-lg border-[0.5px] border-primary [&>[data-add-device-option]+[data-add-device-option]]:border-t-[0.5px] [&>[data-add-device-option]+[data-add-device-option]]:border-primary">
      {children}
    </div>
  );
}
