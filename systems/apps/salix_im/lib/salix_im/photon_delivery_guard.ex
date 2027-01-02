defmodule SalixIM.PhotonDeliveryGuard do
  @moduledoc """
  Shared Redis per-space outbound delivery guard for Photon iMessage lines.

  Protects a shared Photon line against two failure loops without adding
  database migrations or prompt bloat:

  1. **Delivery-failure circuit breaker**: counts verified non-auxiliary Photon
     `message.failed` events (`500..599`, `429`, or delivery/rate-limit failure
     codes) with a non-blank `message_id` and valid `createdAt`. Three distinct
     failures within 2 hours pause outbound content sends for 30 minutes
     (`imessage_delivery_paused`). Extra failures arriving during cooldown do
     not escalate. After cooldown expires, normal sends resume; one new
     qualifying failure created at or after cooldown expiry within 6 hours
     escalates (`30m -> 2h -> 6h`, capped at `6h`), while a failure processed
     more than 6 hours after cooldown expiry resets to tier 0. Failures created
     before the last inbound message, before cooldown expiry, or older than 2
     hours are ignored.
  2. **Unanswered one-way outbound rate limit**: caps consecutive unanswered
     outbound content sends at 20 per sliding hour per Space
     (`imessage_outbound_rate_limited`), reserved atomically before media
     uploads and revalidated atomically after upload or reply downgrade.
     Ownership tokens ensure only an unshared creator can release its slot on
     definite `not_sent` rejections or failed uploads, while accepted sends,
     `imessage_delivery_unknown`, and same-key `resend_token` retries retain
     their slot.

  Any new verified non-self inbound text/attachment message in that Space
  resets both guards immediately, deduplicated by watermark timestamp and the
  set of Photon message IDs at that latest millisecond (up to 600, matching one
  receiver pass). All timestamps come from `SystemsClock` rather than Redis
  `TIME`. When Redis is unconfigured or transiently unreachable, the guard
  fails open.
  """

  require Logger

  alias SalixIM.PhotonIMessage

  @key_prefix "salix:imsg:guard:v1"
  @default_failure_threshold 3
  @default_failure_window_ms 2 * 60 * 60 * 1_000
  @default_cooldown_tiers_ms [30 * 60 * 1_000, 2 * 60 * 60 * 1_000, 6 * 60 * 60 * 1_000]
  @default_escalation_window_ms 6 * 60 * 60 * 1_000
  @default_unanswered_limit 20
  @default_unanswered_window_ms 60 * 60 * 1_000
  @default_redis_timeout_ms 1_500
  @seen_cap 256
  @max_watermark_ids 600
  @min_gc_ttl_ms 24 * 60 * 60 * 1_000

  @auxiliary_content_types MapSet.new([
                             "typing",
                             "profile",
                             "space.typing.update",
                             "space.profile.share"
                           ])

  @delivery_failure_codes MapSet.new([
                            "MESSAGE_DELIVERY_FAILED",
                            "DELIVERY_FAILED",
                            "MESSAGE_DELIVERY_TIMEOUT",
                            "RECIPIENT_UNREACHABLE",
                            "RATE_LIMITED",
                            "TOO_MANY_REQUESTS",
                            "MESSAGE_RATE_LIMITED",
                            "MESSAGE_BLOCKED",
                            "MESSAGE_BLOCKED_BY_CARRIER",
                            "RECIPIENT_OPTED_OUT",
                            "MESSAGE_EXPIRED",
                            "MESSAGING_UNAVAILABLE",
                            "SENDER_UNAVAILABLE"
                          ])

  @known_failure_codes MapSet.union(
                         @delivery_failure_codes,
                         MapSet.new([
                           "MESSAGE_SUBMISSION_UNKNOWN",
                           "UPSTREAM_FAILURE",
                           "TIMEOUT"
                         ])
                       )

  @record_failure_script """
  local cb_key = KEYS[1]
  local fail_key = KEYS[2]
  local seen_key = KEYS[3]
  local in_wm_key = KEYS[4]

  local now_ms = tonumber(ARGV[1])
  local msg_key = ARGV[2]
  local msg_created_ms = tonumber(ARGV[3])
  local threshold = tonumber(ARGV[4])
  local tier1_ms = tonumber(ARGV[5])
  local tier2_ms = tonumber(ARGV[6])
  local tier3_ms = tonumber(ARGV[7])
  local failure_window_ms = tonumber(ARGV[8])
  local escalation_window_ms = tonumber(ARGV[9])
  local gc_ttl_ms = tonumber(ARGV[10])
  local failure_code = ARGV[11]
  local seen_cap = tonumber(ARGV[12])

  local function refresh_cb_ttl()
    redis.call("PEXPIRE", cb_key, gc_ttl_ms)
    if redis.call("EXISTS", in_wm_key) == 1 then
      redis.call("PEXPIRE", in_wm_key, gc_ttl_ms)
    end
  end

  redis.call("ZREMRANGEBYSCORE", seen_key, "-inf", now_ms - gc_ttl_ms)

  if redis.call("ZSCORE", seen_key, msg_key) then
    local cb = redis.call("HMGET", cb_key, "tier", "cooldown_until_ms")
    local tier = tonumber(cb[1]) or 0
    local cooldown_until = tonumber(cb[2]) or 0
    local rem = math.max(0, cooldown_until - now_ms)
    return {"duplicate", tier, tonumber(redis.call("ZCARD", fail_key)) or 0, rem}
  end

  local cb = redis.call("HMGET", cb_key, "tier", "cooldown_until_ms", "last_inbound_at_ms")
  local tier = tonumber(cb[1]) or 0
  local cooldown_until = tonumber(cb[2]) or 0
  local last_inbound = tonumber(cb[3]) or 0

  if (now_ms - msg_created_ms) > failure_window_ms then
    return {"stale_message", tier, tonumber(redis.call("ZCARD", fail_key)) or 0, math.max(0, cooldown_until - now_ms)}
  end

  if last_inbound > 0 and msg_created_ms < last_inbound then
    return {"stale_before_inbound", tier, tonumber(redis.call("ZCARD", fail_key)) or 0, math.max(0, cooldown_until - now_ms)}
  end

  if cooldown_until > now_ms then
    redis.call("ZADD", seen_key, now_ms, msg_key)
    local seen_count = tonumber(redis.call("ZCARD", seen_key)) or 0
    if seen_count > seen_cap then
      redis.call("ZREMRANGEBYRANK", seen_key, 0, seen_count - seen_cap - 1)
    end
    redis.call("PEXPIRE", seen_key, gc_ttl_ms)
    return {"already_open", tier, 0, cooldown_until - now_ms}
  end

  if tier > 0 and cooldown_until > 0 and msg_created_ms < cooldown_until then
    return {"stale_before_cooldown", tier, 0, 0}
  end

  redis.call("ZADD", seen_key, now_ms, msg_key)
  local seen_count = tonumber(redis.call("ZCARD", seen_key)) or 0
  if seen_count > seen_cap then
    redis.call("ZREMRANGEBYRANK", seen_key, 0, seen_count - seen_cap - 1)
  end
  redis.call("PEXPIRE", seen_key, gc_ttl_ms)

  if tier > 0 and cooldown_until > 0 and (now_ms - cooldown_until) > escalation_window_ms then
    tier = 0
    cooldown_until = 0
    redis.call("HSET", cb_key, "tier", 0, "opened_at_ms", 0, "cooldown_until_ms", 0)
    redis.call("DEL", fail_key)
  end

  if tier > 0 then
    local next_tier = math.min(tier + 1, 3)
    local cooldown_ms = tier3_ms
    if next_tier == 1 then
      cooldown_ms = tier1_ms
    elseif next_tier == 2 then
      cooldown_ms = tier2_ms
    end
    local next_until = now_ms + cooldown_ms
    redis.call("HSET", cb_key,
      "tier", next_tier,
      "opened_at_ms", now_ms,
      "cooldown_until_ms", next_until,
      "last_failure_code", failure_code
    )
    refresh_cb_ttl()
    redis.call("DEL", fail_key)
    return {"opened", next_tier, 0, cooldown_ms}
  end

  redis.call("ZREMRANGEBYSCORE", fail_key, "-inf", now_ms - failure_window_ms)
  redis.call("ZADD", fail_key, now_ms, msg_key)
  redis.call("PEXPIRE", fail_key, gc_ttl_ms)
  local count = tonumber(redis.call("ZCARD", fail_key)) or 0

  if count >= threshold then
    local next_until = now_ms + tier1_ms
    redis.call("HSET", cb_key,
      "tier", 1,
      "opened_at_ms", now_ms,
      "cooldown_until_ms", next_until,
      "last_failure_code", failure_code
    )
    refresh_cb_ttl()
    redis.call("DEL", fail_key)
    return {"opened", 1, 0, tier1_ms}
  else
    redis.call("HSET", cb_key, "tier", 0, "last_failure_code", failure_code)
    refresh_cb_ttl()
    return {"recorded", 0, count, 0}
  end
  """

  @record_inbound_script """
  local cb_key = KEYS[1]
  local fail_key = KEYS[2]
  local out_key = KEYS[3]
  local out_meta_key = KEYS[4]
  local in_wm_key = KEYS[5]

  local now_ms = tonumber(ARGV[1])
  local inbound_at_ms = tonumber(ARGV[2])
  local gc_ttl_ms = tonumber(ARGV[3])
  local max_wm_ids = tonumber(ARGV[4])

  local cb = redis.call("HMGET", cb_key, "tier", "cooldown_until_ms", "last_inbound_at_ms")
  local prev_tier = tonumber(cb[1]) or 0
  local prev_cooldown = tonumber(cb[2]) or 0
  local prev_inbound = tonumber(cb[3]) or 0

  if inbound_at_ms > 0 and prev_inbound > 0 and inbound_at_ms < prev_inbound then
    return {0, 0, "stale_inbound"}
  end

  local effective_inbound = inbound_at_ms
  if effective_inbound <= 0 then
    effective_inbound = math.max(prev_inbound, now_ms)
  end

  if prev_inbound > 0 and effective_inbound == prev_inbound then
    if #ARGV >= 5 then
      local all_seen = true
      for i = 5, #ARGV do
        if redis.call("SISMEMBER", in_wm_key, ARGV[i]) == 0 then
          all_seen = false
          break
        end
      end
      if all_seen then
        return {0, 0, "duplicate"}
      end
      local cur_card = tonumber(redis.call("SCARD", in_wm_key)) or 0
      for i = 5, #ARGV do
        if cur_card < max_wm_ids then
          cur_card = cur_card + redis.call("SADD", in_wm_key, ARGV[i])
        end
      end
      redis.call("PEXPIRE", in_wm_key, gc_ttl_ms)
    end
  else
    redis.call("DEL", in_wm_key)
    if #ARGV >= 5 then
      for i = 5, #ARGV do
        redis.call("SADD", in_wm_key, ARGV[i])
      end
      redis.call("PEXPIRE", in_wm_key, gc_ttl_ms)
    end
  end

  redis.call("HSET", cb_key,
    "tier", 0,
    "opened_at_ms", 0,
    "cooldown_until_ms", 0,
    "last_failure_code", "",
    "last_inbound_at_ms", effective_inbound
  )
  redis.call("PEXPIRE", cb_key, gc_ttl_ms)
  redis.call("DEL", fail_key, out_key, out_meta_key)

  local was_paused = 0
  if prev_cooldown > now_ms then
    was_paused = 1
  end
  return {was_paused, prev_tier, "reset"}
  """

  @check_send_script """
  local cb_key = KEYS[1]
  local out_key = KEYS[2]
  local out_meta_key = KEYS[3]

  local now_ms = tonumber(ARGV[1])
  local window_ms = tonumber(ARGV[2])
  local limit = tonumber(ARGV[3])

  local cb = redis.call("HMGET", cb_key, "cooldown_until_ms", "tier", "last_failure_code")
  local cooldown_until = tonumber(cb[1]) or 0
  if cooldown_until > now_ms then
    local tier = tonumber(cb[2]) or 1
    local code = cb[3] or ""
    return {0, "paused", cooldown_until - now_ms, tier, code}
  end

  local cutoff = now_ms - window_ms
  local expired = redis.call("ZRANGEBYSCORE", out_key, "-inf", cutoff)
  if #expired > 0 then
    redis.call("ZREMRANGEBYSCORE", out_key, "-inf", cutoff)
    for i = 1, #expired, 100 do
      redis.call("HDEL", out_meta_key, unpack(expired, i, math.min(i + 99, #expired)))
    end
  end

  local count = tonumber(redis.call("ZCARD", out_key)) or 0
  if count >= limit then
    local oldest_pair = redis.call("ZRANGE", out_key, 0, 0, "WITHSCORES")
    local oldest = tonumber(oldest_pair[2]) or now_ms
    local retry_ms = math.max(1, oldest + window_ms - now_ms)
    return {0, "rate_limited", retry_ms, count, ""}
  end

  return {1, "ok", 0, count, ""}
  """

  @admit_send_script """
  local cb_key = KEYS[1]
  local out_key = KEYS[2]
  local out_meta_key = KEYS[3]

  local now_ms = tonumber(ARGV[1])
  local window_ms = tonumber(ARGV[2])
  local limit = tonumber(ARGV[3])
  local member = ARGV[4]
  local owner_token = ARGV[5]
  local out_gc_ttl_ms = tonumber(ARGV[6])

  local cb = redis.call("HMGET", cb_key, "cooldown_until_ms", "tier", "last_failure_code")
  local cooldown_until = tonumber(cb[1]) or 0
  if cooldown_until > now_ms then
    local tier = tonumber(cb[2]) or 1
    local code = cb[3] or ""
    return {0, "paused", cooldown_until - now_ms, tier, code}
  end

  local cutoff = now_ms - window_ms
  local expired = redis.call("ZRANGEBYSCORE", out_key, "-inf", cutoff)
  if #expired > 0 then
    redis.call("ZREMRANGEBYSCORE", out_key, "-inf", cutoff)
    for i = 1, #expired, 100 do
      redis.call("HDEL", out_meta_key, unpack(expired, i, math.min(i + 99, #expired)))
    end
  end

  if member ~= "" and redis.call("ZSCORE", out_key, member) then
    redis.call("HSET", out_meta_key, member, "shared")
    redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
    local count = tonumber(redis.call("ZCARD", out_key)) or 0
    return {1, "existing", 0, count, ""}
  end

  local count = tonumber(redis.call("ZCARD", out_key)) or 0
  if count >= limit then
    local oldest_pair = redis.call("ZRANGE", out_key, 0, 0, "WITHSCORES")
    local oldest = tonumber(oldest_pair[2]) or now_ms
    local retry_ms = math.max(1, oldest + window_ms - now_ms)
    return {0, "rate_limited", retry_ms, count, ""}
  end

  redis.call("ZADD", out_key, now_ms, member)
  redis.call("HSET", out_meta_key, member, owner_token)
  redis.call("PEXPIRE", out_key, out_gc_ttl_ms)
  redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
  return {1, "admitted", 0, count + 1, owner_token}
  """

  @revalidate_send_script """
  local cb_key = KEYS[1]
  local out_key = KEYS[2]
  local out_meta_key = KEYS[3]

  local now_ms = tonumber(ARGV[1])
  local window_ms = tonumber(ARGV[2])
  local limit = tonumber(ARGV[3])
  local old_member = ARGV[4]
  local old_owner = ARGV[5]
  local target_member = ARGV[6]
  local new_owner = ARGV[7]
  local out_gc_ttl_ms = tonumber(ARGV[8])

  local cb = redis.call("HMGET", cb_key, "cooldown_until_ms", "tier", "last_failure_code")
  local cooldown_until = tonumber(cb[1]) or 0
  if cooldown_until > now_ms then
    if old_member ~= "" and old_owner ~= "" and old_owner ~= "existing" then
      if redis.call("HGET", out_meta_key, old_member) == old_owner then
        redis.call("ZREM", out_key, old_member)
        redis.call("HDEL", out_meta_key, old_member)
      end
    end
    local tier = tonumber(cb[2]) or 1
    local code = cb[3] or ""
    return {0, "paused", cooldown_until - now_ms, tier, code}
  end

  local cutoff = now_ms - window_ms
  local expired = redis.call("ZRANGEBYSCORE", out_key, "-inf", cutoff)
  if #expired > 0 then
    redis.call("ZREMRANGEBYSCORE", out_key, "-inf", cutoff)
    for i = 1, #expired, 100 do
      redis.call("HDEL", out_meta_key, unpack(expired, i, math.min(i + 99, #expired)))
    end
  end

  if old_member ~= "" and old_owner ~= "" then
    local old_score = redis.call("ZSCORE", out_key, old_member)
    local cur_meta = redis.call("HGET", out_meta_key, old_member)

    if old_owner ~= "existing" then
      if target_member == old_member then
        if old_score and cur_meta == old_owner then
          local count = tonumber(redis.call("ZCARD", out_key)) or 0
          return {1, "admitted", 0, count, old_owner}
        elseif old_score and cur_meta == "shared" then
          local count = tonumber(redis.call("ZCARD", out_key)) or 0
          return {1, "existing", 0, count, ""}
        end
      else
        if redis.call("ZSCORE", out_key, target_member) then
          if old_score and cur_meta == old_owner then
            redis.call("ZREM", out_key, old_member)
            redis.call("HDEL", out_meta_key, old_member)
          end
          redis.call("HSET", out_meta_key, target_member, "shared")
          redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
          local count = tonumber(redis.call("ZCARD", out_key)) or 0
          return {1, "existing", 0, count, ""}
        elseif old_score and cur_meta == old_owner then
          redis.call("ZREM", out_key, old_member)
          redis.call("HDEL", out_meta_key, old_member)
          redis.call("ZADD", out_key, old_score, target_member)
          redis.call("HSET", out_meta_key, target_member, new_owner)
          redis.call("PEXPIRE", out_key, out_gc_ttl_ms)
          redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
          local count = tonumber(redis.call("ZCARD", out_key)) or 0
          return {1, "admitted", 0, count, new_owner}
        elseif old_score and cur_meta == "shared" then
          redis.call("ZREM", out_key, old_member)
          redis.call("HDEL", out_meta_key, old_member)
          redis.call("ZADD", out_key, old_score, target_member)
          redis.call("HSET", out_meta_key, target_member, "shared")
          redis.call("PEXPIRE", out_key, out_gc_ttl_ms)
          redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
          local count = tonumber(redis.call("ZCARD", out_key)) or 0
          return {1, "existing", 0, count, ""}
        end
      end
    else
      if target_member == old_member then
        if old_score then
          redis.call("HSET", out_meta_key, old_member, "shared")
          redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
          local count = tonumber(redis.call("ZCARD", out_key)) or 0
          return {1, "existing", 0, count, ""}
        end
      else
        if redis.call("ZSCORE", out_key, target_member) then
          redis.call("HSET", out_meta_key, target_member, "shared")
          redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
          local count = tonumber(redis.call("ZCARD", out_key)) or 0
          return {1, "existing", 0, count, ""}
        elseif old_score then
          redis.call("ZREM", out_key, old_member)
          redis.call("HDEL", out_meta_key, old_member)
          redis.call("ZADD", out_key, old_score, target_member)
          redis.call("HSET", out_meta_key, target_member, "shared")
          redis.call("PEXPIRE", out_key, out_gc_ttl_ms)
          redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
          local count = tonumber(redis.call("ZCARD", out_key)) or 0
          return {1, "existing", 0, count, ""}
        end
      end
    end
  end

  if target_member ~= "" and redis.call("ZSCORE", out_key, target_member) then
    redis.call("HSET", out_meta_key, target_member, "shared")
    redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
    local count = tonumber(redis.call("ZCARD", out_key)) or 0
    return {1, "existing", 0, count, ""}
  end

  local count = tonumber(redis.call("ZCARD", out_key)) or 0
  if count >= limit then
    local oldest_pair = redis.call("ZRANGE", out_key, 0, 0, "WITHSCORES")
    local oldest = tonumber(oldest_pair[2]) or now_ms
    local retry_ms = math.max(1, oldest + window_ms - now_ms)
    return {0, "rate_limited", retry_ms, count, ""}
  end

  redis.call("ZADD", out_key, now_ms, target_member)
  redis.call("HSET", out_meta_key, target_member, new_owner)
  redis.call("PEXPIRE", out_key, out_gc_ttl_ms)
  redis.call("PEXPIRE", out_meta_key, out_gc_ttl_ms)
  return {1, "admitted", 0, count + 1, new_owner}
  """

  @release_send_script """
  local out_key = KEYS[1]
  local out_meta_key = KEYS[2]

  local member = ARGV[1]
  local owner_token = ARGV[2]

  if redis.call("HGET", out_meta_key, member) == owner_token then
    redis.call("ZREM", out_key, member)
    redis.call("HDEL", out_meta_key, member)
    return 1
  end
  return 0
  """

  @doc "True when `code` is a known Photon delivery, throttling, or blocking failure code."
  def delivery_failure_code?(code) when is_binary(code),
    do: MapSet.member?(@delivery_failure_codes, String.trim(code))

  def delivery_failure_code?(_code), do: false

  @doc "True when a parsed Photon `message.failed` summary represents an eligible delivery or throttling failure."
  def delivery_failure?(info) when is_map(info) do
    type = info[:content_type]
    space_id = info[:space_id]
    message_id = info[:message_id]
    created_at_ms = info[:created_at_ms]
    status = info[:failure_status]
    code = info[:failure_code]

    nonblank_binary?(space_id) and
      nonblank_binary?(message_id) and
      is_integer(created_at_ms) and created_at_ms > 0 and
      not (is_binary(type) and MapSet.member?(@auxiliary_content_types, type)) and
      ((is_integer(status) and (status in 500..599 or status == 429)) or
         delivery_failure_code?(code))
  end

  def delivery_failure?(_info), do: false

  @doc """
  Records a verified Photon `message.failed` event for its Space.
  Non-delivery, auxiliary, unidentifiable, or untimestamped events are ignored.
  """
  def record_failure(info) when is_map(info) do
    if delivery_failure?(info) do
      space_id = info[:space_id]

      with conn when not is_nil(conn) <- redis_conn(),
           {:ok, keys} <- space_keys(space_id) do
        cfg = policy()
        now_ms = SystemsClock.system_time(:millisecond)
        msg_key = hash_required(info[:message_id])
        msg_created_ms = info[:created_at_ms]
        [tier1_ms, tier2_ms, tier3_ms] = cfg.cooldown_tiers_ms
        failure_code = normalize_known_code(info[:failure_code])

        case run_redis(
               conn,
               [
                 "EVAL",
                 @record_failure_script,
                 "4",
                 keys.cb,
                 keys.fails,
                 keys.seen,
                 keys.in_wm,
                 Integer.to_string(now_ms),
                 msg_key,
                 Integer.to_string(msg_created_ms),
                 Integer.to_string(cfg.failure_threshold),
                 Integer.to_string(tier1_ms),
                 Integer.to_string(tier2_ms),
                 Integer.to_string(tier3_ms),
                 Integer.to_string(cfg.failure_window_ms),
                 Integer.to_string(cfg.escalation_window_ms),
                 Integer.to_string(cfg.gc_ttl_ms),
                 failure_code,
                 Integer.to_string(@seen_cap)
               ],
               cfg.redis_timeout_ms,
               "record_failure"
             ) do
          {:ok, ["opened", tier, _count, cooldown_ms]} ->
            retry_after_seconds = ceil_seconds(cooldown_ms)

            Logger.warning("imessage_photon_delivery_paused",
              cooldown_tier: tier,
              retry_after_seconds: retry_after_seconds,
              failure_code: blank_to_nil(failure_code)
            )

            {:opened, tier, retry_after_seconds}

          {:ok, ["recorded", _tier, count, _rem]} ->
            {:recorded, count}

          {:ok, ["duplicate", _tier, _count, _rem]} ->
            {:ignored, :duplicate}

          {:ok, ["stale_message", _tier, _count, _rem]} ->
            {:ignored, :stale_message}

          {:ok, ["stale_before_inbound", _tier, _count, _rem]} ->
            {:ignored, :stale_before_inbound}

          {:ok, ["already_open", _tier, _count, _rem]} ->
            {:ignored, :already_open}

          {:ok, ["stale_before_cooldown", _tier, _count, _rem]} ->
            {:ignored, :stale_before_cooldown}

          {:ok, _other} ->
            :ok

          :error ->
            :ok
        end
      else
        _ -> :ok
      end
    else
      :ok
    end
  end

  def record_failure(_info), do: :ok

  @doc """
  Resets delivery cooldown and unanswered outbound count for `space_id` after a
  new verified non-self inbound message.

  Options:
  - `:inbound_ids` — list of underlying Photon message IDs for idempotent
    deduplication across single messages and merged bursts.
  - `:inbound_id` — single message ID shorthand (merged with `:inbound_ids`).
  - `:created_at_ms` — Photon creation timestamp in Unix milliseconds.
  - `:unanswered_only` — when `true` (e.g. SMS inbound), clears only the
    unanswered outbound rate-limit window without resetting the delivery
    failure circuit breaker or inbound watermark.
  - `:redis` — optional Redix connection override (primarily for tests).
  """
  def record_inbound(space_id, opts \\ [])

  def record_inbound(space_id, opts)
      when is_binary(space_id) and space_id != "" and is_list(opts) do
    with conn when not is_nil(conn) <- redis_conn(opts),
         {:ok, keys} <- space_keys(space_id) do
      cfg = policy()

      if Keyword.get(opts, :unanswered_only, false) == true do
        _ =
          run_redis(
            conn,
            ["DEL", keys.out, keys.out_meta],
            cfg.redis_timeout_ms,
            "record_inbound_unanswered_only"
          )

        :ok
      else
        now_ms = SystemsClock.system_time(:millisecond)
        inbound_keys = normalize_inbound_keys(opts)

        inbound_at_ms =
          case Keyword.get(opts, :created_at_ms) do
            ms when is_integer(ms) and ms > 0 -> ms
            _ -> 0
          end

        command =
          [
            "EVAL",
            @record_inbound_script,
            "5",
            keys.cb,
            keys.fails,
            keys.out,
            keys.out_meta,
            keys.in_wm,
            Integer.to_string(now_ms),
            Integer.to_string(inbound_at_ms),
            Integer.to_string(cfg.gc_ttl_ms),
            Integer.to_string(@max_watermark_ids)
          ] ++ inbound_keys

        case run_redis(conn, command, cfg.redis_timeout_ms, "record_inbound") do
          {:ok, [1, prev_tier, "reset"]} ->
            Logger.info("imessage_photon_delivery_guard_reset",
              previous_tier: prev_tier
            )

            :ok

          _ ->
            :ok
        end
      end
    else
      _ -> :ok
    end
  end

  def record_inbound(_space_id, _opts), do: :ok

  @doc """
  Read-only check of whether outbound sends to `space_id` are currently allowed.
  Returns `:ok` or a structured `{:error, map}` when the Space is paused or rate-limited.
  """
  def check_send(space_id, opts \\ [])

  def check_send(space_id, opts) when is_binary(space_id) and space_id != "" and is_list(opts) do
    with conn when not is_nil(conn) <- redis_conn(opts),
         {:ok, keys} <- space_keys(space_id) do
      cfg = policy()
      now_ms = SystemsClock.system_time(:millisecond)

      case run_redis(
             conn,
             [
               "EVAL",
               @check_send_script,
               "3",
               keys.cb,
               keys.out,
               keys.out_meta,
               Integer.to_string(now_ms),
               Integer.to_string(cfg.unanswered_window_ms),
               Integer.to_string(cfg.unanswered_limit)
             ],
             cfg.redis_timeout_ms,
             "check_send"
           ) do
        {:ok, [1, "ok", _retry_ms, _count, _code]} ->
          :ok

        {:ok, [0, reason, _retry_ms, _count, _code] = reply}
        when reason in ["paused", "rate_limited"] ->
          evaluate_denied_reply(reply, cfg)

        {:ok, _other} ->
          :ok

        :error ->
          :ok
      end
    else
      _ -> :ok
    end
  end

  def check_send(_space_id, _opts), do: :ok

  @doc """
  Atomically checks the delivery circuit breaker and unanswered outbound cap for
  `space_id` and reserves an outbound slot for `member_id`.

  Returns:
  - `{:ok, {:admitted, member, owner_token}}` when a new slot was reserved
    (caller should call `release_send/3` if the send fails before dispatch or
    receives a definite `not_sent` rejection).
  - `{:ok, {:existing, member}}` when `member_id` already occupies a slot (e.g.
    retrying an ambiguous send with its original `resend_token` key; marks the
    slot shared so no concurrent refusal can delete it).
  - `{:ok, :bypassed}` when Redis is unconfigured or unavailable (fail-open).
  - `{:error, map}` when paused or rate-limited.
  """
  def admit_send(space_id, member_id \\ nil, opts \\ [])

  def admit_send(space_id, member_id, opts)
      when is_binary(space_id) and space_id != "" and is_list(opts) do
    with conn when not is_nil(conn) <- redis_conn(opts),
         {:ok, keys} <- space_keys(space_id) do
      cfg = policy()
      now_ms = SystemsClock.system_time(:millisecond)
      member = normalize_member_id(member_id)
      owner_token = new_owner_token()

      case run_redis(
             conn,
             [
               "EVAL",
               @admit_send_script,
               "3",
               keys.cb,
               keys.out,
               keys.out_meta,
               Integer.to_string(now_ms),
               Integer.to_string(cfg.unanswered_window_ms),
               Integer.to_string(cfg.unanswered_limit),
               member,
               owner_token,
               Integer.to_string(cfg.out_gc_ttl_ms)
             ],
             cfg.redis_timeout_ms,
             "admit_send"
           ) do
        {:ok, [1, "admitted", _retry_ms, _count, token]} ->
          {:ok, {:admitted, member, token}}

        {:ok, [1, "existing", _retry_ms, _count, _token]} ->
          {:ok, {:existing, member}}

        {:ok, reply} ->
          evaluate_denied_reply(reply, cfg)

        :error ->
          {:ok, :bypassed}
      end
    else
      _ -> {:ok, :bypassed}
    end
  end

  def admit_send(_space_id, _member_id, _opts), do: {:ok, :bypassed}

  @doc """
  Atomically revalidates a prior reservation before dispatch (e.g. after an
  attachment upload or when downgrading an unsupported reply to a plain send
  with `target_member_id`).

  - Rejects with `imessage_delivery_paused` (releasing our unshared prior slot)
    if the Space paused in the meantime.
  - Preserves a single charge when the prior slot is still live (rekeying it
    atomically when `target_member_id` differs).
  - Re-acquires against the current cap if an inbound reset or window expiry
    removed the prior slot.
  """
  def revalidate_send(space_id, reservation, target_member_id, opts \\ [])

  def revalidate_send(space_id, reservation, target_member_id, opts)
      when is_binary(space_id) and space_id != "" and is_list(opts) do
    with conn when not is_nil(conn) <- redis_conn(opts),
         {:ok, keys} <- space_keys(space_id) do
      cfg = policy()
      now_ms = SystemsClock.system_time(:millisecond)
      target_member = normalize_member_id(target_member_id)
      new_owner = new_owner_token()

      {old_member, old_owner} =
        case reservation do
          {:admitted, member, owner} when is_binary(member) and is_binary(owner) ->
            {member, owner}

          {:existing, member} when is_binary(member) ->
            {member, "existing"}

          _ ->
            {"", ""}
        end

      case run_redis(
             conn,
             [
               "EVAL",
               @revalidate_send_script,
               "3",
               keys.cb,
               keys.out,
               keys.out_meta,
               Integer.to_string(now_ms),
               Integer.to_string(cfg.unanswered_window_ms),
               Integer.to_string(cfg.unanswered_limit),
               old_member,
               old_owner,
               target_member,
               new_owner,
               Integer.to_string(cfg.out_gc_ttl_ms)
             ],
             cfg.redis_timeout_ms,
             "revalidate_send"
           ) do
        {:ok, [1, "admitted", _retry_ms, _count, token]} ->
          {:ok, {:admitted, target_member, token}}

        {:ok, [1, "existing", _retry_ms, _count, _token]} ->
          {:ok, {:existing, target_member}}

        {:ok, reply} ->
          evaluate_denied_reply(reply, cfg)

        :error ->
          {:ok, :bypassed}
      end
    else
      _ -> {:ok, :bypassed}
    end
  end

  def revalidate_send(_space_id, _reservation, _target_member_id, _opts), do: {:ok, :bypassed}

  @doc """
  Releases an unshared newly admitted outbound slot after a pre-dispatch
  failure or definite `not_sent` rejection. No-op when another caller joined
  the key, the slot was replaced after an inbound reset, or for `{:existing, _}`
  / `:bypassed` tokens.
  """
  def release_send(space_id, reservation, opts \\ [])

  def release_send(space_id, {:admitted, member, owner_token}, opts)
      when is_binary(space_id) and space_id != "" and is_binary(member) and member != "" and
             is_binary(owner_token) and owner_token != "" and is_list(opts) do
    with conn when not is_nil(conn) <- redis_conn(opts),
         {:ok, keys} <- space_keys(space_id) do
      _ =
        run_redis(
          conn,
          ["EVAL", @release_send_script, "2", keys.out, keys.out_meta, member, owner_token],
          policy().redis_timeout_ms,
          "release_send"
        )

      :ok
    else
      _ -> :ok
    end
  end

  def release_send(_space_id, _reservation, _opts), do: :ok

  @doc "Deletes all guard keys for `space_id` under the current Photon project."
  def reset(space_id, opts \\ [])

  def reset(space_id, opts) when is_binary(space_id) and space_id != "" and is_list(opts) do
    with conn when not is_nil(conn) <- redis_conn(opts),
         {:ok, keys} <- space_keys(space_id) do
      _ =
        run_redis(
          conn,
          ["DEL", keys.cb, keys.fails, keys.seen, keys.in_wm, keys.out, keys.out_meta],
          policy().redis_timeout_ms,
          "reset"
        )

      :ok
    else
      _ -> :ok
    end
  end

  def reset(_space_id, _opts), do: :ok

  defp evaluate_denied_reply([0, "paused", retry_ms, tier, failure_code], _cfg) do
    retry_after_seconds = ceil_seconds(retry_ms)
    safe_code = blank_to_nil(normalize_known_code(failure_code))

    Logger.warning("imessage_photon_send_guarded",
      reason: "delivery_paused",
      cooldown_tier: tier,
      retry_after_seconds: retry_after_seconds,
      failure_code: safe_code
    )

    code_suffix =
      case safe_code do
        nil -> ""
        code -> " (#{code})"
      end

    {:error,
     %{
       "code" => "imessage_delivery_paused",
       "delivery_status" => "not_sent",
       "retryable" => false,
       "retry_after_seconds" => retry_after_seconds,
       "cooldown_tier" => tier,
       "message" =>
         "iMessage delivery to this chat is temporarily paused for about #{format_wait(retry_after_seconds)} " <>
           "after repeated delivery failures#{code_suffix}. Nothing was sent. " <>
           "Do not retry this send or split it into multiple messages. " <>
           "Sending resumes automatically after the cooldown or as soon as the person sends a new iMessage. " <>
           "End this turn now with end_turn and outcome=blocked using a private reason."
     }}
  end

  defp evaluate_denied_reply([0, "rate_limited", retry_ms, _count, _code], cfg) do
    retry_after_seconds = ceil_seconds(retry_ms)

    Logger.warning("imessage_photon_send_guarded",
      reason: "outbound_rate_limited",
      unanswered_limit: cfg.unanswered_limit,
      retry_after_seconds: retry_after_seconds
    )

    {:error,
     %{
       "code" => "imessage_outbound_rate_limited",
       "delivery_status" => "not_sent",
       "retryable" => false,
       "retry_after_seconds" => retry_after_seconds,
       "unanswered_limit" => cfg.unanswered_limit,
       "message" =>
         "iMessage outbound sending to this chat is temporarily paused for about #{format_wait(retry_after_seconds)} " <>
           "after #{cfg.unanswered_limit} unanswered outbound messages within #{format_window(cfg.unanswered_window_ms)}. " <>
           "Nothing was sent. Do not retry this send or split it into multiple messages. " <>
           "Sending resumes automatically once the window clears or as soon as the person replies on iMessage. " <>
           "End this turn now with end_turn and outcome=blocked using a private reason."
     }}
  end

  defp evaluate_denied_reply(_other, _cfg), do: {:ok, :bypassed}

  defp policy do
    configured = SystemsRuntime.get_env(:salix_im, :imessage_photon_guard, [])
    configured = if is_list(configured), do: configured, else: []

    failure_threshold =
      positive_int(Keyword.get(configured, :failure_threshold), @default_failure_threshold)

    failure_window_ms =
      positive_int(Keyword.get(configured, :failure_window_ms), @default_failure_window_ms)

    cooldown_tiers_ms = normalize_tiers(Keyword.get(configured, :cooldown_tiers_ms))

    escalation_window_ms =
      positive_int(Keyword.get(configured, :escalation_window_ms), @default_escalation_window_ms)

    unanswered_limit =
      positive_int(Keyword.get(configured, :unanswered_limit), @default_unanswered_limit)

    unanswered_window_ms =
      positive_int(Keyword.get(configured, :unanswered_window_ms), @default_unanswered_window_ms)

    redis_timeout_ms =
      positive_int(Keyword.get(configured, :redis_timeout_ms), @default_redis_timeout_ms)

    max_cooldown_ms = Enum.max(cooldown_tiers_ms)

    gc_ttl_ms =
      max(@min_gc_ttl_ms, max(failure_window_ms, max_cooldown_ms + escalation_window_ms))

    out_gc_ttl_ms = max(@min_gc_ttl_ms, unanswered_window_ms + 60_000)

    %{
      failure_threshold: failure_threshold,
      failure_window_ms: failure_window_ms,
      cooldown_tiers_ms: cooldown_tiers_ms,
      escalation_window_ms: escalation_window_ms,
      unanswered_limit: unanswered_limit,
      unanswered_window_ms: unanswered_window_ms,
      redis_timeout_ms: redis_timeout_ms,
      gc_ttl_ms: gc_ttl_ms,
      out_gc_ttl_ms: out_gc_ttl_ms
    }
  end

  defp normalize_tiers([t1, t2, t3])
       when is_integer(t1) and t1 > 0 and is_integer(t2) and t2 > 0 and is_integer(t3) and t3 > 0,
       do: [t1, t2, t3]

  defp normalize_tiers(_other), do: @default_cooldown_tiers_ms

  defp positive_int(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_int(_value, default), do: default

  defp space_keys(space_id) do
    project =
      case PhotonIMessage.project_id() do
        id when is_binary(id) and id != "" -> id
        _ -> "default"
      end

    scope =
      :crypto.hash(:sha256, project <> "\0" <> space_id)
      |> Base.encode16(case: :lower)

    base = "#{@key_prefix}:{#{scope}}"

    {:ok,
     %{
       cb: "#{base}:cb",
       fails: "#{base}:fails",
       seen: "#{base}:seen",
       in_wm: "#{base}:in_wm",
       out: "#{base}:out",
       out_meta: "#{base}:out_meta"
     }}
  end

  defp redis_conn(opts \\ []) do
    conn =
      case Keyword.fetch(opts, :redis) do
        {:ok, override} -> override
        :error -> SystemsRuntime.get_env(:salix_im, :photon_delivery_guard_redis)
      end

    case conn do
      pid when is_pid(pid) ->
        if Process.alive?(pid), do: pid, else: nil

      name when is_atom(name) and not is_nil(name) ->
        if SystemsRuntime.Proc.whereis(name), do: name, else: nil

      _ ->
        nil
    end
  end

  defp normalize_member_id(member_id) when is_binary(member_id) and member_id != "", do: member_id

  defp normalize_member_id(_member_id),
    do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)

  defp new_owner_token do
    "own:" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)
  end

  defp normalize_inbound_keys(opts) do
    from_list =
      case Keyword.get(opts, :inbound_ids) do
        ids when is_list(ids) -> ids
        _ -> []
      end

    from_single =
      case Keyword.get(opts, :inbound_id) do
        id when is_binary(id) -> [id]
        _ -> []
      end

    (from_list ++ from_single)
    |> Enum.map(&hash_optional/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reverse()
    |> Enum.uniq()
    |> Enum.take(@max_watermark_ids)
    |> Enum.reverse()
  end

  defp run_redis(conn, command, timeout_ms, op) do
    case Redix.command(conn, command, timeout: timeout_ms) do
      {:ok, reply} ->
        {:ok, reply}

      {:error, reason} ->
        Logger.warning("imessage_photon_delivery_guard_redis_error",
          op: op,
          error_class: redis_error_class(reason)
        )

        :error
    end
  rescue
    exception ->
      Logger.warning("imessage_photon_delivery_guard_redis_error",
        op: op,
        error_class: exception.__struct__
      )

      :error
  catch
    :exit, reason ->
      Logger.warning("imessage_photon_delivery_guard_redis_error",
        op: op,
        error_class: exit_error_class(reason)
      )

      :error
  end

  defp redis_error_class(%{__struct__: Redix.ConnectionError, reason: :timeout}), do: :timeout
  defp redis_error_class(%{__struct__: Redix.ConnectionError}), do: :connection_error
  defp redis_error_class(%{__struct__: Redix.Error}), do: :redis_error
  defp redis_error_class(%{__struct__: struct}), do: struct
  defp redis_error_class(:timeout), do: :timeout
  defp redis_error_class(_other), do: :redis_error

  defp exit_error_class({:timeout, _}), do: :timeout
  defp exit_error_class({:noproc, _}), do: :noproc
  defp exit_error_class(_other), do: :exit

  defp nonblank_binary?(value) when is_binary(value), do: String.trim(value) != ""
  defp nonblank_binary?(_value), do: false

  defp hash_required(value) do
    :crypto.hash(:sha256, String.trim(value)) |> Base.encode16(case: :lower)
  end

  defp hash_optional(value) when is_binary(value) do
    case String.trim(value) do
      "" -> ""
      trimmed -> :crypto.hash(:sha256, trimmed) |> Base.encode16(case: :lower)
    end
  end

  defp hash_optional(_value), do: ""

  defp normalize_known_code(value) when is_binary(value) do
    trimmed = String.trim(value)
    if MapSet.member?(@known_failure_codes, trimmed), do: trimmed, else: ""
  end

  defp normalize_known_code(_value), do: ""

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp ceil_seconds(ms) when is_integer(ms) and ms > 0, do: max(1, div(ms + 999, 1_000))
  defp ceil_seconds(_ms), do: 1

  defp format_wait(seconds) when seconds < 60 do
    if seconds == 1, do: "1 second", else: "#{seconds} seconds"
  end

  defp format_wait(seconds) when seconds < 3_600 do
    minutes = div(seconds + 59, 60)
    if minutes == 1, do: "1 minute", else: "#{minutes} minutes"
  end

  defp format_wait(seconds) do
    hours = div(seconds, 3_600)
    minutes = div(rem(seconds, 3_600) + 59, 60)

    cond do
      minutes == 60 ->
        "#{hours + 1} hours"

      minutes == 0 ->
        if hours == 1, do: "1 hour", else: "#{hours} hours"

      true ->
        "#{hours}h #{minutes}m"
    end
  end

  defp format_window(window_ms) do
    seconds = max(1, div(window_ms, 1_000))
    format_wait(seconds)
  end
end
