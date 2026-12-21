// The App Store screenshots of the version and language the ASO tab's listing shows, by device size: what the store
// page shows, in order, and on a version being prepared the place to add more (pick files or drop them) and the
// press that removes one, asked first. What the person adds or removes shows at once; App Store Connect's answer
// settles it.
import { useCall, useTopic } from "@comma/core-client";
import type { AscScreenshot, AscScreenshotSet } from "@comma/core/contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import {
  ImageIcon,
  PhoneDynamicIslandIcon,
  PlusSmallIcon,
  TabletIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { toast } from "@comma/ui/components/toast";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import { useContext, useRef, useState, type DragEvent } from "react";
import { Button as AriaButton } from "react-aria-components";
import {
  AscAgentButton,
  AscAppNameContext,
  AscConfirmSubject,
  AscSection,
  AscTextAction,
  ascAgentPrompt,
} from "./AscKit";

/** What App Store Connect takes: PNG or JPEG, at most 10 MB, at most 10 to a device size. */
const MAX_BYTES = 10 * 1024 * 1024;
const MAX_PER_SET = 10;
const TYPES = new Set(["image/png", "image/jpeg"]);

/** The device sizes Apple asks for, by its display type, with the size a screenshot of it has. */
const devices: { type: string; label: string; size: [number, number] }[] = [
  { type: "APP_IPHONE_67", label: "iPhone 6.9″", size: [1290, 2796] },
  { type: "APP_IPHONE_65", label: "iPhone 6.5″", size: [1284, 2778] },
  { type: "APP_IPHONE_55", label: "iPhone 5.5″", size: [1242, 2208] },
  { type: "APP_IPAD_PRO_3GEN_129", label: "iPad 13″", size: [2064, 2752] },
];
/** A device size's icon: an iPad's for the iPads, an iPhone's for the rest. */
const DeviceIcon = ({ type, className }: { type: string; className: string }) =>
  type.startsWith("APP_IPAD") ? (
    <TabletIcon aria-hidden className={className} />
  ) : (
    <PhoneDynamicIslandIcon aria-hidden className={className} />
  );
const deviceOf = (type: string) =>
  devices.find((d) => d.type === type) ?? {
    type,
    label: type.replace(/^APP_/, "").replaceAll("_", " "),
    size: null,
  };

