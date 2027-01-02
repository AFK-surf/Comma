defmodule SalixVoice.RouterPersona do
  @moduledoc """
  A call that speaks as the Group's Router (docs/messaging-voice.md#router-calls).

  When the Group has Router calls on (the default), the voice model takes the
  Router's identity instead of the fixed Comma voice. Requests that need tools
  still go to the Router as delegations. A Signal group call is not a
  one-to-one and never speaks as the Router (`SalixVoice.CallActor`).

  `resolve/2` reads in two tiers:

    1. Identity: the Group and its Router agent, for the name and its own
       instructions (`router_system_prompt` without the shared prompt it may
       start with: the persona a person set or imported). Once read, the
       identity goes to `:on_identity`, so the call speaks as the Router even
       when everything after it is slow or fails.
    2. Context, read in parallel until `:deadline_ms`, each source on its own:
       the Router's memory files (`/memory/semantic/user.md` 3,000 bytes,
       `agent.md`, `people.md` and `glossary.md` 1,500 bytes each, the end of
       today's `/memory/episodes/<UTC date>.md` 1,500 bytes), the Condensed
       Workspace when the Group has it on (1,500 bytes), the 5 newest running
       or attention Tasks (1,200 bytes) and the 20 newest user and assistant
       texts of the Router session (8,000 bytes). A source that fails or is
       late is left out.

  Bounds: own instructions 4,000 bytes. Instructions and history together stay
  within 22,000 weighted bytes (at most about 3 bytes a token, under
  GPT-Live's 8,192-token startup limit; a non-ASCII byte weighs 1.5, as CJK
  text has about one token a character): history gets what the instructions
  leave, newest texts kept. Nothing is stored.

  `archive_call/5` writes a call's transcript to the Router's VFS
  (`/memory/calls/`).
  """

  require Logger

  alias SalixAgent.{AgentActor, AgentWorkspace, RouterDecision}

  @max_persona_bytes 4_000
  @max_messages 20
  @max_history_bytes 8_000
  @max_startup_bytes 22_000
  # The greeting and the session framing GPT-Live adds around the history.
  @startup_reserve_bytes 600
  @max_tasks 5
  @max_tasks_bytes 1_200
  @max_condensed_bytes 1_500
  @memory [
    {:notes, "/memory/semantic/user.md", 3_000, "Your notes about the caller"},
    {:self, "/memory/semantic/agent.md", 1_500, "Your notes about yourself"},
    {:people, "/memory/semantic/people.md", 1_500, "People the caller works with"},
    {:glossary, "/memory/semantic/glossary.md", 1_500, "The caller's terms and names"}
  ]
  @episode_bytes 1_500
  # Context sources wait at most this long before the identity is used alone.
  @default_context_ms 2_000
  # Workspace provisioning names a Router "<workspace> Router"; every
  # workspace starts as "Default workspace". The clients show the brand for a
  # Router nobody named (`routerDisplayName`); calls do the same.
  @default_prefix ~r/^Default workspace\s+/i
  @brand "Comma"

  @type t :: %{
          name: String.t(),
          agent_id: String.t() | nil,
          tenant_id: String.t() | nil,
          persona: String.t() | nil,
          notes: String.t() | nil,
          sections: [{String.t(), String.t()}],
          input: [%{String.t() => String.t()}]
        }

  @doc """
  The Router identity and context of `group_id`'s one-to-one calls, or
  `{:error, code}` when the Group has no Router. Options: `:deadline_ms`
  (monotonic ms) bounds the context reads; `:on_identity` gets the identity
  (`t()` without context) as soon as it is read.
  """
  @spec resolve(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def resolve(group_id, opts \\ []) do
    with {:ok, agent, session_id} <- RouterDecision.router(group_id) do
      identity = identity(agent)
      on_identity = Keyword.get(opts, :on_identity, fn _identity -> :ok end)
      on_identity.(identity)

      if Keyword.get(opts, :skip_context, false) do
        {:ok, identity}
      else
        wait_ms =
          case opts[:deadline_ms] do
            deadline when is_integer(deadline) ->
              max(deadline - SystemsClock.monotonic_time(:millisecond), 0)

            _ ->
              @default_context_ms
          end

        if wait_ms == 0 do
          {:ok, identity}
        else
          {:ok, with_context(identity, context(agent, session_id, group_id, wait_ms))}
        end
      end
    end
  rescue
    exception ->
      Logger.warning(
        "voice router persona failed group=#{group_id} error=#{inspect(exception.__struct__)}"
      )

      {:error, "router_unavailable"}
  catch
    :exit, _ -> {:error, "router_unavailable"}
  end

  defp identity(agent) do
    %{
      name: display_name(agent["name"]),
      agent_id: agent["agent_id"],
      tenant_id: agent["tenant_id"],
      persona: agent |> own_instructions() |> cut(@max_persona_bytes),
      notes: nil,
      sections: [],
      input: []
    }
  end

  @doc "The name a call introduces itself with."
  @spec display_name(term()) :: String.t()
  def display_name(name) when is_binary(name) do
    name = name |> String.replace(@default_prefix, "") |> String.trim()
    if name == "" or String.downcase(name) == "router", do: @brand, else: name
  end

  def display_name(_name), do: @brand

  @doc """
  The voice session instructions for `persona`. `base_rules` are the call's
  delegation rules, shared with calls that do not speak as the Router.
  """
  @spec instructions(t(), String.t()) :: String.t()
  def instructions(persona, base_rules) do
    [
      "You are #{persona.name}, the caller's own assistant, on a live voice call with them. " <>
        "You are the same assistant they chat with in Comma, with the same memory, not an " <>
        "operator or a separate voice service: speak as #{persona.name} in the first person " <>
        "and keep your personality. When the request you delegate comes back, it is your own " <>
        "work; say it as yours. The history this session starts with is your recent " <>
        "conversation with the caller; continue from it and speak the language they use with you.",
      base_rules,
      section("Your persona and standing instructions, set by the caller", persona.persona),
      section("Your notes about the caller", persona.notes)
      | Enum.map(Map.get(persona, :sections, []), fn {title, text} -> section(title, text) end)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  @doc "The greeting instruction for `persona`."
  @spec greeting(t()) :: String.t()
  def greeting(persona) do
    "Greet the caller now as #{persona.name}, in the language of your recent conversation " <>
      "with them, briefly and in your own style. Then pause and listen."
  end

  @doc """
  Keep `history` (oldest first) within what the startup budget leaves after
  `instructions`, newest texts kept.
  """
  @spec fit_history(String.t(), [map()]) :: [map()]
  def fit_history(instructions, history) do
    budget =
      min(
        @max_history_bytes,
        @max_startup_bytes - @startup_reserve_bytes - token_bytes(instructions)
      )

    history
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn %{"text" => text} = message, {kept, size} ->
      size = size + token_bytes(text)
      if size > budget, do: {:halt, {kept, size}}, else: {:cont, {[message | kept], size}}
    end)
    |> elem(0)
  end

  @doc "Most weighted bytes (`token_bytes/1`) of instructions and history a Router call starts with."
  def max_startup_bytes, do: @max_startup_bytes - @startup_reserve_bytes

  @doc """
  `text`'s size for the startup token budget: its bytes, a non-ASCII byte
  weighing 1.5. English is about 4 bytes a token; CJK about 3 bytes (one
  character) a token, so the 3-bytes-a-token bound holds for both.
  """
  def token_bytes(text) when is_binary(text) do
    ascii = for <<byte <- text>>, byte < 128, reduce: 0, do: (n -> n + 1)
    other = byte_size(text) - ascii
    ascii + div(other * 3, 2)
  end

  @doc """
  Write `markdown` to the Router's `path` as one workspace operation named
  after the call. Best effort: returns `:ok` or `{:error, reason}`.
  """
  @spec archive_call(String.t(), String.t(), String.t() | nil, String.t(), String.t()) ::
          :ok | {:error, term()}
  def archive_call(agent_id, group_id, tenant_id, path, markdown) do
    with {:ok, event} <- AgentWorkspace.prepare_write(agent_id, path, markdown),
         {:ok, _} <-
           AgentActor.commit_workspace_operation(
             agent_id,
             "voice:archive:" <> path,
             %{"path" => path},
             [event],
             billing_context: billing_context(group_id, tenant_id),
             actor_type: "system"
           ) do
      :ok
    else
      {:error, _} = error -> error
      other -> {:error, other}
    end
  rescue
    exception -> {:error, exception.__struct__}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp billing_context(group_id, tenant_id) do
    case SalixAgent.GroupContext.get(group_id, tenant_id) do
      {:ok, %{"billing_owner" => owner}} when is_map(owner) -> owner
      _ -> %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  # -- Context -----------------------------------------------------------------

  defp context(agent, session_id, group_id, wait_ms) do
    agent_id = agent["agent_id"]

    sources =
      Enum.map(@memory, fn {key, path, max, _title} ->
        {key, fn -> memory(agent_id, path, max) end}
      end) ++
        [
          {:episode, fn -> episode(agent_id) end},
          {:condensed, fn -> condensed(group_id, agent["tenant_id"]) end},
          {:tasks, fn -> tasks(group_id) end},
          {:history, fn -> recent_messages(agent, session_id, group_id) end}
        ]

    sources
    |> SystemsClock.async_stream(fn {key, read} -> {key, safe(key, group_id, read)} end,
      timeout: wait_ms,
      on_timeout: :kill_task,
      max_concurrency: length(sources),
      ordered: true
    )
    |> Enum.zip(sources)
    |> Map.new(fn
      {{:ok, {key, value}}, _source} ->
        {key, value}

      {{:exit, reason}, {key, _read}} ->
        unless reason == :timeout,
          do:
            Logger.warning(
              "voice router persona source failed group=#{group_id} source=#{key} reason=#{inspect(reason)}"
            )

        {key, nil}
    end)
  end

  # Each source fails on its own: a stream task that raised would take the
  # whole read down with it.
  defp safe(key, group_id, read) do
    read.()
  rescue
    exception ->
      Logger.warning(
        "voice router persona source failed group=#{group_id} source=#{key} error=#{inspect(exception.__struct__)}"
      )

      nil
  catch
    :exit, _reason -> nil
  end

  defp with_context(identity, context) do
    sections =
      (Enum.map(tl(@memory), fn {key, _path, _max, title} -> {title, context[key]} end) ++
         [
           {"What you noted today", context[:episode]},
           {"Your workspace's current facts", context[:condensed]},
           {"Tasks running now", context[:tasks]}
         ])
      |> Enum.reject(fn {_title, text} -> is_nil(text) end)

    %{identity | notes: context[:notes], sections: sections, input: history(context[:history])}
  end

  defp memory(agent_id, path, max) when is_binary(agent_id) do
    case AgentWorkspace.read(agent_id, path) do
      {:ok, body} when is_binary(body) -> body |> present() |> cut(max)
      _ -> nil
    end
  end

  defp memory(_agent_id, _path, _max), do: nil

  # The end of today's episode notes: the newest entries matter most.
  defp episode(agent_id) do
    path =
      "/memory/episodes/" <> Date.to_iso8601(DateTime.to_date(SystemsClock.utc_now())) <> ".md"

    case memory(agent_id, path, :infinity) do
      nil -> nil
      text -> tail(text, @episode_bytes)
    end
  end

  defp condensed(group_id, tenant_id) do
    with true <- SalixAgent.CondensedWorkspace.enabled?(group_id, tenant_id),
         {:ok, %{statements: statements}} <- SalixStore.CondensedWorkspaces.get(group_id) do
      statements
      |> SalixStore.CondensedWorkspaces.render()
      |> present()
      |> cut(@max_condensed_bytes)
    else
      _ -> nil
    end
  end

  defp tasks(group_id) do
    case SalixIM.TaskActivityProjection.list(group_id, @max_tasks) do
      {:ok, %{"data" => [_ | _] = tasks}} ->
        tasks
        |> Enum.map(fn task ->
          title = task |> SalixIM.TaskFiles.title() |> present() || "Untitled Task"
          "- #{cut(title, 200)} (#{task["status"]})"
        end)
        |> Enum.join("\n")
        |> cut(@max_tasks_bytes)

      _ ->
        nil
    end
  end

  # A call keeps the Router's identity when its history cannot be read.
  defp recent_messages(agent, session_id, group_id) do
    case RouterDecision.recent_messages(agent, session_id, @max_messages) do
      {:ok, messages} ->
        messages

      {:error, reason} ->
        Logger.warning(
          "voice router persona history failed group=#{group_id} reason=#{inspect(reason)}"
        )

        []
    end
  end

  # Newest first in; the result is oldest first and fits the history bound.
  defp history(messages) when is_list(messages) do
    messages
    |> Enum.reduce_while({[], 0}, fn message, {kept, size} ->
      size = size + byte_size(message["text"])

      if size > @max_history_bytes,
        do: {:halt, {kept, size}},
        else: {:cont, {[Map.take(message, ["role", "text"]) | kept], size}}
    end)
    |> elem(0)
  end

  defp history(_messages), do: []

  # The Router's own instructions without the shared prompt they may start
  # with: editing them in Comma starts from the effective prompt
  # (`ToolPolicy.system_prompt/2`), and imports append to it.
  @doc false
  def own_instructions(agent) do
    own = present(agent["router_system_prompt"])
    shared = present(agent["system_prompt"])

    if own && shared && String.starts_with?(own, shared),
      do: own |> String.replace_prefix(shared, "") |> present(),
      else: own
  end

  defp section(_title, nil), do: nil
  defp section(title, text), do: title <> ":\n" <> text

  defp present(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  defp present(_text), do: nil

  defp cut(nil, _max), do: nil
  defp cut(text, :infinity), do: text
  defp cut(text, max) when byte_size(text) <= max, do: text

  defp cut(text, max) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({"", 0}, fn grapheme, {acc, size} ->
      size = size + byte_size(grapheme)
      if size > max - 3, do: {:halt, {acc, size}}, else: {:cont, {acc <> grapheme, size}}
    end)
    |> elem(0)
    |> Kernel.<>("…")
  end

  defp tail(text, max) when byte_size(text) <= max, do: text

  defp tail(text, max) do
    text
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn grapheme, {acc, size} ->
      size = size + byte_size(grapheme)
      if size > max - 3, do: {:halt, {acc, size}}, else: {:cont, {[grapheme | acc], size}}
    end)
    |> elem(0)
    |> then(&("…" <> Enum.join(&1)))
  end
end
