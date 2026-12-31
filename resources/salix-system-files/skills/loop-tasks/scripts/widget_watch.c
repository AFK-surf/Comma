/* Generic stateful snapshot-diff monitor for Home Widgets (PR 25 R3).
 *
 * Implements the two-layer monitoring & 3-level notification contract with
 * durable pending-transaction commit ordering (matching poll_core.h):
 *   1. Reads user-saved card settings via `home.widget.read_state`
 *      (`state_json` & `records`: watch_keys, _notify_mode).
 *   2. Polls the configured read tool (`config.fetch_tool`, `config.fetch_args`)
 *      and validates tool replies (supports both direct JSON payloads and
 *      `web.http_request` `{status, ok, headers, body}` envelopes; rejects
 *      error/truncated/non-ok HTTP responses so 5xx never wipes the card).
 *   3. Diffs `{key -> {hash, summary}}` against durable `loop.state.baseline`:
 *      - Unchanged: zero writes (no refresh, no checkpoint, no notify).
 *      - Changed: calls `home.widget.refresh` (Level 0, 0-token in-place update).
 *        ONLY advances `baseline` when `home.widget.refresh` returns
 *        `status == "refreshed"` AND `loop.state.put` succeeds.
 *      - First poll (`initialized == 0`) builds baseline only and NEVER fires
 *        Level 1 watch-list alerts.
 *      - Level 1 alert (watch_keys hit after initialization, not quiet):
 *        allocates monotonic `seq = g_notify_seq + 1`, writes `pending_notify`
 *        (`dedup_key = wmon:<widget_id>:<seq>:<diff_fp>`) into `loop.state.put`
 *        FIRST, then delivers `agent.notify`. Only advances `seq` and clears
 *        `pending_notify` on `status == "queued"` or `status == "duplicate"`.
 *        Retries reuse the exact same `dedup_key`, while repeated transitions
 *        (e.g. OK -> Down -> OK -> Down) get a fresh `seq` and always alert.
 *      - Rate-limited `agent.notify` retries never freeze regular card polling
 *        or in-place `home.widget.refresh`.
 *
 * Config JSON:
 *   {
 *     "fetch_tool": "web.http_request",
 *     "fetch_args": { "method": "GET", "url": "https://..." },
 *     "items_field": "items",
 *     "key_field": "id",
 *     "summary_field": "title",
 *     "title": "Monitor",
 *     "icon": "activity",
 *     "watch_keys": ["critical-id"]
 *   }
 */
#include "spinfoam.h"

#define CALL_MS 30000
#define MAX_ITEMS 24
#define MAX_KEY_LEN 64
#define MAX_SUMMARY_LEN 120
#define MAX_WATCH_KEYS 16

static void drop(sf_handle h) { sf_drop(h); }
static sf_i64 kind(sf_handle h) { return sf_json_kind(h); }
static sf_i64 length(sf_handle h) { return sf_bytes_len(h); }
static sf_handle get_field(sf_handle h, const char *k, sf_u64 n) {
  return sf_json_get_raw(h, k, n);
}
static sf_i64 set_field(sf_handle h, const char *k, sf_u64 n, sf_handle v) {
  return sf_json_set_raw(h, k, n, v);
}

#define LOG(msg) sf_log_raw(msg, sizeof(msg) - 1)
#define GET(obj, key) get_field(obj, key, sizeof(key) - 1)
#define SET(obj, key, val) set_field(obj, key, sizeof(key) - 1, val)
#define IS(obj, key, val) \
  sf_json_string_equals_raw(obj, key, sizeof(key) - 1, val, sizeof(val) - 1)

static char g_buf[16128];
static char g_key[MAX_KEY_LEN + 1];
static char g_summary[MAX_SUMMARY_LEN + 1];
static char g_hash_str[24];
static char g_seq_str[24];
static char g_dedup_key[128];
static char g_notify_msg[512];
static char g_widget_id[64];
static char g_event_id[136];
static sf_i64 g_event_ephemeral;

static char g_fetch_tool[96];
static char g_items_field[48];
static char g_key_field[48];
static char g_summary_field[48];
static char g_title[80];
static char g_icon[40];

/* Durable in-memory state mirroring loop.state */
static sf_handle g_baseline;
static sf_handle g_pending_notify;
static sf_i64 g_initialized;
static sf_i64 g_notify_seq;

