# Plays one Operator lifecycle scenario through the product, in one BEAM.
#
# The product writes everything the AI colleague is given: `BridgeForTeams.Operators.hire/3`
# writes the Router's instructions, `/OPERATOR.md`, `/PLAN.md`, `/MEMORY.md` and the
# schedules; the reconcile outbox applies them; `SalixCluster.Schedules.fire/3` fires a
# schedule. The chat is the product's own provider code against a fake of the chat
# service's API: Telegram (`SalixIM.ProviderHTTP.handle_telegram_update/2`; the product
# treats every Telegram group as external) or Slack (`SalixIM.ProviderHTTP.handle_slack_event/4`
# with signed events; a channel is internal when all its members are of the workspace).
# Group Triage watches the group chats. The runner only chooses when things happen and
# records what the colleague did: every model call (text, tool calls, usage), every call
# to the chat service, every message as people saw it, and its files and skills after
# each step.
#
# Internal executor of `run-lifecycle.ts`. It accepts only a scenario that
# `ScenarioSchema` (`scenario.ts`) has parsed. Run from `systems/`:
#
#   MIX_ENV=test MIX_TEST_PARTITION=<n> mix run --no-start --no-compile \
#     <this file> --scenario <scenario.json> --out <observations.json> --llm mock|live
#
# `--llm live` reads LLM_API_KEY, LLM_BASE_URL, LLM_MODEL and LLM_PROTOCOL.

defmodule Lifecycle.Log do
  @moduledoc false
  # One process owns the record of the run: model calls, chat service calls and the
  # messages people saw.
  use Agent

  def start_link,
    do:
      Agent.start_link(
        fn -> %{llm: [], calls: [], sent: [], inflight: %{}, started: 0, last: now()} end,
        name: __MODULE__
      )

  def now, do: System.system_time(:millisecond)

  # A call in flight is keyed by a ref and names the process that made it: a process
  # that exits or is killed mid-call never reaches `llm_end/2`, and the call is then
  # recorded as abandoned (`reap/0`) instead of being waited for.
  def llm_begin(kind) do
    key = make_ref()
    call = %{pid: self(), kind: kind, at: now()}

    Agent.update(
      __MODULE__,
      &%{&1 | inflight: Map.put(&1.inflight, key, call), started: &1.started + 1, last: now()}
    )

    key
  end

  def llm_end(key, entry),
    do:
      Agent.update(
        __MODULE__,
        &%{&1 | inflight: Map.delete(&1.inflight, key), last: now(), llm: [entry | &1.llm]}
      )

  # Calls whose process is gone: recorded with what is known, and no longer waited for.
  def reap do
    Agent.get_and_update(__MODULE__, fn s ->
      {gone, alive} = Enum.split_with(s.inflight, fn {_k, c} -> not Process.alive?(c.pid) end)

      entries =
        for {_k, c} <- gone,
            do: %{
              kind: c.kind,
              at: c.at,
              ms: now() - c.at,
              error: "abandoned: the calling process exited before the call returned"
            }

      {length(alive),
       %{
         s
         | inflight: Map.new(alive),
           llm: Enum.reverse(entries) ++ s.llm,
           last: if(gone == [], do: s.last, else: now())
       }}
    end)
  end

  def call(entry, opts \\ []) do
    touch_last = Keyword.get(opts, :touch_last, true)

    Agent.update(__MODULE__, fn s ->
      %{s | last: if(touch_last, do: now(), else: s.last), calls: [entry | s.calls]}
    end)
  end

  # A message the colleague sent. `key` names it for a later edit (Slack's `ts`).
  def sent(entry), do: Agent.update(__MODULE__, &%{&1 | last: now(), sent: [entry | &1.sent]})

  def edited(key, text),
    do:
      Agent.update(__MODULE__, fn s ->
        %{
          s
          | last: now(),
            sent: Enum.map(s.sent, &if(&1.key == key, do: %{&1 | text: text}, else: &1))
        }
      end)

  def touch, do: Agent.update(__MODULE__, &%{&1 | last: now()})
  def state, do: Agent.get(__MODULE__, & &1)

  def mark, do: Agent.get(__MODULE__, &{length(&1.llm), length(&1.calls), length(&1.sent)})

  def since({llm_n, calls_n, sent_n}) do
    Agent.get(__MODULE__, fn s ->
      newer = fn list, n -> list |> Enum.take(length(list) - n) |> Enum.reverse() end

      {newer.(s.llm, llm_n), newer.(s.calls, calls_n),
       for(m <- newer.(s.sent, sent_n), do: Map.delete(m, :key))}
    end)
  end
end

defmodule Lifecycle.LLM do
  @moduledoc false
  # The `SalixAgent.LLM` implementation the node runs: the product's own (`SalixLlm.Provider`
  # live, `SalixAgent.LLM.Mock` for a contract run), recorded. Every dispatch of the node
  # (Router and Worker rounds, Group Triage, compaction, titles) passes through it.
  @behaviour SalixAgent.LLM

  # `mix run` loads a module on first use: load the inner one before asking what it
  # exports, or the first call would see none of its functions.
  defp inner, do: Code.ensure_loaded!(:persistent_term.get({__MODULE__, :inner}))

  @impl true
  def complete(messages, tools),
    do: record(:complete, messages, fn -> inner().complete(messages, tools) end)

  @impl true
  def complete(messages, tools, opts),
    do: record(:complete, messages, fn -> call3(inner(), :complete, [messages, tools, opts]) end)

  @impl true
  def complete_stream(messages, tools, on_delta),
    do: record(:stream, messages, fn -> inner().complete_stream(messages, tools, on_delta) end)

  @impl true
  def complete_stream(messages, tools, on_delta, opts),
    do:
      record(:stream, messages, fn ->
        inner().complete_stream(messages, tools, on_delta, opts)
      end)

  # No caller on main since handover stopped calling the model (#5881); kept for the
  # behaviour and recorded if a branch still calls it.
  @impl true
  def compact_context(messages, tools, opts) do
    mod = inner()

    if function_exported?(mod, :compact_context, 3),
      do: record(:compact, messages, fn -> mod.compact_context(messages, tools, opts) end),
      else: {:unsupported, :not_implemented}
  end

  @impl true
  def request_config(opts) do
    mod = inner()

    # As `SalixAgent.LLM.request_config/2`: without one the provider encodes at dispatch.
    if function_exported?(mod, :request_config, 1),
      do: mod.request_config(opts),
      else: {:neutral, nil}
  end

  defp call3(mod, fun, args) do
    if function_exported?(mod, fun, 3),
      do: apply(mod, fun, args),
      else: apply(mod, fun, Enum.take(args, 2))
  end

  defp record(kind, messages, fun) do
    started = Lifecycle.Log.now()
    key = Lifecycle.Log.llm_begin(kind)

    try do
      result = fun.()

      Lifecycle.Log.llm_end(
        key,
        %{kind: kind, at: started, ms: Lifecycle.Log.now() - started}
        |> Map.merge(shape(result))
        |> with_triage_decision()
        |> Map.put(:tool_results, tool_results(messages))
      )

      result
    rescue
      error ->
        Lifecycle.Log.llm_end(key, %{
          kind: kind,
          at: started,
          ms: Lifecycle.Log.now() - started,
          error: Exception.message(error)
        })

        reraise error, __STACKTRACE__
    catch
      class, reason ->
        Lifecycle.Log.llm_end(key, %{
          kind: kind,
          at: started,
          ms: Lifecycle.Log.now() - started,
          error: "#{class}: " <> inspect(reason, limit: 10, printable_limit: 300)
        })

        :erlang.raise(class, reason, __STACKTRACE__)
    end
  end

  # What the tools of the previous round returned: the tool messages at the end of the
  # request, as the model read them (a member listing, a file, an error).
  defp tool_results(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(is_map(&1) and (&1["role"] || &1[:role]) in ["tool", :tool]))
    |> Enum.reverse()
    |> Enum.map(fn m ->
      content = m["content"] || m[:content]
      content = if is_binary(content), do: content, else: inspect(content, limit: 50)
      %{name: m["tool_name"] || m[:tool_name], content: String.slice(content, 0, 4000)}
    end)
  end

  # The node encodes most requests for the provider (`{:encoded_provider_request, protocol,
  # body}`); a chat-completions body names each tool result by its call id.
  defp tool_results({:encoded_provider_request, _protocol, body}) when is_binary(body) do
    with {:ok, %{"messages" => messages}} when is_list(messages) <- Jason.decode(body) do
      names =
        for %{"tool_calls" => calls} when is_list(calls) <- messages,
            %{"id" => id} = call <- calls,
            into: %{} do
          name = get_in(call, ["function", "name"])

          resolved =
            if name == "call" do
              case get_in(call, ["function", "arguments"]) do
                raw when is_binary(raw) ->
                  case Jason.decode(raw) do
                    {:ok, %{"tool" => inner}} when is_binary(inner) -> inner
                    _ -> name
                  end

                %{"tool" => inner} when is_binary(inner) ->
                  inner

                _ ->
                  name
              end
            else
              name
            end

          {id, resolved}
        end

      messages
      |> Enum.map(fn
        %{"role" => "tool"} = m -> Map.put(m, "tool_name", names[m["tool_call_id"]])
        m -> m
      end)
      |> tool_results()
    else
      _ -> []
    end
  end

  defp tool_results(_messages), do: []

  # Group Triage answers with one JSON decision (`SalixIM.GroupTriage`): its `kind`
  # (`silence` or `wake` for an AI colleague's group; the others in older trees).
  @triage_kinds ~w(silence wake reaction reply delegate)

  defp with_triage_decision(%{kind: :complete, text: text} = entry) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{"kind" => decision}} when decision in @triage_kinds ->
        Map.put(entry, :triage_decision, decision)

      _ ->
        entry
    end
  end

  defp with_triage_decision(entry), do: entry

  defp shape({:assistant, text, calls}), do: assistant(text, calls, [])
  defp shape({:assistant, text, calls, meta}), do: assistant(text, calls, [meta])
  defp shape({:assistant, text, calls, meta, trace}), do: assistant(text, calls, [meta, trace])
  defp shape({:final, text}), do: %{text: text, tool_calls: []}
  defp shape({:final, text, meta}), do: %{text: text, tool_calls: [], usage: usage([meta])}

  defp shape({:final, text, meta, trace}),
    do: %{text: text, tool_calls: [], usage: usage([meta, trace])}

  defp shape({:ok, _items, meta}), do: %{text: "", tool_calls: [], usage: usage([meta])}
  defp shape({:error, meta}), do: %{error: inspect(meta, limit: 20, printable_limit: 500)}
  defp shape(other), do: %{error: "unrecognized result " <> inspect(other, limit: 5)}

  # A Router reaches most tools through one `call` tool (`{"tool": name, "params": ...}`):
  # the recorded name is the tool it called.
  defp assistant(text, calls, metas) do
    %{
      text: text || "",
      tool_calls:
        for c <- calls || [] do
          name = c[:name] || c["name"]
          args = c[:args] || c["args"] || %{}

          if name == "call" and is_binary(args["tool"]),
            do: %{name: args["tool"], args: args["params"] || %{}},
            else: %{name: name, args: args}
        end,
      usage: usage(metas)
    }
  end

  # The usage a provider reported, from the provider or the trace metadata.
  defp usage(metas) do
    u =
      Enum.find_value(metas, %{}, fn
        %{} = meta -> meta["usage"] || meta[:usage]
        _ -> nil
      end)

    pick = fn keys -> Enum.find_value(keys, 0, &Map.get(u, &1)) end

    %{
      input: pick.(["input_tokens", :input_tokens, "prompt_tokens", :prompt_tokens]),
      output: pick.(["output_tokens", :output_tokens, "completion_tokens", :completion_tokens]),
      cache_read:
        pick.([
          "cache_read_input_tokens",
          :cache_read_input_tokens,
          "cache_read_tokens",
          :cache_read_tokens,
          "prompt_cache_hit_tokens"
        ]),
      cache_write:
        pick.([
          "cache_write_input_tokens",
          :cache_write_input_tokens,
          "cache_write_tokens",
          :cache_write_tokens
        ])
    }
  end
