defmodule CommaWeb.ProactiveAnchorRead do
  @moduledoc """
  Targeted read of one desktop T/R root and its depth-1 evidence edges
  (`REQ-TR-02`, `REQ-TR-03`).

  This path never calls `Comma.MemberSourceItems.record/4`: it leaves the
  pooled items, `current_keys` and baselines of the regular 15-minute
  collection untouched. It reads with the owner's own authorized source and
  refuses a result whose source account subject is no longer the root's
  (`:stale_subject`), such as a late answer for an account the owner replaced.

  Every read is admitted first by `Comma.ProactiveTrUsage` (cooldown, token
  bucket, daily cap with a reserve for pre-delivery and preview checks).

  The anchored window is the root and its replies from the start (Slack
  `conversations.replies`, a GitHub issue or pull request and its comments),
  never a drifting tail. A window cut by pagination is `complete: false`;
  R never drafts from it.

  The provider port (`sources.read`) answers
  `read(:thread | :access | :edge, anchor, scope)`:
  `{:ok, %{"subject", "title", "url", "messages", "complete", "state",
  "assignees", "refs", "content"}}` or `{:error, :denied | :transient |
  :unsupported | :stale_subject}`. The production port is `Provider`.
  """

  alias Comma.{ProactiveRootIdentity, ProactiveTrUsage}
  alias SalixStore.ProactiveKernel

  @doc """
  Reads `root` (`Comma.ProactiveRootIdentity.root/4`) for `purpose`
  (`:trigger`, `:draft` or `:reserved`). Returns the normalized read with its
  `evidence_rev`, or `{:error, reason}`.
  """
  def read(scope, root, purpose, ports) do
    with :ok <- admit(scope, root, purpose, ports),
         {:ok, body} <- port(ports).(:thread, root.anchor, scope),
         :ok <- same_subject(body, root.subject) do
      {:ok, normalize(scope, root, body, purpose, ports)}
    end
  end

  @doc """
  Checks the owner's object-level read permission of each contributing
  object (`REQ-R-03`): `:ok`, `{:error, :denied}` (revoked, removed from a
  private channel, account changed) or `{:error, :transient}` (permission
  could not be verified now). Each probe is a reserved read of the owner's
  daily read cap; an exhausted cap leaves permission unverified.
  """
  def verify_access(scope, objects, ports) do
    Enum.reduce_while(objects, :ok, fn object, :ok ->
      admitted =
        ProactiveTrUsage.admit_read(
          scope.owner_id,
          scope.workspace_id,
          :reserved,
          source_id(scope, object["type"]),
          object["key"],
          nil,
          clock_at(ports)
        )

      result =
        if admitted == :ok,
          do: port(ports).(:access, object, scope),
          else: {:error, :transient}

      case result do
        {:ok, body} ->
          case same_subject(body, object["subject"]) do
            :ok -> {:cont, :ok}
            {:error, _} -> {:halt, {:error, :denied}}
          end

        {:error, reason} when reason in [:denied, :stale_subject] ->
          {:halt, {:error, :denied}}

        {:error, _} ->
          {:halt, {:error, :transient}}
      end
    end)
  end

  defp admit(_scope, _root, :none, _ports), do: :ok

  defp admit(scope, root, purpose, ports) do
    ProactiveTrUsage.admit_read(
      scope.owner_id,
      scope.workspace_id,
      purpose,
      source_id(scope, root.anchor_type),
      root.anchor_key,
      root.root_key,
      clock_at(ports)
    )
  end

  defp same_subject(%{"subject" => subject}, expected) when subject == expected, do: :ok
  defp same_subject(_body, _expected), do: {:error, :stale_subject}

  defp normalize(scope, root, body, purpose, ports) do
    messages =
      body
      |> Map.get("messages", [])
      |> Enum.filter(&is_map/1)
      |> Enum.map(
        &Map.take(&1, ~w(id author_id edited_ts text text_sha256 bot subtype ts urls mentions))
      )

    human = Enum.filter(messages, &ProactiveKernel.human_message?/1)

    # One read spends one token of each source it touches: the root's was
    # admitted before the root read; each other source once, at its first edge.
    admitted = %{source_id(scope, root.anchor_type) => :ok}

    {edges, _admitted} =
      root.anchor_key
      |> ProactiveRootIdentity.edges(Enum.map(human, & &1["text"]) ++ link_texts(human))
      |> Enum.map_reduce(admitted, &read_edge(&1, root, scope, purpose, ports, &2))

    read = %{
      "root_key" => root.root_key,
      "anchor_key" => root.anchor_key,
      "anchor_type" => root.anchor_type,
      "source_subjects" => source_subjects(scope, root, edges),
      "title" => body["title"],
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

    # A part unreadable now (an edge `transient`) leaves the read with no
    # comparable revision: a missing token is not changed evidence.
    if Enum.any?(edges, &(&1["read_status"] == "transient")),
      do: Map.put(read, "evidence_rev", nil),
      else: Map.put(read, "evidence_rev", ProactiveKernel.evidence_rev(read))
  end

  # The strong anchors an edge's own messages name, so a ticket that names
  # the root back joins its context.
  defp refs(body) do
    body
    |> Map.get("messages", [])
    |> Enum.flat_map(&Comma.ProactiveText.scan_https_urls(&1["text"] || ""))
    |> Enum.flat_map(fn url ->
      case ProactiveKernel.anchor(url) do
        {:ok, %{"key" => key}} -> [key]
        _ -> []
      end
    end)
    |> Kernel.++(List.wrap(body["refs"]))
    |> Enum.uniq()
  end

  @readable_edge_types ~w(slack github github_run)

  # Admits the edge's source once per read (`admitted` holds each source's
  # answer). A refused source reports how long until it has a token.
  defp admit_edge(scope, root, edge, purpose, ports, admitted)
       when purpose in [:trigger, :draft, :reserved] do
    source = source_id(scope, edge["type"])

    cond do
      edge["type"] not in @readable_edge_types or not is_binary(source) ->
        {:ok, admitted}

      Map.has_key?(admitted, source) ->
        {admitted[source], admitted}

      true ->
        answer =
          case ProactiveTrUsage.admit_read(
                 scope.owner_id,
                 scope.workspace_id,
                 if(purpose == :reserved, do: :reserved, else: :draft),
                 source,
                 edge["key"],
                 root.root_key,
                 clock_at(ports)
               ) do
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

  @doc """
  The one judgment of a live read against a stored draft, shared by the
  claim gate and the preview:

    1. a contributing object the provider now refuses: `{:error, :object_access_denied}`;
    2. any part it could not read now (no revision): `{:ok, :stale_unverified}`;
    3. a read cut by pagination (root or any edge): `{:ok, :incomplete}`;
    4. a different `evidence_rev`: `{:ok, :changed}`;
    5. otherwise `{:ok, :fresh}`.
  """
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
      %{identity: %{"provider_user_id" => id}} when is_binary(id) -> [id]
      _ -> []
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

  # Documents are never read for identity; each edge is read once with the
  # owner's grant when the port supports it, else named as unread. An edge
  # the provider refuses, or answers for another account, is `denied`; one it
  # could not answer now is `transient`; a truncated edge is `unread` with
  # `complete: false`; an unsupported or unconnected one is `unread`.
  #
  # A readable edge is one logical read of its own source: its own token
  # bucket and the owner's daily reads (`:reserved` for pre-delivery and
  # preview reads; `:draft` otherwise, which has no anchor cooldown). An
  # edge the budget refuses is `transient`, unread by the provider.
  defp read_edge(edge, root, scope, purpose, ports, admitted) do
    base = %{
      "key" => edge["key"],
      "type" => edge["type"],
      "kind" => edge["kind"],
      "url" => edge["url"]
    }

    expected =
      case scope[:grants] && scope.grants[toolkit(edge["type"])] do
        %{subject: subject} -> subject
        _ -> nil
      end

    {admission, admitted} = admit_edge(scope, root, edge, purpose, ports, admitted)

    result =
      case admission do
        :ok -> port(ports).(:edge, edge, scope)
        {:error, reason, _wait} -> {:error, reason}
      end

    wait =
      case admission do
        {:error, _reason, wait} -> wait
        :ok -> nil
      end

    edge_read =
      case result do
        {:ok, %{"content" => content, "subject" => subject}}
        when is_binary(content) and expected != nil and subject != expected ->
          Map.merge(base, %{"read_status" => "denied", "normalized_content" => nil})

        # Cut: not verified, but its digest still names what was read, so an
        # edit past the cut changes the revision.
        {:ok, %{"content" => content, "complete" => false} = body} when is_binary(content) ->
          Map.merge(base, %{
            "read_status" => "unread",
            "normalized_content" => nil,
            "content_sha256" => body["content_sha256"],
            "complete" => false
          })

        {:ok, %{"content" => content} = body} when is_binary(content) ->
          mutual = ProactiveKernel.mutual_ticket_edge?(root.anchor_key, edge, refs(body))

          Map.merge(base, %{
            "read_status" => "verified",
            "complete" => true,
            "normalized_content" => content,
            "content_sha256" => body["content_sha256"],
            "subject" => body["subject"],
            "mutual" => mutual,
            "messages" =>
              body
              |> Map.get("messages", [])
              |> Enum.filter(&ProactiveKernel.human_message?/1)
              |> Enum.map(&Map.take(&1, ~w(id author_id text)))
          })

        {:error, reason} when reason in [:denied, :stale_subject] ->
          Map.merge(base, %{"read_status" => "denied", "normalized_content" => nil})

        {:error, reason}
        when reason in [:transient, :rate_limited, :daily_budget_exhausted, :cooldown] ->
          Map.merge(base, %{"read_status" => "transient", "normalized_content" => nil})

        _ ->
          Map.merge(base, %{"read_status" => "unread", "normalized_content" => nil})
      end

    edge_read = if wait, do: Map.put(edge_read, "retry_after_ms", wait), else: edge_read
    {edge_read, admitted}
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
    Production read port: Slack threads and GitHub issues, pull requests and
    Actions runs, read with the owner's managed grant
    (`CommaWeb.RecommendationOAuthSource.member_get/6`) and checked against
    the expected member subject. Linear, Notion and Drive are not read in V1
    (`:unsupported`): an edge of theirs is an unread source.
    """

    alias CommaWeb.{RecommendationOAuthSource, SlackWebAPI}

    @slack_limit 100
    @github_limit 100
    @text_bytes 4_000

    def read(op, %{"type" => "slack"} = anchor, scope) when op in [:thread, :access, :edge],
      do: slack(op, anchor, scope)

    def read(op, %{"type" => type} = anchor, scope)
        when type in ["github", "github_run"] and op in [:thread, :access, :edge],
        do: github(op, anchor, scope)

    def read(_op, _anchor, _scope), do: {:error, :unsupported}

    defp slack(op, anchor, scope) do
      with {:ok, grant} <- grant(scope, "slack"),
           {:ok, auth} <- get(scope, grant, SlackWebAPI.url("auth.test", %{})),
           :ok <- slack_host(auth, anchor, grant) do
        params =
          if op == :access,
            do: %{"channel" => anchor["channel"], "ts" => anchor["thread_ts"], "limit" => 1},
            else: %{
              "channel" => anchor["channel"],
              "ts" => anchor["thread_ts"],
              "limit" => @slack_limit
            }

        with {:ok, body} <- get(scope, grant, SlackWebAPI.url("conversations.replies", params)) do
          messages = Enum.map(List.wrap(body["messages"]), &slack_message/1)

          {:ok,
           %{
             "subject" => grant.subject,
             "title" => title(messages),
             "url" => nil,
             "messages" => messages,
             # A cut window, or one that does not say it is whole, never drafts.
             "complete" => body["has_more"] == false and not clipped_human?(messages),
             "content" => if(op == :edge, do: edge_content(messages)),
             "content_sha256" => if(op == :edge, do: content_sha256(messages)),
             "refs" => if(op == :edge, do: refs(messages))
           }}
        end
      end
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

    # A person's message cut for the prompt leaves the window incomplete:
    # nothing drafts from or delivers on a cut decision. Bot output may be cut.
    defp clipped_human?(messages),
      do: Enum.any?(messages, &(&1["clipped"] and SalixStore.ProactiveKernel.human_message?(&1)))

    defp content_sha256(messages) do
      messages
      |> Enum.filter(&SalixStore.ProactiveKernel.human_message?/1)
      |> Enum.map(&[&1["id"], &1["text_sha256"]])
      |> Jason.encode!()
      |> sha256()
    end

    defp github(op, anchor, scope) do
      with {:ok, grant} <- grant(scope, "github") do
        base = "https://api.github.com/repos/#{anchor["owner"]}/#{anchor["repo"]}"

        case anchor["type"] do
          "github_run" ->
            with {:ok, run} <- get(scope, grant, base <> "/actions/runs/#{anchor["number"]}") do
              content = "#{run["name"]} #{run["status"]} #{run["conclusion"]}"

              {:ok,
               %{
                 "subject" => grant.subject,
                 "title" => run["display_title"] || run["name"],
                 "url" => run["html_url"],
                 "messages" => [],
                 "complete" => true,
                 "state" => run["conclusion"] || run["status"],
                 "content" => content,
                 "refs" => []
               }}
            end

          "github" ->
            github_issue(op, anchor, scope, grant, base)
        end
      end
    end

    defp github_issue(op, anchor, scope, grant, base) do
      with {:ok, issue} <- get(scope, grant, base <> "/issues/#{anchor["number"]}") do
        comments =
          if op == :access do
            {:ok, []}
          else
            get(
              scope,
              grant,
              base <> "/issues/#{anchor["number"]}/comments?per_page=#{@github_limit}",
              kind: "github_comments"
            )
          end

        with {:ok, comments} <- comments_list(comments) do
          messages =
            [
              github_message(issue, "issue-#{anchor["number"]}")
              | Enum.map(comments, &github_message/1)
            ]

          {:ok,
           %{
             "subject" => grant.subject,
             "title" => issue["title"],
             "url" => issue["html_url"],
             "messages" => messages,
             "complete" =>
               length(comments) < @github_limit and (issue["comments"] || 0) < @github_limit and
                 not clipped_human?(messages),
             "content_sha256" => if(op == :edge, do: content_sha256(messages)),
             "state" =>
               if(get_in(issue, ["pull_request", "merged_at"]),
                 do: "merged",
                 else: issue["state"]
               ),
             "assignees" => Enum.map(List.wrap(issue["assignees"]), &to_string(&1["id"])),
             "content" => if(op == :edge, do: edge_content(messages)),
             "refs" => if(op == :edge, do: refs(messages))
           }}
        end
      end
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

    defp edge_content(messages) do
      messages
      |> Enum.filter(&SalixStore.ProactiveKernel.human_message?/1)
      |> Enum.map_join("\n", &"[#{&1["id"]}] #{&1["text"]}")
    end

    defp refs(messages) do
      messages
      |> Enum.flat_map(&Comma.ProactiveText.scan_https_urls(&1["text"] || ""))
      |> Enum.flat_map(fn url ->
        case SalixStore.ProactiveKernel.anchor(url) do
          {:ok, %{"key" => key}} -> [key]
          _ -> []
        end
      end)
      |> Enum.uniq()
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

    # Always the member's own token, live: never the tenant-wide Slack mirror,
    # which checks no member channel access and reports no `has_more`.
    defp get(scope, grant, url, opts \\ []) do
      case RecommendationOAuthSource.member_get(
             scope.workspace,
             scope.owner_id,
             grant.source,
             url,
             CommaWeb.RecommendationMemberRead.deadline(),
             [expected_subject: grant.identity, allow_mirror: false] ++ opts
           ) do
        {:ok, %{"ok" => false, "error" => error}} ->
          {:error, classify({:member_provider_error, error})}

        {:ok, body} ->
          {:ok, body}

        {:error, reason} ->
          {:error, classify(reason)}
      end
    end

    @throttled ~w(ratelimited rate_limited fatal_error internal_error service_unavailable request_timeout)

    @doc false
    def classify(:member_source_identity_mismatch), do: :stale_subject

    def classify({:oauth_provider_http, status}) when status == 429 or status >= 500,
      do: :transient

    def classify({:oauth_provider_http, _status}), do: :denied
    def classify({:member_provider_error, code}) when code in @throttled, do: :transient
    def classify({:member_provider_error, _code}), do: :denied

    def classify(reason) when reason in [:member_identity_unavailable, :reauthorization_required],
      do: :denied

    def classify(_reason), do: :transient
  end
end
