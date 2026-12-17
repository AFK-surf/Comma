/* The shared window, batch and delivery loop. The entry defines message_tool,
 * message_facts and its observe_* readers before it includes this file. */

/* A changed hash locates possible edits within the newest page, not exact edits
 * within that page. Older pages contribute only new IDs before the old anchor. */
static sf_i64 observe_messages(sf_handle source, sf_handle args, sf_handle next, sf_handle evidence,
                               sf_i64 mode) {
  const char *name = message_tool(source, mode);
#ifdef POLL_SLACK
  put_number(args, "limit", PAGE_SIZE);
#else
  put_text(args, "sort_type", "ByCreateTimeDesc");
  put_number(args, "page_size", PAGE_SIZE);
#endif
  set_flag(args, "compact");

  sf_handle previous = GET(next, "cursor");
  char anchor[65] = "";
  sf_i64 anchor_size = read_text(previous, "anchor", anchor, sizeof(anchor));
#ifdef POLL_SLACK
  /* A corrupt cursor rereads from the newest page as a gap. */
  char range[80] = "";
  sf_i64 first_poll = kind(previous) <= SF_NULL;
  sf_i64 hash_size = read_text(previous, "hash", range, 21);
  sf_i64 corrupt = !first_poll && !saved_cursor(previous, anchor, anchor_size, range, hash_size, 0);
  if (corrupt) anchor_size = anchor[0] = 0;
  sf_i64 range_size = read_text(previous, "incomplete", range, sizeof(range));
  if (range_size < 0) range_size = 0;
  sf_i64 fresh = 0;
  sf_handle mark = SF_INVALID;
#else
  sf_i64 first_poll = kind(previous) != SF_OBJECT;
#endif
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
    for (sf_i64 i = 0; valid && i < count; ++i) {
      sf_handle row = sf_json_at(rows, i);
      if (anchor_size > 0 && sf_json_string_equals_raw(row, MESSAGE_ID, sizeof(MESSAGE_ID) - 1, anchor, anchor_size) == 1)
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

#ifdef POLL_SLACK
    sf_handle following = GET(response, PAGE_TOKEN);
    sf_i64 more = kind(following) == SF_STRING && length(following) > 0;
    sf_i64 ended = !more && !present(response, "has_more");
    drop(following);
    fresh = unsynced(response, previous, range, &range_size, ended) || fresh;
    /* has_more without a cursor leaves pages unread. */
    sf_i64 indexed = corrupt || fresh || (!more && !ended && (!anchored || count == 0));
#else
    sf_i64 indexed = IS(response, "source", "local_index") == 1;
#endif
    sf_i64 same_page = 0;
    if (valid && page == 0) {
      sf_handle top = sf_json_at(changes, 0);
      char newest[65] = "";
      sf_i64 newest_size = read_text(top, MESSAGE_ID, newest, sizeof(newest));
      drop(top);
      char hash[21];
#ifdef POLL_SLACK
      sf_i64 hash_size = decimal(hash, digest(changes));
#else
      sf_i64 hash_size = decimal(hash, digest(changes) ^ indexed);
#endif
      same_page = anchor_size == newest_size &&
        !memcmp(anchor, newest, newest_size > 0 ? newest_size : 0) &&
        sf_json_string_equals_raw(previous, "hash", sizeof("hash") - 1, hash, hash_size) == 1;

      sf_handle cursor = sf_json_object();
      put_text(cursor, "anchor", newest);
      put_text(cursor, "hash", hash);
#ifdef POLL_SLACK
      same_page = same_page && !indexed;
      mark = cursor;
#else
      SET(next, "cursor", cursor);
      drop(cursor);
#endif
      put_text(evidence, "anchor", newest);
    }

    drop(rows);
#ifndef POLL_SLACK
    sf_i64 more = present(response, "has_more");
#endif
    gap = gap || indexed || (!anchored &&
      ((more && page + 1 == MESSAGE_PAGES) || (!more && anchor[0])));
    if (!valid || same_page || (first_poll && !indexed) || gap || anchored || !more) {
      if (valid) status = same_page || (first_poll && !indexed) ? VERIFIED : CHANGED;
      drop(response);
      break;
    }

    sf_handle token = GET(response, PAGE_TOKEN);
    valid = kind(token) == SF_STRING && length(token) > 0 && SET(args, PAGE_PARAM, token) >= 0;
    drop(token);
    drop(response);
    if (!valid) break;
  }

#ifdef POLL_SLACK
  /* Saved once the window's pages are read, with the incomplete range they ended on. */
  if (mark >= 0) {
    if (range_size) put_text(mark, "incomplete", range);
    if (status == VERIFIED || status == CHANGED) SET(next, "cursor", mark);
    drop(mark);
  }
#endif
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
#ifdef POLL_SLACK
    sf_handle args = GET(source, "arguments");
    valid = valid && (mode == THREAD || mode == CHAT) && IS(source, "provider", "slack") == 1 &&
      slack_arguments(args, mode == THREAD);
#else
    if (mode == THREAD || mode == CHAT)
      valid = valid && (IS(source, "provider", "feishu") == 1 || IS(source, "provider", "lark") == 1);
    sf_handle args = GET(source, "arguments");
    valid = valid && (mode == REPORT || kind(args) == SF_OBJECT);
#endif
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
#ifdef POLL_SLACK
  copy(evidence, source, "provider");
  status = mode == THREAD ? observe_thread(args, next, evidence)
                          : observe_messages(source, args, next, evidence, mode);
#else
  if (mode == CONVERSATION) status = observe_conversation(args, next, evidence);
  else if (mode == HTTP) status = observe_http(source, args, next, evidence);
  else if (mode == THREAD || mode == CHAT) {
    copy(evidence, source, "provider");
    status = observe_messages(source, args, next, evidence, mode);
  } else if (number(current, "cursor", -1) != due) {
    status = mode == REPORT ? CHANGED : observe_command(source, args, evidence);
    if (status == CHANGED) put_number(next, "cursor", due);
  }
#endif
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
