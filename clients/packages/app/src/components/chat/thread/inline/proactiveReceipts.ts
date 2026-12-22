import { createContext } from "react";

export type ProactiveInteraction = "copied" | "link_opened";

/**
 * Says that the person used a message (copied its code, opened its link). The live conversation gives it and decides
 * whether that message takes a receipt; elsewhere nothing is recorded.
 */
export const ProactiveReceiptContext = createContext<
  ((messageId: string, action: ProactiveInteraction) => void) | undefined
>(undefined);