static sf_i64 present(sf_handle obj, const char *key) {
  sf_handle v = sf_json_get(obj, key);
  sf_i64 t = kind(v);
  sf_i64 res = t > SF_NULL && (t != SF_BOOL || sf_json_bool(v) == 1);
  drop(v);
  return res;
}

static sf_i64 number(sf_handle obj, const char *key, sf_i64 fallback) {
  sf_handle v = sf_json_get(obj, key);
  sf_json_i64(v, &fallback);
  drop(v);
  return fallback;
}

static sf_i64 put_number(sf_handle obj, const char *key, sf_i64 n) {
  sf_handle v = sf_json_number(n);
  sf_i64 r = sf_json_set(obj, key, v);
  drop(v);
  return r;
}

static sf_i64 put_text(sf_handle obj, const char *key, const char *text) {
  sf_handle v = sf_json_string(text);
  sf_i64 r = sf_json_set(obj, key, v);
  drop(v);
  return r;
}

static sf_i64 u64_to_dec(char *out, sf_u64 n) {
  char digits[24];
  sf_i64 i = 24;
  do {
    digits[--i] = (char)('0' + (n % 10));
    n /= 10;
  } while (n);
  sf_i64 len = 24 - i;
  memcpy(out, digits + i, len);
  out[len] = 0;
  return len;
}

static sf_i64 i64_to_dec(char *out, sf_i64 n) {
  if (n < 0) {
    out[0] = '-';
    sf_u64 mag = (sf_u64)(-(n + 1)) + 1ULL;
    return 1 + u64_to_dec(out + 1, mag);
  }
  return u64_to_dec(out, (sf_u64)n);
}

/* UTF-8 safe bounded string read: only trims to a valid UTF-8 codepoint
 * boundary when the source string actually exceeded `cap`. */
static sf_i64 read_text_bounded(sf_handle obj, const char *key, char *out, sf_u64 cap) {
  sf_handle v = sf_json_get(obj, key);
  if (kind(v) != SF_STRING) {
    drop(v);
    out[0] = 0;
    return -1;
  }
  sf_i64 n = sf_json_read_string(v, out, cap);
  drop(v);
  if (n < 0) {
    out[0] = 0;
    return -1;
  }
  if ((sf_u64)n >= cap) {
    n = (sf_i64)(cap - 1);
    while (n > 0 && ((unsigned char)out[n] & 0xC0) == 0x80) --n;
  }
  out[n] = 0;
  return n;
}

/* Reads an item key that may be a string or an integer (e.g. {"id": 42}). */
static sf_i64 read_key_bounded(sf_handle obj, const char *key, char *out, sf_u64 cap) {
  sf_i64 n = read_text_bounded(obj, key, out, cap);
  if (n > 0) return n;
  sf_handle v = sf_json_get(obj, key);
  sf_i64 num = 0;
  if (kind(v) == SF_NUMBER && sf_json_i64(v, &num) >= 0 && cap >= 24) {
    drop(v);
    return i64_to_dec(out, num);
  }
  drop(v);
  out[0] = 0;
  return -1;
}

/* Sanitize '{' and '}' so upstream text is never parsed as declarative UI interpolation. */
static void sanitize_display_text(char *s, sf_i64 len) {
  for (sf_i64 i = 0; i < len && s[i]; ++i) {
    if (s[i] == '{') s[i] = '[';
    else if (s[i] == '}') s[i] = ']';
  }
}

static sf_i64 read_json_buf(sf_handle obj) {
  sf_handle bytes = sf_json_dump(obj);
  sf_i64 n = length(bytes);
  if (n > 0 && n <= (sf_i64)sizeof(g_buf)) {
    n = sf_bytes_read(bytes, 0, g_buf, n);
  }
  drop(bytes);
  return n;
}

static sf_u64 fnv1a_json(sf_handle obj) {
  sf_i64 n = read_json_buf(obj);
  sf_u64 h = 14695981039346656037ULL;
  if (n > 0 && n <= (sf_i64)sizeof(g_buf)) {
    for (sf_i64 i = 0; i < n; ++i) {
      h = (h ^ (unsigned char)g_buf[i]) * 1099511628211ULL;
    }
  }
  return h;
}

