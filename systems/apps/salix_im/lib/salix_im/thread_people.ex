defmodule SalixIM.ThreadPeople do
  @moduledoc """
  Who wrote in one Slack, Feishu or Lark thread, so that a plain reply there
  is a request for the bot only in a one-to-one thread: since the thread
  started, one person and the bot alone wrote in it.

  A disposable projection of people's messages that ingress saw in the
  thread: those it delivered to the Router, requests or not, and those it
  dropped because they mention only someone else. A thread is its root
  message. A record starts only when everyone who wrote is known: at the
  root message, or from a complete thread history that ingress loaded. A
  thread with no record is never one-to-one. Apps are not people.

  Why not an existing record: the Slack status window keeps only 20 threads
  of a connect and is rewritten for every status, and the Slack and Feishu
  participation markers record the bot, not the people. One record per
  thread (`SalixStore.Keys.ctl_im_thread_people/2`) keeps at most 2 people,
  enough to tell one from several. A record not written for 7 days reads as
  absent. A failed read or write reads as not one-to-one.
  """

  alias SalixStore.{CasRecord, Keys}

  import SalixIM.Provider.Util, only: [str: 1]

  @max_people 2
  @ttl_ms 7 * 24 * 60 * 60 * 1000

  @type provider :: :slack | :feishu | :lark

  @doc """
  Records `person` in the thread and answers whether the thread, with this
  message, is that person's alone. `root?` says the message is the thread's
  root; `seed` lists everyone who wrote before it, when a complete history
  says so. Either one starts the record.
  """
  @spec one_on_one?(provider(), map(), String.t(), String.t(), String.t(), keyword()) ::
          boolean()
  def one_on_one?(provider, connect, chat, root, person, opts \\ []) do
    root? = Keyword.get(opts, :root?, false)
    seed = Keyword.get(opts, :seed)
    start? = root? or is_list(seed)

    if valid?(chat, root, person) do
      case CasRecord.update(
             key(provider, connect, chat, root),
             &observe(&1, person, start?, seed),
             create: start?
           ) do
        {:ok, %{"known" => true, "people" => [^person]}} -> true
        _other -> false
      end
    else
      false
    end
  rescue
    _error -> false
  catch
    :exit, _reason -> false
  end

  @doc """
  Records the author of a message ingress dropped, in a thread that already
  has a record. Starts no record.
  """
  @spec record(provider(), map(), String.t(), String.t(), String.t()) :: :ok
  def record(provider, connect, chat, root, person) do
    if valid?(chat, root, person) do
      _ =
        CasRecord.update(
          key(provider, connect, chat, root),
          &observe(&1, person, false, nil),
          create: false
        )
    end

    :ok
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end

  @doc "The thread of a Feishu or Lark message event: its chat, root and person."
  @spec lark_suite_thread(map()) :: {String.t(), String.t(), String.t(), boolean()} | nil
  def lark_suite_thread(envelope) do
    event = envelope["event"] || %{}
    message = event["message"] || %{}
    sender = event["sender"] || %{}
    root_id = str(message["root_id"])

    if str(message["chat_type"]) == "group" and str(sender["sender_type"]) not in ["app", "bot"] do
      {str(message["chat_id"]), if(root_id == "", do: str(message["message_id"]), else: root_id),
       str(get_in(sender, ["sender_id", "open_id"])), root_id == ""}
    end
  end

  defp valid?(chat, root, person),
    do: str(chat) != "" and str(root) != "" and str(person) != ""

  defp observe(current, person, start?, seed) do
    now = SystemsClock.system_time(:millisecond)

    current =
      if is_map(current) and is_integer(current["expires_at"]) and current["expires_at"] > now,
        do: current

    cond do
      is_map(current) ->
        people = current["people"] |> List.wrap() |> Enum.filter(&is_binary/1)
        record = put(people, person, current["known"] == true, now)

        if Map.take(current, ["people", "known"]) == Map.take(record, ["people", "known"]) and
             current["expires_at"] - now > div(@ttl_ms, 2),
           do: {:unchanged, current},
           else: record

      start? ->
        seed
        |> List.wrap()
        |> Enum.map(&str/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.reduce([], &add(&2, &1))
        |> put(person, true, now)

      true ->
        {:error, :not_found}
    end
  end

  defp put(people, person, known?, now),
    do: %{"people" => add(people, person), "known" => known?, "expires_at" => now + @ttl_ms}

  defp add(people, person) do
    if person in people, do: people, else: Enum.take(people ++ [person], @max_people)
  end

  defp key(provider, connect, chat, root),
    do:
      Keys.ctl_im_thread_people(
        str(connect["connect_id"]),
        Enum.join([Atom.to_string(provider), str(chat), str(root)], "\0")
      )
end
