# MarkdownStream

For incrementally arriving and completed Markdown. Import `MarkdownStream` from `@comma/ui` and load `@comma/ui/styles.css`.

## Document lifetime

- Keep `streamId` stable while one reply grows and is committed; change it only for a new document. `final` ends streaming presentation, not the document.
- Pass `content` or parsed `nodes`; the client core (`@comma/core/markdown`) owns Markdown semantics, and `MarkdownDocumentRenderer` renders the AST directly. Do not add a second rendering queue or timer.
- Do not repair stale content by changing all root keys. Custom components use the scoped registry in `MarkdownDocumentRenderer.tsx`; one message's registration never re-renders another.
- `**标签：**正文` closes bold after East Asian punctuation without rewriting source; `[x^2]` is math only when it reads as TeX; `[^id]` stays a footnote.

## Text and scheduling

- Default `animation="none"` shows text at once. Chat replies use `animation="reveal"` with no cursor: CSS Custom Highlight over existing Text nodes, no per-character elements, timers, blur, or measurement (durations and limits in `textReveal.ts`, `textRevealIdentity.ts`). Reduced motion or missing APIs leave clear text.
- Never apply `pretty` or `balance` wrapping to streaming blocks, and never switch wrapping at `final`.
- `animation="blur"` (or `ensureBlurAnimation`) is opt-in; `smoothStreaming` only affects blur. Do not opt chat replies into blur.

## Code and asynchronous rendering

Code never waits for highlighting; completed lines keep their tokens. Each code block has at most one async render in flight plus one replaceable latest request; no polling or retry; Worker failure leaves plain code. Use the shared viewport observer, never per-block scroll debounce or ResizeObserver. Fence languages that match built-in AST names render as code.

## Mixed blocks and media

- `blockPresentation="bubbles"` groups consecutive prose into `.markdown-stream-bubble[data-kind="prose"]` and gives each code, table, diagram, math, media, or custom root its own bubble; the last one has `data-last-slot` (do not use `:has()` over siblings: Chromium rechecks it per streamed node). Root thematic breaks end a bubble. Markdown never infers tool calls.
- A heading keeps `spacing-2xl` over it and `spacing-sm` under it, in bubbles, documents, list items and quotes. Text blocks keep `spacing-lg`.
- Tables use `table-auto` up to container width and scroll horizontally; `onTablePresenceChange` reports table slots. Columns keep the side their Markdown names, and digits have one width. Scrollable blocks use `ScrollArea` with `edgeEffect="none"`.
- Images use a fixed frame and a partial URL starts no request. Incomplete Mermaid stays source. Raw HTML follows the HTML policy; no audio/video players are created.

## File document resources

Drive and attachment previews pass `documentResourcePolicy` with the host `onOpenLink` and `htmlPolicy="escape"`: images become placeholders, Mermaid stays source, only explicit HTTP(S) links open through the host, and embedded URLs never trigger network requests.