static sf_i64 append_str(char *dst, sf_i64 pos, sf_i64 cap, const char *src) {
  sf_i64 i = 0;
  while (src[i] && pos + 1 < cap) {
    dst[pos++] = src[i++];
  }
  if (pos > 0 && pos + 1 >= cap && src[i]) {
    while (pos > 0 && ((unsigned char)dst[pos - 1] & 0xC0) == 0x80) --pos;
    if (pos > 0 && ((unsigned char)dst[pos - 1] & 0x80) != 0) --pos;
  }
  dst[pos] = 0;
  return pos;
}

/* Safe wait: returns 0 on timeout/other event, 1 when a home_widget.refresh
 * event arrived (event_id stored in g_event_id; g_event_ephemeral=1 skips
 * redundant loop.ack for ephemeral pokes), SF_CLOSED on shutdown, or negative
 * error. */
static sf_i64 pause_for(sf_u64 ms) {
  sf_handle ev = sf_event_next(ms);
  if (ev >= 0) {
    sf_i64 is_refresh = IS(ev, "topic", "home_widget.refresh") == 1;
    if (is_refresh) {
      if (read_text_bounded(ev, "event_id", g_event_id, sizeof(g_event_id)) <= 0) {
        g_event_id[0] = 0;
      }
      sf_handle payload = GET(ev, "payload");
      g_event_ephemeral = kind(payload) == SF_OBJECT && present(payload, "ephemeral");
      drop(payload);
    }
    drop(ev);
    return is_refresh ? 1 : 0;
  }
  if (ev == SF_TIMEOUT) return 0;
  if (ev == SF_CLOSED) return SF_CLOSED;
  return ev;
}

static sf_i64 ack_event(const char *event_id) {
  if (!event_id || !event_id[0]) return 0;
  sf_handle args = sf_json_object();
  put_text(args, "event_id", event_id);
  sf_handle reply = sf_host_call("loop.ack", args, 10000);
  drop(args);
  if (reply < 0) return reply;
  drop(reply);
  return 0;
}

/* Persist durable loop.state. Never mutates in-memory baseline on failure. */
static sf_i64 save_state(sf_handle baseline, sf_i64 initialized, sf_i64 seq,
                         sf_handle pending_notify) {
  sf_handle state = sf_json_object();
  sf_handle args = sf_json_object();
  sf_i64 ok =
    SET(state, "baseline", baseline) >= 0 &&
    put_number(state, "initialized", initialized ? 1 : 0) >= 0 &&
    put_number(state, "seq", seq) >= 0 &&
    SET(state, "pending_notify", pending_notify) >= 0 &&
    SET(args, "state", state) >= 0;
  drop(state);
  if (!ok) {
    drop(args);
    return SF_LIMIT;
  }
  sf_handle reply = sf_host_call("loop.state.put", args, 10000);
  drop(args);
  if (reply < 0) return reply;
  sf_i64 err = present(reply, "error");
  drop(reply);
  return err ? SF_HOST_ERROR : 0;
}

/* Deliver a persisted pending_notify. Clears pending_notify and advances
 * g_notify_seq ONLY when agent.notify confirms "queued" or "duplicate". */
static sf_i64 deliver_pending_notify(void) {
  if (kind(g_pending_notify) != SF_OBJECT) return 0;

  sf_handle args = sf_json_object();
  sf_handle dk = GET(g_pending_notify, "dedup_key");
  sf_handle content = GET(g_pending_notify, "content");
  sf_i64 ok = kind(dk) == SF_STRING && kind(content) == SF_STRING &&
              SET(args, "dedup_key", dk) >= 0 && SET(args, "content", content) >= 0;
  drop(dk);
  drop(content);
  if (!ok) {
    drop(args);
    return SF_INVALID;
  }

  sf_handle reply = sf_host_call("agent.notify", args, 10000);
  drop(args);
  if (reply < 0) return reply;

  sf_i64 accepted = IS(reply, "status", "queued") == 1 || IS(reply, "status", "duplicate") == 1;
  drop(reply);
  if (!accepted) {
    /* Keep g_pending_notify intact for retry on next window with same dedup_key. */
    return 1;
  }

  sf_i64 next_seq = number(g_pending_notify, "seq", g_notify_seq + 1);
  if (next_seq < g_notify_seq) next_seq = g_notify_seq;
  sf_handle cleared = sf_json_null();
  sf_i64 saved = save_state(g_baseline, g_initialized, next_seq, cleared);
  if (saved == 0) {
    g_notify_seq = next_seq;
    drop(g_pending_notify);
    g_pending_notify = cleared;
    return 0;
  }
  drop(cleared);
  return saved;
}

