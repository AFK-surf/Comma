-- Scrub interactive control `value` strings previously projected from legacy
-- Slack `attachments` (`actions`/`blocks`) into `body_text`, while preserving
-- visible `attachments[*].fields[*]` values and clean `BlockText.flatten` rows.
-- Rotates `source_write_id` only when `body_text` actually changes so downstream
-- search reconciliation rebuilds affected documents; reaches a strict fixed
-- point after one run.
--
-- Pre-filters both `slack_messages FINAL` and `slack_message_payloads FINAL` by
-- the union of primary keys whose stored `payload` has `attachments`, and streams
-- in small single-threaded blocks with forced short-circuit evaluation so multi-
-- partition `FullSortingMergeJoin` and JSON/regex evaluation stay O(|attachments|)
-- instead of O(total table bytes).

INSERT INTO {{database}}.slack_messages (
  event_date, tenant_id, workspace_id, channel_id, message_ts_us, message_ts, thread_ts,
  version, deleted, actor_kind, actor_id, actor_label, subtype, text, body_text, blocks,
  payload, observed_ts_us, files, file_count, reply_count, edited_ts, ingest_source,
  ingest_at, source_write_id
)
WITH
  (p.message_ts_us > 0 AND p.version >= m.version) AS has_p,
  (p.message_ts_us > 0 AND (p.version >= m.version OR (m.payload = '' AND NOT m.deleted))) AS use_p_payload,
  if(has_p, p.version, m.version) AS final_version,
  if(use_p_payload AND p.payload != '', p.payload, m.payload) AS final_payload,
  (NOT m.deleted AND final_payload != '' AND JSONLength(final_payload, 'attachments') > 0) AS is_candidate,
  if(p.text != '', p.text, JSONExtractString(p.payload, 'text')) AS p_eff_text,
  multiIf(
    m.text != '',
    m.text,
    m.payload != '',
    JSONExtractString(m.payload, 'text'),
    use_p_payload,
    p_eff_text,
    ''
  ) AS m_eff_text,
  (p.payload != '' AND m.payload != p.payload AND JSONHas(p.payload, 'text') = 1 AND JSONType(p.payload, 'text') = 'String') AS p_explicit_text,
  multiIf(
    p.message_ts_us > 0 AND p.version > m.version,
    if(p_eff_text != '' OR p.payload != '', p_eff_text, m_eff_text),
    has_p AND (p_eff_text != '' OR p_explicit_text),
    p_eff_text,
    m_eff_text
  ) AS final_text,
  multiIf(
    has_p AND p.body_text != '',
    p.body_text,
    has_p AND p.payload != '' AND m.payload != p.payload,
    '',
    m.body_text
  ) AS existing_body,
  '^(?:[\\s\\p{Z}]|\\x{0085}|\\x{FEFF})+|(?:[\\s\\p{Z}]|\\x{0085}|\\x{FEFF})+$' AS ws_re,
  if(is_candidate, ifNull(JSONExtractRaw(final_payload, 'blocks'), ''), '') AS blocks_raw,
  if(is_candidate, ifNull(JSONExtractRaw(final_payload, 'attachments'), ''), '') AS att_raw,
  if(is_candidate, JSONExtractArrayRaw(final_payload, 'attachments'), CAST([] AS Array(String))) AS att_arr,
  arrayFlatten(arrayMap(att -> JSONExtractArrayRaw(att, 'fields'), att_arr)) AS att_fields,
  if(
    is_candidate,
    arrayDistinct(
      arrayFilter(
        x -> x != '' AND (final_text = '' OR position(final_text, x) = 0),
        arrayMap(
          x -> replaceRegexpAll(x, ws_re, ''),
          arrayConcat(
            arrayMap(
              x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
              extractAll(
                blocks_raw,
                '(?:^|[{,])\\s*"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status)"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"'
              )
            ),
            arrayFlatten(
              arrayMap(
                att -> [
                  if(JSONType(att, 'pretext') = 'String', JSONExtractString(att, 'pretext'), ''),
                  if(JSONType(att, 'author_name') = 'String', JSONExtractString(att, 'author_name'), ''),
                  if(JSONType(att, 'title') = 'String', JSONExtractString(att, 'title'), ''),
                  if(JSONType(att, 'subtitle') = 'String', JSONExtractString(att, 'subtitle'), ''),
                  if(JSONType(att, 'text') = 'String', JSONExtractString(att, 'text'), ''),
                  if(JSONType(att, 'body') = 'String', JSONExtractString(att, 'body'), ''),
                  if(JSONType(att, 'subtext') = 'String', JSONExtractString(att, 'subtext'), ''),
                  if(JSONType(att, 'description') = 'String', JSONExtractString(att, 'description'), ''),
                  if(JSONType(att, 'label') = 'String', JSONExtractString(att, 'label'), ''),
                  if(JSONType(att, 'hint') = 'String', JSONExtractString(att, 'hint'), ''),
                  if(JSONType(att, 'placeholder') = 'String', JSONExtractString(att, 'placeholder'), ''),
                  if(JSONType(att, 'status') = 'String', JSONExtractString(att, 'status'), ''),
                  if(JSONType(att, 'fallback') = 'String', JSONExtractString(att, 'fallback'), ''),
                  if(JSONType(att, 'footer') = 'String', JSONExtractString(att, 'footer'), '')
                ],
                att_arr
              )
            ),
            arrayFlatten(
              arrayMap(
                f -> [
                  if(JSONType(f, 'title') = 'String', JSONExtractString(f, 'title'), ''),
                  if(JSONType(f, 'value') = 'String', JSONExtractString(f, 'value'), '')
                ],
                att_fields
              )
            ),
            arrayMap(
              x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
              extractAll(
                att_raw,
                '(?:^|[{,])\\s*"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status|author_name|footer)"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"'
              )
            ),
            arrayMap(
              obj -> multiIf(
                JSONExtractString(obj, 'type') = 'user' AND JSONType(obj, 'user_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'user_id'), ws_re, '') != '',
                  concat('<@', replaceRegexpAll(JSONExtractString(obj, 'user_id'), ws_re, ''), '>'),
                JSONExtractString(obj, 'type') = 'channel' AND JSONType(obj, 'channel_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'channel_id'), ws_re, '') != '',
                  concat('<#', replaceRegexpAll(JSONExtractString(obj, 'channel_id'), ws_re, ''), '>'),
                JSONExtractString(obj, 'type') = 'usergroup' AND JSONType(obj, 'usergroup_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'usergroup_id'), ws_re, '') != '',
                  concat('<!subteam^', replaceRegexpAll(JSONExtractString(obj, 'usergroup_id'), ws_re, ''), '>'),
                JSONExtractString(obj, 'type') = 'broadcast' AND JSONType(obj, 'range') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'range'), ws_re, '') != '',
                  concat('<!', replaceRegexpAll(JSONExtractString(obj, 'range'), ws_re, ''), '>'),
                JSONExtractString(obj, 'type') = 'emoji' AND JSONType(obj, 'name') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'name'), ws_re, '') != '',
                  concat(':', replaceRegexpAll(JSONExtractString(obj, 'name'), ws_re, ''), ':'),
                JSONExtractString(obj, 'type') = 'link' AND (JSONType(obj, 'text') != 'String' OR replaceRegexpAll(JSONExtractString(obj, 'text'), ws_re, '') = '') AND JSONType(obj, 'url') = 'String',
                  replaceRegexpAll(JSONExtractString(obj, 'url'), ws_re, ''),
                ''
              ),
              arrayFilter(
                obj -> JSONType(obj, 'type') = 'String' AND JSONExtractString(obj, 'type') IN ('user', 'channel', 'usergroup', 'broadcast', 'emoji', 'link'),
                extractAll(
                  concat(blocks_raw, ' ', att_raw),
                  '\\{(?:[^{}"]|"(?:[^"\\\\]|\\\\.)*"|"style"\\s*:\\s*\\{[^{}]*\\})*\\}'
                )
              )
            )
          )
        )
      )
    ),
    CAST([] AS Array(String))
  ) AS projected_fragments,
  if(
    is_candidate,
    substringUTF8(arrayStringConcat(projected_fragments, ' '), 1, 64000),
    ''
  ) AS projected_body_text,
  if(is_candidate, arrayFilter(l -> l != '', splitByChar('\n', arrayStringConcat(projected_fragments, '\n'))), CAST([] AS Array(String))) AS legit_lines,
  if(is_candidate, splitByChar('\n', existing_body), CAST([] AS Array(String))) AS existing_lines,
  if(
    NOT is_candidate OR (
      existing_body != '' AND (
        existing_body = projected_body_text
        OR (
          lengthUTF8(existing_body) < 64000
          AND arrayAll(l -> l = '' OR has(legit_lines, l), existing_lines)
        )
        OR (
          lengthUTF8(existing_body) >= 64000
          AND length(existing_lines) > 0
          AND arrayAll(l -> l = '' OR has(legit_lines, l), arraySlice(existing_lines, 1, greatest(length(existing_lines) - 1, 0)))
          AND (existing_lines[length(existing_lines)] = '' OR arrayExists(legit -> startsWith(legit, existing_lines[length(existing_lines)]), legit_lines))
        )
      )
    ),
    existing_body,
    projected_body_text
  ) AS final_body_text
