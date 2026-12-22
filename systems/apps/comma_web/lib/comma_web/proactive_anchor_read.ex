defmodule CommaWeb.ProactiveAnchorRead do
  @moduledoc """
  Read the owner's root and depth-one edges without changing collection baselines.
  Admit each source once and verify the account subject. A transient read has no
  revision. A paginated or clipped discussion cannot supply a draft.
  """
  alias Comma.{ProactiveRootIdentity, ProactiveTrUsage}
  alias SalixStore.ProactiveKernel

  def read(scope, root, purpose, ports) do
    anchor = %{"type" => root.anchor_type, "key" => root.anchor_key}

    with :ok <- admit(scope, anchor, root.root_key, purpose, ports),
         {:ok, body} <- port(ports).(:thread, root.anchor, scope),
         :ok <- same_subject(body, root.subject),
         {:ok, read} <- normalize(scope, root, body, purpose, ports) do
      {:ok, read}
    end
  end

  # Probe each contributing object separately, including objects on the same account.
  def verify_access(scope, objects, ports) do
    Enum.reduce_while(objects, :ok, fn object, :ok ->
      with :ok <- admit(scope, object, nil, :reserved, ports),
           {:ok, body} <- port(ports).(:access, object, scope),
           :ok <- same_subject(body, object["subject"]) do
        {:cont, :ok}
      else
        {:error, reason} when reason in [:denied, :stale_subject] -> {:halt, {:error, :denied}}
        _ -> {:halt, {:error, :transient}}
      end
    end)
  end

  defp admit(_, _, _, :none, _), do: :ok

  defp admit(scope, anchor, root_key, purpose, ports) do
    source = source_id(scope, anchor["type"])

    ProactiveTrUsage.admit_read(
      scope.owner_id,
      scope.workspace_id,
      purpose,
      source,
      anchor["key"],
      root_key,
      clock_at(ports)
    )
  end

  defp same_subject(%{"subject" => subject}, expected) when subject == expected, do: :ok
  defp same_subject(_body, _expected), do: {:error, :stale_subject}

  defp human_messages(body) do
    fields = ~w(id author_id edited_ts updated_at text text_sha256 bot subtype ts urls mentions)

    for m when is_map(m) <- Map.get(body, "messages", []),
        msg = Map.take(m, fields),
        ProactiveKernel.human_message?(msg),
        do: msg
  end

  # Lane F reads the root alone. Never spend another source's budget on links.
  defp normalize(scope, root, body, :file, _) do
    {:ok,
     %{
       "messages" => human_messages(body),
       "owner_ids" => owner_ids(scope, root.anchor_type),
       "complete" => body["complete"]
     }}
  end

  defp normalize(scope, root, body, purpose, ports) do
    human = human_messages(body)
    admitted = %{source_id(scope, root.anchor_type) => :ok}

    companions =
      for %{"anchor_type" => type, "anchor_key" => key} <- root[:companions] || [],
          key != root.anchor_key,
          %{subject: subject} when is_binary(subject) <- [scope.grants[toolkit(type)]],
          is_binary(source_id(scope, type)),
          {:ok, anchor} <- [ProactiveKernel.anchor_from_key(type, key)],
          do: Map.put(anchor, "companion", true)

    edge_anchors =
      root.anchor_key
      |> ProactiveRootIdentity.edges(
        Enum.map(human, & &1["text"]) ++ link_texts(human),
        companions
      )

    edge_read =
      Enum.reduce_while(edge_anchors, {:ok, {[], admitted}}, fn edge_anchor, {:ok, {acc, adm}} ->
        case check_before_edge_read(ports) do
          :ok ->
            {edge, next_adm} = read_edge(edge_anchor, root, scope, purpose, ports, adm)
            {:cont, {:ok, {[edge | acc], next_adm}}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)

    case edge_read do
      {:error, reason} ->
        {:error, reason}

      {:ok, {rev_edges, _admitted}} ->
        edges =
          rev_edges
          |> Enum.reverse()
          |> Enum.reject(
            &(purpose == :trigger and &1["companion"] == true and &1["read_status"] != "verified")
          )

        read =
          %{
            "root_key" => root.root_key,
            "anchor_key" => root.anchor_key,
            "anchor_type" => root.anchor_type,
            "source_subjects" => source_subjects(scope, root, edges),
            "title" =>
              if(is_binary(body["title"]),
                do: Comma.ProactiveText.clip_utf8_bytes(body["title"], 160),
                else: body["title"]
              ),
            "url" => body["url"],
            "state" => body["state"],
            "assignees" => List.wrap(body["assignees"]),
            "owner_ids" => owner_ids(scope, root.anchor_type),
            # Whole only when the root's window and every read edge are whole: a
            # truncated edge may hold the decision.
            "complete" =>
              body["complete"] == true and
                Enum.all?(edges, &(&1["complete"] != false and &1["read_status"] != "transient")),
            "messages" => human,
            "edges" => edges,
            # How long until every refused source has a token again.
            "retry_after_ms" =>
              edges
              |> Enum.map(& &1["retry_after_ms"])
              |> Enum.reject(&is_nil/1)
              |> Enum.max(fn -> nil end)
          }
          |> then(
            &if(is_binary(body["thread_id"]) and body["thread_id"] != "",
              do: Map.put(&1, "thread_id", body["thread_id"]),
              else: &1
            )
          )
          |> then(
            &if(is_binary(body["message_id"]) and body["message_id"] != "",
              do: Map.put(&1, "message_id", body["message_id"]),
              else: &1
            )
          )

        # Missing tokens defer comparison. They must not look like an edit.
        rev =
          unless Enum.any?(edges, &(&1["read_status"] == "transient")),
            do: ProactiveKernel.evidence_rev(read)

        {:ok, Map.put(read, "evidence_rev", rev)}
    end
  end

  defp check_before_edge_read(%{before_edge_read: fun}) when is_function(fun, 0) do
    case fun.() do
      :ok -> :ok
      {:ok, _} -> :ok
      {:skip, reason} -> {:error, reason}
      {:error, reason} -> {:error, reason}
      _ -> :ok
    end
  end

  defp check_before_edge_read(_ports), do: :ok

  defp refs(body) do
    keys =
      for msg <- Map.get(body, "messages", []),
          url <- Comma.ProactiveText.scan_https_urls(msg["text"] || ""),
          {:ok, %{"key" => key}} <- [ProactiveKernel.anchor(url)],
          do: key

    Enum.uniq(keys ++ List.wrap(body["refs"]))
  end

  @readable_edge_types ~w(slack github github_run linear feishu lark)

  # Admits the edge's source once per read (`admitted` holds each source's
  # answer). A refused source reports how long until it has a token.
  defp admit_edge(scope, root, edge, purpose, ports, admitted)
       when purpose in [:trigger, :draft, :reserved] do
    source = source_id(scope, edge["type"])

    cond do
      not is_binary(source) or
          (edge["companion"] != true and edge["type"] not in @readable_edge_types) ->
        {:ok, admitted}

      Map.has_key?(admitted, source) ->
        {admitted[source], admitted}

      true ->
        budget = if purpose == :reserved, do: :reserved, else: :draft

        answer =
          case admit(scope, edge, root.root_key, budget, ports) do
            :ok ->
              :ok

            {:error, reason} ->
              {:error, reason,
               ProactiveTrUsage.retry_after_ms(scope.owner_id, source, clock_at(ports))}
          end

        {answer, Map.put(admitted, source, answer)}
    end
  end

  defp admit_edge(_scope, _root, _edge, _purpose, _ports, admitted), do: {:ok, admitted}

  @doc "Check refusal before freshness. A transient read cannot establish a change."
  def verdict_against_draft(read, row) do
    contributing = MapSet.new(row.contributing_sources, & &1["anchor_key"])
    edges = Enum.filter(read["edges"] || [], &MapSet.member?(contributing, &1["key"]))

    cond do
      Enum.any?(edges, &(&1["read_status"] == "denied")) -> {:error, :object_access_denied}
      not is_binary(read["evidence_rev"]) -> {:ok, :stale_unverified}
      read["complete"] != true -> {:ok, :incomplete}
      read["evidence_rev"] != row.evidence_rev -> {:ok, :changed}
      true -> {:ok, :fresh}
    end
  end

  @doc "The owner's provider user ids for the toolkit that reads `anchor_type`."
  def owner_ids(scope, anchor_type) do
    case scope[:grants] && scope.grants[toolkit(anchor_type)] do
      %{identity: %{"provider_mailbox" => id}} when anchor_type == "gmail" and is_binary(id) ->
        [id]

      %{identity: %{"provider_user_id" => id}} when is_binary(id) ->
        [id]

      _ ->
        []
    end
  end

  # Every contributing source and the account it was read with: the root's
  # and each read edge's. A rebound edge account changes `evidence_rev` even
  # when its text is the same.
  defp source_subjects(scope, root, edges) do
    root_subject = "#{source_id(scope, root.anchor_type)}|#{root.subject}"

    edge_subjects =
      for %{"read_status" => "verified"} = edge <- edges,
          do: "#{source_id(scope, edge["type"])}|#{edge["subject"]}"

    Enum.uniq([root_subject | edge_subjects])
  end

  defp link_texts(messages), do: Enum.flat_map(messages, &List.wrap(&1["urls"]))

  # The grant and page status of every companion must be explicit.
  defp read_edge(edge, root, scope, purpose, ports, admitted) do
    base = Map.take(edge, ~w(key type kind url companion))

    expected = get_in(scope, [:grants, toolkit(edge["type"]), :subject])
    {admission, admitted} = admit_edge(scope, root, edge, purpose, ports, admitted)

    {result, wait} =
      case admission do
        :ok -> {port(ports).(:edge, edge, scope), nil}
        {:error, reason, wait} -> {{:error, reason}, wait}
      end

    status =
      case result do
        {:ok, body} ->
          edge_body(body, expected, edge, root)

        {:error, reason} when reason in [:denied, :stale_subject] ->
          unread("denied")

        {:error, reason}
        when reason in [:transient, :rate_limited, :daily_budget_exhausted, :cooldown] ->
          unread("transient")

        _ ->
          unread("unread")
      end

    edge_read = Map.merge(base, status)
    {if(wait, do: Map.put(edge_read, "retry_after_ms", wait), else: edge_read), admitted}
  end

  defp unread(status), do: %{"read_status" => status, "normalized_content" => nil}

  defp edge_body(body, expected, edge, root) do
    cond do
      edge["companion"] == true and
          not match?(%{"subject" => ^expected, "complete" => flag} when is_boolean(flag), body) ->
        unread("denied")

      not match?(%{"content" => content} when is_binary(content), body) ->
        unread("unread")

      expected != nil and Map.has_key?(body, "subject") and body["subject"] != expected ->
        unread("denied")

      body["complete"] == false ->
        # Keep the whole digest even when the prompt cannot include the body.
        Map.merge(unread("unread"), %{
          "content_sha256" => body["content_sha256"],
          "complete" => false
        })

      true ->
        messages =
          for m <- Map.get(body, "messages", []),
              ProactiveKernel.human_message?(m),
              do: Map.take(m, ~w(id author_id text))

        %{
          "read_status" => "verified",
          "url" => edge["url"] || body["url"],
          "complete" => true,
          "normalized_content" => body["content"],
          "content_sha256" => body["content_sha256"],
          "subject" => body["subject"],
          "messages" => messages,
          "mutual" =>
            edge["companion"] != true and
              ProactiveKernel.mutual_ticket_edge?(root.anchor_key, edge, refs(body))
        }
    end
  end

  @doc "The owner's enabled source id for an anchor type, or nil."
  def source_id(scope, anchor_type) do
    case scope[:grants] && scope.grants[toolkit(anchor_type)] do
      %{source: %{"connectionId" => id}} -> id
      _ -> nil
    end
  end

  @doc "The member source toolkit that reads an anchor type."
  def toolkit("github_run"), do: "github"
  def toolkit(type), do: type

  defp port(ports), do: get_in(ports, [:sources, :read]) || (&__MODULE__.Provider.read/3)

  defp clock_at(ports) do
    case ports[:clock] do
      %{now: now} when is_function(now, 0) -> DateTime.from_unix!(now.() * 1000, :microsecond)
      %{at: %DateTime{} = at} -> at
      _ -> SystemsClock.utc_now()
    end
  end

  defmodule Provider do
    @moduledoc """
    The production port reads Slack, Feishu, Lark, GitHub, and Linear with
    the owner's managed grant. Gmail and Outlook use a consented Composio account.
    Notion and Drive edges stay unread (`:unsupported`).
    """

    alias CommaWeb.{RecommendationLarkMemberSource, RecommendationOAuthSource, SlackWebAPI}
    alias CommaWeb.RecommendationMemberRead, as: MemberRead
    alias CommaWeb.RecommendationComposioMemberSource, as: Mail

    @page_limit 100
    @text_bytes 4_000

    @linear_access_query """
    query CommaProactiveLinearAccess($identifier: String!) {
      viewer { id }
      organization { id urlKey }
      issue(id: $identifier) { id identifier }
    }
    """

    @linear_thread_query """
    query CommaProactiveLinearThread($identifier: String!, $limit: Int!) {
      viewer { id }
      organization { id urlKey }
      issue(id: $identifier) {
        id identifier title description url createdAt updatedAt
        state { type name }
        creator { id }
        assignee { id }
        comments(first: $limit) {
          nodes { id body createdAt updatedAt user { id } botActor { id } }
          pageInfo { hasNextPage }
        }
      }
    }
    """

    def read(op, _, _) when op not in [:thread, :access, :edge], do: {:error, :unsupported}
    def read(op, %{"type" => "slack"} = a, scope), do: slack(op, a, scope)
    def read(op, %{"type" => "linear"} = a, scope), do: linear(op, a, scope)

    def read(op, %{"type" => type} = a, scope) when type in ~w(github github_run),
      do: github(op, a, scope)

    def read(op, %{"type" => type, "im_id" => id}, scope) when type in ~w(feishu lark),
      do: lark(op, type, id, scope)

    def read(op, %{"type" => type, "mail_id" => id}, scope) when type in ~w(gmail outlook),
      do: mail(op, type, id, scope)

    def read(_, _, _), do: {:error, :unsupported}

    defp mail(op, type, id, scope) do
      with {:ok, grant} <- grant(scope, type),
           {:ok, mail} <-
             Mail.mail_thread(scope.workspace, scope.owner_id, grant, id, read_opts(scope)) do
        if op == :access do
          {:ok, %{"subject" => grant.subject}}
        else
          [owner] = CommaWeb.ProactiveAnchorRead.owner_ids(scope, type)

          messages =
            mail["messages"]
            |> Enum.sort_by(&{&1["sent_at_ms"], &1["message_id"]})
            |> Enum.map(&mail_message(&1, mail["mailbox"], owner, type))

          complete =
            mail["thread_complete"] and Enum.all?(messages, &is_binary(&1["updated_at"])) and
              length(Enum.uniq_by(messages, & &1["id"])) == length(messages)

          case discussion(op, grant, messages, complete, mail["url"]) do
            {:ok, %{} = body} ->
              body =
                body
                |> then(
                  &if(is_binary(mail["thread_id"]) and mail["thread_id"] != "",
                    do: Map.put(&1, "thread_id", mail["thread_id"]),
                    else: &1
                  )
                )
                |> then(fn b ->
                  msg_id =
                    mail["message_id"] ||
                      case messages do
                        [%{"id" => first_id} | _] when is_binary(first_id) -> first_id
                        _ -> nil
                      end

                  if is_binary(msg_id) and msg_id != "",
                    do: Map.put(b, "message_id", msg_id),
                    else: b
                end)

              {:ok, body}

            other ->
              other
          end
        end
      else
        {:error, :unsupported} = error ->
          error

        {:error, reason}
        when reason in [:member_source_changed, :member_source_identity_mismatch] ->
          {:error, :stale_subject}

        {:error, reason} ->
          if MemberRead.transient?(reason) or
               reason in [
                 :mail_thread_incomplete_or_too_large,
                 :mail_body_unavailable_or_too_large
               ], do: {:error, :transient}, else: {:error, :denied}
      end
    end

    defp mail_message(m, mailbox, owner, type) do
      sender = CommaWeb.RecommendationGoogleMemberSource.sender_email(m["from"])
      sent = type == "outlook" or "SENT" in List.wrap(m["labels"])
      author = if sent and sender == String.downcase(mailbox), do: owner, else: "mail:#{sender}"

      at =
        case DateTime.from_unix(m["sent_at_ms"], :millisecond) do
          {:ok, time} -> DateTime.to_iso8601(time)
          _ -> nil
        end

      Map.merge(text_fields(m["subject"] <> "\n" <> m["body"]), %{
        "id" => m["message_id"],
        "author_id" => author,
        "updated_at" => at,
        "edited_ts" => at,
        "ts" => at
      })
    end

    def slack_channel(scope, team, channel) do
      with {:ok, grant} <- grant(scope, "slack"),
           {:ok, %{"ok" => true, "team_id" => ^team, "url" => url, "user_id" => user} = auth}
           when is_binary(url) <-
             get(scope, grant, SlackWebAPI.url("auth.test"), retry: false),
           true <- user == grant.identity["provider_user_id"],
           [_, host] <-
             Regex.run(~r|\Ahttps://([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)\.slack\.com/?\z|, url),
           :ok <- slack_host(auth, %{"workspace_host" => host}, grant),
           :ok <- readable_channel(scope, grant, channel) do
        {:ok, %{host: host, team: team, channel: channel}}
      else
        {:error, :transient} = error -> error
        _ -> {:error, :object_access_denied}
      end
    end

    defp readable_channel(scope, grant, channel) do
      url = SlackWebAPI.url("conversations.info", %{"channel" => channel})

      with {:ok, %{"ok" => true, "channel" => %{"id" => ^channel} = info}} <-
             get(scope, grant, url, retry: false),
           false <- info["is_im"] == true or info["is_mpim"] == true do
        :ok
      else
        {:error, _} = error -> error
        _ -> {:error, :denied}
      end
    end

    defp slack(op, anchor, scope) do
      with {:ok, grant} <- grant(scope, "slack"),
           {:ok, auth} <- get(scope, grant, SlackWebAPI.url("auth.test", %{})),
           :ok <- slack_host(auth, anchor, grant) do
        limit = if op == :access, do: 1, else: @page_limit
        params = %{"channel" => anchor["channel"], "ts" => anchor["thread_ts"], "limit" => limit}

        with {:ok, body} <- get(scope, grant, SlackWebAPI.url("conversations.replies", params)) do
          messages = Enum.map(List.wrap(body["messages"]), &slack_message/1)
          discussion(op, grant, messages, body["has_more"] == false, nil)
        end
      end
    end

    # Tickets have provider titles and include bot references. Chat and mail use human text.
    defp discussion(op, grant, messages, whole, url, ticket \\ nil) do
      human = Enum.filter(messages, &ProactiveKernel.human_message?/1)
      refs_from = if ticket, do: messages, else: human
      fields = ticket || %{"title" => title(human)}

      {:ok,
       Map.merge(fields, %{
         "subject" => grant.subject,
         "url" => url,
         "messages" => messages,
         "complete" => whole and not Enum.any?(human, & &1["clipped"]),
         "content" =>
           if(op == :edge, do: Enum.map_join(human, "\n", &"[#{&1["id"]}] #{&1["text"]}")),
         "content_sha256" => if(op == :edge, do: content_sha256(human)),
         "refs" => if(op == :edge, do: refs(refs_from))
       })}
    end

    @lark_limit 50

    defp lark(op, provider, id, scope) do
      limit = if op == :access, do: 1, else: @lark_limit
      {path, params} = lark_request(id, limit)

      with {:ok, grant} <- grant(scope, provider),
           {:ok, %{"items" => items} = data} when is_list(items) and length(items) <= limit <-
             RecommendationOAuthSource.member_lark_get(
               scope.workspace,
               scope.owner_id,
               grant.source,
               grant.identity,
               path,
               params,
               read_opts(scope)
             ),
           true <- Enum.all?(items, &lark_item?(&1, id)),
           [_ | _] = live <- Enum.reject(items, &(&1["deleted"] == true)) do
        if op == :access do
          {:ok, %{"subject" => grant.subject}}
        else
          messages = Enum.map(live, &lark_message/1)
          # A get by message ID returns one object without paging metadata.
          whole =
            case Map.fetch(data, "has_more") do
              :error -> String.starts_with?(id, "om_")
              {:ok, more} -> more == false
            end

          discussion(
            op,
            grant,
            messages,
            whole and Enum.all?(messages, &(&1["bot"] or &1["text"] != "")),
            RecommendationLarkMemberSource.im_url(provider, id)
          )
        end
      else
        {:error, :unsupported} = error -> error
        {:error, reason} -> {:error, classify(reason)}
        _ -> {:error, :denied}
      end
    end

    defp lark_request("om_" <> _ = id, _limit), do: {"/im/v1/messages/" <> id, []}

    defp lark_request(id, limit) do
      kind = if String.starts_with?(id, "oc_"), do: "chat", else: "thread"

      {"/im/v1/messages",
       [container_id_type: kind, container_id: id, page_size: limit, sort_type: "ByCreateTimeAsc"]}
    end

    defp lark_item?(%{"message_id" => msg} = item, id) when is_binary(msg) and msg != "" do
      case id do
        "oc_" <> _ -> item["chat_id"] == id
        "omt_" <> _ -> item["thread_id"] == id
        "om_" <> _ -> msg == id
      end
    end

    defp lark_item?(_, _), do: false

    defp lark_message(item) do
      m = SalixIM.Provider.LarkSuite.Message.normalize(item)
      sender = m["sender"]

      %{
        "id" => m["message_id"],
        "ts" => RecommendationLarkMemberSource.message_time(m["create_time"]),
        "author_id" => sender["id"],
        "edited_ts" => RecommendationLarkMemberSource.message_time(item["update_time"]),
        "bot" => sender["sender_type"] != "user",
        "mentions" => Enum.map(m["mentions"], & &1["id"])
      }
      |> Map.merge(text_fields(m["text"]))
    end

    defp slack_host(%{"url" => url, "team_id" => team}, %{"workspace_host" => host}, grant) do
      with %URI{host: actual} when is_binary(actual) <- URI.parse(url),
           true <- String.downcase(actual) == host <> ".slack.com",
           true <- team == grant.identity["provider_workspace_id"] do
        :ok
      else
        _ -> {:error, :denied}
      end
    end

    defp slack_host(_auth, _anchor, _grant), do: {:error, :denied}

    defp slack_message(m) do
      %{
        "id" => m["ts"],
        "ts" => m["ts"],
        "author_id" => m["user"] || m["bot_id"],
        "edited_ts" => get_in(m, ["edited", "ts"]),
        "bot" => is_binary(m["bot_id"]) or m["subtype"] == "bot_message",
        "subtype" => m["subtype"]
      }
      |> Map.merge(text_fields(m["text"]))
    end

    # The prompt keeps at most 4,000 bytes of a message; the evidence hash
    # keeps the whole text's digest, so an edit past the cut still counts.
    defp text_fields(text) do
      text = if is_binary(text), do: text, else: ""

      %{
        "text" => clip(text),
        "text_sha256" => sha256(text),
        "clipped" => byte_size(text) > @text_bytes
      }
    end

    defp sha256(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

    defp content_sha256(messages) do
      messages
      |> Enum.map(&[&1["id"], &1["text_sha256"]])
      |> Jason.encode!()
      |> sha256()
    end

    defp github(op, anchor, scope) do
      base = "https://api.github.com/repos/#{anchor["owner"]}/#{anchor["repo"]}"

      with {:ok, grant} <- grant(scope, "github") do
        case anchor["type"] do
          "github_run" -> github_run(scope, grant, base <> "/actions/runs/#{anchor["number"]}")
          "github" -> github_issue(op, anchor, scope, grant, base)
        end
      end
    end

    defp github_run(scope, grant, url) do
      with {:ok, run} <- get(scope, grant, url) do
        {:ok,
         %{
           "subject" => grant.subject,
           "title" => run["display_title"] || run["name"],
           "url" => run["html_url"],
           "messages" => [],
           "complete" => true,
           "state" => run["conclusion"] || run["status"],
           "content" => "#{run["name"]} #{run["status"]} #{run["conclusion"]}",
           "refs" => []
         }}
      end
    end

    defp github_issue(op, anchor, scope, grant, base) do
      number = anchor["number"]
      url = base <> "/issues/#{number}"

      {issue_res, comments_res} =
        if op == :access,
          do: {get(scope, grant, url), {:ok, []}},
          else:
            MemberRead.both(fn -> get(scope, grant, url) end, fn ->
              comments(scope, grant, url)
            end)

      with {:ok, issue} <- issue_res,
           {:ok, comments} <- comments_res do
        messages = [
          github_message(issue, "issue-#{number}") | Enum.map(comments, &github_message/1)
        ]

        whole = length(comments) < @page_limit and (issue["comments"] || 0) < @page_limit

        state =
          if get_in(issue, ["pull_request", "merged_at"]), do: "merged", else: issue["state"]

        discussion(op, grant, messages, whole, issue["html_url"], %{
          "title" => issue["title"],
          "state" => state,
          "assignees" => Enum.map(List.wrap(issue["assignees"]), &to_string(&1["id"]))
        })
      end
    end

    defp comments(scope, grant, url) do
      url = url <> "/comments?per_page=#{@page_limit}"
      comments_list(get(scope, grant, url, kind: "github_comments"))
    end

    defp github_message(m, id \\ nil) do
      %{
        "id" => id || to_string(m["id"]),
        "author_id" => to_string(get_in(m, ["user", "id"])),
        "ts" => m["created_at"],
        "edited_ts" => m["updated_at"] || m["created_at"],
        "bot" => get_in(m, ["user", "type"]) == "Bot"
      }
      |> Map.merge(text_fields(m["body"]))
    end

    defp linear(op, %{"identifier" => expected_id} = anchor, scope) do
      {query, vars} =
        if op == :access,
          do: {@linear_access_query, %{"identifier" => expected_id}},
          else: {@linear_thread_query, %{"identifier" => expected_id, "limit" => @page_limit}}

      with {:ok, grant} <- grant(scope, "linear"),
           {:ok, data} <- graphql(scope, grant, query, vars),
           :ok <- linear_subject_and_org(data, anchor, grant),
           %{"identifier" => ^expected_id} = issue <- data["issue"] do
        if op == :access do
          {:ok, %{"subject" => grant.subject}}
        else
          nodes = List.wrap(get_in(issue, ["comments", "nodes"]))
          has_next = get_in(issue, ["comments", "pageInfo", "hasNextPage"])

          messages = [
            linear_issue_message(issue) | Enum.map(nodes, &linear_comment_message/1)
          ]

          discussion(op, grant, messages, has_next == false, issue["url"], %{
            "title" => issue["title"],
            "state" => linear_state(get_in(issue, ["state", "type"])),
            "assignees" => linear_assignees(issue)
          })
        end
      else
        {:error, _} = error -> error
        _ -> {:error, :denied}
      end
    end

    defp linear_subject_and_org(
           %{"viewer" => %{"id" => viewer}, "organization" => %{"id" => org} = org_map},
           anchor,
           grant
         ) do
      slug = anchor["workspace_slug"]
      url_key = org_map["urlKey"]

      cond do
        viewer != grant.identity["provider_user_id"] or
            org != grant.identity["provider_workspace_id"] ->
          {:error, :stale_subject}

        not (is_binary(slug) and slug != "" and is_binary(url_key) and url_key != "" and
                 String.downcase(url_key) == String.downcase(slug)) ->
          {:error, :denied}

        true ->
          :ok
      end
    end

    defp linear_subject_and_org(_, _, _), do: {:error, :stale_subject}

    defp linear_issue_message(issue) do
      author = get_in(issue, ["creator", "id"]) || ""
      linear_message(issue, "issue-" <> issue["identifier"], author, false, issue["description"])
    end

    defp linear_comment_message(c) do
      author = get_in(c, ["user", "id"]) || get_in(c, ["botActor", "id"]) || ""
      bot = is_map(c["botActor"]) and is_nil(c["user"])
      linear_message(c, to_string(c["id"]), author, bot, c["body"])
    end

    defp linear_message(item, id, author, bot, text) do
      Map.merge(text_fields(text), %{
        "id" => id,
        "author_id" => author,
        "ts" => item["createdAt"],
        "edited_ts" => item["updatedAt"] || item["createdAt"],
        "bot" => bot
      })
    end

    defp linear_state(type) when type in ["completed", "canceled", "cancelled"], do: "closed"
    defp linear_state(type), do: type

    defp linear_assignees(%{"assignee" => %{"id" => id}}) when is_binary(id) and id != "",
      do: [id]

    defp linear_assignees(_), do: []

    defp refs(messages) do
      for msg <- messages,
          url <- Comma.ProactiveText.scan_https_urls(msg["text"] || ""),
          {:ok, %{"key" => key}} <- [ProactiveKernel.anchor(url)],
          uniq: true,
          do: key
    end

    defp title([%{"text" => text} | _]) when is_binary(text),
      do: text |> String.split("\n") |> hd() |> String.slice(0, 160)

    defp title(_messages), do: nil

    defp clip(text) when is_binary(text) do
      if byte_size(text) <= @text_bytes,
        do: text,
        else: text |> binary_part(0, @text_bytes) |> String.chunk(:valid) |> hd()
    end

    defp grant(scope, toolkit) do
      # Not connected is not refused: the object stays an unread source.
      case scope.grants[toolkit] do
        %{source: _, identity: _, subject: _} = grant -> {:ok, grant}
        _ -> {:error, :unsupported}
      end
    end

    defp comments_list({:ok, %{"comments" => comments}}) when is_list(comments),
      do: {:ok, comments}

    defp comments_list({:ok, []}), do: {:ok, []}
    defp comments_list({:ok, _other}), do: {:error, :transient}
    defp comments_list(error), do: error

    defp read_deadline(scope), do: scope[:read_deadline] || MemberRead.deadline()
    defp read_retry(scope), do: Map.get(scope, :read_retry, true)
    defp read_opts(scope), do: [deadline: read_deadline(scope), retry: read_retry(scope)]

    # Always the member's own token, live: never the tenant-wide Slack mirror,
    # which checks no member channel access and reports no `has_more`.
    defp get(scope, grant, url, opts \\ []) do
      options =
        [expected_subject: grant.identity, allow_mirror: false]
        |> Keyword.merge(opts)
        |> Keyword.put_new(:retry, read_retry(scope))

      response =
        RecommendationOAuthSource.member_get(
          scope.workspace,
          scope.owner_id,
          grant.source,
          url,
          read_deadline(scope),
          options
        )

      case response do
        {:ok, %{"ok" => false, "error" => error}} ->
          {:error, classify({:member_provider_error, error})}

        other ->
          provider_result(other)
      end
    end

    defp graphql(scope, grant, query, variables) do
      RecommendationOAuthSource.member_graphql(
        scope.workspace,
        scope.owner_id,
        grant.source,
        query,
        variables,
        read_deadline(scope),
        expected_subject: grant.identity,
        retry: read_retry(scope)
      )
      |> provider_result()
    end

    defp provider_result({:ok, _} = ok), do: ok
    defp provider_result({:error, reason}), do: {:error, classify(reason)}

    @throttled ~w(230020 ratelimited rate_limited fatal_error internal_error service_unavailable request_timeout)

    @doc false
    def classify(:member_source_identity_mismatch), do: :stale_subject
    def classify(:member_source_changed), do: :stale_subject

    def classify({:oauth_provider_http, status}) when status == 429 or status >= 500,
      do: :transient

    def classify({:oauth_provider_http, _status}), do: :denied
    def classify({:member_provider_error, code}) when code in @throttled, do: :transient

    def classify({:member_provider_error, _} = reason),
      do: if(MemberRead.transient?(reason), do: :transient, else: :denied)

    @denied ~w(member_identity_unavailable reauthorization_required linear_access_denied)a
    def classify(reason) when reason in @denied, do: :denied
    def classify(_reason), do: :transient
  end
end
