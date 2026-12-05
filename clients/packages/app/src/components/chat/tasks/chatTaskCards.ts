import {
  messageTaskPresentations,
  sameMessageTaskPresentation,
  type ChatMessage,
  type MessageTaskPresentation,
} from "@comma/core/chat";
import { createContext, useLayoutEffect, useState } from "react";
import { MAX_FOCUS_TASK_FEEDS } from "../thread/activity/activityFocus";

export { messageTaskPresentations };

/**
 * The chat's presented Task cards and Task list views, shared by its rows.
 * Rows read their own message's presentation (1–2 Tasks as cards, 3+ Tasks as
 * a compact list view) and whether a card follows its Worker; each answer is a
 * stable value, so one new message re-renders only the rows it affects.
 *
 * A card follows its Worker's steps only for the MAX_FOCUS_TASK_FEEDS most
 * recently announced running Tasks shown as cards, as the chat's activity
 * bubble does. Each followed card costs one Participant feed and one Session
 * history stream; list rows and other cards show status and metadata without
 * opening Worker feeds.
 */
export class ChatTaskCards {
  private presentations = new Map<string, MessageTaskPresentation>();
  /** Each card-mode Task's latest appearance order in the transcript. */
  private order = new Map<string, number>();
  /** How many cards show each Task running. */
  private running = new Map<string, number>();
  private followed: ReadonlySet<string> = new Set();
  private enabled = false;
  private listeners = new Set<() => void>();

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  presentationOf(messageId: string | undefined): MessageTaskPresentation | undefined {
    return messageId ? this.presentations.get(messageId) : undefined;
  }

  follows(conversationId: string): boolean {
    return this.followed.has(conversationId);
  }

  update(messages: readonly ChatMessage[], enabled: boolean) {
    const nextRaw = messageTaskPresentations(messages);
    const next = new Map<string, MessageTaskPresentation>();
    let changed = nextRaw.size !== this.presentations.size;
    for (const [messageId, candidate] of nextRaw) {
      const previous = this.presentations.get(messageId);
      if (sameMessageTaskPresentation(previous, candidate)) {
        next.set(messageId, previous!);
      } else {
        next.set(messageId, candidate);
        changed = true;
      }
    }
    this.enabled = enabled;
    if (changed) {
      this.presentations = next;
      const order = new Map<string, number>();
      let index = 0;
      for (const presentation of next.values()) {
        if (presentation.mode !== "cards") continue;
        for (const task of presentation.tasks) {
          order.set(task.conversationId, index++);
        }
      }
      this.order = order;
    }
    if (this.refollow() || changed) this.notify();
  }

  /**
   * Counts a card that shows its Task running, until the returned release. A
   * Task can have two cards (a reply thread draws its message again), so it
   * stays running until no card holds it.
   */
  holdRunning(conversationId: string): () => void {
    const holds = (this.running.get(conversationId) ?? 0) + 1;
    this.running.set(conversationId, holds);
    if (holds === 1 && this.refollow()) this.notify();
    return () => {
      const left = this.running.get(conversationId)! - 1;
      if (left > 0) {
        this.running.set(conversationId, left);
        return;
      }
      this.running.delete(conversationId);
      if (this.refollow()) this.notify();
    };
  }

  private refollow(): boolean {
    const next = this.enabled
      ? new Set(
          [...this.running.keys()]
            .filter((id) => this.order.has(id))
            .toSorted((left, right) => this.order.get(right)! - this.order.get(left)!)
            .slice(0, MAX_FOCUS_TASK_FEEDS)
        )
      : new Set<string>();
    if (
      next.size === this.followed.size &&
      [...next].every((id) => this.followed.has(id))
    )
      return false;
    this.followed = next;
    return true;
  }

  private notify() {
    for (const listener of this.listeners) listener();
  }
}

export const ChatTaskCardsContext = createContext<ChatTaskCards | undefined>(undefined);

/**
 * One chat surface's Task cards. `follow` is whether the surface may read
 * Workers' steps now: a retained surface that is not shown follows none.
 */
export function useChatTaskCards(messages: readonly ChatMessage[], follow: boolean) {
  const [cards] = useState(() => new ChatTaskCards());
  useLayoutEffect(() => cards.update(messages, follow), [cards, messages, follow]);
  return cards;
}
