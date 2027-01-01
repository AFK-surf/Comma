-- Background-only source projection. Query-time ranking and validation never
-- execute this JSON/text projection. Source IDs are read with the same rows.
WITH
  (p.message_ts_us > 0 AND p.version >= m.version) AS has_p,
  (p.message_ts_us > 0 AND (p.version >= m.version OR (m.payload = '' AND NOT m.deleted))) AS use_p_payload,
  if(use_p_payload AND p.payload != '', p.payload, m.payload) AS source_payload,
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
  ifNull(JSONExtractRaw(source_payload, 'blocks'), '') AS blocks_raw,
  ifNull(JSONExtractRaw(source_payload, 'attachments'), '') AS att_raw,
  JSONExtractArrayRaw(source_payload, 'attachments') AS att_arr,
  arrayFlatten(arrayMap(att -> JSONExtractArrayRaw(att, 'fields'), att_arr)) AS att_fields,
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
              JSONType(obj, 'type') = 'String' AND JSONExtractString(obj, 'type') = 'user' AND JSONType(obj, 'user_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'user_id'), ws_re, '') != '',
                concat('<@', replaceRegexpAll(JSONExtractString(obj, 'user_id'), ws_re, ''), '>'),
              JSONType(obj, 'type') = 'String' AND JSONExtractString(obj, 'type') = 'channel' AND JSONType(obj, 'channel_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'channel_id'), ws_re, '') != '',
                concat('<#', replaceRegexpAll(JSONExtractString(obj, 'channel_id'), ws_re, ''), '>'),
              JSONType(obj, 'type') = 'String' AND JSONExtractString(obj, 'type') = 'usergroup' AND JSONType(obj, 'usergroup_id') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'usergroup_id'), ws_re, '') != '',
                concat('<!subteam^', replaceRegexpAll(JSONExtractString(obj, 'usergroup_id'), ws_re, ''), '>'),
              JSONType(obj, 'type') = 'String' AND JSONExtractString(obj, 'type') = 'broadcast' AND JSONType(obj, 'range') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'range'), ws_re, '') != '',
                concat('<!', replaceRegexpAll(JSONExtractString(obj, 'range'), ws_re, ''), '>'),
              JSONType(obj, 'type') = 'String' AND JSONExtractString(obj, 'type') = 'emoji' AND JSONType(obj, 'name') = 'String' AND replaceRegexpAll(JSONExtractString(obj, 'name'), ws_re, '') != '',
                concat(':', replaceRegexpAll(JSONExtractString(obj, 'name'), ws_re, ''), ':'),
              JSONType(obj, 'type') = 'String' AND JSONExtractString(obj, 'type') = 'link' AND (JSONType(obj, 'text') != 'String' OR replaceRegexpAll(JSONExtractString(obj, 'text'), ws_re, '') = '') AND JSONType(obj, 'url') = 'String',
                replaceRegexpAll(JSONExtractString(obj, 'url'), ws_re, ''),
              ''
            ),
            extractAll(
              concat(blocks_raw, ' ', att_raw),
              '\\{(?:[^{}"]|"(?:[^"\\\\]|\\\\.)*"|"style"\\s*:\\s*\\{[^{}]*\\})*\\}'
            )
          )
        )
      )
    )
  ) AS projected_fragments,
  if(
    source_payload != '' AND (JSONLength(source_payload, 'blocks') > 0 OR JSONLength(source_payload, 'attachments') > 0),
    substringUTF8(arrayStringConcat(projected_fragments, ' '), 1, 64000),
    ''
  ) AS projected_body_text,
  arrayFilter(l -> l != '', splitByChar('\n', arrayStringConcat(projected_fragments, '\n'))) AS legit_lines,
  splitByChar('\n', existing_body) AS existing_lines,
  if(
    existing_body != '' AND (
      JSONLength(source_payload, 'attachments') = 0
      OR existing_body = projected_body_text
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
    ),
    existing_body,
    projected_body_text
  ) AS final_body_text
SELECT m.tenant_id, m.workspace_id, m.channel_id, m.message_ts_us,
       m.message_ts, m.thread_ts, m.actor_id, m.actor_kind,
       m.version AS source_version,
       if(use_p_payload, p.version, toUInt64(0)) AS payload_version,
       m.deleted,
       toString(m.source_write_id) AS message_identity,
       if(use_p_payload, toString(p.source_write_id), 'absent') AS payload_identity,
       m._part AS message_part, m._part_offset AS message_offset,
       p._part AS payload_part, p._part_offset AS payload_offset,
       concat('[', arrayStringConcat(arrayDistinct(arrayConcat(
         JSONExtractArrayRaw(source_payload, 'files'),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.blocks[*].slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.blocks[*].accessory.slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.blocks[*].elements[*].slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.attachments[*].blocks[*].slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.attachments[*].blocks[*].accessory.slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.attachments[*].blocks[*].elements[*].slack_file'))
       )), ','), ']') AS source_files,
       concat(final_text, '\n', final_body_text) AS source_text
FROM (
  SELECT *, _part, _part_offset FROM {{database}}.slack_messages FINAL
  PREWHERE tenant_id={tenant_id:String} AND workspace_id={workspace_id:String}
    AND channel_id={channel_id:String}
    AND message_ts_us={timestamp:UInt64}
) AS m
LEFT JOIN (
  SELECT message_ts_us, version, text, body_text, payload, source_write_id, _part, _part_offset
  FROM {{database}}.slack_message_payloads FINAL
  PREWHERE tenant_id={tenant_id:String} AND workspace_id={workspace_id:String}
    AND channel_id={channel_id:String}
    AND message_ts_us={timestamp:UInt64}
) AS p USING (message_ts_us)
