defmodule Comma.ProactiveRootIdentity do
  @moduledoc """
  Stable root identity of a desktop T/R discussion (`REQ-TR-01`).

  The root is the strong anchor the owner was at when the root first
  qualified (`SalixStore.ProactiveKernel.anchor/1`). Its `root_key` hashes the
  owner, the Workspace, the authorized source account subject and the
  canonical root anchor key, so links added later in the thread never change
  it, two Linear organizations never share an `ENG-123`, and a reconnected
  different account starts a different root.

  Evidence edges are the strong anchors the root's own messages name: depth
  1, at most 4, never followed further and never used to join two roots.
  Document edges (Notion, Drive) never carry identity, dismissal or a
  desktop claim. A ticket edge (GitHub, Linear) joins the root's context only
  when the ticket names the root back.

  Per type, what V1 can do with an anchor of the owner's authorized source:

  | type         | authorized parse | body read          | revision          |
  | ------------ | ---------------- | ------------------ | ----------------- |
  | `slack`      | host + team      | thread replies     | `edited.ts`       |
  | `feishu`     | IM object ID     | chat/thread/message| `update_time`     |
  | `lark`       | IM object ID     | chat/thread/message| `update_time`     |
  | `gmail`      | mailbox          | mail thread        | sent time + body  |
  | `outlook`    | Graph user ID    | mail conversation  | sent time + body  |
  | `github`     | yes              | issue/PR + comments| `updated_at`      |
  | `github_run` | yes              | run status         | `updated_at`      |
  | `linear`     | slug + org       | issue + comments   | `updatedAt`       |
  | `notion`     | edge only        | not read (unread)  | none              |
  | `drive`      | edge only        | not read (unread)  | none              |

  An unread edge is named in the PRD's unread sources; an unread root is
  never evaluated.
  """

  alias SalixStore.ProactiveKernel

  @doc """
  Validates a desktop anchor: `anchor_key` must match the strict grammar of
  `anchor_type`, and an `anchor_url`, when sent, must parse to the same key.
  """
  def anchor(anchor_type, anchor_key, anchor_url \\ nil)

  def anchor("desktop_note", "desktop_note:" <> hex = key, nil) do
    if Regex.match?(~r/\A[0-9a-f]{32,64}\z/, hex),
      do: {:ok, %{"type" => "desktop_note", "key" => key}},
      else: {:error, :invalid_anchor}
  end

  def anchor("desktop_note", _key, _url), do: {:error, :invalid_anchor}

  def anchor(type, key, nil), do: ProactiveKernel.anchor_from_key(type, key)

  def anchor(type, key, url) when is_binary(url) do
    case ProactiveKernel.anchor(url) do
      {:ok, %{"type" => ^type, "key" => ^key} = anchor} -> {:ok, anchor}
      {:ok, _other} -> {:error, :invalid_anchor}
      {:error, _} = error -> error
    end
  end

  def anchor(_type, _key, _url), do: {:error, :invalid_anchor}

  @doc """
  The source account subject of an authorized member identity
  (`CommaWeb.RecommendationMemberIdentity.resolve/3`): the toolkit, provider
  workspace and provider user. A token for another account never matches.
  """
  def subject("gmail", %{"provider_mailbox" => mailbox})
      when is_binary(mailbox) and mailbox != "",
      do: "gmail::" <> mailbox

  def subject(toolkit, %{"provider_user_id" => user} = identity)
      when is_binary(toolkit) and is_binary(user) and user != "" do
    Enum.join([toolkit, identity["provider_workspace_id"] || "", user], ":")
  end

  def subject(_toolkit, _identity), do: nil

  @doc "The root of `anchor` for `owner_id` in `workspace_id` read with `subject`."
  def root(owner_id, workspace_id, subject, %{"key" => key, "type" => type} = anchor)
      when is_binary(subject) do
    root_key = ProactiveKernel.root_key(owner_id, workspace_id, subject, key)

    %{
      root_key: root_key,
      anchor_key: key,
      anchor_type: type,
      anchor: anchor,
      subject: subject
    }
  end

  @doc "The evidence edges the root's message `texts` name (depth 1, at most 4)."
  def edges(root_anchor_key, texts, companions \\ []) when is_list(texts) do
    urls = Enum.flat_map(texts, &Comma.ProactiveText.scan_https_urls/1)
    ProactiveKernel.evidence_edges(root_anchor_key, urls, companions)
  end

  @doc """
  The existing root whose context a ticket anchor joins: a stored root that
  names `anchor_key` as a mutual ticket edge. `entries` are the owner's T/R
  Home matter values. Returns the root's `thread_id` (`root_key`) or nil.
  A document or one-way edge never matches.
  """
  def joined_root(entries, anchor_type, anchor_key) do
    if ProactiveKernel.ticket_anchor?(anchor_type) do
      Enum.find_value(entries, fn value ->
        edges = get_in(value, ["tr", "edges"]) || []

        if Enum.any?(edges, &(&1["k"] == anchor_key and &1["m"] == true)),
          do: value["thread_id"]
      end)
    end
  end
end
