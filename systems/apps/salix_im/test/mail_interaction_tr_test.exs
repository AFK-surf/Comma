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

  test "a draft revision is delivered once and spends the notification budget once" do
    c = observed() |> drafted()

    c =
      apply!(
        c,
        %{
          "action" => "tr_claim",
          "intent_epoch" => epoch(c),
          "draft_rev" => 1,
          "device_id" => "mac-a"
        },
        5_000_000
      )

    spent = get_in(c, ["metadata", "proactive", @owner, "notified_at"])
    assert spent == [5_000_000]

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
end
