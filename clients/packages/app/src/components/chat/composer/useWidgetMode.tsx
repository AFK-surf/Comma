import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { toast } from "@comma/ui/components/toast";
import { SquareGridCircleIcon, XIcon } from "@comma/ui/components/icons";
import { isReducedMotionEnabled, motionDuration } from "@comma/ui/tokens";
import {
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ComponentProps,
} from "react";
import { CommaAuthContext } from "../../auth-context";
import { SpaceInLabel, SpaceSelect } from "../../home/spaces/HomeSpacePanes";
import { homeSpaceIsFull, newWidgetId } from "../../home/spaces/homeLayoutModel";
import { useReaderHomeLayout } from "../../home/spaces/useReaderHomeLayout";
import { useStandingHomeWidgets } from "../../home/spaces/useStandingHomeWidget";
import {
  readWidgetDraft,
  subscribeWidgetDraft,
  useWidgetDraft,
  writeWidgetDraft,
} from "../../home/spaces/widgetDraft";
import {
  useWidgetFocus,
  writeWidgetDock,
  writeWidgetFocus,
} from "../../home/spaces/widgetFocus";
import {
  NEW_WIDGET_COMMAND_PREFIX,
  askForWidget,
  newWidgetRequest,
  widgetPreviewKind,
  widgetReplyAttachedText,
} from "../../home/spaces/widgetRequest";
import type { Composer, ComposerCommand, ComposerMode } from "./Composer";
import "../agent-card/agent-card.css";

export interface WidgetModeScope {
  workspaceId: string | undefined;
  /** The conversation the composer writes to; Home's own may not be there yet. */
  conversationId: string | undefined;
  /** Its Task, where the answer comes; Home's own chat has none. */
  taskConversationId: string | undefined;
  taskGroupId?: string | undefined;
  enabled: boolean;
  /** The composer beside Home's left side: the two turn to a widget together. */
  home: boolean;
  /** Goes to Home, where the widget stands; absent on Home. */
  onShow?: (() => void) | undefined;
}

type Writes = Pick<
  ComponentProps<typeof Composer>,
  "draftSource" | "onDraftChange" | "onSend"
>;

/** How long one idea for a widget stands before the next. */
const sceneStands = 4200;

/** Which of the ideas shows now, while there is nothing else in the input. */
function useScene(count: number, on: boolean) {
  const [{ at, turning }, turn] = useState({ at: 0, turning: false });
  useEffect(() => {
    if (!on || isReducedMotionEnabled()) return undefined;
    return uiClock.after(turning ? motionDuration.stateChange : sceneStands, () =>
      turn(turning ? { at: (at + 1) % count, turning: false } : { at, turning: true })
    );
  }, [at, count, on, turning]);
  return { at, turning };
}

/** Where Home's left side draws the widget written about, or the cards it has ready. */
function WidgetDock({ focusKey }: { focusKey: string }) {
  const attach = useCallback(
    (node: HTMLDivElement | null) => writeWidgetDock(focusKey, node ?? undefined),
    [focusKey]
  );
  return <div className="comma-widget-dock-slot" ref={attach} />;
}

/** Whether widget mode (docked reply card or new-widget bar) is currently active for `scope`. */
export function useWidgetModeActive({
  conversationId,
  enabled,
  home,
  workspaceId,
}: WidgetModeScope): boolean {
  const auth = useContext(CommaAuthContext);
  const { key, layout } = useReaderHomeLayout(workspaceId, auth?.userId);
  const offered =
    enabled && layout.ready && Boolean(workspaceId && (home || conversationId));
  const focusKey = home ? key : `${key}:${conversationId}`;
  const asked = useWidgetFocus(focusKey);
  return offered && asked !== undefined;
}

/**
 * The composer writing about a widget in place of a message: a new one, from
 * `/ New widget` or from Home, or words on one that stands there. It has a draft
 * of its own, beside the message's.
 */