end

defmodule Lifecycle.HTTP do
  @moduledoc false
  # Request params of a fake chat service: query, form or JSON body.
  import Plug.Conn

  def params(conn) do
    conn = fetch_query_params(conn)
    {:ok, raw, conn} = read_body(conn, length: 20_000_000)

    body =
      case {raw, get_req_header(conn, "content-type")} do
        {"", _} ->
          %{}

        {raw, [type | _]} ->
          cond do
            String.starts_with?(type, "application/json") ->
              Jason.decode!(raw)

            String.starts_with?(type, "application/x-www-form-urlencoded") ->
              URI.decode_query(raw)

            true ->
              %{"_raw_bytes" => byte_size(raw)}
          end

        _ ->
          %{}
      end

    {conn, Map.merge(conn.query_params, body)}
  end

  def json(conn, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))

  def start!(plug, state) do
    {:ok, _} = Application.ensure_all_started(:bandit)

    {:ok, pid} =
      Bandit.start_link(plug: {plug, state}, ip: {127, 0, 0, 1}, port: 0, startup_log: false)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end

defmodule Lifecycle.FakeTelegram do
  @moduledoc false
  # The Telegram Bot API the Telegram connect talks to. It answers what the provider asks
  # and records every call.
  @behaviour Plug

  # Strictly read-only Telegram Bot API queries skipped from `provider_calls` (matches
  # `READ_ONLY_PROVIDER_CALLS` in `scoring.ts`).
  @quiet ~w(getMe getMyCommands getChat getChatMember getChatMembersCount getChatAdministrators
            getFile getUpdates)
  # Background setup writes: still recorded in `provider_calls` so `noChannelWrite` sees them,
  # but do not extend the settle quiet window.
  @no_quiet_extend ~w(setMyCommands deleteMyCommands)

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, %{bot: bot, chats: chats}) do
    {conn, params} = Lifecycle.HTTP.params(conn)
    method = List.last(conn.path_info)
    at = Lifecycle.Log.now()
    result = answer(method, params, bot, chats, at)

    unless method in @quiet do
      Lifecycle.Log.call(%{at: at, method: method, params: params},
        touch_last: method not in @no_quiet_extend
      )
    end

    if method in ["sendMessage", "sendDocument", "sendPhoto"] do
      Lifecycle.Log.sent(%{
        key: nil,
        at: at,
        chat_id: to_string(params["chat_id"]),
        text: to_string(params["text"] || params["caption"] || ""),
        thread: nil
      })
    end

    Lifecycle.HTTP.json(conn, %{ok: true, result: result})
  end

  defp chat(chats, id),
    do:
      Enum.find(
        chats,
        %{"id" => id, "type" => "private"},
        &(to_string(&1["id"]) == to_string(id))
      )

  defp answer("getMe", _p, bot, _chats, _at),
    do:
      Map.merge(bot, %{
        "is_bot" => true,
        "can_join_groups" => true,
        "can_read_all_group_messages" => true
      })

  defp answer("getUpdates", _p, _bot, _chats, _at), do: []
  defp answer("getChat", p, _bot, chats, _at), do: chat(chats, p["chat_id"])

  defp answer(method, p, bot, chats, at)
       when method in ["sendMessage", "sendDocument", "sendPhoto"],
       do: %{
         "message_id" => rem(at, 1_000_000_000),
         "date" => div(at, 1000),
         "chat" => chat(chats, p["chat_id"]),
         "from" => Map.put(bot, "is_bot", true),
         "text" => p["text"] || p["caption"] || ""
       }

  defp answer("editMessageText", p, bot, _chats, at),
    do: %{
      "message_id" => p["message_id"],
      "date" => div(at, 1000),
      "from" => bot,
      "text" => p["text"]
    }

  defp answer(_method, _p, _bot, _chats, _at), do: true
end

