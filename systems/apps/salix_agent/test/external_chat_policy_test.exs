defmodule SalixAgent.ExternalChatPolicyTest do
  @moduledoc """
  The two `:external` levels hold the same reads: a call either policy lets
  out of an external round is one the other lets out too.
  """

  use ExUnit.Case, async: true

  alias SalixAgent.{ExternalChatPolicy, GroupTriagePolicy, PrivacyCftPolicy, ToolDisclosure}

  @marked %{
    "name" => "mcp.orders.lookup",
    "summary" => "Look up an order",
    "safety" => "read",
    "external_safe" => true
  }
  @unmarked %{"name" => "mcp.orders.audit", "summary" => "Audit", "safety" => "read"}
  @writes %{
    "name" => "mcp.orders.refund",
    "summary" => "Refund",
    "safety" => "write",
    "external_safe" => true
  }

  defp chat(external),
    do: %{
      "provider" => "telegram",
      "connect_id" => "con_tg",
      "chat_id" => "-1001",
      "thread_key" => "",
      "external" => external
    }

  # The two rounds, each with its own disclosure of the three MCP tools.
  defp rounds(external) do
    level = if external, do: :external, else: :internal

    triage = %{
      group_triage_policy: :read_only,
      privacy_cft_policy: :ordinary,
      trusted_origins: [
        %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "conversation_id" => "cnv1_own",
          "group_triage" => chat(external)
        }
      ]
    }

    privacy = %{
      group_triage_policy: :ordinary,
      privacy_cft_policy: level,
      privacy_cft_scope: Map.put(chat(external), "chat_type", "p2p")
    }

    for {policy, ctx} <- [{GroupTriagePolicy, triage}, {PrivacyCftPolicy, privacy}] do
      ctx =
        Map.merge(ctx, %{
          guest_policy: :ordinary,
          collaboration_policy: :ordinary,
          cross_swarm_ask_policy: :ordinary,
          cxo_dreaming_policy: :ordinary
        })

      offered =
        [@marked, @unmarked, @writes]
        |> Enum.filter(&policy.allowed_disclosure?(ctx, &1))
        |> Enum.map(& &1["name"])

      disclosure = ToolDisclosure.materialize_prepared("worker", :internal, ctx, [], [@marked])
      {policy, Map.put(ctx, :tool_disclosure, disclosure), offered}
    end
  end

  test "both external rounds offer and run a marked read-only MCP tool, and no other" do
    for {policy, ctx, offered} <- rounds(true) do
      assert offered == [@marked["name"]]
      assert :ok = policy.authorize_call(ctx, @marked["name"], %{"order" => "20261"})

      # A tool the round's disclosure does not mark, or does not hold at all.
      for name <- [@unmarked["name"], @writes["name"], "mcp.list", "mcp_manager.create_binding"] do
        assert {:error, :blocked} = policy.authorize_call(ctx, name, %{}), name
      end

      assert {:error, :blocked} =
               policy.authorize_call(Map.delete(ctx, :tool_disclosure), @marked["name"], %{})
    end
  end

  test "both external rounds read /org/external only, and say which chat they answer" do
    for {policy, ctx, _offered} <- rounds(true) do
      assert :ok = policy.authorize_call(ctx, "fs.read_file", %{"path" => "/org/external/faq.md"})

      assert {:error, :blocked} =
               policy.authorize_call(ctx, "fs.read_file", %{"path" => "/org/faq.md"})

      assert ExternalChatPolicy.restricted?(ctx)

      assert %{"provider" => "telegram", "connect_id" => "con_tg", "chat_id" => "-1001"} =
               ExternalChatPolicy.scope(ctx)
    end
  end

  test "no external round is shown the organization's skills, which it could not read" do
    for external <- [true, false], {_policy, ctx, _offered} <- rounds(external) do
      assert SalixAgent.ToolPolicy.skills_visible?(ctx) == not external
    end

    [_triage, {_policy, ctx, _offered}] = rounds(true)
    refute SalixAgent.ToolPolicy.skills_visible?(%{ctx | privacy_cft_policy: :unbound})
  end

  test "an internal round has no MCP tool and is no external chat" do
    for {policy, ctx, offered} <- rounds(false) do
      assert offered == []
      assert {:error, :blocked} = policy.authorize_call(ctx, @marked["name"], %{})
      refute ExternalChatPolicy.restricted?(ctx)
      assert ExternalChatPolicy.scope(ctx) == nil
    end
  end
end
