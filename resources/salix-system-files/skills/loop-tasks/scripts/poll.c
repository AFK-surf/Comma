#include "spinfoam.h"

#define MAX_SOURCES 16
#define MESSAGE_PAGES 3
#define CONVERSATION_PAGES 4
#define PAGE_SIZE 30
#define MAX_CHANGES 40
#define CALL_MS 60000
#define NOTIFY_BYTES 5000

static void drop(sf_handle h) { sf_drop(h); }
static sf_i64 kind(sf_handle h) { return sf_json_kind(h); }
static sf_i64 length(sf_handle h) { return sf_bytes_len(h); }
static sf_handle get_field(sf_handle h, const char *k, sf_u64 n) { return sf_json_get_raw(h, k, n); }
static sf_i64 set_field(sf_handle h, const char *k, sf_u64 n, sf_handle v) { return sf_json_set_raw(h, k, n, v); }

/* Use compile-time lengths for literals on the embedded compiler. */
#define LOG(message) sf_log_raw(message, sizeof(message) - 1)
#define GET(object, key) get_field(object, key, sizeof(key) - 1)
#define SET(object, key, value) set_field(object, key, sizeof(key) - 1, value)
#define IS(object, key, value) sf_json_string_equals_raw(object, key, sizeof(key) - 1, value, sizeof(value) - 1)

enum outcome { UNVERIFIED, VERIFIED, CHANGED, SUMMARY };
enum mode { HTTP, CONVERSATION, THREAD, CHAT, COMMAND, REPORT };

static char buffer[16128];

static unsigned char modes[MAX_SOURCES];
static unsigned char thresholds[MAX_SOURCES];
static unsigned char instruction_for[MAX_SOURCES];
static sf_handle instructions;
static sf_i64 config_bytes;

/* A single durable transaction owns all proposals and the wake for this window. */
static sf_handle watermarks;
static sf_handle pending;

static sf_i64 number(sf_handle object, const char *key, sf_i64 fallback) {
  sf_handle value = sf_json_get(object, key);
  sf_json_i64(value, &fallback);
  drop(value);
  return fallback;
}

static sf_i64 put_number(sf_handle object, const char *key, sf_i64 n) {
  sf_handle value = sf_json_number(n);
  sf_i64 result = sf_json_set(object, key, value);
  drop(value);
  return result;
}

static sf_i64 put_text(sf_handle object, const char *key, const char *text) {
  sf_handle value = sf_json_string(text);
  sf_i64 result = sf_json_set(object, key, value);
  drop(value);
  return result;
}

static sf_i64 copy(sf_handle to, sf_handle from, const char *key) {
  sf_handle value = sf_json_get(from, key);
  sf_i64 result = sf_json_set(to, key, value);
  drop(value);
  return result;
}

static sf_i64 set_flag(sf_handle object, const char *key) {
  sf_handle value = sf_json_boolean(1);
  sf_i64 result = sf_json_set(object, key, value);
  drop(value);
  return result;
}

static sf_i64 present(sf_handle object, const char *key) {
  sf_handle value = sf_json_get(object, key);
  sf_i64 type = kind(value);
  sf_i64 result = type > SF_NULL && (type != SF_BOOL || sf_json_bool(value) == 1);
  drop(value);
  return result;
}

static sf_i64 read_text(sf_handle object, const char *key, char *out, sf_u64 cap) {
  sf_handle value = sf_json_get(object, key);
  sf_i64 n = sf_json_read_string(value, out, cap);
  drop(value);
  if (n < 1 || n >= cap) return SF_INVALID;
  out[n] = 0;
  return sf_strlen(out) == n ? n : SF_INVALID;
}

#define size_of(object) json_bytes(object, 0)
#define read_json(object) json_bytes(object, 1)
static sf_i64 json_bytes(sf_handle object, sf_i64 read) {
  sf_handle bytes = sf_json_dump(object);
  sf_i64 n = length(bytes);
  if (read && n > 0 && n <= sizeof(buffer)) n = sf_bytes_read(bytes, 0, buffer, n);
  drop(bytes);
  return n;
}

static sf_u64 digest(sf_handle object) {
  sf_i64 n = read_json(object);
  sf_u64 hash = 14695981039346656037ULL;
  if (n > 0 && n <= sizeof(buffer)) {
    for (sf_i64 i = 0; i < n; ++i)
      hash = (hash ^ (unsigned char)buffer[i]) * 1099511628211ULL;
  }
  return hash;
}

