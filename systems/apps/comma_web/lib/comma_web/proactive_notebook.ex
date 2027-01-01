defmodule CommaWeb.ProactiveNotebook do
  @moduledoc """
  The owner's proactive notebook: a read-only on-demand Markdown projection at
  `/Comma/Notebook.md` showing what Comma follows for them, what it decided and
  why, and what it watches.

  The Home Conversation's matters, the member source pool, the owner's watch
  Loops, open threads, and portrait stay the only state. No background worker
  writes or mirrors this file into S3; Drive's System Files
  (`CommaWeb.AgentFiles`) and proactive screening (`CommaWeb.ProactiveCheck`)
  render it lazily on read while the owner is the Workspace's only member.
  """

  alias CommaWeb.{HomeMail, Proactive, ProactiveWatch}
  alias SalixIM.{Conversations, MailInteraction}

  @path "/Comma/Notebook.md"

  # Bounds of each section; the notebook is a summary, not an archive.
  @section_limit 12
  @judged_limit 24
  @recent_ms 7 * 24 * 60 * 60 * 1000
  @needs_you_ms 3 * 24 * 60 * 60 * 1000
  @open_thread_fresh_ms 7 * 24 * 60 * 60 * 1000
  @threads_shown 5
  @desktop_focus_shown 5
  @context_bytes 10_000

  @doc "The canonical virtual path of the owner's proactive notebook."
  def path, do: @path

  @doc "Whether the owner is the Workspace's sole active member and may see the private notebook."
  def private?(workspace, owner) when is_map(workspace) and is_binary(owner) do
    Enum.map(workspace["members"] || [], & &1["user_id"]) == [owner]
  end

  def private?(_workspace, _owner), do: false

  @doc "The notebook path when the owner is the Workspace's only member, for `proactive.state`."
  def locate(workspace, owner) when is_map(workspace) and is_binary(owner) do
    if private?(workspace, owner), do: @path, else: nil
  end

  def locate(_workspace, _owner), do: nil

  @doc false
  # Rolling-deploy drain stub: completes any legacy queued `ProactiveNotebook`
  # Oban jobs cleanly without touching S3.
  def perform(_job), do: :ok

  @doc """
  Renders `/Comma/Notebook.md` on demand for `owner` when they are the
  Workspace's sole member. Optional `preloaded` map may pass `:ctx`, `:home`,
  `:conversation`, `:profile`, and `:portrait` to avoid duplicate lookups.
  """
  def render_for(workspace, owner, preloaded \\ %{})

  def render_for(workspace, owner, preloaded)
      when is_map(workspace) and is_binary(owner) and is_map(preloaded) do
    if private?(workspace, owner) do
      with {:ok, ctx, home} <- resolve_home(workspace, owner, preloaded),
           {:ok, conversation} <- resolve_conversation(ctx, home, preloaded),
           {:ok, monitors} <- ProactiveWatch.status(ctx) do
        now = SystemsClock.system_time(:millisecond)
        profile = Map.get_lazy(preloaded, :profile, fn -> profile(workspace, owner) end)

        portrait =
          Map.get_lazy(preloaded, :portrait, fn ->
            CommaWeb.MemberPortrait.statements(workspace)
          end)

        desktop_focus =
          Map.get_lazy(preloaded, :desktop_focus, fn ->
            if profile do
              CommaWeb.ProactiveOwnerContext.desktop_focus(
                workspace,
                owner,
                conversation,
                profile,
                DateTime.from_unix!(now, :millisecond)
              )
            else
              []
            end
          end)

        facts = %{
          now: now,
          locale: Comma.Accounts.locale(owner),
          timezone: (profile && profile.timezone) || "Etc/UTC",
          automatic: MailInteraction.enabled?(conversation, owner),
          proactive_health:
            profile && CommaWeb.ProactiveCheck.Cooldowns.proactive_health(workspace, profile.id),
          quiet_window: MailInteraction.upcoming_or_active_quiet_window(conversation, owner, now),
          matters: matters(conversation, owner),
          monitors: monitors,
          scope_rules: MailInteraction.active_scope_rules(conversation, owner, now),
          sources: if(profile, do: Comma.MemberSourceItems.states(profile.id), else: []),
          judged:
            if(profile, do: Comma.MemberSourceItems.judged(profile.id, @judged_limit), else: []),
          obligations:
            if(profile,
              do: Comma.MemberSourceItems.active_obligations(profile.id, @section_limit),
              else: []
            ),
          briefing: briefing(workspace, owner, conversation),
          portrait: portrait,
          desktop_focus: desktop_focus,
          open_threads: if(profile, do: Comma.OpenThreads.list(profile.id), else: [])
        }

        {:ok, render(facts)}
      end
    else
      {:error, :not_found}
    end
  end

  def render_for(_workspace, _owner, _preloaded), do: {:error, :not_found}

  @doc """
  The notebook as the proactive screening reads it: rendered on demand without
  what Comma did not interrupt the owner about, what is done and the portrait
  (the screening input carries it as `member`), cut at a line end within
  #{@context_bytes} bytes. `nil` while the owner is not the Workspace's only
  member.
  """
  def context(workspace, owner, _agent_id, preloaded \\ %{}) do
    case render_for(workspace, owner, preloaded) do
      {:ok, body} when body != "" ->
        skipped =
          for locale <- ["zh-CN", "en"],
              t = text(locale),
              h <- [t.desktop_focus, t.quiet, t.done, t.portrait],
              do: "## " <> h

        body
        |> String.split(~r/\n(?=## )/)
        |> Enum.reject(&(hd(String.split(&1, "\n", parts: 2)) in skipped))
        |> Enum.join("\n")
        |> strip_briefing()
        |> cut(@context_bytes)

      _ ->
        nil
    end
  end

  @doc """
  Removes the `open_threads` section from a rendered notebook string (used when
  checking whether visible open-thread lines are present or building a view
  without open threads).
  """
  def strip_open_threads(notebook) when is_binary(notebook) and notebook != "" do
    notebook
    |> String.split(~r/\n(?=## )/)
    |> Enum.reject(&open_threads_section_heading?/1)
    |> Enum.join("\n")
  end

  def strip_open_threads(other), do: other

  @doc """
  Extracts only the `open_threads` section from a rendered notebook string,
  returning `""` when absent.
  """
  def open_threads_section(notebook) when is_binary(notebook) and notebook != "" do
    notebook
    |> String.split(~r/\n(?=## )/)
    |> Enum.filter(&open_threads_section_heading?/1)
    |> Enum.join("\n")
  end

  def open_threads_section(_other), do: ""

  defp open_threads_section_heading?(section) do
    prefixes =
      for locale <- ["zh-CN", "en"], do: "## " <> text(locale).open_threads

    short_prefixes = ["## What you may have left open", "## 你可能还没结的事"]
    heading = hd(String.split(section, "\n", parts: 2))
    heading in prefixes or String.starts_with?(heading, short_prefixes)
  end

  @doc """
  Removes the `Latest briefing` / `最新简报` Routine snapshot section from a
  rendered notebook string so proactive screening never treats an unpushed
  Routine snapshot as already delivered to Home.
  """
  def strip_briefing(notebook) when is_binary(notebook) and notebook != "" do
    prefixes = for locale <- ["zh-CN", "en"], do: "## " <> text(locale).briefing

    notebook
    |> String.split(~r/\n(?=## )/)
    |> Enum.reject(fn section ->
      heading = hd(String.split(section, "\n", parts: 2))
      String.starts_with?(heading, prefixes)
    end)
    |> Enum.join("\n")
  end

  def strip_briefing(other), do: other

  defp resolve_home(_workspace, _owner, %{ctx: ctx, home: home})
       when is_map(ctx) and is_binary(home),
       do: {:ok, ctx, home}

  defp resolve_home(%{"default_group_id" => group}, owner, _preloaded) when is_binary(group) do
    case HomeMail.context(%{"id" => owner}, %{}, group) do
      {:ok, _workspace, ctx, home} -> {:ok, ctx, home}
      error -> error
    end
  end

  defp resolve_home(_workspace, _owner, _preloaded), do: {:error, :not_found}

  defp resolve_conversation(_ctx, _home, %{conversation: %{} = conversation}),
    do: {:ok, conversation}

  defp resolve_conversation(ctx, home, _preloaded) do
    case Conversations.get_group_conversation_record(ctx.group_id, home) do
      {:ok, conversation} -> {:ok, conversation}
      {:error, :not_found} -> {:ok, %{"metadata" => %{}}}
      error -> error
    end
  end

  defp cut(text, limit) when byte_size(text) <= limit, do: text

  defp cut(text, limit) do
    head = binary_part(text, 0, limit)

    case :binary.matches(head, "\n") do
      [] -> ""
      ends -> binary_part(head, 0, elem(List.last(ends), 0))
    end
  end

  @doc """
  The judged pool items that are the owner's next actions (`next_actions`)
  and that wait on someone else (`waiting`), as the notebook lists them, for
  `proactive.state`, while the owner is the Workspace's only member. Each
  names its title, link, level, outcome and, while deferred, the reason and
  the time it is judged again. `open_threads` lists what the owner left open
  in their own messages, every open one, with the ID `proactive.thread`
  takes (`open_thread_rows/1`).
  """
  def pool_lists(workspace, owner, opts \\ []) do
    # Like the notebook, private source titles only while the owner is the
    # Workspace's only member.
    {judged, obligations, threads, states} =
      case private?(workspace, owner) &&
             Keyword.get_lazy(opts, :profile, fn -> profile(workspace, owner) end) do
        %{id: id} ->
          {
            Comma.MemberSourceItems.judged(id, @judged_limit),
            Comma.MemberSourceItems.active_obligations(id, @section_limit),
            Comma.OpenThreads.list(id),
            Comma.MemberSourceItems.states(id)
          }

        _ ->
          {[], [], [], []}
      end

    row = fn item ->
      due = get_in(item.attention || %{}, ["assessment", "due"])

      %{
        "title" => Comma.ProviderDisplay.humanize_text(item.title, item.facts),
        "url" => item.url
      }
      |> Map.merge(
        Map.take(item.attention || %{}, ~w(urgency outcome reason next_at due_at role))
      )
      |> then(&if(is_binary(due) and due != "", do: Map.put(&1, "due", due), else: &1))
    end

    %{
      "next_actions" => Enum.map(obligations, row),
      "waiting" =>
        judged
        |> Enum.filter(&(&1.attention["outcome"] == "waiting"))
        |> Enum.take(@section_limit)
        |> Enum.map(row),
      "open_threads" => open_thread_rows(threads),
      "source_health" => source_health(states),
      "routine_sources" => routine_sources(workspace, owner, states)
    }
    |> then(fn lists ->
      if opts[:direct_home] == true and private?(workspace, owner) do
        known = MapSet.new(lists["next_actions"] ++ lists["waiting"], & &1["url"])

        recent =
          for i <- visible_items(opts[:profile], nil, opts[:rules], 8, known) do
            body = if is_binary(i.excerpt) and i.excerpt != "", do: i.excerpt, else: i.title

            author =
              clean(i.quote["author"]) || clean(get_in(i.facts, ["userNames", i.facts["sender"]]))

            %{
              "title" =>
                body
                |> Comma.ProviderDisplay.humanize_text(i.facts)
                |> String.replace(~r/\s+/u, " ")
                |> String.trim()
                |> String.slice(0, 240),
              "author" => author,
              "channel" => Comma.ProviderDisplay.channel_label(i.toolkit, i.facts["channelName"]),
              "url" => i.url,
              "source" => i.toolkit,
              "time" => DateTime.to_iso8601(i.changed_at),
              "status" => if(is_nil(i.attention), do: "unscreened", else: "screened")
            }
            |> Map.reject(fn {_key, v} -> v in [nil, ""] end)
          end

        focus =
          workspace
          |> CommaWeb.StandingMemoryAdapter.closed_portrait_statements()
          |> CommaWeb.MemberPortrait.entries()
          |> Enum.take(8)

        Map.merge(lists, %{"focus" => focus, "recent_pool" => recent})
      else
        lists
      end
    end)
  end

  def visible_items(profile, toolkit, rules, limit, known \\ MapSet.new())
  def visible_items(nil, _, _, _, _), do: []

  def visible_items(profile, toolkit, rules, limit, known) do
    filter_items(
      Comma.MemberSourceItems.current_for_toolkit(profile, toolkit).items,
      rules,
      limit,
      known
    )
  end

  def filter_items(items, rules, limit, known) do
    items
    |> Stream.reject(fn i ->
      item = %{"url" => i.url, "facts" => i.facts, "toolkit" => i.toolkit}
      key = SalixIM.ProactiveScope.key_from_item(item)

      MapSet.member?(known, i.url) or get_in(rules, [key, "mode"]) == "muted" or
        (i.toolkit == "slack" and not CommaWeb.ProactiveBriefing.reply_target?(item))
    end)
    |> Enum.take(limit)
    |> Enum.map(fn i ->
      title = Comma.ProviderDisplay.humanize_text(i.title, i.facts)
      %{i | title: String.slice(title, 0, 90)}
    end)
  end

  @doc """
  Deterministic per-provider Routine source readiness for `proactive.state`,
  covering every provider in `RecommendationPreviewCatalog.member_toolkits/0`
  even when disconnected or bound under a non-canonical alias.
  """
  def routine_sources(workspace, owner, states \\ nil)

  def routine_sources(%{"default_group_id" => group_id} = workspace, owner, states)
      when is_binary(group_id) and group_id != "" and is_binary(owner) and owner != "" do
    bindings = Salix.Control.OAuthBindings.list(group_id)
    owner_principal = SalixAgent.Principal.encode!({:comma_user, owner})
    org_policy = SalixStore.OAuth.LarkSuite.OrgPolicy.for_group(group_id)

    health_by_toolkit =
      states
      |> resolve_source_states(workspace, owner)
      |> source_health()
      |> Enum.group_by(& &1["toolkit"])
      |> Map.new(fn {toolkit, rows} ->
        {toolkit, Enum.min_by(rows, &health_rank(&1["status"]))}
      end)

    Enum.map(CommaWeb.RecommendationPreviewCatalog.member_toolkits(), fn provider ->
      expected_alias = CommaWeb.RecommendationPreviewCatalog.binding_alias(provider)
      member_only? = CommaWeb.RecommendationPreviewCatalog.member_only?(provider)

      visible =
        Enum.filter(bindings, fn b ->
          b["provider"] == provider and
            if(member_only?,
              do: b["owner"] == owner_principal,
              else: b["owner"] in [nil, "", owner_principal]
            )
        end)

      canonical = Enum.find(visible, &(&1["alias"] == expected_alias))

      non_canonical_aliases =
        visible
        |> Enum.filter(&(&1["alias"] != expected_alias and &1["owner"] == owner_principal))
        |> Enum.map(&to_string(&1["alias"] || ""))
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> Enum.sort()

      health = Map.get(health_by_toolkit, provider)

      base = %{
        "provider" => provider,
        "expected_alias" => expected_alias
      }

      base
      |> put_routine_source_status(
        provider,
        canonical,
        non_canonical_aliases,
        health,
        org_policy
      )
      |> maybe_put_health_fields(health)
    end)
  end

  def routine_sources(_workspace, _owner, _states), do: []

  defp resolve_source_states(states, _workspace, _owner) when is_list(states), do: states

  defp resolve_source_states(_states, workspace, owner) do
    case private?(workspace, owner) && profile(workspace, owner) do
      %{id: id} -> Comma.MemberSourceItems.states(id)
      _ -> []
    end
  end

  defp health_rank("reconnect"), do: 0
  defp health_rank("failed"), do: 1
  defp health_rank("partial"), do: 2
  defp health_rank("ok"), do: 3
  defp health_rank(_), do: 4

  defp put_routine_source_status(base, provider, canonical, non_canonical_aliases, health, policy) do
    alias SalixStore.OAuth.LarkSuite.OrgPolicy

    policy_state =
      if provider in ~w(feishu lark) do
        case policy do
          {:ok, {:team, p}} ->
            cond do
              OrgPolicy.capability_disabled?(p, "routine") ->
                {:disabled, "org_policy", false}

              OrgPolicy.capability_disabled?(p, "im_read") and
                  OrgPolicy.capability_disabled?(p, "calendar") ->
                {:disabled, "org_policy", false}

              OrgPolicy.capability_disabled?(p, "im_read") ->
                {:ok, nil, true}

              true ->
                {:ok, nil, false}
            end

          {:error, :org_policy_unavailable} ->
            {:disabled, "org_policy_unavailable", false}

          _ ->
            {:ok, nil, false}
        end
      else
        {:ok, nil, false}
      end

    case policy_state do
      {:disabled, reason, _} ->
        base
        |> Map.put("status", "disabled")
        |> Map.put("reason", reason)

      {:ok, nil, im_read_disabled?} ->
        base
        |> classify_routine_binding(canonical, non_canonical_aliases, health)
        |> then(fn map ->
          if im_read_disabled?, do: Map.put(map, "im_read_disabled", true), else: map
        end)
    end
  end

  defp classify_routine_binding(base, %{} = canonical, _non_canonical, health) do
    cond do
      canonical["enabled"] == false ->
        base |> Map.put("status", "disabled") |> Map.put("reason", "binding_disabled")

      canonical["status"] in ~w(reauthorization_required revoked) ->
        base |> Map.put("status", "reconnect") |> Map.put("reason", canonical["status"])

      is_map(health) and health["status"] == "reconnect" ->
        base
        |> Map.put("status", "reconnect")
        |> Map.put("reason", health["failure_class"] || "reconnect")

      canonical["status"] == "active" ->
        Map.put(base, "status", "connected")

      true ->
        base
        |> Map.put("status", "reconnect")
        |> Map.put("reason", canonical["status"] || "unavailable")
    end
  end

  defp classify_routine_binding(base, nil, [_ | _] = found_aliases, _health) do
    base
    |> Map.put("status", "alias_mismatch")
    |> Map.put("found_aliases", found_aliases)
  end

  defp classify_routine_binding(base, nil, [], _health),
    do: Map.put(base, "status", "missing")

  defp maybe_put_health_fields(map, %{} = health) do
    map
    |> then(fn acc ->
      if is_binary(health["status"]),
        do: Map.put(acc, "source_status", health["status"]),
        else: acc
    end)
    |> then(fn acc ->
      if is_binary(health["collected_at"]),
        do: Map.put(acc, "collected_at", health["collected_at"]),
        else: acc
    end)
  end

  defp maybe_put_health_fields(map, _health), do: map

  @doc """
  Per-source collection health summary for `proactive.state`, distinguishing
  healthy reads from partial warnings, read failures, and broken OAuth/scope
  grants that need member reconnection.
  """
  def source_health(states) when is_list(states) do
    states
    |> Enum.reject(&(&1.source_id == Comma.MemberSourceItems.discovery_source_id()))
    |> Enum.map(fn state ->
      name = if state.app in [nil, ""], do: state.toolkit, else: state.app
      class = if is_map(state.failure), do: state.failure["class"]

      status =
        cond do
          failed_latest?(state) and class == "reconnect" -> "reconnect"
          failed_latest?(state) -> "failed"
          is_nil(state.collected_at) -> "waiting"
          is_map(state.failure) -> "partial"
          true -> "ok"
        end

      %{
        "source_id" => state.source_id,
        "toolkit" => state.toolkit,
        "name" => name,
        "status" => status,
        "failure_class" => class,
        "collected_at" => state.collected_at && DateTime.to_iso8601(state.collected_at),
        "attempted_at" => state.attempted_at && DateTime.to_iso8601(state.attempted_at)
      }
    end)
  end

  @doc """
  The owner's threads as `proactive.state` lists them: every open one, which
  the notebook promises Comma can show (`Comma.OpenThreads` keeps at most 40),
  then the latest resolved ones.
  """
  def open_thread_rows(threads) do
    {open, rest} = Enum.split_with(threads, &(&1.status == "open"))
    resolved = rest |> Enum.filter(&(&1.status == "resolved")) |> Enum.take(@section_limit)

    Enum.map(
      open ++ resolved,
      &%{
        "id" => &1.id,
        "kind" => &1.kind,
        "status" => &1.status,
        "summary" => &1.summary,
        "url" => &1.url,
        "due_on" => &1.due_on && Date.to_iso8601(&1.due_on)
      }
    )
  end

  # The items of the owner's latest published Routine briefing, each with the
  # Home matter that follows it, if any. Routine and proactive attention share
  # these matter keys (`CommaWeb.ProactiveRoutine.reference/6`).
  defp briefing(workspace, owner, conversation) do
    # The published snapshot stays the briefing while a run refreshes or after
    # a failed run.
    with {:ok, %{"snapshot" => snapshot}} when is_map(snapshot) <-
           Comma.Recommendations.read_existing(%{"id" => owner}, %{}, workspace["id"]) do
      entries = MailInteraction.entries(conversation)

      %{
        generated_at: snapshot["generatedAt"],
        items:
          snapshot
          |> CommaWeb.ProactiveRoutine.items()
          |> Enum.map(fn item ->
            matter = entries[MailInteraction.key(item["source_id"], item["source_ref"])]

            %{
              "title" => item["title"],
              "url" => item["url"],
              "matter" => if(is_map(matter) and matter["owner_id"] == owner, do: matter)
            }
          end)
      }
    else
      _ -> nil
    end
  end

  @doc "The owner's Home matters the notebook lists."
  def matters(conversation, owner) do
    MailInteraction.entries(conversation)
    |> Enum.filter(fn {_key, entry} ->
      entry["owner_id"] == owner and visible_open_web_matter?(entry)
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp visible_open_web_matter?(entry) do
    if entry["account_id"] == Comma.MemberSourceItems.discovery_source_id() do
      match?(%{"decision" => "notify"}, entry["decision"]) and
        is_nil(entry["pending"]) and
        entry["state"] not in ["quiet", "snoozed", "failed"]
    else
      true
    end
  end

  defp profile(workspace, owner) do
    case Comma.Recommendations.get_runtime_profile(workspace["id"], owner) do
      {:ok, profile} -> profile
      _ -> nil
    end
  end

  @doc """
  Renders the notebook. `facts` holds `:now`, `:locale`, `:timezone`,
  `:automatic`, `:notifications` and `:urgent` (notification budget tuples
  for ordinary and critical matters), the owner's `:matters`,
  watch `:monitors`, pool source `:sources`, `:judged` pool items and the
  latest Routine `:briefing` (`nil`, or its `:generated_at` and `:items`),
  the Condensed Workspace statements (`:portrait`), of which it lists the
  portrait (`CommaWeb.MemberPortrait`), and the owner's `:open_threads`
  (`Comma.OpenThreads`), of which it lists the open ones.
  """
  def render(facts) do
    t = text(facts.locale)
    # The briefing handoff has its own section, built from Routine.
    matters =
      facts.matters
      |> Enum.reject(&(&1["account_id"] == "routine" and &1["thread_id"] == "briefing"))
      |> Enum.map(&Map.put(&1, "section", place(&1, facts.now)))

    [
      "# " <> t.title,
      "",
      "> " <> t.intro,
      "",
      status_line(facts, t),
      section(t.today, rows(matters, "today", facts, t), t.empty_today),
      section(briefing_heading(facts, t), briefing_rows(facts, t), nil),
      section(t.later, rows(matters, "later", facts, t) ++ next_actions(facts, t), nil),
      section(t.waiting, rows(matters, "waiting", facts, t) ++ others_move(facts, t), nil),
      section(t.open_threads, open_threads(facts, t), nil),
      section(t.desktop_focus, desktop_focus_rows(facts, t), nil),
      section(t.watching, watching(facts, t), t.empty_watching),
      section(t.portrait, portrait(facts), nil),
      section(t.quiet, rows(matters, "quiet", facts, t) ++ judged(facts, t), nil),
      section(t.done, rows(matters, "done", facts, t), nil)
    ]
    |> List.flatten()
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  # What Comma knows about the owner: the portrait statements of the
  # Condensed Workspace, where the owner edits them.
  defp portrait(facts) do
    for %{"text" => text} <- Map.get(facts, :portrait) || [],
        String.starts_with?(text, ["About you · ", "关于你 · "]),
        do: "- " <> text
  end

  # What the owner left open in their own messages, at most five by
  # priority: a due date first (soonest first), then what the owner promised
  # someone, then the newest. Threads without news for a week leave the
  # notebook unless they carry an upcoming due date. The rest are counted.
  defp open_threads(facts, t) do
    today =
      facts.now
      |> DateTime.from_unix!(:millisecond)
      |> local(facts)
      |> DateTime.to_date()

    {shown, rest} =
      (Map.get(facts, :open_threads) || [])
      |> Enum.filter(&(&1.status == "open" and fresh_open_thread?(&1, facts.now, today)))
      |> Enum.sort_by(
        &{is_nil(&1.due_on), &1.due_on && Date.to_iso8601(&1.due_on), &1.kind != "promised",
         -DateTime.to_unix(&1.evidence_at)}
      )
      |> Enum.split(@threads_shown)

    rows =
      Enum.map(shown, fn thread ->
        due_part =
          case thread.due_on do
            %Date{} = d ->
              formatted = Calendar.strftime(d, "%m-%d")

              if Date.compare(d, today) == :lt,
                do: t.thread_overdue.(formatted),
                else: t.thread_due.(formatted)

            _ ->
              nil
          end

        parts =
          [
            t.thread_kind.(thread.kind),
            clean(thread.counterpart) && t.thread_counterpart.(clean(thread.counterpart)),
            due_part,
            match?(%DateTime{}, thread.evidence_at) &&
              t.thread_date.(date(thread.evidence_at, facts))
          ]
          |> Enum.filter(&is_binary/1)

        "- " <> link(thread.summary, thread.url) <> " — " <> Enum.join(parts, t.separator)
      end)

    case length(rest) do
      0 -> rows
      more -> rows ++ ["- " <> t.thread_more.(more)]
    end
  end

  defp desktop_focus_rows(facts, t) do
    (Map.get(facts, :desktop_focus) || [])
    |> Enum.filter(&(is_map(&1) and &1["status"] in ~w(draft_ready draft_steered accepted_task)))
    |> Enum.take(@desktop_focus_shown)
    |> Enum.map(fn item ->
      "- " <> link(item["title"], item["url"]) <> " — " <> desktop_focus_status_label(item, t)
    end)
  end

  defp desktop_focus_status_label(%{"status" => "draft_ready"} = item, t) do
    t.desktop_focus_draft_ready.(desktop_focus_kind_label(item["kind"], t))
  end

  defp desktop_focus_status_label(%{"status" => "draft_steered"} = item, t) do
    t.desktop_focus_draft_steered.(desktop_focus_kind_label(item["kind"], t))
  end

  defp desktop_focus_status_label(%{"status" => "accepted_task"}, t),
    do: t.desktop_focus_accepted_task

  defp desktop_focus_kind_label(kind, t) when is_binary(kind) and kind != "",
    do: t.desktop_focus_kind.(kind) || kind

  defp desktop_focus_kind_label(_kind, _t), do: nil

  @overdue_visible_days 14

  defp fresh_open_thread?(thread, now_ms, today) do
    evidence_fresh? =
      match?(%DateTime{}, thread.evidence_at) and
        now_ms - DateTime.to_unix(thread.evidence_at, :millisecond) <= @open_thread_fresh_ms

    active_or_recent_overdue_due? =
      match?(%Date{}, thread.due_on) and
        Date.compare(thread.due_on, Date.add(today, -@overdue_visible_days)) != :lt

    evidence_fresh? or active_or_recent_overdue_due?
  end

  defp section(_heading, [], nil), do: []
  defp section(heading, [], empty), do: ["", "## " <> heading, "", "_" <> empty <> "_"]
  defp section(heading, rows, _empty), do: ["", "## " <> heading, "" | rows]

  defp status_line(facts, t) do
    base = if facts.automatic, do: t.automatic_on, else: t.automatic_off

    notice =
      with true <- facts.automatic,
           %{"status" => "stalled", "kind" => kind, "since_at" => iso} <- facts[:proactive_health],
           {:ok, since, _} <- DateTime.from_iso8601(iso) do
        start = Calendar.strftime(local(since, facts), "%m-%d %H:%M")
        "**#{t.paused_since.(start)}** " <> stall_message(kind, facts.locale)
      else
        _ -> nil
      end

    Enum.reject([base, notice, quiet_window_line(facts, t)], &is_nil/1)
  end

  @doc false
  def stall_message("billing", "zh-CN"), do: "额度不足，自动提醒已暂停。充值后会自动恢复。"

  def stall_message("billing", _),
    do:
      "Automatic reminders are paused because you’re out of credits. They’ll resume automatically when you add credits."

  def stall_message("provider", "zh-CN"), do: "当前模型服务暂时不可用，自动提醒已暂停。切换到可用模型或等服务恢复后，提醒会自动恢复。"

  def stall_message("provider", _),
    do:
      "Automatic reminders are paused because the current model is unavailable. They’ll resume when you switch to an available model or the service recovers."

  defp quiet_window_line(facts, t) do
    case Map.get(facts, :quiet_window) do
      %{"from_ms" => from_ms, "until_ms" => until_ms} = qw
      when is_integer(from_ms) and is_integer(until_ms) and until_ms > facts.now ->
        reason = clean(qw["reason"])

        if from_ms <= facts.now do
          t.quiet_window_active.(time(until_ms, facts), reason)
        else
          t.quiet_window_scheduled.(time(from_ms, facts), time(until_ms, facts), reason)
        end

      _ ->
        nil
    end
  end

  # Where one matter belongs. A matter the Router told the owner about, or a
  # reminder the owner asked for that came due, needs them until it is handled.
  defp place(%{"state" => "handled"} = matter, now),
    do: if(recent?(matter, now), do: "done")

  defp place(%{"state" => "quiet"} = matter, now),
    do: if(recent?(matter, now), do: "quiet")

  defp place(%{"state" => "snoozed"}, _now), do: "later"
  defp place(%{"state" => "failed"}, _now), do: "waiting"
  defp place(%{"task_id" => task}, _now) when is_binary(task), do: "waiting"

  # A matter stays in "needs you" for a few days, then waits with the rest.
  defp place(matter, now) do
    fresh = is_integer(matter["changed_at"]) and now - matter["changed_at"] < @needs_you_ms

    cond do
      fresh and get_in(matter, ["decision", "decision"]) == "notify" ->
        "today"

      fresh and get_in(matter, ["last_command", "action"]) == "present" and
          matter["automatic"] != true ->
        "today"

      true ->
        "waiting"
    end
  end

  defp recent?(matter, now),
    do: is_integer(matter["changed_at"]) and now - matter["changed_at"] < @recent_ms

  defp rows(matters, name, facts, t) do
    matters
    |> Enum.filter(&(&1["section"] == name))
    |> Enum.sort_by(&{-(&1["changed_at"] || 0), &1["subject"] || ""})
    |> Enum.take(@section_limit)
    |> Enum.map(&("- " <> link(&1["subject"], &1["source_url"]) <> detail(&1, name, facts, t)))
  end

  defp detail(matter, name, facts, t) do
    parts =
      [
        matter["urgency"] in ~w(critical high ask) && t.urgency.(matter["urgency"]),
        name == "later" && is_integer(matter["run_at"]) &&
          t.recheck.(time(matter["run_at"], facts)),
        name == "later" && clean(MailInteraction.followup_reason(matter)),
        name == "waiting" && is_binary(matter["task_id"]) && t.in_task,
        name == "waiting" && matter["state"] == "failed" && t.failed,
        name == "done" && MailInteraction.dismissed_resolution?(matter["resolution"]) &&
          t.dismissed,
        is_binary(get_in(matter, ["continues", "subject"])) &&
          t.continues.(clean(matter["continues"]["subject"])),
        decision(matter, facts, t)
      ]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    if parts == [], do: "", else: " — " <> Enum.join(parts, t.separator)
  end

  defp decision(%{"decision" => %{"decision" => choice} = decision}, facts, t) do
    reason = clean(decision["reason"])
    at = if is_integer(decision["decided_at"]), do: time(decision["decided_at"], facts)
    label = if choice == "notify", do: t.notified.(at), else: t.stayed_quiet.(at)
    if reason in [nil, ""], do: label, else: label <> t.colon <> reason
  end

  defp decision(_matter, _facts, _t), do: nil

  defp watching(facts, t) do
    watches =
      Enum.map(facts.monitors, fn row ->
        state =
          case row["status"] do
            "active" -> t.watch_active
            "paused" -> t.watch_paused
            _ -> t.watch_stopped
          end

        implicit? = get_in(row, ["config", "comma_proactive", "implicit"]) == true
        label = if implicit?, do: t.watch_implicit, else: t.watch

        expiry =
          case row["ends_at"] do
            ms when is_integer(ms) ->
              t.separator <> t.watch_until.(date(DateTime.from_unix!(ms, :millisecond), facts))

            _ ->
              ""
          end

        "- " <> label <> t.colon <> (clean(row["name"]) || t.untitled) <> " — " <> state <> expiry
      end)

    sources =
      Enum.map(facts.sources, fn state ->
        name = if state.app in [nil, ""], do: state.toolkit, else: state.app

        status =
          cond do
            failed_latest?(state) and reconnect_failure?(state) -> t.source_reconnect
            failed_latest?(state) -> t.source_failed
            is_nil(state.collected_at) -> t.source_waiting
            is_map(state.failure) -> t.source_partial.(hour(state.collected_at, facts))
            true -> t.source_read.(hour(state.collected_at, facts))
          end

        "- " <> t.source <> t.colon <> (clean(name) || t.untitled) <> " — " <> status
      end)

    sorted_rules =
      facts
      |> Map.get(:scope_rules, %{})
      |> Enum.sort_by(fn {key, rule} ->
        updated_at = if is_integer(rule["updated_at"]), do: rule["updated_at"], else: 0
        {-updated_at, key}
      end)

    shown_rules =
      sorted_rules
      |> Enum.take(@section_limit)
      |> Enum.map(fn {key, rule} ->
        label = scope_rule_label(key, rule, t)

        mode =
          case rule["mode"] do
            "muted" -> t.scope_rule_muted
            "brief_only" -> t.scope_rule_brief_only
            other -> clean(other) || ""
          end

        "- " <> t.scope_rule <> t.colon <> label <> " — " <> mode
      end)

    extra_rules = length(sorted_rules) - length(shown_rules)

    rules =
      if extra_rules > 0,
        do: shown_rules ++ ["- " <> t.scope_rules_more.(extra_rules)],
        else: shown_rules

    watches ++ rules ++ sources
  end

  defp scope_rule_label("slack_channel:" <> channel_id = key, rule, t) do
    case clean(rule["label"]) do
      val when is_binary(val) and val != "" and val != key ->
        normalized =
          Regex.replace(~r/<#[CDG][A-Z0-9]{7,}\|([^|>]+)>/u, val, fn _, name ->
            trimmed = String.trim(name)
            if String.starts_with?(trimmed, "#"), do: trimmed, else: "#" <> trimmed
          end)
          |> String.trim()

        if normalized == "" or normalized == key or
             String.contains?(normalized, channel_id) or
             Regex.match?(
               ~r/(?:^|[^A-Za-z0-9])(?:slack_channel:|#?[CDGUW](?=[A-Z0-9]*\d)[A-Z0-9]{7,}|<[#@][^>]+>)/u,
               normalized
             ),
           do: t.scope_slack_channel,
           else: normalized

      _ ->
        t.scope_slack_channel
    end
  end

  defp scope_rule_label("feishu_chat:" <> chat_id = key, rule, t),
    do: lark_chat_scope_label(key, chat_id, rule, t.scope_feishu_chat)

  defp scope_rule_label("lark_chat:" <> chat_id = key, rule, t),
    do: lark_chat_scope_label(key, chat_id, rule, t.scope_lark_chat)

  defp scope_rule_label(key, rule, _t) do
    case clean(rule["label"]) do
      val when is_binary(val) and val != "" -> val
      _ -> clean(key) || ""
    end
  end

  defp lark_chat_scope_label(key, chat_id, rule, fallback) do
    case clean(rule["label"]) do
      val when is_binary(val) and val != "" and val != key ->
        trimmed = String.trim(val)

        if trimmed == "" or trimmed == key or
             String.contains?(String.downcase(trimmed), String.downcase(chat_id)) or
             Regex.match?(
               ~r/(?:^|[^A-Za-z0-9])(?:(?:feishu|lark)_chat:|(?:oc|ou|om|omt)_[A-Za-z0-9]+)/iu,
               trimmed
             ),
           do: fallback,
           else: trimmed

      _ ->
        fallback
    end
  end

  defp reconnect_failure?(%{failure: %{"class" => "reconnect"}}), do: true
  defp reconnect_failure?(_state), do: false

  # A partial read keeps its warning with a successful collection time. Only
  # an attempt newer than the last success failed as a whole.
  defp failed_latest?(%{failure: nil}), do: false

  defp failed_latest?(state),
    do:
      is_nil(state.collected_at) or
        (match?(%DateTime{}, state.attempted_at) and
           DateTime.compare(state.attempted_at, state.collected_at) == :gt)

  defp briefing_heading(%{briefing: %{generated_at: at}} = facts, t) when is_integer(at),
    do: t.briefing <> " (" <> time(at, facts) <> ")"

  defp briefing_heading(_facts, t), do: t.briefing

  # Today's Routine items, with what happened to each since.
  defp briefing_rows(%{briefing: %{items: items}} = facts, t) do
    items
    |> Enum.take(@section_limit)
    |> Enum.map(fn item ->
      status =
        case item["matter"] do
          %{"state" => "handled", "resolution" => res} ->
            if MailInteraction.dismissed_resolution?(res),
              do: t.dismissed,
              else: t.briefing_handled

          %{"state" => "handled"} ->
            t.briefing_handled

          %{"state" => "snoozed", "run_at" => at} when is_integer(at) ->
            t.recheck.(time(at, facts))

          %{"decision" => %{"decision" => "notify"}} ->
            t.briefing_notified

          _ ->
            nil
        end

      "- " <> link(item["title"], item["url"]) <> if(status, do: " — " <> status, else: "")
    end)
  end

  defp briefing_rows(_facts, _t), do: []

  defp briefing_urls(%{briefing: %{items: items}}),
    do: items |> Enum.map(& &1["url"]) |> Enum.filter(&is_binary/1) |> MapSet.new()

  defp briefing_urls(_facts), do: MapSet.new()

  # Pool items that are the owner's move but did not interrupt them: what
  # comes up next, ordered soonest deadline first, with due dates and deferred
  # recheck reasons.
  defp next_actions(facts, t) do
    items =
      case Map.fetch(facts, :obligations) do
        {:ok, list} when is_list(list) -> list
        _ -> facts.judged |> Enum.filter(&next_action?/1) |> Enum.take(@section_limit)
      end

    items
    |> Enum.take(@section_limit)
    |> Enum.map(fn item ->
      attention = item.attention || %{}

      due_label =
        case get_in(attention, ["assessment", "due"]) do
          iso when is_binary(iso) and iso != "" ->
            case DateTime.from_iso8601(iso) do
              {:ok, dt, _offset} -> t.due.(date(dt, facts))
              _ -> nil
            end

          _ ->
            nil
        end

      parts =
        [
          attention["urgency"] in ~w(critical high) && t.urgency.(attention["urgency"]),
          due_label,
          attention["outcome"] == "deferred" && is_integer(attention["next_at"]) &&
            t.deferred.(
              t.deferred_reason.(attention["reason"]),
              time(attention["next_at"], facts)
            )
        ]
        |> Enum.filter(&is_binary/1)

      "- " <>
        link(Comma.ProviderDisplay.humanize_text(item.title, item.facts), item.url) <>
        if(parts == [], do: "", else: " — " <> Enum.join(parts, t.separator))
    end)
  end

  defp next_action?(%{attention: %{"role" => "act", "outcome" => outcome} = attention}),
    do:
      outcome in ~w(quiet deferred) and
        get_in(attention, ["assessment", "link"]) not in ~w(subscribed none)

  defp next_action?(_item), do: false

  # Pool items whose next move belongs to someone else.
  defp others_move(facts, t) do
    for %{attention: %{"outcome" => "waiting"}} = item <- facts.judged do
      "- " <>
        link(Comma.ProviderDisplay.humanize_text(item.title, item.facts), item.url) <>
        " — " <> t.others_move
    end
    |> Enum.take(@section_limit)
  end

  # Pool items the check judged but did not hand over: why they stayed quiet.
  defp judged(facts, t) do
    in_briefing = briefing_urls(facts)

    facts.judged
    |> Enum.reject(&next_action?/1)
    |> Enum.filter(
      &(&1.attention["outcome"] in ~w(quiet resolved off invalid duplicate) or
          &1.attention["isolated"] == true)
    )
    |> Enum.map(fn item ->
      # The briefing is where quiet items go; say whether this one is there.
      reason =
        if MapSet.member?(in_briefing, item.url),
          do: t.judged_in_briefing,
          else: judged_reason(item, t)

      at = if is_integer(item.attention["at"]), do: time(item.attention["at"], facts)

      "- " <>
        link(Comma.ProviderDisplay.humanize_text(item.title, item.facts), item.url) <>
        " — " <> reason <> if(at, do: " (" <> at <> ")", else: "")
    end)
  end

  defp judged_reason(item, t) do
    assessment =
      if is_map(item.attention["assessment"]), do: item.attention["assessment"], else: %{}

    cond do
      item.attention["outcome"] == "off" ->
        t.judged_off

      item.attention["outcome"] == "invalid" ->
        t.judged_invalid

      item.attention["outcome"] == "duplicate" ->
        t.judged_duplicate

      item.attention["isolated"] == true ->
        t.judged_isolated

      assessment["scope_muted"] == true or assessment["quietReason"] == "scope_muted" ->
        t.judged_scope_muted

      assessment["scope_brief_only"] == true or assessment["quietReason"] == "scope_brief_only" ->
        t.judged_scope_brief_only

      item.attention["outcome"] == "resolved" ->
        t.judged_resolved

      item.attention["role"] == "reference" ->
        t.judged_reference

      is_binary(item.attention["urgency"]) ->
        t.judged_below.(item.attention["urgency"])

      true ->
        t.judged_quiet
    end
  end

  defp link(title, url), do: Proactive.link(title, url)

  defp clean(text) when is_binary(text) do
    text |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, 200)
  end

  defp clean(_), do: nil

  defp time(ms, facts) do
    ms |> DateTime.from_unix!(:millisecond) |> local(facts) |> Calendar.strftime("%m-%d %H:%M")
  end

  # Source reads show the hour only, so each collection does not rewrite the file.
  defp hour(%DateTime{} = at, facts),
    do: at |> local(facts) |> Calendar.strftime("%m-%d %H:00")

  defp date(%DateTime{} = at, facts),
    do: at |> local(facts) |> Calendar.strftime("%m-%d")

  defp local(at, facts) do
    case DateTime.shift_zone(at, facts.timezone) do
      {:ok, shifted} -> shifted
      _ -> at
    end
  end

  defp text("zh-CN") do
    %{
      title: "Comma 记事本",
      intro: "Comma 会自动更新这页：它在跟进什么、做了什么决定、为什么没打扰你。这里的修改会被覆盖；想调整请直接在聊天里告诉 Comma。",
      paused_since: fn start -> "自 #{start} 起" end,
      automatic_on: "自动提醒已开启。",
      automatic_off: "自动提醒已关闭。Comma 不会检查新到的消息，你让它盯着的事情照常跟进。",
      quiet_window_active: fn until_str, reason ->
        suffix = if is_binary(reason) and reason != "", do: "（#{reason}）", else: ""
        "临时免打扰进行中：至 #{until_str}#{suffix}。"
      end,
      quiet_window_scheduled: fn from_str, until_str, reason ->
        suffix = if is_binary(reason) and reason != "", do: "（#{reason}）", else: ""
        "已预约临时免打扰：#{from_str}–#{until_str}#{suffix}。"
      end,
      today: "今天先确认",
      empty_today: "现在没有需要你处理的事。",
      later: "接下来",
      waiting: "等待与跟进中",
      desktop_focus: "桌面近期在忙",
      desktop_focus_draft_ready: fn kind ->
        if is_binary(kind) and kind != "", do: "草稿就绪（#{kind}）", else: "草稿就绪"
      end,
      desktop_focus_draft_steered: fn kind ->
        if is_binary(kind) and kind != "", do: "草稿已按要求调整（#{kind}）", else: "草稿已按要求调整"
      end,
      desktop_focus_accepted_task: "已转为桌面任务",
      desktop_focus_kind: &%{"prd" => "PRD", "demo" => "Demo", "image" => "图片"}[&1],
      watching: "我在盯着",
      portrait: "我对你的了解（存在精简工作区里，说错了请告诉我）",
      open_threads: "你可能还没结的事（包括待办任务与你答应/发起的事；已经结了或不归你，告诉我一声）",
      thread_kind:
        &%{
          "promised" => "你答应的",
          "asked" => "你问了还没人回",
          "blocked" => "你提过的问题",
          "assigned" => "待办任务"
        }[&1],
      thread_counterpart: &"对方：#{&1}",
      thread_due: &"#{&1} 前",
      thread_overdue: &"已逾期（#{&1} 截止）",
      due: &"#{&1} 截止",
      thread_date: &"记录于 #{&1}",
      thread_more: &"还有 #{&1} 件没列出，问 Comma 可以看全部",
      empty_watching: "还没有连接的来源或盯着的事项。",
      quiet: "没打扰你的",
      done: "最近完成",
      urgency: &%{"critical" => "紧急", "high" => "重要", "ask" => "问你是否归你"}[&1],
      recheck: &"#{&1} 再看",
      in_task: "已在 Task 中处理",
      failed: "上次处理失败",
      notified: &if(&1, do: "#{&1} 已提醒你", else: "已提醒你"),
      continues: &"接续：#{&1}",
      stayed_quiet: &if(&1, do: "#{&1} 决定不打扰", else: "决定不打扰"),
      watch: "盯着",
      watch_implicit: "自动留意",
      watch_until: &"至 #{&1}",
      watch_active: "进行中",
      watch_paused: "已暂停",
      watch_stopped: "已停止",
      scope_rule: "规则",
      scope_rule_muted: "已静音（不再主动提醒）",
      scope_rule_brief_only: "仅放每日晨报",
      scope_rules_more: &"另有 #{&1} 条规则未展开",
      scope_slack_channel: "Slack 频道",
      scope_feishu_chat: "飞书群聊",
      scope_lark_chat: "Lark 群聊",
      untitled: "未命名",
      source: "来源",
      source_read: &"上次读取约 #{&1}",
      source_partial: &"上次读取约 #{&1}（部分读取受限）",
      source_reconnect: "需要重新授权连接",
      source_failed: "上次读取失败",
      source_waiting: "等待第一次读取",
      judged_off: "当时自动提醒已关闭",
      judged_scope_muted: "按你的静音规则已忽略",
      judged_scope_brief_only: "按你的规则收入每日晨报",
      judged_below:
        &"判断为#{%{"critical" => "紧急", "high" => "重要", "normal" => "一般", "low" => "低"}[&1] || &1}，未打扰",
      judged_quiet: "不需要你处理，未打扰",
      judged_resolved: "来源显示已经解决或你已回复",
      judged_in_briefing: "在最新简报里",
      briefing: "最新简报",
      briefing_handled: "已处理",
      dismissed: "已忽略",
      briefing_notified: "已提醒你",
      judged_invalid: "模型未能完成判断，已跳过",
      judged_duplicate: "和已跟进的事项相同，没有新进展",
      judged_isolated: "模型暂时判断不了这一条，稍后会再试",
      judged_reference: "只是信息或别人的事，不需要你处理",
      others_move: "等对方处理，阻塞到你时再找你",
      deferred: &"#{&1}，#{&2} 再看",
      deferred_reason:
        &(%{
            "notification_budget" => "等待复查",
            "handoff_budget" => "等待复查",
            "budgets" => "等待复查",
            "in_meeting" => "正在开会",
            "quiet_hours" => "免打扰",
            "prep_budget" => "等待复查",
            "screen_cap" => "等待复查"
          }[&1] || "暂缓"),
      separator: "；",
      colon: "："
    }
  end

  defp text(_locale) do
    %{
      title: "Comma notebook",
      intro:
        "Comma keeps this page up to date: what it follows for you, what it decided, and why it did not interrupt you. Edits here are replaced; tell Comma in chat instead.",
      paused_since: fn start -> "Paused since #{start}" end,
      automatic_on: "Automatic messages are on.",
      automatic_off:
        "Automatic messages are off. Comma does not check new arrivals; matters you asked it to follow continue.",
      quiet_window_active: fn until_str, reason ->
        suffix = if is_binary(reason) and reason != "", do: " (#{reason})", else: ""
        "Temporary quiet window active until #{until_str}#{suffix}."
      end,
      quiet_window_scheduled: fn from_str, until_str, reason ->
        suffix = if is_binary(reason) and reason != "", do: " (#{reason})", else: ""
        "Scheduled temporary quiet window: #{from_str}–#{until_str}#{suffix}."
      end,
      today: "Needs you",
      empty_today: "Nothing needs you right now.",
      later: "Coming up",
      waiting: "Waiting and in progress",
      desktop_focus: "Active on desktop",
      desktop_focus_draft_ready: fn kind ->
        if is_binary(kind) and kind != "", do: "draft ready (#{kind})", else: "draft ready"
      end,
      desktop_focus_draft_steered: fn kind ->
        if is_binary(kind) and kind != "", do: "draft updated (#{kind})", else: "draft updated"
      end,
      desktop_focus_accepted_task: "started as desktop task",
      desktop_focus_kind: &%{"prd" => "PRD", "demo" => "demo", "image" => "image"}[&1],
      watching: "Watching",
      portrait:
        "What I know about you (kept in the Condensed Workspace; tell me if something is wrong)",
      open_threads:
        "What you may have left open (your open obligations and threads; tell me when one is done or not yours)",
      thread_kind:
        &%{
          "promised" => "you promised",
          "asked" => "you asked, no answer yet",
          "blocked" => "a problem you raised",
          "assigned" => "assigned to you"
        }[&1],
      thread_counterpart: &"with #{&1}",
      thread_due: &"by #{&1}",
      thread_overdue: &"overdue (due #{&1})",
      due: &"due #{&1}",
      thread_date: &"from #{&1}",
      thread_more: &"#{&1} more not listed; ask Comma to see them all",
      empty_watching: "No connected sources or watches yet.",
      quiet: "Did not interrupt you",
      done: "Recently done",
      urgency:
        &%{"critical" => "urgent", "high" => "important", "ask" => "asked if it is yours"}[&1],
      recheck: &"checking again #{&1}",
      in_task: "in a Task",
      failed: "the last action failed",
      notified: &if(&1, do: "told you at #{&1}", else: "told you"),
      continues: &"continues: #{&1}",
      stayed_quiet: &if(&1, do: "stayed quiet at #{&1}", else: "stayed quiet"),
      watch: "Watch",
      watch_implicit: "Auto-watch",
      watch_until: &"until #{&1}",
      watch_active: "active",
      watch_paused: "paused",
      watch_stopped: "stopped",
      scope_rule: "Rule",
      scope_rule_muted: "muted (no interruptions)",
      scope_rule_brief_only: "daily brief only",
      scope_rules_more: &"#{&1} more scope rules not shown",
      scope_slack_channel: "Slack channel",
      scope_feishu_chat: "Feishu chat",
      scope_lark_chat: "Lark chat",
      untitled: "untitled",
      source: "Source",
      source_read: &"last read around #{&1}",
      source_partial: &"last read around #{&1} (partial read error)",
      source_reconnect: "needs reconnection",
      source_failed: "the last read failed",
      source_waiting: "waiting for its first read",
      judged_off: "automatic messages were off",
      judged_scope_muted: "muted by your scope rule",
      judged_scope_brief_only: "routed to your daily brief by your scope rule",
      judged_below: &"rated #{&1}, stayed quiet",
      judged_quiet: "nothing for you to do, stayed quiet",
      judged_resolved: "the source shows it resolved or answered",
      judged_in_briefing: "in the latest briefing",
      briefing: "Latest briefing",
      briefing_handled: "handled",
      dismissed: "dismissed",
      briefing_notified: "told you",
      judged_invalid: "could not be judged this time; skipped",
      judged_duplicate: "same as a matter Comma already follows, nothing new",
      judged_isolated: "the model could not judge this one yet; Comma tries again later",
      judged_reference: "information or someone else's work, nothing for you to do",
      others_move: "waiting on someone else; Comma tells you when it blocks on you",
      deferred: &"#{&1}, checking again #{&2}",
      deferred_reason:
        &(%{
            "notification_budget" => "waiting for recheck",
            "handoff_budget" => "waiting for recheck",
            "budgets" => "waiting for recheck",
            "in_meeting" => "in a meeting",
            "quiet_hours" => "during quiet hours",
            "prep_budget" => "waiting for recheck",
            "screen_cap" => "waiting for recheck"
          }[&1] || "waiting"),
      separator: "; ",
      colon: ": "
    }
  end
end