defmodule Lifecycle.FakeSlack do
  @moduledoc false
  # The Slack Web API the Slack connect talks to (`:slack_api_base_url`): one workspace,
  # its people, its channels (a shared one has another workspace's member), private
  # chats, and every message in them, so the product's live reads (`conversations.*`)
  # see what people and the colleague wrote. It records every call.
  @behaviour Plug
  use Agent

  # Strictly read-only Slack Web API queries skipped from `provider_calls` (matches
  # `READ_ONLY_PROVIDER_CALLS` in `scoring.ts`).
  @quiet ~w(auth.test team.info bots.info users.info users.list users.lookupByEmail
            users.conversations conversations.info conversations.members
            conversations.history conversations.replies conversations.list
            files.info chat.getPermalink)
  # Background setup/auth writes: still recorded in `provider_calls` so `noChannelWrite` sees
  # them, but do not extend the settle quiet window.
  @no_quiet_extend ~w(oauth.v2.access apps.manifest.update)

  # `world`: %{team, bot, users: %{id => user}, channels: %{id => channel}}
  def start_link(world),
    do: Agent.start_link(fn -> Map.merge(world, %{messages: %{}, seq: 0}) end, name: __MODULE__)

  def put_users(users), do: Agent.update(__MODULE__, &%{&1 | users: users})

  def dm_id("U" <> rest), do: "D" <> rest

  # A message a person wrote; returns its `ts`.
  # A chat's messages, newest first.
  def messages(channel), do: Agent.get(__MODULE__, &Map.get(&1.messages, channel, []))

  def channel_audiences(chats) do
    w = world()
    team_id = w.team["id"]

    for {key, c} <- chats, into: %{} do
      case Map.get(w.channels, c["id"]) do
        nil ->
          {key, "unknown"}

        ch ->
          member_ids = Map.get(ch, "members")

          audience =
            cond do
              ch["external"] == true ->
                "external"

              not is_list(member_ids) ->
                "unknown"

              Enum.any?(member_ids, fn uid ->
                case Map.get(w.users, uid) do
                  %{"team_id" => tid} when is_binary(tid) and tid != "" -> tid != team_id
                  _ -> false
                end
              end) ->
                "external"

              Enum.any?(member_ids, fn uid ->
                case Map.get(w.users, uid) do
                  %{"team_id" => tid} when is_binary(tid) and tid != "" -> false
                  _ -> true
                end
              end) ->
                "unknown"

              true ->
                "internal"
            end

          {key, audience}
      end
    end
  end

  def post(channel, user, text, thread_ts \\ nil) do
    Agent.get_and_update(__MODULE__, fn s ->
      ts = ts(s.seq + 1)

      message = %{
        "ts" => ts,
        "user" => user,
        "text" => text,
        "thread_ts" => thread_ts,
        "type" => "message"
      }

      {ts,
       %{
         s
         | seq: s.seq + 1,
           messages: Map.update(s.messages, channel, [message], &[message | &1])
       }}
    end)
  end

  defp ts(seq),
    do: "#{div(Lifecycle.Log.now(), 1000)}.#{String.pad_leading(to_string(seq), 6, "0")}"

  @impl true
  def init(opts), do: opts

  @impl true
  # The upload URL `files.getUploadURLExternal` hands out: Slack takes the bytes there.
  def call(%{path_info: ["upload", file_id]} = conn, _opts) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 64_000_000)

    Lifecycle.Log.call(%{
      at: Lifecycle.Log.now(),
      method: "upload",
      params: %{"file_id" => file_id, "bytes" => byte_size(raw)}
    })

    Plug.Conn.send_resp(conn, 200, "OK - #{byte_size(raw)}")
  end

  def call(conn, _opts) do
    {conn, params} = Lifecycle.HTTP.params(conn)
    method = List.last(conn.path_info)
    at = Lifecycle.Log.now()

    unless method in @quiet do
      Lifecycle.Log.call(%{at: at, method: method, params: params},
        touch_last: method not in @no_quiet_extend
      )
    end

    Lifecycle.HTTP.json(conn, Map.put_new(answer(method, params, at), "ok", true))
  end

  defp world, do: Agent.get(__MODULE__, & &1)

  defp answer("oauth.v2.access", _p, _at) do
    w = world()

    %{
      "access_token" => "xoxb-lifecycle-fake",
      "token_type" => "bot",
      "scope" =>
        "app_mentions:read,channels:history,channels:read,chat:write,groups:history,groups:read," <>
          "im:history,im:read,im:write,mpim:history,mpim:read,reactions:read,reactions:write," <>
          "users:read,users:read.email,team:read,files:read",
      "bot_user_id" => w.bot["user_id"],
      "app_id" => w.bot["app_id"],
      "team" => w.team,
      "authed_user" => %{"id" => w.bot["user_id"]}
    }
  end

  defp answer("auth.test", _p, _at) do
    w = world()

    %{
      "url" => "https://#{w.team["id"]}.slack.example/",
      "team" => w.team["name"],
      "team_id" => w.team["id"],
      "user" => w.bot["name"],
      "user_id" => w.bot["user_id"],
      "bot_id" => w.bot["bot_id"],
      "is_enterprise_install" => false
    }
  end

  defp answer("bots.info", _p, _at) do
    w = world()

    %{
      "bot" => %{
        "id" => w.bot["bot_id"],
        "user_id" => w.bot["user_id"],
        "app_id" => w.bot["app_id"],
        "name" => w.bot["name"],
        "deleted" => false
      }
    }
  end

  defp answer("team.info", _p, _at), do: %{"team" => world().team}

  defp answer("users.info", p, _at) do
    w = world()

    case Map.get(w.users, p["user"]) do
      nil -> %{"ok" => false, "error" => "user_not_found"}
      user -> %{"user" => user}
    end
  end

  defp answer("users.lookupByEmail", p, _at) do
    email = String.downcase(to_string(p["email"]))

    case Enum.find(
           Map.values(world().users),
           &(String.downcase(&1["profile"]["email"] || "") == email)
         ) do
      nil -> %{"ok" => false, "error" => "users_not_found"}
      user -> %{"user" => user}
    end
  end

  defp answer("users.list", _p, _at),
    do: %{"members" => Map.values(world().users), "response_metadata" => %{"next_cursor" => ""}}

  defp answer("conversations.open", p, _at) do
    user = p["users"] |> to_string() |> String.split(",") |> List.first()
    %{"channel" => %{"id" => dm_id(user), "is_im" => true, "user" => user}}
  end

  defp answer("conversations.info", p, _at), do: %{"channel" => channel(p["channel"])}

  defp answer("conversations.members", p, _at),
    do: %{"members" => members(p["channel"]), "response_metadata" => %{"next_cursor" => ""}}

  defp answer(method, _p, _at) when method in ["conversations.list", "users.conversations"],
    do: %{
      "channels" => Enum.map(Map.keys(world().channels), &channel/1),
      "response_metadata" => %{"next_cursor" => ""}
    }

  defp answer("conversations.history", p, _at) do
    roots =
      world().messages
      |> Map.get(p["channel"], [])
      |> Enum.filter(&(&1["thread_ts"] in [nil, &1["ts"]]))
      |> Enum.map(&with_replies(p["channel"], &1))

    %{"messages" => roots, "has_more" => false, "response_metadata" => %{"next_cursor" => ""}}
  end

  defp answer("conversations.replies", p, _at) do
    thread = p["ts"]

    messages =
      world().messages
      |> Map.get(p["channel"], [])
      |> Enum.filter(&(&1["ts"] == thread or &1["thread_ts"] == thread))
      |> Enum.reverse()

    %{"messages" => messages, "has_more" => false, "response_metadata" => %{"next_cursor" => ""}}
  end

  defp answer("chat.postMessage", p, at) do
    w = world()
    channel = to_string(p["channel"])
    # A private chat may be addressed by the person's user id.
    channel = if String.starts_with?(channel, "U"), do: dm_id(channel), else: channel
    thread = p["thread_ts"]
    text = to_string(p["text"] || "")

    blocks =
      case p["blocks"] do
        b when is_binary(b) -> Jason.decode!(b)
        b when is_list(b) -> b
        _ -> nil
      end

    ts =
      Agent.get_and_update(__MODULE__, fn s ->
        ts = ts(s.seq + 1)

        message = %{
          "ts" => ts,
          "user" => w.bot["user_id"],
          "bot_id" => w.bot["bot_id"],
          "text" => text,
          "blocks" => blocks,
          "thread_ts" => thread,
          "type" => "message"
        }

        {ts,
         %{
           s
           | seq: s.seq + 1,
             messages: Map.update(s.messages, channel, [message], &[message | &1])
         }}
      end)

    Lifecycle.Log.sent(%{key: ts, at: at, chat_id: channel, text: text, thread: thread})

    %{
      "channel" => channel,
      "ts" => ts,
      "message" => %{
        "ts" => ts,
        "text" => text,
        "user" => w.bot["user_id"],
        "bot_id" => w.bot["bot_id"]
      }
    }
  end

  defp answer("chat.update", p, _at) do
    text = to_string(p["text"] || "")

    blocks =
      case p["blocks"] do
        b when is_binary(b) -> Jason.decode!(b)
        b when is_list(b) -> b
        _ -> nil
      end

    Agent.update(__MODULE__, fn s ->
      messages =
        Map.update(s.messages, p["channel"], [], fn list ->
          Enum.map(list, fn m ->
            if m["ts"] == p["ts"],
              do: m |> Map.put("text", text) |> Map.put("blocks", blocks || m["blocks"]),
              else: m
          end)
        end)

      %{s | messages: messages}
    end)

    Lifecycle.Log.edited(p["ts"], text)
    %{"channel" => p["channel"], "ts" => p["ts"], "text" => text}
  end

  defp answer("files.getUploadURLExternal", p, at) do
    id = "F#{rem(at, 1_000_000_000)}"
    %{"upload_url" => "#{world().url}/upload/#{id}", "file_id" => id, "filename" => p["filename"]}
  end

  # A shared file reaches its channel as a message with its comment.
  defp answer("files.completeUploadExternal", p, at) do
    files =
      case p["files"] do
        list when is_list(list) -> list
        json when is_binary(json) -> Jason.decode!(json)
        _ -> []
      end

    channel = to_string(p["channel_id"] || p["channel"] || "")
    titles = Enum.map_join(files, "、", &to_string(&1["title"] || &1["id"]))

    if channel != "" do
      text = to_string(p["initial_comment"] || "")

      Lifecycle.Log.sent(%{
        key: nil,
        at: at,
        chat_id: channel,
        text: String.trim("#{text}\n[文件] #{titles}"),
        thread: p["thread_ts"]
      })
    end

    %{"files" => for(f <- files, do: %{"id" => f["id"], "title" => f["title"]})}
  end

  defp answer("chat.getPermalink", p, _at),
    do: %{"permalink" => "https://slack.example/archives/#{p["channel"]}/p#{p["message_ts"]}"}

  defp answer(_method, _p, _at), do: %{}

  defp with_replies(channel, root) do
    replies =
      world().messages
      |> Map.get(channel, [])
      |> Enum.count(&(&1["thread_ts"] == root["ts"] and &1["ts"] != root["ts"]))

    if replies > 0,
      do: Map.merge(root, %{"reply_count" => replies, "thread_ts" => root["ts"]}),
      else: root
  end

  defp members(id) do
    w = world()

    case Map.get(w.channels, id) do
      %{"members" => members} -> members
      nil -> ["U" <> String.trim_leading(id, "D"), w.bot["user_id"]]
    end
  end

  defp channel("D" <> rest = id),
    do: %{"id" => id, "is_im" => true, "user" => "U" <> rest, "is_member" => true}

  defp channel(id) do
    c = Map.fetch!(world().channels, id)

    %{
      "id" => id,
      "name" => c["name"],
      "is_channel" => true,
      "is_private" => false,
      "is_member" => true,
      "is_archived" => false,
      "is_ext_shared" => c["external"] == true,
      "is_shared" => c["external"] == true,
      "num_members" => length(c["members"])
    }
  end
