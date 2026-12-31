defmodule CommaWeb.MemberSourceTriggers do
  @moduledoc """
  Provider triggers that tell the member source item pool to read a source now.

  A trigger event is only a signal. The collector still reads the source through
  its official API under the member's current consent, and the pool stores only
  what that read returns. The event data is neither stored nor shown. The
  15-minute collection chain stays the fallback when events stop.
  """

  require Logger
  alias Comma.MemberSourceItems
  alias CommaWeb.MemberSourceIngest

  # Sources whose new items have a Composio trigger, and whether that trigger
  # covers every lane the collector reads. Triggers scoped only to `inbox` keep
  # the source on the 15-minute fallback poll (`full_coverage?/1`).
  @slugs %{
    "gmail" => "GMAIL_NEW_GMAIL_MESSAGE",
    "outlook" => "OUTLOOK_MESSAGE_TRIGGER"
  }
  @partial_coverage_toolkits MapSet.new(~w(outlook))

  # A signal reads its source at most once every 15 seconds after the previous
  # read: at most 240 signal reads an hour per source. Events in between join
  # the waiting read.
  @spacing_s 15

  def spacing_s, do: @spacing_s

  @doc """
  Whether `toolkit`'s configured trigger covers every lane collected for it.
  Partial-coverage triggers (such as `OUTLOOK_MESSAGE_TRIGGER`, which watches
  `inbox` only and misses `Inbox` subfolders) stay on the shorter fallback poll.
  """
  def full_coverage?(toolkit), do: not MapSet.member?(@partial_coverage_toolkits, toolkit)

  @doc """
  Creates the missing trigger of each collected source that has one. Trigger
  events reach Salix only through the configured Composio webhook; without it
  the pool keeps its schedule. A failed creation is tried again at the next
  collection.
  """
  def ensure(workspace, profile_id) do
    with [_ | _] = states <- MemberSourceItems.untriggered(profile_id, Map.keys(@slugs)),
         {:ok, %{"webhook_configured" => true} = settings} <-
           settings().get(workspace["salix_tenant_id"]) do
      Enum.each(states, fn state ->
        case client().upsert_trigger(
               settings,
               workspace["default_group_id"],
               state.source_id,
               @slugs[state.toolkit],
               %{}
             ) do
          {:ok, %{"trigger_id" => id}} when is_binary(id) and id != "" ->
            MemberSourceItems.put_trigger(state, id)

          other ->
            Logger.warning(
              "member_source_trigger unavailable toolkit=#{state.toolkit} " <>
                "reason=#{inspect(other, limit: 3)}"
            )
        end
      end)
    end

    :ok
  end

  @doc """
  Takes a Composio trigger event from the Salix webhook ingress as a signal.
  Schedules one read of each pooled source that the event names, and returns
  how many reads it scheduled.
  """
  def signal(group_id, trigger_id, account_id) do
    now = SystemsClock.utc_now()

    trigger_id
    |> MemberSourceItems.triggered(account_id, group_id)
    |> Enum.reduce_while({:ok, 0}, fn target, {:ok, count} ->
      at = Enum.max([now, DateTime.add(target.attempted_at, @spacing_s, :second)], DateTime)

      case MemberSourceIngest.enqueue_source(target.profile_id, target.source_id, at) do
        {:ok, _job} -> {:cont, {:ok, count + 1}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp client, do: SystemsRuntime.get_env(:salix_web, :composio_client_mod, SalixStore.Composio)

  defp settings,
    do: SystemsRuntime.get_env(:salix_web, :composio_settings_mod, Salix.Control.ComposioSettings)
end
