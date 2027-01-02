defmodule SalixIM.Provider.OperationRegistry do
  @moduledoc false

  # Home projection and sends to a product-bound personal chat are separate
  # surfaces. LINE has a personal send target and no Home projection.
  @channels [
    {"telegram",
     %{
       personal_send: {"telegram.send_message", :text},
       home: [
         text: ~w(telegram.remove_reply_keyboard),
         media: ~w(telegram.send_photo telegram.send_document)
       ]
     }},
    {"wechat",
     %{
       personal_send: {"wechat.reply_text", :text},
       home: [media: ~w(wechat.reply_image wechat.reply_file wechat.reply_video)]
     }},
    {"imessage",
     %{
       personal_send: {"imessage.send_message", :text},
       home: [media: ~w(imessage.send_image imessage.send_file)]
     }},
    {"line", %{personal_send: {"line.send_message", nil}}},
    {"slack",
     %{
       home: [
         text:
           ~w(slack.post_message slack.reply_message slack.post_channel_message slack.send_dm),
         media: ~w(slack.upload_file)
       ]
     }},
    {"feishu",
     %{
       home: [
         text: ~w(feishu.send_text feishu.reply_text),
         media: ~w(feishu.send_image feishu.send_file feishu.reply_file),
         text_with_path: ~w(feishu.send_message)
       ]
     }},
    {"signal", %{home: [text_with_path: ~w(signal.send_message)]}},
    {"discord", %{home: []}},
    {"lark", %{home: [text_with_path: ~w(lark.send_message)]}}
  ]

  @home_providers for {provider, %{home: _}} <- @channels, do: provider
  @personal_sends for {provider, %{personal_send: {operation, kind}}} <- @channels,
                      do: {provider, operation, kind}
  @home_sends Map.new(
                for(
                  {_provider, %{home: home}} <- @channels,
                  {kind, operations} <- home,
                  operation <- operations,
                  do: {operation, kind}
                ) ++
                  for(
                    {_provider, operation, kind} <- @personal_sends,
                    kind != nil,
                    do: {operation, kind}
                  )
              )
  @personal_providers Enum.map(@personal_sends, &elem(&1, 0))
  @personal_tools Map.new(@personal_sends, fn {provider, operation, _kind} ->
                    {provider, "im_api." <> operation}
                  end)

  def home_providers, do: @home_providers
  def home_send_kind(operation), do: Map.get(@home_sends, operation)
  def personal_providers, do: @personal_providers
  def personal_message_tool(provider), do: Map.get(@personal_tools, provider)

  @manual_keys [
    "name",
    "description",
    "required_scopes",
    "required_params",
    "parameters",
    "example_params",
    "safety",
    "input_schema",
    "connect_required",
    "task_payload_params",
    "loop_read"
  ]

  @compact_param SalixIM.Provider.LarkSuite.Message.compact_parameter()
  @slack_compact_param SalixIM.Provider.Slack.MessageRead.compact_parameter()

  @slack_search_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["query"],
    "properties" => %{
      "query" => %{
        "type" => "string",
        "minLength" => 1,
        "description" =>
          "Required search string. Case-insensitive. Whitespace-separated terms AND; OR combines AND-groups; -term / -\"phrase\" exclude. Quoted phrases are substrings. Modifiers: from:<@U…> / from:U…, in:C… / in:<#C…>, after:YYYY-MM-DD, before:YYYY-MM-DD, has:file. Wrap literal text containing \":\" in double quotes."
      },
      "count" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 50,
        "description" => "Optional page size, default 30, max 50. Alias: limit."
      },
      "limit" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 50,
        "description" =>
          "Alias for count (1–50, default 30). Do not pass a conflicting value with count."
      },
      "cursor" => %{
        "type" => "string",
        "description" =>
          "Pass next_cursor from the previous page unchanged. Omit on the first page."
      },
      "sort" => %{
        "type" => "string",
        "enum" => ["timestamp"],
        "description" => "Optional. Only timestamp is supported (default timestamp)."
      },
      "sort_dir" => %{
        "type" => "string",
        "enum" => ["asc", "desc"],
        "description" => "Optional asc or desc. Default desc."
      }
    }
  }

  @message_search_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "properties" => %{
      "query" => %{"type" => "string", "description" => "Query, 1–4096 UTF-8 bytes."},
      "mode" => %{"type" => "string", "enum" => ["keyword", "semantic", "hybrid"]},
      "count" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 20,
        "description" => "Optional result count, default 10, maximum 20. Alias: limit."
      },
      "limit" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 20,
        "description" =>
          "Alias for count (1–20, default 10). Do not pass a conflicting value with count."
      },
      "channel" => %{"type" => "string", "description" => "Optional channel ID filter."},
      "workspace" => %{"type" => "string", "description" => "Optional workspace ID filter."},
      "sender" => %{
        "type" => "string",
        "description" => "Optional opaque sender ID, such as a Slack user or bot ID."
      },
      "kind" => %{
        "type" => "string",
        "enum" => ~w(message_text image video_segment ocr_text asr_transcript document_text)
      },
      "oldest" => %{
        "type" => "string",
        "description" => "Inclusive Slack timestamp; defaults to the start of retained history."
      },
      "latest" => %{
        "type" => "string",
        "description" => "Exclusive Slack timestamp; defaults to now."
      },
      "cursor" => %{
        "type" => "string",
        "description" => "Continue with next_cursor alone; windows expire after 15 minutes."
      }
    },
    "oneOf" => [
      %{
        "description" => "start a new search with non-empty query (without cursor)",
        "required" => ["query"],
        "not" => %{"required" => ["cursor"]}
      },
      %{
        "description" =>
          "continue pagination with cursor alone (optional connect_id only; no query, limit/count, or filters)",
        "required" => ["cursor"],
        "not" => %{
          "anyOf" =>
            Enum.map(
              ~w(query mode count limit channel workspace sender kind oldest latest),
              &%{"required" => [&1]}
            )
        }
      }
    ]
  }

  @slack_operations [
    %{
      "name" => "slack.post_task_card",
      "method" => "chat.postMessage/chat.update",
      "safety" => "write",
      "description" =>
        "Publish one native Slack Task surface after im_api.internal.task.create. Tasks use task_card. The dedicated Conversation participant keeps the same surface synchronized with authoritative Task status and public progress.",
      "required_params" => ["conversation_id", "channel", "thread_ts"],
      "parameters" => %{
        "conversation_id" => "Task conversation_id returned by im_api.internal.task.create.",
        "channel" => "Slack channel ID from the source context.",
        "thread_ts" => "Slack source thread root timestamp."
      }
    },
    %{
      "name" => "slack.bind_thread_to_task",
      "method" => "im.slack.bind_thread_to_task",
      "safety" => "write",
      "description" =>
        "Explicitly hand one Slack thread to an existing Router-owned Task. Use this separately from Task creation only when the Router decides that future thread messages should enter that Task directly or when the user asks for the handover. The operation creates an ordinary Slack thread participant, posts its idempotent Task supervision link, and makes the binding durable; it does not create a Task or Task card.",
      "required_params" => ["conversation_id", "channel", "thread_ts"],
      "parameters" => %{
        "conversation_id" => "Existing Router-owned Task conversation_id.",
        "channel" => "Slack channel ID from the source context.",
        "thread_ts" => "Slack root thread timestamp from the source context."
      }
    },
    %{
      "name" => "slack.leave_thread",
      "method" => "im.slack.leave_thread",
      "safety" => "write",
      "description" =>
        "Stop following one Slack thread when people there ask you to (stop watching, 别跟了). Reply in the thread first, saying a mention brings you back, then call this as your last action there. Your reply then gets a small grey line saying you left. Unmentioned replies in the thread then stop reaching you; a mention, or a later reply of yours in the thread, makes you follow it again.",
      "required_params" => ["channel", "thread_ts"],
      "parameters" => %{
        "channel" => "Slack channel ID from the source context.",
        "thread_ts" => "Slack root thread timestamp from the source context.",
        "locale" =>
          "Language of the line saying you left: en or zh-CN, as people in the thread write."
      }
    },
    %{
      "name" => "slack.post_map_card",
      "method" => "chat.postMessage",
      "safety" => "write",
      "required_scopes" => ["chat:write"],
      "description" =>
        "Post a product-rendered compact map card. Pass semantic location data only; the Slack provider owns the Block Kit, localized labels, accessibility fallback, and duplicate-unfurl suppression. Never pass or generate blocks.",
      "required_params" => ["channel", "location", "latitude", "longitude"],
      "parameters" => %{
        "channel" => "Required Slack channel ID.",
        "location" => "Required human-readable place name.",
        "latitude" => "Required latitude from -90 to 90, as a number or numeric string.",
        "longitude" => "Required longitude from -180 to 180, as a number or numeric string.",
        "address" => "Optional street address.",
        "note" =>
          "Optional context line. It is truncated as needed so the complete map link remains visible.",
        "map_url" =>
          "Optional HTTPS map destination that must fit Slack's card-body limit. A Google Maps coordinate link is generated when omitted.",
        "image_url" =>
          "Optional HTTPS static map image. Omit when no trusted image URL is available.",
        "locale" => %{
          "type" => "string",
          "enum" => ["en", "zh-CN"],
          "description" =>
            "Optional card-label locale. Use zh-CN when the active conversation is Chinese; defaults to en."
        },
        "thread_ts" => "Optional parent thread timestamp."
      },
      "example_params" => %{
        "channel" => "C123",
        "location" => "Comma Shanghai office",
        "latitude" => "31.2304",
        "longitude" => "121.4737",
        "locale" => "zh-CN"
      }
    },
    %{
      "name" => "slack.post_stock_card",
      "method" => "chat.postMessage",
      "safety" => "write",
      "required_scopes" => ["chat:write"],
      "description" =>
        "Post a product-rendered compact stock quote with clear price hierarchy, key metrics, and an in-card sparkline. Pass normalized quote data only; the Slack provider owns the Block Kit, localized labels, accessibility fallback, and duplicate-unfurl suppression. Never pass or generate blocks.",
      "required_params" => ["channel", "symbol", "price", "currency"],
      "parameters" => %{
        "channel" => "Required Slack channel ID.",
        "symbol" => "Required ticker symbol.",
        "price" => "Required display price from the chosen market-data source.",
        "currency" => "Required ISO currency code such as USD or CNY.",
        "company_name" => "Optional company name.",
        "exchange" => "Optional exchange label such as NASDAQ or SSE.",
        "period" => "Optional quote period such as 1D, 5D, or 1M.",
        "change" => "Optional signed absolute change, for example +2.40.",
        "change_percent" =>
          "Optional numeric signed percentage from -100 to 100, without the percent sign.",
        "open" => "Optional numeric session open.",
        "high" => "Optional numeric session high.",
        "low" => "Optional numeric session low.",
        "volume" => "Optional non-negative numeric volume.",
        "price_history" => %{
          "type" => "array",
          "description" =>
            "Optional 1-20 point price trend. Each object requires a short label and numeric value.",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "label" => %{"type" => "string"},
              "value" => %{"type" => ["number", "string"]}
            },
            "required" => ["label", "value"]
          }
        },
        "market_status" => "Optional market status such as Open or Closed.",
        "as_of" => "Optional human-readable quote timestamp.",
        "source_url" => "Optional HTTPS quote source.",
        "locale" => %{
          "type" => "string",
          "enum" => ["en", "zh-CN"],
          "description" =>
            "Optional card-label locale. Use zh-CN when the active conversation is Chinese; defaults to en."
        },
        "thread_ts" => "Optional parent thread timestamp."
      },
      "example_params" => %{
        "channel" => "C123",
        "symbol" => "AAPL",
        "price" => "231.40",
        "currency" => "USD",
        "change" => "+2.40",
        "change_percent" => "+1.05",
        "locale" => "zh-CN"
      }
    },
    %{
      "name" => "slack.post_weather_card",
      "method" => "chat.postMessage",
      "safety" => "write",
      "required_scopes" => ["chat:write"],
      "description" =>
        "Post one product-rendered weather container with semantic condition emoji, current conditions, compact hourly trend, and daily forecast. Pass normalized weather data only; the Slack provider owns the Block Kit, localized labels, accessibility fallback, and duplicate-unfurl suppression. Never pass or generate blocks.",
      "required_params" => ["channel", "location", "condition", "temperature", "unit"],
      "parameters" => %{
        "channel" => "Required Slack channel ID.",
        "location" => "Required human-readable location.",
        "condition" => "Required concise condition such as Sunny or Light rain.",
        "temperature" => "Required current temperature without a unit suffix.",
        "unit" => %{
          "type" => "string",
          "enum" => ["C", "F"],
          "description" => "Required temperature unit."
        },
        "feels_like" => "Optional feels-like temperature without a unit suffix.",
        "high" => "Optional daily high without a unit suffix.",
        "low" => "Optional daily low without a unit suffix.",
        "precipitation_percent" => "Optional numeric precipitation probability from 0 to 100.",
        "humidity_percent" => "Optional numeric humidity from 0 to 100.",
        "hourly_forecast" => %{
          "type" => "array",
          "description" =>
            "Optional 1-20 point hourly trend. Each object requires time and numeric temperature.",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "time" => %{"type" => "string"},
              "temperature" => %{"type" => ["number", "string"]}
            },
            "required" => ["time", "temperature"]
          }
        },
        "daily_forecast" => %{
          "type" => "array",
          "description" =>
            "Optional 1-10 day forecast. Each object requires day, condition, numeric high, and numeric low.",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "day" => %{"type" => "string"},
              "condition" => %{"type" => "string"},
              "high" => %{"type" => ["number", "string"]},
              "low" => %{"type" => ["number", "string"]}
            },
            "required" => ["day", "condition", "high", "low"]
          }
        },
        "wind" => "Optional display wind, for example NE 12 km/h.",
        "as_of" => "Optional human-readable observation timestamp.",
        "forecast_url" => "Optional HTTPS forecast source.",
        "locale" => %{
          "type" => "string",
          "enum" => ["en", "zh-CN"],
          "description" =>
            "Optional card-label locale. Use zh-CN when the active conversation is Chinese; defaults to en."
        },
        "thread_ts" => "Optional parent thread timestamp."
      },
      "example_params" => %{
        "channel" => "C123",
        "location" => "Shanghai",
        "condition" => "Light rain",
        "temperature" => "27",
        "unit" => "C",
        "high" => "30",
        "low" => "24",
        "locale" => "zh-CN"
      }
    },
    %{
      "name" => "slack.post_channel_message",
      "task_payload_params" => ["text"],
      "method" => "chat.postMessage",
      "safety" => "write",
      "required_scopes" => ["chat:write"],
      "description" =>
        "Start a new Slack post only when clearly intended (text or view, plus optional question card). Otherwise use slack.reply_message. Never use this operation for an existing request or Task reply, or as a fallback when its source is unclear. Requires an explicit channel and rejects thread_ts. Prefer declarative view (with short notification text) for multi-item status/alert briefings, metric comparisons, tables, or structured multi-section summaries; use plain Markdown text for routine short notices or one-line replies. Never pass raw Block Kit JSON; reserve question strictly for blocking human decisions. Use dedicated operations for map, stock, and weather cards.",
      "required_params" => ["channel"],
      "parameters" => %{
        "channel" =>
          "Required Slack channel ID, for example C123. Use source context, user instruction, or slack.list_channels to choose it.",
        "text" =>
          "Standard Markdown (required when view is omitted; optional short notification summary when view is passed). Preserve the intended document structure. Use <@USER_ID> to address a resolved Slack user and <#CHANNEL_ID> to refer to a resolved Slack channel; plain @name text is not a mention. Lead with the conclusion and let the provider adapter own native presentation.",
        "view" => SalixIM.Provider.Slack.View.parameter(),
        "state" => SalixIM.Provider.Slack.View.state_parameter(),
        "question" => SalixIM.QuestionCard.parameter()
      }
    },
    %{
      "name" => "slack.reply_message",
      "task_payload_params" => ["text"],
      "method" => "chat.postMessage",
      "safety" => "write",
      "required_scopes" => ["chat:write"],
      "description" =>
        "Reply in the source request or Task Slack thread (text or view, plus optional question card). Always target the original source thread, not the latest unrelated thread. Requires explicit channel and thread_ts; recover missing source coordinates rather than posting to the channel. Prefer declarative view (with short notification text) for multi-item status/alert briefings, metric comparisons, tables, or structured multi-section summaries; use plain Markdown text for routine short notices or one-line replies. Never pass raw Block Kit JSON; reserve question strictly for blocking human decisions. Use dedicated operations for map, stock, and weather cards.",
      "required_params" => ["channel", "thread_ts"],
      "parameters" => %{
        "channel" =>
          "Required Slack channel ID, for example C123. Use source context, user instruction, or slack.list_channels to choose it.",
        "text" =>
          "Standard Markdown (required when view is omitted; optional short notification summary when view is passed). Preserve the intended document structure. Use <@USER_ID> to address a resolved Slack user and <#CHANNEL_ID> to refer to a resolved Slack channel; plain @name text is not a mention. Lead with the conclusion and let the provider adapter own native presentation.",
        "thread_ts" =>
          "Required original source thread timestamp (or source message_ts for a top-level request). For Task results use task_reply_source.thread_ts.",
        "view" => SalixIM.Provider.Slack.View.parameter(),
        "state" => SalixIM.Provider.Slack.View.state_parameter(),
        "question" => SalixIM.QuestionCard.parameter()
      }
    },
    %{
      "name" => "slack.send_dm",
      "method" => "conversations.open+chat.postMessage",
      "safety" => "write",
      "description" =>
        "Open or resume a Slack DM and send a message (supports declarative view or text). Prefer declarative view (with short notification text) for multi-item briefings, metric comparisons, tables, or structured summaries; use plain Markdown text for routine short notices. When the target is named by handle or display name instead of user ID, resolve it with slack.list_users, paginate with next_cursor when needed, and use the returned id; ask for clarification if the match remains ambiguous or absent. A DM channel ID is not a user ID. The message is refused, unsent, when user_id is not the recipient.",
      "required_params" => ["user_id", "recipient"],
      "parameters" => %{
        "user_id" =>
          "Required Slack user ID, for example U123. Use source context, an explicit <@U...> mention, or slack.list_users with query to resolve a named Slack user.",
        "recipient" =>
          "Required name, handle or email of the person you mean, for example Peng Xiao or pengxiao@example.com. It must match that user's Slack name, display name, real name or email, as a slack.list_users query would.",
        "text" =>
          "Standard Markdown message text (required when view is omitted; optional short notification summary when view is passed). Use <@USER_ID> to address a Slack user and <#CHANNEL_ID> to refer to a Slack channel.",
        "view" => SalixIM.Provider.Slack.View.parameter(),
        "state" => SalixIM.Provider.Slack.View.state_parameter()
      }
    },
    %{
      "name" => "slack.list_channels",
      "method" => "conversations.list",
      "safety" => "read",
      "description" =>
        "List one bounded page of channels visible to the connected Slack bot. For named-channel discovery, pass every non-empty next_cursor back as cursor with the same limit, types, and exclude_archived values until the target is found or next_cursor is absent or empty. A short or empty channels page is not exhaustion while next_cursor is non-empty; never infer completion from the row count. Channel rows include boolean is_member when Slack provides it; background Loops can only read non-archived channels where is_member is true.",
      "required_params" => [],
      "parameters" => %{
        "limit" =>
          "Optional per-page upper bound, default 100, max 200. Slack may return fewer channels, including none, while next_cursor is non-empty.",
        "cursor" =>
          "Optional Slack pagination cursor from next_cursor; preserve the same filters and limit across pages.",
        "types" =>
          "Optional comma-separated Slack conversation types. Defaults to public_channel,private_channel. With im or mpim, rows carry is_im or is_mpim, and each im row carries the DM peer's user ID as user, so do not call slack.list_channel_members to find a DM.",
        "exclude_archived" => "Optional boolean, default true."
      }
    },
    %{
      "name" => "slack.join_channel",
      "method" => "conversations.join",
      "safety" => "admin",
      "description" =>
        "Join the connected Slack bot to an explicit public channel. A validated channel_created event uses this operation to join its exact new public channel automatically. This operation cannot join private channels; a current private-channel member must invite the bot instead. Existing Slack installs must be reauthorized after the channels:join scope is added before this operation can succeed.",
      "required_params" => ["channel"],
      "parameters" => %{
        "channel" =>
          "Required public Slack channel ID, for example C123. Resolve a named channel with paginated slack.list_channels and do not call this operation for a private channel."
      },
      "example_params" => %{"channel" => "C123"}
    },
    %{
      "name" => "slack.create_channel",
      "method" => "conversations.create",
      "safety" => "admin",
      "required_scopes" => ["channels:manage", "groups:write"],
      "description" =>
        "Create a new Slack channel only on an explicit user request. Slack channel names are lowercase letters, numbers, hyphens, and underscores, at most 80 characters; a leading # and upper-case letters are normalized, anything else is rejected before the call. Public is the default; pass is_private=true for a private channel. The connected bot becomes a member of the new channel automatically, and Slack rejects a name that is already taken. To add people afterwards, call slack.invite_users with the returned channel ID. Existing Slack installs must be reauthorized after the groups:write scope is added before a private channel can be created.",
      "required_params" => ["name"],
      "parameters" => %{
        "name" =>
          "Required channel name, for example launch-room. Lowercase letters, numbers, hyphens, and underscores only, at most 80 characters.",
        "is_private" => "Optional boolean, default false. When true, creates a private channel."
      },
      "example_params" => %{"name" => "launch-room", "is_private" => false}
    },
    %{
      "name" => "slack.list_users",
      "method" => "users.list",
      "safety" => "read",
      "description" =>
        "List users visible to the connected Slack bot. Use query to resolve a named Slack person by id, handle, real name, display name, title, or email; follow next_cursor if the first page has no clear match. Results are bot-visible and paginated. Email is included when Slack returns it; the connected app must grant users:read.email, and existing installs must be reauthorized after that scope is added.",
      "required_params" => [],
      "parameters" => %{
        "query" =>
          "Optional case-insensitive local filter over returned id, name, real_name, display_name, title, and email. Use this when a named person needs a Slack user ID.",
        "limit" => "Optional max count, default 100, max 200.",
        "cursor" => "Optional Slack pagination cursor from next_cursor.",
        "include_deleted" => "Optional boolean, default false."
      }
    },
    %{
      "name" => "slack.get_user_info",
      "method" => "users.info",
      "safety" => "read",
      "description" =>
        "Resolve a Slack user ID from source context or user instruction to profile information. Email is included when Slack returns it; the connected app must grant users:read.email.",
      "required_params" => ["user_id"],
      "parameters" => %{
        "user_id" => "Required Slack user ID, for example U123."
      }
    },
    %{
      "name" => "slack.update_message",
      "method" => "chat.update",
      "safety" => "write",
      "description" =>
        "Update an existing Slack message from standard Markdown or an optional declarative view by channel and message timestamp.",
      "required_params" => ["channel", "ts"],
      "parameters" => %{
        "channel" => "Required Slack channel ID containing the message.",
        "ts" => "Required Slack message timestamp to update.",
        "text" =>
          "Replacement standard Markdown text (required when view is omitted; optional short notification summary when view is passed). Use <@USER_ID> to address a Slack user and <#CHANNEL_ID> to refer to a Slack channel.",
        "view" => SalixIM.Provider.Slack.View.parameter(),
        "state" => SalixIM.Provider.Slack.View.state_parameter()
      },
      "example_params" => %{
        "channel" => "C123",
        "ts" => "1710000000.000100",
        "text" => "updated message"
      }
    },
    %{
      "name" => "slack.delete_message",
      "method" => "chat.delete",
      "safety" => "destructive",
      "description" => "Delete a Slack message by channel and message timestamp.",
      "required_params" => ["channel", "ts"],
      "parameters" => %{
        "channel" => "Required Slack channel ID containing the message.",
        "ts" => "Required Slack message timestamp to delete."
      },
      "example_params" => %{"channel" => "C123", "ts" => "1710000000.000100"}
    },
    %{
      "name" => "slack.list_channel_members",
      "method" => "conversations.members",
      "safety" => "read",
      "description" => "List Slack user IDs in a channel.",
      "required_params" => ["channel"],
      "parameters" => %{
        "channel" => "Required Slack channel ID.",
        "limit" => "Optional max count, default 100, max 200.",
        "cursor" => "Optional Slack pagination cursor from next_cursor."
      },
      "example_params" => %{"channel" => "C123", "limit" => 100}
    },
    %{
      "name" => "slack.get_thread_replies",
      "method" => "conversations.replies",
      "safety" => "read",
      "loop_read" => true,
      "description" =>
        "conversations.replies: one page of one thread, oldest first. channel plus ts (the thread parent, or an unthreaded message — then only that message is returned). Continue by passing next_cursor back as cursor. oldest/latest/inclusive/limit match Slack; default limit 100, max 1000. before_ts is exclusive latest for the page before the current trigger (do not combine it with cursor, oldest, latest, or inclusive). Each human message's user field is an opaque Slack user ID, not a person's name. Before naming or attributing content to a person, call slack.get_user_info for every relevant ID. Never infer identity from message text, prior memory, or another user's profile. Files are metadata only; fetch bytes with slack.fetch_file. stale=true means this copy may lag a later edit. incomplete.reason=not_synced means older replies are not indexed yet, not that the thread is empty." <>
          " Returned messages still show what was said. Use their supported details without claiming that the history is complete." <>
          " If the request needs original material, fetch the returned file instead of treating its metadata as the material." <>
          " Do not ask the user to wait for synchronization when the returned messages or an available original file can answer the question." <>
          " Each message includes its exact permalink when available (for thread replies, pointing to that reply) and compact reactions when present.",
      "required_params" => ["channel", "ts"],
      "parameters" => %{
        "compact" => @slack_compact_param,
        "channel" =>
          "Required Slack channel ID. Use source channel_id for the current Slack thread.",
        "ts" =>
          "Required timestamp of the thread parent, or of an unthreaded message (then only that message is returned). Use source thread_ts for the current Slack thread.",
        "before_ts" =>
          "Optional exclusive upper bound for the first chronological page before this timestamp. Use source message_ts for messages before the current trigger. Continue a partial result with next_cursor. Cannot be combined with cursor, oldest, latest, or inclusive.",
        "root_already_preloaded" =>
          "Optional boolean after a successful automatic preload that explicitly included the root. When true, omits only the exact root ts from this result. Leave false or omit after an unavailable preload.",
        "oldest" => "Optional oldest reply timestamp.",
        "latest" => "Optional latest reply timestamp.",
        "inclusive" => "Optional boolean for oldest/latest bounds.",
        "limit" => "Optional reply count, default 100, max 1000.",
        "cursor" =>
          "Pass next_cursor from the previous page unchanged. Reuse the same time bounds and limit. Replace an initial before_ts with latest set to that same timestamp and inclusive=false; do not combine cursor with before_ts."
      },
      "example_params" => %{
        "channel" => "C123",
        "ts" => "1710000000.000100",
        "before_ts" => "1710000123.000200",
        "limit" => 15
      }
    },
    %{
      "name" => "slack.get_channel_history",
      "method" => "conversations.history",
      "safety" => "read",
      "loop_read" => true,
      "description" =>
        "conversations.history: one page of top-level channel messages, newest first. Does not return thread replies; use slack.get_thread_replies. Continue by passing next_cursor back as cursor. oldest/latest/inclusive/limit match Slack; default limit 100, max 1000. One top-level permalink: oldest=latest=<ts>, inclusive=true, limit=1. Each human message's user field is an opaque Slack user ID, not a person's name. Before naming or attributing content to a person, call slack.get_user_info for every relevant ID. Never infer identity from message text, prior memory, or another user's profile. Files are metadata only; fetch bytes with slack.fetch_file. stale=true means this copy may lag a later edit. incomplete.reason=not_synced means older history is not indexed yet, not that the channel is empty. Each message includes its exact permalink when available (for thread replies, pointing to that reply) and compact reactions when present.",
      "required_params" => ["channel"],
      "parameters" => %{
        "compact" => @slack_compact_param,
        "channel" =>
          "Required Slack channel ID. Use source channel_id for the current Slack channel or slack.list_channels to choose another visible channel.",
        "limit" => "Optional message count, default 100, max 1000.",
        "cursor" => "Pass next_cursor from the previous page unchanged.",
        "oldest" => "Optional oldest message timestamp.",
        "latest" => "Optional latest message timestamp.",
        "inclusive" => "Optional boolean for oldest/latest bounds."
      },
      "example_params" => %{"channel" => "C123", "limit" => 100}
    },
    %{
      "name" => "slack.triage_digest_snapshot",
      "safety" => "read",
      "router_only" => true,
      "description" =>
        "Router-only deterministic read-only digest snapshot of this Swarm's enabled Slack listening channels over the local ClickHouse message mirror (zero live Slack HTTP calls). Reads descending live state via Reader.search/2 (covering both live and backfilled messages), backfills out-of-window roots via latest_states/2, checks full-history self-bot participation via thread_participation/3, correlates Swarm Tasks via task_reply_source and thread bindings (metadata only), excludes handled/bot-only/incomplete-evidence threads by default (counts in excluded_summary; linked_tasks is empty unless include_handled=true), evaluates optional recurrence_candidates against verified live roots (>= 7200s per channel, >= 3 threshold; the model groups semantically related threads while the server verifies live enabled-channel roots and count), attaches cached permalinks, and caps output at 32 KiB. Reports partial=true, omitted_channels_count, incomplete_channels, and task_index_incomplete on bounded or degraded reads, and fails open with mirror_available=false when the mirror is unavailable.",
      "required_params" => [],
      "parameters" => %{
        "since_hours" => "Optional integer 1..72, default 24.",
        "max_channels" => "Optional integer 1..20, default 20.",
        "max_threads" => "Optional integer 1..60, default 40.",
        "include_handled" =>
          "Optional boolean, default false. When false, returns only unhandled human threads with complete evidence (linked_tasks is empty; excluded counts are in excluded_summary). Pass true to inspect handled or incomplete-evidence threads.",
        "recurrence_candidates" =>
          "Optional list (max 10 groups, max 20 dedupe_keys each) of {label, dedupe_keys} for server-side live-root independent occurrence counting."
      },
      "example_params" => %{"since_hours" => 24, "max_threads" => 40, "include_handled" => false}
    },
    %{
      "name" => "slack.search",
      "safety" => "read",
      "description" =>
        "Keyword search over mirrored Slack history (query, count/limit, cursor; in:/from:/after:/before:). Deterministic search over Comma's mirror of Slack history with newest-first cursor pages and no ranking model. Long messages return a window around the first matching term with truncated=true; read full text with slack.get_thread_replies or slack.get_channel_history. One page of indexed Slack messages matching query, including thread replies, sized to stay readable in one tool result. Required query. count (or limit alias) default 30, max 50; a page may hold fewer when hits are long, with has_more=true. Continue by passing next_cursor back as cursor. sort is timestamp only (default desc); sort=score is rejected. Matching is case-insensitive substring on text and blocks. Juxtaposed terms AND; OR combines AND-groups; -term and -\"phrase\" exclude. Supported modifiers: from:<@U…> or from:U…, in:C… or in:<#C…>, after:YYYY-MM-DD, before:YYYY-MM-DD, has:file, quoted phrases (wrap literal text containing \":\" in double quotes). in: must be a channel id — resolve names with slack.list_channels. Unsupported syntax (-from:, has:link, on:, during:, in:channel_name, parentheses) errors rather than being ignored. Each human message's user field is an opaque Slack user ID, not a person's name. Before naming or attributing content to a person, call slack.get_user_info for every relevant ID. Never infer identity from message text, prior memory, or another user's profile. Files are metadata only; fetch bytes with slack.fetch_file. stale=true means this copy may lag a later edit. incomplete.reason=not_synced means older history is not indexed yet, not that there were no matches. This reads the local index, not Slack search.messages. Each message includes its exact permalink when available (for thread replies, pointing to that reply) and compact reactions when present.",
      "required_params" => ["query"],
      "input_schema" => @slack_search_schema,
      "parameters" => %{
        "query" =>
          "Required search string. Case-insensitive. Whitespace-separated terms AND; OR combines AND-groups; -term / -\"phrase\" exclude. Quoted phrases are substrings. Modifiers: from:<@U…> / from:U…, in:C… / in:<#C…>, after:YYYY-MM-DD, before:YYYY-MM-DD, has:file. Mentions as <@U…>. Channel names are not accepted in in:. Wrap literal text containing \":\" in double quotes.",
        "count" =>
          "Optional page size (1–50, default 30; alias: limit). A page may hold fewer hits to stay within its size budget; follow next_cursor while has_more is true.",
        "limit" =>
          "Alias for count (1–50, default 30). Do not pass a conflicting value with count.",
        "cursor" => "Pass next_cursor from the previous page unchanged. Omit on the first page.",
        "sort" =>
          "Optional. Only timestamp is supported. Default timestamp. sort=score is rejected.",
        "sort_dir" => "Optional asc or desc. Default desc."
      },
      "example_params" => %{
        "query" => "from:<@U12345678> in:C12345678 after:2026-01-01 deploy",
        "count" => 30
      }
    },
    %{
      "name" => "slack.message_search",
      "safety" => "read",
      "connect_required" => false,
      "description" =>
        "Best-effort hybrid/semantic/keyword search across channels (query, mode, count/limit, cursor). Searches retained Slack messages and processed media where the semantic index runs; no match does not mean the message does not exist, so confirm with slack.search. Searches this group's connected data domains. Every agent in the group uses the same search scope. Omit connect_id and channel for group-wide search; either is an optional narrowing filter. Default hybrid combines semantic ranking and literal case-insensitive substring matches; keyword and semantic are explicit alternatives. Results are grouped by message with the matching text/file/page/time locator. History has no fixed day window. Text is indexed in resumable slices; processed images, video, OCR, speech transcripts and documents participate. Background coverage is partial, and independent file edits may lag. No matches does not prove absence. Continue using next_cursor alone; the finite result window expires after 15 minutes and rechecks current access. Open original messages/files through their separately authorized read operations.",
      "required_params" => [],
      "input_schema" => @message_search_schema,
      "example_params" => %{"query" => "为什么上次部署回滚了？", "mode" => "hybrid", "count" => 20}
    },
    %{
      "name" => "slack.semantic_search",
      "safety" => "read",
      "connect_required" => false,
      "description" =>
        "Group-scoped semantic message search across channels (query, count/limit, cursor). Uses the independent index with semantic mode as its default; mode may explicitly select keyword or hybrid. Omit connect_id/channel to search retained history across the group's connected Slack data domains. There is no fixed 14-day window or 8000-character text truncation. Up to 20 distinct messages per page; processed media return file/page/time locators. Coverage is partial and file snapshots may lag; an empty result does not prove absence. Continue with next_cursor alone. Ordinary original-message/file reads retain their own authorization.",
      "required_params" => [],
      "input_schema" => @message_search_schema,
      "parameters" => %{
        "channel" => "Optional Slack channel ID filter; names are not accepted.",
        "query" => "Natural-language query, 1–4096 UTF-8 bytes. No keyword modifiers.",
        "count" => "Optional result count, default 10, maximum 20. Alias: limit.",
        "limit" => "Alias for count (1–20, default 10).",
        "oldest" =>
          "Optional inclusive Slack timestamp; defaults to the start of retained history.",
        "latest" => "Optional exclusive Slack timestamp; defaults to now."
      },
      "example_params" => %{"channel" => "C12345678", "query" => "为什么上次部署回滚了？"}
    },
    %{
      "name" => "slack.fetch_file",
      "method" => "files.info",
      "safety" => "media",
      "description" =>
        "Download one Slack file into the agent VFS on demand and return a structured VFS attachment. An image from a synchronous result is attached natively to the following model request; every other file type is staged in the workspace and identified by its VFS path only, and you read it yourself with fs.read_file or convert it on a connected runner with env.copy plus env.exec. If the fetch completes asynchronously, wait for completion, then call tool_call.get_result without offset or limit. Use this to view an attachment listed by slack.get_thread_replies / slack.get_channel_history. Pass the file id from that listing.",
      "required_params" => ["file_id"],
      "parameters" => %{
        "file_id" =>
          "Required Slack file ID (the id from a message's files list, e.g. F0123ABCD)."
      },
      "example_params" => %{"file_id" => "F0123ABCD"}
    },
    %{
      "name" => "slack.add_reaction",
      "method" => "reactions.add",
      "safety" => "write",
      "description" => "Add an emoji reaction to a Slack message.",
      "required_params" => ["channel", "ts", "name"],
      "parameters" => %{
        "channel" => "Required Slack channel ID containing the message.",
        "ts" => "Required Slack message timestamp.",
        "name" => "Required emoji reaction name without surrounding colons."
      },
      "example_params" => %{
        "channel" => "C123",
        "ts" => "1710000000.000100",
        "name" => "white_check_mark"
      }
    },
    %{
      "name" => "slack.pin_message",
      "method" => "pins.add",
      "safety" => "write",
      "description" => "Pin a Slack message to its channel.",
      "required_params" => ["channel", "ts"],
      "parameters" => %{
        "channel" => "Required Slack channel ID containing the message.",
        "ts" => "Required Slack message timestamp."
      },
      "example_params" => %{"channel" => "C123", "ts" => "1710000000.000100"}
    },
    %{
      "name" => "slack.unpin_message",
      "method" => "pins.remove",
      "safety" => "write",
      "description" => "Remove a Slack message pin from its channel.",
      "required_params" => ["channel", "ts"],
      "parameters" => %{
        "channel" => "Required Slack channel ID containing the message.",
        "ts" => "Required Slack message timestamp."
      },
      "example_params" => %{"channel" => "C123", "ts" => "1710000000.000100"}
    },
    %{
      "name" => "slack.set_channel_topic",
      "method" => "conversations.setTopic",
      "safety" => "admin",
      "description" => "Set a Slack channel topic.",
      "required_params" => ["channel", "topic"],
      "parameters" => %{
        "channel" => "Required Slack channel ID.",
        "topic" => "Required topic text."
      },
      "example_params" => %{"channel" => "C123", "topic" => "Current topic"}
    },
    %{
      "name" => "slack.set_channel_purpose",
      "method" => "conversations.setPurpose",
      "safety" => "admin",
      "description" => "Set a Slack channel purpose.",
      "required_params" => ["channel", "purpose"],
      "parameters" => %{
        "channel" => "Required Slack channel ID.",
        "purpose" => "Required purpose text."
      },
      "example_params" => %{"channel" => "C123", "purpose" => "Current purpose"}
    },
    %{
      "name" => "slack.invite_users",
      "method" => "conversations.invite",
      "safety" => "admin",
      "required_scopes" => ["channels:manage", "groups:write"],
      "description" =>
        "Invite one or more Slack users to a channel the connected bot is a member of, on an explicit user request. Resolve named people to user IDs with slack.list_users first and use the channel ID from source context, slack.list_channels, or slack.create_channel. Inviting a single user who is already a member succeeds idempotently with already_in_channel=true. With several users, Slack rejects the whole call when any user is invalid or already a member unless force=true, which invites the valid users and reports the rest under errors. Existing Slack installs must be reauthorized after the groups:write scope is added before inviting into a private channel.",
      "required_params" => ["channel", "users"],
      "parameters" => %{
        "channel" => "Required Slack channel ID, for example C123.",
        "users" =>
          "Required Slack user IDs as a list or comma-separated string, for example [\"U123\", \"U456\"].",
        "force" =>
          "Optional boolean, default false. When true and several users are given, invite the valid users and report the failed ones under errors instead of rejecting the whole call."
      },
      "example_params" => %{"channel" => "C123", "users" => ["U123", "U456"]}
    },
    %{
      "name" => "slack.add_bookmark",
      "method" => "bookmarks.add",
      "safety" => "write",
      "description" => "Add a link bookmark to a Slack channel.",
      "required_params" => ["channel", "title", "url"],
      "parameters" => %{
        "channel" => "Required Slack channel ID.",
        "title" => "Required bookmark title.",
        "url" => "Required bookmark URL."
      },
      "example_params" => %{
        "channel" => "C123",
        "title" => "Runbook",
        "url" => "https://example.com/runbook"
      }
    },
    %{
      "name" => "slack.list_emoji",
      "method" => "emoji.list",
      "safety" => "read",
      "description" => "List custom emoji available in the Slack workspace.",
      "required_params" => [],
      "parameters" => %{},
      "example_params" => %{}
    },
    %{
      "name" => "slack.upload_file",
      "method" => "files.getUploadURLExternal+files.completeUploadExternal",
      "safety" => "media",
      "description" =>
        "Upload a file from the agent VFS to Slack using Slack's external upload flow.",
      "required_params" => ["path"],
      "parameters" => %{
        "path" => "Required agent VFS path to upload. Host filesystem paths are not read.",
        "channel" => "Optional Slack channel ID where the file will be shared.",
        "thread_ts" => "Optional parent message timestamp for threaded uploads.",
        "title" => "Optional Slack file title.",
        "initial_comment" =>
          "Optional standard-Markdown message introducing the file; common emphasis, links, lists, quotes, and code are converted to safe Slack-compatible mrkdwn."
      },
      "example_params" => %{
        "path" => "/attachments/report.pdf",
        "channel" => "C123",
        "initial_comment" => "**Report**\n\n- Ready for review"
      }
    },
    %{
      "name" => "slack.fetch_canvas",
      "method" => "files.info",
      "safety" => "read",
      "required_scopes" => ["canvases:read", "files:read"],
      "description" =>
        "Read the provider-rendered HTML content of a Slack canvas by its canvas/file ID. Use slack.list_channels or conversations.info to discover a channel canvas ID, or use the canvas_id returned by slack.create_canvas.",
      "required_params" => ["canvas_id"],
      "parameters" => %{
        "canvas_id" => "Required Slack canvas ID, for example F123 (canvas file ID)."
      },
      "example_params" => %{"canvas_id" => "F0123CANVAS"}
    },
    %{
      "name" => "slack.create_canvas",
      "method" => "canvases.create",
      "safety" => "write",
      "required_scopes" => ["canvases:write"],
      "description" =>
        "Create a Slack canvas from markdown only when a user-authorized or product-owned workflow needs a new long-form document; do not substitute it for a conversational reply. Omit channel for a standalone canvas (title required); pass a channel to create that channel's tab canvas. Returns the new canvas_id.",
      "required_params" => ["content"],
      "parameters" => %{
        "title" => "Required canvas title for a standalone canvas; ignored for a channel canvas.",
        "content" => "Required canvas body as markdown.",
        "channel" =>
          "Optional Slack channel ID. When set, creates the channel's canvas via conversations.canvases.create instead of a standalone canvas."
      },
      "example_params" => %{"title" => "Runbook", "content" => "# Runbook\nSteps..."}
    },
    %{
      "name" => "slack.edit_canvas",
      "method" => "canvases.edit",
      "safety" => "write",
      "required_scopes" => ["canvases:write"],
      "description" =>
        "Edit an existing Slack canvas. By default replaces the whole document with content; use operation append/prepend to add markdown, or operation insert_after/insert_before/delete with section_id for section-level edits. Advanced callers may pass a raw changes JSON array.",
      "required_params" => ["canvas_id"],
      "parameters" => %{
        "canvas_id" => "Required Slack canvas ID to edit.",
        "content" =>
          "Markdown content for the change. Required unless operation is delete or a raw changes array is supplied.",
        "operation" =>
          "Optional: replace (default), append, prepend, insert_after, insert_before, or delete.",
        "section_id" =>
          "Optional canvas section ID; required for insert_after, insert_before, and delete.",
        "changes" =>
          "Optional raw Slack canvases.edit changes as a JSON array, overriding operation/content."
      },
      "example_params" => %{
        "canvas_id" => "F0123CANVAS",
        "operation" => "replace",
        "content" => "# Updated\nNew body"
      }
    },
    %{
      "name" => "slack.delete_canvas",
      "method" => "canvases.delete",
      "safety" => "destructive",
      "required_scopes" => ["canvases:write"],
      "description" => "Delete a Slack canvas by its canvas/file ID.",
      "required_params" => ["canvas_id"],
      "parameters" => %{
        "canvas_id" => "Required Slack canvas ID to delete."
      },
      "example_params" => %{"canvas_id" => "F0123CANVAS"}
    },
    %{
      "name" => "slack.set_canvas_access",
      "method" => "canvases.access.set",
      "safety" => "admin",
      "required_scopes" => ["canvases:write"],
      "description" =>
        "Set read or write access on a Slack canvas for specific channels and/or users.",
      "required_params" => ["canvas_id", "access_level"],
      "parameters" => %{
        "canvas_id" => "Required Slack canvas ID.",
        "access_level" => "Required access level: read or write.",
        "channel_ids" => "Slack channel IDs as a list or comma-separated string.",
        "user_ids" => "Slack user IDs as a list or comma-separated string."
      },
      "example_params" => %{
        "canvas_id" => "F0123CANVAS",
        "access_level" => "read",
        "channel_ids" => ["C123"]
      }
    },
    %{
      "name" => "slack.delete_canvas_access",
      "method" => "canvases.access.delete",
      "safety" => "admin",
      "required_scopes" => ["canvases:write"],
      "description" =>
        "Remove channel and/or user access entries from a Slack canvas, reverting them to the canvas default.",
      "required_params" => ["canvas_id"],
      "parameters" => %{
        "canvas_id" => "Required Slack canvas ID.",
        "channel_ids" => "Slack channel IDs as a list or comma-separated string.",
        "user_ids" => "Slack user IDs as a list or comma-separated string."
      },
      "example_params" => %{"canvas_id" => "F0123CANVAS", "channel_ids" => ["C123"]}
    }
  ]

  @feishu_message_format %{
    "type" => "string",
    "enum" => ["markdown", "text"],
    "description" =>
      "Optional format. Defaults to markdown, rendered as a Feishu post. text sends plain text: Markdown marks such as ** and ` show as typed."
  }

  @feishu_operations [
    %{
      "name" => "feishu.post_task_card",
      "method" => "POST /im/v1/messages/:message_id/reply + PATCH /im/v1/messages/:message_id",
      "safety" => "write",
      "description" =>
        "Publish one native Feishu Task card after im_api.internal.task.create. The card replies to the source message. The dedicated Conversation participant keeps the same card synchronized with authoritative Task status. The card shows no result: report the result to the source yourself.",
      "required_params" => ["conversation_id", "chat_id", "message_id"],
      "parameters" => %{
        "conversation_id" => "Task conversation_id returned by im_api.internal.task.create.",
        "chat_id" => "Feishu chat_id from the source context.",
        "message_id" =>
          "Source message to reply to: the source root_message_id when the source is in a thread, otherwise the source message_id.",
        "chat_type" =>
          "Source chat type, group or p2p. Defaults to group, which replies in a thread."
      }
    },
    %{
      "name" => "feishu.bind_thread_to_task",
      "method" => "im.feishu.bind_thread_to_task",
      "safety" => "write",
      "description" =>
        "Hand one Feishu group thread to an existing Task you created. Use it apart from Task creation, only when the person asks for it or you decide that later messages of that exact thread should go to the Task directly. From then on a message of the thread enters the Task instead of reaching you, and the Task's visible replies go into the thread. The call posts the Task's supervision link in the thread when one is configured. It creates no Task and no Task card. Calling it again for the same Task is harmless; a thread bound to another Task is refused. If the source message is top-level with no thread_id yet, reply in thread first and pass the thread_id and message_id from that reply.",
      "required_params" => ["conversation_id", "chat_id", "thread_id", "message_id"],
      "parameters" => %{
        "conversation_id" => "Existing Task conversation_id that you created.",
        "chat_id" => "Feishu chat_id of the group from the source context.",
        "thread_id" => "Feishu thread_id (omt_...) of the thread from the source context.",
        "message_id" =>
          "A message of that thread from the source context, such as the source message_id."
      }
    },
    %{
      "name" => "feishu.leave_thread",
      "method" => "im.feishu.leave_thread",
      "safety" => "write",
      "description" =>
        "Stop following one Feishu group thread when people there ask you to (stop watching, 别跟了). Reply in the thread first, saying a mention brings you back, then call this as your last action there. Messages of the thread that do not mention you then stop reaching you; a mention reaches you, and your next reply in the thread follows it again.",
      "required_params" => ["chat_id", "thread_id"],
      "parameters" => %{
        "chat_id" => "Feishu chat_id of the group from the source context.",
        "thread_id" =>
          "Feishu thread_id (omt_...) of the thread from the source context. For the messages outside any thread of a group you created, pass its chat_id."
      }
    },
    %{
      "name" => "feishu.send_message",
      "task_payload_params" => ["text"],
      "method" => "POST /im/v1/messages | POST /im/v1/messages/:message_id/reply",
      "safety" => "write",
      "description" =>
        "Send Markdown text, and optionally one file from your workspace, to a Feishu chat, or to one person as a private message (user_id). Returns the sent message, and the file's message when a file went with it.",
      "required_params" => [],
      "parameters" => %{
        "chat_id" =>
          "Optional Feishu chat ID (oc_...). Defaults to the chat of the current Feishu message.",
        "user_id" =>
          "Optional. The person to send a private message to, instead of chat_id. Pass one of the two, never both. The person must be in the app's availability range.",
        "user_id_type" =>
          "Optional, with user_id. open_id (default), user_id, union_id or email.",
        "recipient" =>
          "Optional expected recipient name or email for pre-send identity verification when targeting a direct user.",
        "text" =>
          "Standard Markdown. May be empty when path is given. An external image becomes a labelled link.",
        "format" => @feishu_message_format,
        "reply_to" =>
          "Optional message_id of a message of this chat to answer under. Not allowed with user_id.",
        "reply_in_thread" =>
          "Optional boolean, with reply_to. A reply goes into the thread of the message (and opens one when it has none); false makes it a plain quoting reply in the chat. In a private chat a reply never goes into a thread.",
        "mentions" =>
          "Optional list of {user_id, name} to mention, by open_id. Each shows at the start, unless the text places it with <at user_id=\"ID\">name</at>.",
        "mention_all" =>
          "Optional boolean. Mentions everyone; the chat must allow the bot to do so.",
        "path" =>
          "Optional workspace path of one file to send after the text. An image of at most 10 MB shows inline; any other file of at most 30 MB shows as a file.",
        "question" => SalixIM.QuestionCard.parameter()
      }
    },
    %{
      "name" => "feishu.forward_message",
      "method" => "POST /im/v1/messages/:message_id/forward",
      "safety" => "write",
      "description" =>
        "Forward one message, as it is, to a Feishu chat or to one person. Feishu copies the message on its side, so a file of any size goes without a download. Returns the new message.",
      "required_params" => ["message_id"],
      "parameters" => %{
        "message_id" =>
          "The message to forward: a message_id from a history, thread, message, file-list or search result.",
        "chat_id" =>
          "The Feishu chat ID (oc_...) to forward to. Pass chat_id or user_id, never both.",
        "user_id" => "The person to forward to in private, instead of chat_id.",
        "user_id_type" =>
          "Optional, with user_id. open_id (default), user_id, union_id or email.",
        "recipient" =>
          "Optional expected recipient name or email for pre-send identity verification when forwarding to a direct user."
      }
    },
    %{
      "name" => "feishu.send_text",
      "task_payload_params" => ["text"],
      "method" => "POST /im/v1/messages",
      "safety" => "write",
      "description" =>
        "Send standard Markdown to an explicit Feishu chat or user ID as a native post.",
      "required_params" => ["receive_id", "text"],
      "parameters" => %{
        "receive_id" => "Required chat/user/open ID.",
        "receive_id_type" => "Optional; defaults to chat_id.",
        "recipient" =>
          "Optional expected recipient name or email for pre-send identity verification when receive_id_type targets a direct user.",
        "text" =>
          "Required standard Markdown. External images become labeled links. Use mentions for resolved Feishu people; <at user_id=\"ID\">name</at> places one of them in the text. An at-tag for an ID not in mentions fails the send.",
        "format" => @feishu_message_format,
        "mentions" =>
          "Optional list of {user_id, name} entries. Resolve named people with list_chat_members or directory tools before sending.",
        "mention_all" =>
          "Optional boolean. Prepends an @all tag; the bot must be allowed to @all by the target chat's settings.",
        "question" => SalixIM.QuestionCard.parameter()
      }
    },
    %{
      "name" => "feishu.reply_text",
      "method" => "POST /im/v1/messages/:message_id/reply",
      "safety" => "write",
      "description" =>
        "Reply with standard Markdown as a native post. For a top-level group @mention, pass reply_in_thread=true and source chat_id so later replies in the created thread can continue without another mention.",
      "required_params" => ["message_id", "text"],
      "parameters" => %{
        "message_id" => "Required source Feishu message ID.",
        "text" =>
          "Required standard Markdown. External images become labeled links. Use mentions for resolved Feishu people; <at user_id=\"ID\">name</at> places one of them in the text. An at-tag for an ID not in mentions fails the send.",
        "format" => @feishu_message_format,
        "reply_in_thread" =>
          "Optional boolean; defaults to true when chat_type=group and thread_id is absent.",
        "chat_id" => "Source chat ID, required to remember participation in a created thread.",
        "chat_type" => "Source chat type (group or p2p), used for the safe thread default.",
        "thread_id" => "Existing source thread ID when replying inside a thread.",
        "mentions" =>
          "Optional list of {user_id, name} entries to mention in the reply. Each shows at the start, unless the text places it with <at user_id=\"ID\">name</at>.",
        "mention_all" => "Optional boolean to mention all members when the chat permits it.",
        "question" => SalixIM.QuestionCard.parameter()
      }
    },
    %{
      "name" => "feishu.send_image",
      "method" => "POST /im/v1/images + POST /im/v1/messages",
      "safety" => "media",
      "description" => "Upload and send an image from the agent VFS.",
      "required_params" => ["receive_id", "path"],
      "parameters" => %{
        "receive_id" => "Required chat/user/open ID.",
        "receive_id_type" => "Optional; defaults to chat_id.",
        "recipient" =>
          "Optional expected recipient name or email for pre-send identity verification when receive_id_type targets a direct user.",
        "path" => "Required absolute agent VFS path."
      }
    },
    %{
      "name" => "feishu.send_file",
      "method" => "POST /im/v1/files + POST /im/v1/messages",
      "safety" => "media",
      "description" => "Upload and send a file from the agent VFS.",
      "required_params" => ["receive_id", "path"],
      "parameters" => %{
        "receive_id" => "Required chat/user/open ID.",
        "receive_id_type" => "Optional; defaults to chat_id.",
        "recipient" =>
          "Optional expected recipient name or email for pre-send identity verification when receive_id_type targets a direct user.",
        "path" => "Required absolute agent VFS path."
      }
    },
    %{
      "name" => "feishu.get_chat_history",
      "method" => "GET /im/v1/messages?container_id_type=chat",
      "safety" => "read",
      "loop_read" => true,
      "description" =>
        "Read one bounded page of bot-visible top-level Feishu chat history. This mirrors Slack channel history: it does not automatically expand threads. Use feishu.get_thread_replies for an explicit thread_id. Attachments are metadata only; fetch needed bytes with feishu.fetch_message_resource.",
      "required_params" => ["chat_id"],
      "parameters" => %{
        "compact" => @compact_param,
        "chat_id" => "Required source chat ID.",
        "start_time" => "Optional inclusive Unix timestamp in seconds.",
        "end_time" => "Optional inclusive Unix timestamp in seconds.",
        "sort_type" => "Optional ByCreateTimeAsc or ByCreateTimeDesc.",
        "page_size" => "Optional page size, default and max 50.",
        "page_token" => "Optional Feishu page token returned by the prior call."
      }
    },
    %{
      "name" => "feishu.search_messages",
      "method" => "local Feishu message index",
      "safety" => "read",
      "loop_read" => true,
      "description" =>
        "One page of indexed Feishu messages from chats this app can read, matching query, newest first, including thread replies. Required query. count default 30, max 200. Continue by passing response_metadata.next_cursor back as cursor. sort is timestamp only (default desc). Matching is case-insensitive substring on message text and content. Juxtaposed terms AND; OR combines AND-groups; -term and -\"phrase\" exclude. Modifiers: from:ou_… (sender open_id) or from:cli_… (app), in:oc_… (chat id), after:YYYY-MM-DD, before:YYYY-MM-DD, has:file, quoted phrases. in: must be a chat id; resolve names with feishu.list_chats. Unsupported syntax errors rather than being ignored. Messages have the same shape as feishu.get_chat_history; attachments are metadata only, fetch bytes with feishu.fetch_message_resource. Sender ids are opaque; resolve with feishu.get_user before naming a person. stale=true means this copy may lag a later change. incomplete.reason=not_synced means older history is not indexed yet, not that there were no matches.",
      "required_params" => ["query"],
      "parameters" => %{
        "query" =>
          "Required search string. Case-insensitive. Terms AND; OR combines AND-groups; -term / -\"phrase\" exclude. Modifiers: from:ou_… / from:cli_…, in:oc_…, after:YYYY-MM-DD, before:YYYY-MM-DD, has:file.",
        "thread_id" => "Optional. Narrow to one thread.",
        "count" => "Optional page size, default 30, max 200.",
        "cursor" =>
          "Pass response_metadata.next_cursor from the previous page unchanged. Omit on the first page.",
        "sort" => "Optional. Only timestamp is supported.",
        "sort_dir" => "Optional asc or desc. Default desc."
      },
      "example_params" => %{
        "query" => "in:oc_0123456789abcdef after:2026-01-01 deploy",
        "count" => 30
      }
    },
    %{
      "name" => "feishu.search_user_messages",
      "method" => "POST /search/v2/message",
      "safety" => "read",
      "description" =>
        "Search the signed-in person's own Feishu messages directly via Feishu OpenAPI (POST /search/v2/message, user identity only; never reads the bot's local message mirror). Pass query or at least one filter (from_ids, chat_ids, message_type, at_chatter_ids, from_type, chat_type, start_time, end_time). Returns message_ids with pagination (has_more, next_page_token); read full message text and attachments with feishu.get_message.",
      "required_params" => [],
      "parameters" => %{
        "query" => "Optional keyword to match in messages.",
        "from_ids" => "Optional list of sender open_ids (ou_...).",
        "chat_ids" => "Optional list of chat IDs (oc_...).",
        "message_type" => "Optional message type filter (for example file, image, media).",
        "at_chatter_ids" => "Optional list of mentioned user open_ids (ou_...).",
        "from_type" => "Optional sender type filter (bot or user).",
        "chat_type" => "Optional chat type filter (group_chat or p2p_chat).",
        "start_time" => "Optional earliest message time, Unix seconds.",
        "end_time" => "Optional latest message time, Unix seconds.",
        "page_size" => "Optional page size, default 20, max 50.",
        "page_token" => "Optional Feishu page token."
      },
      "example_params" => %{
        "query" => "release checklist",
        "page_size" => 20
      }
    },
    %{
      "name" => "feishu.get_thread_replies",
      "method" => "GET /im/v1/messages?container_id_type=thread",
      "safety" => "read",
      "loop_read" => true,
      "description" =>
        "Read one bounded page of a Feishu thread. Attachments are listed as metadata; fetch one with feishu.fetch_message_resource before claiming its content cannot be read.",
      "required_params" => ["thread_id"],
      "parameters" => %{
        "compact" => @compact_param,
        "thread_id" => "Required source thread ID.",
        "sort_type" => "Optional ByCreateTimeAsc or ByCreateTimeDesc.",
        "page_size" => "Optional page size, default and max 50.",
        "page_token" => "Optional Feishu page token."
      }
    },
    %{
      "name" => "feishu.get_message",
      "method" => "GET /im/v1/messages/:message_id",
      "safety" => "read",
      "loop_read" => true,
      "description" =>
        "Get and normalize one Feishu message, including attachment metadata. A merged forward (message_type merge_forward) comes with the messages it carries in forwarded_messages, each naming the forward that holds it in upper_message_id.",
      "required_params" => ["message_id"],
      "parameters" => %{
        "message_id" => "Required Feishu message ID.",
        "compact" => @compact_param
      }
    },
    %{
      "name" => "feishu.list_chat_files",
      "method" => "GET /im/v1/messages (bounded attachment projection)",
      "safety" => "read",
      "description" =>
        "List file/image/audio/video attachments found in one bounded page (at most 50 top-level messages) of Feishu chat history. This does not expand threads; use feishu.get_thread_replies for attachments in a known thread. Paginate deliberately for older files.",
      "required_params" => ["chat_id"],
      "parameters" => %{
        "chat_id" => "Required source chat ID.",
        "start_time" => "Optional Unix timestamp in seconds.",
        "end_time" => "Optional Unix timestamp in seconds.",
        "sort_type" => "Optional sort order.",
        "page_size" => "Optional number of top-level messages to scan, default and max 50.",
        "page_token" => "Optional Feishu history page token."
      }
    },
    %{
      "name" => "feishu.fetch_message_resource",
      "method" => "GET /im/v1/messages/:message_id/resources/:file_key",
      "safety" => "media",
      "description" =>
        "Download a historical message attachment into the agent VFS and return a structured VFS attachment. Pass the exact checksummed resource_ref from the selected attachment in a Feishu history, thread, message, or file-list result; do not reconstruct message_id/file_key fields. An image from a synchronous result is attached natively to the following model request; every other file type is staged in the workspace and identified by its VFS path only, and you read it yourself with fs.read_file or convert it on a connected runner with env.copy plus env.exec. If the fetch completes asynchronously, wait for completion, then call tool_call.get_result without offset or limit. Feishu limits each resource to 100 MB.",
      "required_params" => ["resource_ref"],
      "parameters" => %{
        "resource_ref" => %{
          "type" => "string",
          "description" =>
            "Required exact opaque resource_ref returned with the selected attachment. Copy it unchanged; it already binds message ID, resource key, and type."
        },
        "file_name" => "Optional display filename override."
      }
    },
    %{
      "name" => "feishu.update_message",
      "method" => "PUT /im/v1/messages/:message_id",
      "safety" => "write",
      "description" =>
        "Update a text or post message authored by this connected Feishu bot. Standard Markdown renders as a native post.",
      "required_params" => ["message_id", "text"],
      "parameters" => %{
        "message_id" => "Bot-authored message ID.",
        "text" =>
          "Replacement standard Markdown. External images become labeled links. An update cannot mention anyone: an at-tag fails it.",
        "format" => @feishu_message_format
      }
    },
    %{
      "name" => "feishu.delete_message",
      "method" => "DELETE /im/v1/messages/:message_id",
      "safety" => "destructive",
      "description" => "Recall a message authored by this connected Feishu bot.",
      "required_params" => ["message_id"],
      "parameters" => %{"message_id" => "Bot-authored message ID."}
    },
    %{
      "name" => "feishu.add_reaction",
      "method" => "POST /im/v1/messages/:message_id/reactions",
      "safety" => "write",
      "description" => "Add a Feishu emoji reaction to a message.",
      "required_params" => ["message_id", "emoji_type"],
      "parameters" => %{
        "message_id" => "Target message ID.",
        "emoji_type" =>
          "Case-sensitive Feishu emoji type from the official list, such as THUMBSUP, OK, DONE, SMILE, Fire, LGTM, or an org custom emoji_type observed via feishu.list_reactions."
      }
    },
    %{
      "name" => "feishu.list_reactions",
      "method" => "GET /im/v1/messages/:message_id/reactions",
      "safety" => "read",
      "description" => "List one bounded page of reactions on a Feishu message.",
      "required_params" => ["message_id"],
      "parameters" => %{
        "message_id" => "Target message ID.",
        "emoji_type" => "Optional reaction filter.",
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional Feishu page token."
      }
    },
    %{
      "name" => "feishu.remove_reaction",
      "method" => "DELETE /im/v1/messages/:message_id/reactions/:reaction_id",
      "safety" => "write",
      "description" => "Remove a reaction authored by this connected Feishu bot.",
      "required_params" => ["message_id", "reaction_id"],
      "parameters" => %{
        "message_id" => "Target message ID.",
        "reaction_id" => "Bot-authored reaction ID."
      }
    },
    %{
      "name" => "feishu.pin_message",
      "method" => "POST /im/v1/pins",
      "safety" => "write",
      "description" => "Pin a visible Feishu message in its chat.",
      "required_params" => ["message_id"],
      "parameters" => %{"message_id" => "Target message ID."}
    },
    %{
      "name" => "feishu.unpin_message",
      "method" => "DELETE /im/v1/pins/:message_id",
      "safety" => "write",
      "description" => "Remove the Pin from a visible Feishu message.",
      "required_params" => ["message_id"],
      "parameters" => %{"message_id" => "Target message ID."}
    },
    %{
      "name" => "feishu.list_pins",
      "method" => "GET /im/v1/pins",
      "safety" => "read",
      "description" => "List one bounded page of Pin messages in a Feishu chat.",
      "required_params" => ["chat_id"],
      "parameters" => %{
        "chat_id" => "Required chat ID.",
        "start_time" => "Optional start timestamp in milliseconds.",
        "end_time" => "Optional end timestamp in milliseconds.",
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional Feishu page token."
      }
    },
    %{
      "name" => "feishu.list_chats",
      "method" => "GET /im/v1/chats",
      "safety" => "read",
      "description" => "List one page of Feishu chats visible to the bot.",
      "required_params" => [],
      "parameters" => %{
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional page token."
      }
    },
    %{
      "name" => "feishu.search_chats",
      "method" => "POST /im/v2/chats/search",
      "safety" => "read",
      "description" =>
        "Search the groups this app can see by keyword, including public groups it has not joined (search_types with public_not_joined). Private groups the bot is not in are never returned. Returns chat_id, name, description and owner of each. Check has_more and notice before treating a result as complete; Feishu can stop a deep result with an error asking for a more specific keyword.",
      "required_params" => [],
      "parameters" => %{
        "query" => "Optional keyword, at most 50 characters. Matches group and member names.",
        "search_types" =>
          "Optional list among private, external, public_joined, public_not_joined.",
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional page token."
      }
    },
    %{
      "name" => "feishu.join_chat",
      "method" => "PATCH /im/v1/chats/:chat_id/members/me_join",
      "safety" => "admin",
      "description" =>
        "Make this bot join one public group of the organization, which puts it in the group for its messages from then on. Only for a group the person asked for: the members see the bot join. Public groups only: a private group needs a member to add the bot, and a public group with join verification refuses (232075). Needs the published im:chat.members:write_only permission. Find the chat_id with feishu.search_chats.",
      "required_params" => ["chat_id"],
      "parameters" => %{
        "chat_id" =>
          "The public group ID (oc_...). Required. Never inferred from the current chat."
      }
    },
    %{
      "name" => "feishu.create_chat",
      "method" => "POST /im/v1/chats",
      "safety" => "admin",
      "description" =>
        "Create a private group with the requested name and people. The bot joins as the owner. Resolve people with feishu.list_chat_members or feishu.get_user first. Needs the published im:chat:create permission, and the people must be in the app's availability range. Returns chat_id. Check members with feishu.list_chat_members before reporting that everyone joined. Do not repeat after an unknown result: a new call can create another group.",
      "required_params" => ["name", "user_ids"],
      "parameters" => %{
        "name" => "The group name the person requested.",
        "user_ids" =>
          "List of 1 to 50 person open_ids (ou_...). Include the requester when they want to join."
      }
    },
    %{
      "name" => "feishu.add_chat_members",
      "method" => "POST /im/v1/chats/:chat_id/members",
      "safety" => "admin",
      "description" =>
        "Add the requested people to an existing group. They may gain access to its history and shared content. Needs the published im:chat.members:write_only permission and permission to add members in this group. The people must be in the app's availability range. Feishu rejects the request if any person is unavailable.",
      "required_params" => ["chat_id", "user_ids"],
      "parameters" => %{
        "chat_id" =>
          "The target group ID (oc_...). Required. Never inferred from the current chat.",
        "user_ids" => "List of 1 to 50 person open_ids (ou_...) from Feishu, not names."
      }
    },
    %{
      "name" => "feishu.list_chat_members",
      "method" => "GET /im/v1/chats/:chat_id/members",
      "safety" => "read",
      "description" => "List one page of members in a Feishu chat.",
      "required_params" => ["chat_id"],
      "parameters" => %{
        "chat_id" => "Required chat ID.",
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional page token."
      }
    },
    %{
      "name" => "feishu.get_chat",
      "method" => "GET /im/v1/chats/:chat_id",
      "safety" => "read",
      "description" => "Get bot-visible metadata for a Feishu chat.",
      "required_params" => ["chat_id"],
      "parameters" => %{"chat_id" => "Required Feishu chat ID."}
    },
    %{
      "name" => "feishu.get_user",
      "method" => "GET /contact/v3/users/:user_id",
      "safety" => "read",
      "description" => "Get one known Feishu user by an explicit ID visible to the bot.",
      "required_params" => ["user_id"],
      "parameters" => %{
        "user_id" => "Required user ID.",
        "user_id_type" => "Optional open_id, user_id, or union_id; defaults to open_id."
      }
    },
    %{
      "name" => "feishu.list_departments",
      "method" => "GET /contact/v3/departments/:department_id/children",
      "safety" => "read",
      "description" =>
        "List one bounded page of direct child departments visible in the app's Feishu directory data range. Start at department_id=0 and traverse deliberately; this does not perform an unbounded tenant scan.",
      "required_params" => [],
      "parameters" => %{
        "department_id" => "Optional parent department ID; defaults to root department 0.",
        "department_id_type" =>
          "Optional open_department_id or department_id; defaults to open_department_id.",
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional Feishu page token."
      }
    },
    %{
      "name" => "feishu.list_department_users",
      "method" => "GET /contact/v3/users/find_by_department",
      "safety" => "read",
      "description" =>
        "List one bounded page of users directly assigned to a visible Feishu directory department. Use list_departments to traverse the hierarchy and get_user for one selected ID.",
      "required_params" => ["department_id"],
      "parameters" => %{
        "department_id" => "Required department ID; use 0 for the root department.",
        "department_id_type" =>
          "Optional open_department_id or department_id; defaults to open_department_id.",
        "user_id_type" => "Optional open_id, user_id, or union_id; defaults to open_id.",
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional Feishu page token."
      }
    },
    %{
      "name" => "feishu.list_contact_scopes",
      "method" => "GET /contact/v3/scopes",
      "safety" => "read",
      "description" =>
        "List one bounded page of departments, users, and user groups explicitly included in this app's Feishu Contacts data range. These are authorization roots, not a complete directory listing; expand returned departments deliberately before claiming a person is absent.",
      "required_params" => [],
      "parameters" => %{
        "user_id_type" => "Optional open_id (default), union_id, or user_id.",
        "department_id_type" => "Optional open_department_id (default) or department_id.",
        "page_size" => "Optional page size, default and max 100 across all returned ID lists.",
        "page_token" => "Optional token returned by the prior call."
      }
    },
    %{
      "name" => "feishu.lookup_users",
      "method" =>
        "observed users, the stored Contacts copy, then GET /contact/v3/scopes, departments and find_by_department",
      "safety" => "read",
      "description" =>
        "Find people by name, English name, nickname or email: first the people whose messages reached the bot, then the app's Contacts data range: its stored copy when anyone there matches (directory.stored is true, directory.synced_at says when it was read), else every department of the live range. Each user has source observed or directory; directory.complete says whether the whole data range was read, and directory.error gives a Feishu refusal. When several people match, ask the requester which one they mean before you act.",
      "required_params" => [],
      "parameters" => %{
        "query" => "Text to find. Without it only the people the bot has seen are listed.",
        "limit" => "Optional, default 50, at most 100."
      }
    },
    %{
      "name" => "feishu.list_directory_users",
      "method" => "GET /contact/v3/scopes, departments and find_by_department, resumable",
      "safety" => "read",
      "description" =>
        "List everyone in the app's Contacts data range, for a request about the whole directory or all members: each person once with name, en_name, email, enterprise_email, employee_no, job_title, open_id and the paths of their departments, no phone numbers. One call reads whole departments with at most 120 Feishu requests; while complete is false, call it again with the returned continue_from until complete is true, and merge the calls' users by open_id. data_range says how many of the range's roots the walk reached. To find one person by name, use feishu.lookup_users.",
      "required_params" => [],
      "parameters" => %{
        "continue_from" =>
          "Optional. The continue_from of the previous call, exactly as returned. Omit it to start at the beginning."
      }
    },
    %{
      "name" => "feishu.list_observed_chats",
      "method" => "local observed-chat projection",
      "safety" => "read",
      "description" => "List Feishu chats observed from inbound events.",
      "required_params" => [],
      "parameters" => %{
        "query" => "Optional local filter.",
        "limit" => "Optional max result count."
      }
    },
    %{
      "name" => "feishu.list_observed_users",
      "method" => "local observed-user projection",
      "safety" => "read",
      "description" => "List Feishu users observed from inbound events.",
      "required_params" => [],
      "parameters" => %{
        "query" => "Optional local filter.",
        "limit" => "Optional max result count."
      }
    }
  ]

  @feishu_doc_param "Required Feishu document URL (/docx/ or /wiki/) or token. A bare wiki token needs doc_type=wiki."
  @feishu_doc_type_param "Optional docx (default) or wiki; only needed when doc is a bare wiki node token."

  # Cloud documents through the connect's tenant app. Workers hold every one
  # of these and of the Minutes operations below; see `SalixIM.Provider`.
  @feishu_document_operations [
    %{
      "name" => "feishu.fetch_doc",
      "method" => "POST /docs_ai/v1/documents/:token/fetch",
      "safety" => "read",
      "description" =>
        "Read a Feishu document (Docx, or a Docx page in a wiki) that is shared with a chat containing this bot, shared with the app, or open by link inside the tenant. Returns Markdown by default with unresolved comments in reference_map. For large documents read the outline first, then one section, range, or keyword match. Use detail=with-ids before editing, so block IDs can target feishu.update_doc.",
      "required_params" => ["doc"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "format" => "Optional markdown (default) or xml. xml keeps every Feishu block type.",
        "detail" =>
          "Optional simple (default), with-ids (block IDs for editing and #block_id links), or full (also styles).",
        "scope" =>
          "Optional full (default), outline (headings only), section (one heading's section; needs start_block_id), range (start_block_id and/or end_block_id), or keyword (needs keyword; '|' separates alternatives).",
        "start_block_id" => "Section anchor or range start block ID.",
        "end_block_id" => "Range end block ID; -1 reads to the end.",
        "keyword" => "Keyword for scope=keyword.",
        "context_before" => "Optional top-level sibling blocks to add before each match.",
        "context_after" => "Optional top-level sibling blocks to add after each match.",
        "max_depth" =>
          "Optional heading level cap for outline, or subtree depth for other scopes.",
        "revision_id" => "Optional historical revision; omit for the latest."
      },
      "example_params" => %{"doc" => "https://example.feishu.cn/docx/AbCdEfGhIjKlMnOpQrStUvWx"}
    },
    %{
      "name" => "feishu.list_doc_comments",
      "method" => "GET /drive/v1/files/:token/comments",
      "safety" => "read",
      "description" => "List one page of comments and replies on a Feishu document.",
      "required_params" => ["doc"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "is_solved" => "Optional boolean filter.",
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional token from the previous page."
      }
    },
    %{
      "name" => "feishu.list_doc_members",
      "method" =>
        "GET /drive/v1/permissions/:token/members + GET /drive/v2/permissions/:token/public",
      "safety" => "read",
      "description" =>
        "List a Feishu document's collaborators and its link-sharing setting. Feishu requires share permission on the document for this read.",
      "required_params" => ["doc"],
      "parameters" => %{"doc" => @feishu_doc_param, "doc_type" => @feishu_doc_type_param}
    },
    %{
      "name" => "feishu.fetch_doc_media",
      "method" => "GET /drive/v1/medias/:file_token/download",
      "safety" => "media",
      "description" =>
        "Stage one image or attachment embedded in a Feishu document into the agent workspace. Take file_token from the token attribute of an <img> or <source> in feishu.fetch_doc content.",
      "required_params" => ["doc", "file_token"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "file_token" => "Required media token from the document content."
      }
    },
    %{
      "name" => "feishu.list_wiki_spaces",
      "method" => "GET /wiki/v2/spaces",
      "safety" => "read",
      "description" => "List one page of the wiki spaces this app can see.",
      "required_params" => [],
      "parameters" => %{
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional token from the previous page."
      }
    },
    %{
      "name" => "feishu.list_wiki_nodes",
      "method" => "GET /wiki/v2/spaces/:space_id/nodes",
      "safety" => "read",
      "description" =>
        "List one page of wiki nodes under a space root or a parent node. A docx node's node_token is a wiki document token for the other document operations.",
      "required_params" => ["space_id"],
      "parameters" => %{
        "space_id" => "Required wiki space ID.",
        "parent_node_token" => "Optional parent node; omit for the space root.",
        "page_size" => "Optional page size, max 50.",
        "page_token" => "Optional token from the previous page."
      }
    },
    %{
      "name" => "feishu.create_doc",
      "method" => "POST /docs_ai/v1/documents",
      "safety" => "write",
      "description" =>
        "Create a Feishu document from Markdown or Feishu XML. Without parent, the document is in this app's own space, its link stays closed, and only the share target can open it: pass share_chat_id (usually the source chat) or share_user_id, otherwise nobody can open it. With parent, it is created in that folder (only folders this app created) or under that wiki node and inherits its readers. Returns the document URL.",
      "required_params" => [],
      "parameters" => %{
        "title" => "Document title. title or content is required.",
        "content" => "Document body in the given format.",
        "format" => "Optional markdown (default) or xml.",
        "parent" => "Optional folder or wiki node URL, or a token with parent_type.",
        "parent_type" => "folder or wiki; required when parent is a bare token.",
        "share_chat_id" => "Optional Feishu chat_id whose members get access.",
        "share_user_id" => "Optional open_id of one person who gets access.",
        "share_perm" => "Optional view, edit (default), or full_access for the share target."
      },
      "example_params" => %{
        "title" => "Weekly report",
        "content" => "## Summary\n\n- Item",
        "share_chat_id" => "oc_example"
      }
    },
    %{
      "name" => "feishu.update_doc",
      "method" => "PUT /docs_ai/v1/documents/:token",
      "safety" => "write",
      "description" =>
        "Edit a Feishu document. First read it with feishu.fetch_doc detail=with-ids (a section, range, or keyword scope for large documents). Commands: str_replace (inline text; pattern + content, empty content deletes), block_replace (block_id, or start_block_id + end_block_id of siblings; content), block_insert_after (block_id; -1 is the end, 0 the start; content), append (content at the end), block_delete (block_id or a sibling range), block_move_after and block_copy_insert_after (block_id + src_block_ids), overwrite (replace everything; loses comments and images, use only on request). Every write changes block IDs: fetch again before the next edit. Check warnings even on success.",
      "required_params" => ["doc", "command"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "command" =>
          "Required: str_replace, block_replace, block_insert_after, append, block_delete, block_move_after, block_copy_insert_after, or overwrite.",
        "format" =>
          "Optional markdown (default) or xml for content. In markdown, escape literal Markdown characters such as \\*, \\_, \\[ and \\< ; fetched Markdown is already escaped.",
        "content" => "New content for content commands.",
        "pattern" => "Inline text to find for str_replace, in the fetched (escaped) form.",
        "block_id" => "Target block ID.",
        "start_block_id" => "First block of a sibling range; 0 is the document start.",
        "end_block_id" => "Last block of a sibling range; -1 is the document end.",
        "src_block_ids" => "Comma-separated source block IDs, or a list.",
        "revision_id" => "Optional base revision; omit for the latest."
      },
      "example_params" => %{
        "doc" => "https://example.feishu.cn/docx/AbCdEfGhIjKlMnOpQrStUvWx",
        "command" => "block_insert_after",
        "block_id" => "doxcnHeading",
        "content" => "New paragraph."
      }
    },
    %{
      "name" => "feishu.insert_doc_media",
      "method" =>
        "POST /docx/v1/documents/:id/blocks/:id/children + POST /drive/v1/medias/upload_all + PATCH blocks/batch_update",
      "safety" => "media",
      "description" =>
        "Append an image or file from the agent workspace (at most 20 MB) to the end of a Feishu document. Move it afterwards with feishu.update_doc block_move_after.",
      "required_params" => ["doc", "path"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "path" => "Required agent VFS path.",
        "media_type" => "Optional image or file; inferred from the file extension.",
        "caption" => "Optional image caption."
      }
    },
    %{
      "name" => "feishu.add_doc_comment",
      "method" => "POST /drive/v1/files/:token/new_comments",
      "safety" => "write",
      "description" =>
        "Add a comment to a Feishu document, on one block when block_id is given, otherwise on the whole document.",
      "required_params" => ["doc", "text"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "text" => "Required comment text.",
        "block_id" => "Optional block ID from feishu.fetch_doc detail=with-ids."
      }
    },
    %{
      "name" => "feishu.reply_doc_comment",
      "method" => "POST /drive/v1/files/:token/comments/:comment_id/replies",
      "safety" => "write",
      "description" => "Reply to an existing comment on a Feishu document.",
      "required_params" => ["doc", "comment_id", "text"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "comment_id" => "Required comment ID.",
        "text" => "Required reply text."
      }
    },
    %{
      "name" => "feishu.resolve_doc_comment",
      "method" => "PATCH /drive/v1/files/:token/comments/:comment_id",
      "safety" => "write",
      "description" => "Mark a Feishu document comment solved, or reopen it with solved=false.",
      "required_params" => ["doc", "comment_id"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "comment_id" => "Required comment ID.",
        "solved" => "Optional boolean; defaults to true."
      }
    },
    %{
      "name" => "feishu.share_doc",
      "method" => "POST /drive/v1/permissions/:token/members",
      "safety" => "admin",
      "description" =>
        "Give a chat, a person, or a department access to a Feishu document. Everyone in that audience can then read the whole document; share only where the document's content may go. Needs full access on the document.",
      "required_params" => ["doc", "member_type", "member_id"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "member_type" => "Required chat, user, or department.",
        "member_id" => "Required chat_id, open_id, or open_department_id.",
        "perm" => "Optional view (default), edit, or full_access."
      }
    },
    %{
      "name" => "feishu.request_doc_access",
      "method" => "POST /drive/v1/permissions/:token/members/apply",
      "safety" => "write",
      "description" =>
        "Ask the owner of a Feishu document, spreadsheet or Base, as the person who asked you, to give that person access. Feishu sends the owner a card to approve; once approved, read it (or edit it, with perm edit) with the same account. Feishu takes the request only from a signed-in person, never from the app. Call it only after that person agrees, and only once per document.",
      "required_params" => ["doc", "account"],
      "parameters" => %{
        "doc" =>
          "Required Feishu document, spreadsheet or Base URL (/docx/, /wiki/, /sheets/ or /base/) or token. A bare token other than a Docx needs doc_type.",
        "doc_type" =>
          "Optional docx (default), wiki, sheet or bitable; only needed when doc is a bare token.",
        "account" =>
          "Required signed-in Feishu account (alias or open_id from feishu.list_accounts) of the person who asked. Never another person's account.",
        "perm" => "Optional view (default) or edit.",
        "remark" =>
          "Optional note on the owner's card: why the person needs the document. The owner reads it."
      }
    },
    %{
      "name" => "feishu.remove_doc_member",
      "method" => "DELETE /drive/v1/permissions/:token/members/:member_id",
      "safety" => "admin",
      "description" => "Remove one collaborator from a Feishu document.",
      "required_params" => ["doc", "member_type", "member_id"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "member_type" => "Required chat, user, or department.",
        "member_id" => "Required chat_id, open_id, or open_department_id."
      }
    },
    %{
      "name" => "feishu.update_doc_link_share",
      "method" => "PATCH /drive/v2/permissions/:token/public",
      "safety" => "admin",
      "description" =>
        "Set who can open a Feishu document by link: closed, tenant_readable, or tenant_editable. Internet-wide links are not available here.",
      "required_params" => ["doc", "link_share_entity"],
      "parameters" => %{
        "doc" => @feishu_doc_param,
        "doc_type" => @feishu_doc_type_param,
        "link_share_entity" => "Required closed, tenant_readable, or tenant_editable."
      }
    },
    %{
      "name" => "feishu.delete_doc",
      "method" => "DELETE /drive/v1/files/:token",
      "safety" => "destructive",
      "description" =>
        "Move a Feishu Docx document to the trash. Only for documents the user asked to delete; this app must own the document or have full access. Wiki pages are not deleted here.",
      "required_params" => ["doc"],
      "parameters" => %{"doc" => "Required Docx document URL or token."}
    }
  ]

  @feishu_minute_param "Required Feishu Minutes link (/minutes/<token>) or minute token."

  # Minutes (妙记) as the bot. Feishu offers Minutes edits only to a user
  # identity, so these are reads plus an access request to the owner.
  @feishu_minutes_operations [
    %{
      "name" => "feishu.get_minute",
      "method" => "GET /minutes/v1/minutes/:token + GET /minutes/v1/minutes/:token/artifacts",
      "safety" => "read",
      "description" =>
        "Read one Feishu Minutes recording (妙记) that is shared with a chat containing this bot, shared with the app, or open by link inside the tenant: title, owner, times, and the AI summary, todos, chapters, keywords, or transcript named in include. A long transcript is staged in the agent workspace. If Feishu is still processing the recording, try again later instead of reporting it empty.",
      "required_params" => ["minute"],
      "parameters" => %{
        "minute" => @feishu_minute_param,
        "include" =>
          "Optional list (or comma-separated string) of summary, todos, chapters, keywords, transcript. Omit for details only."
      },
      "example_params" => %{
        "minute" => "https://example.feishu.cn/minutes/obcnexampleminute1",
        "include" => ["summary", "todos"]
      }
    },
    %{
      "name" => "feishu.list_minutes",
      "method" => "POST /minutes/v1/minutes/search",
      "safety" => "read",
      "description" =>
        "Search one page of Feishu Minutes recordings this app can see, newest first. Pass at least one filter. Not finding a recording does not prove it does not exist; it may not be shared with the bot.",
      "required_params" => [],
      "parameters" => %{
        "query" => "Optional keyword, at most 50 characters.",
        "owner_ids" => "Optional list of owner open_ids (any of them).",
        "participant_ids" => "Optional list of participant open_ids (any of them).",
        "start" => "Optional earliest creation time: RFC 3339 or YYYY-MM-DD.",
        "end" => "Optional latest creation time: RFC 3339 or YYYY-MM-DD.",
        "page_size" => "Optional page size, max 30.",
        "page_token" => "Optional token from the previous page."
      }
    },
    %{
      "name" => "feishu.fetch_minute_media",
      "method" => "GET /minutes/v1/minutes/:token/media",
      "safety" => "media",
      "description" =>
        "Stage the audio or video file of a Feishu Minutes recording into the agent workspace (staging limit 100 MB). Prefer feishu.get_minute with include=transcript when text is enough.",
      "required_params" => ["minute"],
      "parameters" => %{"minute" => @feishu_minute_param}
    },
    %{
      "name" => "feishu.request_minute_access",
      "method" => "POST /minutes/v1/minutes/:token/permissions/apply",
      "safety" => "write",
      "description" =>
        "Send the recording's owner a request to give this app access. Feishu notifies the owner. Call it only when the user agrees, and only once per recording.",
      "required_params" => ["minute"],
      "parameters" => %{
        "minute" => @feishu_minute_param,
        "perm" => "Optional view (default) or edit."
      }
    }
  ]

  @feishu_base_param "Required Feishu Base URL (/base/<app_token>?table=...&view=...), a wiki URL of a Base, or a bare app_token. The URL's table and view become the defaults."
  @feishu_sheet_param "Required Feishu spreadsheet URL (/sheets/<token>?sheet=...), a wiki URL of a spreadsheet, or a bare spreadsheet token. The URL's sheet becomes the default."

  # Base (多维表格) and spreadsheets, read as the connect's app or, with
  # `account`, as a signed-in person (`SalixIM.Provider.Feishu.Tables`).
  # Workers hold every one of these.
  @feishu_table_operations [
    %{
      "name" => "feishu.get_base",
      "method" => "GET /bitable/v1/apps/:app_token + GET /bitable/v1/apps/:app_token/tables",
      "safety" => "read",
      "description" =>
        "Read a Feishu Base (多维表格) that is shared with a chat containing this bot, shared with the app, or open by link inside the tenant: its name and one page of its tables (table_id and name). Then read a table's fields with feishu.list_base_fields and its rows with feishu.list_base_records.",
      "required_params" => ["base"],
      "parameters" => %{
        "base" => @feishu_base_param,
        "page_size" => "Optional, at most 100.",
        "page_token" => "Optional token from the previous page."
      },
      "example_params" => %{
        "base" =>
          "https://example.feishu.cn/base/AbCdEfGhIjKlMnOpQrStUvWx?table=tblXXXX&view=vewXXXX"
      }
    },
    %{
      "name" => "feishu.list_base_fields",
      "method" =>
        "GET /bitable/v1/apps/:app_token/tables/:table_id/fields (+ GET .../views on the first page)",
      "safety" => "read",
      "description" =>
        "List the fields (name, field_id, type, options) of one table of a Feishu Base, and the table's views. Read this before feishu.list_base_records to know the column names and which view holds the rows the person means. Views come with the first page (views_has_more and views_next_page_token page them with views_page_token). A Base with advanced permissions (is_advanced in feishu.get_base) restricts rows and fields per collaborator, so its reads stay private to you.",
      "required_params" => ["base"],
      "parameters" => %{
        "base" => @feishu_base_param,
        "table_id" => "Table ID (tbl...). Optional when base is a URL with ?table=.",
        "view_id" => "Optional view ID (vew...); fields are listed in that view's order.",
        "page_size" => "Optional, at most 100.",
        "page_token" => "Optional token from the previous page.",
        "views_page_token" =>
          "Optional views_next_page_token of the result before: pages the views alone, with no fields."
      }
    },
    %{
      "name" => "feishu.list_base_records",
      "method" => "POST /bitable/v1/apps/:app_token/tables/:table_id/records/search",
      "safety" => "read",
      "description" =>
        "Read one page of the records of one table of a Feishu Base, each as record_id and fields keyed by field name. Pass the view_id the person's link names so hidden rows and the view's filter apply. A page holds at most 500 records (100 by default); continue with next_page_token until has_more is false, and never guess that a table ends at one page. With filter or sort the search runs over the whole table and the view does not apply, so pass the bare app_token and table_id then. A page larger than one tool result is put in your workspace as JSON.",
      "required_params" => ["base"],
      "parameters" => %{
        "base" => @feishu_base_param,
        "table_id" => "Table ID (tbl...). Optional when base is a URL with ?table=.",
        "view_id" => "Optional view ID (vew...). Defaults to the URL's ?view=.",
        "field_names" => "Optional JSON array of field names to return; omit for every field.",
        "filter" =>
          "Optional Base search filter object: {\"conjunction\":\"and\",\"conditions\":[{\"field_name\":\"状态\",\"operator\":\"is\",\"value\":[\"已审核\"]}]}.",
        "sort" => "Optional JSON array of {field_name, desc}.",
        "automatic_fields" => "Optional true to include created/modified time and people.",
        "page_size" => "Optional, at most 500; default 100.",
        "page_token" => "Optional token from the previous page."
      }
    },
    %{
      "name" => "feishu.get_sheet",
      "method" =>
        "GET /sheets/v3/spreadsheets/:token + GET /sheets/v3/spreadsheets/:token/sheets/query",
      "safety" => "read",
      "description" =>
        "Read a Feishu spreadsheet that is shared with a chat containing this bot, shared with the app, or open by link inside the tenant: its title and its sheets (sheet_id, title, row and column counts). Then read cells with feishu.get_sheet_range.",
      "required_params" => ["sheet"],
      "parameters" => %{"sheet" => @feishu_sheet_param},
      "example_params" => %{
        "sheet" => "https://example.feishu.cn/sheets/AbCdEfGhIjKlMnOpQrStUvWx?sheet=0a1b2c"
      }
    },
    %{
      "name" => "feishu.get_sheet_range",
      "method" =>
        "GET /sheets/v3/spreadsheets/:token/sheets/query + GET /sheets/v2/spreadsheets/:token/values/:sheet_id!:range",
      "safety" => "read",
      "description" =>
        "Read the cell values of one A1 range of one sheet of a Feishu spreadsheet, as rows of strings. A call reads at most 500 rows and 100 columns; without range it reads the sheet's first block (every column up to 100, 500 rows). has_more says whether the sheet holds more: follow next_range, one cursor that visits each cell once (rows below, then the next columns), until has_more is false, and never total a sheet from one range. A range larger than one tool result is put in your workspace as JSON.",
      "required_params" => ["sheet"],
      "parameters" => %{
        "sheet" => @feishu_sheet_param,
        "sheet_id" =>
          "Sheet ID from feishu.get_sheet. Optional when sheet is a URL with ?sheet=.",
        "range" => "Optional A1 range inside the sheet, such as A1:H300. Default A1:Z500."
      }
    }
  ]

  @feishu_account_param "Optional signed-in Feishu account (alias or open_id from feishu.list_accounts) to read as that person instead of as the bot."
  @feishu_meeting_account_param "Optional: app for the app's own identity, or a signed-in Feishu account (alias or open_id from feishu.list_accounts). Omit to use the app and then every signed-in account."

  @feishu_accounts_from_param "Optional: the accounts_from of the result before. A call reads as at most 10 identities; more_accounts names where the next call starts."

  @feishu_write_account_param "Optional signed-in Feishu account (alias or open_id from feishu.list_accounts) of the person who asked, to write as that person when the app may not edit the document. Only after that person agrees: the edit history shows them as the author. Never another person's account."

  # Reads and content writes that can run as a signed-in person when the
  # request names an `account` (`SalixIM.Provider.LarkSuite.Operations`).
  @feishu_account_reads SalixIM.Provider.LarkSuite.Operations.account_read_api_names("feishu")

  @feishu_account_writes SalixIM.Provider.LarkSuite.Operations.account_write_api_names("feishu")

  @feishu_account_apis SalixIM.Provider.LarkSuite.Operations.account_api_names("feishu")

  @feishu_account_params Map.merge(
                           Map.new(@feishu_account_reads, &{&1, @feishu_account_param}),
                           Map.new(@feishu_account_writes, &{&1, @feishu_write_account_param})
                         )

  @feishu_operations Enum.map(@feishu_operations, fn operation ->
                       case @feishu_account_params[operation["name"]] do
                         nil -> operation
                         param -> put_in(operation, ["parameters", "account"], param)
                       end
                     end)

  @feishu_document_operations Enum.map(@feishu_document_operations, fn operation ->
                                case @feishu_account_params[operation["name"]] do
                                  nil -> operation
                                  param -> put_in(operation, ["parameters", "account"], param)
                                end
                              end)

  @feishu_table_operations Enum.map(@feishu_table_operations, fn operation ->
                             case @feishu_account_params[operation["name"]] do
                               nil -> operation
                               param -> put_in(operation, ["parameters", "account"], param)
                             end
                           end)

  @feishu_minutes_operations Enum.map(@feishu_minutes_operations, fn operation ->
                               case @feishu_account_params[operation["name"]] do
                                 nil -> operation
                                 param -> put_in(operation, ["parameters", "account"], param)
                               end
                             end)

  # Discovery and meetings, as the app or a person who signed in for the
  # Group (`SalixIM.Provider.Feishu.Meetings`).
  @feishu_meeting_operations [
    %{
      "name" => "feishu.list_accounts",
      "method" => "OAuth Bindings of provider feishu",
      "safety" => "read",
      "description" =>
        "List the Feishu people who signed in for this Agent Swarm: alias, open_id, name, status, and account (what to pass as account to read as them). The bot reads meetings, meeting notes, recordings and documents as one of them.",
      "required_params" => [],
      "parameters" => %{}
    },
    %{
      "name" => "feishu.search_docs",
      "method" => "POST /search/v2/doc_wiki/search",
      "safety" => "read",
      "description" =>
        "Search Feishu documents and wiki pages by keyword (title and content), as the app and as the signed-in accounts: each hit with title, type, url, token, owner and the account that found it. A person finds what they may open, so search before asking anyone for a link. Read a hit with feishu.fetch_doc (docx and wiki pages) passing its url and the same account. next_pages names a page_token per account; pass it with that account.",
      "required_params" => ["query"],
      "parameters" => %{
        "query" => "Keyword, at most 30 characters.",
        "account" => @feishu_meeting_account_param,
        "accounts_from" => @feishu_accounts_from_param,
        "page_size" => "Optional, at most 20.",
        "page_token" => "Optional page_token from next_pages, with its account."
      }
    },
    %{
      "name" => "feishu.list_drive_files",
      "method" => "GET /drive/v1/files",
      "safety" => "read",
      "description" =>
        "List one folder of a Feishu cloud space, as the app and as the signed-in accounts: name, type, token and url of each file and folder, and the account it belongs to. Without folder, the root of each identity's own space. Open a folder by passing its token as folder with the same account; read a docx with feishu.fetch_doc.",
      "required_params" => [],
      "parameters" => %{
        "folder" => "Optional folder token; omit for the root of the space.",
        "account" => @feishu_meeting_account_param,
        "accounts_from" => @feishu_accounts_from_param,
        "page_token" => "Optional page_token from next_pages, with its account."
      }
    },
    %{
      "name" => "feishu.search_meetings",
      "method" => "POST /vc/v1/meetings/search",
      "safety" => "read",
      "description" =>
        "Search finished Feishu meetings, newest first, as the app and as the signed-in accounts: each meeting the identity took part in or can see, with meeting id, topic and times, and the account that found it. Pass at least one filter. For a recurring meeting such as a daily stand-up, search its topic with start and end. next_pages names a page_token per account; pass it with that account.",
      "required_params" => [],
      "parameters" => %{
        "account" => @feishu_meeting_account_param,
        "accounts_from" => @feishu_accounts_from_param,
        "query" => "Optional keyword or 9-digit meeting number, at most 50 characters.",
        "organizer_ids" => "Optional list of organizer open_ids (any of them).",
        "participant_ids" => "Optional list of participant open_ids (any of them).",
        "start" => "Optional earliest start time: RFC 3339 or YYYY-MM-DD.",
        "end" => "Optional latest start time: RFC 3339 or YYYY-MM-DD.",
        "page_size" => "Optional, at most 30.",
        "page_token" => "Optional page_token from next_pages, with its account."
      }
    },
    %{
      "name" => "feishu.get_meeting",
      "method" => "GET /vc/v1/meetings/:meeting_id + GET /vc/v1/meetings/:meeting_id/recording",
      "safety" => "read",
      "description" =>
        "Read one finished Feishu meeting as the app or a signed-in account (each in turn until one may see it): topic, times, host and participants, its note_id (AI meeting notes) and the minute_token of its recording. Read the notes with feishu.get_note and the recording with feishu.get_minute, passing the same account.",
      "required_params" => ["meeting_id"],
      "parameters" => %{
        "meeting_id" =>
          "The meeting id from feishu.search_meetings (a long number, not the 9-digit meeting number).",
        "account" => @feishu_meeting_account_param,
        "accounts_from" => @feishu_accounts_from_param
      }
    },
    %{
      "name" => "feishu.read_message_link",
      "method" => "POST /im/v1/message_links/query",
      "safety" => "read",
      "description" =>
        "Read a Feishu message link (https://applink.../client/message/link/open?token=..., what \"copy message link\" makes; a shared one shows as a link such as \"message link from <chat>\"): the messages it holds, each in the shape of feishu.get_message, as copied when the link was made, as the app or a signed-in account (each in turn until one may read it). chat names the chat they came from when that identity may see it. The token is not a message ID.",
      "required_params" => ["url"],
      "parameters" => %{
        "url" => "The whole message link, unchanged.",
        "account" => @feishu_meeting_account_param,
        "accounts_from" => @feishu_accounts_from_param
      }
    },
    %{
      "name" => "feishu.get_note",
      "method" => "GET /vc/v1/notes/:note_id + GET /vc/v1/notes/:note_id/unified_note_transcript",
      "safety" => "read",
      "description" =>
        "Read the AI meeting notes of a Feishu meeting as the app or a signed-in account: note_doc_token (the notes document), verbatim_doc_token (the transcript document) and shared_doc_tokens. Read each document with feishu.fetch_doc, passing its token and the same account. A unified note (display_type unified) has no transcript document: pass include_transcript=true to get its transcript, which Feishu gives only to a signed-in account.",
      "required_params" => ["note_id"],
      "parameters" => %{
        "note_id" => "The note_id from feishu.get_meeting.",
        "include_transcript" =>
          "Optional true: for a unified note, read its whole transcript as Markdown (a long one is put in your workspace).",
        "locale" => "Optional transcript language, such as zh_cn (default) or en_us.",
        "account" => @feishu_meeting_account_param,
        "accounts_from" => @feishu_accounts_from_param
      }
    }
  ]

  @feishu_operations @feishu_operations ++
                       @feishu_document_operations ++
                       @feishu_table_operations ++
                       @feishu_minutes_operations ++ @feishu_meeting_operations

  @slack_by_name Map.new(@slack_operations, &{&1["name"], &1})
  @feishu_by_name Map.new(@feishu_operations, &{&1["name"], &1})

  def api_names("slack"), do: Enum.map(slack_operations(), & &1["name"])
  def api_names("feishu"), do: Enum.map(@feishu_operations, & &1["name"])
  def api_names(_provider), do: []

  @doc "Operations a worker holds for a provider besides its reads, whatever their safety class."
  def worker_api_names("feishu"),
    do:
      Enum.map(
        @feishu_document_operations ++
          @feishu_table_operations ++ @feishu_minutes_operations ++ @feishu_meeting_operations,
        & &1["name"]
      )

  # Lark describes its operations in its own manual, which names the ones a
  # Worker holds besides the reads.
  def worker_api_names("lark"), do: SalixIM.Provider.Lark.Manual.worker_api_names()

  # A Worker creates one sandbox Task for work that needs a machine, where
  # sandboxes are set up (`SalixIM.Provider.Internal`).
  def worker_api_names("internal"), do: ["internal.task.create"]

  def worker_api_names(_provider), do: nil

  @router_only_slack MapSet.new(
                       for op <- @slack_operations, op["router_only"] == true, do: op["name"]
                     )

  @doc "Whether `api` on `provider` is restricted to the Router role only."
  @spec router_only?(String.t(), String.t()) :: boolean()
  def router_only?("slack", api) when is_binary(api), do: MapSet.member?(@router_only_slack, api)
  def router_only?(_provider, _api), do: false
  @doc "The operations a member connect of `provider` may call; none for any other provider."
  @spec member_api_names(String.t()) :: [String.t()]
  def member_api_names("feishu") do
    names = MapSet.new(api_names("feishu"))

    SalixIM.Provider.LarkSuite.Operations.member_api_names("feishu")
    |> Enum.filter(&MapSet.member?(names, &1))
  end

  # Lark names its member operations in its own manual (derived from the same
  # `SalixIM.Provider.LarkSuite.Operations` source of truth).
  def member_api_names("lark"), do: SalixIM.Provider.Lark.Manual.member_api_names()
  def member_api_names(_provider), do: []

  @doc """
  The operations a privacy chat's Worker (`SalixAgent.PrivacyCftPolicy`)
  runs as the person it answers, with their read-only sign-in
  (`SalixStore.OAuth.LarkDevice.privacy_readonly_api_names/1`): only those
  this registry knows as `safety: read`. None for any other provider.
  """
  @spec privacy_readonly_api_names(String.t()) :: [String.t()]
  def privacy_readonly_api_names(provider) when provider in ["feishu", "lark"] do
    for name <- SalixStore.OAuth.LarkDevice.privacy_readonly_api_names(provider),
        match?({:ok, %{"safety" => "read"}}, metadata(provider, name)),
        do: name
  end

  def privacy_readonly_api_names(_provider), do: []

  @doc "The Feishu Base and spreadsheet operation names."
  def feishu_table_api_names, do: Enum.map(@feishu_table_operations, & &1["name"])

  @doc "The Feishu Minutes operation names."
  def feishu_minutes_api_names, do: Enum.map(@feishu_minutes_operations, & &1["name"])

  @doc "The Feishu meeting operation names, read as a signed-in person."
  def feishu_meeting_api_names, do: Enum.map(@feishu_meeting_operations, & &1["name"])

  @doc "The Feishu reads and content writes that take an optional `account` to run as a signed-in person."
  def feishu_account_api_names, do: @feishu_account_apis

  def manual_api_entries("slack"), do: Enum.map(slack_operations(), &manual_entry/1)
  def manual_api_entries("feishu"), do: Enum.map(@feishu_operations, &manual_entry/1)
  def manual_api_entries(_provider), do: []

  def metadata("slack", api) do
    case Map.fetch(@slack_by_name, api) do
      {:ok, operation} ->
        {:ok,
         %{
           "method" => operation["method"],
           "safety" => operation["safety"]
         }}

      :error ->
        {:error, :unsupported}
    end
  end

  def metadata("feishu", api) do
    case Map.fetch(@feishu_by_name, api) do
      {:ok, operation} ->
        {:ok, %{"method" => operation["method"], "safety" => operation["safety"]}}

      :error ->
        {:error, :unsupported}
    end
  end

  def metadata("lark", api), do: SalixIM.Provider.Lark.Manual.metadata(api)

  # The other providers describe their operations only in their manual.
  def metadata(provider, api)
      when provider in ~w(wechat telegram imessage voice signal qq line),
      do: manual_metadata(provider, api)

  def metadata(_provider, _api), do: {:error, :unsupported}

  defp manual_metadata(provider, api) do
    with {:ok, %{"apis" => apis}} <- SalixIM.Provider.Manuals.manual(provider),
         %{} = operation <- Enum.find(apis, &(&1["name"] == api)) do
      {:ok, %{"method" => operation["method"], "safety" => operation["safety"]}}
    else
      _ -> {:error, :unsupported}
    end
  end

  # These operations may change provider state without publishing research content.
  @research_contentless MapSet.new(~w(
    slack.add_reaction slack.pin_message slack.unpin_message slack.delete_message
    slack.join_channel slack.leave_thread slack.create_channel slack.invite_users slack.list_emoji
    slack.set_canvas_access slack.delete_canvas_access slack.delete_canvas
    feishu.add_reaction feishu.remove_reaction feishu.pin_message
    feishu.unpin_message feishu.delete_message
    feishu.resolve_doc_comment feishu.remove_doc_member feishu.delete_doc
    feishu.request_minute_access feishu.join_chat
    signal.react signal.delete_message signal.join_group signal.add_members
    signal.remove_members signal.leave_group
    telegram.set_reaction
    qq.delete_message
    lark.add_reaction lark.remove_reaction lark.pin_message lark.unpin_message
    lark.delete_message
    lark.resolve_doc_comment lark.remove_doc_member lark.delete_doc
    lark.request_minute_access lark.join_chat
  ))

  @research_private_media ~w(
    slack.fetch_file feishu.fetch_message_resource feishu.fetch_doc_media
    feishu.fetch_minute_media lark.fetch_doc_media lark.fetch_minute_media qq.fetch_file
  )

  # These reads are outside the current Triage grant.
  @research_excluded_reads ~w(
    internal.apps.get internal.apps.list internal.apps.link.get telegram.list_chats telegram.list_users
  )

  # A direct call can reach the Triage gate with disclosure guidance attached.
  # Keep its existing error precedence for names the registry does not describe.
  @unlisted_research_prefixes ~w(
    slack.get_ slack.list_ slack.search slack.message_search slack.semantic_search
    slack.fetch_ feishu.get_ feishu.list_ feishu.search_ feishu.fetch_ feishu.lookup_ feishu.read_
    internal.read_ internal.search_ internal.list_ internal.get_
    telegram.get_ wechat.get_ signal.list_ qq.list_ qq.search_ qq.fetch_ qq.get_ line.list_
    lark.get_ lark.list_ lark.search_ lark.fetch_ lark.lookup_ lark.read_
  )

  def research_access(operation) do
    cond do
      MapSet.member?(@research_contentless, operation) -> :contentless
      operation in @research_private_media -> :read_only
      operation in @research_excluded_reads -> :restricted
      true -> research_operation_access(operation)
    end
  end

  defp research_operation_access(operation) do
    provider = operation |> String.split(".", parts: 2) |> hd()

    description =
      if provider == "internal",
        do: manual_metadata(provider, operation),
        else: metadata(provider, operation)

    case description do
      {:ok, %{"safety" => "read"}} -> :read_only
      {:ok, _} -> :restricted
      {:error, :unsupported} -> unlisted_research_access(operation)
    end
  end

  defp unlisted_research_access(operation) do
    if Enum.any?(@unlisted_research_prefixes, &String.starts_with?(operation, &1)),
      do: :unlisted_read_name,
      else: :restricted
  end

  # The group message index runs only where `SalixAnalytics.SlackSemanticIndex`
  # is active (not production). Where it does not, its operations are left out
  # of the runtime API list and manual, so no agent is shown an operation that
  # can only fail. Dispatch metadata keeps them: a direct call still gets
  # `MessageSearch`'s own unavailable error. The registry is compile-time; this
  # filter runs per call.
  @message_index_operations ~w(slack.message_search slack.semantic_search)

  defp slack_operations do
    if message_index_active?(),
      do: @slack_operations,
      else: Enum.reject(@slack_operations, &(&1["name"] in @message_index_operations))
  end

  # Same test as `SalixIM.Provider.Slack.MessageSearch` before a search.
  defp message_index_active? do
    reader = SystemsRuntime.get_env(:salix_im, :slack_message_search_reader)

    is_atom(reader) and not is_nil(reader) and Code.ensure_loaded?(reader) and
      function_exported?(reader, :active?, 0) and reader.active?()
  end

  defp manual_entry(operation) do
    operation
    |> Map.take(@manual_keys)
  end
end
