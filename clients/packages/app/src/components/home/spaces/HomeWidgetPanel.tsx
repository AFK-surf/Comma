import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { ShareIcon } from "@comma/ui/components/icons";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useContext, useMemo, useState } from "react";
import { CommaAuthContext } from "../../auth-context";
import type { ChatSidebarWidgetPage } from "../../chat-sidebar/ChatSidebarContext";
import {
  DynamicUiLinkContext,
  DynamicUiWidget,
} from "../../chat/dynamic-ui/DynamicUiWidget";
import type { WidgetPosterPayload } from "../../chat/share-image/renderWidgetPosterCanvas";
import { WidgetShareImageDialog } from "../../chat/share-image/WidgetShareImageDialog";
import { useHomeLayout } from "./homeLayoutAdapter";
import { useReaderHomeLayout } from "./useReaderHomeLayout";
import { themeOf, useSystemAppearance } from "./useSpaceTheme";
import { writeWidgetDraft } from "./widgetDraft";
import { writeWidgetFocus } from "./widgetFocus";

/**
 * A widget at full size beside the canvas. It is the same widget as on Home,
 * with the same answers: a new version of it shows here as it does there.
 */
export function HomeWidgetPanel({
  onOpenLink,
  page: { id, widget: opened, workspaceId },
}: {
  onOpenLink: (url: string) => void;
  page: ChatSidebarWidgetPage;
}) {
  const messages = useCommaMessages();
  const auth = useContext(CommaAuthContext);
  const systemAppearance = useSystemAppearance();
  const { key, layout } = useReaderHomeLayout(workspaceId, auth?.userId);
  const { spaces, widgets } = useHomeLayout(layout);
  const current = widgets.find((widget) => widget.id === id) ?? opened;
  const { answers, ui } = current;
  const shown = ui ?? opened.ui;
  const [shareOpen, setShareOpen] = useState(false);

  const sharePoster = useMemo<WidgetPosterPayload | null>(() => {
    if (!shown?.payload) return null;
    const space = spaces.find((s) => s.id === current.spaceId);
    return {
      id,
      kind: "declarative",
      title: current.title?.trim() || messages.home_widget_menu(),
      size: current.size,
      spaceName: space && !space.isDefault ? space.name : undefined,
      theme: themeOf(space),
      systemAppearance,
      declarative: {
        payload: shown.payload,
        answers,
      },
    };
  }, [
    answers,
    current.size,
    current.spaceId,
    current.title,
    id,
    messages,
    shown?.payload,
    spaces,
    systemAppearance,
  ]);

  if (!shown) return null;
  return (
    <div className="comma-widget-page">
      {sharePoster ? (
        <div className="comma-widget-page-head">
          <Button
            aria-label={messages.chat_share_image_dialog_title()}
            data-testid="home-widget-panel-share"
            hierarchy="tertiary-gray"
            iconLeading={<ShareIcon />}
            iconOnly
            onPress={() => setShareOpen(true)}
            size="small"
          />
        </div>
      ) : null}
      <ScrollArea className="min-h-0 flex-1">
        <div className="comma-widget-page-body">
          <DynamicUiLinkContext.Provider value={onOpenLink}>
            <DynamicUiWidget
              answers={answers}
              content={shown.payload}
              groupId={shown.groupId}
              key={id}
              live
              onAnswers={(next) => layout.keepAnswers(id, next)}
              onPrompt={(words) => {
                writeWidgetDraft(`${key}:${current.id}`, { text: words });
                writeWidgetFocus(key, {
                  kind: "reply",
                  title: current.title ?? shown.part.title ?? "",
                  widget: current,
                });
              }}
              part={shown.part}
              size="expanded"
              stateId={id}
              workspaceId={workspaceId}
            />
          </DynamicUiLinkContext.Provider>
        </div>
      </ScrollArea>
      <WidgetShareImageDialog
        isOpen={shareOpen}
        onClose={() => setShareOpen(false)}
        poster={sharePoster}
      />
    </div>
  );
}
