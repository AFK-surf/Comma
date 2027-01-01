defmodule CommaWeb.Proactive do
  @moduledoc """
  Comma's proactive capability for the Router: reminder state, owner-requested
  watches and replies. Automatic reminders come from `CommaWeb.ProactiveCheck`,
  the consumer of the member source item pool. Facts stay in existing tools and
  owners.

  Automatic messages are on by default. The owner can turn them off in Routine
  settings; the Home Conversation owns that switch.
  """

  require Logger
  import Ecto.Query, only: [from: 2]
  import Comma.MemberSourceItems, only: [json_int: 2]
  alias Comma.Data.{MemberSourceItem, TaskCollaborator}
  alias Comma.Repo
  alias SalixIM.{ConversationServer, Conversations, MailInteraction}
  alias CommaWeb.{HomeMail, MemberSourceIngest, ProactiveWatch}

  @doc "The owner's automatic message switch for Routine settings."
  def settings(user, session, group) do
    with {:ok, workspace, _ctx, home} <- HomeMail.context(user, session, group),
         true <- workspace["owner_user_id"] == user["id"],
         {:ok, conversation} <- Conversations.get_group_conversation_record(group, home) do
      {:ok, %{"enabled" => MailInteraction.enabled?(conversation, user["id"])}}
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  @doc """
  Turns the owner's automatic messages on or off. While they are off, source
  collection for them stops. Turning them on again starts from now: what
  arrived while they were off stays quiet instead of retroactively interrupting.
  """
  def configure(user, session, group, %{"enabled" => enabled, "request_id" => request_id})
      when is_boolean(enabled) and is_binary(request_id) do
    with {:ok, workspace, _ctx, home} <- HomeMail.context(user, session, group),
         true <- workspace["owner_user_id"] == user["id"],
         {:ok, saved} <-
           ConversationServer.configure_proactive(group, home, user["id"], enabled, request_id) do
      if saved["enabled"],
        do: resume(saved, workspace, user, session, group),
        else: pause_discovery(workspace, user)

      {:ok, %{"enabled" => saved["enabled"]}}
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  def configure(_user, _session, _group, _args),
    do: {:error, {:bad_request, "invalid proactive settings"}}

  # The pool records a new baseline, so items that arrived while automatic
  # messages were off never interrupt. Then the collection chain starts again.
  defp resume(saved, workspace, user, session, group) do
    with false <- saved["was_enabled"],
         {:ok, profile} <- Comma.Recommendations.get_runtime_profile(workspace["id"], user["id"]),
         do: Comma.MemberSourceItems.reset(profile.id)

    case MemberSourceIngest.enqueue(user, session, group) do
      :ok -> :ok
      {:error, _} -> Logger.warning("member source collection could not be queued")
    end
  end

  defp pause_discovery(workspace, user) do
    with {:ok, profile} <- Comma.Recommendations.get_runtime_profile(workspace["id"], user["id"]),
         do: Comma.MemberSourceItems.pause_discovery(profile.id)
  end

  @doc """
  Whether the owner's automatic messages are on. A Home Conversation that does
  not exist yet has no preference, so they are on.
  """
  def automatic?(group, owner) do
    with {:ok, record} <- SalixIM.GroupDirectory.get_group(group),
         {:ok, home} <- SalixIM.ConversationIds.group_router(record) do
      case Conversations.get_group_conversation_record(group, home) do
        {:ok, conversation} -> {:ok, MailInteraction.enabled?(conversation, owner)}
        {:error, :not_found} -> {:ok, true}
        error -> error
      end
    end
  end

  @block_marker ~r/^ {0,3}(?:>|(?:[-+*]|\d+[.)]|[#]{1,6})(?:[ \t]|$)|(?:-{3,}|_{3,}|\*{3,})[ \t]*\r?$)/m
  @block_start ~r/^(?: {4}|\t| {0,3}(?:`{3,}|~{3,}|\[[^\]\n]+\]:))/

  @doc "Keeps a complete source URL in place or adds a separate link to the reminder."
  def message(text, title, url, opts \\ [])

  def message(text, title, url, opts) when is_binary(text) and is_binary(url) do
    url = String.trim(url, " ")

    with {uri, target} <- source_target(url),
         false <- contains_url?(text, target) do
      source = markdown_link(source_label(uri, title, opts), target)

      cond do
        text == "" ->
          source

        String.contains?(text, "\n") or Regex.match?(@block_start, text) or
            Regex.match?(@block_marker, text) ->
          source <> "\n\n" <> text

        true ->
          text <> " " <> source
      end
    else
      _ -> text
    end
  end

  def message(text, _, _, _), do: text

  @doc "Keeps the code in the original text and the subject out of the link."
  def inline_source_link(text, url, locale, _code \\ nil),
    do: message(text, nil, url, pool: "code", locale: locale)

  defp source_label(uri, title, opts) do
    host = String.downcase(uri.host)
    toolkit = opts[:toolkit]

    cond do
      opts[:pool] == "code" ->
        if zh?(opts[:locale]), do: "原邮件", else: "Original email"

      host == "github.com" ->
        github_label(uri.path)

      host == "linear.app" or toolkit == "linear" ->
        "Linear"

      toolkit == "slack" or String.ends_with?(host, ".slack.com") ->
        String.slice(slack_channel(opts[:channel]) || "Slack", 0, 33)

      calendar?(%{uri | host: host}, opts) ->
        "Meeting"

      host == "mail.google.com" or toolkit in ~w(gmail outlook) ->
        "Email"

      true ->
        if String.contains?(title || "", ["`", "\\", "<", ">"]), do: "Source", else: title
    end
  end

  defp github_label(path) do
    case Regex.run(~r"^/[^/]+/[^/]+/(pull|issues)/(\d+)(?:/|$)", path || "") do
      [_, "pull", n] -> "PR ##{n}"
      [_, "issues", n] -> "Issue ##{n}"
      _ -> "GitHub"
    end
  end

  defp slack_channel(name) do
    case Comma.ProviderDisplay.channel_label("slack", name) do
      nil ->
        nil

      channel ->
        unless Regex.match?(~r/^#(?:[CDG][A-Z0-9]{7,}|\d*)$|[\s<>\[\]\\]/u, channel), do: channel
    end
  end

  defp calendar?(uri, opts) do
    opts[:pool] == "prep" or opts[:toolkit] in ~w(googlecalendar outlookcalendar calendar) or
      uri.host == "calendar.google.com" or
      (uri.host in ~w(outlook.office.com outlook.office365.com outlook.live.com) and
         String.starts_with?(uri.path || "", "/calendar/"))
  end

  defp zh?(locale),
    do: is_binary(locale) and String.starts_with?(String.downcase(String.trim(locale)), "zh")

  @doc "Whether a source URL can appear in a reminder."
  def source_url?(url), do: not is_nil(source_target(url))

  defp source_target("https://" <> _ = url) do
    target = link_target(url)

    # The credential scanner treats an apostrophe as the end of a URL.
    with false <- Regex.match?(~r/[\p{Cc}<>]/u, url),
         {:ok, %URI{host: host, userinfo: nil} = uri} when host not in [nil, ""] <-
           URI.new(URI.encode(target, &(&1 < 128 and &1 != ?'))),
         false <- String.contains?(host, "%"),
         false <- sensitive_url?(uri) do
      {uri, target}
    else
      _ -> nil
    end
  end

  defp source_target(_), do: nil

  defp sensitive_url?(uri) do
    # A fragment can contain its own route and query.
    fragment = String.replace(uri.fragment || "", "?", "&")
    query = String.replace((uri.query || "") <> "&" <> fragment, "&amp;", "&")
    check = URI.to_string(%{uri | query: query, fragment: nil})

    SalixStore.CredentialRedaction.contains_credential?(check) or
      Enum.any?(URI.query_decoder(query), fn {key, _} ->
        String.downcase(key) in ~w(otp code pin passcode verify_code verification_code auth_code one_time_code)
      end)
  end

  @doc """
  Records an idempotent strong interaction receipt (`"copied"` or `"link_opened"`)
  for a proactive Home message owned by `user`.
  """
  def record_interaction_receipt(user, session, group_id, conversation_id, message_id, body) do
    with :ok <- check_unrestricted_session(session),
         {:ok, action} <- parse_interaction_receipt_body(body),
         {:ok, workspace, _ctx, home} <- HomeMail.context(user, session, group_id),
         true <- workspace["owner_user_id"] == user["id"] || {:error, :forbidden},
         true <-
           (SalixStore.Ids.valid_conversation_id?(conversation_id) and conversation_id == home) ||
             {:error, :not_found},
         true <- SalixStore.Ids.valid_message_id?(message_id) || {:error, :not_found},
         {:ok, message} <-
           Conversations.get_group_conversation_message(group_id, home, message_id),
         {:ok, key, pool} <- validate_interaction_receipt_message(message, user["id"], action),
         {:ok, _} <-
           ConversationServer.record_proactive_interaction_receipt(
             group_id,
             home,
             user["id"],
             %{
               "message_id" => message_id,
               "action" => action,
               "key" => key,
               "pool" => pool
             }
           ) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp check_unrestricted_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp check_unrestricted_session(_session), do: :ok

  defp parse_interaction_receipt_body(%{"action" => action} = body)
       when is_map(body) and map_size(body) == 1 and action in ["copied", "link_opened"],
       do: {:ok, action}

  defp parse_interaction_receipt_body(_body),
    do: {:error, {:bad_request, "invalid proactive interaction"}}

  defp validate_interaction_receipt_message(
         %{"actor_type" => "agent", "metadata" => metadata} = message,
         owner_id,
         action
       )
       when is_map(metadata) do
    if metadata["proactive_owner"] != owner_id do
      {:error, :not_found}
    else
      key_and_pool =
        cond do
          is_binary(metadata["mail_source"]) and String.trim(metadata["mail_source"]) != "" ->
            pool =
              case metadata["proactive_pool"] do
                p when is_binary(p) ->
                  trimmed = String.trim(p)
                  if trimmed == "", do: nil, else: trimmed

                _ ->
                  nil
              end

            {:ok, String.trim(metadata["mail_source"]), pool}

          metadata["proactive_morning_brief"] == true ->
            {:ok, "morning_brief", "morning_brief"}

          true ->
            {:error, :not_found}
        end

      with {:ok, key, pool} <- key_and_pool do
        if action == "copied" and not verification_code_message?(message, metadata) do
          {:error, :interaction_not_applicable}
        else
          {:ok, key, pool}
        end
      end
    end
  end

  defp validate_interaction_receipt_message(_message, _owner_id, _action),
    do: {:error, :not_found}

  defp verification_code_message?(message, metadata) do
    metadata["proactive_pool"] == "code" or
      Enum.any?(List.wrap(message["content"]), fn
        %{"verification_code" => vc} when is_map(vc) -> true
        _ -> false
      end)
  end

  defp contains_url?(text, target) do
    case MDEx.parse_document(text) do
      {:ok, doc} -> links_to?(doc, target)
      _ -> false
    end
  end

  defp links_to?(%MDEx.Link{url: url}, target), do: link_target(url) == target
  defp links_to?(%MDEx.Image{}, _), do: false

  defp links_to?(%MDEx.Text{literal: text}, target),
    do: Enum.any?(Comma.ProactiveText.scan_https_urls(text), &(link_target(&1) == target))

  defp links_to?(%{nodes: nodes}, target), do: Enum.any?(nodes, &links_to?(&1, target))
  defp links_to?(_, _), do: false

  @doc "A Markdown link to a source, or its escaped title when it has no URL."
  def link(title, url) do
    case source_target(url) do
      {_, target} -> markdown_link(title, target)
      nil -> link_label(title)
    end
  end

  defp markdown_link(title, target), do: "[" <> link_label(title) <> "](" <> target <> ")"

  defp link_label(title) do
    label =
      (title || "")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.slice(0, 80)

    label = if label == "", do: "Source", else: label
    Regex.replace(~r/[\\\[\]`]|(?<=\]):/u, label, fn mark -> "\\" <> mark end)
  end

  defp link_target(url) do
    url
    |> String.replace(" ", "%20")
    |> String.replace("(", "%28")
    |> String.replace(")", "%29")
    |> String.replace("[", "%5B")
    |> String.replace("]", "%5D")
    |> String.replace("`", "%60")
  end

  def scope(ctx) do
    principal = SalixAgent.Principal.from_origin(SalixStore.ActingPerson.origin(ctx))

    with true <- not is_nil(principal),
         {:ok, user_id} <- principal_owner(SalixAgent.Principal.key(principal), ctx),
         {:ok, workspace} <-
           Comma.Workspaces.authorize_group(%{"id" => user_id}, %{}, ctx[:group_id]),
         true <- workspace["salix_tenant_id"] == ctx[:tenant_id] do
      {:ok, workspace, user_id}
    else
      _ -> {:error, :comma_owner_authority_required}
    end
  end

  defp principal_owner({:comma_user, user}, _ctx), do: {:ok, user}

  defp principal_owner({:provider_user, connect, subject}, ctx),
    do: CommaWeb.ProactiveDelivery.principal_owner(ctx[:group_id], connect, subject)

  defp principal_owner(_, _), do: {:error, :comma_owner_authority_required}

  def state(_args, ctx) do
    with {:ok, workspace, owner} <- scope(ctx) do
      principal = SalixAgent.Principal.from_origin(SalixStore.ActingPerson.origin(ctx))

      origins = SalixAgent.ToolCallProvenance.origins(ctx)

      direct_home? = fn router, home ->
        (is_nil(ctx[:conversation_id]) or ctx[:conversation_id] == home) and
          SalixStore.ActingPerson.origin(ctx)["conversation_id"] == home and
          ctx[:agent_id] == router.agent_id and
          ctx[:session_id] == router.session_id and
          SalixAgent.Principal.key(principal) == {:comma_user, owner} and
          SalixAgent.OwnerOrigin.all_direct_owner_origins?(origins, owner, home) and
          Comma.HomeOnboarding.sole_viewer?(workspace, owner)
      end

      HomeMail.status(%{"id" => owner}, %{}, ctx.group_id, direct_home?)
    end
  end

  def watch(args, ctx), do: ProactiveWatch.install(args, ctx)

  @doc """
  The owner's correction of one open thread (`Comma.OpenThreads`), from their
  Home Router: `open`, `resolved` or `dismissed`. Like the notebook, only
  while the owner is the Workspace's only member.
  """
  def thread(%{"id" => id, "status" => status}, ctx) when is_binary(id) do
    with {:ok, workspace, owner} <- scope(ctx),
         true <- Enum.map(workspace["members"] || [], & &1["user_id"]) in [[], [owner]],
         {:ok, profile} <- Comma.Recommendations.get_runtime_profile(workspace["id"], owner),
         {:ok, _, authorized, home} <- HomeMail.context(%{"id" => owner}, %{}, ctx.group_id),
         true <- authorized.agent_id == ctx.agent_id and authorized.session_id == ctx.session_id,
         {:ok, version} <- CommaWeb.ProactiveTarget.thread(ctx, home, profile, id),
         {:ok, thread} <-
           Comma.OpenThreads.set_status(profile.id, id, status, SystemsClock.utc_now(), version) do
      if status in ~w(resolved dismissed) and is_binary(thread.url) and thread.url != "" do
        _ =
          Comma.MemberSourceItems.clear_due_by_url(
            profile.id,
            thread.url,
            SystemsClock.utc_now(),
            source_id: thread.source_id
          )
      end

      {:ok, %{"id" => thread.id, "status" => thread.status, "summary" => thread.summary}}
    else
      false -> {:error, :open_thread_not_found}
      error -> error
    end
  end

  def thread(_args, _ctx), do: {:error, :invalid_open_thread}

  def act(%{"action" => "scope_rule"} = args, ctx) do
    with :ok <- delegated(args, ctx),
         {:ok, _, owner} <- scope(ctx),
         {:ok, _, authorized, home} <- HomeMail.context(%{"id" => owner}, %{}, ctx.group_id),
         true <- authorized.agent_id == ctx.agent_id and authorized.session_id == ctx.session_id,
         scope_key when is_binary(scope_key) <- args["key"],
         true <- SalixIM.ProactiveScope.valid_key?(scope_key),
         mode when mode in ~w(muted brief_only clear) <- args["scope_mode"] do
      ConversationServer.configure_proactive_scope_rule(
        ctx.group_id,
        home,
        owner,
        scope_key,
        mode,
        args["title"],
        CommaWeb.ProactiveTarget.scope_request(ctx, args["request_id"]),
        ack: false
      )
    else
      false -> {:error, :invalid_proactive_scope}
      nil -> {:error, :invalid_proactive_scope}
      {:error, _} = err -> err
      _ -> {:error, :invalid_proactive_scope}
    end
  end

  def act(%{"action" => "quiet_window"} = args, ctx) do
    with :ok <- delegated(args, ctx),
         {:ok, workspace, owner} <- scope(ctx),
         {:ok, _, authorized, home} <- HomeMail.context(%{"id" => owner}, %{}, ctx.group_id),
         true <- authorized.agent_id == ctx.agent_id and authorized.session_id == ctx.session_id,
         {:ok, params} <- build_quiet_window_params(args),
         {:ok, saved} <-
           ConversationServer.configure_proactive_quiet_window(
             ctx.group_id,
             home,
             owner,
             Map.put(params, "request_id", args["request_id"])
           ) do
      now_ms = SystemsClock.system_time(:millisecond)

      target_ms =
        case saved["quiet_window"] do
          %{"from_ms" => from_ms, "until_ms" => until_ms}
          when is_integer(from_ms) and is_integer(until_ms) and from_ms <= now_ms and
                 now_ms < until_ms ->
            until_ms

          _ ->
            now_ms
        end

      with :ok <-
             reschedule_quiet_deferred(
               workspace["id"],
               ctx.group_id,
               home,
               owner,
               ctx.agent_id,
               args["request_id"],
               target_ms,
               now_ms
             ) do
        {:ok, saved}
      end
    else
      false -> {:error, :comma_home_router_required}
      {:error, _} = err -> err
      _ -> {:error, :invalid_proactive_quiet_window}
    end
  end

  def act(%{"action" => "track", "request_id" => "remind:track:" <> _}, _ctx),
    do: {:error, :invalid_proactive_reference}

  def act(%{"action" => action} = args, ctx) when action in ~w(track remind) do
    with {:ok, _, owner} <- scope(ctx),
         {:ok, _, authorized, home} <- HomeMail.context(%{"id" => owner}, %{}, ctx.group_id),
         true <- authorized.agent_id == ctx.agent_id and authorized.session_id == ctx.session_id,
         true <- valid_reference?(args),
         true <-
           action == "track" or
             (is_integer(args["run_at"]) and
                args["run_at"] > SystemsClock.system_time(:millisecond)),
         {:ok, key, entry} <- reference_target(ctx, home, owner, args),
         {:ok, data} <- ProactiveWatch.read(args["read"], ctx),
         :ok <- CommaWeb.ProactiveRoutine.validate_reference(args, data),
         {:ok, read, task_id} <- CommaWeb.ProactiveRoutine.continuation(args["read"], data, ctx) do
      command = %{
        "action" => "track",
        "key" => key,
        "request_id" =>
          if(action == "remind",
            do: "remind:track:" <> args["request_id"],
            else: args["request_id"]
          ),
        "account_id" => source_account(args["read"]),
        "thread_id" => args["source_ref"],
        "message_id" => args["observation_id"],
        "subject" => args["title"],
        "source_url" => args["url"] || "",
        "read" => read,
        "task_id" => task_id
      }

      tracked =
        if action == "remind" and is_map(entry) do
          {:ok, entry}
        else
          generation = if entry, do: action_generation(entry, args["request_id"])
          command = Map.put(command, "generation", generation)

          with {:ok, command} <- HomeMail.retire_completed_task(command, ctx, home) do
            ConversationServer.mail_interaction(ctx.group_id, home, owner, ctx.agent_id, command)
          end
        end

      case tracked do
        {:ok, value} when action == "track" ->
          {:ok, Map.put(value, "key", key)}

        {:ok, value} ->
          request = "remind:" <> args["request_id"]

          HomeMail.action(%{"id" => owner}, %{}, ctx.group_id, %{
            "action" => "snooze",
            "key" => key,
            "generation" => action_generation(value, request),
            "request_id" => request,
            "run_at" => args["run_at"],
            "reason" => args["reason"]
          })

        error ->
          error
      end
    else
      false when action == "track" -> {:error, :invalid_proactive_reference}
      false -> {:error, :invalid_proactive_reminder}
      error -> error
    end
  end

  def act(%{"action" => action} = args, ctx)
      when action in ~w(handled dismiss draft snooze link_task resume) do
    with :ok <- delegated(args, ctx),
         {:ok, _, owner} <- scope(ctx),
         {:ok, _, authorized, home} <- HomeMail.context(%{"id" => owner}, %{}, ctx.group_id),
         true <- authorized.agent_id == ctx.agent_id and authorized.session_id == ctx.session_id,
         {:ok, conversation} <- Conversations.get_group_conversation_record(ctx.group_id, home),
         {:ok, key} <- card_target(ctx, home, conversation, owner, args),
         true <- Map.get(args, "key", key) == key,
         entry = MailInteraction.entries(conversation)[key],
         true <- Map.get(args, "generation", entry["generation"]) == entry["generation"] do
      case action do
        "dismiss" ->
          id = entry["home_message_id"]

          ConversationServer.dismiss_mail_interaction_for_question(
            ctx.group_id,
            home,
            owner,
            key,
            id,
            "card_dismissed",
            "card-dismiss:" <> id,
            ctx.agent_id
          )

        _ ->
          args = Map.merge(args, %{"key" => key, "generation" => entry["generation"]})
          HomeMail.action(%{"id" => owner}, %{}, ctx.group_id, args)
      end
    else
      false -> {:error, :proactive_target_required}
      error -> error
    end
  end

  def act(args, ctx) do
    with :ok <- delegated(args, ctx),
         {:ok, _, owner} <- scope(ctx),
         {:ok, _, _, home} <- HomeMail.context(%{"id" => owner}, %{}, ctx.group_id),
         {:ok, conversation} <- Conversations.get_group_conversation_record(ctx.group_id, home),
         {:ok, key} <- resolve(conversation, owner, args, ctx) do
      value = MailInteraction.entries(conversation)[key]

      args =
        args
        |> Map.put("key", key)
        |> Map.put_new("generation", action_generation(value, args["request_id"]))

      with :ok <-
             if(args["action"] in ~w(quiet notify),
               do: CommaWeb.ProactiveTarget.handoff(ctx, key, args["generation"]),
               else: :ok
             ),
           :ok <- require_verified_open_web_notify(args["action"], value, ctx) do
        HomeMail.action(%{"id" => owner}, %{}, ctx.group_id, args)
      end
    end
  end

  defp require_verified_open_web_notify("notify", %{"account_id" => account} = value, ctx) do
    if account == Comma.MemberSourceItems.discovery_source_id() do
      urls = List.wrap(ctx[:activation_read_page_urls]) |> Enum.filter(&is_binary/1)
      source_url = value["source_url"]

      if SalixAgent.ProactiveHandoffGuard.open_web_url_verified?(urls, source_url),
        do: :ok,
        else: {:error, :unverified_open_web_discovery}
    else
      :ok
    end
  end

  defp require_verified_open_web_notify(_action, _value, _ctx), do: :ok

  defp card_target(ctx, home, conversation, owner, args) do
    key = args["key"]
    generation = MailInteraction.entries(conversation)[key]["generation"]

    if args["action"] == "snooze" and is_integer(generation) and
         CommaWeb.ProactiveTarget.handoff(ctx, key, generation) == :ok,
       do: {:ok, key},
       else: CommaWeb.ProactiveTarget.authorize(ctx, home, conversation, owner, args["action"])
  end

  defp reference_target(ctx, home, owner, args) do
    with {:ok, conv} <- Conversations.get_group_conversation_record(ctx.group_id, home) do
      key = source_key(args["read"], args["source_ref"])
      entry = MailInteraction.entries(conv)[key]

      request =
        if args["action"] == "remind",
          do: "remind:" <> args["request_id"],
          else: args["request_id"]

      cond do
        is_nil(entry) or entry["request_id"] == request ->
          {:ok, key, entry}

        args["action"] == "remind" and
          entry["request_id"] == "remind:track:" <> args["request_id"] and
          is_nil(entry["due_schedule_id"]) and is_nil(entry["schedule_id"]) and
          entry["thread_id"] == args["source_ref"] and
            entry["message_id"] == args["observation_id"] ->
          {:ok, key, entry}

        Map.get(args, "generation", entry["generation"]) == entry["generation"] and
            CommaWeb.ProactiveTarget.authorize(ctx, home, conv, owner, args["action"]) ==
              {:ok, key} ->
          {:ok, key, entry}

        true ->
          {:error, :proactive_target_required}
      end
    end
  end

  def authorize_notify(ctx, key, generation) do
    home = ctx.proactive_implicit_notify.conversation_id

    with {:ok, conv} <- Conversations.get_group_conversation_record(ctx.group_id, home),
         %{"generation" => ^generation} = entry <- MailInteraction.entries(conv)[key] do
      owner = entry["owner_id"]
      notified_at = get_in(entry, ["decision", "decided_at"]) || entry["changed_at"]

      if (entry["automatic"] == true and not MailInteraction.enabled?(conv, owner)) or
           (entry["pool"] not in ~w(code prep) and
              MailInteraction.scope_suppressed?(conv, owner, entry, notified_at)),
         do: {:error, :proactive_disabled},
         else: :ok
    else
      _ -> {:error, :mail_source_changed}
    end
  end

  # A draft starts work in a Task, so only the owner's own message admits it,
  # not a background handoff alone. `quiet_window` additionally requires a direct
  # human principal (rejecting schedules and API keys that unwrap to their creator).
  defp delegated(%{"action" => "quiet_window"}, ctx) do
    cond do
      SalixAgent.ToolCallProvenance.proactive_handoff_only?(
        SalixAgent.ToolCallProvenance.origins(ctx)
      ) ->
        {:error, :proactive_handoff_not_delegation}

      not direct_human_principal?(ctx) ->
        {:error, :proactive_handoff_not_delegation}

      true ->
        :ok
    end
  end

  defp delegated(%{"action" => action}, ctx) when action in ~w(draft scope_rule) do
    if SalixAgent.ToolCallProvenance.proactive_handoff_only?(
         SalixAgent.ToolCallProvenance.origins(ctx)
       ),
       do: {:error, :proactive_handoff_not_delegation},
       else: :ok
  end

  defp delegated(_args, _ctx), do: :ok

  defp direct_human_principal?(ctx) do
    case SalixStore.ActingPerson.get(ctx) do
      {:person, %{"source_actor_type" => actor_type} = origin, _source}
      when actor_type in ["user", "provider_user"] ->
        case SalixAgent.Principal.from_origin(origin) do
          {:comma_user, _} -> true
          {:provider_user, _, _} -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  defp reschedule_quiet_deferred(
         workspace_id,
         group_id,
         home_id,
         owner_id,
         router_agent_id,
         request_id,
         target_ms,
         now_ms
       ) do
    target_dt = DateTime.from_unix!(target_ms, :millisecond)

    profile_id =
      case Comma.Recommendations.get_runtime_profile(workspace_id, owner_id) do
        {:ok, %{id: id}} when is_binary(id) -> id
        _ -> nil
      end

    with :ok <-
           reschedule_profile_items(profile_id, target_ms, now_ms),
         :ok <-
           reschedule_owner_oban_jobs(group_id, owner_id, profile_id, target_dt) do
      reschedule_quiet_snoozed_entries(
        group_id,
        home_id,
        owner_id,
        router_agent_id,
        request_id,
        target_ms,
        now_ms
      )
    end
  end

  defp reschedule_profile_items(nil, _target_ms, _now_ms), do: :ok

  defp reschedule_profile_items(profile_id, target_ms, now_ms) when is_binary(profile_id) do
    from(i in MemberSourceItem, where: i.profile_id == ^profile_id)
    |> Comma.MemberSourceItems.move_quiet_deferrals(
      target_ms,
      now_ms,
      CommaWeb.ProactiveCheck.QuietHours.pierce_due_ms(),
      allow_extend?: true
    )

    from(i in MemberSourceItem,
      where:
        i.profile_id == ^profile_id and
          not is_nil(i.attention) and
          fragment("?->>'prep_deferred_reason' = 'quiet_hours'", i.attention) and
          json_int(i.attention, "prep_deferred_until") > ^target_ms,
      update: [
        set: [
          attention:
            fragment(
              "jsonb_set(?, '{prep_deferred_until}', to_jsonb(?::bigint))",
              i.attention,
              ^target_ms
            )
        ]
      ]
    )
    |> Repo.update_all([])

    with :ok <- maybe_enqueue_due_quiet_deferred(profile_id, target_ms, now_ms),
         :ok <- CommaWeb.ProactiveCheck.schedule_wakeup(profile_id, now_ms, strict?: true) do
      :ok
    end
  end

  defp maybe_enqueue_due_quiet_deferred(profile_id, target_ms, now_ms)
       when target_ms <= now_ms do
    if due_quiet_deferred_exists?(profile_id, now_ms) or
         CommaWeb.ProactiveMeetingPrep.due?(profile_id, now_ms) do
      CommaWeb.ProactiveCheck.maybe_enqueue_followup(profile_id,
        check_prep?: true,
        strict?: true
      )
    else
      :ok
    end
  end

  defp maybe_enqueue_due_quiet_deferred(_profile_id, _target_ms, _now_ms), do: :ok

  defp due_quiet_deferred_exists?(profile_id, now_ms) do
    from(i in MemberSourceItem,
      where:
        i.profile_id == ^profile_id and
          not is_nil(i.attention) and
          fragment("?->>'outcome' = 'deferred'", i.attention) and
          fragment("?->>'reason' = 'quiet_hours'", i.attention) and
          json_int(i.attention, "next_at") <= ^now_ms,
      limit: 1
    )
    |> Repo.exists?()
  end

  @doc false
  def reschedule_owner_oban_jobs(
        group_id,
        owner_id,
        profile_id,
        %DateTime{} = target_dt,
        opts \\ []
      ) do
    sleep_ms = Keyword.get(opts, :barrier_sleep_ms, 25)
    max_polls = Keyword.get(opts, :barrier_max_polls, 20)
    on_poll_wait = Keyword.get(opts, :on_poll_wait)

    reschedule_owner_oban_jobs_loop(
      group_id,
      owner_id,
      profile_id,
      target_dt,
      sleep_ms,
      max_polls,
      on_poll_wait
    )
  end

  defp reschedule_owner_oban_jobs_loop(
         group_id,
         owner_id,
         profile_id,
         target_dt,
         sleep_ms,
         polls_left,
         on_poll_wait
       ) do
    case executing_quiet_snoozed_count(group_id, owner_id, profile_id) do
      0 ->
        pull_scheduled_quiet_oban_jobs(group_id, owner_id, profile_id, target_dt)
        :ok

      _count when polls_left > 0 ->
        pull_scheduled_quiet_oban_jobs(group_id, owner_id, profile_id, target_dt)
        if is_function(on_poll_wait, 0), do: on_poll_wait.()
        SystemsClock.sleep(sleep_ms)

        reschedule_owner_oban_jobs_loop(
          group_id,
          owner_id,
          profile_id,
          target_dt,
          sleep_ms,
          polls_left - 1,
          on_poll_wait
        )

      _count ->
        {:error, :quiet_reschedule_in_progress}
    end
  end

  defp pull_scheduled_quiet_oban_jobs(group_id, owner_id, profile_id, %DateTime{} = target_dt) do
    {:ok, _} =
      CommaWeb.ProactiveDeferredDelivery.reschedule_for_owner(group_id, owner_id, target_dt)

    if is_binary(profile_id) do
      brief_worker = Oban.Worker.to_string(CommaWeb.ProactiveMorningBrief)
      audit_worker = Oban.Worker.to_string(CommaWeb.ProactiveFirstAudit)

      from(j in Oban.Job,
        where:
          j.worker in ^[brief_worker, audit_worker] and
            j.state == "scheduled" and
            fragment("coalesce(?->>'quiet_snoozed', '') = 'true'", j.meta) and
            fragment(
              "(?->>'quiet_snoozed_attempt' IS NULL OR ((?->>'quiet_snoozed_attempt') ~ '^\\d+$' AND (?->>'quiet_snoozed_attempt')::int = ?))",
              j.meta,
              j.meta,
              j.meta,
              j.attempt
            ) and
            fragment("?->>'profile_id' = ?", j.args, ^profile_id) and
            j.scheduled_at > ^target_dt,
        update: [set: [scheduled_at: ^target_dt]]
      )
      |> Repo.update_all([])
    end

    task_worker = Oban.Worker.to_string(CommaWeb.ProactiveTask)

    from(j in Oban.Job,
      where:
        j.worker == ^task_worker and
          j.state == "scheduled" and
          fragment("coalesce(?->>'quiet_snoozed', '') = 'true'", j.meta) and
          fragment(
            "(?->>'quiet_snoozed_attempt' IS NULL OR ((?->>'quiet_snoozed_attempt') ~ '^\\d+$' AND (?->>'quiet_snoozed_attempt')::int = ?))",
            j.meta,
            j.meta,
            j.meta,
            j.attempt
          ) and
          fragment("?->>'group_id' = ?", j.args, ^group_id) and
          j.scheduled_at > ^target_dt,
      update: [set: [scheduled_at: ^target_dt]]
    )
    |> Repo.update_all([])

    collab_worker = Oban.Worker.to_string(CommaWeb.CollaborationNotice)

    member_collab_ids =
      from(c in TaskCollaborator,
        where: c.group_id == ^group_id,
        select: fragment("?::text", c.id)
      )

    from(j in Oban.Job,
      where:
        j.worker == ^collab_worker and
          j.state == "scheduled" and
          fragment("coalesce(?->>'quiet_snoozed', '') = 'true'", j.meta) and
          fragment(
            "(?->>'quiet_snoozed_attempt' IS NULL OR ((?->>'quiet_snoozed_attempt') ~ '^\\d+$' AND (?->>'quiet_snoozed_attempt')::int = ?))",
            j.meta,
            j.meta,
            j.meta,
            j.attempt
          ) and
          j.scheduled_at > ^target_dt and
          (fragment("?->>'group_id' = ?", j.args, ^group_id) or
             fragment("?->>'to' = ?", j.args, ^owner_id) or
             (fragment("?->>'op' = 'member'", j.args) and
                fragment("?->>'collaborator_id'", j.args) in subquery(member_collab_ids))),
      update: [set: [scheduled_at: ^target_dt]]
    )
    |> Repo.update_all([])

    fallback_worker = Oban.Worker.to_string(CommaWeb.ProactiveUnreadFallback)

    from(j in Oban.Job,
      where:
        j.worker == ^fallback_worker and
          j.state == "scheduled" and
          fragment("coalesce(?->>'quiet_snoozed', '') = 'true'", j.meta) and
          fragment(
            "(?->>'quiet_snoozed_attempt' IS NULL OR ((?->>'quiet_snoozed_attempt') ~ '^\\d+$' AND (?->>'quiet_snoozed_attempt')::int = ?))",
            j.meta,
            j.meta,
            j.meta,
            j.attempt
          ) and
          fragment("?->>'group_id' = ?", j.args, ^group_id) and
          fragment("?->>'owner_user_id' = ?", j.args, ^owner_id) and
          j.scheduled_at > ^target_dt,
      update: [set: [scheduled_at: ^target_dt]]
    )
    |> Repo.update_all([])

    :ok
  end

  defp executing_quiet_snoozed_count(group_id, owner_id, profile_id) do
    deferred_worker = Oban.Worker.to_string(CommaWeb.ProactiveDeferredDelivery)
    brief_worker = Oban.Worker.to_string(CommaWeb.ProactiveMorningBrief)
    audit_worker = Oban.Worker.to_string(CommaWeb.ProactiveFirstAudit)
    task_worker = Oban.Worker.to_string(CommaWeb.ProactiveTask)
    collab_worker = Oban.Worker.to_string(CommaWeb.CollaborationNotice)
    fallback_worker = Oban.Worker.to_string(CommaWeb.ProactiveUnreadFallback)

    member_collab_ids =
      from(c in TaskCollaborator,
        where: c.group_id == ^group_id,
        select: fragment("?::text", c.id)
      )

    profile_match_count =
      if is_binary(profile_id) do
        from(j in Oban.Job,
          where:
            j.worker in ^[brief_worker, audit_worker] and
              j.state == "executing" and
              fragment("coalesce(?->>'quiet_snoozed', '') = 'true'", j.meta) and
              fragment(
                "(?->>'quiet_snoozed_attempt') ~ '^\\d+$' AND (?->>'quiet_snoozed_attempt')::int = ?",
                j.meta,
                j.meta,
                j.attempt
              ) and
              fragment("?->>'profile_id' = ?", j.args, ^profile_id),
          select: count(j.id)
        )
        |> Repo.one()
      else
        0
      end

    owner_match_count =
      from(j in Oban.Job,
        where:
          j.state == "executing" and
            fragment("coalesce(?->>'quiet_snoozed', '') = 'true'", j.meta) and
            fragment(
              "(?->>'quiet_snoozed_attempt') ~ '^\\d+$' AND (?->>'quiet_snoozed_attempt')::int = ?",
              j.meta,
              j.meta,
              j.attempt
            ) and
            ((j.worker == ^deferred_worker and
                fragment("?->>'group_id' = ?", j.args, ^group_id) and
                fragment("?->>'owner_id' = ?", j.args, ^owner_id)) or
               (j.worker == ^task_worker and
                  fragment("?->>'group_id' = ?", j.args, ^group_id)) or
               (j.worker == ^collab_worker and
                  (fragment("?->>'group_id' = ?", j.args, ^group_id) or
                     fragment("?->>'to' = ?", j.args, ^owner_id) or
                     (fragment("?->>'op' = 'member'", j.args) and
                        fragment("?->>'collaborator_id'", j.args) in subquery(member_collab_ids)))) or
               (j.worker == ^fallback_worker and
                  fragment("?->>'group_id' = ?", j.args, ^group_id) and
                  fragment("?->>'owner_user_id' = ?", j.args, ^owner_id))),
        select: count(j.id)
      )
      |> Repo.one()

    profile_match_count + owner_match_count
  end

  defp quiet_auto_request_id?(req_id) when is_binary(req_id) do
    String.starts_with?(req_id, "quiet:") or String.starts_with?(req_id, "qw-resched:")
  end

  defp quiet_auto_request_id?(_), do: false

  defp reschedule_quiet_snoozed_entries(
         group_id,
         home_id,
         owner_id,
         router_agent_id,
         request_id,
         target_ms,
         now_ms
       ) do
    case Conversations.get_group_conversation_record(group_id, home_id) do
      {:ok, conversation} ->
        run_at = max(target_ms, now_ms + 1_000)

        MailInteraction.entries(conversation)
        |> Enum.reduce_while(:ok, fn {key, entry}, :ok ->
          if is_map(entry) and
               entry["owner_id"] == owner_id and
               entry["automatic"] == true and
               is_nil(entry["decision"]) do
            step1 =
              case get_in(entry, ["pending", "command"]) do
                %{"action" => "snooze"} = pending_cmd ->
                  if quiet_auto_request_id?(pending_cmd["request_id"]) do
                    case ConversationServer.mail_interaction(
                           group_id,
                           home_id,
                           owner_id,
                           router_agent_id,
                           pending_cmd
                         ) do
                      {:ok, updated_entry} ->
                        {:ok, updated_entry}

                      {:error, reason}
                      when reason in [
                             :mail_source_changed,
                             :mail_source_handled,
                             :mail_operation_pending,
                             :proactive_disabled
                           ] ->
                        :skip

                      {:error, reason} ->
                        {:error, reason}
                    end
                  else
                    {:ok, entry}
                  end

                _ ->
                  {:ok, entry}
              end

            case step1 do
              :skip ->
                {:cont, :ok}

              {:error, reason} ->
                {:halt, {:error, reason}}

              {:ok, current} ->
                if is_map(current) and
                     MailInteraction.quiet_snooze?(current) and
                     is_integer(current["run_at"]) and
                     current["run_at"] > run_at do
                  suffix =
                    :crypto.hash(:sha256, "#{request_id || target_ms}:#{key}")
                    |> Base.encode16(case: :lower)
                    |> binary_part(0, 24)

                  cmd = %{
                    "action" => "snooze",
                    "key" => key,
                    "generation" => current["generation"],
                    "request_id" => "qw-resched:" <> suffix,
                    "run_at" => run_at,
                    "snooze_cause" => "quiet_hours"
                  }

                  case ConversationServer.mail_interaction(
                         group_id,
                         home_id,
                         owner_id,
                         router_agent_id,
                         cmd
                       ) do
                    {:ok, _} ->
                      {:cont, :ok}

                    {:error, reason}
                    when reason in [
                           :mail_source_changed,
                           :mail_source_handled,
                           :mail_operation_pending,
                           :proactive_disabled
                         ] ->
                      {:cont, :ok}

                    {:error, reason} ->
                      {:halt, {:error, reason}}
                  end
                else
                  {:cont, :ok}
                end
            end
          else
            {:cont, :ok}
          end
        end)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # The conversation may run on a node of the previous release, which clears
  # every window on a top-level `clear` or `until_ms: nil`. One window is
  # therefore named in `clear_window`, which that release refuses.
  def build_quiet_window_params(%{"clear" => true} = args) do
    with {:ok, from_ms} <- parse_quiet_window_ts(args["quiet_from_at"], true),
         {:ok, until_ms} <- parse_quiet_window_ts(args["quiet_until_at"], true) do
      case {from_ms, until_ms} do
        {nil, nil} ->
          {:ok, %{"clear" => true}}

        {from_ms, until_ms} when is_integer(from_ms) and is_integer(until_ms) ->
          {:ok, %{"clear_window" => %{"from_ms" => from_ms, "until_ms" => until_ms}}}

        _half ->
          {:error, :invalid_proactive_quiet_window}
      end
    end
  end

  def build_quiet_window_params(args) when is_map(args) do
    with {:ok, until_ms} <- parse_quiet_window_ts(args["quiet_until_at"], false),
         {:ok, from_ms} <- parse_quiet_window_ts(args["quiet_from_at"], true) do
      {:ok,
       %{
         "from_ms" => from_ms,
         "until_ms" => until_ms,
         "reason" => args["reason"]
       }}
    end
  end

  defp parse_quiet_window_ts(nil, true), do: {:ok, nil}

  defp parse_quiet_window_ts(ts, _optional?) when is_integer(ts), do: {:ok, ts}

  defp parse_quiet_window_ts(ts, _optional?) when is_binary(ts) do
    case DateTime.from_iso8601(String.trim(ts)) do
      {:ok, dt, _offset} -> {:ok, DateTime.to_unix(dt, :millisecond)}
      _ -> {:error, :invalid_proactive_quiet_window}
    end
  end

  defp parse_quiet_window_ts(_, _optional?), do: {:error, :invalid_proactive_quiet_window}

  defp action_generation(value, request) do
    if value["request_id"] == request,
      do: get_in(value, ["last_command", "generation"]),
      else: value["generation"]
  end

  defp resolve(conversation, owner, %{"key" => key}, ctx) when is_binary(key) do
    entries = MailInteraction.entries(conversation)

    cond do
      get_in(entries, [key, "owner_id"]) == owner ->
        {:ok, key}

      true ->
        with {:ok, canonical} <- ProactiveWatch.matter_key(ctx, owner, key),
             true <- get_in(entries, [canonical, "owner_id"]) == owner do
          {:ok, canonical}
        else
          _ -> {:error, :mail_source_not_found}
        end
    end
  end

  defp resolve(conversation, owner, %{"action" => "source"}, _ctx),
    do: unnamed_matter(conversation, owner)

  defp resolve(_, _, _, _), do: {:error, :proactive_target_required}

  @doc """
  The Home matter a Router action without a key names: the owner's one open
  matter (`MailInteraction.entries/1`, so never a desktop T/R proposal).
  Returns `{:ok, key}`, `{:error, :mail_source_not_found}` or
  `{:error, :proactive_reference_ambiguous}`.
  """
  def unnamed_matter(conversation, owner) do
    candidates =
      Enum.filter(MailInteraction.entries(conversation), fn {_key, value} ->
        value["owner_id"] == owner and value["state"] not in ~w(handled quiet)
      end)

    case candidates do
      [{key, _}] -> {:ok, key}
      [] -> {:error, :mail_source_not_found}
      _ -> {:error, :proactive_reference_ambiguous}
    end
  end

  defp valid_reference?(args) do
    Enum.all?(
      ~w(source_ref observation_id title request_id),
      &(is_binary(args[&1]) and byte_size(args[&1]) > 0)
    ) and
      byte_size(args["source_ref"]) <= 500 and byte_size(args["observation_id"]) <= 256 and
      byte_size(args["title"]) <= 500 and
      byte_size(args["request_id"]) <= 128 and is_map(args["read"])
  end

  defp source_key(read, ref),
    do: MailInteraction.key(source_account(read), ref)

  @doc "The account part of a matter key for a read recipe, shared with watch wakes."
  def source_account(%{"tool" => "recommendation.read", "arguments" => args}),
    do: args["source_id"] || "internal"

  def source_account(%{"tool" => tool}) when tool in ~w(web.search web.read_pages),
    do: "web"

  def source_account(%{"tool" => "im_api." <> rest, "arguments" => args}) when is_map(args) do
    case String.split(rest, ".", parts: 2) do
      [provider, _op] when provider in ~w(feishu lark) -> args["connect_id"] || provider
      _ -> args["connected_account_id"] || "internal"
    end
  end

  def source_account(read),
    do: get_in(read, ["arguments", "connected_account_id"]) || "internal"
end