SELECT
  m.event_date, m.tenant_id, m.workspace_id, m.channel_id, m.message_ts_us, m.message_ts,
  m.thread_ts, final_version, m.deleted, m.actor_kind, m.actor_id, m.actor_label, m.subtype,
  final_text, final_body_text, m.blocks, final_payload,
  if(p.message_ts_us > 0 AND p.version > m.version AND p.observed_ts_us > 0, p.observed_ts_us, m.observed_ts_us),
  m.files, m.file_count, m.reply_count, m.edited_ts, m.ingest_source,
  m.ingest_at, generateUUIDv4()
FROM (
  SELECT
    event_date, tenant_id, workspace_id, channel_id, message_ts_us, message_ts,
    thread_ts, version, deleted, actor_kind, actor_id, actor_label, subtype,
    text, body_text, blocks, payload, observed_ts_us, files, file_count,
    reply_count, edited_ts, ingest_source, ingest_at
  FROM {{database}}.slack_messages FINAL
  WHERE (tenant_id, workspace_id, channel_id, message_ts_us) IN (
    SELECT tenant_id, workspace_id, channel_id, message_ts_us
    FROM {{database}}.slack_messages
    PREWHERE JSONLength(payload, 'attachments') > 0
    WHERE NOT deleted
    UNION DISTINCT
    SELECT tenant_id, workspace_id, channel_id, message_ts_us
    FROM {{database}}.slack_message_payloads
    PREWHERE JSONLength(payload, 'attachments') > 0
  )
) AS m
LEFT JOIN (
  SELECT
    tenant_id, workspace_id, channel_id, message_ts_us, version, payload, text,
    body_text, observed_ts_us
  FROM {{database}}.slack_message_payloads FINAL
  WHERE (tenant_id, workspace_id, channel_id, message_ts_us) IN (
    SELECT tenant_id, workspace_id, channel_id, message_ts_us
    FROM {{database}}.slack_messages
    PREWHERE JSONLength(payload, 'attachments') > 0
    WHERE NOT deleted
    UNION DISTINCT
    SELECT tenant_id, workspace_id, channel_id, message_ts_us
    FROM {{database}}.slack_message_payloads
    PREWHERE JSONLength(payload, 'attachments') > 0
  )
) AS p ON
  p.tenant_id = m.tenant_id
  AND p.workspace_id = m.workspace_id
  AND p.channel_id = m.channel_id
  AND p.message_ts_us = m.message_ts_us
