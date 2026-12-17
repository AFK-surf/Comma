/* Timed Loop reference for Slack channel history (mode chat) and thread replies
 * (mode thread). Other sources use poll.c. */
#define POLL_SLACK 1
#define MESSAGE_ID "ts"
#define PAGE_TOKEN "next_cursor"
#define PAGE_PARAM "cursor"
#include "poll_core.h"

static const char *message_tool(sf_handle source, sf_i64 mode) {
  return "im_api.slack.get_channel_history";
}

/* The fields whose change a wake reports, with defaults for absent ones. */
static sf_handle message_facts(sf_handle row) {
  sf_handle id = GET(row, "ts");
  sf_handle fields = SF_INVALID;
  sf_i64 size = length(id);
  if (kind(id) == SF_STRING && size > 0 && size <= 64) {
    fields = sf_json_object();
    SET(fields, "ts", id);
    copy(fields, row, "edited_ts");
    copy(fields, row, "thread_ts");
    copy(fields, row, "subtype");
    copy(fields, row, "has_files");
    put_number(fields, "reply_count", number(row, "reply_count", 0));
    sf_handle stale = sf_json_boolean(present(row, "stale"));
    SET(fields, "stale", stale);
    drop(stale);
  }
  drop(id);
  return fields;
}

/* Slack replies run oldest first. The cursor keeps the last row read and a hash of
 * its facts; the next window rereads from it, so it can see that row's edits.
 * A cursor is absent, an empty baseline (anchor ""), anchored, or corrupt. */
static sf_i64 observe_thread(sf_handle args, sf_handle next, sf_handle evidence) {
  char root[65] = "", anchor[65] = "", tail[65] = "", ts[65], hash[21] = "", facts_hash[21];
  char range[80] = "";
  sf_i64 root_size = read_text(args, "ts", root, sizeof(root));
  sf_handle previous = GET(next, "cursor");
  sf_i64 anchor_size = read_text(previous, "anchor", anchor, sizeof(anchor));
  sf_i64 first_poll = kind(previous) <= SF_NULL;
  sf_i64 hash_size = read_text(previous, "hash", hash, sizeof(hash));
  /* A corrupt cursor rereads the whole thread as a gap, never from its bad anchor. */
  sf_i64 corrupt = !first_poll && !saved_cursor(previous, anchor, anchor_size, hash, hash_size, 1);
  if (corrupt) anchor_size = anchor[0] = hash[0] = 0;
  sf_i64 rooted = anchor_size == root_size && !memcmp(anchor, root, sizeof(root));
  sf_i64 range_size = read_text(previous, "incomplete", range, sizeof(range));
  if (range_size < 0) range_size = 0;
  memcpy(tail, anchor, sizeof(tail));
  put_number(args, "limit", PAGE_SIZE);
  set_flag(args, "compact");
  if (anchor_size > 0) {
    put_text(args, "oldest", anchor);
    set_flag(args, "inclusive");
    if (!rooted) set_flag(args, "root_already_preloaded");
  }

  sf_i64 found = 0, saw = 0, fresh = 0, cut = 0, done = 0, read = 0;
  sf_i64 status = UNVERIFIED;
  sf_handle changes = sf_json_array();
  for (sf_i64 page = 0; page < MESSAGE_PAGES; ++page) {
    sf_handle response = tool("im_api.slack.get_thread_replies", args, THREAD);
    if (response < 0) {
      status = tool_failure(response);
      break;
    }
    sf_handle rows = GET(response, "messages");
    sf_i64 count = length(rows);
    sf_i64 valid = kind(rows) == SF_ARRAY && count <= PAGE_SIZE;
    for (sf_i64 i = 0; valid && i < count; ++i) {
      sf_handle row = sf_json_at(rows, i);
      sf_i64 n = read_text(row, "ts", ts, sizeof(ts));
      sf_handle item = n > 0 ? message_facts(row) : SF_INVALID;
      drop(row);
      valid = item >= 0;
      /* A root carried along after the anchor moved past it never moves the anchor back. */
      if (valid && (rooted || anchor_size <= 0 || n != root_size || memcmp(ts, root, n))) {
        sf_i64 size = decimal(facts_hash, digest(item));
        sf_i64 overlap = anchor_size == n && !memcmp(ts, anchor, n);
        found = found || overlap;
        saw = saw || !overlap;
        if ((!overlap || memcmp(hash, facts_hash, size + 1)) &&
            (length(changes) == MAX_CHANGES || sf_json_push(changes, item) < 0)) cut = 1;
        memcpy(tail, ts, n + 1);
        memcpy(hash, facts_hash, size + 1);
      }
      drop(item);
    }
    drop(rows);
    sf_handle token = GET(response, "next_cursor");
    sf_i64 more = kind(token) == SF_STRING && length(token) > 0;
    done = !more && !present(response, "has_more");
    fresh = unsynced(response, previous, range, &range_size, done) || fresh;
    drop(response);
    read = valid && (!more || page + 1 == MESSAGE_PAGES);
    valid = valid && (read || SET(args, "cursor", token) >= 0);
    drop(token);
    if (read || !valid) break;
  }

  if (read) {
    /* Each kind of gap wakes on its own; a lost anchor with no new row wakes once. */
    sf_i64 lost = anchor_size > 0 && !found;
    sf_i64 other = corrupt || !done || cut || fresh;
    status = (first_poll && done && !range_size) ||
      (!length(changes) && !other && (!lost || present(previous, "missing"))) ? VERIFIED : CHANGED;
    sf_handle mark = sf_json_object();
    put_text(mark, "anchor", tail);
    put_text(mark, "hash", hash);
    if (range_size) put_text(mark, "incomplete", range);
    if (lost && !saw) set_flag(mark, "missing");
    SET(next, "cursor", mark);
    drop(mark);
    put_text(evidence, "anchor", tail);
    if (status == CHANGED && (SET(evidence, "messages", changes) < 0 || other || lost)) {
      set_flag(evidence, "gap");
      put_text(evidence, "previous_anchor", anchor);
    }
  }
  drop(previous);
  drop(changes);
  return status;
}

/* The Loop owns Slack paging and compaction: a source gives only connect_id and
 * channel, and ts for a thread. */
static sf_i64 slack_arguments(sf_handle args, sf_i64 thread) {
  char text[129];
  return length(args) == 2 + thread && read_text(args, "connect_id", text, sizeof(text)) > 0 &&
    read_text(args, "channel", text, sizeof(text)) > 0 &&
    (!thread || read_text(args, "ts", text, 65) > 0);
}

#include "poll_main.h"
