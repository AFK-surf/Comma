defmodule SalixStore.SlackRouterThreadParticipationsTest do
  use SystemsClock.Case, async: false

  alias SalixStore.{Repo, SlackRouterThreadParticipations}

  @day_seconds 24 * 60 * 60
  @status_migration_version 20_260_825_000_101
  @status_expiry_index "slack_router_thread_participations_status_expiry_idx"

  Code.require_file(
    "../priv/repo/migrations/20260825000101_add_slack_router_thread_participation_status.exs",
    __DIR__
  )

  setup do
    Repo.query!("DELETE FROM slack_router_thread_participations")
    :ok
  end

  test "participating status reads do not renew TTL or row version, while writes renew the 30-day TTL" do
    identity = identity("base")

    assert :ok = mark_participating(identity)
    first = row(identity)

    assert first.participation_status == "participating"

    assert_in_delta NaiveDateTime.diff(first.expires_at, first.observed_at),
                    30 * @day_seconds,
                    1

    expired_soon = NaiveDateTime.add(DateTime.to_naive(SystemsClock.utc_now()), 1, :second)

    Repo.query!(
      """
      UPDATE slack_router_thread_participations
      SET expires_at = $7, status_expires_at = $7
      WHERE group_id = $1 AND connect_id = $2 AND workspace_id = $3
        AND bot_user_id = $4 AND channel_id = $5 AND thread_ts = $6
      """,
      identity ++ [expired_soon]
    )

    before_read = row(identity)
    before_columns = expires_columns(identity)
    before_version = row_version(identity)

    assert status(identity) == :participating

    assert row(identity) == before_read
    assert expires_columns(identity) == before_columns
    assert row_version(identity) == before_version

    assert :ok = mark_participating(identity)
    renewed = row(identity)
    {renewed_expires_at, renewed_status_expires_at} = expires_columns(identity)
    assert NaiveDateTime.compare(renewed_expires_at, expired_soon) == :gt
    assert NaiveDateTime.compare(renewed_status_expires_at, expired_soon) == :gt

    assert_in_delta NaiveDateTime.diff(renewed.expires_at, renewed.observed_at),
                    30 * @day_seconds,
                    1

    Repo.query!(
      """
      UPDATE slack_router_thread_participations
      SET expires_at = $7, status_expires_at = $7
      WHERE group_id = $1 AND connect_id = $2 AND workspace_id = $3
        AND bot_user_id = $4 AND channel_id = $5 AND thread_ts = $6
      """,
      identity ++ [expired_soon]
    )

    assert :ok = apply(SlackRouterThreadParticipations, :mark_mentioned, identity)
    mentioned = row(identity)
    {mentioned_expires_at, mentioned_status_expires_at} = expires_columns(identity)
    assert NaiveDateTime.compare(mentioned_expires_at, expired_soon) == :gt
    assert NaiveDateTime.compare(mentioned_status_expires_at, expired_soon) == :gt

    assert_in_delta NaiveDateTime.diff(mentioned.expires_at, mentioned.observed_at),
                    30 * @day_seconds,
                    1
  end

  test "not-participating status is exact, expires after 24 hours, and hits do not renew it" do
    identity = identity("not-participating")

    assert {:ok, :not_participating} = mark_not_participating(identity)
    first = row(identity)
    first_version = row_version(identity)

    assert first.participation_status == "not_participating"
    assert_in_delta NaiveDateTime.diff(first.expires_at, first.observed_at), @day_seconds, 1
    assert status(identity) == :not_participating
    assert row(identity) == first
    assert row_version(identity) == first_version

    for other <- [
          List.replace_at(identity, 0, "group-other"),
          List.replace_at(identity, 1, "connect-other"),
          List.replace_at(identity, 2, "workspace-other"),
          List.replace_at(identity, 3, "bot-other"),
          List.replace_at(identity, 4, "channel-other"),
          List.replace_at(identity, 5, "thread-other")
        ] do
      assert status(other) == :unknown
    end

    expire_status(identity)
    assert status(identity) == :unknown
  end

  test "leaving overrides participation for a fixed 30 days and a later mention rejoins" do
    identity = identity("left")

    assert :ok = mark_participating(identity)
    assert :ok = mark_left(identity)
    left = row(identity)

    assert left.participation_status == "left"
    assert_in_delta NaiveDateTime.diff(left.expires_at, left.observed_at), 30 * @day_seconds, 1
    assert status(identity) == :left
    assert row(identity) == left

    assert {:error, :thread_left} = mark_participating(identity)
    assert {:ok, :left} = mark_not_participating(identity)
    assert status(identity) == :left
    assert row(identity) == left

    assert :ok = apply(SlackRouterThreadParticipations, :mark_mentioned, identity)
    assert status(identity) == :participating
  end

  test "status migration repairs an invalid index left by a failed concurrent build" do
    assert :ok = mark_participating(identity("invalid-index-a"))
    assert :ok = mark_participating(identity("invalid-index-b"))

    on_exit(fn ->
      restore_status_expiry_index!()

      Repo.query!(
        """
        INSERT INTO salix_schema_migrations (version, inserted_at)
        VALUES ($1, timezone('UTC', statement_timestamp()))
        ON CONFLICT (version) DO NOTHING
        """,
        [@status_migration_version]
      )
    end)

    Repo.query!("DROP INDEX CONCURRENTLY IF EXISTS #{@status_expiry_index}")

    assert_raise Postgrex.Error, fn ->
      Repo.query!("""
      CREATE UNIQUE INDEX CONCURRENTLY #{@status_expiry_index}
      ON slack_router_thread_participations ((1))
      """)
    end

    assert %{rows: [[false]]} = status_expiry_index_validity()

    Repo.query!(
      "DELETE FROM salix_schema_migrations WHERE version = $1",
      [@status_migration_version]
    )

    assert :ok =
             Ecto.Migrator.up(
               Repo,
               @status_migration_version,
               SalixStore.Repo.Migrations.AddSlackRouterThreadParticipationStatus,
               # The test database also contains migrations released after the
               # migration under test. Exercise this migration's repair path
               # directly; production still applies the ledger in strict order.
               strict_version_order: false,
               log: false
             )

    assert %{rows: [[true]]} = status_expiry_index_validity()

    assert %{rows: [[index_definition]]} =
             Repo.query!(
               "SELECT pg_get_indexdef(to_regclass($1))",
               [@status_expiry_index]
             )

    refute index_definition =~ "UNIQUE"
    assert index_definition =~ "status_expires_at"
    assert index_definition =~ "WHERE (status_expires_at IS NOT NULL)"

    assert %{rows: [[@status_migration_version]]} =
             Repo.query!(
               "SELECT version FROM salix_schema_migrations WHERE version = $1",
               [@status_migration_version]
             )
  end

  test "legacy compatibility cleanup remains separately bounded" do
    for suffix <- ~w(expired-a expired-b live) do
      assert :ok = suffix |> identity() |> mark_participating()
    end

    Repo.query!("""
    UPDATE slack_router_thread_participations
    SET
      status_expires_at = NULL,
      expires_at = timezone('UTC', statement_timestamp()) - interval '1 second'
    WHERE group_id <> 'group-live'
    """)

    assert {:ok, 1} = SlackRouterThreadParticipations.cleanup_legacy_expired(1)
    assert {:ok, 1} = SlackRouterThreadParticipations.cleanup_legacy_expired(1)
    assert {:ok, 0} = SlackRouterThreadParticipations.cleanup_legacy_expired(1)
  end

  test "lookup_status distinguishes absent rows from invalid identity and query timeout" do
    id = identity("lookup-status")
    assert {:ok, :unknown} = apply(SlackRouterThreadParticipations, :lookup_status, id)

    assert :ok = mark_participating(id)
    assert {:ok, :participating} = apply(SlackRouterThreadParticipations, :lookup_status, id)

    assert :ok = mark_left(id)
    assert {:ok, :left} = apply(SlackRouterThreadParticipations, :lookup_status, id)

    invalid_id = List.replace_at(id, 3, "")

    assert {:error, :invalid_identity} =
             apply(SlackRouterThreadParticipations, :lookup_status, invalid_id)

    parent = SystemsRuntime.Proc.self()

    locker =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("LOCK TABLE slack_router_thread_participations IN ACCESS EXCLUSIVE MODE")
          SystemsRuntime.Proc.send(parent, :participation_table_locked)

          receive do
            :unlock_participation_table -> :ok
          end
        end)
      end)

    receive do
      :participation_table_locked -> :ok
    end

    result =
      try do
        apply(SlackRouterThreadParticipations, :lookup_status, id ++ [[timeout_ms: 50]])
      after
        SystemsRuntime.Proc.send(locker.pid, :unlock_participation_table)
        Task.await(locker, :infinity)
      end

    assert {:error, _reason} = result
  end

  test "an addressed app's reply yields the thread and only a later human mention restores it" do
    id = identity("yield")
    assert :ok = mark_participating(id)

    Repo.query!(
      """
      UPDATE slack_router_thread_participations
      SET expires_at = expires_at - interval '28 days',
          status_expires_at = status_expires_at - interval '28 days'
      WHERE group_id = $1 AND connect_id = $2 AND workspace_id = $3
        AND bot_user_id = $4 AND channel_id = $5 AND thread_ts = $6
      """,
      id
    )

    ttl_before = expires_columns(id)
    {_expires_at, participation_ends_at} = ttl_before

    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 1_000])
    assert pending(id) == {"U_PEER", 1_000}
    # Being addressed past is not activity: the address renews nothing.
    assert expires_columns(id) == ttl_before

    # Another sender, and a reply not after the address, confirm nothing.
    assert {:ok, :participating} = handoff(:confirm_yield, id, ["U_OTHER", 2_000])
    assert {:ok, :participating} = handoff(:confirm_yield, id, ["U_PEER", 1_000])
    assert pending(id) == {"U_PEER", 1_000}

    assert {:ok, :yielded} = handoff(:confirm_yield, id, ["U_PEER", 2_000])
    assert status(id) == :yielded
    assert pending(id) == {nil, nil}
    # The yield lasts for what was left of the participation.
    assert {_yielded_at, ^participation_ends_at} = expires_columns(id)

    # A repeated callback reads the winner. A late outbound reply, a history
    # observation, and a late address cannot bring the Router back.
    assert {:ok, :yielded} = handoff(:confirm_yield, id, ["U_PEER", 2_000])
    assert {:error, :thread_yielded} = mark_participating(id)
    assert {:error, :thread_yielded} = timed(:mark_participating, id, [2_100])
    assert {:ok, :yielded} = mark_not_participating(id)
    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 3_000])
    assert status(id) == :yielded
    assert pending(id) == {nil, nil}

    # A mention that is not newer than the yield arrives late or again:
    # delivered, restores nothing.
    assert :ok = timed(:mark_mentioned, id, [1_500])
    assert :ok = timed(:mark_mentioned, id, [2_000])
    assert status(id) == :yielded

    assert :ok = timed(:mark_mentioned, id, [2_500])
    assert status(id) == :participating

    # An address older than that restore arrives late and cannot yield again.
    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 2_200])
    assert pending(id) == {nil, nil}
    assert {:ok, :participating} = handoff(:confirm_yield, id, ["U_PEER", 2_300])

    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 2_600])
    assert {:ok, :yielded} = handoff(:confirm_yield, id, ["U_PEER", 2_700])
    expire_status(id)
    assert status(id) == :unknown
  end

  test "a pending handoff follows Slack message order, not callback order" do
    id = identity("pending-order")
    assert :ok = mark_participating(id)

    assert :ok = handoff(:record_pending_handoff, id, ["U_A", 1_000])
    assert :ok = handoff(:record_pending_handoff, id, ["U_B", 900])
    assert pending(id) == {"U_A", 1_000}
    assert :ok = handoff(:record_pending_handoff, id, ["U_B", 1_100])
    assert pending(id) == {"U_B", 1_100}

    # The Router's reply from before the address, and an untimed history
    # observation, keep the handoff. Its reply after the address ends it.
    assert :ok = timed(:mark_participating, id, [1_050])
    assert :ok = mark_participating(id)
    assert pending(id) == {"U_B", 1_100}
    assert :ok = timed(:mark_participating, id, [1_200])
    assert pending(id) == {nil, nil}
    # Slack then delivers that address again: older than the reply, it records
    # nothing, so the addressed app's next post yields nothing.
    assert :ok = handoff(:record_pending_handoff, id, ["U_B", 1_100])
    assert pending(id) == {nil, nil}
    assert {:ok, :participating} = handoff(:confirm_yield, id, ["U_B", 1_300])

    # So does a human mention after the address, and not one before it.
    assert :ok = handoff(:record_pending_handoff, id, ["U_A", 1_300])
    assert :ok = timed(:mark_mentioned, id, [1_250])
    assert pending(id) == {"U_A", 1_300}
    assert :ok = timed(:mark_mentioned, id, [1_400])
    assert pending(id) == {nil, nil}
    assert :ok = handoff(:record_pending_handoff, id, ["U_A", 1_350])
    assert pending(id) == {nil, nil}
    assert status(id) == :participating
  end

  test "a handoff starts a row for an owned thread and never overwrites a leave" do
    id = identity("handoff-upsert")
    other_channel = List.replace_at(id, 4, "channel-other")

    # The legacy command owner continues a thread that has no row yet.
    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 1_000])
    assert status(id) == :participating
    assert pending(id) == {"U_PEER", 1_000}
    assert status(other_channel) == :unknown

    first = row(id)
    assert_in_delta NaiveDateTime.diff(first.expires_at, first.observed_at), 30 * @day_seconds, 1

    # The same holds for a lapsed row.
    lapse(id)

    # A lapsed participation has no handoff to confirm.
    assert status(id) == :unknown
    assert pending(id) == {nil, nil}
    assert {:ok, :unknown} = handoff(:confirm_yield, id, ["U_PEER", 1_050])
    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 1_100])
    assert status(id) == :participating
    assert pending(id) == {"U_PEER", 1_100}
    assert {:ok, :unknown} = handoff(:confirm_yield, other_channel, ["U_PEER", 1_200])

    # A leave ends the handoff and no address or reply replaces it.
    assert :ok = mark_left(id)
    assert pending(id) == {nil, nil}
    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 1_300])
    assert {:ok, :left} = handoff(:confirm_yield, id, ["U_PEER", 1_400])
    assert status(id) == :left
    assert pending(id) == {nil, nil}

    assert {:error, :invalid_identity} = handoff(:record_pending_handoff, id, ["", 1_500])
  end

  test "only a mention newer than the leave restores a left thread" do
    id = identity("leave-order")
    # A person asks the Router, by mention, to leave, and it does.
    assert :ok = timed(:mark_mentioned, id, [1_000])
    assert :ok = mark_left(id)

    # Slack delivers that mention again, and an older one late.
    assert :ok = timed(:mark_mentioned, id, [1_000])
    assert :ok = timed(:mark_mentioned, id, [900])
    assert status(id) == :left
    assert :ok = timed(:mark_mentioned, id, [1_001])
    assert status(id) == :participating

    # The Router's goodbye is a timed reply, and the leave keeps its time: a
    # mention from before it, or at it, cannot undo the leave that follows.
    assert :ok = timed(:mark_participating, id, [3_000])
    assert :ok = mark_left(id)
    assert :ok = timed(:mark_mentioned, id, [2_500])
    assert :ok = timed(:mark_mentioned, id, [3_000])
    assert status(id) == :left
    assert {:error, :thread_left} = mark_participating(id)

    # The leave sets no time of its own. With no timed write before it, any
    # new mention restores the thread.
    untimed = identity("leave-untimed")
    assert :ok = mark_left(untimed)
    assert :ok = timed(:mark_mentioned, untimed, [1])
    assert status(untimed) == :participating
  end

  test "renewing a lapsed row does not bring back its pending handoff" do
    id = identity("lapsed-pending")
    assert :ok = mark_participating(id)
    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 1_000])
    # An untimed history observation keeps the handoff of a live row.
    assert :ok = mark_participating(id)
    assert pending(id) == {"U_PEER", 1_000}

    lapse(id)
    assert status(id) == :unknown
    assert :ok = mark_participating(id)
    assert status(id) == :participating
    # The addressed app's post after the renewal yields nothing.
    assert pending(id) == {nil, nil}
    assert {:ok, :participating} = handoff(:confirm_yield, id, ["U_PEER", 2_000])
  end

  test "a handoff read or write that the store cannot answer is an error" do
    id = identity("handoff-locked")
    assert :ok = mark_participating(id)
    assert :ok = handoff(:record_pending_handoff, id, ["U_PEER", 1_000])
    parent = SystemsRuntime.Proc.self()

    locker =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("LOCK TABLE slack_router_thread_participations IN ACCESS EXCLUSIVE MODE")
          SystemsRuntime.Proc.send(parent, :handoff_table_locked)

          receive do
            :unlock_handoff_table -> :ok
          end
        end)
      end)

    receive do
      :handoff_table_locked -> :ok
    end

    results =
      try do
        [
          handoff(:lookup_state, id, [[timeout_ms: 50]]),
          handoff(:record_pending_handoff, id, ["U_PEER", 1_100]),
          handoff(:confirm_yield, id, ["U_PEER", 1_200])
        ]
      after
        SystemsRuntime.Proc.send(locker.pid, :unlock_handoff_table)
        Task.await(locker, :infinity)
      end

    assert [{:error, _}, {:error, _}, {:error, _}] = results
    assert status(id) == :participating
    assert pending(id) == {"U_PEER", 1_000}
  end

  defp handoff(fun, identity, args),
    do: apply(SlackRouterThreadParticipations, fun, [identity | args])

  defp timed(fun, identity, ts_us),
    do: apply(SlackRouterThreadParticipations, fun, identity ++ ts_us)

  defp pending(identity) do
    assert {:ok, state} = handoff(:lookup_state, identity, [])
    {state.pending_recipient_id, state.address_ts_us}
  end

  defp identity(suffix),
    do: [
      "group-#{suffix}",
      "connect-#{suffix}",
      "workspace-#{suffix}",
      "bot-#{suffix}",
      "channel-#{suffix}",
      "thread-#{suffix}"
    ]

  defp mark_participating([
         group_id,
         connect_id,
         workspace_id,
         bot_user_id,
         channel_id,
         thread_ts
       ]),
       do:
         SlackRouterThreadParticipations.mark_participating(
           group_id,
           connect_id,
           workspace_id,
           bot_user_id,
           channel_id,
           thread_ts
         )

  defp mark_left([group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts]),
    do:
      SlackRouterThreadParticipations.mark_left(
        group_id,
        connect_id,
        workspace_id,
        bot_user_id,
        channel_id,
        thread_ts
      )

  defp mark_not_participating([
         group_id,
         connect_id,
         workspace_id,
         bot_user_id,
         channel_id,
         thread_ts
       ]),
       do:
         SlackRouterThreadParticipations.mark_not_participating(
           group_id,
           connect_id,
           workspace_id,
           bot_user_id,
           channel_id,
           thread_ts
         )

  defp status(
         [group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts],
         opts \\ []
       ),
       do:
         SlackRouterThreadParticipations.status(
           group_id,
           connect_id,
           workspace_id,
           bot_user_id,
           channel_id,
           thread_ts,
           opts
         )

  defp row(identity) do
    assert %{rows: [[participation_status, observed_at, expires_at]]} =
             Repo.query!(
               """
               SELECT participation_status, last_active_at, status_expires_at
               FROM slack_router_thread_participations
               WHERE group_id = $1 AND connect_id = $2 AND workspace_id = $3
                 AND bot_user_id = $4 AND channel_id = $5 AND thread_ts = $6
               """,
               identity
             )

    %{
      participation_status: participation_status,
      observed_at: observed_at,
      expires_at: expires_at
    }
  end

  defp expires_columns(identity) do
    assert %{rows: [[expires_at, status_expires_at]]} =
             Repo.query!(
               """
               SELECT expires_at, status_expires_at
               FROM slack_router_thread_participations
               WHERE group_id = $1 AND connect_id = $2 AND workspace_id = $3
                 AND bot_user_id = $4 AND channel_id = $5 AND thread_ts = $6
               """,
               identity
             )

    {expires_at, status_expires_at}
  end

  defp row_version(identity) do
    assert %{rows: [[ctid, xmin]]} =
             Repo.query!(
               """
               SELECT ctid::text, xmin::text
               FROM slack_router_thread_participations
               WHERE group_id = $1 AND connect_id = $2 AND workspace_id = $3
                 AND bot_user_id = $4 AND channel_id = $5 AND thread_ts = $6
               """,
               identity
             )

    {ctid, xmin}
  end

  defp status_expiry_index_validity do
    Repo.query!(
      """
      SELECT index_metadata.indisvalid
      FROM pg_index AS index_metadata
      WHERE index_metadata.indexrelid = to_regclass($1)
      """,
      [@status_expiry_index]
    )
  end

  defp restore_status_expiry_index! do
    Repo.query!("DROP INDEX CONCURRENTLY IF EXISTS #{@status_expiry_index}")

    Repo.query!("""
    CREATE INDEX CONCURRENTLY #{@status_expiry_index}
    ON slack_router_thread_participations (
      status_expires_at,
      group_id,
      connect_id,
      workspace_id,
      bot_user_id,
      channel_id,
      thread_ts
    )
    WHERE status_expires_at IS NOT NULL
    """)
  end

  defp lapse(identity) do
    Repo.query!(
      """
      UPDATE slack_router_thread_participations
      SET expires_at = timezone('UTC', statement_timestamp()) - interval '1 second',
          status_expires_at = timezone('UTC', statement_timestamp()) - interval '1 second'
      WHERE group_id = $1 AND connect_id = $2 AND workspace_id = $3
        AND bot_user_id = $4 AND channel_id = $5 AND thread_ts = $6
      """,
      identity
    )
  end

  defp expire_status(identity) do
    Repo.query!(
      """
      UPDATE slack_router_thread_participations
      SET status_expires_at = timezone('UTC', statement_timestamp()) - interval '1 second'
      WHERE group_id = $1 AND connect_id = $2 AND workspace_id = $3
        AND bot_user_id = $4 AND channel_id = $5 AND thread_ts = $6
      """,
      identity
    )
  end
end