static sf_i64 equal(sf_handle a, sf_handle b) {
  return digest(a) == digest(b);
}

static sf_i64 decimal(char *out, sf_u64 n) {
  char digits[21];
  sf_i64 i = sizeof(digits);
  do {
    digits[--i] = '0' + n % 10;
    n /= 10;
  } while (n);
  sf_i64 len = sizeof(digits) - i;
  memcpy(out, digits + i, len);
  out[len] = 0;
  return len;
}

static sf_handle tool(const char *name, sf_handle args, sf_i64 mode) {
  sf_handle reply = sf_host_call(name, args, CALL_MS);
  if (reply < 0) return reply;

  sf_i64 invalid = present(reply, "error") || present(reply, "truncated");
  sf_handle content = GET(reply, "content");
  sf_i64 n = sf_json_read_string(content, buffer, sizeof(buffer));
  drop(content);
  drop(reply);
  if (invalid || n < 2 || n > sizeof(buffer)) return SF_HOST_ERROR;

  sf_handle result = sf_json_parse(buffer, n);
  if (kind(result) == SF_OBJECT && (mode == CONVERSATION || !present(result, "error")) &&
      (!present(result, "incomplete") || IS(result, "source", "local_index") == 1) &&
      (mode == HTTP || !present(result, "truncated"))) return result;
  drop(result);
  return SF_HOST_ERROR;
}

static sf_i64 tool_failure(sf_handle result) {
  return result == SF_CLOSED ? SF_CLOSED : UNVERIFIED;
}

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

/* A changed hash locates possible edits within the newest page, not exact edits
 * within that page. Older pages contribute only new IDs before the old anchor. */
static sf_i64 observe_messages(sf_handle source, sf_handle args, sf_handle next, sf_handle evidence,
                               sf_i64 mode) {
  const char *name = message_tool(source, mode);
  put_text(args, "sort_type", "ByCreateTimeDesc");
  put_number(args, "page_size", PAGE_SIZE);
  set_flag(args, "compact");

  sf_handle previous = GET(next, "cursor");
  char anchor[65] = "";
  sf_i64 anchor_size = read_text(previous, "anchor", anchor, sizeof(anchor));
  sf_i64 first_poll = kind(previous) != SF_OBJECT;
  sf_i64 anchored = 0;
  sf_i64 gap = 0;
  sf_i64 status = UNVERIFIED;
  sf_handle changes = sf_json_array();

  for (sf_i64 page = 0; page < MESSAGE_PAGES; ++page) {
    sf_handle response = tool(name, args, mode);
    if (response < 0) {
      status = tool_failure(response);
      break;
    }
    sf_handle rows = GET(response, "messages");
    sf_i64 count = length(rows);
    sf_i64 valid = kind(rows) == SF_ARRAY && count <= PAGE_SIZE;
    sf_i64 indexed = IS(response, "source", "local_index") == 1;

    for (sf_i64 i = 0; valid && i < count; ++i) {
      sf_handle row = sf_json_at(rows, i);
      if (anchor_size > 0 && sf_json_string_equals_raw(row, "message_id", sizeof("message_id") - 1, anchor, anchor_size) == 1)
        anchored = 1;
      if (page > 0 && anchored) {
        drop(row);
        break;
      }
      sf_handle item = message_facts(row);
      drop(row);
      valid = item >= 0;
      if (valid && (length(changes) == MAX_CHANGES || sf_json_push(changes, item) < 0)) gap = 1;
      drop(item);
    }

    sf_i64 same_page = 0;
    if (valid && page == 0) {
      sf_handle top = sf_json_at(changes, 0);
      char newest[65] = "";
      sf_i64 newest_size = read_text(top, "message_id", newest, sizeof(newest));
      drop(top);
      char hash[21];
      sf_i64 hash_size = decimal(hash, digest(changes) ^ indexed);
      same_page = anchor_size == newest_size &&
        !memcmp(anchor, newest, newest_size > 0 ? newest_size : 0) &&
        sf_json_string_equals_raw(previous, "hash", sizeof("hash") - 1, hash, hash_size) == 1;

      sf_handle cursor = sf_json_object();
      put_text(cursor, "anchor", newest);
      put_text(cursor, "hash", hash);
      SET(next, "cursor", cursor);
      drop(cursor);
      put_text(evidence, "anchor", newest);
    }

    drop(rows);
    sf_i64 more = present(response, "has_more");
    gap = gap || indexed || (!anchored &&
      ((more && page + 1 == MESSAGE_PAGES) || (!more && anchor[0])));
    if (!valid || same_page || (first_poll && !indexed) || gap || anchored || !more) {
      if (valid) status = same_page || (first_poll && !indexed) ? VERIFIED : CHANGED;
      drop(response);
      break;
    }

    sf_handle token = GET(response, "next_page_token");
    valid = kind(token) == SF_STRING && length(token) > 0 && SET(args, "page_token", token) >= 0;
    drop(token);
    drop(response);
    if (!valid) break;
  }

  if (status == CHANGED) {
    if (SET(evidence, "messages", changes) < 0) gap = 1;
    if (gap) {
      set_flag(evidence, "gap");
      put_text(evidence, "previous_anchor", anchor);
    }
  }
  drop(previous);
  drop(changes);
  return status;
}

