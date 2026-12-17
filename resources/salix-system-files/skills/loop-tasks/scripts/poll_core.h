/* Shared helpers of the timed Loop references. An entry includes this file,
 * defines its source readers, then includes poll_main.h: poll.c (HTTP,
 * Conversation, Feishu/Lark, command, report) or poll_slack.c (Slack, with
 * POLL_SLACK). Each entry builds as its own ELF. */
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
#ifdef POLL_SLACK
  /* Slack marks an unindexed mirror range incomplete: {reason: "not_synced", older_than?}. */
  sf_handle range = GET(result, "incomplete");
  sf_handle older = GET(range, "older_than");
  sf_i64 open = present(result, "incomplete") &&
    (kind(range) != SF_OBJECT || IS(range, "reason", "not_synced") != 1 ||
     (kind(older) > SF_NULL && (kind(older) != SF_STRING || length(older) < 1 || length(older) > 64)));
  drop(older);
  drop(range);
  if (kind(result) == SF_OBJECT && !present(result, "error") && !open &&
      !present(result, "truncated")) return result;
#else
  if (kind(result) == SF_OBJECT && (mode == CONVERSATION || !present(result, "error")) &&
      (!present(result, "incomplete") || IS(result, "source", "local_index") == 1) &&
      (mode == HTTP || !present(result, "truncated"))) return result;
#endif
  drop(result);
  return SF_HOST_ERROR;
}

static sf_i64 tool_failure(sf_handle result) {
  return result == SF_CLOSED ? SF_CLOSED : UNVERIFIED;
}

#ifdef POLL_SLACK
static sf_i64 digits(const char *s) {
  sf_i64 i = 0;
  while (s[i] >= '0' && s[i] <= '9') ++i;
  return i;
}

/* A saved Slack cursor holds "" or a Slack ts ("1700000000.000001") and a decimal
 * hash, which only an empty anchor may omit when empty is set. The sizes are the
 * read_text results, so a cut or NUL-bearing value never passes. */
static sf_i64 saved_cursor(sf_handle previous, const char *anchor, sf_i64 anchor_size,
                           const char *hash, sf_i64 hash_size, sf_i64 empty) {
  sf_handle a = GET(previous, "anchor");
  sf_handle h = GET(previous, "hash");
  sf_i64 ak = kind(a), al = length(a), hk = kind(h), hl = length(h);
  drop(a);
  drop(h);
  if (ak != SF_STRING || (al > 0 && anchor_size != al)) return 0;
  if (hk == SF_STRING && hl > 0) {
    if (hash_size != hl || digits(hash) != hl) return 0;
  } else if (!(empty && al == 0 && (hk <= SF_NULL || (hk == SF_STRING && hl == 0)))) {
    return 0;
  }
  if (al == 0) return 1;
  sf_i64 i = digits(anchor);
  if (i < 1 || i > 15 || anchor[i] != '.') return 0;
  sf_i64 j = digits(anchor + i + 1);
  return j >= 1 && j <= 6 && i + 1 + j == al;
}

/* Tracks the read's Slack incomplete range ("not_synced[:older_than]"): a page with
 * one replaces it, a last page without one clears it. Returns 1 for a range the
 * cursor did not already hold. */
static sf_i64 unsynced(sf_handle response, sf_handle previous, char *range, sf_i64 *size,
                       sf_i64 last) {
  sf_handle gap = GET(response, "incomplete");
  sf_i64 fresh = 0;
  if (kind(gap) == SF_OBJECT) {
    memcpy(range, "not_synced:", 12);
    sf_i64 n = read_text(gap, "older_than", range + 11, 65);
    *size = n > 0 ? 11 + n : 10;
    range[*size] = 0;
    fresh = sf_json_string_equals_raw(previous, "incomplete", 10, range, *size) != 1;
  } else if (last) *size = 0;
  drop(gap);
  return fresh;
}
#endif
