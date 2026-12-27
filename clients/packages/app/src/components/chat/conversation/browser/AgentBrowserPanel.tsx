import { useCommaMessages } from "@comma/i18n/react";
import { useEffect, useRef, useState, type ReactNode } from "react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import {
  ArrowUpIcon,
  CircleInfoIcon,
  CloudOffIcon,
  CrossLargeIcon,
  ExclamationTriangleIcon,
  GlobeIcon,
  MoreHorizontalIcon,
  PictureInPictureIcon,
  WindowCursorIcon,
  ReloadIcon,
  SidebarSimpleRightSquareFilledIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { Tooltip } from "@comma/ui/components/tooltip";
import type {
  BrowserViewTab,
  SessionBrowserBinding as BrowserBinding,
} from "@comma/core/contract";
import {
  browserErrorText,
  browserStatusText,
  browserStorageErrorText,
  type BrowserError,
} from "./browserMessages";
import { BrowserScreen } from "./BrowserScreen";
import { addressInput } from "./browserInput";
import { useBrowserSession } from "./useBrowserSession";

export function AgentBrowserTrigger({
  open,
  panelId,
  onToggle,
}: {
  open: boolean;
  panelId: string;
  onToggle: () => void;
}) {
  const messages = useCommaMessages();
  return (
    <Button
      hierarchy="tertiary-gray"
      size="small"
      iconLeading={<GlobeIcon />}
      aria-expanded={open}
      {...(open ? { "aria-controls": panelId } : {})}
      className="shrink-0 aria-expanded:bg-quaternary aria-expanded:text-primary"
      onPress={onToggle}
    >
      {messages.chat_browser_open()}
    </Button>
  );
}

function hostOf(url: string): string {
  try {
    return new URL(url).host;
  } catch {
    return url;
  }
}

/** The browser's tabs, as a compact picker; shown only when it has several. */
function TabPicker({
  tabs,
  tab,
  onSelect,
}: {
  tabs: BrowserViewTab[];
  tab: string;
  onSelect: (tab: string) => void;
}) {
  const messages = useCommaMessages();
  if (tabs.length < 2) return null;
  return (
    <Dropdown
      ariaLabel={messages.chat_browser_tab_picker()}
      className="w-auto max-w-40 shrink-0"
      items={tabs.map((item) => ({
        id: item.tab_id,
        label: item.title || item.url || messages.chat_browser_new_tab(),
        subtitle: hostOf(item.url),
      }))}
      size="xs"
      value={tab}
      onChange={onSelect}
    />
  );
}

/** Who drives the browser, as a dot: the agent (brand, pulsing), this reader (success), someone else or nobody. */
function StatusDot({ status, controlling }: { status: string; controlling: boolean }) {
  const tone =
    status === "agent"
      ? "animate-pulse bg-brand-solid"
      : controlling
        ? "bg-success-solid"
        : status === "waiting" || status === "human"
          ? "bg-warning-solid"
          : "bg-quaternary";
  return <span aria-hidden className={`block size-2 shrink-0 rounded-full ${tone}`} />;
}

/** One of the bar's icon actions, named by its tooltip. */
function iconButton(
  label: string,
  icon: ReactNode,
  onPress: () => void,
  disabled = false
) {
  return (
    <Tooltip content={label}>
      <Button
        aria-label={label}
        hierarchy="tertiary-gray"
        size="medium"
        iconOnly
        iconLeading={icon}
        isDisabled={disabled}
        onPress={onPress}
      />
    </Tooltip>
  );
}

/** The tab's address in the address bar; a blank tab shows none. */
const shownAddress = (url: string | undefined) =>
  !url || url === "about:blank" ? "" : url;

/**
 * The core streams the browser (`browserView`); the panel draws it and sends the reader's control and input. Its
 * screen spans its width at the page's proportions, and its height follows its content: a floating window over the
 * chat (`floating`) is as tall as that, a Chat Sidebar tab (`docked`) leaves the rest of the tab empty below. It moves
 * between them with `onPlace`.
 */
