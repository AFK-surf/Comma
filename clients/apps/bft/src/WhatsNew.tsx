import { Dialog } from "@comma/ui/components/dialog";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { Toast } from "@comma/ui/components/toast";
import { useState } from "react";
import {
  readSeenEntry,
  unseenEntry,
  writeSeenEntry,
  type ChangelogEntry,
} from "./changelog";
import { locale, messages } from "./messages";

const t = messages.whatsNew;

function browserStorage(): Storage | undefined {
  try {
    return window.localStorage;
  } catch {
    return undefined;
  }
}

/**
 * Tells a user once about the newest dashboard update: a toast until they
 * close it or open the list. The account menu opens the list through
 * `listOpen` at any time. What the user has seen is kept per user in this browser;
 * key it by `userId`.
 */
export function WhatsNew({
  entries,
  listOpen,
  onListOpenChange,
  storage = browserStorage(),
  userId,
}: {
  entries: readonly ChangelogEntry[];
  listOpen: boolean;
  onListOpenChange: (open: boolean) => void;
  storage?: Storage | undefined;
  userId: string;
}) {
  // Read once: the caller keys this by user.
  const [seenId, setSeenId] = useState(() => readSeenEntry(storage, userId));
  const unseen = unseenEntry(entries, seenId);

  const markSeen = () => {
    const newest = entries[0];
    if (!newest) return;
    writeSeenEntry(storage, userId, newest.id);
    setSeenId(newest.id);
  };

  const closeList = () => {
    markSeen();
    onListOpenChange(false);
  };

  return (
    <>
      {unseen && !listOpen ? (
        <div className="bft-whats-new-toast">
          <Toast
            actions={[
              {
                label: t.seeAll,
                onPress: () => {
                  markSeen();
                  onListOpenChange(true);
                },
              },
            ]}
            description={unseen.title}
            intent="info"
            onClose={markSeen}
            testId="whats-new-toast"
            title={t.toastTitle}
            variant="action"
          />
        </div>
      ) : null}
      {listOpen ? (
        <Dialog
          actions={[
            {
              label: t.close,
              hierarchy: "secondary-gray",
              onPress: closeList,
            },
          ]}
          className="bft-dialog-wide"
          isOpen
          onOpenChange={(open) => {
            if (!open) closeList();
          }}
          title={t.title}
        >
          <ScrollArea
            className="bft-dialog-body"
            edgeEffect="none"
            orientation="vertical"
            scrollbarVisibility="hover"
            viewportClassName="bft-dialog-scroll"
          >
            <ol className="bft-whats-new-list">
              {entries.map((entry) => (
                <li className="bft-whats-new-entry" key={entry.id}>
                  <h3>{entry.title}</h3>
                  <time dateTime={entry.id.slice(0, 10)}>
                    {formatEntryDate(entry.id)}
                  </time>
                  <ul>
                    {entry.items.map((item) => (
                      <li key={item}>{item}</li>
                    ))}
                  </ul>
                </li>
              ))}
            </ol>
          </ScrollArea>
        </Dialog>
      ) : null}
    </>
  );
}

const dateFormat = new Intl.DateTimeFormat(locale === "zh_Hans" ? "zh-CN" : "en", {
  dateStyle: "long",
  timeZone: "UTC",
});

/** The release day in an entry id (`YYYY-MM-DD`, maybe with a suffix). */
function formatEntryDate(id: string) {
  const day = new Date(`${id.slice(0, 10)}T00:00:00Z`);
  return Number.isNaN(day.getTime()) ? id : dateFormat.format(day);
}