static sf_i64 source_mode(sf_handle source) {
  static const char *const names[] = {"http", "conversation", "thread", "chat", "command", "report"};
  for (sf_i64 i = 0; i < 6; ++i)
    if (sf_json_string_equals_raw(source, "mode", sizeof("mode") - 1, names[i], sf_strlen(names[i])) == 1) return i;
  return SF_INVALID;
}

static sf_i64 copy_label(sf_handle to, sf_handle source, const char *key) {
  sf_handle label = sf_json_get(source, key);
  sf_i64 size = length(label);
  sf_i64 valid = kind(label) == SF_STRING && size > 0 && size <= 256;
  if (valid && to >= 0) valid = sf_json_set(to, key, label) >= 0;
  drop(label);
  return valid;
}

static sf_i64 add_instruction(sf_handle source) {
  sf_handle task = sf_json_object();
  sf_i64 index = SF_INVALID;
  if (copy_label(task, source, "action") && copy_label(task, source, "target") &&
      copy_label(task, source, "next_action")) {
    index = length(instructions);
    for (sf_i64 i = 0; i < index; ++i) {
      sf_handle prior = sf_json_at(instructions, i);
      sf_i64 match = equal(prior, task);
      drop(prior);
      if (match) {
        index = i;
        goto done;
      }
    }
    if (sf_json_push(instructions, task) < 0) index = SF_LIMIT;
  }
done:
  drop(task);
  return index;
}

static sf_i64 configure(sf_handle sources, sf_i64 count) {
  sf_i64 source_bytes = size_of(sources);
  if (kind(sources) != SF_ARRAY || count < 1 || count > MAX_SOURCES || source_bytes > 5500)
    return 0;
  instructions = sf_json_array();
  sf_handle seen = sf_json_object();
  for (sf_i64 i = 0; i < count; ++i) {
    sf_handle source = sf_json_at(sources, i);
    char id[25];
    sf_i64 unique = read_text(source, "id", id, sizeof(id)) > 0 &&
      !present(seen, id) && set_flag(seen, id) >= 0;
    sf_i64 mode = source_mode(source);
    sf_handle limit = GET(source, "unverified_threshold");
    sf_i64 threshold = 3;
    if (kind(limit) > SF_NULL && sf_json_i64(limit, &threshold) < 0) threshold = 0;
    drop(limit);
    sf_i64 valid = unique && mode >= 0 && threshold >= 1 && threshold <= 12 &&
      copy_label(SF_INVALID, source, "source_ref");
    if (mode == THREAD || mode == CHAT)
      valid = valid && (IS(source, "provider", "feishu") == 1 || IS(source, "provider", "lark") == 1);
    sf_handle args = GET(source, "arguments");
    valid = valid && (mode == REPORT || kind(args) == SF_OBJECT);
    drop(args);
    sf_handle expected = GET(source, "expected_stdout");
    if (kind(expected) > SF_NULL) valid = valid && kind(expected) == SF_STRING && length(expected) <= 255;
    drop(expected);
    sf_i64 instruction = valid ? add_instruction(source) : SF_INVALID;
    drop(source);
    if (instruction < 0) {
      drop(seen);
      return 0;
    }
    thresholds[i] = threshold;
    modes[i] = mode;
    instruction_for[i] = instruction;
  }
  drop(seen);
  sf_i64 size = size_of(instructions);
  return size <= 2800 && size > 0;
}

