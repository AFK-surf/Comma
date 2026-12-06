defmodule SalixIM.ThreadPeopleTest do
  # Who wrote in a thread decides whether a plain reply is a request for the
  # bot (`SalixIM.SlackRouterStatusActor`, `SalixIM.LarkMessageAck`).
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixIM.ThreadPeople"]

  alias SalixIM.ThreadPeople

  setup do
    SalixStore.S3.Fake.reset()
    %{connect: %{"connect_id" => "people-#{SystemsRuntime.Proc.unique_integer([:positive])}"}}
  end

  test "a thread started by one person stays one-to-one until someone else writes", %{
    connect: connect
  } do
    assert ThreadPeople.one_on_one?(:slack, connect, "C1", "100.1", "UA", root?: true)
    assert ThreadPeople.one_on_one?(:slack, connect, "C1", "100.1", "UA")

    # Many other threads of the connect change nothing here.
    for index <- 1..25 do
      ThreadPeople.one_on_one?(:slack, connect, "C1", "200.#{index}", "UC", root?: true)
    end

    assert ThreadPeople.one_on_one?(:slack, connect, "C1", "100.1", "UA")

    # A message ingress dropped because it mentions only someone else still
    # makes a second person.
    ThreadPeople.record(:slack, connect, "C1", "100.1", "UB")
    refute ThreadPeople.one_on_one?(:slack, connect, "C1", "100.1", "UA")
    refute ThreadPeople.one_on_one?(:slack, connect, "C1", "100.1", "UB")
  end

  test "a thread whose earlier people are unknown is never one-to-one", %{connect: connect} do
    refute ThreadPeople.one_on_one?(:lark, connect, "oc_1", "om_root", "ou_a")
    refute ThreadPeople.one_on_one?(:lark, connect, "oc_1", "om_root", "ou_a")

    # A dropped message starts no record.
    ThreadPeople.record(:feishu, connect, "oc_1", "om_other", "ou_a")
    refute ThreadPeople.one_on_one?(:feishu, connect, "oc_1", "om_other", "ou_a")

    # A complete history that ingress loaded starts one.
    assert ThreadPeople.one_on_one?(:slack, connect, "C1", "300.1", "UA", seed: ["UA"])
    refute ThreadPeople.one_on_one?(:slack, connect, "C1", "300.2", "UA", seed: ["UB"])
  end

  test "a record not written for 7 days reads as absent", %{connect: connect} do
    assert ThreadPeople.one_on_one?(:feishu, connect, "oc_1", "om_root", "ou_a", root?: true)
    SystemsClock.advance(8 * 24 * 60 * 60 * 1000)
    refute ThreadPeople.one_on_one?(:feishu, connect, "oc_1", "om_root", "ou_a")
  end
end
