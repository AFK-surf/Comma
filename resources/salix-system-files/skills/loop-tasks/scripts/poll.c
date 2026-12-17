/* Timed Loop reference: HTTP, Conversation, Feishu or Lark thread and chat, command
 * and report sources. Slack sources use poll_slack.c. */
#define MESSAGE_ID "message_id"
#define PAGE_TOKEN "next_page_token"
#define PAGE_PARAM "page_token"
#include "poll_core.h"

static sf_handle http_version(sf_handle source, sf_handle result) {
  char marker[81];
  if (read_text(source, "version_header", marker, sizeof(marker)) > 0) {
    sf_handle headers = GET(result, "headers");
    sf_handle version = sf_json_get(headers, marker);
    drop(headers);
    return version;
  }

  sf_i64 prefix = read_text(source, "version_prefix", marker, sizeof(marker));
  if (prefix < 0) return SF_INVALID;
  sf_handle body = GET(result, "body_text");
  sf_i64 size = sf_json_read_string(body, buffer, sizeof(buffer));
  drop(body);
  if (size < 0) {
    body = GET(result, "body");
    size = read_json(body);
    drop(body);
  }
  if (size <= prefix || size > sizeof(buffer)) return SF_INVALID;

  for (sf_i64 i = 0; i + prefix < size; ++i) {
    if (memcmp(buffer + i, marker, prefix)) continue;
    sf_i64 start = i + prefix;
    while (start < size && (unsigned char)buffer[start] <= 32) ++start;
    sf_i64 end = start;
    while (end < size && (unsigned char)buffer[end] > 32 && buffer[end] != '<' &&
           buffer[end] != '"') ++end;
    if (end == size && present(result, "truncated")) return SF_INVALID;
    if (end > start && end - start <= 80) return sf_json_string_raw(buffer + start, end - start);
  }
  return SF_INVALID;
}

static sf_i64 observe_http(sf_handle source, sf_handle args, sf_handle next, sf_handle evidence) {
  if (!present(args, "max_response_bytes")) put_number(args, "max_response_bytes", 4096);
  sf_handle result = tool("web.http_request", args, HTTP);
  if (result < 0) return tool_failure(result);
  sf_handle version = present(result, "ok") ? http_version(source, result) : SF_INVALID;
  drop(result);
  sf_i64 state = UNVERIFIED;
  sf_i64 size = length(version);
  if (kind(version) == SF_STRING && size > 0 && size <= 80) {
    sf_handle cursor = GET(next, "cursor");
    state = kind(cursor) <= SF_NULL || equal(cursor, version) ? VERIFIED : CHANGED;
    drop(cursor);
    SET(next, "cursor", version);
    if (state == CHANGED) SET(evidence, "version", version);
  }
  drop(version);
  return state;
}

