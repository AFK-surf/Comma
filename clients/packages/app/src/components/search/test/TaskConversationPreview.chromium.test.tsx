import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { CommaConversation, SalixMessage } from "@comma/core/api-schemas";
import { normalizeServerMessages } from "@comma/core/chat";
import { CoreClient, CoreProvider } from "@comma/core-client";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import {
  CommandPalette,
  type CommandPaletteGroup,
} from "@comma/ui/components/command-palette";
import { CircleCheckIcon } from "@comma/ui/components/icons";
import { useState, type ReactNode } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { TaskConversationPreview } from "../TaskConversationPreview";
import type { TaskConversationPreviewTarget } from "../taskConversationPreviewLoader";

afterEach(cleanup);

const locale = initializeCommaI18n(["en"]);

const groupId = "test-command-preview-group";
const conversationId = "test-command-preview-task";
const workspaceId = "test-command-preview-workspace";
const previewUpdatedAt = 1_788_177_960;

const previewMessages: SalixMessage[] = [
  {
    actor_type: "user",
    content: [
      {
        text: "Load the forecast workbook and identify the available signals.",
        type: "text",
      },
    ],
    created_at: 1_788_177_000,
    kind: "message",
    message_id: "preview-user-1",
    user_id: "preview-user",
  },
  {
    actor_type: "agent",
    content: [
      {
        text: "## Workbook loaded\n\nI found **18 months** of results across North America, EMEA, and APAC.",
        type: "text",
      },
    ],
    created_at: 1_788_177_060,
    agent_id: "preview-worker",
    kind: "message",
    message_id: "preview-assistant-1",
  },
];

const previewConversation: CommaConversation = {
  group_id: groupId,
  id: conversationId,
  kind: "agent_task",
  message_count: previewMessages.length,
  messages: previewMessages,
  status: "completed",
  title: "Analyze the quarterly forecast",
  updated_at: previewUpdatedAt,
};

function PreviewCore({ children }: { children: ReactNode }) {
  const [client] = useState(
    () =>
      new CoreClient(
        (onMessage) => ({
          post(raw) {
            const message = raw as {
              id: number;
              call?: string;
              subscribe?: { topic: string };
            };
            const answer = (data: unknown) => queueMicrotask(() => onMessage(data));
            if (message.subscribe?.topic === "taskConversation")
              answer({
                id: message.id,
                value: {
                  status: "ready",
                  messages: normalizeServerMessages(
                    previewMessages,
                    [],
                    previewConversation.kind
                  ),
                },
              });
            else if (message.call) answer({ id: message.id, ok: null });
          },
          close() {},
        }),
        { schedule: () => undefined }
      )
  );
  return <CoreProvider client={client}>{children}</CoreProvider>;
}

const previewTask: TaskConversationPreviewTarget = {
  conversationId,
  groupId,
  status: "completed",
  title: previewConversation.title,
  updatedAt: previewUpdatedAt,
  workspaceId,
};

const groups: readonly CommandPaletteGroup[] = [
  {
    heading: "Tasks",
    id: "task-history",
    items: [
      {
        icon: <CircleCheckIcon className="text-fg-success-primary" />,
        meta: "Aug 30",
        title: previewConversation.title,
        value: conversationId,
      },
    ],
  },
];

describe("TaskConversationPreview", () => {
  it("renders the conversation preview inside CommandPalette with real geometry", async () => {
    await page.viewport(1280, 800);
    render(
      <CommaI18nProvider locale={locale}>
        <div className="min-h-screen bg-window p-4xl">
          <CommandPalette
            activeValue={conversationId}
            groups={groups}
            label="Search Comma"
            onActiveValueChange={() => {}}
            onOpenChange={() => {}}
            onQueryChange={() => {}}
            onSelect={() => {}}
            open
            placeholder="Search tasks"
            preview={
              <PreviewCore>
                <TaskConversationPreview searchQuery="" task={previewTask} />
              </PreviewCore>
            }
            previewLabel="Task preview"
            query=""
          />
        </div>
      </CommaI18nProvider>
    );

    const preview = page.getByText(
      "Load the forecast workbook and identify the available signals."
    );
    await expect.element(preview).toBeVisible();
    expect(preview.element().getBoundingClientRect().width).toBeGreaterThan(0);
  });
});
