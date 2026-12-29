defmodule SalixStore.SlackGroupTriageTest do
  use SystemsClock.Case, async: false

  alias SalixStore.{GroupTriage, Repo, SlackGroupTriage}

  @tenant "tnt_slack_triage"
  @at ~U[2026-12-11 08:00:00.000000Z]
  @channel "C0SLACKRD"

  setup do
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM lark_suite_triage_batches;
      DELETE FROM lark_suite_triage_chats;
      DELETE FROM lark_suite_triage_sources;
      DELETE FROM slack_group_triage_batches;
      DELETE FROM slack_group_triage_chats;
      DELETE FROM slack_group_triage_sources;
      DELETE FROM slack_group_triage_tenants;
    END $$;
    """)

    {:ok, _source} =
      SlackGroupTriage.upsert_source(
        %{
          tenant_id: @tenant,
          provider: "slack",
          connect_id: "con_slack",
          group_id: "grp_rd",
          router_agent_id: "agt_router",
          enabled: true
        },
        at(0)
      )

    {:ok, _chat} =
      SlackGroupTriage.add_or_enable_chat(
        %{
          tenant_id: @tenant,
          provider: "slack",
          connect_id: "con_slack",
          group_id: "grp_rd",
          chat_id: @channel,
          chat_name: "rd"
        },
        at(0)
      )

    :ok
  end

  defp at(ms), do: [now: DateTime.add(@at, ms, :millisecond)]

  defp context(thread_key \\ "") do
    %{
      tenant_id: @tenant,
      provider: "slack",
      group_id: "grp_rd",
      connect_id: "con_slack",
      router_agent_id: "agt_router",
      chat_id: @channel,
      chat_name: "rd",
      thread_key: thread_key
    }
  end

  # A Slack message: its `ts` and the millisecond it names.
  defp message(ts) do
    [seconds, micros] = String.split(ts, ".")
    ms = String.to_integer(seconds) * 1_000 + div(String.to_integer(micros), 1_000)
    %{message_id: ts, sender_id: "U1", text: "hi " <> ts, sent_at_ms: ms}
  end

  defp append(ts, ms, thread_key \\ ""),
    do: SlackGroupTriage.append_ambient_message(context(thread_key), message(ts), at(ms))

  test "Slack's records stay in Slack's tables, and each store refuses the other's providers" do
    {:ok, :appended, id} = append("1795080000.000100", 0)
    assert "sgb_" <> _ = id

    assert %{rows: [[1]]} = Repo.query!("SELECT count(*)::int FROM slack_group_triage_batches")
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*)::int FROM lark_suite_triage_batches")
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*)::int FROM lark_suite_triage_sources")

    assert {:error, :invalid} =
             SlackGroupTriage.upsert_source(%{
               tenant_id: @tenant,
               provider: "feishu",
               connect_id: "con_fs",
               group_id: "grp_rd",
               router_agent_id: "agt_router",
               enabled: true
             })

    assert {:error, :invalid} =
             GroupTriage.append_ambient_message(context(), message("1795080000.000200"), at(0))

    assert {:ok, []} = GroupTriage.claim_due_batches("w1", 8, at(10_000))
    assert :none = GroupTriage.active_source_for_chat(@tenant, "slack", "con_slack", @channel)
    assert {:ok, [_batch]} = SlackGroupTriage.claim_due_batches("w1", 8, at(10_000))
  end

  test "directed_elsewhere persists in messages_json only when true and survives record_outcome" do
    plain = message("1795080010.000100")
    directed = Map.put(message("1795080011.000100"), :directed_elsewhere, true)

    assert {:ok, :appended, id} =
             SlackGroupTriage.append_ambient_message(context(), plain, at(0))

    assert {:ok, :appended, ^id} =
             SlackGroupTriage.append_ambient_message(context(), directed, at(1_000))

    assert {:ok, [batch]} = SlackGroupTriage.claim_due_batches("w1", 8, at(20_000))
    assert [m1, m2] = batch.messages_json
    refute Map.has_key?(m1, "directed_elsewhere")
    assert m2["directed_elsewhere"] == true

    updated_messages =
      Enum.map(batch.messages_json, &Map.put(&1, "sender_name", "Alice"))

    assert :ok =
             SlackGroupTriage.complete_batch(
               batch.id,
               "w1",
               %{
                 state: "applied",
                 decision_kind: "delegate",
                 reason_code: "cmft_router",
                 messages_json: updated_messages
               },
               at(21_000)
             )

    assert [[persisted]] =
             Repo.query!(
               "SELECT messages_json FROM slack_group_triage_batches WHERE id = $1",
               [id]
             ).rows

    assert [p1, p2] = persisted
    assert p1["sender_name"] == "Alice"
    refute Map.has_key?(p1, "directed_elsewhere")
    assert p2["sender_name"] == "Alice"
    assert p2["directed_elsewhere"] == true
  end

  test "concurrent duplicate append_ambient_message keeps a single entry in messages_json" do
    first = message("1795080020.000100")
    dup = Map.put(message("1795080021.000100"), :directed_elsewhere, true)

    assert {:ok, :appended, id} =
             SlackGroupTriage.append_ambient_message(context(), first, at(0))

    tasks =
      Enum.map(1..2, fn _ ->
        Task.async(fn ->
          SlackGroupTriage.append_ambient_message(context(), dup, at(1_000))
        end)
      end)

    results = Task.await_many(tasks, :infinity)

    assert Enum.count(results, &match?({:ok, :appended, ^id}, &1)) == 1
    assert Enum.count(results, &match?({:ok, :duplicate, nil}, &1)) == 1

    assert [[message_ids, messages_json]] =
             Repo.query!(
               "SELECT message_ids, messages_json FROM slack_group_triage_batches WHERE id = $1",
               [id]
             ).rows

    assert message_ids == ["1795080020.000100", "1795080021.000100"]

    assert Enum.map(messages_json, & &1["message_id"]) == [
             "1795080020.000100",
             "1795080021.000100"
           ]
  end

  test "two connects of a tenant never both watch one Slack Connect channel" do
    {:ok, _source} =
      SlackGroupTriage.upsert_source(%{
        tenant_id: @tenant,
        provider: "slack",
        connect_id: "con_other_workspace",
        group_id: "grp_fin",
        router_agent_id: "agt_fin",
        enabled: true
      })

    assert {:error, {:chat_already_claimed, %{group_id: "grp_rd", connect_id: "con_slack"}}} =
             SlackGroupTriage.add_or_enable_chat(%{
               tenant_id: @tenant,
               provider: "slack",
               connect_id: "con_other_workspace",
               group_id: "grp_fin",
               chat_id: @channel
             })
  end

  test "a Slack ts orders messages and batches of one millisecond, as numbers" do
    # Same millisecond, across fraction digits, delivered out of order.
    for ts <- ~w(1795080000.000105 1795080000.0001 1795080000.000101) do
      {:ok, :appended, _} = append(ts, 0)
    end

    assert {:ok, [first]} = SlackGroupTriage.claim_due_batches("w1", 8, at(9_000))
    assert first.target_message_id == "1795080000.000105"

    assert Enum.map(first.messages_json, & &1["message_id"]) ==
             ~w(1795080000.0001 1795080000.000101 1795080000.000105)

    # A message of the same millisecond with a smaller ts, arriving later, is
    # older: its batch is superseded, the first is not.
    {:ok, :appended, _} = append("1795080000.000102", 9_000)
    assert {:ok, [late]} = SlackGroupTriage.claim_due_batches("w1", 8, at(18_000))
    refute SlackGroupTriage.superseded?(first)
    assert SlackGroupTriage.superseded?(late)

    # And a larger one supersedes it.
    {:ok, :appended, _} = append("1795080000.000109", 18_000)
    assert SlackGroupTriage.superseded?(first)

    # Eleven of one millisecond: the newest ten stay, the target the newest.
    for us <- [9, 1, 10, 5, 3, 11, 2, 7, 4, 8, 6] do
      {:ok, :appended, _} =
        append("1795090000." <> String.pad_leading(Integer.to_string(us), 6, "0"), 20_000, "t11")
    end

    assert {:ok, claimed} = SlackGroupTriage.claim_due_batches("w1", 8, at(30_000))
    batch = Enum.find(claimed, &(&1.thread_key == "t11"))
    assert batch.target_message_id == "1795090000.000011"

    assert Enum.map(batch.messages_json, & &1["message_id"]) ==
             Enum.map(
               2..11,
               &("1795090000." <> String.pad_leading(Integer.to_string(&1), 6, "0"))
             )
  end

  test "a claim's one write is granted once; a claim that lapses after it is never sent again" do
    {:ok, :appended, _} = append("1795080000.000100", 0)
    assert {:ok, [batch]} = SlackGroupTriage.claim_due_batches("w1", 8, at(9_000))

    assert :ok = SlackGroupTriage.confirm_send_authority(batch, at(9_100))
    assert :refused = SlackGroupTriage.confirm_send_authority(batch, at(9_200))

    assert %{rows: [[%NaiveDateTime{}]]} =
             Repo.query!("SELECT effect_started_at FROM slack_group_triage_batches")

    # The node stops after the write; its claim lapses. No node claims the
    # batch again: it is settled `effect_unknown`.
    assert {:ok, []} = SlackGroupTriage.claim_due_batches("w2", 8, at(200_000))

    assert %{rows: [["failed", "effect_unknown", nil]]} =
             Repo.query!("SELECT state, error_code, lease_holder FROM slack_group_triage_batches")

    # A lapsed claim that never started its write is claimed again.
    {:ok, :appended, _} = append("1795080001.000100", 200_000, "t2")
    assert {:ok, [pending]} = SlackGroupTriage.claim_due_batches("w1", 8, at(209_000))
    assert {:ok, [again]} = SlackGroupTriage.claim_due_batches("w2", 8, at(400_000))
    assert again.id == pending.id
  end

  test "a settled batch keeps who wrote each message" do
    {:ok, :appended, _} =
      SlackGroupTriage.append_ambient_message(
        context(),
        Map.put(message("1795080000.000100"), :sender_type, "app"),
        at(0)
      )

    assert {:ok, [batch]} = SlackGroupTriage.claim_due_batches("w1", 8, at(9_000))
    assert [%{"sender_type" => "app"} = stored] = batch.messages_json

    # Evaluation resolved the sender's name.
    named = Map.put(stored, "sender_name", "GitHub")

    :ok =
      SlackGroupTriage.complete_batch(
        batch.id,
        "w1",
        %{state: "applied", decision_kind: "silence", messages_json: [named]},
        at(9_100)
      )

    assert %{rows: [[[%{"sender_type" => "app", "sender_name" => "GitHub"}]]]} =
             Repo.query!("SELECT messages_json FROM slack_group_triage_batches")
  end

  test "an investigation's draft is a new claim with its own one write" do
    {:ok, :appended, _} = append("1795080000.000100", 0)
    assert {:ok, [batch]} = SlackGroupTriage.claim_due_batches("w1", 8, at(9_000))
    # The delegation is granted, then the batch records its Task.
    assert :ok = SlackGroupTriage.confirm_send_authority(batch, at(9_100))

    :ok =
      SlackGroupTriage.complete_batch(
        batch.id,
        "w1",
        %{
          state: "applied",
          decision_kind: "delegate",
          reason_code: "investigating",
          task_title: "Check",
          task_conversation_id: "cnv1_task"
        },
        at(9_200)
      )

    assert {:ok, [%{id: id}]} = SlackGroupTriage.take_investigations(8, at(40_000))
    assert id == batch.id

    assert :ok =
             SlackGroupTriage.settle_investigation(
               "grp_rd",
               batch.id,
               "cnv1_task",
               {:reply, "It shipped in 1.4."},
               at(50_000)
             )

    assert {:ok, [ready]} = SlackGroupTriage.claim_due_batches("w2", 8, at(50_000))
    assert ready.reason_code == "investigation_ready"
    assert :ok = SlackGroupTriage.confirm_send_authority(ready, at(50_100))

    # The answer's node stops after its write: never sent again.
    assert {:ok, []} = SlackGroupTriage.claim_due_batches("w3", 8, at(300_000))

    assert %{rows: [["failed", "effect_unknown"]]} =
             Repo.query!("SELECT state, error_code FROM slack_group_triage_batches")
  end

  test "file_attachments preserves valid id, ignores invalid id, and stays compatible without id" do
    msg =
      Map.put(message("1795080030.000100"), :file_attachments, [
        %{"id" => "F0123ABC_def-1", "name" => "shot.png", "kind" => "image"},
        %{"id" => "bad id/with spaces", "name" => "spec.pdf", "kind" => "pdf"},
        %{"name" => "legacy.txt", "kind" => "text"}
      ])

    assert {:ok, :appended, id} =
             SlackGroupTriage.append_ambient_message(context(), msg, at(0))

    assert {:ok, [batch]} = SlackGroupTriage.claim_due_batches("w1", 8, at(10_000))
    assert [stored] = batch.messages_json

    assert stored["file_attachments"] == [
             %{"id" => "F0123ABC_def-1", "name" => "shot.png", "kind" => "image"},
             %{"name" => "spec.pdf", "kind" => "pdf"},
             %{"name" => "legacy.txt", "kind" => "text"}
           ]

    named = Map.put(stored, "sender_name", "Alice")

    assert :ok =
             SlackGroupTriage.complete_batch(
               batch.id,
               "w1",
               %{
                 state: "applied",
                 decision_kind: "delegate",
                 reason_code: "cmft_router",
                 messages_json: [named]
               },
               at(11_000)
             )

    assert [[persisted]] =
             Repo.query!(
               "SELECT messages_json FROM slack_group_triage_batches WHERE id = $1",
               [id]
             ).rows

    assert [%{"file_attachments" => persisted_files}] = persisted

    assert persisted_files == [
             %{"id" => "F0123ABC_def-1", "name" => "shot.png", "kind" => "image"},
             %{"name" => "spec.pdf", "kind" => "pdf"},
             %{"name" => "legacy.txt", "kind" => "text"}
           ]
  end
end