WHERE is_candidate
  AND m.body_text != final_body_text
SETTINGS
  join_use_nulls = 0,
  do_not_merge_across_partitions_select_final = 1,
  join_algorithm = 'full_sorting_merge',
  short_circuit_function_evaluation = 'force_enable',
  max_threads = 1,
  max_insert_threads = 1,
  max_block_size = 512,
  max_joined_block_size_rows = 512,
  min_insert_block_size_rows = 0,
  min_insert_block_size_bytes = 8388608
;

INSERT INTO {{database}}.slack_message_payloads (
  event_date, tenant_id, workspace_id, channel_id, message_ts_us, version, payload,
  text, body_text, observed_ts_us, ingest_at, source_write_id
)
WITH
  if(p.payload != '', p.payload, m.payload) AS final_payload,
  (p.version >= m.version AND NOT m.deleted AND final_payload != '' AND JSONLength(final_payload, 'attachments') > 0) AS is_candidate,
  if(p.text != '', p.text, JSONExtractString(p.payload, 'text')) AS p_eff_text,
  if(m.text != '', m.text, JSONExtractString(m.payload, 'text')) AS m_eff_text,
  (p.payload != '' AND m.payload != p.payload AND JSONHas(p.payload, 'text') = 1 AND JSONType(p.payload, 'text') = 'String') AS p_explicit_text,
  multiIf(
    p.version > m.version,
    if(p_eff_text != '' OR p.payload != '', p_eff_text, m_eff_text),
    p_eff_text != '' OR p_explicit_text,
    p_eff_text,
    m_eff_text
  ) AS final_text,
  multiIf(
    p.body_text != '',
    p.body_text,
    p.payload != '' AND m.payload != p.payload,
    '',
    m.body_text
  ) AS existing_body,
  '^(?:[\\s\\p{Z}]|\\x{0085}|\\x{FEFF})+|(?:[\\s\\p{Z}]|\\x{0085}|\\x{FEFF})+$' AS ws_re,
  if(is_candidate, ifNull(JSONExtractRaw(final_payload, 'blocks'), ''), '') AS blocks_raw,
  if(is_candidate, ifNull(JSONExtractRaw(final_payload, 'attachments'), ''), '') AS att_raw,
  if(is_candidate, JSONExtractArrayRaw(final_payload, 'attachments'), CAST([] AS Array(String))) AS att_arr,
  arrayFlatten(arrayMap(att -> JSONExtractArrayRaw(att, 'fields'), att_arr)) AS att_fields,
  if(
    is_candidate,
    arrayDistinct(
      arrayFilter(
        x -> x != '' AND (final_text = '' OR position(final_text, x) = 0),
        arrayMap(
          x -> replaceRegexpAll(x, ws_re, ''),
          arrayConcat(
            arrayMap(
              x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
              extractAll(
                blocks_raw,
                '(?:^|[{,])\\s*"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status)"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"'
              )
            ),
            arrayFlatten(
              arrayMap(
                att -> [
                  if(JSONType(att, 'pretext') = 'String', JSONExtractString(att, 'pretext'), ''),
                  if(JSONType(att, 'author_name') = 'String', JSONExtractString(att, 'author_name'), ''),
                  if(JSONType(att, 'title') = 'String', JSONExtractString(att, 'title'), ''),
                  if(JSONType(att, 'subtitle') = 'String', JSONExtractString(att, 'subtitle'), ''),
                  if(JSONType(att, 'text') = 'String', JSONExtractString(att, 'text'), ''),
                  if(JSONType(att, 'body') = 'String', JSONExtractString(att, 'body'), ''),
                  if(JSONType(att, 'subtext') = 'String', JSONExtractString(att, 'subtext'), ''),
                  if(JSONType(att, 'description') = 'String', JSONExtractString(att, 'description'), ''),
                  if(JSONType(att, 'label') = 'String', JSONExtractString(att, 'label'), ''),
                  if(JSONType(att, 'hint') = 'String', JSONExtractString(att, 'hint'), ''),
                  if(JSONType(att, 'placeholder') = 'String', JSONExtractString(att, 'placeholder'), ''),
                  if(JSONType(att, 'status') = 'String', JSONExtractString(att, 'status'), ''),
                  if(JSONType(att, 'fallback') = 'String', JSONExtractString(att, 'fallback'), ''),
                  if(JSONType(att, 'footer') = 'String', JSONExtractString(att, 'footer'), '')
                ],
                att_arr
              )
            ),
            arrayFlatten(
              arrayMap(
                f -> [
                  if(JSONType(f, 'title') = 'String', JSONExtractString(f, 'title'), ''),
                  if(JSONType(f, 'value') = 'String', JSONExtractString(f, 'value'), '')
                ],
                att_fields
              )
            ),
            arrayMap(
              x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
              extractAll(
                att_raw,
                '(?:^|[{,])\\s*"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status|author_name|footer)"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"'
              )
            ),
            arrayMap(
              obj -> multiIf(
                JSONExtractString(obj, 'type') = 'user' AND JSONType(obj, 'user_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'user_id'), ws_re, '') != '',
                  concat('<@', replaceRegexpAll(JSONExtractString(obj, 'user_id'), ws_re, ''), '>'),
                JSONExtractString(obj, 'type') = 'channel' AND JSONType(obj, 'channel_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'channel_id'), ws_re, '') != '',
                  concat('<#', replaceRegexpAll(JSONExtractString(obj, 'channel_id'), ws_re, ''), '>'),
                JSONExtractString(obj, 'type') = 'usergroup' AND JSONType(obj, 'usergroup_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'usergroup_id'), ws_re, '') != '',
                  concat('<!subteam^', replaceRegexpAll(JSONExtractString(obj, 'usergroup_id'), ws_re, ''), '>'),
                JSONExtractString(obj, 'type') = 'broadcast' AND JSONType(obj, 'range') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'range'), ws_re, '') != '',
                  concat('<!', replaceRegexpAll(JSONExtractString(obj, 'range'), ws_re, ''), '>'),
                JSONExtractString(obj, 'type') = 'emoji' AND JSONType(obj, 'name') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'name'), ws_re, '') != '',
                  concat(':', replaceRegexpAll(JSONExtractString(obj, 'name'), ws_re, ''), ':'),
                JSONExtractString(obj, 'type') = 'link' AND (JSONType(obj, 'text') != 'String' OR replaceRegexpAll(JSONExtractString(obj, 'text'), ws_re, '') = '') AND JSONType(obj, 'url') = 'String',
                  replaceRegexpAll(JSONExtractString(obj, 'url'), ws_re, ''),
                ''
              ),
              arrayFilter(
                obj -> JSONType(obj, 'type') = 'String' AND JSONExtractString(obj, 'type') IN ('user', 'channel', 'usergroup', 'broadcast', 'emoji', 'link'),
                extractAll(
                  concat(blocks_raw, ' ', att_raw),
                  '\\{(?:[^{}"]|"(?:[^"\\\\]|\\\\.)*"|"style"\\s*:\\s*\\{[^{}]*\\})*\\}'
                )
              )
            )
          )
        )
      )
    ),
    CAST([] AS Array(String))
  ) AS projected_fragments,
  if(
    is_candidate,
    substringUTF8(arrayStringConcat(projected_fragments, ' '), 1, 64000),
    ''
  ) AS projected_body_text,
  if(is_candidate, arrayFilter(l -> l != '', splitByChar('\n', arrayStringConcat(projected_fragments, '\n'))), CAST([] AS Array(String))) AS legit_lines,
  if(is_candidate, splitByChar('\n', existing_body), CAST([] AS Array(String))) AS existing_lines,
  if(
    NOT is_candidate OR (
      existing_body != '' AND (
        existing_body = projected_body_text
        OR (
          lengthUTF8(existing_body) < 64000
          AND arrayAll(l -> l = '' OR has(legit_lines, l), existing_lines)
        )
        OR (
          lengthUTF8(existing_body) >= 64000
          AND length(existing_lines) > 0
          AND arrayAll(l -> l = '' OR has(legit_lines, l), arraySlice(existing_lines, 1, greatest(length(existing_lines) - 1, 0)))
          AND (existing_lines[length(existing_lines)] = '' OR arrayExists(legit -> startsWith(legit, existing_lines[length(existing_lines)]), legit_lines))
        )
      )
    ),
    existing_body,
    projected_body_text
  ) AS final_body_text