/* Unwrap web.http_request `{status, ok, headers, body}` envelope if present.
 * Non-ok HTTP responses (e.g. 500) are rejected so they never wipe the card. */
static sf_handle unwrap_http_envelope(sf_handle parsed) {
  if (kind(parsed) != SF_OBJECT) return parsed;
  sf_handle ok_v = GET(parsed, "ok");
  sf_handle status_v = GET(parsed, "status");
  sf_i64 is_http = (kind(ok_v) == SF_BOOL && kind(status_v) == SF_NUMBER);
  if (!is_http) {
    drop(ok_v);
    drop(status_v);
    return parsed;
  }
  sf_i64 is_ok = (sf_json_bool(ok_v) == 1);
  drop(ok_v);
  drop(status_v);
  if (!is_ok) {
    drop(parsed);
    return SF_HOST_ERROR;
  }

  sf_handle body = GET(parsed, "body");
  drop(parsed);
  sf_i64 bk = kind(body);
  if (bk == SF_OBJECT || bk == SF_ARRAY) {
    return body;
  }
  if (bk == SF_STRING) {
    sf_i64 n = sf_json_read_string(body, g_buf, sizeof(g_buf));
    drop(body);
    if (n < 2 || n >= (sf_i64)sizeof(g_buf)) return SF_HOST_ERROR;
    sf_handle inner = sf_json_parse(g_buf, n);
    if (kind(inner) != SF_OBJECT && kind(inner) != SF_ARRAY) {
      drop(inner);
      return SF_HOST_ERROR;
    }
    return inner;
  }
  drop(body);
  return SF_HOST_ERROR;
}

static sf_handle fetch_upstream(sf_handle fetch_args) {
  sf_handle reply = sf_host_call(g_fetch_tool, fetch_args, CALL_MS);
  if (reply < 0) return reply;
  if (present(reply, "error") || present(reply, "truncated")) {
    drop(reply);
    return SF_HOST_ERROR;
  }
  sf_handle content = GET(reply, "content");
  sf_i64 ck = kind(content);
  if (ck == SF_STRING) {
    sf_i64 n = sf_json_read_string(content, g_buf, sizeof(g_buf));
    drop(content);
    drop(reply);
    if (n < 2 || n >= (sf_i64)sizeof(g_buf)) return SF_HOST_ERROR;
    sf_handle parsed = sf_json_parse(g_buf, n);
    if (kind(parsed) != SF_OBJECT && kind(parsed) != SF_ARRAY) {
      drop(parsed);
      return SF_HOST_ERROR;
    }
    if (kind(parsed) == SF_OBJECT && (present(parsed, "error") || present(parsed, "truncated"))) {
      drop(parsed);
      return SF_HOST_ERROR;
    }
    return unwrap_http_envelope(parsed);
  }
  drop(content);
  return unwrap_http_envelope(reply);
}

static sf_i64 key_in_watch_list(const char *key, sf_handle watch_keys) {
  if (kind(watch_keys) != SF_ARRAY) return 0;
  sf_i64 n = length(watch_keys);
  if (n > MAX_WATCH_KEYS) n = MAX_WATCH_KEYS;
  sf_i64 key_len = sf_strlen(key);
  for (sf_i64 i = 0; i < n; ++i) {
    sf_handle item = sf_json_at(watch_keys, i);
    char wbuf[MAX_KEY_LEN + 1];
    sf_i64 wlen = -1;
    if (kind(item) == SF_STRING) {
      wlen = sf_json_read_string(item, wbuf, sizeof(wbuf));
    } else if (kind(item) == SF_NUMBER) {
      sf_i64 num = 0;
      if (sf_json_i64(item, &num) >= 0) wlen = i64_to_dec(wbuf, num);
    }
    drop(item);
    if (wlen == key_len && wlen > 0 && memcmp(wbuf, key, wlen) == 0) {
      return 1;
    }
  }
  return 0;
}

