defmodule SalixIM.MailInteractionTrTest do
  use ExUnit.Case, async: true

  alias SalixIM.MailInteraction

  @owner "usr_owner"
  @root "rk1:0123456789abcdef0123456789abcdef"

  defp key, do: MailInteraction.tr_key(@root)

  defp apply!(conversation, command, now \\ 1_000_000) do
    case MailInteraction.tr_apply(conversation, @owner, Map.put(command, "key", key()), now, now) do
      %{} = updated -> updated
      error -> flunk("tr_apply failed: #{inspect(error)} for #{inspect(command)}")
    end
  end

  defp value(conversation), do: MailInteraction.tr_entries(conversation)[key()]

  # The proposal's current intent epoch: an opaque id, new at each first observation and reopen.
  defp epoch(conversation), do: value(conversation)["message_id"]

  defp observed do
    apply!(%{"metadata" => %{}}, %{
      "action" => "tr_observe",
      "root_key" => @root,
      "anchor" => "slack:acme/C0FEATURE1/1796900000.000100",
      "title" => "Invoice export",
      "evidence_rev" => "ev1:a",
      "edges" => [%{"k" => "github:acme/billing/issues/42", "t" => "github", "m" => true}]
    })
  end

  defp drafted(conversation, id \\ "pdr_1", rev \\ 1, now \\ 1_000_000) do
    apply!(
      conversation,
      %{
        "action" => "tr_draft",
        "intent_epoch" => epoch(conversation),
        "draft_id" => id,
        "draft_rev" => rev
      },
      now
    )
  end

  test "a background generation bump does not fail Apply with (key, draft_rev, intent_epoch)" do
    c = observed() |> drafted()
    before = value(c)["generation"]

    # Background writes (an evidence observation) move the internal CAS counter.
    c = apply!(c, %{"action" => "tr_observe", "root_key" => @root, "evidence_rev" => "ev1:a"})
    assert value(c)["generation"] > before

    c =
      apply!(c, %{
        "action" => "tr_accept",
        "lane" => "R",
        "intent_epoch" => epoch(c),
        "draft_id" => "pdr_1",
        "draft_rev" => 1,
        "target" => "sandbox"
      })

    receipt = value(c)["acceptance_receipt"]
    assert receipt["draft_rev"] == 1 and receipt["intent_epoch"] == epoch(c)
    assert "ep_" <> _ = epoch(c)
    assert receipt["delegate_request_id"] == value(c)["delegate_request_id"]

    # The PRD body never enters Home metadata: only the opaque handle.
    assert value(c)["tr"]["draft"] == %{"draft_id" => "pdr_1", "draft_rev" => 1}
  end

  test "an accepted receipt blocks a rewrite and keeps the delegate request id" do
    c = observed() |> drafted()

    c =
      apply!(c, %{
        "action" => "tr_accept",
        "lane" => "R",
        "intent_epoch" => epoch(c),
        "draft_id" => "pdr_1",
        "draft_rev" => 1,
        "target" => "sandbox"
      })

    request = value(c)["acceptance_receipt"]["delegate_request_id"]

    assert MailInteraction.tr_apply(
             c,
             @owner,
             %{
               "action" => "tr_draft",
               "key" => key(),
               "intent_epoch" => epoch(c),
               "draft_id" => "pdr_1",
               "draft_rev" => 2
             },
             1_000_100,
             1_000_100
           ) == {:error, :tr_already_accepted}

    # The same Apply again is idempotent; another revision is refused.
    c =
      apply!(c, %{
        "action" => "tr_accept",
        "lane" => "R",
        "intent_epoch" => epoch(c),
        "draft_id" => "pdr_1",
        "draft_rev" => 1,
        "target" => "sandbox"
      })

    assert value(c)["delegate_request_id"] == request

    assert {:error, :tr_already_accepted} =
             MailInteraction.tr_apply(
               c,
               @owner,
               %{
                 "action" => "tr_accept",
                 "key" => key(),
                 "lane" => "R",
                 "intent_epoch" => epoch(c),
                 "draft_id" => "pdr_1",
                 "draft_rev" => 2,
                 "target" => "sandbox"
               },
               1,
               1
             )

    # The receipt pins the place: a retry that moves the Task is refused.
    assert {:error, :tr_already_accepted} =
             MailInteraction.tr_apply(
               c,
               @owner,
               %{
                 "action" => "tr_accept",
                 "key" => key(),
                 "lane" => "R",
                 "intent_epoch" => epoch(c),
                 "draft_id" => "pdr_1",
                 "draft_rev" => 1,
                 "target" => ~s(["station","mac-a","codex","/src"])
               },
               1,
               1
             )

    assert value(c)["acceptance_receipt"]["draft_id"] == "pdr_1"

    receipt = value(c)["acceptance_receipt"]

    c =
      apply!(c, %{
        "action" => "tr_link_task",
        "task_id" => "cnv_task",
        "intent_epoch" => receipt["intent_epoch"],
        "delegate_request_id" => receipt["delegate_request_id"]
      })

    assert value(c)["task_id"] == "cnv_task"
    assert MailInteraction.tr_view(value(c))["accepted"]
  end

  test "a dismissal holds through ordinary replies and reopens at most once" do
    c = observed()
    first = epoch(c)
    c = apply!(c, %{"action" => "tr_propose", "intent_epoch" => first})
    c = apply!(c, %{"action" => "tr_dismiss", "intent_epoch" => first})

    c =
      Enum.reduce(1..5, c, fn n, c ->
        apply!(c, %{
          "action" => "tr_observe",
          "root_key" => @root,
          "evidence_rev" => "ev1:reply#{n}",
          "reopen" => false
        })
      end)

    view = MailInteraction.tr_view(value(c))
    assert view["dismissed"] and view["intent_epoch"] == first

    assert {:error, :mail_source_handled} =
             MailInteraction.tr_apply(
               c,
               @owner,
               %{"action" => "tr_propose", "key" => key(), "intent_epoch" => first},
               2_000_000,
               2_000_000
             )

    c = apply!(c, %{"action" => "tr_observe", "root_key" => @root, "reopen" => true})
    second = epoch(c)
    assert "ep_" <> _ = second
    assert second != first
    refute MailInteraction.tr_view(value(c))["dismissed"]

    c = apply!(c, %{"action" => "tr_dismiss", "intent_epoch" => second})
    c = apply!(c, %{"action" => "tr_observe", "root_key" => @root, "reopen" => true})
    assert MailInteraction.tr_view(value(c))["intent_epoch"] == second
    assert MailInteraction.tr_view(value(c))["dismissed"]
  end

  test "an epoch allows one draft and two reruns in 24 hours" do
    c = observed() |> drafted("pdr_1", 1, 1_000)
    c = drafted(c, "pdr_1", 2, 2_000)
    c = apply!(c, %{"action" => "tr_withdraw", "intent_epoch" => epoch(c), "draft_id" => "pdr_1"})
    c = drafted(c, "pdr_2", 1, 3_000)

    assert {:error, :tr_rewrite_limit} =
             MailInteraction.tr_apply(
               c,
               @owner,
               %{
                 "action" => "tr_draft",
                 "key" => key(),
                 "intent_epoch" => epoch(c),
                 "draft_id" => "pdr_2",
                 "draft_rev" => 2
               },
               4_000,
               4_000
             )
  end

  test "a draft revision is delivered once per intent epoch" do
    c = observed() |> drafted()

    c =
      apply!(
        c,
        %{
          "action" => "tr_claim",
          "intent_epoch" => epoch(c),
          "draft_id" => "pdr_1",
          "draft_rev" => 1,
          "device_id" => "mac-a"
        },
        5_000_000
      )

    assert MailInteraction.tr_entries(c)[key()]["tr"]["delivered"] == epoch(c)

    # The same revision is never shown proactively again, on this device or another.
    for device <- ["mac-a", "mac-b"] do
      assert {:error, :tr_already_delivered} =
               MailInteraction.tr_apply(
                 c,
                 @owner,
                 %{
                   "action" => "tr_claim",
                   "key" => key(),
                   "intent_epoch" => epoch(c),
                   "draft_id" => "pdr_1",
                   "draft_rev" => 1,
                   "device_id" => device
                 },
                 5_100_000,
                 5_100_000
               )
    end

    # A propose after a ready draft at the same epoch is refused: one interruption.
    assert {:error, :tr_already_delivered} =
             MailInteraction.tr_apply(
               c,
               @owner,
               %{"action" => "tr_propose", "key" => key(), "intent_epoch" => epoch(c)},
               5_000_200,
               5_000_200
             )
  end

  test "a draft whose row is gone reopens on substantive news without using the dismissal's reopen" do
    c = observed() |> drafted()
    first = epoch(c)

    c =
      apply!(c, %{
        "action" => "tr_observe",
        "root_key" => @root,
        "reopen" => false,
        "draft_gone" => true
      })

    assert value(c)["message_id"] == first

    c =
      apply!(c, %{
        "action" => "tr_observe",
        "root_key" => @root,
        "reopen" => true,
        "draft_gone" => true
      })

    assert "ep_" <> _ = value(c)["message_id"]
    assert value(c)["message_id"] != first
    refute value(c)["tr"]["draft"]
    assert value(c)["tr"]["reopens"] == 0

    # The same evidence is judged once: the evaluation is kept with its rev.
    c =
      apply!(c, %{
        "action" => "tr_observe",
        "root_key" => @root,
        "eval" => %{"rev" => "ev1:b", "r" => 9_000, "t" => 100, "reopen" => 0}
      })

    assert value(c)["tr"]["eval"]["rev"] == "ev1:b"
  end

  test "R2-C-b I1/I2: tr_draft refuses cross-ID overwrite, tr_claim/tr_save_ack require draft_id, and Home rev ahead is tolerated and idempotent" do
    c = observed() |> drafted("pdr_a", 1, 1_000_000)

    # E13 ban: same epoch cannot overwrite pdr_a with a different draft_id pdr_b
    assert {:error, :tr_draft_changed} =
             MailInteraction.tr_apply(
               c,
               @owner,
               %{
                 "action" => "tr_draft",
                 "key" => key(),
                 "intent_epoch" => epoch(c),
                 "draft_id" => "pdr_b",
                 "draft_rev" => 1
               },
               1_001_000,
               1_001_000
             )

    # tr_claim and tr_save_ack require matching draft_id
    for action <- ["tr_claim", "tr_save_ack"],
        bad_id <- [nil, "pdr_b"] do
      cmd =
        %{
          "action" => action,
          "key" => key(),
          "intent_epoch" => epoch(c),
          "draft_rev" => 1,
          "device_id" => "mac-a"
        }
        |> then(&if(is_nil(bad_id), do: &1, else: Map.put(&1, "draft_id", bad_id)))

      assert {:error, :tr_draft_changed} =
               MailInteraction.tr_apply(c, @owner, cmd, 1_002_000, 1_002_000),
             "#{action} with draft_id=#{inspect(bad_id)}"
    end

    # Advance Home to pdr_a/2 via steer (simulating Home ahead of PG pdr_a/1 after PG COMMIT failure)
    c2 =
      apply!(
        c,
        %{
          "action" => "tr_draft",
          "intent_epoch" => epoch(c),
          "draft_id" => "pdr_a",
          "draft_rev" => 2,
          "steer" => true
        },
        1_003_000
      )

    assert value(c2)["tr"]["draft"] == %{
             "draft_id" => "pdr_a",
             "draft_rev" => 2,
             "steered_rev" => 2
           }

    assert length(value(c2)["tr"]["steered"]) == 1

    # Retrying tr_draft with pdr_a/1 or pdr_a/2 is idempotent and does not double-count steered or downgrade rev
    for retry_rev <- [1, 2] do
      c_retry =
        apply!(
          c2,
          %{
            "action" => "tr_draft",
            "intent_epoch" => epoch(c2),
            "draft_id" => "pdr_a",
            "draft_rev" => retry_rev,
            "steer" => true
          },
          1_004_000
        )

      assert value(c_retry)["tr"]["draft"] == %{
               "draft_id" => "pdr_a",
               "draft_rev" => 2,
               "steered_rev" => 2
             }

      assert length(value(c_retry)["tr"]["steered"]) == 1
    end

    # While Home is at pdr_a/2, PG's committed pdr_a/1 still works for tr_claim, tr_accept, and tr_save_ack
    claimed =
      apply!(
        c2,
        %{
          "action" => "tr_claim",
          "intent_epoch" => epoch(c2),
          "draft_id" => "pdr_a",
          "draft_rev" => 1,
          "device_id" => "mac-a"
        },
        1_005_000
      )

    assert value(claimed)["tr"]["delivered_rev"] == 1

    # Once delivered_rev advances to 2, a stale tr_claim for rev 1 must be rejected as already delivered
    claimed2 =
      apply!(
        claimed,
        %{
          "action" => "tr_claim",
          "intent_epoch" => epoch(claimed),
          "draft_id" => "pdr_a",
          "draft_rev" => 2,
          "device_id" => "mac-a"
        },
        1_005_500
      )

    assert value(claimed2)["tr"]["delivered_rev"] == 2

    assert {:error, :tr_already_delivered} =
             MailInteraction.tr_apply(
               claimed2,
               @owner,
               %{
                 "action" => "tr_claim",
                 "key" => key(),
                 "intent_epoch" => epoch(claimed2),
                 "draft_id" => "pdr_a",
                 "draft_rev" => 1,
                 "device_id" => "mac-b"
               },
               1_005_600,
               1_005_600
             )

    # Out-of-range rev (0 or 3) is still rejected
    for bad_rev <- [0, 3] do
      assert {:error, :tr_draft_changed} =
               MailInteraction.tr_apply(
                 c2,
                 @owner,
                 %{
                   "action" => "tr_save_ack",
                   "key" => key(),
                   "intent_epoch" => epoch(c2),
                   "draft_id" => "pdr_a",
                   "draft_rev" => bad_rev
                 },
                 1_006_000,
                 1_006_000
               )
    end

    accepted =
      apply!(
        c2,
        %{
          "action" => "tr_accept",
          "lane" => "R",
          "intent_epoch" => epoch(c2),
          "draft_id" => "pdr_a",
          "draft_rev" => 1,
          "target" => "sandbox"
        },
        1_006_000
      )

    assert value(accepted)["acceptance_receipt"]["draft_rev"] == 1

    saved =
      apply!(
        c2,
        %{
          "action" => "tr_save_ack",
          "intent_epoch" => epoch(c2),
          "draft_id" => "pdr_a",
          "draft_rev" => 1
        },
        1_007_000
      )

    assert value(saved)["tr"]["saved"] == epoch(c2)
  end
end