SELECT
  p.event_date, p.tenant_id, p.workspace_id, p.channel_id, p.message_ts_us, p.version,
  final_payload, final_text, final_body_text, p.observed_ts_us, p.ingest_at, generateUUIDv4()
FROM (
  SELECT
    tenant_id, workspace_id, channel_id, message_ts_us, version, deleted, text,
    body_text, payload
  FROM {{database}}.slack_messages FINAL
  WHERE (tenant_id, workspace_id, channel_id, message_ts_us) IN (
    SELECT tenant_id, workspace_id, channel_id, message_ts_us
    FROM {{database}}.slack_messages
    PREWHERE JSONLength(payload, 'attachments') > 0
    WHERE NOT deleted
    UNION DISTINCT
    SELECT tenant_id, workspace_id, channel_id, message_ts_us
    FROM {{database}}.slack_message_payloads
    PREWHERE JSONLength(payload, 'attachments') > 0
  )
) AS m
INNER JOIN (
  SELECT
    event_date, tenant_id, workspace_id, channel_id, message_ts_us, version,
    payload, text, body_text, observed_ts_us, ingest_at
  FROM {{database}}.slack_message_payloads FINAL
  WHERE (tenant_id, workspace_id, channel_id, message_ts_us) IN (
    SELECT tenant_id, workspace_id, channel_id, message_ts_us
    FROM {{database}}.slack_messages
    PREWHERE JSONLength(payload, 'attachments') > 0
    WHERE NOT deleted
    UNION DISTINCT
    SELECT tenant_id, workspace_id, channel_id, message_ts_us
    FROM {{database}}.slack_message_payloads
    PREWHERE JSONLength(payload, 'attachments') > 0
  )
) AS p ON
  p.tenant_id = m.tenant_id
  AND p.workspace_id = m.workspace_id
  AND p.channel_id = m.channel_id
  AND p.message_ts_us = m.message_ts_us
WHERE p.version >= m.version
  AND is_candidate
  AND p.body_text != final_body_text
SETTINGS
  join_use_nulls = 0,
  do_not_merge_across_partitions_select_final = 1,
  join_algorithm = 'full_sorting_merge',
  short_circuit_function_evaluation = 'force_enable',
  max_threads = 1,
  max_insert_threads = 1,
  max_block_size = 512,
  max_joined_block_size_rows = 512,
  min_insert_block_size_rows = 0,
  min_insert_block_size_bytes = 8388608
;

ALTER TABLE {{database}}.slack_messages
  MATERIALIZE INDEX idx_text_body_lower
;
