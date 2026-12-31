/**
 * The composer's words once a widget puts `text` there: in place of `last`, what the
 * same control put before, while that still stands as it was put, else after what is
 * written.
 */
export function withWidgetDraft(draft: string, text: string, last?: string): string {
  if (last && draft.includes(last)) return draft.replace(last, () => text);
  return draft ? `${draft}\n\n${text}` : text;
}
