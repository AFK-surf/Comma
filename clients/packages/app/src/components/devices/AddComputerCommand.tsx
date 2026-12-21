import { useCall } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { CheckIcon, CopyIcon, MacbookIcon } from "@comma/ui/components/icons";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { copyWithFeedback } from "@comma/ui/components/toast";
import { useEffect, useState } from "react";
import { copyTextToClipboard } from "../chat/thread/inline/linkActions";

/**
 * The one-time command that installs a station on another computer and adds it to `workspace` as the viewer's, read
 * when it is shown, with a copy button.
 */
export function AddComputerCommand({ workspace }: { workspace: string }) {
  const m = useCommaMessages();
  const call = useCall();
  const [enrollment, setEnrollment] = useState<{
    command: string;
    expiresAt: number;
  } | null>(null);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    let live = true;
    setEnrollment(null);
    setFailed(false);
    call("devices.enroll", { workspace }).then(
      (answer) => live && setEnrollment(answer),
      () => live && setFailed(true)
    );
    return () => {
      live = false;
    };
  }, [call, workspace]);
  if (failed)
    return (
      <p className="m-0 text-sm text-error-primary" role="alert">
        {m.settings_devices_install_failed()}
      </p>
    );
  if (!enrollment)
    return <p className="m-0 text-sm text-tertiary">{m.common_loading()}</p>;
  // What to do with it is the dialog's own line, under its title.
  return <DeviceInstallCommand enrollment={enrollment} />;
}

export function DeviceInstallCommand({
  enrollment,
  description,
}: {
  enrollment: { command: string; expiresAt: number };
  /** What to do with it, where the dialog's own line does not say (a Linux server's). */
  description?: string;
}) {
  const m = useCommaMessages();
  const [copied, setCopied] = useState(false);
  const copy = () => {
    setCopied(true);
    void copyWithFeedback(() => copyTextToClipboard(enrollment.command), m);
  };
  const expires = new Date(enrollment.expiresAt * 1000).toLocaleTimeString([], {
    hour: "2-digit",
    minute: "2-digit",
  });
  return (
    <div className="flex flex-col gap-md">
      {description ? (
        <p className="m-0 text-pretty text-xs text-tertiary">{description}</p>
      ) : null}
      {/* One line that scrolls sideways, never a URL or a token broken across lines; Copy takes it whole. */}
      <div className="flex h-10 min-w-0 items-center gap-sm rounded-lg border-[0.5px] border-primary bg-tertiary py-0 pr-sm pl-lg">
        <ScrollArea
          className="min-w-0 flex-1"
          edgeEffect="mask"
          orientation="horizontal"
          scrollbar={false}
          viewportProps={{
            tabIndex: 0,
            "aria-label": m.settings_devices_install_command(),
          }}
        >
          <code
            className="block w-max font-mono text-xs whitespace-pre text-primary select-all"
            data-testid="device-install-command"
          >
            {enrollment.command}
          </code>
        </ScrollArea>
        <Button
          aria-label={copied ? m.common_copied() : m.common_copy()}
          className="size-[calc(var(--spacing-3xl)+var(--spacing-xs))] shrink-0 rounded-md border-0 bg-transparent p-0 text-tertiary shadow-none hover:bg-secondary-hover hover:text-primary"
          hierarchy="tertiary-gray"
          iconLeading={
            copied ? (
              <CheckIcon className="size-4 text-fg-success-primary" />
            ) : (
              <CopyIcon className="size-4" />
            )
          }
          onPress={copy}
          size="small"
        />
      </div>
      <div className="flex items-center gap-sm px-xxs text-xs text-tertiary">
        <MacbookIcon aria-hidden className="size-3.5 shrink-0" />
        <p className="m-0">{m.settings_devices_install_expires({ time: expires })}</p>
      </div>
    </div>
  );
}