export function useWidgetMode(
  {
    conversationId,
    enabled,
    home,
    onShow,
    taskConversationId,
    taskGroupId,
    workspaceId,
  }: WidgetModeScope,
  { draftSource, onDraftChange, onSend }: Writes
): Partial<Writes> & { command?: ComposerCommand; mode?: ComposerMode } {
  const messages = useCommaMessages();
  const auth = useContext(CommaAuthContext);
  const { activeSpaceId, key, layout, spaces, widgets, widgetsById } =
    useStandingHomeWidgets(workspaceId, auth?.userId);
  const offered =
    enabled && layout.ready && Boolean(workspaceId && (home || conversationId));
  const focusKey = home ? key : `${key}:${conversationId}`;
  const asked = useWidgetFocus(focusKey);
  const focus = offered ? asked : undefined;
  const writing = focus !== undefined;
  const replied = focus?.kind === "reply" ? focus.widget : undefined;
  const draftKey = replied ? `${key}:${replied.id}` : key;

  // The message waits as it is. Another text staged in it shows: that ends this.
  const waits = useRef<string | undefined>(undefined);
  const takes = focus?.kind === "new" && focus.takes === true;
  useEffect(() => {
    if (!writing) return undefined;
    const message = draftSource.getSnapshot();
    if (takes && message && message !== waits.current) {
      const { text } = readWidgetDraft(draftKey);
      writeWidgetDraft(draftKey, { text: text ? `${text}\n${message}` : message });
      onDraftChange("");
    }
    waits.current = message;
    return draftSource.subscribe(() => {
      const now = draftSource.getSnapshot();
      if (!now) waits.current = undefined;
      else if (now !== waits.current) writeWidgetFocus(focusKey, undefined);
    });
  }, [draftKey, draftSource, focusKey, onDraftChange, takes, writing]);

  // What was written stays in reach: as the message, or here where one waits.
  const leave = useCallback(() => {
    const { text } = readWidgetDraft(draftKey);
    writeWidgetFocus(focusKey, undefined);
    if (draftSource.getSnapshot()) return;
    writeWidgetDraft(draftKey, { text: "", spaceId: undefined });
    if (text) onDraftChange(text);
  }, [draftKey, draftSource, focusKey, onDraftChange]);

  // Taken off Home, here or elsewhere, it is not there to write about.
  const standing = replied ? widgetsById.get(replied.id) : undefined;
  const recorded = replied ? widgets.find(({ id }) => id === replied.id) : undefined;
  const gone = recorded
    ? recorded.removedAt !== undefined
    : // Home places its own cards and the Loops' without a record.
      Boolean(replied && !standing && replied.kind === "custom_ui");
  useEffect(() => {
    if (gone) leave();
  }, [gone, leave]);

  const draft = useWidgetDraft(draftKey);
  const space =
    spaces.find(({ id }) => id === draft.spaceId) ??
    spaces.find(({ id }) => id === activeSpaceId) ??
    spaces[0]!;
  const scenes = useMemo(
    () => [
      messages.home_widget_scene_mail(),
      messages.home_widget_scene_day(),
      messages.home_widget_scene_project(),
      messages.home_widget_scene_watch(),
      messages.home_widget_scene_review(),
    ],
    [messages]
  );
  const { at, turning } = useScene(
    scenes.length,
    focus?.kind === "new" && draft.text === ""
  );
  const scene = scenes[at]!;

  return useMemo(() => {
    if (!offered) return {};
    if (!focus)
      return {
        command: {
          id: "new-widget",
          icon: <SquareGridCircleIcon className="size-4!" />,
          label: messages.chat_command_new_widget_label(),
          description: messages.chat_command_new_widget(),
          run: () => writeWidgetFocus(focusKey, { kind: "new", takes: true }),
        },
      };
    /** Said once: the draft and the mode are over, and the text goes. */
    const take = (text: string) => {
      const said = text.trim();
      if (!said) return undefined;
      writeWidgetDraft(draftKey, { text: "", spaceId: undefined });
      writeWidgetFocus(focusKey, undefined);
      return said;
    };
    const nameOf = (id: string) =>
      spaces.find((one) => one.id === id)?.name || messages.nav_home();
    const writes = {
      draftSource: {
        getSnapshot: () => readWidgetDraft(draftKey).text,
        subscribe: subscribeWidgetDraft,
      },
      onDraftChange: (text: string) => writeWidgetDraft(draftKey, { text }),
    };
    const close = (
      <button
        aria-label={messages.common_close()}
        className="comma-composer-mode-close"
        onClick={leave}
        type="button"
      >
        <XIcon />
      </button>
    );
    if (focus.kind === "reply") {
      const { title, widget } = focus;
      const to = messages.home_widget_reply_to({ title });
      const { spaceId } = standing ?? widget;
      return {
        ...writes,
        onSend: (text, options) => {
          const said = take(text);
          return (
            said &&
            onSend(said, {
              ...options,
              clientRequestId: newWidgetRequest(),
              attachedTexts: [
                ...(options?.attachedTexts ?? []),
                widgetReplyAttachedText({
                  id: widget.id,
                  title,
                  kind: widgetPreviewKind(standing ?? widget),
                  subtitle: nameOf(spaceId),
                  size: standing?.size,
                }),
              ],
            })
          );
        },
        mode: {
          id: "reply-widget",
          about: widget.id,
          onLeave: leave,
          placeholder: to,
          head: (
            <section aria-label={to} className="comma-agent-card comma-widget-dock">
              <WidgetDock focusKey={focusKey} />
              {close}
            </section>
          ),
        },
      };
    }
    return {
      ...writes,
      onSend: (text, options) => {
        const name = nameOf(space.id);
        // Nothing is asked for that has nowhere to stand; what was written stays.
        if (homeSpaceIsFull(layout.state(), space.id)) {
          toast.error(messages.home_widget_space_full({ space: name }), {
            id: "home-layout",
          });
          return;
        }
        const said = take(text);
        if (!said) return;
        askForWidget(
          layout,
          newWidgetId(),
          space.id,
          {
            text: said,
            sent: `${NEW_WIDGET_COMMAND_PREFIX}${said}`,
            request: newWidgetRequest(),
            at: uiClock.now(),
            ...(taskConversationId
              ? { conversationId: taskConversationId, groupId: taskGroupId }
              : {}),
          },
          (sent, under) =>
            onSend(sent, {
              ...options,
              ...under,
              attachedTexts: [
                ...(options?.attachedTexts ?? []),
                ...(under?.attachedTexts ?? []),
              ],
            }),
          name
        );
        if (onShow)
          toast.info(() => messages.home_widget_making(), {
            id: "home-widget-asked",
            actions: [
              {
                label: () => messages.home_widget_in_space({ space: nameOf(space.id) }),
                onPress: () => {
                  layout.dispatch({ type: "space.activate", id: space.id });
                  onShow();
                },
              },
            ],
          });
      },
      mode: {
        id: "new-widget",
        onLeave: leave,
        offer: scene,
        placeholder: scene,
        turning,
        head: (
          <>
            <div className="comma-composer-mode-head">
              <SquareGridCircleIcon aria-hidden />
              <h2>{messages.home_widget_new()}</h2>
              {spaces.length > 1 ? (
                <SpaceSelect
                  onChange={(spaceId) => writeWidgetDraft(draftKey, { spaceId })}
                  spaceId={space.id}
                  spaces={spaces}
                />
              ) : (
                <span
                  aria-label={messages.home_widget_in_space({
                    space: nameOf(space.id),
                  })}
                  className="comma-space-in-label"
                  data-testid="home-widget-space-label"
                >
                  <SpaceInLabel space={space} />
                </span>
              )}
              {close}
            </div>
            {home ? <WidgetDock focusKey={focusKey} /> : null}
          </>
        ),
      },
    };
  }, [
    draftKey,
    focus,
    focusKey,
    home,
    layout,
    leave,
    messages,
    offered,
    onSend,
    onShow,
    scene,
    space,
    spaces,
    standing,
    taskConversationId,
    taskGroupId,
    turning,
  ]);
}
