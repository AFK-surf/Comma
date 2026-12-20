// Electron against the shared proactivity rules (clients/shared/proactivity-rules.json),
// which the Pion desktop and the server also replay.
import { describe, expect, it } from "vitest";

import rules from "../../../../../../shared/proactivity-rules.json";
import {
  ANCHOR_TYPES,
  BREAKPOINT_KINDS,
  IDLE_PAUSE_MS,
  LOCAL_WRITING_INTENTS,
  parseStrongAnchor,
  SELECTION_PAUSE_MS,
} from "../anchor-trigger";
import { CHAT_APPS } from "../lane-f-engine";
import {
  ALLOWED_BROWSER_DOC_HOSTS,
  ALLOWED_COMPOSER_BUNDLE_IDS,
  BROWSER_BUNDLE_IDS,
  BUILT_IN_BLOCKED_BUNDLE_IDS,
  BULK_PASTE_CHARS,
  FULLSCREEN_WRITING_BUNDLE_IDS,
  hasResidualSecret,
  INSIDE_TEXT_AREA_PT,
  isAllowedBrowserDocOrigin,
  MAIL_BUNDLE_IDS,
  MAX_TEXT_CHARS,
  MIN_COMPOSER_HEIGHT_PT,
  MIN_COMPOSER_WIDTH_PT,
  MIN_TEXT_CHARS,
  NON_DRAFT_SUBROLES,
  OWN_BUNDLE_ID_PREFIX,
  PRIVATE_WINDOW_TITLE_MARKERS,
  redactSensitiveTextSafe,
  STABLE_TEXT_CJK_MS,
  STABLE_TEXT_MS,
  SUITE_DOC_PATH_PREFIXES,
  TALL_TEXT_AREA_PT,
  TOP_CHROME_STRIP_PT,
  WEB_AREA_COMPOSER_BUNDLE_IDS,
} from "../scope-and-veto";

const sorted = (values: Iterable<string>) => [...values].toSorted();

describe("shared proactivity rules", () => {
  it("match Electron's bundle ids, hosts, bounds and timings", () => {
    const { bundle_ids: ids, browser_doc_hosts: hosts } = rules;
    expect(rules.version).toBe(1);
    expect(OWN_BUNDLE_ID_PREFIX).toBe(ids.own_prefix);
    expect(BUILT_IN_BLOCKED_BUNDLE_IDS).toEqual(ids.built_in_blocked);
    expect(BROWSER_BUNDLE_IDS).toEqual(ids.browsers);
    expect(sorted(CHAT_APPS)).toEqual(sorted(ids.chat_composers));
    expect(sorted(MAIL_BUNDLE_IDS)).toEqual(sorted(ids.mail_composers));
    expect(sorted(ALLOWED_COMPOSER_BUNDLE_IDS)).toEqual(sorted(ids.allowed_composers));
    expect(sorted(WEB_AREA_COMPOSER_BUNDLE_IDS)).toEqual(
      sorted(ids.web_area_composers)
    );
    expect(sorted(FULLSCREEN_WRITING_BUNDLE_IDS)).toEqual(
      sorted(ids.fullscreen_writing)
    );

    expect(ALLOWED_BROWSER_DOC_HOSTS).toEqual(hosts.allowed_hosts);
    expect(sorted([...hosts.pure_doc_hosts, ...hosts.suite_hosts])).toEqual(
      sorted(hosts.allowed_hosts)
    );
    expect(SUITE_DOC_PATH_PREFIXES).toEqual(hosts.suite_doc_path_prefixes);

    const { non_draft_subroles, private_window_markers, ...sizes } = rules.ui_and_veto;
    expect(sorted(NON_DRAFT_SUBROLES)).toEqual(sorted(non_draft_subroles));
    expect(PRIVATE_WINDOW_TITLE_MARKERS).toEqual(private_window_markers);
    expect({
      min_composer_width_pt: MIN_COMPOSER_WIDTH_PT,
      min_composer_height_pt: MIN_COMPOSER_HEIGHT_PT,
      top_chrome_strip_pt: TOP_CHROME_STRIP_PT,
      tall_text_area_pt: TALL_TEXT_AREA_PT,
      inside_text_area_pt: INSIDE_TEXT_AREA_PT,
    }).toEqual(sizes);

    expect({
      stable_text_ms: STABLE_TEXT_MS,
      stable_text_cjk_ms: STABLE_TEXT_CJK_MS,
      idle_pause_ms: IDLE_PAUSE_MS,
      selection_pause_ms: SELECTION_PAUSE_MS,
    }).toEqual(rules.timings_ms);
    expect({
      min_text_chars: MIN_TEXT_CHARS,
      max_text_chars: MAX_TEXT_CHARS,
      bulk_paste_chars: BULK_PASTE_CHARS,
    }).toEqual(rules.text_bounds);
  });

  it("match Electron's wire enums", () => {
    const wire = rules.wire_enums;
    expect(ANCHOR_TYPES).toEqual(wire.anchor_types);
    expect(BREAKPOINT_KINDS).toEqual(wire.breakpoint_kinds);
    expect(LOCAL_WRITING_INTENTS).toEqual(wire.local_writing_intents);
    // Every server deliverable format is a local writing intent a client can send.
    for (const format of wire.deliverable_formats)
      expect(LOCAL_WRITING_INTENTS).toContain(format);
  });

  it.each(rules.vectors.browser_doc_origins)(
    "browser document origin $page_origin ($anchor_url)",
    ({ page_origin, anchor_url, expected }) => {
      expect(isAllowedBrowserDocOrigin(page_origin, anchor_url)).toBe(expected);
    }
  );

  it.each(rules.vectors.strong_anchors)("strong anchor $raw", (vector) => {
    expect(parseStrongAnchor(vector.raw)).toEqual(
      vector.ok
        ? {
            ok: true,
            anchor: {
              type: vector.type,
              key: vector.key,
              documentEdge: vector.document_edge,
            },
          }
        : { ok: false, reason: vector.rejection }
    );
  });

  it.each(rules.vectors.pii_redaction)("redacts $input", (vector) => {
    const result = redactSensitiveTextSafe(vector.input);
    expect(result.ok).toBe(vector.expected_ok);
    if (result.ok) {
      expect(result.text).toBe(vector.expected_text);
      expect(result.redactionsCount).toBeGreaterThanOrEqual(vector.min_redactions);
    }
    expect(hasResidualSecret(vector.input)).toBe(vector.expected_residual_secret);
  });
});