export function AgentBrowserPanel({
  workspaceId,
  id,
  binding,
  onRefresh,
  onClosed,
  place = "docked",
  onPlace,
  canDock = true,
}: {
  workspaceId: string;
  id: string;
  binding: BrowserBinding;
  onRefresh: () => void;
  onClosed?: (() => void) | undefined;
  place?: "floating" | "docked" | "inline";
  onPlace?: ((place: "closed" | "floating" | "docked") => void) | undefined;
  /** Whether a floating panel can go into a Chat Sidebar here. */
  canDock?: boolean;
}) {
  const messages = useCommaMessages();
  const session = useBrowserSession(workspaceId, binding, onRefresh, onClosed);
  const [text, setText] = useState("");
  // What the reader types in the address bar, until they go there or leave it; the tab's address otherwise.
  const [address, setAddress] = useState<string>();
  const [addressInvalid, setAddressInvalid] = useState(false);
  const [confirmClear, setConfirmClear] = useState(false);
  const [confirmClose, setConfirmClose] = useState(false);
  const root = useRef<HTMLElement>(null);
  const tabUrl = shownAddress(
    session.tabs.find((item) => item.tab_id === session.tab)?.url
  );
  const status = browserStatusText(messages, session.status, session.controlling);
  const settled = session.status !== "loading" && session.status !== "connecting";
  // Only a view that stopped (its tabs or stream failed) covers the screen; a refused command leaves it live.
  const screenError: BrowserError | undefined =
    session.status === "disconnected" && session.error ? session.error : undefined;
  const notices = [
    ...(session.error && !screenError
      ? [browserErrorText(messages, session.error)]
      : []),
    ...(session.storageError
      ? [browserStorageErrorText(messages, session.storageError)]
      : []),
    ...(addressInvalid ? [messages.chat_browser_address_invalid()] : []),
  ];
  const pageTitle = session.tabs.find((item) => item.tab_id === session.tab)?.title;
  // A browser on no page yet says so on its screen, instead of showing a blank one.
  const blank = settled && session.hasFrame && !screenError && !tabUrl;
  // Taking control of a browser on no page yet puts the caret in its address bar, where the reader goes on from.
  const focusAddress = session.controlling && !tabUrl;
  useEffect(() => {
    if (focusAddress)
      root.current?.querySelector<HTMLInputElement>("input[inputmode=url]")?.focus();
  }, [focusAddress]);
  useEffect(() => {
    if (!session.controlling) {
      setAddress(undefined);
      setAddressInvalid(false);
    }
  }, [session.controlling]);
  useEffect(() => {
    if (session.controlling || address !== undefined) return;
    const input = root.current?.querySelector<HTMLInputElement>("input[inputmode=url]");
    if (!input) return;
    if (input.ownerDocument.activeElement === input) {
      input.setSelectionRange(0, 0);
    }
    input.scrollLeft = 0;
  }, [session.controlling, tabUrl, address]);
  return (
    <section
      ref={root}
      id={id}
      aria-label={messages.chat_browser_panel()}
      data-place={place}
      className={`@container ${
        place === "floating"
          ? "flex w-full min-w-0 flex-col overflow-hidden rounded-xl border border-secondary bg-primary shadow-xl"
          : place === "inline"
            ? "flex w-full min-w-0 flex-col overflow-hidden bg-primary"
            : "flex size-full min-h-0 min-w-0 flex-col overflow-y-auto bg-primary"
      }`}
    >
      {/* One bar: who drives, the address, the hand-over, and the window's own actions. A floating window is moved by
          it, away from its controls. */}
      <div
        data-agent-browser-drag={place === "floating" ? "" : undefined}
        className={`flex h-11 shrink-0 items-center gap-xs border-b border-secondary px-sm${
          place === "floating" ? " cursor-grab select-none active:cursor-grabbing" : ""
        }`}
      >
        {/* Who drives: the dot, told on hover and to assistive technology by the status. */}
        <span
          title={status}
          className="flex size-6 shrink-0 items-center justify-center"
        >
          <StatusDot status={session.status} controlling={session.controlling} />
          <span className="sr-only">{status}</span>
        </span>
        <TabPicker tabs={session.tabs} tab={session.tab} onSelect={session.selectTab} />
        <form
          className="min-w-0 flex-1"
          title={pageTitle || undefined}
          onSubmit={(event) => {
            event.preventDefault();
            if (!session.controlling || address === undefined) return;
            const input = addressInput(address);
            setAddressInvalid(!input);
            if (!input) return;
            session.send(input);
            setAddress(undefined);
          }}
        >
          <InputField
            aria-label={messages.chat_browser_address()}
            className="w-full min-w-0"
            fieldSize="sm"
            inputMode="url"
            autoComplete="off"
            // The browser goes where the reader says only while they control it.
            readOnly={!session.controlling}
            placeholder={
              session.controlling
                ? messages.chat_browser_address_placeholder()
                : messages.chat_browser_address_hint()
            }
            // Read only, the address leaves out its scheme so more of it shows; in control, it is all there to edit.
            value={
              address ??
              (session.controlling ? tabUrl : tabUrl.replace(/^https?:\/\//, ""))
            }
            maxLength={4096}
            onChange={(event) => {
              setAddress(event.target.value);
              setAddressInvalid(false);
            }}
            onKeyDown={(event) => {
              if (event.key !== "Escape") return;
              setAddress(undefined);
              setAddressInvalid(false);
            }}
          />
        </form>
        <Button
          hierarchy={session.status === "waiting" ? "primary" : "secondary-gray"}
          size="medium"
          className="shrink-0"
          isDisabled={!session.tab || session.pending}
          onPress={session.toggleControl}
        >
          {session.controlling
            ? messages.chat_browser_return_control()
            : messages.chat_browser_take_control()}
        </Button>
        <div className="flex shrink-0 items-center">
          {iconButton(
            messages.common_refresh(),
            <ReloadIcon />,
            session.reconnect,
            session.pending
          )}
          {onPlace && (place === "docked" || place === "inline" || canDock)
            ? iconButton(
                place === "floating"
                  ? messages.chat_browser_dock()
                  : messages.chat_browser_pop_out(),
                place === "floating" ? (
                  <SidebarSimpleRightSquareFilledIcon />
                ) : (
                  <PictureInPictureIcon />
                ),
                () => onPlace(place === "floating" ? "docked" : "floating")
              )
            : null}
          <MenuTrigger>
            <Button
              aria-label={messages.chat_browser_more()}
              hierarchy="tertiary-gray"
              size="medium"
              iconOnly
              iconLeading={<MoreHorizontalIcon />}
            />
            <MenuPopover placement="bottom end">
              <Menu>
                <MenuItem
                  id="close"
                  isDisabled={!session.browser || session.pending}
                  onAction={session.closeBrowser}
                >
                  {messages.chat_browser_close()}
                </MenuItem>
                {session.sharedStorage ? (
                  <MenuItem
                    id="clear"
                    tone="destructive"
                    isDisabled={session.pending}
                    onAction={() => setConfirmClear(true)}
                  >
                    {messages.chat_browser_clear_shared()}
                  </MenuItem>
                ) : null}
              </Menu>
            </MenuPopover>
          </MenuTrigger>
          {onPlace && place === "floating"
            ? iconButton(messages.chat_browser_hide(), <CrossLargeIcon />, () =>
                onPlace("closed")
              )
            : null}
        </div>
      </div>
      {/* The screen spans the panel's width at the page's proportions; what is under it follows it directly. */}
      <div className="relative shrink-0 bg-secondary">
        <BrowserScreen
          canvas={session.canvas}
          controlling={session.controlling}
          send={session.send}
          viewport={session.viewport}
        />
        {/* While the agent drives the browser, a thin brand edge marks the screen as its own. */}
        {session.status === "agent" && session.hasFrame && !screenError ? (
          <span
            aria-hidden
            className={`pointer-events-none absolute inset-0 ring-2 ring-border-brand ring-inset${
              !session.controlling
                ? place === "inline"
                  ? " rounded-b-[calc(var(--radius-2xl)-1px)]"
                  : place === "floating"
                    ? " rounded-b-[calc(var(--radius-xl)-1px)]"
                    : ""
                : ""
            }`}
          />
        ) : null}
        {screenError ? (
          <div className="absolute inset-0 flex items-center justify-center p-xl">
            <div className="flex max-w-[var(--container-xs)] flex-col items-center gap-md rounded-xl border border-secondary bg-primary p-xl text-center shadow-lg">
              <CloudOffIcon className="size-6 text-fg-quaternary" />
              <p className="text-sm text-secondary">
                {browserErrorText(messages, screenError)}
              </p>
              <div className="flex flex-wrap items-center justify-center gap-sm">
                <Button
                  hierarchy="secondary-gray"
                  size="small"
                  iconLeading={<ReloadIcon />}
                  onPress={session.reconnect}
                >
                  {messages.chat_browser_reconnect()}
                </Button>
                {/* Busy may be a running action or one with an unknown outcome, which only closing ends. */}
                {screenError === "busy" ? (
                  <Button
                    hierarchy="secondary-gray"
                    size="small"
                    isDisabled={session.pending}
                    onPress={() => setConfirmClose(true)}
                  >
                    {messages.chat_browser_close()}
                  </Button>
                ) : null}
              </div>
            </div>
          </div>
        ) : !session.hasFrame ? (
          <div className="absolute inset-0 flex items-center justify-center gap-sm text-sm text-tertiary">
            <LoadingIndicator label={status} />
            <span aria-hidden>{status}</span>
          </div>
        ) : blank ? (
          <div className="pointer-events-none absolute inset-0 flex flex-col items-center justify-center gap-xs bg-primary p-xl text-center">
            <GlobeIcon className="mb-xs size-6 text-fg-quaternary" />
            <p className="text-sm font-medium text-primary">
              {messages.chat_browser_blank_title()}
            </p>
            <p className="max-w-[var(--container-xxs)] text-xs text-tertiary">
              {session.controlling
                ? messages.chat_browser_blank_controlling()
                : messages.chat_browser_blank_agent()}
            </p>
          </div>
        ) : null}
      </div>
      {notices.map((notice) => (
        <p
          key={notice}
          role="alert"
          className="flex items-start gap-sm border-t border-secondary px-md py-sm text-xs text-warning-primary"
        >
          <ExclamationTriangleIcon className="mt-px size-4 shrink-0" />
          {notice}
        </p>
      ))}
      {/* In control, the keyboard reaches the page on the screen; this row only pastes longer text into it. */}
      {session.controlling ? (
        <form
          className="flex h-11 shrink-0 items-center gap-xs border-t border-secondary px-sm"
          onSubmit={(event) => {
            event.preventDefault();
            if (text) {
              session.send({ type: "text", text });
              setText("");
            }
          }}
        >
          {/* The same leading column as the bar's dot, so both fields start at one edge. */}
          <span
            aria-hidden
            className="flex size-6 shrink-0 items-center justify-center"
          >
            <WindowCursorIcon className="size-4 text-fg-quaternary" />
          </span>
          <InputField
            aria-label={messages.chat_browser_text()}
            className="w-auto min-w-0 flex-1"
            fieldSize="sm"
            placeholder={messages.chat_browser_text()}
            value={text}
            maxLength={4096}
            onChange={(event) => setText(event.target.value)}
          />
          <Tooltip content={messages.chat_browser_send_text()}>
            <Button
              type="submit"
              aria-label={messages.chat_browser_send_text()}
              hierarchy="tertiary-gray"
              size="medium"
              iconOnly
              iconLeading={<ArrowUpIcon />}
              isDisabled={!text}
            />
          </Tooltip>
          {/* What the reader signs in to here stays for the workspace's other tasks. */}
          <Tooltip
            content={
              session.sharedStorage
                ? messages.chat_browser_storage_shared()
                : messages.chat_browser_storage_temporary()
            }
          >
            <Button
              aria-label={messages.chat_browser_storage_info()}
              hierarchy="tertiary-gray"
              size="medium"
              iconOnly
              iconLeading={<CircleInfoIcon />}
            />
          </Tooltip>
        </form>
      ) : null}
      <Dialog
        isOpen={confirmClose}
        isDismissable={!session.pending}
        onOpenChange={setConfirmClose}
        title={messages.chat_browser_close_busy_label()}
        description={messages.chat_browser_close_busy_confirm()}
        actions={[
          {
            label: messages.chat_browser_clear_cancel(),
            hierarchy: "secondary-gray",
            disabled: session.pending,
            onPress: () => setConfirmClose(false),
          },
          {
            label: messages.chat_browser_close(),
            hierarchy: "destructive",
            disabled: session.pending,
            onPress: () => {
              setConfirmClose(false);
              session.closeBrowser();
            },
          },
        ]}
      />
      <Dialog
        isOpen={confirmClear}
        isDismissable={!session.pending}
        onOpenChange={setConfirmClear}
        title={messages.chat_browser_clear_shared_label()}
        description={messages.chat_browser_clear_shared_confirm()}
        actions={[
          {
            label: messages.chat_browser_clear_cancel(),
            hierarchy: "secondary-gray",
            disabled: session.pending,
            onPress: () => setConfirmClear(false),
          },
          {
            label: messages.chat_browser_clear_and_close(),
            hierarchy: "destructive",
            disabled: session.pending,
            onPress: () => {
              setConfirmClear(false);
              session.clearStorage();
            },
          },
        ]}
      />
    </section>
  );
}
