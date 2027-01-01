ALTER TABLE {{database}}.slack_message_search_components
  ADD INDEX IF NOT EXISTS idx_chunks_lower lowerUTF8(arrayStringConcat(chunks, ' '))
  TYPE ngrambf_v1(2, 65536, 3, 0) GRANULARITY 1;

ALTER TABLE {{database}}.slack_message_search_components
  MATERIALIZE INDEX idx_chunks_lower;