static sf_i64 observe_conversation(sf_handle args, sf_handle next, sf_handle evidence) {
  if (!present(args, "query")) put_text(args, "query", "poll changes");
  if (!present(args, "connect_id")) put_text(args, "connect_id", "internal");
  set_flag(args, "compact");
  sf_i64 after = number(next, "cursor", number(args, "after_seq", -1));
  sf_i64 previous = after;
  if (after < 0) put_number(args, "tail", 1);

  sf_i64 first_visible = 0;
  sf_i64 more = 0;
  for (sf_i64 page = 0; page < CONVERSATION_PAGES; ++page) {
    if (after >= 0) put_number(args, "after_seq", after);
    sf_handle response = tool("im_api.internal.read_conversation", args, CONVERSATION);
    if (response < 0) return tool_failure(response);

    sf_handle error = GET(response, "error");
    sf_i64 gap = IS(error, "code", "range_gap") == 1;
    sf_i64 failed = kind(error) > SF_NULL;
    if (after < 0 || failed) {
      sf_handle bounds = GET(gap ? error : response, "bounds");
      sf_i64 tail = number(bounds, "tail_seq", kind(bounds) == SF_NULL ? 0 : -1);
      drop(bounds);
      drop(error);
      drop(response);
      if (tail < 0 || (failed && !gap)) return UNVERIFIED;
      put_number(next, "cursor", tail);
      if (!gap) return VERIFIED;
      set_flag(evidence, "gap");
      put_number(evidence, "previous_seq", previous);
      put_number(evidence, "last_seq", tail);
      return CHANGED;
    }
    drop(error);
    sf_handle rows = GET(response, "messages");
    sf_handle covered = GET(response, "covered");
    sf_handle bounds = GET(response, "bounds");
    sf_i64 first = number(covered, "first_seq", 0);
    sf_i64 last = number(covered, "last_seq", 0);
    sf_i64 lower = after == 0 ? number(bounds, "head_seq", 0) : (sf_i64)((sf_u64)after + 1);
    sf_i64 count = length(rows);
    sf_handle detail = sf_json_at(rows, count > 0 ? count - 1 : 0);
    sf_i64 detail_seq = present(detail, "detail_required") ? number(detail, "seq", -1) : 0;
    more = present(response, "has_newer");

    sf_i64 valid = kind(rows) == SF_ARRAY &&
      (last == 0 || (first == lower && last >= first && last > after)) &&
      (detail_seq == 0 || (detail_seq > 0 && detail_seq - 1 == (last > 0 ? last : lower - 1)));
    if (valid && count > (detail_seq > 0)) {
      if (!first_visible) first_visible = first;
      valid = first > 0;
    }
    if (valid && detail_seq > 0) {
      sf_handle exact = sf_json_object();
      sf_handle details = sf_json_array();
      valid = copy(exact, detail, "message_id") >= 0 && put_number(exact, "seq", detail_seq) >= 0 &&
        sf_json_push(details, exact) >= 0 && SET(evidence, "details", details) >= 0;
      drop(exact);
      drop(details);
      if (!first_visible) first_visible = detail_seq;
      last = detail_seq;
    }
    drop(detail);
    drop(bounds);
    drop(covered);
    drop(rows);
    drop(response);
    if (!valid || (more && last == 0)) return UNVERIFIED;
    if (last > 0) after = last;
    if (!more || detail_seq > 0) break;
  }
  put_number(next, "cursor", after);
  if (more) set_flag(evidence, "has_newer");
  if (!first_visible) return VERIFIED;
  put_number(evidence, "first_seq", first_visible);
  put_number(evidence, "last_seq", after);
  return CHANGED;
}

static sf_i64 normalized_len(char *text, sf_i64 n) {
  if (n > 0 && text[n - 1] == '\n') {
    --n;
    if (n > 0 && text[n - 1] == '\r') --n;
  }
  return n;
}

static sf_i64 observe_command(sf_handle source, sf_handle args, sf_handle evidence) {
  sf_handle result = tool("env.exec", args, COMMAND);
  if (result < 0) return tool_failure(result);
  sf_i64 code = number(result, "exit_code", -1);
  sf_handle expected = GET(source, "expected_stdout");
  sf_handle output = GET(result, "stdout");
  char wanted[256];
  sf_i64 actual_n = sf_json_read_string(output, buffer, sizeof(buffer));
  sf_i64 expected_n = sf_json_read_string(expected, wanted, sizeof(wanted));
  sf_i64 matches = kind(expected) <= SF_NULL;
  if (actual_n >= 0 && actual_n <= sizeof(buffer) && expected_n >= 0) {
    actual_n = normalized_len(buffer, actual_n);
    expected_n = normalized_len(wanted, expected_n);
    matches = actual_n == expected_n && !memcmp(buffer, wanted, actual_n);
  }
  sf_i64 status = UNVERIFIED;
  if (code == 0 && matches) status = VERIFIED;
  else if (code >= 0) {
    put_number(evidence, "exit_code", code);
    if (actual_n >= 0 && actual_n <= 128) SET(evidence, "stdout", output);
    status = CHANGED;
  }
  drop(expected);
  drop(output);
  drop(result);
  return status;
}

static const char *message_tool(sf_handle source, sf_i64 mode) {
  sf_i64 feishu = IS(source, "provider", "feishu") == 1;
  if (mode == THREAD)
    return feishu ? "im_api.feishu.get_thread_replies" : "im_api.lark.get_thread_replies";
  return feishu ? "im_api.feishu.get_chat_history" : "im_api.lark.get_chat_history";
}

static sf_handle message_facts(sf_handle row) {
  sf_handle id = GET(row, "message_id");
  sf_handle fields = SF_INVALID;
  sf_i64 size = length(id);
  if (kind(id) == SF_STRING && size > 0 && size <= 64) {
    fields = sf_json_object();
    SET(fields, "message_id", id);
    copy(fields, row, "update_time");
    copy(fields, row, "deleted");
  }
  drop(id);
  return fields;
}

#include "poll_main.h"
