// A document snapshot this window imported, refreshed or removed: the Task's Files read again at once, wherever they
// show (the import may have started from the message being written, outside the Files section).
import { useEffect, useState } from "react";

const listeners = new Set<(task: string) => void>();

const taskKey = (groupId: string, conversationId: string) =>
  `${groupId}:${conversationId}`;

export function noteDocSnapshotChange(groupId: string, conversationId: string): void {
  const task = taskKey(groupId, conversationId);
  for (const listener of listeners) listener(task);
}

/** Counts this window's snapshot changes to the Task: a read keyed on it happens again after each. */
export function useDocSnapshotChanges(groupId: string, conversationId: string): number {
  const [changes, setChanges] = useState(0);
  useEffect(() => {
    const task = taskKey(groupId, conversationId);
    const listener = (changed: string) => {
      if (changed === task) setChanges((count) => count + 1);
    };
    listeners.add(listener);
    return () => {
      listeners.delete(listener);
    };
  }, [conversationId, groupId]);
  return changes;
}