static sf_i64 failure(sf_i64 i, sf_handle current, sf_handle next, sf_handle evidence, sf_i64 due) {
  sf_handle prior = GET(current, "failure");
  sf_i64 first = number(prior, "first", due);
  sf_i64 last = number(prior, "last", -1);
  sf_i64 count = number(prior, "count", 0);
  if (last >= due || count >= thresholds[i]) {
    SET(next, "failure", prior);
    drop(prior);
    return VERIFIED;
  }
  drop(prior);

  sf_handle streak = sf_json_object();
  put_number(streak, "first", first);
  put_number(streak, "last", due);
  put_number(streak, "count", count + 1);
  SET(next, "failure", streak);
  drop(streak);
  if (count + 1 < thresholds[i]) return VERIFIED;
  put_text(evidence, "status", "unverified");
  put_number(evidence, "first_failed_window", first);
  return CHANGED;
}

static sf_i64 run_source(sf_handle source, sf_i64 i, sf_i64 due, sf_handle proposals, sf_handle changes) {
  char id[25];
  read_text(source, "id", id, sizeof(id));
  sf_handle current = sf_json_get(watermarks, id);
  sf_handle next = sf_json_object();
  sf_handle evidence = sf_json_object();
  sf_handle args = GET(source, "arguments");
  copy(next, current, "cursor");
  copy(evidence, source, "source_ref");
  copy(evidence, source, "mode");
  put_number(evidence, "instruction", instruction_for[i]);
  sf_i64 mode = modes[i];
  sf_i64 status = VERIFIED;
  if (mode == CONVERSATION) status = observe_conversation(args, next, evidence);
  else if (mode == HTTP) status = observe_http(source, args, next, evidence);
  else if (mode == THREAD || mode == CHAT) {
    copy(evidence, source, "provider");
    status = observe_messages(source, args, next, evidence, mode);
  } else if (number(current, "cursor", -1) != due) {
    status = mode == REPORT ? CHANGED : observe_command(source, args, evidence);
    if (status == CHANGED) put_number(next, "cursor", due);
  }
  drop(args);

  if (status == UNVERIFIED) {
    drop(next);
    next = sf_json_object();
    copy(next, current, "cursor");
    status = failure(i, current, next, evidence, due);
  } else if (present(evidence, "has_newer")) {
    copy(next, current, "failure");
  }
  if (status == CHANGED && sf_json_push(changes, evidence) < 0) status = SUMMARY;
  if (length(next) > 0 && sf_json_set(proposals, id, next) < 0) status = SF_LIMIT;
  drop(evidence);
  drop(next);
  drop(current);
  return status;
}

static sf_i64 pause_for(sf_u64 ms) {
  sf_handle event = sf_event_next(ms);
  drop(event);
  return event == SF_CLOSED ? SF_CLOSED : 0;
}

/* A failed notify keeps the durable batch for the next window. Checkpoint
 * and schedule writes retry until they get a reply or the host closes. */
static sf_handle retry(const char *name, sf_handle args, sf_i64 attempts) {
  sf_u64 delay = 1000;
  for (;;) {
    sf_handle reply = sf_host_call(name, args, 10000);
    if (reply >= 0 || reply == SF_CLOSED || (attempts && --attempts == 0)) return reply;
    if (pause_for(delay) == SF_CLOSED) return SF_CLOSED;
    delay = 60000;
  }
}

static sf_i64 checkpoint(void) {
  sf_handle args = sf_json_object();
  sf_handle state = sf_json_object();
  sf_i64 made = SET(state, "watermarks", watermarks) >= 0 &&
    SET(state, "pending", pending) >= 0 && SET(args, "state", state) >= 0;
  drop(state);
  sf_handle reply = made ? retry("loop.state.put", args, 0) : SF_LIMIT;
  drop(args);
  drop(reply);
  return reply < 0 ? reply : 0;
}

static sf_i64 deliver(void) {
  sf_handle body = GET(pending, "body");
  sf_i64 n = read_json(body);
  drop(body);
  if (n < 1 || n > NOTIFY_BYTES) return SF_INVALID;
  sf_handle content = sf_json_string_raw(buffer, n);
  sf_handle args = sf_json_object();
  SET(args, "content", content);
  copy(args, pending, "dedup_key");
  drop(content);

  sf_handle reply = retry("agent.notify", args, 2);
  drop(args);
  sf_i64 accepted = IS(reply, "status", "queued") == 1 || IS(reply, "status", "duplicate") == 1;
  drop(reply);
  if (!accepted) return reply == SF_CLOSED ? SF_CLOSED : 1;

  drop(watermarks);
  watermarks = GET(pending, "next");
  drop(pending);
  pending = sf_json_null();
  return checkpoint();
}

