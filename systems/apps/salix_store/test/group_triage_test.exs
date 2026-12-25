defmodule SalixStore.GroupTriageTest do
  use SystemsClock.Case, async: false

  alias SalixStore.{GroupTriage, Repo}

  @tenant "tnt_lark_triage"
  @at ~U[2026-11-19 08:00:00.000000Z]

  setup do
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM lark_suite_triage_batches;
      DELETE FROM lark_suite_triage_chats;
      DELETE FROM lark_suite_triage_sources;
    END $$;
    """)

    on_exit(fn ->
      Repo.query!("""
      DO $$
      BEGIN
        DELETE FROM lark_suite_triage_batches;
        DELETE FROM lark_suite_triage_chats;
        DELETE FROM lark_suite_triage_sources;
      END $$;
      """)
    end)

    :ok
  end

  defp source(group, connect, attrs \\ %{}) do
    {:ok, source} =
      GroupTriage.upsert_source(
        Map.merge(
          %{
            tenant_id: @tenant,
            provider: "feishu",
            connect_id: connect,
            group_id: group,
            router_agent_id: "agt_" <> group,
            enabled: true,
            updated_by: "usr_admin"
          },
          attrs
        ),
        now: @at
      )

    source
  end

  defp add(group, connect, chat_id, provider \\ "feishu") do
    GroupTriage.add_or_enable_chat(
      %{
        tenant_id: @tenant,
        provider: provider,
        connect_id: connect,
        group_id: group,
        chat_id: chat_id,
        chat_name: "研发群"
      },
      now: @at
    )
  end

  test "two Swarms cannot watch one shared group; a paused chat lets the other take it" do
    source("grp_rd", "con_rd")
    source("grp_fin", "con_fin")

    assert {:ok, %{enabled: true}} = add("grp_rd", "con_rd", "oc_shared")

    assert {:error, {:chat_already_claimed, %{group_id: "grp_rd", connect_id: "con_rd"}}} =
             add("grp_fin", "con_fin", "oc_shared")

    # The same chat on the other provider is another chat.
    source("grp_fin", "con_fin_lark", %{provider: "lark"})
    assert {:ok, _chat} = add("grp_fin", "con_fin_lark", "oc_shared", "lark")

    assert {:ok, %{enabled: false}} =
             GroupTriage.set_chat_enabled(@tenant, "feishu", "con_rd", "oc_shared", false)

    assert {:ok, %{enabled: true}} = add("grp_fin", "con_fin", "oc_shared")

    # Resuming the first one is now refused, naming the new holder.
    assert {:error, {:chat_already_claimed, %{group_id: "grp_fin"}}} =
             GroupTriage.set_chat_enabled(@tenant, "feishu", "con_rd", "oc_shared", true)

    assert :none =
             GroupTriage.active_source_for_chat(@tenant, "feishu", "con_rd", "oc_shared")

    assert {:ok, %{source: %{group_id: "grp_fin", router_agent_id: "agt_grp_fin"}}} =
             GroupTriage.active_source_for_chat(@tenant, "feishu", "con_fin", "oc_shared")

    assert {:ok, [rd]} = GroupTriage.list_group_sources(@tenant, "grp_rd")
    assert [%{chat_id: "oc_shared", enabled: false}] = rd.chats
  end

  test "a source switched off watches nothing" do
    source("grp_rd", "con_rd")
    {:ok, _chat} = add("grp_rd", "con_rd", "oc_rd")
    source("grp_rd", "con_rd", %{enabled: false})
    assert :none = GroupTriage.active_source_for_chat(@tenant, "feishu", "con_rd", "oc_rd")
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: disabling a source releases its chats so another Swarm can claim them" do
      source("grp_rd", "con_rd", %{provider: @provider})
      source("grp_fin", "con_fin", %{provider: @provider})

      assert {:ok, %{enabled: true}} = add("grp_rd", "con_rd", "oc_shared", @provider)

      assert {:error, {:chat_already_claimed, %{group_id: "grp_rd", connect_id: "con_rd"}}} =
               add("grp_fin", "con_fin", "oc_shared", @provider)

      # Turning off Swarm A's source without disabling individual chats frees the group.
      source("grp_rd", "con_rd", %{provider: @provider, enabled: false})

      assert {:ok, %{enabled: true}} = add("grp_fin", "con_fin", "oc_shared", @provider)

      # Re-enabling Swarm A's source does not reclaim the group from Swarm B.
      source("grp_rd", "con_rd", %{provider: @provider, enabled: true})

      assert :none =
               GroupTriage.active_source_for_chat(@tenant, @provider, "con_rd", "oc_shared")

      assert {:ok, %{source: %{group_id: "grp_fin", router_agent_id: "agt_grp_fin"}}} =
               GroupTriage.active_source_for_chat(@tenant, @provider, "con_fin", "oc_shared")

      # Swarm A trying to re-enable the chat is rejected with Swarm B as owner.
      assert {:error, {:chat_already_claimed, %{group_id: "grp_fin", connect_id: "con_fin"}}} =
               GroupTriage.set_chat_enabled(@tenant, @provider, "con_rd", "oc_shared", true)

      # When Swarm B turns off its source, Swarm A can resume the chat via set_chat_enabled.
      source("grp_fin", "con_fin", %{provider: @provider, enabled: false})

      assert {:ok, %{enabled: true}} =
               GroupTriage.set_chat_enabled(@tenant, @provider, "con_rd", "oc_shared", true)

      assert {:ok, %{source: %{group_id: "grp_rd"}}} =
               GroupTriage.active_source_for_chat(@tenant, @provider, "con_rd", "oc_shared")
    end
  end

  defp context(thread \\ "") do
    %{
      tenant_id: @tenant,
      provider: "lark",
      group_id: "grp_rd",
      connect_id: "con_rd",
      router_agent_id: "agt_grp_rd",
      chat_id: "oc_rd",
      chat_name: "研发群",
      thread_key: thread
    }
  end

  defp message(id, at_ms, text \\ "hello"),
    do: %{message_id: id, sender_id: "ou_" <> id, sender_name: "", text: text, sent_at_ms: at_ms}

  defp at(ms), do: [now: DateTime.add(@at, ms, :millisecond)]

  test "messages of one thread in the window merge; duplicates and credentials are dropped" do
    assert {:ok, :appended, id} =
             GroupTriage.append_ambient_message(
               context(),
               message("om_1", 1, "token Bearer sk-live-123 please"),
               at(0)
             )

    assert {:ok, :appended, ^id} =
             GroupTriage.append_ambient_message(context(), message("om_2", 2), at(1_000))

    assert {:ok, :duplicate, nil} =
             GroupTriage.append_ambient_message(context(), message("om_1", 1), at(1_500))

    # Another thread of the chat is its own batch.
    assert {:ok, :appended, other} =
             GroupTriage.append_ambient_message(
               context("omt_1"),
               message("om_3", 3),
               at(1_500)
             )

    assert other != id

    # The window closes 8 s after the last message.
    assert {:ok, []} = GroupTriage.claim_due_batches("w1", 8, at(8_500))
    assert {:ok, [batch, _other]} = GroupTriage.claim_due_batches("w1", 8, at(9_600))
    assert batch.id == id
    assert batch.target_message_id == "om_2"
    assert batch.message_ids == ["om_1", "om_2"]
    assert [%{"text" => "token [Bearer-credential withheld] please"}, _] = batch.messages_json

    # A claimed batch is not claimed again while its lease holds.
    assert {:ok, []} = GroupTriage.claim_due_batches("w2", 8, at(10_000))

    # A message after the claim starts a new batch, which makes the claimed one stale.
    assert {:ok, :appended, newer} =
             GroupTriage.append_ambient_message(context(), message("om_4", 4), at(10_000))

    assert newer != id
    assert GroupTriage.superseded?(batch)

    assert :ok =
             GroupTriage.complete_batch(
               id,
               "w1",
               %{state: "stale", decision_kind: "reply", reason_code: "superseded"},
               at(10_100)
             )

    assert {:error, :lease_lost} =
             GroupTriage.complete_batch(id, "w1", %{state: "applied"}, at(10_200))
  end

  test "a newer batch of the thread supersedes an older one whatever its state" do
    {:ok, :appended, old} =
      GroupTriage.append_ambient_message(context(), message("om_1", 1), at(0))

    assert {:ok, [batch]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))
    refute GroupTriage.superseded?(batch)

    # Another thread, or an older message, does not supersede it.
    {:ok, :appended, _other} =
      GroupTriage.append_ambient_message(context("omt_1"), message("om_2", 2), at(9_100))

    refute GroupTriage.superseded?(batch)

    # A newer message's batch settles first (silence): the older batch is still
    # superseded and writes nothing.
    {:ok, :appended, newer} =
      GroupTriage.append_ambient_message(context(), message("om_3", 3), at(9_200))

    assert {:ok, claimed} = GroupTriage.claim_due_batches("w2", 8, at(18_000))
    assert newer in Enum.map(claimed, & &1.id)

    assert :ok =
             GroupTriage.complete_batch(
               newer,
               "w2",
               %{state: "applied", decision_kind: "silence", reason_code: "ambient_chatter"},
               at(18_100)
             )

    assert %{id: ^old} = batch
    assert GroupTriage.superseded?(batch)
  end

  test "message time decides supersession, whatever clock stamped the batches" do
    {:ok, :appended, _old} =
      GroupTriage.append_ambient_message(context(), message("om_1", 1_000), at(0))

    assert {:ok, [batch]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))
    refute GroupTriage.superseded?(batch)

    # {another batch started this long before ours (after, if negative), its
    # newest message's time, superseded?}
    for {before_ms, message_ms, superseded?} <- [
          {61_000, 1_001, true},
          {600_000, 1_001, true},
          # Lark ids carry no order: at the same millisecond both stop.
          {-1_000, 1_000, true},
          {1_000, 1_000, true},
          {-1_000, 999, false}
        ] do
      {:ok, :appended, other} =
        GroupTriage.append_ambient_message(context(), message("om_x", message_ms), at(10_000))

      Repo.query!(
        "UPDATE lark_suite_triage_batches SET inserted_at = $2, latest_message_at_ms = $3 WHERE id = $1",
        [other, NaiveDateTime.add(batch.inserted_at, -before_ms, :millisecond), message_ms]
      )

      assert GroupTriage.superseded?(batch) == superseded?, inspect({before_ms, message_ms})
      Repo.query!("DELETE FROM lark_suite_triage_batches WHERE id = $1", [other])
    end
  end

  test "a database that does not answer neither grants nor refuses the write" do
    down =
      start_supervised!(
        {Repo, name: nil, port: 1, pool_size: 1, queue_target: 1, queue_interval: 1, log: false}
      )

    live = Repo.put_dynamic_repo(down)

    try do
      for store <- [GroupTriage, SalixStore.SlackGroupTriage],
          grant <- [[], [handoff: true, check_superseded: true]] do
        assert {:error, %DBConnection.ConnectionError{reason: :queue_timeout}} =
                 store.confirm_send_authority(%{id: "ltb_1", lease_holder: "w1"}, grant)
      end
    after
      Repo.put_dynamic_repo(live)
    end
  end

  test "the write to the chat is granted under the batch's lock, to its claim holder only" do
    source("grp_rd", "con_rd", %{provider: "lark"})
    {:ok, _chat} = add("grp_rd", "con_rd", "oc_rd", "lark")

    {:ok, :appended, _id} =
      GroupTriage.append_ambient_message(context(), message("om_1", 1), at(0))

    assert {:ok, [batch]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))
    assert :ok = GroupTriage.confirm_send_authority(batch, at(9_100))
    # Another holder, or a lapsed claim, is refused.
    assert :refused = GroupTriage.confirm_send_authority(%{batch | lease_holder: "w2"}, at(9_100))
    assert :refused = GroupTriage.confirm_send_authority(batch, at(200_000))

    # A newer message in the thread, then a pause: each refuses it.
    {:ok, :appended, newer} =
      GroupTriage.append_ambient_message(context(), message("om_2", 2), at(9_200))

    assert :refused = GroupTriage.confirm_send_authority(batch, at(9_300))

    # A hand-off to a CMFT Router is not refused by it (the Router reads
    # both); an AI colleague's wake-up is.
    assert :ok = GroupTriage.confirm_send_authority(batch, at(9_300) ++ [handoff: true])

    assert :refused =
             GroupTriage.confirm_send_authority(
               batch,
               at(9_300) ++ [handoff: true, check_superseded: true]
             )

    Repo.query!("DELETE FROM lark_suite_triage_batches WHERE id = $1", [newer])
    assert :ok = GroupTriage.confirm_send_authority(batch, at(9_300))

    {:ok, _chat} =
      GroupTriage.set_chat_enabled(@tenant, "lark", "con_rd", "oc_rd", false, at(9_400))

    assert :refused = GroupTriage.confirm_send_authority(batch, at(9_500))
  end

  test "lark_suite Stage-1 effect_fence_read settles fenced lapsed claims as effect_unknown and clears effect_started_at on settle_investigation" do
    source("grp_stage1", "con_stage1", %{provider: "lark"})
    {:ok, _chat} = add("grp_stage1", "con_stage1", "oc_stage1", "lark")

    ctx = %{context() | group_id: "grp_stage1", connect_id: "con_stage1", chat_id: "oc_stage1"}
    {:ok, :appended, id1} = GroupTriage.append_ambient_message(ctx, message("om_f1", 1), at(0))
    assert {:ok, [claimed1]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))
    assert claimed1.id == id1

    # Simulate a Stage-2 node having written effect_started_at before crashing.
    Repo.query!(
      "UPDATE lark_suite_triage_batches SET effect_started_at = $2 WHERE id = $1",
      [id1, DateTime.add(@at, 9_100, :millisecond)]
    )

    # After lease expiry, Stage-1 node must NOT re-claim; it settles effect_unknown.
    assert {:ok, []} = GroupTriage.claim_due_batches("w2", 8, at(200_000))

    assert [["failed", "effect_unknown"]] ==
             Repo.query!(
               "SELECT state, error_code FROM lark_suite_triage_batches WHERE id = $1",
               [id1]
             ).rows

    # settle_investigation(:reply) must clear any existing effect_started_at.
    {:ok, :appended, id2} =
      GroupTriage.append_ambient_message(
        %{ctx | thread_key: "omt_inv"},
        message("om_f2", 2),
        at(210_000)
      )

    assert {:ok, [claimed2]} = GroupTriage.claim_due_batches("w1", 8, at(220_000))
    assert claimed2.id == id2

    Repo.query!(
      "UPDATE lark_suite_triage_batches SET effect_started_at = $2 WHERE id = $1",
      [id2, DateTime.add(@at, 220_100, :millisecond)]
    )

    assert :ok =
             GroupTriage.complete_batch(
               id2,
               "w1",
               %{
                 state: "applied",
                 decision_kind: "delegate",
                 reason_code: "investigating",
                 task_conversation_id: "cnv1_inv_stage1"
               },
               at(220_200)
             )

    assert :ok =
             GroupTriage.settle_investigation(
               "grp_stage1",
               id2,
               "cnv1_inv_stage1",
               {:reply, "Verified draft"},
               at(225_000)
             )

    assert [["claimed", "investigation_ready", nil]] ==
             Repo.query!(
               "SELECT state, reason_code, effect_started_at FROM lark_suite_triage_batches WHERE id = $1",
               [id2]
             ).rows
  end

  test "a Telegram message id orders batches of the same second, however late one arrives" do
    telegram = %{context() | provider: "telegram", chat_id: "-1001"}

    batch_of = fn id ->
      hd(
        Repo.query!(
          "SELECT id, lease_holder FROM lark_suite_triage_batches WHERE $1 = ANY(message_ids)",
          [id]
        ).rows
      )
      |> then(fn [batch_id, holder] -> %{id: batch_id, lease_holder: holder} end)
    end

    # 102 arrives first and 101, of the same second, 9 s later.
    {:ok, :appended, _} =
      GroupTriage.append_ambient_message(telegram, message("102", 1_795_080_000_000), at(0))

    assert {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))

    {:ok, :appended, _} =
      GroupTriage.append_ambient_message(telegram, message("101", 1_795_080_000_000), at(9_000))

    refute GroupTriage.superseded?(batch_of.("102"))
    assert GroupTriage.superseded?(batch_of.("101"))

    # In order: 103 then 104 of one second.
    assert {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(18_000))

    {:ok, :appended, _} =
      GroupTriage.append_ambient_message(telegram, message("103", 1_795_080_001_000), at(20_000))

    assert {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(30_000))

    {:ok, :appended, _} =
      GroupTriage.append_ambient_message(telegram, message("104", 1_795_080_001_000), at(40_000))

    assert GroupTriage.superseded?(batch_of.("103"))
    refute GroupTriage.superseded?(batch_of.("104"))
  end

  test "a Telegram batch orders the messages of one second by id, as batches are ordered" do
    telegram = %{context() | provider: "telegram", chat_id: "-1001"}
    second = 1_795_080_000_000

    for id <- ~w(98 100) do
      {:ok, :appended, _} =
        GroupTriage.append_ambient_message(telegram, message(id, second), at(0))
    end

    assert {:ok, [first]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))
    assert first.target_message_id == "100"
    assert Enum.map(first.messages_json, & &1["message_id"]) == ~w(98 100)

    # 99 of the same second arrives 9 s later: the batch holding 100 is newer.
    {:ok, :appended, _} =
      GroupTriage.append_ambient_message(telegram, message("99", second), at(9_000))

    assert {:ok, [late]} = GroupTriage.claim_due_batches("w1", 8, at(18_000))
    refute GroupTriage.superseded?(first)
    assert GroupTriage.superseded?(late)

    # Eleven of one second, across digit counts: the newest ten stay.
    eleven = %{telegram | thread_key: "omt_11"}

    for id <- [1_003, 995, 1_005, 999, 1_000, 997, 1_001, 996, 1_004, 998, 1_002] do
      {:ok, :appended, _} =
        GroupTriage.append_ambient_message(
          eleven,
          message(Integer.to_string(id), second),
          at(20_000)
        )
    end

    assert {:ok, [batch]} = GroupTriage.claim_due_batches("w1", 8, at(30_000))
    assert batch.target_message_id == "1005"

    assert Enum.map(batch.messages_json, & &1["message_id"]) ==
             Enum.map(996..1_005, &Integer.to_string/1)
  end

  test "running investigations are checked by one node at a time, and every late one ends" do
    # Due 14 and 16 minutes, 61 minutes and a day before the check.
    for {n, due_ago_ms} <- [{1, 14}, {2, 16}, {3, 61}, {4, 24 * 60}, {5, 24 * 60}] do
      {:ok, :appended, id} =
        GroupTriage.append_ambient_message(context("omt_#{n}"), message("om_#{n}", n), at(0))

      Repo.query!(
        """
        UPDATE lark_suite_triage_batches SET
          state = 'applied', decision_kind = 'delegate', reason_code = 'investigating',
          task_conversation_id = $2, due_at = $3, updated_at = $3
        WHERE id = $1
        """,
        [id, "cnv1_#{n}", NaiveDateTime.add(@at, -due_ago_ms * 60_000, :millisecond)]
      )
    end

    ids =
      Map.new(
        Repo.query!("SELECT task_conversation_id, id FROM lark_suite_triage_batches").rows,
        &List.to_tuple/1
      )

    # Two per call: the late ones end over successive calls, and the one still
    # running is checked once, then not again for 30 s.
    assert {:ok, [%{task_conversation_id: "cnv1_1"}]} = GroupTriage.take_investigations(2, at(0))
    assert {:ok, []} = GroupTriage.take_investigations(2, at(10_000))

    assert {:ok, [%{task_conversation_id: "cnv1_1"}]} =
             GroupTriage.take_investigations(2, at(40_000))

    for n <- 2..5 do
      assert state(ids["cnv1_#{n}"]) == ["stale", "investigation_expired"], "#{n}"
    end

    # Two more minutes on, the first ends as well.
    assert {:ok, []} = GroupTriage.take_investigations(2, at(2 * 60_000))
    assert state(ids["cnv1_1"]) == ["stale", "investigation_expired"]
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: pausing a chat or source stales its unsettled batches and investigations" do
      source("grp_rd", "con_rd", %{provider: @provider})
      {:ok, _chat} = add("grp_rd", "con_rd", "oc_rd", @provider)
      ctx = %{context() | provider: @provider}

      # A batch still collecting, then the chat is paused.
      {:ok, :appended, collecting} =
        GroupTriage.append_ambient_message(ctx, message("om_1", 1), at(0))

      {:ok, _chat} =
        GroupTriage.set_chat_enabled(@tenant, @provider, "con_rd", "oc_rd", false, at(100))

      assert state(collecting) == ["stale", "source_disabled"]
      assert {:ok, []} = GroupTriage.claim_due_batches("w1", 8, at(60_000))

      # An investigation running when the source is switched off.
      {:ok, _chat} = GroupTriage.set_chat_enabled(@tenant, @provider, "con_rd", "oc_rd", true)

      {:ok, :appended, investigating} =
        GroupTriage.append_ambient_message(ctx, message("om_2", 2), at(61_000))

      assert {:ok, [_batch]} = GroupTriage.claim_due_batches("w1", 8, at(70_000))

      :ok =
        GroupTriage.complete_batch(
          investigating,
          "w1",
          %{
            state: "applied",
            decision_kind: "delegate",
            reason_code: "investigating",
            task_conversation_id: "cnv1_task"
          },
          at(70_100)
        )

      source("grp_rd", "con_rd", %{provider: @provider, enabled: false})
      assert state(investigating) == ["stale", "source_disabled"]

      # Its Task settles later: nothing moves, nothing becomes claimable.
      assert :ok =
               GroupTriage.settle_investigation(
                 "grp_rd",
                 investigating,
                 "cnv1_task",
                 {:reply, "answer"}
               )

      assert state(investigating) == ["stale", "source_disabled"]
      assert {:ok, []} = GroupTriage.claim_due_batches("w1", 8, at(200_000))
    end
  end

  test "an investigation settles once: a draft comes back redacted and claimable, silence ends it" do
    for {id, n} <- [{"om_1", 1}, {"om_2", 2}] do
      {:ok, :appended, _batch} =
        GroupTriage.append_ambient_message(context("omt_#{n}"), message(id, n), at(0))
    end

    assert {:ok, [first, second]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))

    for batch <- [first, second] do
      :ok =
        GroupTriage.complete_batch(
          batch.id,
          "w1",
          %{
            state: "applied",
            decision_kind: "delegate",
            reason_code: "investigating",
            task_conversation_id: "cnv1_" <> batch.id
          },
          at(9_100)
        )
    end

    # A settlement before its batch records the Task is refused, so it comes again.
    {:ok, :appended, _early} =
      GroupTriage.append_ambient_message(context("omt_3"), message("om_3", 3), at(9_200))

    assert {:ok, [early]} = GroupTriage.claim_due_batches("w1", 8, at(18_000))

    assert {:error, :batch_not_investigating} =
             GroupTriage.settle_investigation("grp_rd", early.id, "cnv1_early", :silent)

    # Another Group's or another Task's settlement moves nothing.
    assert :ok =
             GroupTriage.settle_investigation("grp_fin", first.id, "cnv1_" <> first.id, :silent)

    assert :ok = GroupTriage.settle_investigation("grp_rd", first.id, "cnv1_other", :silent)
    assert state(first.id) == ["applied", "investigating"]

    assert :ok =
             GroupTriage.settle_investigation(
               "grp_rd",
               first.id,
               "cnv1_" <> first.id,
               {:reply, "token Bearer sk-live-1 rotated"},
               at(19_000)
             )

    # Asked again, it changes nothing.
    assert :ok =
             GroupTriage.settle_investigation("grp_rd", first.id, "cnv1_" <> first.id, :silent)

    assert :ok =
             GroupTriage.settle_investigation("grp_rd", second.id, "cnv1_" <> second.id, :silent)

    assert state(second.id) == ["applied", "investigation_silent"]

    assert {:ok, [ready]} = GroupTriage.claim_due_batches("w2", 8, at(19_000))
    assert ready.id == first.id
    assert ready.reason_code == "investigation_ready"
    assert ready.reply_text == "token [Bearer-credential withheld] rotated"
  end

  defp state(id),
    do:
      hd(
        Repo.query!("SELECT state, reason_code FROM lark_suite_triage_batches WHERE id = $1", [
          id
        ]).rows
      )

  test "a batch keeps the newest ten messages" do
    for n <- 1..12 do
      {:ok, :appended, _id} =
        GroupTriage.append_ambient_message(context(), message("om_#{n}", n), at(n))
    end

    assert {:ok, [batch]} = GroupTriage.claim_due_batches("w1", 8, at(10_000))
    assert length(batch.messages_json) == 10
    assert hd(batch.messages_json)["message_id"] == "om_3"
    assert batch.target_message_id == "om_12"
  end

  test "the timeline lists settled batches without text; the reveal read has it" do
    {:ok, :appended, id} =
      GroupTriage.append_ambient_message(context(), message("om_1", 1, "secret plan"), at(0))

    {:ok, [_batch]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))

    :ok =
      GroupTriage.complete_batch(
        id,
        "w1",
        %{
          state: "applied",
          decision_kind: "reply",
          reply_text: "Here is the plan.",
          messages_json: [
            %{
              "message_id" => "om_1",
              "sender_id" => "ou_om_1",
              "sender_name" => "王小明",
              "text" => "secret plan",
              "sent_at_ms" => 1
            }
          ]
        },
        at(9_100)
      )

    assert {:ok, %{items: [item], next_cursor: nil}} =
             GroupTriage.list_activity(@tenant, "agt_grp_rd", kind: "reply")

    refute Map.has_key?(item, :reply_text)
    assert [%{"sender_name" => "王小明"} = listed] = item.messages_json
    refute Map.has_key?(listed, "text")

    assert {:ok, %{items: []}} =
             GroupTriage.list_activity(@tenant, "agt_grp_rd", kind: "silence")

    assert {:ok, %{items: []}} = GroupTriage.list_activity(@tenant, "agt_other")

    assert {:ok, %{messages_json: [%{"text" => "secret plan"}], reply_text: "Here is the plan."}} =
             GroupTriage.get_batch_for_reveal(@tenant, "agt_grp_rd", id)

    assert {:error, :not_found} = GroupTriage.get_batch_for_reveal(@tenant, "agt_other", id)
  end

  test "list_activity filters by provider in SQL before LIMIT" do
    {:ok, :appended, tg_id} =
      GroupTriage.append_ambient_message(
        %{context() | provider: "telegram", chat_id: "-100999"},
        message("tg_1", 1, "tg msg"),
        at(0)
      )

    {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))

    :ok =
      GroupTriage.complete_batch(
        tg_id,
        "w1",
        %{state: "applied", decision_kind: "reply"},
        at(9_100)
      )

    # Insert two newer feishu batches that would crowd out telegram if filtered post-LIMIT.
    for n <- 1..2 do
      {:ok, :appended, fs_id} =
        GroupTriage.append_ambient_message(
          %{context() | provider: "feishu", chat_id: "oc_#{n}"},
          message("fs_#{n}", 10 + n, "fs msg"),
          at(20_000 * n)
        )

      {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(20_000 * n + 9_000))

      :ok =
        GroupTriage.complete_batch(
          fs_id,
          "w1",
          %{state: "applied", decision_kind: "reply"},
          at(20_000 * n + 9_100)
        )
    end

    assert {:ok, %{items: [%{id: ^tg_id, provider: "telegram"}], next_cursor: nil}} =
             GroupTriage.list_activity(@tenant, "agt_grp_rd", provider: "telegram", limit: 1)
  end

  test "optional bot_user_id and bot_team_id are persisted only when non-empty and bounded to 64 bytes" do
    {:ok, :appended, _id} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("m_bot", 1, "alert"), %{
          sender_id: "B0MAIL",
          sender_type: "app",
          bot_user_id: "U0MAILBOT",
          bot_team_id: "T0INT"
        }),
        at(0)
      )

    {:ok, :appended, _id} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("m_human", 2, "hi"), %{
          sender_id: "U0LIN",
          sender_type: "user",
          bot_user_id: "",
          bot_team_id: nil
        }),
        at(500)
      )

    {:ok, :appended, _id} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("m_long", 3, "long"), %{
          sender_id: "B0LONG",
          sender_type: "app",
          bot_user_id: String.duplicate("U", 80),
          bot_team_id: String.duplicate("T", 80)
        }),
        at(1_000)
      )

    assert {:ok, [batch]} = GroupTriage.claim_due_batches("w1", 8, at(10_000))
    assert [bot_msg, human_msg, long_msg] = batch.messages_json

    assert bot_msg["bot_user_id"] == "U0MAILBOT"
    assert bot_msg["bot_team_id"] == "T0INT"

    refute Map.has_key?(human_msg, "bot_user_id")
    refute Map.has_key?(human_msg, "bot_team_id")

    assert byte_size(long_msg["bot_user_id"]) == 64
    assert byte_size(long_msg["bot_team_id"]) == 64
  end

  test "count_recent_operator_bot_wakes counts only bot-only operator wakes within the window" do
    # 1. Bot-only operator_wake inside window -> counted
    {:ok, :appended, b1} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("b1", 1, "alert 1"), %{sender_id: "B0MAIL", sender_type: "app"}),
        at(0)
      )

    {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(9_000))

    :ok =
      GroupTriage.complete_batch(
        b1,
        "w1",
        %{state: "applied", decision_kind: "delegate", reason_code: "operator_wake"},
        at(9_100)
      )

    # 2. Bot-only cmft_router inside window -> counted
    {:ok, :appended, b2} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("b2", 2, "alert 2"), %{sender_id: "B0MAIL", sender_type: "app"}),
        at(10_000)
      )

    {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(19_000))

    :ok =
      GroupTriage.complete_batch(
        b2,
        "w1",
        %{state: "applied", decision_kind: "delegate", reason_code: "cmft_router"},
        at(19_100)
      )

    # 3. Mixed bot + human batch -> NOT counted
    {:ok, :appended, b3} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("b3a", 3, "alert 3"), %{sender_id: "B0MAIL", sender_type: "app"}),
        at(20_000)
      )

    {:ok, :appended, ^b3} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("b3b", 4, "looking"), %{sender_id: "U0LIN", sender_type: "user"}),
        at(20_500)
      )

    {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(29_000))

    :ok =
      GroupTriage.complete_batch(
        b3,
        "w1",
        %{state: "applied", decision_kind: "delegate", reason_code: "operator_wake"},
        at(29_100)
      )

    # 4. Silenced bot-only batch -> NOT counted
    {:ok, :appended, b4} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("b4", 5, "noise"), %{sender_id: "B0MAIL", sender_type: "app"}),
        at(30_000)
      )

    {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(39_000))

    :ok =
      GroupTriage.complete_batch(
        b4,
        "w1",
        %{state: "applied", decision_kind: "silence", reason_code: "bot_rate_limited"},
        at(39_100)
      )

    since_all = DateTime.to_naive(@at)

    assert {:ok, 2} =
             GroupTriage.count_recent_operator_bot_wakes(
               @tenant,
               "lark",
               "con_rd",
               "oc_rd",
               since_all
             )

    since_later = @at |> DateTime.add(10_000, :millisecond) |> DateTime.to_naive()

    assert {:ok, 1} =
             GroupTriage.count_recent_operator_bot_wakes(
               @tenant,
               "lark",
               "con_rd",
               "oc_rd",
               since_later
             )

    # 5. Low-signal cmft_router_low_signal batch is isolated into its own reason_codes bucket
    {:ok, :appended, b5} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("b5", 6, "green ci"), %{sender_id: "B0MAIL", sender_type: "app"}),
        at(40_000)
      )

    {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(49_000))

    :ok =
      GroupTriage.complete_batch(
        b5,
        "w1",
        %{state: "applied", decision_kind: "delegate", reason_code: "cmft_router_low_signal"},
        at(49_100)
      )

    assert {:ok, 2} =
             GroupTriage.count_recent_operator_bot_wakes(
               @tenant,
               "lark",
               "con_rd",
               "oc_rd",
               since_all
             )

    assert {:ok, 1} =
             GroupTriage.count_recent_operator_bot_wakes(
               @tenant,
               "lark",
               "con_rd",
               "oc_rd",
               since_all,
               reason_codes: ["cmft_router_low_signal"]
             )

    # 6. Bot-only reply an earlier release sent for the Router -> counted
    {:ok, :appended, b6} =
      GroupTriage.append_ambient_message(
        context(),
        Map.merge(message("b6", 7, "alert 6"), %{sender_id: "B0MAIL", sender_type: "app"}),
        at(50_000)
      )

    {:ok, [_]} = GroupTriage.claim_due_batches("w1", 8, at(59_000))

    :ok =
      GroupTriage.complete_batch(
        b6,
        "w1",
        %{state: "applied", decision_kind: "reply", reason_code: "operator_fork_reply"},
        at(59_100)
      )

    assert {:ok, 3} =
             GroupTriage.count_recent_operator_bot_wakes(
               @tenant,
               "lark",
               "con_rd",
               "oc_rd",
               since_all
             )
  end
end
