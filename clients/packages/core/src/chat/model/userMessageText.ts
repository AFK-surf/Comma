// What a person's message says, read out of the text a client wrote for the model: the text itself, the passages it
// quotes, the text and workspace files it attached, and a command it names. The page element it was sent about is
// context for the model alone. Every client shows the message from this (`ChatMessage.display`); none reads the wire
// text again.
import type { ChatMessagePart } from "@comma/chat-contract";
import {
  modelMentionsAsWords,
  requestMentionsAsWords,
  shareMentionsAsWords,
  slackMentionsAsWords,
  splitUserTaskMentionParts,
} from "./mentionSerialization.ts";
import {
  parseAttachedTextBlocks,
  parseAttachmentsBlock,
  parseQuotedTextBlock,
  type AttachedText,
  type AttachedWorkspaceFile,
} from "./protocol.ts";

export type UserMessageDisplay = {
  /** The person's own words: what Copy copies. */
  body: string;
  quotes: string[];
  /** Text attached as a block, such as a Routine item; present when there is some. */
  texts?: AttachedText[] | undefined;
  files: AttachedWorkspaceFile[];
  /** The body is a command (`<salix-command>name</salix-command>`), shown as `/name`. */
  command?: string | undefined;
  /** True when the message carried a `<whiteboard_selection_context>` reminder (compact quote image layout). */
  fromWhiteboardSelection?: boolean | undefined;
};

export const BROWSER_ELEMENT_INSPECTION_CONTEXT_PATTERN =
  /\s*<user-reminder>\s*<browser-element-inspection\s+id="([^"]+)"\s*\/>\s*<browser_element_context>([\s\S]*?)<\/browser_element_context>\s*<\/user-reminder>\s*$/u;

/** A PDF area a person asked about (Request edits): context for the model, the chat shows its screenshot. */
export const PDF_REGION_CONTEXT_PATTERN =
  /\s*<user-reminder>\s*<pdf_region_context>[\s\S]*?<\/pdf_region_context>\s*<\/user-reminder>\s*$/u;

/** Passages of a document a person selected to have changed: which file and where, for the model; the chat shows the words. */
export const DOCUMENT_SELECTION_CONTEXT_PATTERN =
  /\s*<user-reminder>\s*<document_selection_context>[\s\S]*?<\/document_selection_context>\s*<\/user-reminder>\s*$/u;

/** Whiteboard items a person asked about or had edited in their Task: their place on the board is for the model. */
export const WHITEBOARD_CONTEXT_PATTERN =
  /(?:\s*<user-reminder>\s*<whiteboard_(?:edit|selection)_context\b[\s\S]*?<\/user-reminder>)+\s*$/u;

const COMMAND_PATTERN = /^\s*<salix-command>([^<]{0,256})<\/salix-command>\s*$/u;

/**
 * A person's message as it is shown. Its parts trail one another on the wire: the files last (an inspected element's
 * screenshot uploads after its message is written), the inspected element before them, the quotes and then the
 * attached texts leading the body.
 */
export function decodeUserMessage(text: string): UserMessageDisplay {
  const attached = parseAttachmentsBlock(text);
  // An inspected element, a PDF area or a document's passage is context for the agent; the chat shows its screenshot instead.
  const withoutDocumentAndElement = (
    BROWSER_ELEMENT_INSPECTION_CONTEXT_PATTERN.test(attached.body)
      ? stripBrowserElementInspectionContext(attached.body)
      : attached.body.replace(PDF_REGION_CONTEXT_PATTERN, "")
  )
    // A document's passages come before an element's block, so they are the end once that is off.
    .replace(DOCUMENT_SELECTION_CONTEXT_PATTERN, "");
  const fromWhiteboardSelection = WHITEBOARD_CONTEXT_PATTERN.test(
    withoutDocumentAndElement
  );
  const quoted = parseQuotedTextBlock(
    withoutDocumentAndElement.replace(WHITEBOARD_CONTEXT_PATTERN, "").trimEnd()
  );
  const texts = parseAttachedTextBlocks(quoted.body);
  const command = COMMAND_PATTERN.exec(texts.body)?.[1]?.trim();
  return {
    body: texts.body,
    quotes: quoted.quotes,
    ...(texts.texts.length > 0 ? { texts: texts.texts } : {}),
    files: attached.attachments,
    ...(command ? { command } : {}),
    ...(fromWhiteboardSelection ? { fromWhiteboardSelection: true } : {}),
  };
}

/** The parts a person's message shows: its body (a command as `/name`), its mentioned Tasks as their chips. */
export function userParts(display: UserMessageDisplay): ChatMessagePart[] {
  const shown = display.command
    ? `/${display.command}`
    : slackMentionsAsWords(
        shareMentionsAsWords(requestMentionsAsWords(modelMentionsAsWords(display.body)))
      );
  return splitUserTaskMentionParts(shown) ?? [{ kind: "markdown", text: shown }];
}

export function stripBrowserElementInspectionContext(message: string) {
  return message.replace(BROWSER_ELEMENT_INSPECTION_CONTEXT_PATTERN, "").trimEnd();
}
