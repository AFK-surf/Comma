defmodule CommaWeb.ProactiveReplay do
  @moduledoc """
  Replays one recorded proactive case through the production collection and
  attention code without Slack, the database or the Router.

  A case file (JSON) holds the owner's Slack identity, the recorded
  `search.messages` responses by query, the Home messages, the time of the
  check and the expected outcome. The replay reads the Slack member source
  with the recorded responses, builds the pool items the ingest would record,
  and judges the items that arrived since `pending_since` with the given
  judge. The judge receives the production attention messages and returns the
  model's text.

  Scenarios vary one case: `inject` adds labeled messages to the collected
  items, so a judgment can be evaluated apart from collection. A case's
  `outlook` messages, as Microsoft Graph lists the inbox, are read through the
  Outlook member source, and its `outlook_junk` messages as the junk folder;
  a scenario's `only` keeps the labeled ones. A case's
  or scenario's `matters` are the owner's earlier Home matters, its
  `notebook` the owner's notebook as the screening reads it, and optional
  `memberIdentity` the verified identity map passed to screening (defaulting
  to the case's `owner` fields when omitted).
  """

  alias Comma.Data.MemberSourceItem
  alias CommaWeb.{MemberPortrait, MemberSourceIngest, ProactiveCheck, RecommendationRenderer}
  alias CommaWeb.{RecommendationOutlookMemberSource, RecommendationSlackMemberSource}
  alias CommaWeb.RecommendationSourceCollector

  @source %{"appId" => "slack", "appName" => "Slack", "connectionId" => "replay-slack"}
  @outlook %{"appId" => "outlook", "appName" => "Outlook", "connectionId" => "replay-outlook"}

  @doc "Loads a case file."
  def load!(path) do
    path |> File.read!() |> Jason.decode!() |> Map.put("path", path)
  end

  @doc """
  Runs every scenario of `kase` with `judge`, a function from the attention
  messages to `{:ok, text}` or `{:error, reason}`. Returns one report per
  scenario. When `kase` defines `"turns"`, executes them sequentially via
  `run_turns/3`, forwarding each turn's routed Home conclusion and owner
  actions into subsequent turns' `home` and `matters`.
  """
  def run(kase, judge, opts \\ [])

  def run(%{"moments" => moments} = kase, judge, opts) when is_map(moments) do
    moments
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {moment_name, moment_kase} ->
      merged = merge_suite_defaults(kase, moment_kase)

      merged
      |> run(judge, opts)
      |> Enum.map(fn report ->
        scenario_name = report["scenario"] || "as_is"

        report
        |> Map.put("moment", moment_name)
        |> Map.put("scenario", "#{moment_name}/#{scenario_name}")
      end)
    end)
  end

  def run(kase, judge, opts) do
    cond do
      cross_space_case?(kase) ->
        kase
        |> run_cross_space()
        |> Enum.map(&normalize_cross_space_report/1)

      is_list(kase["turns"]) ->
        run_turns(kase, judge, opts)

      true ->
        scenarios = kase["scenarios"] || [%{"name" => "as_is"}]
        Enum.map(scenarios, &run_scenario(kase, &1, judge, opts))
    end
  end

  defp cross_space_case?(%{"scenarios" => [%{"anchor" => _, "objects" => _} | _]}), do: true
  defp cross_space_case?(_), do: false

  defp normalize_cross_space_report(%{"checks" => checks} = report) when is_list(checks) do
    normalized =
      Enum.map(checks, fn
        %{"name" => name, "ok" => ok} -> %{"check" => name, "pass" => ok}
        other -> other
      end)

    Map.put(report, "checks", normalized)
  end

  defp normalize_cross_space_report(report), do: report

  defp merge_suite_defaults(suite, moment_kase) when is_map(moment_kase) do
    Enum.reduce(~w(owner timezone locale), moment_kase, fn key, acc ->
      case Map.get(suite, key) do
        nil -> acc
        val -> Map.put_new(acc, key, val)
      end
    end)
  end

  @doc """
  Runs `kase["turns"]` sequentially, carrying routed Home messages and matters
  (plus any optional `after_turn` owner actions/messages) into subsequent turns'
  `home` and `matters`.
  """
  def run_turns(kase, judge, opts \\ []) do
    turns = kase["turns"] || []
    init_home = kase["home"] || []
    init_matters = kase["matters"] || []
    labels_by_name = kase["labels"] || %{}

    {reports_rev, _state} =
      Enum.reduce(turns, {[], %{home: init_home, matters: init_matters}}, fn turn, {acc, state} ->
        turn_home =
          case turn["home"] do
            list when is_list(list) -> list
            _ -> state.home ++ (turn["home_append"] || [])
          end

        turn_matters =
          case turn["matters"] do
            list when is_list(list) -> list
            _ -> state.matters ++ (turn["matters_append"] || [])
          end

        turn_kase =
          kase
          |> Map.put("home", turn_home)
          |> Map.put("matters", turn_matters)
          |> maybe_override_turn_field(turn, "pending_since")
          |> maybe_override_turn_field(turn, "standing_memory")
          |> maybe_override_turn_field(turn, "locale")
          |> maybe_override_turn_field(turn, "slack")
          |> maybe_override_turn_field(turn, "outlook")
          |> maybe_override_turn_field(turn, "outlook_junk")
          |> maybe_override_turn_field(turn, "calendar")
          |> maybe_override_turn_field(turn, "http")
          |> maybe_override_turn_field(turn, "web")
          |> maybe_override_turn_field(turn, "research")

        turn_opts =
          case turn["research_deadline_ms"] do
            nil -> opts
            budget -> Keyword.put(opts, :research_deadline_ms, budget)
          end

        {report, routed_reports} = run_scenario_internal(turn_kase, turn, judge, turn_opts)

        next_state =
          advance_turn_state(
            state,
            turn_home,
            turn_matters,
            turn,
            routed_reports,
            labels_by_name,
            kase
          )

        {[report | acc], next_state}
      end)

    Enum.reverse(reports_rev)
  end

  defp maybe_override_turn_field(kase, turn, key) do
    case Map.fetch(turn, key) do
      {:ok, value} when not is_nil(value) -> Map.put(kase, key, value)
      _ -> kase
    end
  end

  defp advance_turn_state(
         _prev_state,
         turn_home,
         turn_matters,
         turn,
         routed_reports,
         labels_by_name,
         kase
       ) do
    after_turn = turn["after_turn"] || %{}
    turn_now = turn["now"] || kase["now"]
    labels_by_url = Map.new(labels_by_name, fn {label, url} -> {url, label} end)

    {home_with_routed, new_matters_rev} =
      Enum.reduce(routed_reports, {turn_home, []}, fn item, {home_acc, matters_acc} ->
        msg_text = item["message"] || ""
        label_or_url = Map.get(labels_by_url, item["url"], item["url"])

        next_home =
          if msg_text != "" do
            home_acc ++ [%{"from" => "agent", "text" => msg_text, "created_at" => turn_now}]
          else
            home_acc
          end

        subject =
          if length(routed_reports) == 1 do
            turn["matter_subject"] || label_or_url || turn["name"] || "matter"
          else
            label_or_url || turn["matter_subject"] || turn["name"] || "matter"
          end

        delivery_mode =
          item["delivery_mode"] || after_turn["delivery_mode"] || turn["delivery_mode"] ||
            "direct_home"

        advised_text =
          if delivery_mode == "router" or item["pool"] == "code" do
            nil
          else
            case String.trim(msg_text) do
              "" -> nil
              trimmed -> Comma.ProactiveText.slice_utf8(trimmed, 300)
            end
          end

        matter =
          %{
            "key" => item["key"],
            "subject" => subject,
            "state" => "active",
            "urgency" => item["urgency"] || "high",
            "decision" => "notify",
            "reason" => item["reason"],
            "priorAdvice" => advised_text,
            "sourceUrl" => item["url"],
            "changedAt" => turn_now,
            "cost" => get_in(item, ["assessment", "cost"]),
            "due" => get_in(item, ["assessment", "due"]),
            "continues" => item["continues"],
            "_replay_keys" =>
              [label_or_url, item["url"], subject]
              |> Enum.filter(&is_binary/1)
              |> Enum.uniq()
          }
          |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
          |> Map.new()

        {next_home, [matter | matters_acc]}
      end)

    new_matters = Enum.reverse(new_matters_rev)

    matters_with_routed =
      apply_after_turn_actions(new_matters, turn_matters, after_turn, turn_now)

    final_home =
      case after_turn["owner_message"] do
        text when is_binary(text) and text != "" ->
          home_with_routed ++
            [
              %{
                "from" => "user",
                "text" => text,
                "created_at" => after_turn["created_at"] || turn_now
              }
            ]

        _ ->
          home_with_routed
      end

    final_matters =
      case after_turn["extra_matters"] do
        list when is_list(list) -> list ++ matters_with_routed
        _ -> matters_with_routed
      end

    %{home: final_home, matters: final_matters}
  end

  defp apply_after_turn_actions(new_matters, prior_matters, after_turn, turn_now) do
    action_at = after_turn["created_at"] || turn_now

    {updated_new, updated_prior} =
      case after_turn["owner_action"] do
        action when action in ~w(dismiss handled) ->
          targets = action_targets(after_turn)

          if targets == :all do
            {Enum.map(new_matters, &apply_single_action(&1, action, after_turn, action_at)),
             prior_matters}
          else
            {apply_targeted_action(new_matters, targets, action, after_turn, action_at),
             apply_targeted_action(prior_matters, targets, action, after_turn, action_at)}
          end

        _ ->
          {new_matters, prior_matters}
      end

    combined = updated_new ++ updated_prior

    Enum.reduce(after_turn["actions"] || [], combined, fn entry, acc ->
      action = entry["action"] || entry["owner_action"]
      targets = action_targets(entry)
      at = entry["created_at"] || action_at

      if action in ~w(dismiss handled) do
        apply_targeted_action(acc, targets, action, entry, at)
      else
        acc
      end
    end)
  end

  defp action_targets(%{"targets" => list}) when is_list(list) and list != [],
    do: MapSet.new(list)

  defp action_targets(%{"target" => target}) when is_binary(target) and target != "",
    do: MapSet.new([target])

  defp action_targets(_), do: :all

  defp apply_targeted_action(matters, :all, action, spec, action_at) do
    Enum.map(matters, &apply_single_action(&1, action, spec, action_at))
  end

  defp apply_targeted_action(matters, %MapSet{} = targets, action, spec, action_at) do
    Enum.map(matters, fn matter ->
      if matter_matches_target?(matter, targets) do
        apply_single_action(matter, action, spec, action_at)
      else
        matter
      end
    end)
  end

  defp matter_matches_target?(matter, targets) do
    keys =
      [matter["subject"], matter["url"] | List.wrap(matter["_replay_keys"])]
      |> Enum.filter(&is_binary/1)

    Enum.any?(keys, &MapSet.member?(targets, &1))
  end

  defp apply_single_action(matter, "dismiss", spec, action_at) do
    summary = spec["summary"] || "Owner dismissed this matter."

    matter
    |> Map.put("state", "handled")
    |> Map.put("changedAt", action_at)
    |> Map.put("resolution", %{
      "title" => "Dismissed",
      "summary" => summary,
      "dismissed" => true
    })
  end

  defp apply_single_action(matter, "handled", spec, action_at) do
    summary = spec["summary"] || "Owner marked this matter handled."

    matter
    |> Map.put("state", "handled")
    |> Map.put("changedAt", action_at)
    |> Map.put("resolution", %{
      "title" => "Handled",
      "summary" => summary
    })
  end

  defp run_scenario(kase, scenario, judge, opts) do
    {report, _routed} = run_scenario_internal(kase, scenario, judge, opts)
    report
  end

  defp run_scenario_internal(kase, scenario, judge, opts) do
    kase =
      kase
      |> Map.put("matters", scenario["matters"] || kase["matters"])
      |> Map.put("notebook", scenario["notebook"] || kase["notebook"])
      |> Map.put("standing_memory", scenario["standing_memory"] || kase["standing_memory"])
      |> Map.put("home", scenario["home"] || kase["home"])
      |> Map.put("locale", scenario["locale"] || kase["locale"])

    {:ok, now, _} = DateTime.from_iso8601(scenario["now"] || kase["now"])
    {:ok, since, _} = DateTime.from_iso8601(kase["pending_since"])
    labels = Map.new(kase["labels"] || %{}, fn {label, url} -> {url, label} end)
    {requests, request} = recorder(kase)
    portrait = portrait(kase, scenario, request, now, judge)

    collected =
      case slack_items(kase, scenario, request, portrait, now) do
        {:error, reason} -> {:error, reason}
        items -> items ++ outlook_items(kase, scenario, now)
      end

    case collected do
      {:error, reason} ->
        {%{"scenario" => scenario["name"], "error" => inspect(reason)}, []}

      items ->
        items = items ++ injected(kase, scenario, items, now)
        pending = Enum.filter(items, &pending?(&1, since))

        synthetic = calendar_prep_items(kase, scenario, now)

        views =
          (pending
           |> Enum.with_index(1)
           |> Enum.map(&view(&1, DateTime.to_unix(now, :millisecond)))
           |> CommaWeb.ProactiveMatters.group()) ++ synthetic

        collected_urls = Enum.map(items, & &1["url"]) ++ Enum.map(synthetic, & &1["url"])
        {judgment, routed_reports} = judge_items(kase, views, portrait, now, judge, opts)

        report =
          %{
            "scenario" => scenario["name"],
            "queries" => Enum.reverse(Agent.get(requests, & &1, :infinity)),
            "collected" => Enum.map(collected_urls, &(labels[&1] || &1)),
            "pending" =>
              Enum.map(CommaWeb.ProactiveMatters.items(views), &(labels[&1["url"]] || &1["url"])),
            "matters" =>
              Enum.map(views, fn matter ->
                Enum.map(matter["members"], &(labels[&1["url"]] || &1["url"]))
              end),
            "portrait" => portrait,
            "judgment" => label_judgment(judgment, labels)
          }
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        Agent.stop(requests)

        {Map.put(report, "checks", checks(kase["expect"] || %{}, scenario, report)),
         routed_reports}
    end
  end

  # Recorded Slack Web API responses by method and query. A query without a
  # recording answers no matches and is listed as unrecorded.
  defp recorder(kase) do
    {:ok, requests} = Agent.start_link(fn -> [] end)
    owner = kase["owner"]
    searches = Map.new(kase["slack"]["search"] || [], &{&1["query"], &1["matches"]})

    replies =
      Map.new(kase["slack"]["replies"] || [], &{{&1["channel"], &1["ts"]}, &1["messages"]})

    corpus =
      for(search <- kase["slack"]["search"] || [], match <- search["matches"], do: match)
      |> Enum.uniq_by(& &1["permalink"])
      |> Enum.sort_by(& &1["ts"], :desc)

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      method = uri.path |> String.split("/") |> List.last()
      query = URI.decode_query(uri.query || "")

      case method do
        "auth.test" ->
          {:ok,
           %{
             "ok" => true,
             "user_id" => owner["user"],
             "team_id" => owner["team"],
             "user" => owner["handle"]
           }}

        "conversations.info" ->
          case get_in(kase, ["slack", "channels", query["channel"]]) do
            nil -> {:ok, %{"ok" => false, "error" => "channel_not_found"}}
            channel -> {:ok, %{"ok" => true, "channel" => channel}}
          end

        "conversations.replies" ->
          thread = replies[{query["channel"], query["ts"]}]

          Agent.update(
            requests,
            &[%{"replies" => query["ts"], "recorded" => thread != nil} | &1],
            :infinity
          )

          {:ok, %{"ok" => true, "messages" => thread || []}}

        "search.messages" ->
          recorded =
            with :error <- Map.fetch(searches, query["query"]),
                 do: search_corpus(corpus, query["query"])

          Agent.update(
            requests,
            &[%{"query" => query["query"], "recorded" => recorded != :error} | &1],
            :infinity
          )

          {:ok, %{"ok" => true, "messages" => %{"matches" => elem_or(recorded, [])}}}

        # A case records no people: a mention stays an ID.
        "users.info" ->
          {:ok, %{"ok" => false, "error" => "user_not_found"}}
      end
    end

    {requests, request}
  end

  # A search the case did not record runs over every message the case holds,
  # as Slack would: `in:#channel` and quoted terms, after a date. It reports as
  # recorded only when the query is one of these forms.
  defp search_corpus(corpus, query) do
    with [_, scope, date] <-
           Regex.run(~r/^(in:#[\w.-]+|"[^"]+") after:(\d{4}-\d{2}-\d{2})$/, query),
         {:ok, after_date} <- Date.from_iso8601(date) do
      floor = after_date |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix()

      {:ok,
       Enum.filter(corpus, fn match ->
         {ts, _} = Float.parse(match["ts"])

         ts >= floor and
           case scope do
             "in:#" <> name ->
               get_in(match, ["channel", "name"]) == name

             term ->
               String.contains?(
                 String.downcase(match["text"] || ""),
                 term |> String.trim("\"") |> String.downcase()
               )
           end
       end)}
    else
      _ -> :error
    end
  end

  # The scenario's portrait targets, read in the first quarter of an hour as
  # the collection does.
  defp targets(%{"read_channels" => false}, _statements, _now), do: %{}

  defp targets(_scenario, statements, now) do
    source =
      MemberPortrait.with_targets(%{"appId" => "slack"}, MemberPortrait.targets(statements), now)

    source["memberTargets"] || %{}
  end

  defp elem_or({:ok, value}, _default), do: value
  defp elem_or(:error, default), do: default

  defp pool_items(data, subject, now, source \\ @source) do
    {:ok, fact, _warnings} =
      RecommendationSourceCollector.member_fact(source, data, subject, now)

    [fact]
    |> MemberSourceIngest.items()
    |> Map.get(source["connectionId"], [])
    |> Enum.map(&Map.put(&1, "ts", ts(&1)))
  end

  # A case without Slack recordings reads only its other sources.
  defp slack_items(%{"slack" => _} = kase, scenario, request, portrait, now) do
    case RecommendationSlackMemberSource.read(request, now, nil,
           targets: targets(scenario, portrait, now)
         ) do
      {:ok, data, subject} ->
        items = pool_items(data, subject, now)

        case scenario["only_slack"] do
          labels when is_list(labels) ->
            urls = MapSet.new(labels, &kase["labels"][&1])
            Enum.filter(items, &MapSet.member?(urls, &1["url"]))

          _ ->
            items
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp slack_items(_kase, _scenario, _request, _portrait, _now), do: []

  # A case's `outlook` and `outlook_junk` messages, as Microsoft Graph lists
  # the inbox and the junk folder, read through the Outlook member source.
  defp outlook_items(%{"owner" => owner} = kase, scenario, now)
       when is_map_key(kase, "outlook") or is_map_key(kase, "outlook_junk") do
    # A scenario's `only` keeps the labeled messages.
    only = fn messages ->
      case scenario["only"] do
        labels when is_list(labels) ->
          urls = MapSet.new(labels, &kase["labels"][&1])
          Enum.filter(messages, &MapSet.member?(urls, &1["webLink"]))

        _ ->
          messages
      end
    end

    inbox = only.(kase["outlook"] || [])
    junk = only.(kase["outlook_junk"] || [])

    request = fn "GET", url, _opts ->
      case URI.parse(url).path do
        "/v1.0/me" ->
          {:ok, %{"id" => owner["user"], "mail" => owner["mail"]}}

        path
        when path in [
               "/v1.0/me/mailFolders/inbox/messages",
               "/v1.0/me/mailFolders/inbox/messages/delta"
             ] ->
          {:ok, %{"value" => inbox}}

        "/v1.0/me/mailFolders/junkemail/messages" ->
          {:ok, %{"value" => junk}}

        "/v1.0/me/mailFolders/SentItems/messages" ->
          {:ok, %{"value" => []}}

        "/v1.0/me/mailFolders/inbox" ->
          {:ok, %{"id" => "inbox", "parentFolderId" => "root"}}

        "/v1.0/me/messages" ->
          {:ok, %{"value" => []}}

        "/v1.0/me/calendarView" ->
          {:ok, %{"value" => []}}
      end
    end

    {:ok, data, subject} = RecommendationOutlookMemberSource.read(request, now)
    pool_items(data, subject, now, @outlook)
  end

  defp outlook_items(_kase, _scenario, _now), do: []

  defp calendar_prep_items(%{"calendar" => events} = kase, scenario, now) when is_list(events) do
    events =
      case scenario["only_calendar"] do
        labels when is_list(labels) ->
          urls = MapSet.new(labels, &kase["labels"][&1])
          Enum.filter(events, &MapSet.member?(urls, &1["htmlLink"] || &1["webUrl"] || &1["url"]))

        _ ->
          events
      end

    CommaWeb.ProactiveMeetingPrep.from_events(events, DateTime.to_unix(now, :millisecond))
  end

  defp calendar_prep_items(_kase, _scenario, _now), do: []

  # A scenario's injected messages enter as the member source would admit
  # them, with the owner's identity and no relationship to the owner.
  defp injected(kase, %{"inject" => entries} = scenario, items, now) when is_list(entries) do
    urls = MapSet.new(items, & &1["url"])
    {inline_maps, labels} = Enum.split_with(entries, &is_map/1)

    slack_injected =
      if labels == [] do
        []
      else
        wanted = MapSet.new(labels, &kase["labels"][&1])

        matches =
          for search <- kase["slack"]["search"] || [],
              match <- search["matches"],
              MapSet.member?(wanted, match["permalink"]),
              not MapSet.member?(urls, match["permalink"]),
              uniq: true,
              do: Map.put(match, "memberRelation", scenario["relation"] || "injected")

        subject = %{
          "provider_user_id" => kase["owner"]["user"],
          "provider_workspace_id" => kase["owner"]["team"]
        }

        pool_items(
          %{"messages" => %{"matches" => matches}, "memberRelation" => "injected"},
          subject,
          now
        )
      end

    inline_injected =
      inline_maps
      |> Enum.reject(&MapSet.member?(urls, &1["url"]))
      |> Enum.map(fn entry ->
        ts_unix =
          case entry["ts"] do
            n when is_integer(n) ->
              n

            iso when is_binary(iso) ->
              case DateTime.from_iso8601(iso) do
                {:ok, dt, _} -> DateTime.to_unix(dt)
                _ -> DateTime.to_unix(now)
              end

            _ ->
              DateTime.to_unix(now)
          end

        facts =
          (entry["facts"] || %{})
          |> Map.put_new("sender", entry["sender"])
          |> Map.put_new("messageTimestamp", entry["ts"])
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()

        %{
          "source_id" => entry["sourceId"] || entry["source_id"],
          "toolkit" => entry["toolkit"] || "slack",
          "app" => entry["app"] || "Slack",
          "url" => entry["url"],
          "title" => entry["title"] || "",
          "excerpt" => entry["excerpt"] || "",
          "context" => entry["context"],
          "prompt_context" => entry["prompt_context"],
          "relationship" => entry["relationship"] || "injected",
          "recipient" => entry["recipient"] || get_in(kase, ["owner", "user"]),
          "facts" => facts,
          "provider_ids" => entry["provider_ids"] || %{},
          "attention" => entry["attention"],
          "ts" => ts_unix
        }
      end)

    slack_injected ++ inline_injected
  end

  defp injected(_kase, _scenario, _items, _now), do: []

  defp ts(item) do
    case item["facts"] do
      %{"ts" => ts} when is_binary(ts) ->
        ts |> String.to_float() |> trunc()

      %{"messageTimestamp" => at} when is_binary(at) ->
        with {:ok, at, _offset} <- DateTime.from_iso8601(at), do: DateTime.to_unix(at)

      _ ->
        nil
    end
  end

  defp pending?(%{"ts" => ts}, since) when is_integer(ts), do: ts >= DateTime.to_unix(since)
  defp pending?(_item, _since), do: false

  defp view({item, index}, now_ms) do
    record =
      struct!(MemberSourceItem, %{
        id: index,
        source_id:
          case item["source_id"] do
            id when is_binary(id) and id != "" -> id
            _ -> if(item["toolkit"] == "outlook", do: @outlook, else: @source)["connectionId"]
          end,
        toolkit: item["toolkit"],
        url: item["url"],
        app: item["app"],
        title: item["title"],
        excerpt: item["excerpt"],
        context: item["context"],
        prompt_context: item["prompt_context"],
        relationship: item["relationship"],
        recipient: item["recipient"],
        facts: item["facts"],
        provider_ids: item["provider_ids"],
        attention: item["attention"],
        # The replay sees an item when its message was posted.
        first_seen_at: item["ts"] && DateTime.from_unix!(item["ts"])
      })

    ProactiveCheck.view(record, now_ms)
  end

  # A scenario's memory file statements: the case's `user_md`, with the
  # portrait section refreshed from the recorded own messages by the judge
  # when the scenario asks ("refresh").
  defp portrait(kase, %{"portrait" => "refresh"} = scenario, request, now, judge) do
    note =
      if Map.has_key?(scenario, "user_md"),
        do: scenario["user_md"] || "",
        else: kase["user_md"] || ""

    locale = kase["locale"] || "en"

    {own, handle} =
      case kase["slack"] do
        %{} ->
          case RecommendationSlackMemberSource.own_messages(request, now) do
            {:ok, msgs, subject} -> {msgs, subject["handle"]}
            {:error, _} -> {[], get_in(kase, ["owner", "handle"])}
          end

        _ ->
          {[], get_in(kase, ["owner", "handle"])}
      end

    extra = %{
      "memory" => kase["memory"] || [],
      "tasks" => kase["tasks"] || []
    }

    with input =
           MemberPortrait.input(
             own,
             home(kase),
             MemberPortrait.statements(note),
             handle,
             kase["own_work"] || [],
             extra
           ),
         messages = RecommendationRenderer.portrait_messages(input, locale, now),
         {:ok, text} <- judge.(messages),
         {:ok, answer} <- decode(text),
         {:ok, entries} <- MemberPortrait.build(answer, input, DateTime.to_date(now)) do
      note |> MemberPortrait.render_note(entries, locale) |> MemberPortrait.statements()
    else
      {:error, reason} -> [%{"text" => inspect(reason)}]
    end
  end

  defp portrait(kase, _scenario, _request, _now, _judge),
    do: MemberPortrait.statements(kase["user_md"] || "")

  # As ProactiveCheck: each matter is screened alone, with its recorded links
  # read before the screening. The report shows the matter handed over first
  # (earliest due), or the first screened matter when none is, and every
  # matter's decision.
  defp judge_items(_kase, [], _portrait, _now, _judge, _opts), do: {%{"outcome" => "idle"}, []}

  defp judge_items(kase, views, portrait, now, judge, opts) do
    matters = matters(kase, now)
    screened = Enum.map(views, &screen(kase, &1, portrait, now, judge, matters, opts))
    bytes = Enum.reduce(screened, 0, &(&2 + &1.bytes))

    reports =
      screened
      |> Enum.map(& &1.report)
      |> Enum.sort_by(fn report ->
        {if(report["outcome"] == "routed", do: 0, else: 1), report["due_ms"] || :infinity}
      end)

    routed_reports = Enum.filter(reports, &(&1["outcome"] == "routed"))

    judgment =
      case reports do
        [first | _] ->
          first
          |> Map.delete("due_ms")
          |> Map.put(
            "screened",
            Enum.map(reports, &Map.take(&1, ~w(url decision outcome)))
          )
          |> Map.put("prompt_bytes", bytes)

        [] ->
          %{"outcome" => "idle", "prompt_bytes" => bytes}
      end

    {judgment, routed_reports}
  end

  defp screen(kase, view, portrait, now, judge, matters, opts) do
    {:ok, tracker} = Agent.start_link(fn -> %{bytes: 0, last_messages: []} end)
    now_ms = DateTime.to_unix(now, :millisecond)
    history = home(kase)

    effective_locale =
      CommaWeb.ProactiveOwnerContext.effective_locale(history, kase["locale"] || "en")

    monotonic_ms =
      Keyword.get(opts, :monotonic_ms, fn -> SystemsClock.monotonic_time(:millisecond) end)

    research_deadline_ms =
      case Keyword.get(opts, :research_deadline_ms, :infinity) do
        :infinity -> :infinity
        budget_ms when is_integer(budget_ms) -> monotonic_ms.() + budget_ms
        other -> other
      end

    pipeline_ctx = %{
      locale: effective_locale,
      timezone: kase["timezone"] || "UTC",
      history: history,
      statements: portrait,
      standing_memory: kase["standing_memory"] || [],
      known: matters,
      notebook: kase["notebook"],
      identity: member_identity(kase)
    }

    ports = %{
      clock: %{now_ms: now_ms, at: now, monotonic_ms: monotonic_ms},
      decide: Keyword.get(opts, :decide, :skip),
      research_deadline_ms: research_deadline_ms,
      sources: %{
        with_evidence: fn matter ->
          linked =
            CommaWeb.ProactiveEvidence.read(
              CommaWeb.ProactiveEvidence.targets(matter),
              &http(kase, &1, &2)
            )

          if linked == [], do: matter, else: Map.put(matter, "linked", linked)
        end,
        screening_plan: fn item, timeout ->
          CommaWeb.ProactiveBriefing.screening_plan(item, timeout, &http(kase, :slack, &1))
        end,
        research_env: fn matter ->
          CommaWeb.ProactiveResearch.from_replay(kase, matter["url"], now: now)
        end
      },
      llm: fn round_input, llm_opts ->
        messages =
          RecommendationRenderer.attention_messages(
            round_input,
            effective_locale,
            kase["timezone"] || "UTC",
            now,
            llm_opts
          )

        msg_bytes = Enum.reduce(messages, 0, &(&2 + byte_size(&1.content)))

        Agent.update(
          tracker,
          fn state ->
            %{bytes: state.bytes + msg_bytes, last_messages: messages}
          end,
          :infinity
        )

        with {:ok, text} <- judge.(messages), do: decode(text)
      end
    }

    %{fast_passes: fast_passes, screened: screened, meta: meta_list} =
      ProactiveCheck.Pipeline.run([view], pipeline_ctx, ports)

    %{bytes: total_bytes, last_messages: last_messages} = Agent.get(tracker, & &1, :infinity)
    Agent.stop(tracker)

    meta = List.first(meta_list) || %{}

    research =
      cond do
        (meta[:queries] || []) != [] ->
          %{
            "rounds" => meta[:rounds] || 1,
            "local" => meta[:local] || [],
            "queries" => meta[:queries] || [],
            "findings" => meta[:findings] || []
          }

        (meta[:local] || []) != [] ->
          %{"local" => meta[:local]}

        true ->
          nil
      end

    report =
      case {fast_passes, screened} do
        {[{matter, {:fast_pass, item, message}} | _], _} ->
          %{
            "outcome" => "routed",
            "url" => item["url"] || matter["url"],
            "decision" => item["decision"],
            "urgency" => item["urgency"],
            "role" => item["role"],
            "pool" => "code",
            "reserve" => false,
            "assessment" => Map.delete(item["assessment"], "continues"),
            "message" => message,
            "linked" => matter["linked"]
          }

        {_, [{matter, {:ok, :unclear}} | _]} ->
          %{
            "outcome" => "deferred",
            "url" => matter["url"],
            "decision" => "unclear",
            "research" => research
          }

        {_, [{matter, {:ok, {settle_tag, decision, assessment}}} | _]}
        when settle_tag in [:settle, :settle_local] ->
          %{
            "outcome" => "quiet",
            "url" => matter["url"],
            "decision" => decision,
            "role" => assessment["role"],
            "assessment" => Map.drop(assessment, ~w(continues reason)),
            "continues" => get_in(assessment, ["continues", "subject"]),
            "linked" => matter["linked"],
            "research" => research
          }

        {_, [{matter, {:ok, {:handoff, item, message}}} | _]} ->
          pool = ProactiveCheck.pool_for(item, now)

          item_key =
            if is_binary(item["sourceId"]) and item["sourceId"] != "",
              do: CommaWeb.ProactiveCheck.Closure.item_key(item),
              else: nil

          %{
            "outcome" => "routed",
            "key" => item_key,
            "url" => item["url"],
            "decision" => item["decision"],
            "reason" => item["reason"],
            "urgency" => item["urgency"],
            "role" => item["role"],
            "pool" => pool,
            "reserve" => ProactiveCheck.reserve_eligible?(item, now),
            "assessment" => Map.delete(item["assessment"], "continues"),
            "continues" => get_in(item["assessment"], ["continues", "subject"]),
            "message" => message,
            "linked" => matter["linked"],
            "research" => research,
            "due_ms" => due_ms(item)
          }

        {_, [{matter, {:error, reason}} | _]} ->
          %{
            "outcome" => "error",
            "url" => matter["url"],
            "error" => inspect(reason),
            "research" => research,
            "messages" => last_messages
          }
      end

    %{report: Map.reject(report, fn {_key, value} -> is_nil(value) end), bytes: total_bytes}
  end

  defp due_ms(item) do
    with due when is_binary(due) <- get_in(item, ["assessment", "due"]),
         {:ok, at, _offset} <- DateTime.from_iso8601(due),
         do: DateTime.to_unix(at, :millisecond),
         else: (_ -> nil)
  end

  @matters_days 60
  @matters_limit 20

  # A case's Home matters, in the shape the judgment reads them
  # (`ProactiveCheck.matters/3`): within 60 days, newest first, capped at 20.
  defp matters(kase, %DateTime{} = now) do
    cutoff_ms = DateTime.to_unix(now, :millisecond) - @matters_days * 86_400_000

    (kase["matters"] || [])
    |> Enum.with_index()
    |> Enum.flat_map(fn {matter, idx} ->
      case matter_changed_at_ms(matter) do
        ms when is_integer(ms) and ms >= cutoff_ms -> [{matter, ms, idx}]
        _ -> []
      end
    end)
    |> Enum.sort_by(fn {_matter, ms, idx} -> {-ms, idx} end)
    |> Enum.take(@matters_limit)
    |> Enum.with_index(1)
    |> Enum.map(fn {{matter, _ms, _orig_idx}, index} ->
      existing_key =
        case matter["key"] do
          k when is_binary(k) and k != "" -> k
          _ -> "replay-matter-#{index}"
        end

      matter
      |> Map.delete("_replay_keys")
      |> Map.put("id", "m#{index}")
      |> Map.put("key", existing_key)
    end)
  end

  defp matter_changed_at_ms(%{"changedAt" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp matter_changed_at_ms(%{"changed_at" => ms}) when is_integer(ms), do: ms
  defp matter_changed_at_ms(_), do: nil

  # Recorded provider API responses by URL, and recorded web pages for `:web`.
  defp http(kase, :web, url) do
    case Enum.find(kase["web"] || [], &(&1["url"] == url)) do
      %{} = page -> {:ok, page}
      nil -> {:error, :unrecorded}
    end
  end

  defp http(kase, _provider, url) do
    case Enum.find(kase["http"] || [], &same_request?(&1["url"], url)) do
      %{"body" => body} -> {:ok, body}
      nil -> {:error, :unrecorded}
    end
  end

  # The Slack Web API host differs between environments; the path and query
  # name the request.
  defp same_request?(recorded, url) do
    {a, b} = {URI.parse(recorded), URI.parse(url)}
    a.path == b.path and URI.decode_query(a.query || "") == URI.decode_query(b.query || "")
  end

  # Home messages as the Conversations store lists them, oldest first.
  defp home(kase) do
    Enum.map(kase["home"] || [], fn message ->
      %{
        "kind" => "message",
        "actor_type" => message["from"],
        "content" => [%{"type" => "text", "text" => message["text"]}]
      }
      |> then(fn row ->
        if is_nil(message["created_at"]),
          do: row,
          else: Map.put(row, "created_at", message["created_at"])
      end)
    end)
  end

  # Models often wrap JSON in prose or a fence; the first object is the answer.
  defp decode(text) do
    case Regex.run(~r/\{.*\}/s, text) do
      [json] -> Comma.RecommendationDraft.decode(json)
      _ -> {:error, :no_json_in_answer}
    end
  end

  defp label_judgment(judgment, labels) do
    judgment
    |> Map.update("url", nil, &(labels[&1] || &1))
    |> Map.update("screened", nil, fn screened ->
      Enum.map(screened, fn row -> Map.update(row, "url", nil, &(labels[&1] || &1)) end)
    end)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.delete("messages")
  end

  # The case's expectations, with a scenario's own taking precedence.
  defp checks(expect, scenario, report) do
    expect = Map.merge(expect, scenario["expect"] || %{})
    judgment = report["judgment"]

    [
      {"collected", expect["collected_any"],
       fn labels -> Enum.any?(labels, &(&1 in report["collected"])) end},
      {"not_routed", expect["not_routed"],
       fn labels -> judgment["outcome"] != "routed" or judgment["url"] not in labels end},
      {"routed", expect["routed_any"],
       fn labels -> judgment["outcome"] == "routed" and judgment["url"] in labels end},
      {"decision", expect["decision_any"], fn decisions -> judgment["decision"] in decisions end},
      {"continues", expect["continues_any"],
       fn subjects -> judgment["continues"] in subjects end},
      {"role", expect["role_any"], fn roles -> judgment["role"] in roles end},
      {"reserve", expect["reserve"], fn reserve -> judgment["reserve"] == true == reserve end},
      {"repeats", expect["repeats"],
       fn repeats -> get_in(judgment, ["assessment", "repeats"]) == repeats end},
      {"researched", expect["researched"],
       fn expected ->
         match?([_ | _], get_in(judgment, ["research", "queries"])) == expected
       end},
      {"used_context", expect["used_context"],
       fn expected -> is_map(judgment["research"]) == expected end},
      {"message_contains", expect["message_contains_any"],
       fn needles ->
         msg = String.downcase(judgment["message"] || "")
         Enum.any?(needles, &String.contains?(msg, String.downcase(&1)))
       end}
    ]
    |> Enum.reject(fn {_name, labels, _check} -> is_nil(labels) end)
    |> Enum.map(fn {name, labels, check} ->
      %{"check" => name, "labels" => labels, "pass" => check.(labels)}
    end)
  end

  defp member_identity(%{"memberIdentity" => %{} = identity}) when map_size(identity) > 0,
    do: identity

  defp member_identity(%{"owner" => %{} = owner}) do
    slack_account =
      %{
        "toolkit" => "slack",
        "userId" => owner["user"],
        "name" => owner["handle"]
      }
      |> Enum.reject(fn {_k, v} -> not is_binary(v) or String.trim(v) == "" end)
      |> Map.new()

    accounts = if Map.has_key?(slack_account, "userId"), do: [slack_account], else: []

    identity =
      %{
        "name" => owner["name"],
        "email" => owner["mail"] || owner["email"],
        "accounts" => accounts
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end)
      |> Map.new()

    if map_size(identity) > 0, do: identity, else: nil
  end

  defp member_identity(_kase), do: nil

  # ---------------------------------------------------------------------------
  # Desktop T/R cross-space replay (`REQ-GOV-02`)
  # ---------------------------------------------------------------------------

  @doc """
  Replays a recorded cross-space desktop T/R case through the production
  anchored read normalization (`CommaWeb.ProactiveAnchorRead`), the unified
  evaluation (`ProactiveCheck.Pipeline.run_tr/3`), the owner responsibility
  filter and lane arbitration (`SalixStore.ProactiveKernel.tr_lane/1`), and the
  silent PRD generation and provenance check (`CommaWeb.ProactivePrd`), with
  no provider, database or Home.

  Each scenario records the strong `anchor` URL the owner was at, the
  provider `objects` by anchor key (Slack threads, GitHub issues, unreadable
  documents left out), the Decide answers (`decide`) and the model's PRD
  answer (`prd`). `expect` names the outcome: `lane`, `draft`, phrases the
  draft's sections must or must not hold, and an `other_anchor` whose root
  must stay apart. Returns one report per scenario with its `checks`.
  """
  def run_cross_space(kase) do
    Enum.map(kase["scenarios"] || [], &cross_space_scenario(kase, &1))
  end

  defp cross_space_scenario(kase, scenario) do
    owner = kase["owner"]
    {:ok, anchor} = SalixStore.ProactiveKernel.anchor(scenario["anchor"])
    scope = cross_space_scope(owner)
    toolkit = CommaWeb.ProactiveAnchorRead.toolkit(anchor["type"])
    subject = scope.grants[toolkit].subject

    root =
      Comma.ProactiveRootIdentity.root(owner["id"], owner["workspace_id"], subject, anchor)

    {:ok, now, _} = DateTime.from_iso8601(scenario["now"] || kase["now"])
    objects = scenario["objects"] || %{}

    read_port = fn _op, %{"key" => key}, _scope ->
      case objects[key] do
        %{} = object ->
          {:ok,
           object
           |> Map.put_new("subject", scope.grants[toolkit_of(key)].subject)
           |> Map.put_new("content", edge_content(object))}

        nil ->
          {:error, :denied}
      end
    end

    decide = scenario["decide"] || %{}

    decide_port = fn _args, entrypoint, _deadline ->
      case entrypoint do
        "proactive_tr_pregate" ->
          choice = get_in(decide, ["pregate", "choice"]) || "escalate"
          bp = get_in(decide, ["pregate", "bp"]) || 5_000

          {:ok,
           %{
             "answers" => %{
               "gate" => %{"choice" => choice, "probabilities_bp" => %{choice => bp}}
             }
           }}

        "proactive_tr_evaluate" ->
          answers =
            Map.new(decide["evaluate"] || %{}, fn {name, bp} ->
              {name, %{"probability_bp" => bp}}
            end)

          {:ok, %{"answers" => answers}}
      end
    end

    ports = %{
      clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now, monotonic_ms: fn -> 0 end},
      decide: decide_port,
      sources: %{read: read_port}
    }

    {:ok, read} = CommaWeb.ProactiveAnchorRead.read(scope, root, :none, ports)

    {lane, draft} =
      case CommaWeb.ProactiveCheck.Pipeline.run_tr(read, %{dismissed: false}, ports) do
        {:quiet, _} ->
          {"quiet", nil}

        {:error, _} ->
          {"abstain", nil}

        {:ok, scores} ->
          bars = CommaWeb.ProactiveTr.bars()

          case SalixStore.ProactiveKernel.tr_lane(%{
                 tr: %{},
                 intent_epoch: "e1",
                 accepted?: false,
                 r?: scores.r_bp >= bars.r,
                 t?: scores.t_bp >= bars.t,
                 owner_responsible?: CommaWeb.ProactiveTr.owner_responsible?(read),
                 complete?: read["complete"],
                 at_anchor?: true
               }) do
            {:lane, "R"} ->
              llm = fn _input, _opts -> {:ok, scenario["prd"]} end

              case CommaWeb.ProactivePrd.generate(read, llm) do
                {:ok, prd} -> {"R", prd.markdown}
                {:error, reason} -> {"R_failed:" <> Atom.to_string(reason), nil}
              end

            {:lane, "T"} ->
              {"T", nil}

            {:lane, "T", :fallback} ->
              {"T", nil}

            {:skip, reason} ->
              {Atom.to_string(reason), nil}
          end
      end

    other_root =
      with url when is_binary(url) <- get_in(scenario, ["expect", "other_anchor"]),
           {:ok, other} <- SalixStore.ProactiveKernel.anchor(url) do
        Comma.ProactiveRootIdentity.root(owner["id"], owner["workspace_id"], subject, other).root_key
      else
        _ -> nil
      end

    report = %{
      "scenario" => scenario["name"],
      "root_key" => root.root_key,
      "evidence_rev" => read["evidence_rev"],
      "edges" => Enum.map(read["edges"], &Map.take(&1, ~w(key kind read_status mutual))),
      "lane" => lane,
      "draft" => draft,
      "citations" => CommaWeb.ProactivePrd.citation_ids(read) |> MapSet.to_list() |> Enum.sort(),
      "other_root_key" => other_root
    }

    Map.put(report, "checks", cross_space_checks(scenario["expect"] || %{}, report))
  end

  defp cross_space_scope(owner) do
    grants =
      for {toolkit, account} <- Map.take(owner, ~w(slack github)), into: %{} do
        identity = %{
          "provider_user_id" => account["user"],
          "provider_workspace_id" => account["team"]
        }

        {toolkit,
         %{
           source: %{"connectionId" => "replay-" <> toolkit, "appId" => toolkit},
           identity: identity,
           subject: Comma.ProactiveRootIdentity.subject(toolkit, identity)
         }}
      end

    %{owner_id: owner["id"], workspace_id: owner["workspace_id"], grants: grants}
  end

  defp toolkit_of(key) do
    key |> String.split(":", parts: 2) |> hd() |> CommaWeb.ProactiveAnchorRead.toolkit()
  end

  defp edge_content(object) do
    (object["messages"] || [])
    |> Enum.filter(&SalixStore.ProactiveKernel.human_message?/1)
    |> Enum.map_join("\n", &"[#{&1["id"]}] #{&1["text"]}")
  end

  defp cross_space_checks(expect, report) do
    draft = report["draft"] || ""

    [
      {"lane", Map.get(expect, "lane"), fn lane -> report["lane"] == lane end},
      {"draft", Map.get(expect, "draft"), fn want -> report["draft"] != nil == want end},
      {"draft_includes", Map.get(expect, "draft_includes"),
       fn phrases -> Enum.all?(phrases, &String.contains?(draft, &1)) end},
      {"draft_excludes", Map.get(expect, "draft_excludes"),
       fn phrases -> not Enum.any?(phrases, &String.contains?(draft, &1)) end},
      {"deferred_includes", Map.get(expect, "deferred_includes"),
       fn phrases -> Enum.all?(phrases, &String.contains?(section(draft, "Deferred"), &1)) end},
      {"scope_excludes", Map.get(expect, "scope_excludes"),
       fn phrases ->
         not Enum.any?(phrases, &String.contains?(section(draft, "Agreed scope"), &1))
       end},
      {"separate_root", Map.get(expect, "other_anchor"),
       fn _ ->
         is_binary(report["other_root_key"]) and report["other_root_key"] != report["root_key"]
       end},
      {"unread_edges", Map.get(expect, "unread_edges"),
       fn count -> Enum.count(report["edges"], &(&1["read_status"] != "verified")) == count end}
    ]
    |> Enum.reject(fn {_name, want, _fun} -> is_nil(want) end)
    |> Enum.map(fn {name, want, fun} -> %{"name" => name, "ok" => fun.(want) == true} end)
  end

  defp section(markdown, label) do
    case String.split(markdown, "## " <> label <> "\n", parts: 2) do
      [_, rest] -> rest |> String.split("\n## ", parts: 2) |> hd()
      _ -> ""
    end
  end
end