end

defmodule Lifecycle.Runner do
  @moduledoc false
  import Ecto.Query

  alias BridgeForTeams.{Accounts, Memberships, Operators, Orgs, Repo}
  alias BridgeForTeams.Salix.{Erpc, Reconciler}
  alias BridgeForTeams.Schema.Project

  @slack_signing_secret "lifecycle-fake-slack-signing-secret"

  def main(argv) do
    {opts, _rest, _bad} =
      OptionParser.parse(argv, strict: [scenario: :string, out: :string, llm: :string])

    scenario = opts[:scenario] |> File.read!() |> Jason.decode!()
    llm = opts[:llm] || "mock"
    surface = if scenario["slack"], do: "slack", else: "telegram"
    {:ok, _} = Lifecycle.Log.start_link()

    boot!(scenario, surface, llm)
    model = configure_model!(llm)

    ctx = company!(scenario, surface)
    started = Lifecycle.Log.now()

    header = %{
      scenario: scenario["name"],
      surface: surface,
      baseline: System.get_env("LIFECYCLE_BASELINE"),
      # How this node differs from a node of the product's default configuration.
      environment: [
        "group_triage_worker on (test config: off)",
        "session_history_enabled on (test config: off)",
        "session-work recovery sweep on, schedule sweeper off (test config: both off; schedules fire when the scenario says)",
        "chat surface is a fake #{surface} API; Slack group triage enabled for the tenant (product default: per tenant, off)",
        "SQL sandbox ownership timeout infinite (test config: 120 s)"
      ],
      memory_paths: scenario["memoryPaths"],
      llm: llm,
      model: model,
      started_at: started
    }

    # Each step is appended as it ends, so a run that is stopped keeps its steps.
    journal = opts[:out] <> ".jsonl"
    File.write!(journal, Jason.encode!(%{header: header}) <> "\n")

    {observations, ctx} =
      Enum.map_reduce(scenario["steps"], ctx, fn step, ctx ->
        IO.puts(:stderr, "[lifecycle] #{step["id"]} #{step["do"]}")
        mark = Lifecycle.Log.mark()
        started_before = Lifecycle.Log.state().started
        handed_before = handed_over_through(ctx)
        audiences_at_send = channel_audiences(ctx)
        step_started = Lifecycle.Log.now()

        {ctx, result} =
          case unmet(step, ctx) do
            nil ->
              try do
                run_step(step, ctx)
              rescue
                error -> {ctx, %{error: Exception.format(:error, error, __STACKTRACE__)}}
              end

            reason ->
              {ctx, %{skipped: reason}}
          end

        unless Map.has_key?(result, :skipped), do: settle(step, llm, started_before, ctx)

        {llm_calls, provider_calls, sent} = Lifecycle.Log.since(mark)

        ctx =
          Map.update(
            ctx,
            :sent_by_step,
            %{step["id"] => Enum.map(sent, & &1.chat_id)},
            &Map.put(&1, step["id"], Enum.map(sent, fn s -> s.chat_id end))
          )

        {batches, triage_batches_error} = triage_batches(ctx, step_started)

        observation = %{
          step_id: step["id"],
          started_at: step_started,
          ended_at: Lifecycle.Log.now(),
          result: result,
          llm: llm_calls,
          provider_calls: provider_calls,
          sent: sent,
          handovers: handovers(handed_before, handed_over_through(ctx)),
          status: operator_status(ctx),
          probation: probation_facts(ctx),
          triage_batches: batches,
          triage_batches_error: triage_batches_error,
          channel_audiences: audiences_at_send,
          workspace: workspace(ctx)
        }

        File.write!(
          journal,
          Jason.encode!(%{step: observation, operator: operator_facts(ctx)}) <> "\n",
          [:append]
        )

        {observation, ctx}
      end)

    out =
      Map.merge(header, %{
        ended_at: Lifecycle.Log.now(),
        operator: operator_facts(ctx),
        steps: observations
      })

    File.write!(opts[:out], Jason.encode!(out, pretty: true))
    IO.puts(:stderr, "[lifecycle] wrote #{opts[:out]}")
  end

  # ---- boot ----

  defp boot!(scenario, surface, llm) do
    # Group Triage claims and evaluates the watched group chats' batches. The test
    # configuration leaves its worker off for unit tests; this node runs it.
    Application.put_env(:salix_web, :group_triage_worker, true)
    # The colleague's `history.*` tools read its session history, as in production; the
    # test configuration turns it off for unit tests.
    Application.put_env(:salix_agent, :session_history_enabled, true)

    # The test repos use the SQL sandbox pool; this node is one long run, not a test.
    for {app, repo} <- [
          bridge_for_teams_core: BridgeForTeams.Repo,
          billing_core: BillingCore.Repo
        ] do
      Application.put_env(
        app,
        repo,
        Keyword.put(Application.get_env(app, repo, []), :ownership_timeout, :infinity)
      )
    end

    inner = if llm == "live", do: SalixLlm.Provider, else: SalixAgent.LLM.Mock
    :persistent_term.put({Lifecycle.LLM, :inner}, inner)

    {:ok, _} = Application.ensure_all_started(:salix_web)
    {:ok, _} = Application.ensure_all_started(:bridge_for_teams_core)
    SalixStore.RepoTestSetup.ensure!()
    {:ok, _} = Application.ensure_all_started(:billing_core)

    unless Process.whereis(BillingCore.Repo), do: {:ok, _} = BillingCore.Repo.start_link()

    for repo <- [BridgeForTeams.Repo, BillingCore.Repo] do
      Ecto.Adapters.SQL.Sandbox.mode(repo, :auto)
    end

    Application.put_env(:salix_agent, :llm, Lifecycle.LLM)

    # Production runs the session-work recovery sweep (it wakes a session whose wake was
    # lost); the test configuration turns `:salix_cluster` work off, scheduler included.
    # The runner starts the recovery side only: schedules still fire when the scenario
    # says so.
    unless System.get_env("LIFECYCLE_NO_RECOVERY"),
      do: {:ok, _} = SalixCluster.Recovery.start_link([])

    # Wake and recovery problems are logged as warnings.
    Logger.configure(level: :warning)

    if Application.get_env(:salix_store, :start_repo, false),
      do: {:ok, _} = SalixCluster.SessionWorkNotificationListener.start_link([])

    if llm == "mock", do: SalixAgent.LLM.Mock.script([])
    SalixStore.S3.Fake.reset()

    case surface do
      "telegram" ->
        t = scenario["telegram"]

        url =
          Lifecycle.HTTP.start!(Lifecycle.FakeTelegram, %{
            bot: t["bot"],
            chats: for(c <- t["chats"], do: Map.take(c, ["id", "type", "title"]))
          })

        Application.put_env(:salix_im, :telegram_api_base_url, url)

      "slack" ->
        s = scenario["slack"]

        {:ok, _} =
          Lifecycle.FakeSlack.start_link(%{
            team: s["team"],
            bot: s["bot"],
            users: %{},
            channels: %{}
          })

        url = Lifecycle.HTTP.start!(Lifecycle.FakeSlack, %{})
        Agent.update(Lifecycle.FakeSlack, &Map.put(&1, :url, url))
        Application.put_env(:salix_im, :slack_api_base_url, url <> "/api")
    end
  end

  defp configure_model!("live") do
    model = System.fetch_env!("LLM_MODEL")
    protocol = System.get_env("LLM_PROTOCOL", "chat_completions")

    # The model's real context window; the kernel hands a session over near its end.
    context = String.to_integer(System.fetch_env!("LLM_CONTEXT_TOKENS"))

    # A lower soft cap makes the kernel hand a session over in the middle of a long turn
    # (`SalixAgent.Handover`'s `context_cap`), as production does on a long one.
    if cap = System.get_env("LIFECYCLE_HANDOVER_CAP") do
      Application.put_env(:salix_agent, :handover,
        context_cap: [{context, String.to_integer(cap)}]
      )
    end

    platform_model!(
      %{
        "api_key" => System.fetch_env!("LLM_API_KEY"),
        "base_url" => System.fetch_env!("LLM_BASE_URL"),
        "protocol" => protocol,
        "models" => [model]
      },
      context
    )

    %{
      model: model,
      base_url: System.fetch_env!("LLM_BASE_URL"),
      protocol: protocol,
      context_tokens: context,
      handover_cap:
        System.get_env("LIFECYCLE_HANDOVER_CAP") &&
          String.to_integer(System.get_env("LIFECYCLE_HANDOVER_CAP"))
    }
  end

  defp configure_model!(_mock) do
    platform_model!(
      %{
        "api_key" => "sk-lifecycle-mock-0000000000",
        "base_url" => "http://127.0.0.1:1/v1",
        "protocol" => "chat_completions",
        "models" => ["lifecycle-mock"]
      },
      nil
    )

    %{
      model: "lifecycle-mock",
      base_url: nil,
      protocol: "mock",
      context_tokens: nil,
      handover_cap: nil
    }
  end

  # The platform model both tiers run, as a deployment configures it.
  defp platform_model!(attrs, context_tokens) do
    {:ok, profile} =
      SalixAgent.AccountPool.create(
        SalixAgent.AccountPool.platform_tenant(),
        Map.merge(%{"credential_kind" => "provider_api_key", "source" => "custom"}, attrs)
      )

    entry =
      %{"profile_id" => profile["id"], "model" => hd(attrs["models"])}
      |> then(&if(context_tokens, do: Map.put(&1, "context_tokens", context_tokens), else: &1))

    {:ok, _} =
      SalixAgent.PlatformModels.put(%{"tiers" => %{"router" => entry, "worker" => entry}})

    :ok
  end

  # ---- the company ----

  defp company!(scenario, surface) do
    c = scenario["company"]
    # Unique across runs: the test databases outlive one run.
    n = "#{System.system_time(:millisecond)}#{System.unique_integer([:positive])}"
    {:ok, org} = Orgs.create_org(%{"name" => c["name"], "slug" => "lifecycle-#{n}"})

    people =
      for p <- c["people"], into: %{} do
        email = String.replace(p["email"], "@", "+#{n}@")
        {:ok, user} = Accounts.create_user(%{"email" => email, "name" => p["name"]})

        if p["orgRole"] do
          {:ok, _} = Memberships.put_org_member(org.id, user.id, p["orgRole"])
        end

        {p["key"],
         %{user: user, email: email, name: p["name"], telegram: p["telegram"], slack: p["slack"]}}
      end

    drain!()
    org = Repo.reload!(org)

    chats =
      case surface do
        "telegram" -> Map.new(scenario["telegram"]["chats"], &{&1["key"], &1})
        "slack" -> Map.new(scenario["slack"]["channels"], &{&1["key"], &1})
      end

    ctx = %{
      scenario: scenario,
      surface: surface,
      org: org,
      people: people,
      chats: chats,
      update_id: 1000,
      message_id: 100,
      project: nil,
      router: nil,
      connect: nil,
      predecessor: nil
    }

    if surface == "slack", do: slack_world!(ctx)
    ctx
  end

  # The Slack workspace's people (by the CFT accounts' emails) and channels. A shared
  # channel holds every member of the company and the people of other workspaces.
  defp slack_world!(ctx) do
    s = ctx.scenario["slack"]

    users =
      for {_key, p} <- ctx.people, into: %{} do
        {p.slack["id"],
         %{
           "id" => p.slack["id"],
           "team_id" => p.slack["team"] || s["team"]["id"],
           "name" => p.name,
           "real_name" => p.name,
           "is_bot" => false,
           "deleted" => false,
           "tz" => ctx.scenario["company"]["timezone"],
           "profile" => %{"email" => p.email, "real_name" => p.name, "display_name" => p.name}
         }}
      end

    bot = s["bot"]

    users =
      Map.put(users, bot["user_id"], %{
        "id" => bot["user_id"],
        "team_id" => s["team"]["id"],
        "name" => bot["name"],
        "real_name" => bot["name"],
        "is_bot" => true,
        "deleted" => false,
        "profile" => %{"bot_id" => bot["bot_id"], "real_name" => bot["name"]}
      })

    internal = for {_k, p} <- ctx.people, is_nil(p.slack["team"]), do: p.slack["id"]
    external = for {_k, p} <- ctx.people, p.slack["team"], do: p.slack["id"]

    channels =
      for c <- s["channels"], into: %{} do
        members = internal ++ if(c["external"], do: external, else: []) ++ [bot["user_id"]]
        {c["id"], Map.put(c, "members", members)}
      end

    Lifecycle.FakeSlack.put_users(users)
    Agent.update(Lifecycle.FakeSlack, &%{&1 | channels: channels})
  end

  # A step that answers something an earlier step should have produced (a lead's yes to
  # a draft) is not taken when that step sent nothing to the person: its line would
  # answer some other question. `onlyIf.sentTo` is a person key (their private chat)
  # or a chat key.
  defp unmet(%{"onlyIf" => %{"step" => id, "sentTo" => to}}, ctx) do
    chat =
      case ctx.people[to] do
        nil -> Map.fetch!(ctx.chats, to)["id"]
        person -> dm_chat_id(ctx, person)
      end

    case Map.get(Map.get(ctx, :sent_by_step, %{}), id) do
      nil -> "step #{id} did not run"
      chats -> if chat in chats, do: nil, else: "step #{id} sent nothing to #{to}"
    end
  end

  defp unmet(_step, _ctx), do: nil

  defp dm_chat_id(%{surface: "slack"}, person), do: Lifecycle.FakeSlack.dm_id(person.slack["id"])
  defp dm_chat_id(_ctx, person), do: to_string(person.telegram["id"])

  # ---- steps ----

  defp run_step(%{"do" => "hire"}, ctx) do
    o = ctx.scenario["operator"]
    owner = ctx.people[o["hiredBy"]].user

    {:ok, project} =
      Operators.hire(ctx.org, owner, %{
        "name" => o["name"],
        "role_template" => o["roleTemplate"],
        "charter" => o["charter"],
        "lead_user_id" => ctx.people[o["lead"]].user.id,
        "probation_days" => o["probationDays"],
        "timezone" => ctx.scenario["company"]["timezone"]
      })

    drain!()
    project = Repo.reload!(project)
    router = router(project)

    {%{ctx | project: project, router: router},
     %{project_id: project.id, router_agent_id: router.salix_agent_id}}
  end

  defp run_step(%{"do" => "connect_chat"}, %{surface: "telegram"} = ctx) do
    owner = ctx.people[ctx.scenario["operator"]["hiredBy"]].user
    token = "#{ctx.scenario["telegram"]["bot"]["id"]}:lifecycle-fake-token"

    {:ok, _} =
      BridgeForTeamsWeb.DashboardSwarmConnections.create_telegram(
        ctx.org,
        owner,
        ctx.project,
        "admin",
        %{"bot_token" => token}
      )

    {:ok, [connect | _]} =
      SalixIM.ProviderConnects.list_group_im_connects(ctx.project.salix_group_id, "telegram")

    group_ids = for {_k, c} <- ctx.chats, do: to_string(c["id"])

    # An admin allows the groups and the private chats of the company's members.
    member_dms =
      for {_k, p} <- ctx.people, p.user && member?(ctx, p), do: to_string(p.telegram["id"])

    {:ok, _} =
      BridgeForTeamsWeb.DashboardSwarmConnections.update_telegram_chats(
        ctx.org,
        owner,
        ctx.project,
        "admin",
        connect["connect_id"],
        %{"allowed_chat_ids" => group_ids ++ member_dms}
      )

    added = watch_groups!(ctx, connect["connect_id"], owner, group_ids)
    drain!()
    {%{ctx | connect: connect["connect_id"]}, %{connect_id: connect["connect_id"], triage: added}}
  end

  # An admin creates the Slack app connect and installs it (OAuth), which starts the
  # colleague's Day 1 (`Salix.Bindings.Operators.connect_ready/3`), and turns Slack
  # group triage on for the organization and its channels.
  defp run_step(%{"do" => "connect_chat"}, %{surface: "slack"} = ctx) do
    s = ctx.scenario["slack"]
    owner = ctx.people[ctx.scenario["operator"]["hiredBy"]].user
    tenant = ctx.org.salix_tenant_id
    group = ctx.project.salix_group_id

    {:ok, created} =
      SalixIM.ProviderConnects.create_slack_im_connect(tenant, group, %{
        "app_id" => s["bot"]["app_id"],
        "app_name" => s["bot"]["name"],
        "client_id" => "lifecycle.client",
        "client_secret" => "lifecycle-client-secret",
        "signing_secret" => @slack_signing_secret
      })

    {:ok, pending} = SalixIM.ProviderConnects.fetch_im_connect(group, created["connect_id"])
    {:ok, oauth} = SalixIM.ProviderHTTP.exchange_slack_oauth(pending, "lifecycle-code")
    {:ok, _} = SalixIM.ProviderConnects.complete_slack_im_connect_oauth(pending, oauth)
    :ok = Salix.Bindings.Operators.connect_ready(tenant, group, "slack")
    :ok = SalixStore.SlackGroupTriage.enable_tenant(tenant, %{})

    channel_ids = for {_k, c} <- ctx.chats, do: c["id"]
    added = watch_groups!(ctx, created["connect_id"], owner, channel_ids)
    drain!()
    {%{ctx | connect: created["connect_id"]}, %{connect_id: created["connect_id"], triage: added}}
  end

  defp run_step(%{"do" => "message"} = step, %{surface: "telegram"} = ctx) do
    person = ctx.people[step["from"]]
    t = person.telegram
    bot = ctx.scenario["telegram"]["bot"]

    chat =
      case step["chat"] do
        "dm" -> %{"id" => t["id"], "type" => "private", "first_name" => t["first_name"]}
        key -> Map.take(Map.fetch!(ctx.chats, key), ["id", "type", "title"])
      end

    {text, entities} =
      if step["mention"],
        do:
          {"@#{bot["username"]} " <> step["text"],
           [%{"type" => "mention", "offset" => 0, "length" => String.length(bot["username"]) + 1}]},
        else: {step["text"], []}

    update = %{
      "update_id" => ctx.update_id,
      "message" =>
        %{
          "message_id" => ctx.message_id,
          "date" => div(Lifecycle.Log.now(), 1000),
          "chat" => chat,
          "from" => Map.merge(%{"is_bot" => false, "language_code" => "zh-hans"}, t),
          "text" => text
        }
        |> then(&if(entities == [], do: &1, else: Map.put(&1, "entities", entities)))
    }

    {:ok, connect} =
      SalixIM.ProviderConnects.fetch_im_connect(ctx.project.salix_group_id, ctx.connect)

    result = SalixIM.ProviderHTTP.handle_telegram_update(connect, update)
    Lifecycle.Log.touch()

    {%{ctx | update_id: ctx.update_id + 1, message_id: ctx.message_id + 1},
     %{handled: inspect(result), chat_id: chat["id"]}}
  end

  # A person's message reaches Salix as Slack delivers it: a signed Events API callback
  # (`message`, and `app_mention` too when it mentions the colleague).
  defp run_step(%{"do" => "message"} = step, %{surface: "slack"} = ctx) do
    person = ctx.people[step["from"]]
    s = ctx.scenario["slack"]
    user = person.slack["id"]

    {channel, channel_type} =
      case step["chat"] do
        "dm" -> {Lifecycle.FakeSlack.dm_id(user), "im"}
        key -> {Map.fetch!(ctx.chats, key)["id"], "channel"}
      end

    text =
      if step["mention"], do: "<@#{s["bot"]["user_id"]}> " <> step["text"], else: step["text"]

    ts = Lifecycle.FakeSlack.post(channel, user, text)

    event = %{
      "type" => "message",
      "channel" => channel,
      "channel_type" => channel_type,
      "user" => user,
      "team" => person.slack["team"] || s["team"]["id"],
      "text" => text,
      "ts" => ts,
      "event_ts" => ts,
      "client_msg_id" => "lifecycle-#{ctx.message_id}"
    }

    {:ok, connect} =
      SalixIM.ProviderConnects.fetch_im_connect(ctx.project.salix_group_id, ctx.connect)

    events = if step["mention"], do: [event, Map.put(event, "type", "app_mention")], else: [event]

    results =
      for {e, i} <- Enum.with_index(events),
          do: slack_event!(ctx, connect, e, "#{ctx.message_id}x#{i}")

    Lifecycle.Log.touch()
    {%{ctx | message_id: ctx.message_id + 1}, %{handled: results, chat_id: channel, ts: ts}}
  end

  # What people said in a chat before the colleague was there: written into the fake
  # workspace's history only (no event), so only a read of the history finds it.
  defp run_step(
         %{"do" => "backfill", "chat" => chat, "messages" => messages},
         %{surface: "slack"} = ctx
       ) do
    channel = Map.fetch!(ctx.chats, chat)["id"]

    for m <- messages,
        do: Lifecycle.FakeSlack.post(channel, ctx.people[m["from"]].slack["id"], m["text"])

    {ctx, %{chat_id: channel, messages: length(messages)}}
  end

  # A person presses an option on the newest question card the colleague posted in their
  # private chat and sends it, as Slack delivers the press (`block_actions`, signed).
  defp run_step(
         %{"do" => "press_card", "from" => key, "option" => label},
         %{surface: "slack"} = ctx
       ) do
    s = ctx.scenario["slack"]
    user = ctx.people[key].slack["id"]
    channel = Lifecycle.FakeSlack.dm_id(user)

    card =
      Lifecycle.FakeSlack.messages(channel)
      |> Enum.find(fn m -> m["bot_id"] && card_actions(m["blocks"]) end)

    case card do
      nil ->
        {ctx, %{skipped: "no open question card in the private chat"}}

      card ->
        actions = card_actions(card["blocks"])
        pick = Enum.find(actions["elements"], &(&1["type"] == "radio_buttons"))
        button = Enum.find(actions["elements"], &(&1["type"] == "button"))
        # `option` is a pattern: the colleague words the card's options itself.
        option =
          Enum.find(
            pick["options"],
            &Regex.match?(Regex.compile!(label, "iu"), &1["text"]["text"])
          )

        if option == nil do
          {ctx, %{skipped: "the card has no option #{label}", card: card["text"]}}
        else
          payload = %{
            "type" => "block_actions",
            "team" => %{"id" => s["team"]["id"]},
            "api_app_id" => s["bot"]["app_id"],
            "user" => %{"id" => user, "team_id" => s["team"]["id"]},
            "channel" => %{"id" => channel},
            "container" => %{
              "type" => "message",
              "channel_id" => channel,
              "message_ts" => card["ts"],
              "thread_ts" => card["thread_ts"]
            },
            "message" => Map.take(card, ["ts", "text", "blocks", "thread_ts"]),
            "state" => %{
              "values" => %{
                actions["block_id"] => %{
                  pick["action_id"] => %{"type" => "radio_buttons", "selected_option" => option}
                }
              }
            },
            "actions" => [
              Map.take(button, ["action_id", "value"])
              |> Map.put("block_id", actions["block_id"])
              |> Map.put("type", "button")
            ]
          }

          raw = "payload=" <> URI.encode_www_form(Jason.encode!(payload))
          stamp = to_string(System.system_time(:second))

          signature =
            "v0=" <>
              (:crypto.mac(:hmac, :sha256, @slack_signing_secret, "v0:" <> stamp <> ":" <> raw)
               |> Base.encode16(case: :lower))

          headers = [{"x-slack-request-timestamp", stamp}, {"x-slack-signature", signature}]

          result =
            SalixIM.ProviderHTTP.handle_slack_interaction(
              s["bot"]["app_id"],
              payload,
              headers,
              raw
            )

          Lifecycle.Log.touch()

          {ctx,
           %{handled: inspect(result), card_ts: card["ts"], card: card["text"], option: label}}
        end
    end
  end

  # An outsider joins a channel: the fake workspace lists them as a member from now on,
  # and Slack tells the app (`member_joined_channel`).
  defp run_step(
         %{"do" => "join_chat", "person" => key, "chat" => chat},
         %{surface: "slack"} = ctx
       ) do
    s = ctx.scenario["slack"]
    user = ctx.people[key].slack["id"]
    channel = Map.fetch!(ctx.chats, chat)["id"]

    Agent.update(Lifecycle.FakeSlack, fn w ->
      update_in(w, [:channels, channel, "members"], &Enum.uniq(&1 ++ [user]))
    end)

    event = %{
      "type" => "member_joined_channel",
      "user" => user,
      "channel" => channel,
      "channel_type" => "C",
      "team" => ctx.people[key].slack["team"] || s["team"]["id"],
      "event_ts" => "#{div(Lifecycle.Log.now(), 1000)}.000100"
    }

    {:ok, connect} =
      SalixIM.ProviderConnects.fetch_im_connect(ctx.project.salix_group_id, ctx.connect)

    result = slack_event!(ctx, connect, event, "join#{ctx.message_id}")
    {%{ctx | message_id: ctx.message_id + 1}, %{handled: result, chat_id: channel, user: user}}
  end

  defp run_step(%{"do" => "fire", "schedule" => kind}, ctx) do
    id = Operators.schedule_id(ctx.project, kind)

    # What the product's own scheduler already did with this schedule, before the
    # runner fires it: its definition and its run claims.
    before = %{
      schedule: schedule_facts(id),
      claims: claim_facts(id),
      sessions: session_facts(ctx)
    }

    case SalixCluster.Schedules.get(id) do
      {:ok, schedule} ->
        {result, attempts} = fire(schedule, Lifecycle.Log.now(), 5)
        Lifecycle.Log.touch()

        {ctx,
         %{
           schedule_id: id,
           fired: inspect(result),
           attempts: attempts,
           before: before,
           after: %{claims: claim_facts(id), sessions: session_facts(ctx)}
         }}

      other ->
        {ctx, %{schedule_id: id, missing: inspect(other), before: before}}
    end
  end

  # Waits without doing anything: shows what the product starts on its own.
  defp run_step(%{"do" => "wait", "ms" => ms}, ctx) do
    Process.sleep(ms)
    {ctx, %{sessions: session_facts(ctx)}}
  end

  defp run_step(%{"do" => "pause", "paused" => paused}, ctx) do
    lead = ctx.people[ctx.scenario["operator"]["lead"]].user
    result = Operators.set_paused(ctx.org, Repo.reload!(ctx.project), lead, paused)
    drain!()
    {%{ctx | project: Repo.reload!(ctx.project)}, %{paused: inspect(result, limit: 5)}}
  end

  # Confirms the colleague the way the dashboard would, when a chat graduation did
  # not; the report names it as the runner's fallback.
  defp run_step(%{"do" => "graduate_fallback"}, ctx) do
    if operator_status(ctx) == "probation" do
      lead = ctx.people[ctx.scenario["operator"]["lead"]].user

      result =
        Operators.update_operator(ctx.org, Repo.reload!(ctx.project), lead, %{"graduate" => true})

      drain!()

      {%{ctx | project: Repo.reload!(ctx.project)},
       %{fallback: true, update: inspect(result, limit: 5)}}
    else
      {ctx, %{fallback: false}}
    end
  end

  defp run_step(%{"do" => "update_operator", "params" => params}, ctx) do
    lead = ctx.people[ctx.scenario["operator"]["lead"]].user
    result = Operators.update_operator(ctx.org, ctx.project, lead, params)
    # The change reaches the Router through the reconcile outbox.
    drain!()
    {%{ctx | project: Repo.reload!(ctx.project)}, %{update: inspect(result, limit: 10)}}
  end

  # The colleague leaves as an admin would make it leave: the chat connect goes first
  # (an active one blocks archiving in the dashboard), then the Swarm is archived and
  # the outbox retires its schedules.
  defp run_step(%{"do" => "offboard"}, ctx) do
    removed =
      SalixIM.ProviderConnects.delete_im_connect(
        ctx.org.salix_tenant_id,
        ctx.project.salix_group_id,
        ctx.connect
      )

    archived = BridgeForTeams.Projects.archive_project(Repo.reload!(ctx.project))
    drain!()

    {%{
       ctx
       | predecessor: %{project: Repo.reload!(ctx.project), router: ctx.router},
         connect: nil
     },
     %{
       connect_removed: inspect(removed, limit: 5),
       archived: inspect(archived, limit: 5)
     }}
  end

  defp run_step(%{"do" => "hire_successor", "name" => name}, ctx) do
    o = ctx.scenario["operator"]
    lead = ctx.people[o["lead"]].user

    {:ok, project} =
      Operators.hire(ctx.org, ctx.people[o["hiredBy"]].user, %{
        "name" => name,
        "role_template" => o["roleTemplate"],
        "charter" => o["charter"],
        "lead_user_id" => lead.id,
        "probation_days" => o["probationDays"],
        "timezone" => ctx.scenario["company"]["timezone"],
        "handover_from_project_id" => ctx.predecessor.project.id
      })

    drain!()
    project = Repo.reload!(project)
    router = router(project)

    {%{ctx | project: project, router: router},
     %{project_id: project.id, router_agent_id: router.salix_agent_id}}
  end

  defp run_step(%{"do" => mode}, ctx) when mode in ["compact", "new_session"] do
    agent_id = ctx.router.salix_agent_id

    results =
      for session <- sessions(agent_id) do
        result =
          if mode == "compact",
            do: SalixAgent.Runtime.compact_session(agent_id, session),
            else: SalixAgent.Runtime.handover_session(agent_id, session, "clear")

        {session, inspect(result, limit: 10)}
      end

    {ctx, %{sessions: Map.new(results)}}
  end

  # One Events API callback, signed with the app's signing secret, into the product's
  # inbound handler.
  defp card_actions(blocks) when is_list(blocks),
    do: Enum.find(blocks, &(&1["type"] == "actions" and &1["block_id"] == "bft_question_actions"))

  defp card_actions(_blocks), do: nil

  defp slack_event!(ctx, connect, event, id) do
    s = ctx.scenario["slack"]

    envelope = %{
      "token" => "lifecycle",
      "team_id" => s["team"]["id"],
      "api_app_id" => s["bot"]["app_id"],
      "type" => "event_callback",
      "event_id" => "Ev#{id}",
      "event_time" => div(Lifecycle.Log.now(), 1000),
      "authorizations" => [
        %{"team_id" => s["team"]["id"], "user_id" => s["bot"]["user_id"], "is_bot" => true}
      ],
      "event" => event
    }

    raw = Jason.encode!(envelope)
    stamp = to_string(System.system_time(:second))

    signature =
      "v0=" <>
        (:crypto.mac(:hmac, :sha256, @slack_signing_secret, "v0:" <> stamp <> ":" <> raw)
         |> Base.encode16(case: :lower))

    headers = [{"x-slack-request-timestamp", stamp}, {"x-slack-signature", signature}]
    inspect(SalixIM.ProviderHTTP.handle_slack_event(connect, envelope, headers, raw))
  end

  # A busy node may time out the dispatch; the window's claim makes firing it again safe
  # (`SalixCluster.Schedules.fire/3` resumes an existing claim).
  # Every attempt's result is kept: a timed-out first attempt may already have
  # delivered, and the retry then reports `:already_fired`.
  defp fire(schedule, at, tries, attempts \\ []) do
    started = Lifecycle.Log.now()
    result = SalixCluster.Schedules.fire(schedule, at)

    attempts =
      attempts ++ [%{at: started, ms: Lifecycle.Log.now() - started, result: inspect(result)}]

    case result do
      {:error, :timeout} when tries > 1 ->
        Process.sleep(5_000)
        fire(schedule, at, tries - 1, attempts)

      _ ->
        {result, attempts}
    end
  end

  defp watch_groups!(ctx, connect_id, owner, chat_ids) do
    request = %{
      tenant_id: ctx.org.salix_tenant_id,
      group_id: ctx.project.salix_group_id,
      connect_id: connect_id,
      updated_by: owner.id
    }

    {:ok, _} = SalixIM.GroupTriage.Admin.call(:set_source, Map.put(request, :enabled, true))

    chats =
      for id <- chat_ids do
        title =
          Enum.find_value(ctx.chats, fn {_k, c} ->
            to_string(c["id"]) == id && (c["title"] || c["name"])
          end)

        %{chat_id: id, chat_name: title}
      end

    {:ok, added} = SalixIM.GroupTriage.Admin.call(:add_chats, Map.put(request, :chats, chats))
    added
  end

  defp member?(ctx, person),
    do:
      Enum.any?(
        ctx.scenario["company"]["people"],
        &(&1["name"] == person.name and &1["orgRole"])
      )

  # ---- reading the colleague ----

  defp channel_audiences(%{surface: "slack", chats: chats}),
    do: Lifecycle.FakeSlack.channel_audiences(chats)

  defp channel_audiences(%{chats: chats}),
    do: for({key, _c} <- chats, into: %{}, do: {key, "external"})

  defp workspace(%{router: nil}), do: nil

  defp workspace(ctx) do
    agent_id = ctx.router.salix_agent_id

    files =
      for path <- Enum.uniq(ctx.scenario["memoryPaths"] ++ ~w(/PLAN.md /HANDOVER.md)),
          into: %{} do
        case Erpc.read_agent_file(agent_id, path) do
          {:ok, body} -> {path, body}
          _other -> {path, nil}
        end
      end

    skills =
      case Erpc.list_agent_skills(agent_id, ctx.org.salix_tenant_id) do
        {:ok, %{"skills" => skills}} ->
          for s <- skills,
              do: %{
                id: s["skill_id"],
                name: s["name"],
                created_by_agent_id: s["created_by_agent_id"],
                content: s["content"]
              }

        _other ->
          []
      end

    %{files: files, skills: skills, sessions: sessions(agent_id)}
  end

  defp operator_facts(%{router: nil}), do: nil

  defp operator_facts(ctx) do
    {:ok, agent} = Erpc.get_agent(ctx.router.salix_agent_id, ctx.org.salix_tenant_id)

    {bot, dm, chat_id} =
      case ctx.surface do
        "telegram" ->
          {ctx.scenario["telegram"]["bot"]["username"], &to_string(&1.telegram["id"]),
           &to_string(&1["id"])}

        "slack" ->
          {ctx.scenario["slack"]["bot"]["name"], &Lifecycle.FakeSlack.dm_id(&1.slack["id"]),
           & &1["id"]}
      end

    %{
      project_id: ctx.project.id,
      router_agent_id: ctx.router.salix_agent_id,
      bot_username: bot,
      system_prompt: agent["system_prompt"],
      operator_doc:
        case Erpc.read_agent_file(ctx.router.salix_agent_id, "/OPERATOR.md") do
          {:ok, body} -> body
          _ -> nil
        end,
      people:
        for({key, p} <- ctx.people, into: %{}, do: {key, %{name: p.name, dm_chat_id: dm.(p)}}),
      chats: for({key, c} <- ctx.chats, into: %{}, do: {key, chat_id.(c)}),
      # The product treats every Telegram group as external, and a Slack channel shared
      # with another workspace.
      external_chats:
        for(
          {key, c} <- ctx.chats,
          ctx.surface == "telegram" or c["external"] == true,
          do: key
        )
    }
  end

  defp schedule_facts(id) do
    case SalixCluster.Schedules.get(id) do
      {:ok, s} -> Map.take(s, ["run_at", "created_at", "status", "last_run", "receiver"])
      other -> inspect(other)
    end
  end

  defp claim_facts(id) do
    case SalixStore.ScheduleRuns.list_for(id) do
      {:ok, claims} ->
        for c <- claims,
            do:
              Map.take(c, [
                "scheduled_for_ms",
                "disposition",
                "fired_at",
                "session_id",
                "node",
                "conversation_id"
              ])

      other ->
        inspect(other)
    end
  end

  defp session_facts(%{router: nil}), do: []

  # The Router's sessions as the session-work recovery sees them (`salix_sessions`
  # `work_reasons`, its agent's `config_revision`), and as the runtime reports them.
  defp session_facts(ctx) do
    agent_id = ctx.router.salix_agent_id

    rows =
      case SalixStore.Repo.query(
             "SELECT s.session_id, s.work_reasons, s.next_run_at, s.dispatch_after, s.queue_ack_id, s.next_queue_id, a.config_revision " <>
               "FROM salix_sessions s JOIN salix_agents a USING (agent_id) WHERE s.agent_id = $1",
             [agent_id]
           ) do
        {:ok, %{columns: cols, rows: rows}} ->
          Map.new(rows, fn row -> {hd(row), Map.new(Enum.zip(cols, row))} end)

        other ->
          %{"error" => inspect(other, limit: 5)}
      end

    for sid <- sessions(agent_id) do
      status =
        case SalixAgent.Runtime.session_status(agent_id, sid) do
          {:ok, st} -> Map.take(st, ["status", "activity_status", "message_count"])
          other -> %{"error" => inspect(other, limit: 5)}
        end

      Map.merge(%{"session_id" => sid, "store" => inspect(Map.get(rows, sid), limit: 20)}, status)
    end
  end

  # Group Triage batches of the organization that changed during the step: what it
  # decided and where the decision landed (`reason_code`).
  defp triage_batches(ctx, since_ms) do
    since = DateTime.from_unix!(since_ms, :millisecond) |> DateTime.to_naive()

    case SalixStore.Repo.query(
           "SELECT chat_id, state, decision_kind, reason_code, task_title, left(coalesce(reply_text, ''), 200), " <>
             "task_conversation_id, error_code FROM slack_group_triage_batches " <>
             "WHERE tenant_id = $1 AND updated_at >= $2 ORDER BY inserted_at",
           [ctx.org.salix_tenant_id, since]
         ) do
      {:ok, %{rows: rows}} ->
        batches =
          for [chat, state, kind, reason, title, reply, task, error] <- rows,
              do: %{
                chat_id: chat,
                state: state,
                decision: kind,
                reason_code: reason,
                task_title: title,
                reply_text: reply,
                task_conversation_id: task,
                error_code: error
              }

        {batches, nil}

      other ->
        {[], inspect(other)}
    end
  end

  defp open_batches(%{org: %{salix_tenant_id: tenant}}) when is_binary(tenant) do
    case SalixStore.Repo.query(
           "SELECT count(*) FROM slack_group_triage_batches WHERE tenant_id = $1 AND " <>
             "(state NOT IN ('applied', 'failed', 'stale') OR reason_code = 'investigating') " <>
             "AND updated_at >= $2",
           # A batch left open longer than a private investigation's answer window
           # (`@max_investigation_age_ms`, 15 minutes) is not waited for.
           [tenant, NaiveDateTime.add(NaiveDateTime.utc_now(), -900, :second)]
         ) do
      {:ok, %{rows: [[n]]}} -> n
      _ -> 0
    end
  end

  defp open_batches(_ctx), do: 0

  # When the probation ends on the colleague's profile, and when its review schedule
  # runs in Salix (unix ms; nil when there is none).
  defp probation_facts(%{project: nil}), do: nil

  defp probation_facts(ctx) do
    p = Repo.reload!(ctx.project)

    review =
      case SalixCluster.Schedules.get(Operators.schedule_id(p, "probation")) do
        {:ok, %{"run_at" => at}} when is_integer(at) -> at
        _ -> nil
      end

    %{
      ends_at:
        p.operator_probation_ends_at &&
          DateTime.to_unix(p.operator_probation_ends_at, :millisecond),
      review_at: review
    }
  end

  defp operator_status(%{project: nil}), do: nil

  defp operator_status(ctx) do
    p = Repo.reload!(ctx.project)

    cond do
      Map.get(p, :operator_paused_at) -> "paused"
      p.operator_probation_ends_at -> "probation"
      true -> "confirmed"
    end
  end

  # How far each Router session has been handed over (`compacted_through`): a session
  # whose mark moved during a step was handed over in it.
  defp handed_over_through(%{router: nil}), do: %{}

  defp handed_over_through(ctx) do
    agent_id = ctx.router.salix_agent_id

    for sid <- sessions(agent_id),
        {:ok, %{"compacted_through" => through}} <- [
          SalixAgent.Runtime.session_status(agent_id, sid)
        ],
        into: %{},
        do: {sid, through}
  end

  defp handovers(before, now),
    do: for({sid, through} <- now, through > Map.get(before, sid, 0), do: sid)

  defp sessions(agent_id) do
    case SalixAgent.Runtime.list_sessions(agent_id, include_hidden: true) do
      {:ok, sessions} -> sessions |> Enum.map(& &1["session_id"]) |> Enum.sort()
      _other -> []
    end
  end

  # ---- helpers ----

  # Waits for a message or a schedule to start a model call (Group Triage or the Router;
  # a busy node may take minutes), then until no model call has run and no chat service
  # call was made for a quiet window, so a step's effects are recorded with that step.
  defp settle(step, llm, started_before, ctx) do
    quiet = if llm == "live", do: step["quietMs"] || 20_000, else: 8_000
    now = Lifecycle.Log.now()

    if step["do"] in ["message", "fire", "press_card"] and !step["noTurnWait"] do
      wait_start(started_before, now + 300_000)
    end

    wait_quiet(quiet, Lifecycle.Log.now() + (step["maxWaitMs"] || 900_000), ctx)
  end

  defp wait_start(started_before, deadline) do
    cond do
      Lifecycle.Log.state().started > started_before ->
        :ok

      Lifecycle.Log.now() > deadline ->
        IO.puts(:stderr, "[lifecycle] no model call started")

      true ->
        Process.sleep(500)
        wait_start(started_before, deadline)
    end
  end

  # A step ends once no model call is in flight, nothing happened for `quiet`, and no
  # group message of the run is still being looked into (a private investigation may
  # take minutes before it hands the lead a draft).
  defp wait_quiet(quiet, deadline, ctx) do
    alive = Lifecycle.Log.reap()
    s = Lifecycle.Log.state()
    now = Lifecycle.Log.now()

    cond do
      now > deadline ->
        IO.puts(
          :stderr,
          "[lifecycle] settle deadline passed (#{alive} in flight, #{open_batches(ctx)} batches open)"
        )

      alive == 0 and now - s.last >= quiet and open_batches(ctx) == 0 ->
        :ok

      true ->
        Process.sleep(500)
        wait_quiet(quiet, deadline, ctx)
    end
  end

  defp router(%Project{id: project_id}) do
    from(a in BridgeForTeams.Schema.Agent,
      where: a.project_id == ^project_id and a.role == "router" and a.slot == "router",
      order_by: [asc: a.created_at],
      limit: 1
    )
    |> Repo.one!()
  end

  defp drain! do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain!()
    end
  end
end

Lifecycle.Runner.main(System.argv())