static sf_i64 poll_once(sf_handle fetch_args, sf_handle default_watch_keys, sf_i64 force_refresh) {
  /* 1. Retry any pending Level 1 notification; if still rate-limited, keep it
   *    queued and continue refreshing the card so Level 0 stays live. */
  if (kind(g_pending_notify) == SF_OBJECT) {
    sf_i64 dr = deliver_pending_notify();
    if (dr == SF_CLOSED) return SF_CLOSED;
  }

  /* 2. Read user-saved card settings via Loop-scoped home.widget.read_state. */
  sf_handle empty_args = sf_json_object();
  sf_handle ws = sf_host_call("home.widget.read_state", empty_args, 10000);
  drop(empty_args);
  if (ws == SF_CLOSED) return SF_CLOSED;

  sf_i64 quiet_mode = 0;
  sf_handle active_watch = default_watch_keys;
  sf_i64 owns_watch = 0;
  g_widget_id[0] = 0;

  if (ws >= 0 && IS(ws, "status", "ok") == 1) {
    read_text_bounded(ws, "widget_id", g_widget_id, sizeof(g_widget_id));
    sf_handle sj = GET(ws, "state_json");
    if (kind(sj) == SF_OBJECT) {
      if (IS(sj, "_notify_mode", "quiet") == 1) quiet_mode = 1;
      sf_handle wk = GET(sj, "watch_keys");
      if (kind(wk) == SF_ARRAY && length(wk) > 0) {
        active_watch = wk;
        owns_watch = 1;
      } else {
        drop(wk);
      }
    }
    drop(sj);
  }
  drop(ws);

  /* 3. Fetch upstream snapshot. */
  sf_handle upstream = fetch_upstream(fetch_args);
  if (upstream < 0) {
    if (owns_watch) drop(active_watch);
    return upstream == SF_CLOSED ? SF_CLOSED : 0;
  }

  sf_handle items =
    (kind(upstream) == SF_ARRAY) ? upstream : sf_json_get(upstream, g_items_field);
  sf_i64 owns_items = (kind(upstream) != SF_ARRAY);
  if (kind(items) != SF_ARRAY) {
    if (owns_items) drop(items);
    drop(upstream);
    if (owns_watch) drop(active_watch);
    return 0;
  }

  sf_i64 count = length(items);
  if (count > MAX_ITEMS) count = MAX_ITEMS;

  sf_handle next_baseline = sf_json_object();
  sf_handle rows = sf_json_array();
  sf_i64 valid_count = 0;
  sf_i64 changed_count = 0;
  sf_i64 watch_hit = 0;
  sf_u64 diff_fp = 14695981039346656037ULL;
  char hit_summary[MAX_SUMMARY_LEN + 1];
  hit_summary[0] = 0;

  for (sf_i64 i = 0; i < count; ++i) {
    sf_handle item = sf_json_at(items, i);
    sf_i64 klen = read_key_bounded(item, g_key_field, g_key, sizeof(g_key));
    if (klen <= 0) {
      drop(item);
      continue;
    }
    ++valid_count;
    sf_i64 slen = read_text_bounded(item, g_summary_field, g_summary, sizeof(g_summary));
    if (slen < 0) {
      memcpy(g_summary, g_key, klen + 1);
      slen = klen;
    }
    sanitize_display_text(g_summary, slen);

    sf_u64 h = fnv1a_json(item);
    sf_i64 hlen = u64_to_dec(g_hash_str, h);

    sf_handle entry = sf_json_object();
    put_text(entry, "hash", g_hash_str);
    put_text(entry, "summary", g_summary);
    sf_json_set(next_baseline, g_key, entry);
    drop(entry);

    sf_handle prev = sf_json_get(g_baseline, g_key);
    sf_i64 same = (kind(prev) == SF_OBJECT) &&
                  (sf_json_string_equals_raw(prev, "hash", 4, g_hash_str, hlen) == 1);
    drop(prev);

    if (!same) {
      ++changed_count;
      diff_fp = (diff_fp ^ h) * 1099511628211ULL;
      if (g_initialized && !watch_hit && !quiet_mode && key_in_watch_list(g_key, active_watch)) {
        watch_hit = 1;
        memcpy(hit_summary, g_summary, slen + 1);
      }
    }

    sf_handle row = sf_json_object();
    put_text(row, "type", "text");
    put_text(row, "text", g_summary);
    sf_json_push(rows, row);
    drop(row);
    drop(item);
  }

  if (owns_items) drop(items);
  drop(upstream);
  if (owns_watch) drop(active_watch);

  /* If upstream returned a non-empty array whose entries were ALL invalid,
   * skip refresh so malformed responses never wipe a good card. */
  if (count > 0 && valid_count == 0) {
    drop(next_baseline);
    drop(rows);
    return 0;
  }

  /* Detect removals when baseline had more keys than current snapshot. */
  if (changed_count == 0 && length(g_baseline) != length(next_baseline)) {
    changed_count = 1;
    diff_fp = (diff_fp ^ (sf_u64)length(next_baseline)) * 1099511628211ULL;
  }

  /* 4. No change -> zero writes on routine polls; manual refresh still writes
   *    so the card's updated_at advances and SSE clears the client spinner. */
  if (changed_count == 0 && g_initialized && !force_refresh) {
    drop(next_baseline);
    drop(rows);
    return 1;
  }

  /* 5. Level 0: silent in-place card refresh via home.widget.refresh. */
  sf_handle view = sf_json_object();
  put_text(view, "type", "surface");
  put_text(view, "title", g_title);
  put_text(view, "icon", g_icon);
  SET(view, "children", rows);
  drop(rows);

  sf_handle rargs = sf_json_object();
  SET(rargs, "view", view);
  put_text(rargs, "title", g_title);
  drop(view);

  sf_handle rreply = sf_host_call("home.widget.refresh", rargs, 10000);
  drop(rargs);
  if (rreply < 0) {
    drop(next_baseline);
    return rreply == SF_CLOSED ? SF_CLOSED : 0;
  }
  sf_i64 refreshed = IS(rreply, "status", "refreshed") == 1;
  drop(rreply);

  /* Only advance baseline when home.widget.refresh confirms "refreshed". */
  if (!refreshed) {
    drop(next_baseline);
    return 0;
  }

  /* Manual refresh with unchanged data refreshed the card without mutating baseline. */
  if (changed_count == 0 && g_initialized) {
    drop(next_baseline);
    return 1;
  }

  /* 6. Level 1: if watch target hit (after init) and no prior pending alert is
   *    waiting to drain, allocate next monotonic seq, persist pending_notify
   *    FIRST, then deliver agent.notify. Otherwise persist baseline while
   *    preserving any still-pending notification. */
  if (watch_hit && kind(g_pending_notify) != SF_OBJECT) {
    sf_i64 next_seq = g_notify_seq + 1;
    sf_i64 p = 0;
    p = append_str(g_dedup_key, p, sizeof(g_dedup_key), "wmon:");
    p = append_str(g_dedup_key, p, sizeof(g_dedup_key),
                   g_widget_id[0] ? g_widget_id : "bound");
    p = append_str(g_dedup_key, p, sizeof(g_dedup_key), ":");
    u64_to_dec(g_seq_str, (sf_u64)next_seq);
    p = append_str(g_dedup_key, p, sizeof(g_dedup_key), g_seq_str);
    p = append_str(g_dedup_key, p, sizeof(g_dedup_key), ":");
    u64_to_dec(g_hash_str, diff_fp);
    append_str(g_dedup_key, p, sizeof(g_dedup_key), g_hash_str);

    sf_i64 mp = 0;
    mp = append_str(g_notify_msg, mp, sizeof(g_notify_msg), "[");
    mp = append_str(g_notify_msg, mp, sizeof(g_notify_msg), g_title);
    mp = append_str(g_notify_msg, mp, sizeof(g_notify_msg), "] ");
    append_str(g_notify_msg, mp, sizeof(g_notify_msg), hit_summary);

    sf_handle batch = sf_json_object();
    put_text(batch, "dedup_key", g_dedup_key);
    put_text(batch, "content", g_notify_msg);
    put_number(batch, "seq", next_seq);

    sf_i64 saved = save_state(next_baseline, 1, g_notify_seq, batch);
    if (saved == 0) {
      drop(g_baseline);
      g_baseline = next_baseline;
      g_initialized = 1;
      drop(g_pending_notify);
      g_pending_notify = batch;
      sf_i64 dr = deliver_pending_notify();
      return dr == SF_CLOSED ? SF_CLOSED : 1;
    }
    drop(batch);
    drop(next_baseline);
    return saved == SF_CLOSED ? SF_CLOSED : 0;
  }

  sf_i64 saved = save_state(next_baseline, 1, g_notify_seq, g_pending_notify);
  if (saved == 0) {
    drop(g_baseline);
    g_baseline = next_baseline;
    g_initialized = 1;
    return 1;
  }
  drop(next_baseline);
  return saved == SF_CLOSED ? SF_CLOSED : 0;
}

