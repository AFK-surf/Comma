defmodule SalixAgent.PolicyDecoderTest do
  use ExUnit.Case, async: true

  alias SalixAgent.{
    CollaborationPolicy,
    CrossSwarmAskPolicy,
    CxoDreamingPolicy,
    GroupTriagePolicy,
    GuestPolicy,
    PolicyDecoder,
    PrivacyCftPolicy
  }

  test "all six round policies fail closed when policy key is missing, nil, or non-map" do
    for ctx <- [
          %{},
          nil,
          %{guest_policy: nil, collaboration_policy: nil},
          %{tool_disclosure: %{}}
        ] do
      refute GuestPolicy.allowed_tool?(ctx, "web.search")
      refute CollaborationPolicy.allowed_tool?(ctx, "web.search")
      assert {:error, :blocked} = CollaborationPolicy.authorize_call(ctx, "web.search", %{})
      refute CrossSwarmAskPolicy.allowed_tool?(ctx, "web.search")
      assert {:error, :blocked} = CrossSwarmAskPolicy.authorize_call(ctx, "web.search", %{})
      refute PrivacyCftPolicy.allowed_tool?(ctx, "web.search")
      assert {:error, :blocked} = PrivacyCftPolicy.authorize_call(ctx, "web.search", %{})
      refute CxoDreamingPolicy.allowed_tool?(ctx, "web.search")
      assert {:error, :blocked} = CxoDreamingPolicy.authorize_call(ctx, "web.search", %{})
      refute GroupTriagePolicy.allowed_tool?(ctx, "web.search")
      assert {:error, :blocked} = GroupTriagePolicy.authorize_call(ctx, "web.search", %{})
    end
  end

  test "explicit ordinary defaults allow ordinary tool checks across all six policies" do
    ctx = PolicyDecoder.ordinary_defaults()

    assert GuestPolicy.allowed_tool?(ctx, "web.search")
    assert CollaborationPolicy.allowed_tool?(ctx, "web.search")
    assert CrossSwarmAskPolicy.allowed_tool?(ctx, "web.search")
    assert PrivacyCftPolicy.allowed_tool?(ctx, "web.search")
    assert CxoDreamingPolicy.allowed_tool?(ctx, "web.search")
    assert GroupTriagePolicy.allowed_tool?(ctx, "web.search")
  end

  test "with_ordinary_defaults preserves restricted policies in ctx.tool_disclosure" do
    ctx = %{
      tool_disclosure: %{
        "collaboration_policy" => "worker",
        "guest_policy" => "guest",
        "privacy_cft_policy" => "unbound"
      }
    }

    merged = PolicyDecoder.with_ordinary_defaults(ctx)

    refute Map.has_key?(merged, :collaboration_policy)
    refute Map.has_key?(merged, :guest_policy)
    refute Map.has_key?(merged, :privacy_cft_policy)
    assert PolicyDecoder.decode(merged, :collaboration_policy, [:ordinary, :worker]) == :worker
    assert PolicyDecoder.decode(merged, :guest_policy, [:ordinary, :guest]) == :guest
    assert PolicyDecoder.decode(merged, :privacy_cft_policy, [:ordinary, :unbound]) == :unbound
    assert PolicyDecoder.decode(merged, :cross_swarm_ask_policy, [:ordinary]) == :ordinary
    assert PolicyDecoder.decode(merged, :cxo_dreaming_policy, [:ordinary]) == :ordinary
    assert PolicyDecoder.decode(merged, :group_triage_policy, [:ordinary]) == :ordinary
    refute CollaborationPolicy.allowed_tool?(merged, "memory.write")
    refute GuestPolicy.allowed_tool?(merged, "web.search")
    refute PrivacyCftPolicy.organization_context?(merged)
  end
end
