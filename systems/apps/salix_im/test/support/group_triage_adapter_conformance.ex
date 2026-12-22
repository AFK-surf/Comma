defmodule SalixIM.TestSupport.GroupTriageAdapterConformance do
  @moduledoc """
  The behaviour every group triage adapter that reads its chat owes
  (`SalixIM.GroupTriage.Adapter`), checked the same way for each platform.
  A test gives a spec of its platform (`spec/0` of a conformance test):

    * `adapter`, `connect` and `batch.(target, earlier_in_batch, thread_root)`;
    * `id.(ms, n)`: the platform id of the `n`th message written at `ms`;
    * `message.(id, ms, attrs)`: the message as the platform lists it
      (`attrs`: `:text`, `:edited`, `:deleted`, `:bot`, `:replies`);
    * `provider.(world)`: the `:provider_call` that serves `world`
      (`:chat` and `:threads`, oldest first, and `:audience`:
      `:internal`, `:guest` or `:shared`), paging as the platform does;
    * `stored_text.(text)`: the text a batch stores for a message's text;
    * `skip`: the checks that do not apply, each with why.

  Each check states one invariant that review has asked for more than once.
  """

  import ExUnit.Assertions

  @checks [
    :unmarked_rewrite,
    :deleted_target,
    :reply_in_thread,
    :audience,
    :same_ms_context,
    :long_thread_context
  ]

  def checks, do: @checks

  @doc "Runs every check that applies to the spec."
  def run(spec),
    do: for(check <- @checks, check not in Map.keys(spec.skip), do: check(check, spec))

  # A target rewritten in place without the platform's edit mark is not
  # answered; the same text is.
  def check(:unmarked_rewrite, spec) do
    {target, batch} = target_batch(spec)

    rewritten = spec.message.(target.id, target.ms, %{text: "[Resolved] api 5xx"})
    refute current?(spec, batch, %{chat: [rewritten]}), "unmarked rewrite answered"
    assert current?(spec, batch, %{chat: [listed(spec, target)]}), "unchanged target not answered"
  end

  # A target deleted or recalled, or gone from the page, is not answered.
  def check(:deleted_target, spec) do
    {target, batch} = target_batch(spec)

    refute current?(spec, batch, %{
             chat: [spec.message.(target.id, target.ms, %{text: target.text, deleted: true})]
           }),
           "deleted target answered"

    refute current?(spec, batch, %{chat: []}), "missing target answered"
  end

  # A top-level target someone answered in its own thread is answered, even
  # when the channel page shows nobody wrote after it.
  def check(:reply_in_thread, spec) do
    {target, batch} = target_batch(spec)
    reply = spec.message.(spec.id.(target.ms + 1_000, 0), target.ms + 1_000, %{text: "fixed it"})

    world = %{
      chat: [spec.message.(target.id, target.ms, %{text: target.text, replies: [reply]})],
      threads: %{target.id => [listed(spec, target), reply]}
    }

    refute current?(spec, batch, world), "target answered in its thread"
  end

  # Only a chat the platform proves internal is internal, read live on every
  # call, so a chat shared after the decision is seen before the write.
  def check(:audience, spec) do
    {_target, batch} = target_batch(spec)

    refute external?(spec, batch, :internal), "internal chat read as external"
    assert external?(spec, batch, :shared), "shared chat read as internal"

    unless Map.has_key?(Map.get(spec, :skip_audience, %{}), :guest),
      do: assert(external?(spec, batch, :guest), "chat with a guest read as internal")
  end

  # Eleven earlier messages of one millisecond, listed as the platform lists
  # them: the ten newest, oldest first, in the platform's own order.
  def check(:same_ms_context, spec) do
    ms = 1_795_080_000_000
    earlier = for n <- 1..11, do: %{id: spec.id.(ms, n), ms: ms, text: "m#{n}"}
    target = %{id: spec.id.(ms + 60_000, 0), ms: ms + 60_000, text: "deploy fails"}
    batch = spec.batch.(target, [], nil)

    context =
      recent_context(spec, batch, %{
        chat: Enum.map(earlier, &listed(spec, &1)) ++ [listed(spec, target)]
      })

    assert Enum.map(context, & &1["message_id"]) == Enum.map(Enum.drop(earlier, 1), & &1.id)
  end

  # A thread longer than one page gives the ten newest messages right before the
  # batch (or `[root | nine newest]` when the adapter preserves the thread root),
  # never just its first page.
  def check(:long_thread_context, spec) do
    ms = 1_795_080_000_000
    root = %{id: spec.id.(ms, 0), ms: ms, text: "root"}

    replies =
      for n <- 1..150, do: %{id: spec.id.(ms + n * 1_000, 0), ms: ms + n * 1_000, text: "r#{n}"}

    target = %{id: spec.id.(ms + 200_000, 0), ms: ms + 200_000, text: "still failing"}
    batch = spec.batch.(target, [], root.id)

    world = %{
      chat: [listed(spec, root)],
      threads: %{root.id => Enum.map([root | replies] ++ [target], &listed(spec, &1))}
    }

    context = recent_context(spec, batch, world)

    expected =
      if Map.get(spec, :preserves_thread_root, false) do
        [root.id | Enum.map(Enum.slice(replies, 141..149), & &1.id)]
      else
        Enum.map(Enum.slice(replies, 140..149), & &1.id)
      end

    assert Enum.map(context, & &1["message_id"]) == expected
  end

  defp target_batch(spec) do
    target = %{id: spec.id.(1_795_080_000_000, 0), ms: 1_795_080_000_000, text: "deploy fails"}
    {target, spec.batch.(target, [], nil)}
  end

  defp listed(spec, message), do: spec.message.(message.id, message.ms, %{text: message.text})

  defp current?(spec, batch, world),
    do: spec.adapter.current?(batch, spec.connect, provider_call: spec.provider.(world))

  defp external?(spec, batch, audience),
    do:
      spec.adapter.external_chat?(batch, spec.connect,
        provider_call: spec.provider.(%{chat: [], audience: audience})
      )

  defp recent_context(spec, batch, world),
    do: spec.adapter.recent_context(batch, spec.connect, provider_call: spec.provider.(world))
end
