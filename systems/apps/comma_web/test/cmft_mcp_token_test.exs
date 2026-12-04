defmodule CommaWeb.CmftMcpTokenTest do
  use ExUnit.Case, async: true

  alias CommaWeb.CmftMcpToken

  @claims %{
    tenant_id: "ten_1",
    group_id: "grp_1",
    project_id: "prj_1",
    agent_id: "agt_1",
    cft_session_id: "ses_1",
    role: "router",
    station_id: "st_1",
    source_message_ids: ["src_1"]
  }

  test "a token carries its input's origin and the platform, a long message's origin whole or not at all, and never exceeds 4 KiB" do
    origin = %{"provider" => "slack", "source_message_id" => "src_1"}

    {:ok, token, _exp} =
      CmftMcpToken.sign(Map.merge(@claims, %{origin: origin, platform: "slack"}))

    assert {:ok, %{origin: ^origin, platform: "slack", source_message_ids: ["src_1"]}} =
             CmftMcpToken.verify(token)

    # A long message's origin is not carried cut: it is left out (the input's
    # dedupe row gives it whole), and the platform stays.
    long =
      Map.put(
        origin,
        "source_text",
        String.duplicate("é", 1_600) <> " meet.google.com/abc-defg-hij"
      )

    {:ok, token, _exp} =
      CmftMcpToken.sign(Map.merge(@claims, %{origin: long, platform: "slack"}))

    assert byte_size(token) <= 4_096

    assert {:ok, %{origin: nil, platform: "slack", source_message_ids: ["src_1"]}} =
             CmftMcpToken.verify(token)

    # However the origin is too large, the input stays bound.
    large = Map.put(origin, "provider_context", %{"text" => String.duplicate("x", 8_000)})

    {:ok, token, _exp} =
      CmftMcpToken.sign(Map.merge(@claims, %{origin: large, platform: "slack"}))

    assert byte_size(token) <= 4_096

    assert {:ok, %{origin: nil, platform: "slack", source_message_ids: ["src_1"]}} =
             CmftMcpToken.verify(token)

    # Signed without them (an earlier release): both read nil.
    {:ok, token, _exp} = CmftMcpToken.sign(@claims)

    assert {:ok, %{origin: nil, platform: nil, source_message_ids: ["src_1"]}} =
             CmftMcpToken.verify(token)
  end
end
