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
  if(
    existing_body != '',
    existing_body,
    if(
      source_payload != '' AND (JSONLength(source_payload, 'blocks') > 0 OR JSONLength(source_payload, 'attachments') > 0),
      trimBoth(
        arrayStringConcat(
          arrayDistinct(
            arrayFilter(
              x -> x != '' AND (final_text = '' OR position(final_text, x) = 0),
              arrayConcat(
                arrayMap(
                  x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
                  extractAll(
                    ifNull(JSONExtractRaw(source_payload, 'blocks'), ''),
                    '"(?:text|alt_text|title|subtitle|body|subtext|description|label|hint|placeholder|fallback|pretext|status)":"((?:[^"\\\\]|\\\\.)*)"'
                  )
                ),
                arrayMap(
                  x -> JSONExtractString(concat('{"v":"', x, '"}'), 'v'),
                  extractAll(
                    ifNull(JSONExtractRaw(source_payload, 'attachments'), ''),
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
SELECT m.tenant_id, m.workspace_id, m.channel_id, m.message_ts_us,
       m.message_ts, m.thread_ts, m.version AS source_version,
       if(use_p_payload, p.version, toUInt64(0)) AS payload_version, m.deleted,
       concat('[', arrayStringConcat(arrayDistinct(arrayConcat(
         JSONExtractArrayRaw(source_payload, 'files'),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.blocks[*].slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.blocks[*].accessory.slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.blocks[*].elements[*].slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.attachments[*].blocks[*].slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.attachments[*].blocks[*].accessory.slack_file')),
         JSONExtractArrayRaw(JSON_QUERY(source_payload, '$.attachments[*].blocks[*].elements[*].slack_file'))
       )), ','), ']') AS source_files,
       substringUTF8(concat(final_text, '\n', final_body_text), 1, 8000) AS source_text
FROM (
  SELECT * FROM {{database}}.slack_messages FINAL
  -- Immutable sorting-key predicates may run before FINAL. Read them before
  -- wide payload columns so neighboring channels do not spend this scope's budget.
  PREWHERE tenant_id = {tenant_id:String} AND workspace_id = {workspace_id:String}
    AND channel_id = {channel_id:String}
    AND event_date >= toDate(fromUnixTimestamp64Micro(toInt64({oldest:UInt64}), 'UTC'))
    AND event_date <= toDate(fromUnixTimestamp64Micro(toInt64({latest:UInt64}) - 1, 'UTC'))
    AND message_ts_us >= {oldest:UInt64} AND message_ts_us < {latest:UInt64}
) AS m
LEFT JOIN (
  SELECT message_ts_us, version, text, body_text, payload
  FROM {{database}}.slack_message_payloads FINAL
  PREWHERE tenant_id = {tenant_id:String} AND workspace_id = {workspace_id:String}
    AND channel_id = {channel_id:String}
    AND event_date >= toDate(fromUnixTimestamp64Micro(toInt64({oldest:UInt64}), 'UTC'))
    AND event_date <= toDate(fromUnixTimestamp64Micro(toInt64({latest:UInt64}) - 1, 'UTC'))
    AND message_ts_us >= {oldest:UInt64} AND message_ts_us < {latest:UInt64}
) AS p USING (message_ts_us)