export function AscScreenshots({
  workspace,
  version,
  versionString,
  locale,
  language,
}: {
  workspace: string;
  /** The version the listing shows (the one being prepared, else the newest). */
  version: string;
  versionString: string;
  locale: string;
  /** The language's name, for what is handed to Comma. */
  language: string;
}) {
  const messages = useCommaMessages();
  const appLocale = useCommaLocale();
  const call = useCall();
  const appName = useContext(AscAppNameContext);
  const topic = {
    topic: "ascScreenshots",
    workspace,
    app: "",
    version,
    locale,
  } as const;
  const { value } = useTopic(topic);
  const [picked, setPicked] = useState<string | null>(null);
  const [dragging, setDragging] = useState(false);
  const [removing, setRemoving] = useState<AscScreenshot | null>(null);
  const input = useRef<HTMLInputElement | null>(null);
  const number = new Intl.NumberFormat(appLocale);

  const data = value?.status === "ready" ? value.data : null;
  const sets = data?.sets ?? [];
  // The device shown: the one picked, else the first with screenshots, else the largest iPhone.
  const type =
    picked ??
    sets.find((set) => set.screenshots.length)?.display_type ??
    devices[0]!.type;
  const set: AscScreenshotSet | undefined = sets.find((s) => s.display_type === type);
  const shots = set?.screenshots ?? [];
  const device = deviceOf(type);
  const editable = Boolean(data?.editable);
  const uploading = value?.status === "ready" ? value.uploading : 0;
  const room = Math.max(0, MAX_PER_SET - shots.length - uploading);
  const items = [
    ...devices.map((d) => d.type),
    ...sets
      .map((s) => s.display_type)
      .filter((t): t is string => Boolean(t) && !devices.some((d) => d.type === t)),
  ].map((id) => ({
    id,
    label: deviceOf(id).label,
    leading: <DeviceIcon className="size-4 text-tertiary" type={id} />,
  }));
  const ratio = device.size ? `${device.size[0]} / ${device.size[1]}` : "1290 / 2796";
  // Pixels as Apple writes them, with no grouping: 1290 × 2796.
  const sizeText = device.size
    ? `${device.size[0]}\u00a0×\u00a0${device.size[1]}`
    : null;

  const upload = async (files: readonly File[]) => {
    if (!editable || !files.length) return;
    const accepted: File[] = [];
    for (const file of files) {
      if (!TYPES.has(file.type))
        toast.error(messages.asc_shots_wrong_type({ name: file.name }));
      else if (file.size > MAX_BYTES)
        toast.error(messages.asc_shots_too_large({ name: file.name }));
      else accepted.push(file);
    }
    if (accepted.length > room)
      toast.error(messages.asc_shots_full({ max: MAX_PER_SET }));
    const sending = accepted.slice(0, room);
    let sent = 0;
    for (const file of sending) {
      try {
        await call("asc.screenshots.upload", {
          workspace,
          version,
          locale,
          displayType: type,
          name: file.name,
          type: file.type,
          bytes: new Uint8Array(await file.arrayBuffer()),
        });
        sent += 1;
      } catch {
        toast.error(messages.asc_shots_failed({ name: file.name }));
      }
    }
    if (sent) toast.success(messages.asc_shots_uploaded());
  };
  const pick = () => input.current?.click();
  const remove = (shot: AscScreenshot) => {
    setRemoving(null);
    call("asc.screenshots.delete", {
      workspace,
      version,
      locale,
      screenshot: shot.id,
    }).then(
      () => toast.success(messages.asc_shots_removed()),
      () => toast.error(messages.asc_action_reverted())
    );
  };
  const onDrag = (event: DragEvent, over: boolean) => {
    if (!editable || !event.dataTransfer.types.includes("Files")) return;
    event.preventDefault();
    if (over !== dragging) setDragging(over);
  };

  return (
    <AscSection
      title={messages.asc_shots_title()}
      action={
        <span className="flex items-center gap-xs">
          <span
            className={cx(
              "text-xs text-tertiary tabular-nums",
              !(editable && room) && "pr-sm"
            )}
          >
            {number.format(shots.length)} / {number.format(MAX_PER_SET)}
          </span>
          {editable && room ? (
            <AscTextAction className="text-secondary" onPress={pick}>
              <PlusSmallIcon aria-hidden className="-ml-xxs size-4" />
              {messages.asc_shots_upload()}
            </AscTextAction>
          ) : null}
        </span>
      }
      footnote={data && !editable ? messages.asc_shots_locked() : undefined}
    >
      <input
        accept="image/png,image/jpeg"
        aria-hidden
        className="hidden"
        multiple
        onChange={(event) => {
          const files = Array.from(event.target.files ?? []);
          event.target.value = "";
          void upload(files);
        }}
        ref={input}
        tabIndex={-1}
        type="file"
      />
      {/* oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- a drop zone: files dropped
          anywhere on the card upload; the Add slot and the Upload action are its keyboard and pointer paths. */}
      <section
        aria-label={messages.asc_shots_title()}
        className={cx(
          "comma-asc-card relative flex flex-col overflow-hidden",
          dragging && "shadow-[0_0_0_1.5px_var(--color-fg-primary)]"
        )}
        data-testid="asc-screenshots"
        onDragLeave={(event) => {
          if (!event.currentTarget.contains(event.relatedTarget as Node | null))
            setDragging(false);
        }}
        onDragOver={(event) => onDrag(event, true)}
        onDrop={(event) => {
          if (!editable) return;
          event.preventDefault();
          setDragging(false);
          void upload(Array.from(event.dataTransfer.files));
        }}
      >
        <div className="flex min-h-11 items-center justify-between gap-md border-b-[0.5px] border-[color:var(--comma-asc-divider)] px-lg py-sm">
          <Dropdown
            ariaLabel={messages.asc_shots_device()}
            items={items}
            onChange={setPicked}
            size="xs"
            value={type}
            width="content"
          />
          {sizeText ? (
            <span className="text-xs text-tertiary tabular-nums">{sizeText}</span>
          ) : null}
        </div>
        {!value || value.status === "loading" ? (
          <div className="flex h-56 items-center justify-center text-tertiary">
            <LoadingIndicator label={messages.asc_shots_title()} />
          </div>
        ) : value.status === "error" ? (
          <p className="m-0 px-lg py-xl text-sm text-tertiary">
            {messages.asc_shots_read_failed()}
          </p>
        ) : shots.length === 0 && uploading === 0 ? (
          <div className="p-sm">
            <div className="comma-asc-well flex rounded-sm flex-col items-center gap-md px-xl py-2xl text-center">
              <span className="comma-asc-card flex size-10 items-center justify-center rounded-xl text-secondary">
                <DeviceIcon className="size-4" type={type} />
              </span>
              <div className="flex max-w-[280px] flex-col gap-xxs">
                <span className="text-sm font-semibold text-primary">
                  {messages.asc_shots_empty_title({ device: device.label })}
                </span>
                {editable ? (
                  <span className="text-pretty text-xs text-tertiary">
                    {messages.asc_shots_empty_body({
                      max: MAX_PER_SET,
                      size: sizeText ?? device.label,
                    })}
                  </span>
                ) : null}
              </div>
              {editable ? (
                <div className="flex flex-wrap-reverse items-center justify-center gap-sm">
                  <AscAgentButton
                    className="text-secondary"
                    label={messages.asc_shots_prepare()}
                    text={messages.asc_shots_prepare()}
                    prompt={ascAgentPrompt(messages, {
                      app: appName,
                      view: messages.asc_view_aso(),
                      issue: messages.asc_shots_prepare_issue({
                        device: device.label,
                        language,
                        version: versionString,
                      }),
                    })}
                  />
                  <Button hierarchy="primary-gray" onPress={pick} size="small">
                    {messages.asc_shots_upload_many()}
                  </Button>
                </div>
              ) : null}
            </div>
          </div>
        ) : (
          <ol className="m-0 grid list-none grid-cols-4 gap-sm p-md">
            {shots.map((shot, index) => (
              <li key={shot.id} className="group/row relative flex min-w-0 flex-col">
                <Thumb shot={shot} number={index + 1} />
                {editable ? (
                  <span className="comma-asc-reveal absolute right-xs top-xs flex">
                    <Tooltip content={messages.asc_shots_remove()}>
                      <AriaButton
                        aria-label={`${messages.asc_shots_remove()}: ${messages.asc_shots_numbered({ number: index + 1 })}`}
                        className={cx(
                          "comma-asc-pressable relative flex size-6 items-center justify-center rounded-full outline-none",
                          "bg-[color:color-mix(in_oklab,var(--color-bg-overlay)_72%,transparent)] text-fg-white backdrop-blur-sm",
                          "hover:bg-[color:color-mix(in_oklab,var(--color-bg-overlay)_88%,transparent)] focus-visible:shadow-focus-gray",
                          "before:absolute before:-inset-xs before:content-['']"
                        )}
                        onPress={() => setRemoving(shot)}
                      >
                        <XIcon aria-hidden className="size-3.5" />
                      </AriaButton>
                    </Tooltip>
                  </span>
                ) : null}
              </li>
            ))}
            {Array.from({ length: uploading }, (_, index) => (
              <li key={`uploading-${index}`} className="flex min-w-0 flex-col">
                <span
                  className="comma-asc-well flex flex-col items-center justify-center gap-sm rounded-lg text-tertiary"
                  style={{ aspectRatio: ratio }}
                >
                  <LoadingIndicator label={messages.asc_shots_uploading()} />
                  <span className="text-xs">{messages.asc_shots_uploading()}</span>
                </span>
              </li>
            ))}
            {editable && room ? (
              <li className="flex min-w-0 flex-col">
                <AriaButton
                  className={cx(
                    "comma-asc-pressable flex flex-col items-center justify-center gap-xs rounded-lg border border-dashed outline-none",
                    "border-[color:color-mix(in_oklab,var(--color-fg-primary)_16%,transparent)] text-tertiary",
                    "hover:border-[color:color-mix(in_oklab,var(--color-fg-primary)_32%,transparent)] hover:bg-[color:var(--comma-asc-hover)] hover:text-secondary",
                    "focus-visible:shadow-focus-gray [--comma-asc-press-scale:0.98]",
                    dragging && "border-[color:var(--color-fg-primary)] text-primary"
                  )}
                  onPress={pick}
                  style={{ aspectRatio: ratio }}
                >
                  <PlusSmallIcon aria-hidden className="size-3.5" />
                  <span className="text-xs font-medium">
                    {dragging ? messages.asc_shots_drop() : messages.asc_shots_slot()}
                  </span>
                  <span className="text-micro text-quaternary">
                    {messages.asc_shots_slot_hint()}
                  </span>
                </AriaButton>
              </li>
            ) : null}
          </ol>
        )}
      </section>
      {removing ? (
        <Dialog
          actions={[
            {
              label: messages.asc_cancel(),
              hierarchy: "secondary-gray",
              keycap: false,
              onPress: () => setRemoving(null),
            },
            {
              label: messages.asc_shots_remove_confirm(),
              hierarchy: "destructive",
              keycap: false,
              onPress: () => remove(removing),
            },
          ]}
          description={messages.asc_shots_remove_desc()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setRemoving(null);
          }}
          title={messages.asc_shots_remove()}
        >
          <AscConfirmSubject
            label={messages.asc_subject_screenshot()}
            value={removing.file_name ?? messages.asc_shots_title()}
            detail={[device.label, sizeText].filter(Boolean).join(", ")}
          />
        </Dialog>
      ) : null}
    </AscSection>
  );
}

/** One screenshot as the store shows it: its picture in its own proportions, on a hairline; a quiet word while Apple processes it. */
function Thumb({ shot, number }: { shot: AscScreenshot; number: number }) {
  const messages = useCommaMessages();
  const processing = shot.state !== null && shot.state !== "COMPLETE";
  return (
    <span
      className="comma-asc-well relative block overflow-hidden rounded-lg shadow-[0_0_0_0.5px_var(--comma-asc-divider)]"
      style={{
        aspectRatio:
          shot.width && shot.height ? `${shot.width} / ${shot.height}` : "1290 / 2796",
      }}
    >
      {shot.image_url ? (
        <img
          alt={messages.asc_shots_numbered({ number })}
          className="block size-full object-cover"
          draggable={false}
          src={shot.image_url}
        />
      ) : (
        <span className="flex size-full items-center justify-center text-quaternary">
          <ImageIcon aria-hidden className="size-4" />
        </span>
      )}
      {processing ? (
        <span className="absolute inset-x-0 bottom-0 bg-[color:color-mix(in_oklab,var(--color-bg-overlay)_72%,transparent)] py-xxs text-center text-micro text-fg-white">
          {messages.asc_shots_processing()}
        </span>
      ) : null}
    </span>
  );
}