static sf_i64 save_batch(sf_handle next, sf_handle changes, sf_i64 due, sf_i64 summary) {
  if (!summary && !length(changes)) {
    if (equal(next, watermarks)) return 0;
    drop(watermarks);
    watermarks = next;
    return checkpoint();
  }

  sf_handle body = sf_json_object();
  put_number(body, "window", due);
  SET(body, "instructions", instructions);
  /* Include both watermark sets in the reload budget while the batch is pending. */
  sf_i64 body_bytes = size_of(changes) + size_of(body) + 12;
  sf_i64 reload_bytes = body_bytes + size_of(watermarks) + size_of(next) + config_bytes;
  if (summary || body_bytes > NOTIFY_BYTES || reload_bytes > 16000 ||
      SET(body, "changes", changes) < 0) set_flag(body, "gap");

  char key[48] = "poll:";
  sf_i64 end = 5 + decimal(key + 5, due);
  key[end++] = ':';
  decimal(key + end, digest(body));
  sf_handle batch = sf_json_object();
  sf_i64 status = SF_LIMIT;
  if (put_text(batch, "dedup_key", key) >= 0 &&
      SET(batch, "body", body) >= 0 && SET(batch, "next", next) >= 0) {
    drop(pending);
    pending = batch;
    status = checkpoint();
    if (status == 0) status = deliver();
    else if (status == SF_LIMIT) {
      drop(pending);
      pending = sf_json_null();
    }
  } else drop(batch);
  drop(body);
  return status;
}

static sf_i64 poll_window(sf_handle sources, sf_i64 count, sf_i64 due) {
  sf_handle changes = sf_json_array();
  sf_handle next = sf_json_object();
  sf_i64 status = 0;
  sf_i64 summary = 0;
  for (sf_i64 i = 0; i < count && status >= 0; ++i) {
    sf_handle source = sf_json_at(sources, i);
    status = run_source(source, i, due, next, changes);
    summary = summary || status == SUMMARY;
    drop(source);
  }
  if (status >= 0) status = save_batch(next, changes, due, summary);
  if (watermarks != next) drop(next);
  drop(changes);
  return status;
}

static sf_i64 next_run(sf_i64 after) {
  sf_handle args = sf_json_object();
  if (after >= 0) put_number(args, "after_ms", after);
  sf_handle reply = retry("loop.next_run", args, after < 0 ? 2 : 0);
  drop(args);
  if (reply < 0) return reply;
  sf_i64 due = present(reply, "ended") ? SF_CLOSED : number(reply, "next_run_at", -1);
  drop(reply);
  return due;
}

SF_MAIN sf_i64 main(void) {
  sf_handle config = sf_config();
  sf_handle sources = GET(config, "sources");
  sf_i64 count = length(sources);
  if (!configure(sources, count)) {
    LOG("Invalid timed Loop config.");
    return 1;
  }
  sf_handle state = GET(config, "state");
  config_bytes = size_of(config) - size_of(state);
  watermarks = GET(state, "watermarks");
  if (kind(watermarks) != SF_OBJECT) {
    drop(watermarks);
    watermarks = sf_json_object();
  }
  pending = GET(state, "pending");
  if (kind(pending) != SF_OBJECT) {
    drop(pending);
    pending = sf_json_null();
  }
  drop(state);
  drop(config);

  sf_i64 due = next_run(-1);
  if (due < 0 && due != SF_CLOSED) {
    LOG("Timed Loop requires a schedule.");
    return due;
  }
  if (due >= 0 && kind(pending) == SF_OBJECT && deliver() == SF_CLOSED) return 0;
  while (due >= 0) {
    sf_i64 now = sf_now_unix_ms();
    if (now < due) {
      if (pause_for(due - now) == SF_CLOSED) return 0;
      continue;
    }

    sf_i64 status = kind(pending) == SF_OBJECT ? deliver() : 0;
    if (status == 0) status = poll_window(sources, count, due);
    if (status == SF_CLOSED) return 0;
    if (status < 0) LOG("Loop checkpoint over budget.");
    due = next_run(due);
  }
  return due == SF_CLOSED ? 0 : due;
}
