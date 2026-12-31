-- Converge legacy `slack_messages` and same-or-higher-version
-- `slack_message_payloads` projections using one shared authoritative
-- `(final_version, final_payload, final_text, final_body_text)` rule, rotating
-- `source_write_id` only when a table's projected state actually changes.
-- Plain-text messages, mirrored `rich_text` rows, and `blocks: []` rows keep
-- `body_text` empty and are untouched. After one run both tables are at a
-- strict fixed point (re-running inserts zero rows and rotates zero IDs).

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
  if(
    existing_body != '',
    existing_body,
    if(
      final_payload != '' AND (JSONLength(final_payload, 'blocks') > 0 OR JSONLength(final_payload, 'attachments') > 0),
      trimBoth(
        arrayStringConcat(
          arrayDistinct(
            arrayFilter(
              x -> x != '' AND (final_text = '' OR position(final_text, x) = 0),
              arrayConcat(
                arrayMap(
                  x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
                  extractAll(
                    ifNull(JSONExtractRaw(final_payload, 'blocks'), ''),
                    '"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status)":"((?:[^"\\\\]|\\\\.)*)"'
                  )
                ),
                arrayMap(
                  x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
                  extractAll(
                    ifNull(JSONExtractRaw(final_payload, 'attachments'), ''),
                    '"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status|value|author_name|footer)":"((?:[^"\\\\]|\\\\.)*)"'
                  )
                )
              )
            )
          ),
          ' '
        )
      ),
      ''
    )
  ) AS final_body_text,
  if(
    final_payload != '' AND JSONType(final_payload, 'files') = 'Array',
    arraySlice(arrayFilter(x -> JSONType(x) = 'Object', JSONExtractArrayRaw(final_payload, 'files')), 1, 50),
    CAST([] AS Array(String))
  ) AS raw_file_objs,
  toUInt16(length(raw_file_objs)) AS projected_file_count,
  if(
    projected_file_count = 0,
    '[]',
    concat(
      '[',
      arrayStringConcat(
        arrayMap(
          f -> concat(
            '{"id":', replaceAll(toJSONString(trimBoth(if(JSONType(f, 'id') = 'String', JSONExtractString(f, 'id'), ''), ' \t\n\r')), '\\/', '/'),
            ',"mimetype":', replaceAll(toJSONString(trimBoth(if(JSONType(f, 'mimetype') = 'String', JSONExtractString(f, 'mimetype'), ''), ' \t\n\r')), '\\/', '/'),
            ',"name":', replaceAll(toJSONString(trimBoth(if(JSONType(f, 'name') = 'String', JSONExtractString(f, 'name'), ''), ' \t\n\r')), '\\/', '/'),
            ',"size":', toString(if(JSONType(f, 'size') IN ('Int64', 'UInt64') AND JSONExtractInt(f, 'size') >= 0, JSONExtractInt(f, 'size'), 0)),
            '}'
          ),
          raw_file_objs
        ),
        ','
      ),
      ']'
    )
  ) AS projected_files,
  if(
    final_payload = '' AND m.file_count > 0,
    m.files,
    if(projected_file_count = 0 AND m.file_count = 0 AND m.files IN ('', '[]'), m.files, projected_files)
  ) AS final_files,
  if(
    final_payload = '' AND m.file_count > 0,
    m.file_count,
    projected_file_count
  ) AS final_file_count
SELECT
  m.event_date, m.tenant_id, m.workspace_id, m.channel_id, m.message_ts_us, m.message_ts,
  m.thread_ts, final_version, m.deleted, m.actor_kind, m.actor_id, m.actor_label, m.subtype,
  final_text, final_body_text, m.blocks, final_payload,
  if(p.message_ts_us > 0 AND p.version > m.version AND p.observed_ts_us > 0, p.observed_ts_us, m.observed_ts_us),
  final_files, final_file_count, m.reply_count, m.edited_ts, m.ingest_source,
  m.ingest_at, generateUUIDv4()
FROM {{database}}.slack_messages AS m FINAL
LEFT JOIN {{database}}.slack_message_payloads AS p FINAL ON
  p.tenant_id = m.tenant_id
  AND p.workspace_id = m.workspace_id
  AND p.channel_id = m.channel_id
  AND p.message_ts_us = m.message_ts_us
WHERE NOT m.deleted
  AND (
    m.version != final_version
    OR m.text != final_text
    OR m.body_text != final_body_text
    OR m.payload != final_payload
    OR m.files != final_files
    OR m.file_count != final_file_count
  )
SETTINGS join_use_nulls = 0, do_not_merge_across_partitions_select_final = 1, join_algorithm = 'full_sorting_merge'
;

INSERT INTO {{database}}.slack_message_payloads (
  event_date, tenant_id, workspace_id, channel_id, message_ts_us, version, payload,
  text, body_text, observed_ts_us, ingest_at, source_write_id
)
WITH
  if(p.payload != '', p.payload, m.payload) AS final_payload,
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
  if(
    existing_body != '',
    existing_body,
    if(
      final_payload != '' AND (JSONLength(final_payload, 'blocks') > 0 OR JSONLength(final_payload, 'attachments') > 0),
      trimBoth(
        arrayStringConcat(
          arrayDistinct(
            arrayFilter(
              x -> x != '' AND (final_text = '' OR position(final_text, x) = 0),
              arrayConcat(
                arrayMap(
                  x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
                  extractAll(
                    ifNull(JSONExtractRaw(final_payload, 'blocks'), ''),
                    '"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status)":"((?:[^"\\\\]|\\\\.)*)"'
                  )
                ),
                arrayMap(
                  x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
                  extractAll(
                    ifNull(JSONExtractRaw(final_payload, 'attachments'), ''),
                    '"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status|value|author_name|footer)":"((?:[^"\\\\]|\\\\.)*)"'
                  )
                )
              )
            )
          ),
          ' '
        )
      ),
      ''
    )
  ) AS final_body_text
SELECT
  p.event_date, p.tenant_id, p.workspace_id, p.channel_id, p.message_ts_us, p.version,
  final_payload, final_text, final_body_text, p.observed_ts_us, p.ingest_at, generateUUIDv4()
FROM {{database}}.slack_messages AS m FINAL
INNER JOIN {{database}}.slack_message_payloads AS p FINAL ON
  p.tenant_id = m.tenant_id
  AND p.workspace_id = m.workspace_id
  AND p.channel_id = m.channel_id
  AND p.message_ts_us = m.message_ts_us
  AND p.version >= m.version
WHERE NOT m.deleted
  AND (
    p.text != final_text
    OR p.body_text != final_body_text
    OR p.payload != final_payload
  )
SETTINGS join_use_nulls = 0, do_not_merge_across_partitions_select_final = 1, join_algorithm = 'full_sorting_merge'
;

ALTER TABLE {{database}}.slack_messages
  ADD INDEX IF NOT EXISTS idx_text_body_lower concat(lowerUTF8(text), lowerUTF8(body_text)) TYPE ngrambf_v1(4, 32768, 3, 0) GRANULARITY 4
;

ALTER TABLE {{database}}.slack_messages
  MATERIALIZE INDEX idx_text_body_lower
;

ALTER TABLE {{database}}.slack_message_search_documents
  ADD INDEX IF NOT EXISTS idx_search_text_lower lowerUTF8(search_text) TYPE ngrambf_v1(4, 32768, 3, 0) GRANULARITY 4
;

ALTER TABLE {{database}}.slack_message_search_documents
  MATERIALIZE INDEX idx_search_text_lower
;