static sf_i64 next_run_ms(sf_i64 after) {
  sf_handle args = sf_json_object();
  if (after >= 0) put_number(args, "after_ms", after);
  sf_handle reply = sf_host_call("loop.next_run", args, 10000);
  drop(args);
  if (reply < 0) return reply;
  sf_i64 due = present(reply, "ended") ? SF_CLOSED : number(reply, "next_run_at", -1);
  drop(reply);
  return due;
}

SF_MAIN sf_i64 main(void) {
  sf_handle config = sf_config();
  if (read_text_bounded(config, "fetch_tool", g_fetch_tool, sizeof(g_fetch_tool)) <= 0) {
    LOG("widget_watch requires config.fetch_tool");
    drop(config);
    return 1;
  }
  if (read_text_bounded(config, "items_field", g_items_field, sizeof(g_items_field)) <= 0)
    memcpy(g_items_field, "items", 6);
  if (read_text_bounded(config, "key_field", g_key_field, sizeof(g_key_field)) <= 0)
    memcpy(g_key_field, "id", 3);
  if (read_text_bounded(config, "summary_field", g_summary_field, sizeof(g_summary_field)) <= 0)
    memcpy(g_summary_field, "title", 6);
  if (read_text_bounded(config, "title", g_title, sizeof(g_title)) <= 0)
    memcpy(g_title, "Monitor", 8);
  if (read_text_bounded(config, "icon", g_icon, sizeof(g_icon)) <= 0)
    memcpy(g_icon, "activity", 9);

  sf_handle fetch_args = GET(config, "fetch_args");
  if (kind(fetch_args) != SF_OBJECT) {
    drop(fetch_args);
    fetch_args = sf_json_object();
  }
  sf_handle default_watch = GET(config, "watch_keys");
  if (kind(default_watch) != SF_ARRAY) {
    drop(default_watch);
    default_watch = sf_json_array();
  }

  sf_handle state = GET(config, "state");
  g_baseline = GET(state, "baseline");
  if (kind(g_baseline) != SF_OBJECT) {
    drop(g_baseline);
    g_baseline = sf_json_object();
  }
  g_pending_notify = GET(state, "pending_notify");
  if (kind(g_pending_notify) != SF_OBJECT) {
    drop(g_pending_notify);
    g_pending_notify = sf_json_null();
  }
  g_initialized = number(state, "initialized", 0) != 0 ? 1 : 0;
  g_notify_seq = number(state, "seq", 0);
  if (g_notify_seq < 0) g_notify_seq = 0;
  drop(state);
  drop(config);

  sf_i64 due = next_run_ms(-1);
  if (due < 0 && due != SF_CLOSED) {
    LOG("widget_watch requires a timed trigger");
    return due;
  }

  while (due >= 0) {
    sf_i64 now = sf_now_unix_ms();
    if (now < due) {
      sf_i64 pr = pause_for((sf_u64)(due - now));
      if (pr == SF_CLOSED) return 0;
      if (pr < 0) return pr;
      if (pr == 1) {
        sf_i64 r = poll_once(fetch_args, default_watch, 1);
        if (r == SF_CLOSED) return 0;
        if (r > 0 && !g_event_ephemeral && g_event_id[0]) {
          if (ack_event(g_event_id) == SF_CLOSED) return 0;
        }
        g_event_id[0] = 0;
        g_event_ephemeral = 0;
        if (r > 0 && sf_now_unix_ms() >= due) {
          due = next_run_ms(due);
        }
      }
      continue;
    }

    if (poll_once(fetch_args, default_watch, 0) == SF_CLOSED) return 0;
    due = next_run_ms(due);
  }
  return due == SF_CLOSED ? 0 : due;
}
